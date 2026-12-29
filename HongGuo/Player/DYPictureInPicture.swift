import AVKit
import Combine
import UIKit

/// One controller for the current inline AVPlayer layer. Clean-screen mode
/// opts into the system's automatic PiP transition; ordinary playback keeps
/// the app's existing pause-on-exit policy.
@MainActor
final class DYPictureInPicture: NSObject, ObservableObject, @MainActor AVPictureInPictureControllerDelegate {
    @Published private(set) var active = false
    @Published private(set) var canStart = false
    let supported = AVPictureInPictureController.isPictureInPictureSupported()
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var generation = UUID()
    private weak var layer: AVPlayerLayer?
    private var enabled = false
    private(set) var starting = false
    private var restoring = false
    private var fallbackTask: Task<Void, Never>?
    /// 由播放会话接线（prepareManual/start 不得用空闭包覆盖已接的回调）
    var onBackgroundClose: (() -> Void)?
    var onUnavailable: (() -> Void)?
    /// PiP 回全屏时用户已在小窗里手动暂停：会话据此同步 userPaused，不误续播
    var onRestorePaused: (() -> Void)?
    /// PiP 回全屏后自动续播（进 PiP 前在放才续，用户暂停的不续）
    var onRestore: (() -> Void)?
    /// 滑动返回主界面后小窗独立续播（播放页已关）：会话靠这个状态保活，关小窗才真正停
    private(set) var detached = false
    /// detached 小窗被用户关掉 / 启动失败：会话据此真正停止，别只剩声音没画面
    var onDetachedClosed: (() -> Void)?
    /// detached 小窗点回全屏：会话重新打开播放页，返回是否已处理
    var onRestoreRequest: (() -> Bool)?
    /// 画面层 keeper：播放页关掉后把 AVPlayerLayer 所在的 view 留在窗口里。
    /// 画面层一离开视图层级，系统就把小窗收掉、播放器却继续出声（「小窗消失声音还在」主因之一）
    private var keeperHost: UIView?
    /// 进小窗前在放（attach/start/willStart 多点捕获）：入口瞬时暂停不许把它冲掉，
    /// 回全屏续不续播以它为准。didStop 处理完才复位
    private(set) var wasPlayingBeforePiP = false
    private var rateBeforePiP: Float = 1
    /// didStart 时刻：入口后短暂的 rate 归零是系统过渡/退后台暂停策略误伤，
    /// 不是用户在小窗里点暂停，这段时间内不 latch userPausedInPiP
    private var didStartAt: Date?
    private var resumeTask: Task<Void, Never>?
    /// 小窗里用户手动暂停（rate 归零且 timeControlStatus=.paused；缓冲 waiting 不算）
    private(set) var userPausedInPiP = false
    private var rateObservation: NSKeyValueObservation?

    /// 所有存活会话的 PiP 实例（弱引用）：开关切换必须同步到旧/预热会话，
    /// 只改当前会话会留下旧控制器 canStart=true，显示关却还能自动开窗
    private static var liveInstances: [WeakRef] = []
    private final class WeakRef { weak var value: DYPictureInPicture?; init(_ v: DYPictureInPicture) { value = v } }

    override init() {
        super.init()
        Self.liveInstances.removeAll { $0.value == nil }
        Self.liveInstances.append(WeakRef(self))
    }

    /// 画中画开关（按钮改开关，默认开，持久化）：关掉后不自动进小窗、滑动返回也不进
    static let enabledKey = "hg.pip.enabled.v1"
    static var userEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) == nil
            || UserDefaults.standard.bool(forKey: enabledKey)
    }

    var keepsVideoLayer: Bool { (enabled && allowsAutomaticStart) || active || starting || detached }
    /// 想播：缓冲中 rate=0 但 timeControlStatus=.waitingToPlayAtSpecifiedRate 也算，
    /// 只看 rate>0 会在进后台时先暂停，自动 PiP 就起不来
    var wantsPlay: Bool {
        let p = (manualLayer ?? layer)?.player
        return (p?.rate ?? 0) > 0 || p?.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }
    var keepsPlaybackOnExit: Bool {
        // 不查 isPictureInPicturePossible：willResignActive 那一刻它可能瞬时为 false
        // （转屏/画面层尺寸变化），误判就会先暂停+交还音频，系统随后开出的小窗是暂停态。
        // 系统真拒绝自动 PiP 时，didEnterBackground 的 1.5 秒 fallback 会退回暂停
        active || starting || detached
            || (enabled && Self.userEnabled && allowsAutomaticStart && wantsPlay)
    }

    /// 滑动进后台自动进入画中画（系统设置关闭时系统会拒绝，退回暂停策略）。
    var allowsAutomaticStart = true

    func attach(to layer: AVPlayerLayer, enabled: Bool,
                onBackgroundClose: @escaping () -> Void,
                onUnavailable: @escaping () -> Void) {
        self.onBackgroundClose = onBackgroundClose
        self.onUnavailable = onUnavailable
        // 小窗开着 / 正在开时画面层被别的页接走或换了新层：绝不能 invalidate 旧控制器，
        // 那会把正在放的小窗直接停掉（声音却还在）。小窗只认它启动时那块层，先留着
        if (active || starting || detached), self.layer != nil, self.layer !== layer {
            // 开关已关时即便不换层也要把旧控制器自动开窗关掉，显示关就不能再开
            if !Self.userEnabled {
                self.enabled = false
                controller?.canStartPictureInPictureAutomaticallyFromInline = false
            }
            return
        }
        if self.layer !== layer {
            invalidate()
            self.layer = layer
        }
        let enabled = enabled && Self.userEnabled
        if enabled, controller == nil, supported {
            controller = AVPictureInPictureController(playerLayer: layer)
            controller?.delegate = self
            let currentGeneration = generation
            possibleObservation = controller?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, change in
                let possible = change.newValue ?? false
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.canStart = possible
                }
            }
        }
        #if DEBUG
        if self.enabled != enabled {
            HGLog.log("DDPIP enabled=\(enabled) controller=\(controller != nil) supported=\(AVPictureInPictureController.isPictureInPictureSupported()) ready=\(layer.isReadyForDisplay) rate=\(layer.player?.rate ?? -1)")
        }
        #endif
        self.enabled = enabled
        // 空闲时持续记录「进窗前在不在放」：自动 PiP 的 willStart 可能晚于退后台暂停，
        // 只在 willStart 采样会采到已被暂停的 rate=0，回全屏就不续播了
        if !active, !starting, !detached, let p = layer.player {
            wasPlayingBeforePiP = p.rate > 0 || p.timeControlStatus == .waitingToPlayAtSpecifiedRate
            if p.rate > 0 { rateBeforePiP = p.rate }
        }
        controller?.canStartPictureInPictureAutomaticallyFromInline = enabled && allowsAutomaticStart
        // 注意：这里不再因为 enabled=false 就停小窗。updateUIView 每帧都可能进来，
        // 开关关掉时由 setUserEnabled 明确停；attach 的 enabled 只是「这一页接不接自动 PiP」
        if keeperHost != nil, let surface = layer.delegate as? UIView, surface.superview !== keeperHost {
            // 播放页回来了、画面层已被新页接走：空 keeper 撤掉
            keeperHost?.removeFromSuperview(); keeperHost = nil
        }
    }

    /// 会话挂起（预热/切 tab/推详情）时关掉本控制器的自动 PiP，免得系统拿暂停的
    /// 旧/预热画面层开窗；转正时恢复。正在小窗时 suspend 已被守卫挡住，不会走到这
    func setAutomaticStartSuspended(_ suspended: Bool) {
        if suspended {
            controller?.canStartPictureInPictureAutomaticallyFromInline = false
        } else if enabled, Self.userEnabled {
            controller?.canStartPictureInPictureAutomaticallyFromInline = allowsAutomaticStart
        }
    }

    func didEnterForeground() {
        if !starting { fallbackTask?.cancel() }   // 别把正在开小窗的重试任务误取消
    }

    func didEnterBackground() {
        // 已开 / 正在开 / 已 detached：小窗接手播放，不挂暂停 fallback
        //（之前 active 时也挂，靠触发时复查兜底；窗在 1.5 秒内被关又开的竞态会误暂停）
        guard enabled, !active, !starting, !detached else { return }
        fallbackTask?.cancel()
        // If iOS declines automatic PiP (for example, the system setting is
        // disabled), fall back to the normal pause policy instead of audio-only
        // playback. No delayed task may survive a return to the foreground.
        fallbackTask = Task { [weak self] in
            // 自动开窗可能慢于 1.5 秒：进窗前在放就多等几轮（最多约 4 秒），
            // 别在 willStart 到达前先暂停、开出的小窗成暂停态；系统真拒绝最终仍退回暂停
            for tick in 0..<8 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, UIApplication.shared.applicationState == .background,
                      !self.active, !self.starting, !self.detached,
                      self.controller?.isPictureInPictureActive != true else { return }
                if tick >= 2, !(self.enabled && Self.userEnabled && self.wasPlayingBeforePiP) { break }
            }
            guard let self, UIApplication.shared.applicationState == .background,
                  !self.active, !self.starting, !self.detached,
                  self.controller?.isPictureInPictureActive != true else { return }
            self.onUnavailable?()
        }
    }

    private weak var manualLayer: AVPlayerLayer?
    /// 当前集画面层出现即建控制器并开启自动 PiP：滑动进后台时系统才能直接转小窗。
    /// 之前只在点按钮时才建控制器且 canStart...Automatically=false，故切后台永远不进 PiP。
    func prepareManual(layer: AVPlayerLayer) {
        if !(active || starting || detached) { manualLayer = layer }
        attach(to: layer, enabled: true, onBackgroundClose: onBackgroundClose ?? {}, onUnavailable: onUnavailable ?? {})
    }

    /// 开关切换（默认开）：显示开就能开、显示关就能关。
    /// 关掉立刻取消在途开窗重试、清 starting/detached、停正在放的小窗，
    /// 并同步所有存活会话的旧控制器（预热/旧会话 canStart 不残留 true）
    func setUserEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on {
            applyUserEnabled(true)   // 打开只接当前会话，旧/预热会话下次 attach 再接，免得预热层误开窗
        } else {
            Self.liveInstances.removeAll { $0.value == nil }
            for ref in Self.liveInstances { ref.value?.applyUserEnabled(false) }
            if Self.liveInstances.allSatisfy({ $0.value !== self }) { applyUserEnabled(false) }
        }
    }

    private func applyUserEnabled(_ on: Bool) {
        if on {
            if let layer = manualLayer ?? layer { prepareManual(layer: layer) }
            return
        }
        // 先取消重试：开窗中点关，stop 对未 active 控制器是空操作，
        // 不取消 fallbackTask 它隔半秒还会把窗开起来（「点了关也会开启」根因）
        fallbackTask?.cancel(); fallbackTask = nil
        resumeTask?.cancel(); resumeTask = nil
        enabled = false
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        let wasActive = active || controller?.isPictureInPictureActive == true
        let wasDetached = detached
        starting = false
        acknowledged = false
        if wasActive {
            if !wasDetached { restoring = true }   // 页还在：停小窗 = 回到页内接着放
            controller?.stopPictureInPicture()     // didStop 负责 detached 收尾/回页续播
        } else if wasDetached {
            // detached 还没开起来就关：不会有 didStop，手动收尾停会话，别只剩声音
            detached = false
            releaseKeeper(removeSurface: true)
            onDetachedClosed?()
        }
    }

    /// 返回 false = 开关关 / 不支持 / 没在放（用户已暂停）：调用方照常返回、照常暂停
    @discardableResult
    func beginDetached() -> Bool {
        guard Self.userEnabled, supported, wantsPlay, manualLayer ?? layer != nil else { return false }
        wasPlayingBeforePiP = true
        if let r = (manualLayer ?? layer)?.player?.rate, r > 0 { rateBeforePiP = r }
        detached = true
        if !active { start() }
        // keeper 不在这里装：开窗过渡还没开始就把画面层换父视图，系统可能把播放暂停。
        // 播放页真拆掉时 hide()/dismantle 会装，didStart 也会装+缩角落
        HGTrace.log("pip 滑动返回主界面 detached active=\(active) starting=\(starting)")
        return true
    }

    /// 把画面层 view 留在窗口里（近透明、不可点）：小窗开着时播放页被拆掉也不会被系统收窗。
    /// 先按原位置原尺寸挂，didStart 后再缩到角落，免得小窗过渡的源矩形跳变
    func installKeeperIfNeeded() {
        guard active || starting || detached, keeperHost == nil,
              let surface = (manualLayer ?? layer)?.delegate as? UIView else { return }
        guard let window = surface.window
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.keyWindow
        else { return }
        let frame = surface.superview != nil ? surface.convert(surface.bounds, to: window) : window.bounds
        let host = UIView(frame: frame.width > 1 && frame.height > 1 ? frame : window.bounds)
        host.isUserInteractionEnabled = false
        host.alpha = 0.01
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(host)
        surface.frame = host.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(surface)
        keeperHost = host
        if active { shrinkKeeper() }
    }

    private func shrinkKeeper() {
        guard let host = keeperHost, let window = host.window else { return }
        host.frame = CGRect(x: window.bounds.width - 2, y: window.bounds.height - 2, width: 2, height: 2)
        (host.subviews.first)?.frame = host.bounds
    }

    /// 撤 keeper：restore 回页内时画面层已被新页接走，只撤空壳；
    /// 关小窗时连画面层一起撤，会话随后 stop，不留孤儿层继续出声
    private func releaseKeeper(removeSurface: Bool) {
        guard let host = keeperHost else { return }
        if removeSurface { host.subviews.forEach { $0.removeFromSuperview() } }
        host.removeFromSuperview()
        keeperHost = nil
    }

    func start() {
        guard Self.userEnabled, supported, !active, !starting, let layer = manualLayer ?? self.layer else { return }
        if let p = layer.player, p.rate > 0 || p.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            wasPlayingBeforePiP = true
            if p.rate > 0 { rateBeforePiP = p.rate }
        }
        attach(to: layer, enabled: true, onBackgroundClose: onBackgroundClose ?? {}, onUnavailable: onUnavailable ?? {})
        starting = true
        acknowledged = false
        HGTrace.log("pip 请求 possible=\(controller?.isPictureInPicturePossible ?? false) rate=\(layer.player?.rate ?? -1)")
        // 控制器早已建好（prepareManual）时立刻调：滑动返回马上要关页，等 100ms 画面层可能已被拆
        if controller?.isPictureInPicturePossible == true { controller?.startPictureInPicture() }
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            // 控制器刚建好时系统侧还没就绪：isPictureInPicturePossible 可能已是 true，
            // 但这时调 startPictureInPicture 会被静默拒绝（没有任何代理回调）。
            // 调用后等系统回应，没回应就隔半秒再调，最多 3 秒
            var lastCall = 0
            for tick in 1...30 {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                // 每轮复查开关：开窗中点关后绝不能再把窗开起来
                guard Self.userEnabled else { self.starting = false; return }
                if self.acknowledged || self.active { return }
                if self.controller?.isPictureInPictureActive == true {
                    // 窗其实已经开了、只是代理回调没到：同步状态，绝不能 invalidate 把窗停掉只剩声音
                    self.acknowledged = true; self.starting = false; self.active = true
                    if self.detached { self.shrinkKeeper() }
                    return
                }
                if let c = self.controller, c.isPictureInPicturePossible, tick - lastCall >= 5 {
                    lastCall = tick
                    c.startPictureInPicture()
                }
            }
            guard let self, !Task.isCancelled, Self.userEnabled, !self.acknowledged, !self.active else { return }
            HGTrace.log("pip 系统未响应，放弃")
            // 复位 starting（不复位之后再开都会被忽略），但不 invalidate：
            // 控制器留着，自动 PiP 还能用；detached 的则通知会话真正停掉，别只剩声音
            self.starting = false
            if self.detached {
                self.detached = false
                self.releaseKeeper(removeSurface: true)
                self.onDetachedClosed?()
            }
        }
    }

    /// 系统已经接手这次启动（收到 willStart / didStart / failed 任一回调）
    private var acknowledged = false

    func returnToInline() {
        fallbackTask?.cancel()
        if active || starting {
            restoring = true
            controller?.stopPictureInPicture()
        }
    }

    func invalidate() {
        fallbackTask?.cancel()
        resumeTask?.cancel(); resumeTask = nil
        didStartAt = nil
        rateObservation?.invalidate(); rateObservation = nil
        possibleObservation?.invalidate()
        possibleObservation = nil
        generation = UUID()
        if canStart { canStart = false }
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        controller?.delegate = nil
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller = nil
        layer = nil
        enabled = false
        starting = false
        restoring = false
        acknowledged = false
        detached = false
        releaseKeeper(removeSurface: true)
        if active { active = false }
    }

    /// 会话真正结束时调用：停小窗、撤 keeper、作废控制器，不留孤儿小窗 / 孤儿声音
    func teardown() {
        fallbackTask?.cancel()
        if active || starting { controller?.stopPictureInPicture() }
        invalidate()
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        // 只增不减：willStart 可能晚于退后台暂停，此时 rate 已归零，
        // 直接覆盖会把 attach/start 时捕获的「在放」冲掉（进窗暂停+回全屏不续播）
        if let p = controller.playerLayer.player,
           p.rate > 0 || p.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            wasPlayingBeforePiP = true
            if p.rate > 0 { rateBeforePiP = p.rate }
        }
        userPausedInPiP = false
        acknowledged = true
        starting = true
        restoring = false
        if !Self.userEnabled {
            // 显示关：系统自动开窗与关开关竞态时立刻停掉，不让它开起来
            fallbackTask?.cancel(); fallbackTask = nil
            if !detached { restoring = true }
            controller.stopPictureInPicture()
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        acknowledged = true
        starting = false
        active = true
        didStartAt = Date()
        // 小窗里播到集尾不自动暂停：暂停那一下系统小窗会亮出大播放键（抖多 B256 同款）。
        // 集尾由 HGPlaybackSession 决定接下一集还是收尾，会马上接着放 / 自己停
        controller.playerLayer.player?.actionAtItemEnd = .none
        fallbackTask?.cancel()
        if detached { installKeeperIfNeeded(); shrinkKeeper() }
        HGTrace.log("pip 已开始 wasPlaying=\(wasPlayingBeforePiP) rate=\(controller.playerLayer.player?.rate ?? -1)")
        // 进窗前在放、小窗却被入口过渡/退后台策略暂停：立刻续播，别让小窗停在播放键。
        // 0.5 秒后再查一次，覆盖 didStart 之后才到的暂停（fallback/音频交还/keeper 换层）
        if wasPlayingBeforePiP, Self.userEnabled, let p = controller.playerLayer.player {
            if p.timeControlStatus == .paused { p.playImmediately(atRate: rateBeforePiP) }
            resumeTask?.cancel()
            resumeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, self.active, !self.restoring,
                      self.wasPlayingBeforePiP, !self.userPausedInPiP, Self.userEnabled,
                      let player = self.controller?.playerLayer.player,
                      player.timeControlStatus == .paused else { return }
                HGTrace.log("pip 入口被暂停，续播")
                player.playImmediately(atRate: self.rateBeforePiP)
            }
        }
        #if DEBUG
        HGLog.log("DDPIP started")
        #endif
        // 跟踪小窗内手动暂停：回全屏时以此为准，不靠 wasPlayingBeforePiP 误续播。
        // restoring 后系统暂停不算用户暂停（restoring 守卫）；缓冲 waiting 不算暂停。
        rateObservation?.invalidate()
        if let p = controller.playerLayer.player {
            rateObservation = p.observe(\.rate, options: [.new]) { [weak self] player, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.active, !self.restoring else { return }
                    if player.rate > 0 { self.userPausedInPiP = false }
                    else if player.timeControlStatus == .paused {
                        // 入口 0.8 秒内的暂停是过渡误伤，不算用户在小窗里点暂停，
                        // 否则 latch 住后回全屏也不续播
                        if let t = self.didStartAt, Date().timeIntervalSince(t) < 0.8 { return }
                        self.userPausedInPiP = true
                    }
                }
            }
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        acknowledged = true
        HGTrace.log("pip 启动失败 \(error.localizedDescription)")
        starting = false
        active = false
        didStartAt = nil
        resumeTask?.cancel(); resumeTask = nil
        if detached {
            // 滑动返回后小窗没开起来：通知会话真正停掉，绝不留「没画面只剩声音」
            detached = false
            releaseKeeper(removeSurface: true)
            onDetachedClosed?()
            return
        }
        if !allowsAutomaticStart { Task { @MainActor [weak self] in self?.invalidate() } }
        #if DEBUG
        HGLog.log("DDPIP failed \(error.localizedDescription)")
        #endif
        if UIApplication.shared.applicationState == .background { onUnavailable?() }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        starting = false
        active = false
        didStartAt = nil
        resumeTask?.cancel(); resumeTask = nil
        if controller.playerLayer.player?.actionAtItemEnd == AVPlayer.ActionAtItemEnd.none {
            controller.playerLayer.player?.actionAtItemEnd = .pause
        }
        defer { if !allowsAutomaticStart { Task { @MainActor [weak self] in self?.invalidate() } } }
        #if DEBUG
        HGLog.log("DDPIP stopped restoring=\(restoring)")
        #endif
        rateObservation?.invalidate(); rateObservation = nil
        let wasDetached = detached
        if restoring {
            detached = false
            releaseKeeper(removeSurface: false)   // 画面层已被重新打开的播放页接走，只撤空壳
            if userPausedInPiP { onRestorePaused?() }
            else if wasPlayingBeforePiP { onRestore?() }
        } else if wasDetached {
            // 用户在主界面关掉小窗（或开关关掉）：会话真正停止，不留声音
            detached = false
            releaseKeeper(removeSurface: true)
            onDetachedClosed?()
        } else if UIApplication.shared.applicationState == .background {
            onBackgroundClose?()
        }
        restoring = false
        wasPlayingBeforePiP = false   // 本次进窗状态已消费，下次 attach/start 重新捕获
        userPausedInPiP = false
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        if detached {
            // 播放页早已关掉（滑动返回主界面）：先让会话把播放页重新打开，再回 completion，
            // 否则系统找不到要恢复的界面，小窗消失、声音却还在
            let handled = onRestoreRequest?() ?? false
            restoring = handled
            if handled {
                // 给 SwiftUI 一拍把播放页重新打开、画面层接回去，再让系统收窗动画落到页内
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { completionHandler(true) }
            } else {
                completionHandler(false)
            }
            return
        }
        restoring = true
        // The same video page remains mounted in the same NavigationStack.
        completionHandler(true)
    }
}
