import SwiftUI
import AVKit
import MediaPlayer
import Observation

struct HGPlayerRequest: Identifiable {
    let id = UUID()
    let series: HGSeries
    let episodes: [HGEpisode]
    let index: Int
    let startAt: Double
    /// 专辑架盒面正在放的那台播放器：播放页直接接过来用（同一台播放器，不重新装片源），退出时还给专辑架
    var handoff: HGPlayerHandoff? = nil
    /// 从专辑架点进来的：关掉时把播放器还给盒面接着放（盒面没在放、点进来是新起的也一样）
    var fromShelf = false
    /// NAS / 影视接口的片：地址现取，进度记回各自那边
    var external: HGExternalPlayback? = nil
}

/// 自动播放下一集（设置 → 播放与沉浸，默认开）：所有页面生效，含推荐页与画中画。
/// 同一会话内切下一集，播放器/画面层不变，小窗不消失
enum HGAutoNextEpisode {
    static let key = "hg.autoNextEpisode.v1"
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) == nil
            || UserDefaults.standard.bool(forKey: key)
    }
}

/// 专辑架盒面 ↔ 播放页共用的一台播放器
struct HGPlayerHandoff {
    let vid: String
    let player: AVPlayer
    let item: AVPlayerItem
    let output: AVPlayerItemVideoOutput
    let asset: AVURLAsset
    let loader: HGStreamLoader?
}

/// 一部剧的播放会话：当前集、预载、断点、倍速、弹幕、锁屏信息。
/// 只有一个 AVPlayer —— 竖滑翻页时换 item，避免多个解密文件同时占内存。
/// 音频会话全进程只激活一次
@MainActor enum HGAudioSession {
    private static var done = false
    static func activate() {
        guard !done else { return }
        done = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        HGAudioKeepAlive.start()
    }
    /// 退出 App（没开听书、没在画中画）：交还音频会话、清掉锁屏 / 灵动岛的「正在播放」，
    /// 否则系统会把刚暂停的会话当成还在放，灵动岛闪一下播放图标
    static func releaseForBackground() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        HGAudioKeepAlive.release()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        done = false
    }
}

/// 锁屏 / 控制中心 / 灵动岛的「正在播放」卡片开关（设置里可关，默认开）。
/// 关掉后不再登记播放信息和远程按键，系统就不会把本 App 当成正在播放的媒体，灵动岛不弹播放图标。
enum HGNowPlaying {
    static let key = "hg.nowPlayingCard.v1"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}

/// 屏幕常亮（放视频时不能到了自动锁屏时间就息屏）：按「理由」计数，
/// 有任何一个理由（在放视频 / 投屏中 / 装电视版）就不自动锁屏，全部撤掉才恢复系统息屏。
/// 各处只登记自己的理由，不直接写 isIdleTimerDisabled——不然一处关掉会把别处的常亮一起关了。
@MainActor enum HGScreenAwake {
    private static var reasons = Set<String>()
    static func set(_ reason: String, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        let want = !reasons.isEmpty
        guard UIApplication.shared.isIdleTimerDisabled != want else { return }
        UIApplication.shared.isIdleTimerDisabled = want
        HGTrace.log("screen 常亮=\(want) \(reasons.sorted())")
    }
}

/// 仅在前台为蓝牙输出保留静音音轨，避免换集时重连。切离蓝牙或进入后台时停掉引擎。
@MainActor enum HGAudioKeepAlive {
    private static var engine: AVAudioEngine?
    private static var observers: [NSObjectProtocol] = []
    /// 只在前台保活：进后台一律停（听书模式下后台换集慢一点无所谓，不能让静音引擎把 App 一直吊在后台耗电）
    private static let lifecycle: [NSObjectProtocol] = {
        let nc = NotificationCenter.default
        return [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { stop() }
            },
            nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { reconcileRoute() }
            },
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { _ in
                Task { @MainActor in reconcileRoute() }
            },
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { n in
                let ended = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue
                if ended { Task { @MainActor in reconcileRoute() } }
            },
        ]
    }()
    private static var wanted = false

    private static var canRun: Bool {
        guard wanted, UIApplication.shared.applicationState != .background else { return false }
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            switch $0.portType {
            case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: return true
            default: return false
            }
        }
    }

    private static func reconcileRoute() {
        if canRun { start() }
        else if engine != nil { stop() }
    }

    static func start() {
        _ = lifecycle
        wanted = true
        guard canRun else { return }
        if let engine { if !engine.isRunning { try? engine.start() }; return }
        let e = AVAudioEngine()
        let fmt = e.outputNode.inputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else { return }
        let src = AVAudioSourceNode(format: fmt) { silence, _, _, abl in
            for b in UnsafeMutableAudioBufferListPointer(abl) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            silence.pointee = true
            return noErr
        }
        e.attach(src)
        e.connect(src, to: e.mainMixerNode, format: fmt)
        guard canRun else { return }
        do { try e.start() } catch { return }
        engine = e
        let nc = NotificationCenter.default
        // 输出格式变化后重建引擎，不在音频配置回调中同步拆除。
        observers = [
            nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak e] _ in
                Task { @MainActor in
                    guard let e, engine === e else { return }
                    stop()
                    reconcileRoute()
                }
            },
        ]
    }

    /// 交还音频会话时：停掉且回前台前不再自动拉起（等播放器重新 activate）
    static func release() { wanted = false; stop() }

    static func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine?.stop()
        engine = nil
    }
}

@MainActor @Observable
final class HGPlaybackSession {
    /// 本季播完接下一季时在同一会话内换掉：播放器/画面层/PiP 控制器不变，小窗不消失
    private(set) var series: HGSeries
    private(set) var episodes: [HGEpisode]
    let external: HGExternalPlayback?
    /// 片子自带的字幕 / 音轨（只有我的片源会读）
    private(set) var subtitles: AVMediaSelectionGroup?
    private(set) var audios: AVMediaSelectionGroup?
    private(set) var subtitle: AVMediaSelectionOption?
    private(set) var audio: AVMediaSelectionOption?
    private var externalObs2: NSKeyValueObservation?
    private(set) var index: Int
    /// 当前集的播放器。DouDuo 同款：下一集提前开好自己的播放器（standby）挂在它那一页上，
    /// 滑过去只是把它「转正」，画面层和环境光都不拆不装；滑走的那集留着当 previous，往回滑那页还是它的画面
    private(set) var player = AVPlayer()
    struct Slot {
        let vid: String
        let player: AVPlayer
        let item: AVPlayerItem
        let output: AVPlayerItemVideoOutput
        let asset: AVURLAsset
        let loader: HGStreamLoader?
    }
    /// 下一集（index + 1）预备好的播放器：已装好片源、停在第 0 秒
    private(set) var standby: Slot?
    /// 上一集（index - 1）的播放器：停在离开时的画面
    private(set) var prevSlot: Slot?
    /// 回收下来的空播放器，下次备下一集时复用
    private var spare: AVPlayer?
    /// 画面层已经出了第一帧的播放器
    private var readyPlayers = Set<ObjectIdentifier>()

    /// 这一页挂哪个播放器：当前集 / 预备好的下一集 / 刚滑走的上一集；其余页没有
    func slot(for i: Int) -> (player: AVPlayer, output: AVPlayerItemVideoOutput?)? {
        guard episodes.indices.contains(i) else { return nil }
        if i == index { return (player, videoOutput) }
        if i == index + 1, let s = standby, s.vid == episodes[i].vid { return (s.player, s.output) }
        if i == index - 1, let s = prevSlot, s.vid == episodes[i].vid { return (s.player, s.output) }
        return nil
    }
    func isDisplayReady(_ i: Int) -> Bool {
        guard let s = slot(for: i) else { return false }
        return readyPlayers.contains(ObjectIdentifier(s.player))
    }

    var status: String?
    var failed: String?
    var isPlaying = false
    /// 用户自己点了暂停（切集途中播放器短暂停着不算）：暂停键 / 极简模式的标题只看这个，滑动时不会闪出来
    private(set) var userPaused = false
    var position: Double = 0
    var duration: Double = 0
    var videoAspect: Double = 9.0 / 16.0
    /// 当前这集实际放的清晰度（短边像素，0 = 不知道）和这集有哪些档
    private(set) var playingTier = 0
    private(set) var availableTiers: [Int] = []
    var danmaku: [DYDanmaku] = []
    var danmakuNotice: String?
    var clock = DYDanmakuClock()
    @ObservationIgnored let danmakuCarry = DYDanmakuCarry()
    var lockedBoost = false
    /// 官方统计（App 详情接口）：本剧追剧数 / 播放量，每集评论数 / 点赞数
    var stats: HGSeriesStats?
    var seekPreviewImage: UIImage?
    private var imageGenerator: AVAssetImageGenerator?
    private var lastPreviewAt = Date.distantPast
    var boosting = false
    let pip = DYPictureInPicture()
    /// 环境光取帧输出：建 item 时（起播前）就挂上。起播后再给 item 加 VideoOutput 会让播放管线重建（画面顿一下、往前跳）
    private(set) var videoOutput: AVPlayerItemVideoOutput?

    private var startAt: Double
    private var loadTask: Task<Void, Never>?
    private var danmakuTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var externalObs: NSKeyValueObservation?
    /// 当前播放器在放（含缓冲）→ 屏幕常亮；换播放器时重挂
    private var awakeObs: NSKeyValueObservation?
    private var awakeKey: String { "play-\(ObjectIdentifier(self).hashValue)" }
    private var endObserver: NSObjectProtocol?
    private var lastSaved = Date.distantPast
    private let library = HGLibrary.shared

    /// 推荐流：每部只放第 1 集；放完交给推荐流翻下一部，不记观看历史、不预载本剧第 2 集
    let feedMode: Bool
    var onFeedEnd: (() -> Void)?
    /// 整季最后一集放完（非推荐流）：播放页用它去接下一季
    var onSeriesEnd: (() -> Void)?
    /// 推荐页被切走 / 推了详情：加载完成也先别出声
    private(set) var suspended = false
    /// 首帧已解好（预热完成或已开播）
    private(set) var frameReady = false
    /// 画面层已经出了本集第一帧（AVPlayerLayer.isReadyForDisplay）：之前一直盖着首帧海报，不黑屏
    var displayReady: Bool { readyPlayers.contains(ObjectIdentifier(player)) }
    func setDisplayReady(_ r: Bool, for p: AVPlayer) {
        let id = ObjectIdentifier(p)
        if r {
            if !readyPlayers.contains(id) { readyPlayers.insert(id) }
            // 播放页这块出画面了：盒面那块可以撤了
            if p === player { HGShelfPreview.shared.dropLinger(p) }
        }
        else if readyPlayers.contains(id) { readyPlayers.remove(id) }
    }
    /// 后面几集的首帧（vid → 图）：滑动途中相邻页直接显示真画面，转正后第一帧解出来之前也先盖着它
    private(set) var posters: [String: UIImage] = [:]
    /// 首帧海报做的环境光（和实时环境光同一套处理）：滑过来那一页先用它，衔接不黑边、不跳色
    var ambientSeeds: [String: UIImage] = [:]
    private var aheadTask: Task<Void, Never>?
    /// 往后预下几集：只备 1 集时连滑两下就得等下载
    private static let aheadCount = 2
    private var primeObs: NSKeyValueObservation?

    /// 同一次「点播放」（同一个 request）只建一个会话：横竖屏切换时 SwiftUI 可能把播放页重建一遍，
    /// 重建后的页拿回同一个会话接着放，不会从 request 的起点重新开始
    private static var live: [UUID: HGPlaybackSession] = [:]
    static func session(for r: HGPlayerRequest) -> HGPlaybackSession {
        if let s = live[r.id] { return s }   // 父视图每次刷新都会走到这里，别写日志
        let s = HGPlaybackSession(r)
        live[r.id] = s
        return s
    }
    private var requestID: UUID?
    /// 原始请求：滑动返回主界面进小窗后，点小窗回全屏靠它把播放页重新打开（同一会话接着放）。
    /// 接下一季时换成新季的请求，回全屏打开的是新季而不是已播完的旧季
    private var request: HGPlayerRequest

    init(_ r: HGPlayerRequest, feedMode: Bool = false) {
        request = r
        requestID = feedMode ? nil : r.id
        self.feedMode = feedMode
        external = r.external
        series = r.series; episodes = r.episodes
        // 请求下标可能负数 / 超界（详情刷新集数变少、旧断点）：夹回合法范围，空集时 index=0 靠 currentEpisode 兜底
        index = r.episodes.isEmpty ? 0 : min(max(r.index, 0), r.episodes.count - 1)
        startAt = r.startAt
        // 从专辑架点进来：盒面那台播放器当作「预备好的当前集」，start 时直接转正接着放
        if !feedMode, let h = r.handoff, r.episodes.indices.contains(r.index), r.episodes[r.index].vid == h.vid {
            standby = Slot(vid: h.vid, player: h.player, item: h.item, output: h.output, asset: h.asset, loader: h.loader)
            h.player.automaticallyWaitsToMinimizeStalling = false
            h.player.isMuted = false
            returnsToShelf = true
        }
        if !feedMode && r.fromShelf { returnsToShelf = true }
        player.automaticallyWaitsToMinimizeStalling = false
        player.allowsExternalPlayback = true
        externalObs = player.observe(\.isExternalPlaybackActive, options: [.new]) { p, _ in
            HGTrace.log("cast 系统投屏 active=\(p.isExternalPlaybackActive)")
        }
        watchAwake()
        attachObservers()
        HGSleepTimer.shared.register(self)
    }
    private var bgObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var fgObserver: NSObjectProtocol?
    /// 失去前台那一刻因为要退出而先停的：没真进后台（只拉了控制中心 / 通知）就接着放
    private var pausedOnResign = false

    private func addTimeObserver() {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }

    private func attachObservers() {
        // 自动 PiP 被系统拒绝 / 小窗在后台被关：退回暂停策略，别变后台纯音频
        let pipFallback: () -> Void = { [weak self] in
            // detached 小窗独立续播中：fallback 不许暂停它（关窗走 onDetachedClosed 停会话）
            guard let self, !self.stopped, !self.suspended, !HGBackgroundPlayback.enabled,
                  !self.pip.active, !self.pip.starting, !self.pip.detached else { return }
            self.pausedOnResign = false
            self.pauseForBackground()
            // 另一会话正活跃（远程命令归它）时不交还全局音频，别把它的声音/锁屏卡一起掐掉
            if self.isRemoteOwner || Self.remoteOwner == nil { HGAudioSession.releaseForBackground() }
        }
        pip.onUnavailable = pipFallback
        pip.onBackgroundClose = pipFallback
        pip.onRestorePaused = { [weak self] in
            guard let self, !self.stopped else { return }
            self.isPlaying = false
            self.userPaused = true
            self.clock.userToggle(self.position, playing: false, rate: Double(self.effectiveRate))
        }
        pip.onDetachedClosed = { [weak self] in
            // 主界面关掉小窗 / 小窗没开起来：真正停掉会话，绝不留「没画面只剩声音」
            guard let self, !self.stopped else { return }
            self.stop()
        }
        pip.onRestoreRequest = { [weak self] in
            guard let self, !self.stopped else { return false }
            if self.feedMode {
                HGRootRouter.shared.go(.feed)
            } else if HGRootRouter.shared.player == nil {
                HGRootRouter.shared.player = self.request   // 同 id 拿回同一会话，进度 / 集数都在会话里
            }
            return true
        }
        pip.onRestore = { [weak self] in
            // 进窗前在放就续播：userPaused 可能被入口退后台暂停误置，不能 latch 住回全屏。
            // 用户真在小窗/锁屏暂停过时 userPausedInPiP=true，仍不误续播
            guard let self, !self.stopped, !self.suspended, !self.pip.userPausedInPiP,
                  self.pip.wasPlayingBeforePiP || !self.userPaused else { return }
            self.userPaused = false
            self.pausedOnResign = false
            self.claimRemoteCommands()   // 小窗恢复播放的会话重新成为远程命令/音频的唯一主人
            HGAudioSession.activate()
            self.player.playImmediately(atRate: self.effectiveRate)
            self.isPlaying = true
            self.clock.userToggle(self.position, playing: true, rate: Double(self.effectiveRate))
        }
        addTimeObserver()
        // 建会话不抢远程命令/音频：预热会话 init 时 suspended 还是 false，
        // 在这里挂会把当前会话的锁屏按键清掉。成为当前会话时（start/resume/用户点播）再 claim
        // scenePhase 在 fullScreenCover 里偶尔不回调：UIKit 通知兜底
        let nc = NotificationCenter.default
        if bgObserver == nil {
            bgObserver = nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    // 只有当前/活跃会话（或自己的小窗）处理进后台；挂起/旧会话不抢 PiP、不交还别人的音频
                    let mine = self.isRemoteOwner || self.pip.active || self.pip.starting || self.pip.detached
                    if mine, !self.suspended { self.pip.didEnterBackground() }
                    guard !HGBackgroundPlayback.enabled, !self.pip.keepsPlaybackOnExit else { return }
                    self.pausedOnResign = false
                    if self.isRemoteOwner {
                        self.pauseForBackground()
                        HGAudioSession.releaseForBackground()
                    } else if !self.suspended {
                        self.player.pause(); self.isPlaying = false   // 只停自己，不动全局音频/锁屏卡
                    }
                }
            }
        }
        // 退出就是退出：上滑回桌面的动画一开始（willResignActive）就停声音，不等动画放完才进后台
        // （之前在 didEnterBackground 才停，动画那半秒还在出声，灵动岛刷出播放图标）
        if resignObserver == nil {
            resignObserver = nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped, !HGBackgroundPlayback.enabled, !self.pip.keepsPlaybackOnExit,
                          !self.suspended else { return }
                    if self.player.timeControlStatus != .paused {
                        self.player.pause()
                        self.pausedOnResign = self.isRemoteOwner   // 非主人会话回来不许自己续播抢声
                    }
                    self.player.rate = 0
                    // 退出就关只对当前会话做：交还音频会话、撤掉「正在播放」，
                    // 系统不会再把它当后台音频，灵动岛不闪播放标志。旧会话不许清掉当前会话的
                    if self.isRemoteOwner {
                        MPNowPlayingInfoCenter.default().playbackState = .stopped
                        HGAudioSession.releaseForBackground()
                    }
                }
            }
        }
        if activeObserver == nil {
            activeObserver = nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    // 当前会话或小窗会话重新拿音频会话/续播；挂起和旧会话不许被前台通知唤醒。
                    // 小窗会话可能已被别的会话抢走远程主人身份，不能因此回前台不续播
                    guard !self.suspended, self.isRemoteOwner || self.pip.active || self.pip.detached
                    else { self.pausedOnResign = false; return }
                    if self.pip.active || self.pip.detached { self.claimRemoteCommands() }
                    HGAudioSession.activate()
                    guard self.pausedOnResign else { return }
                    self.pausedOnResign = false
                    // 只是拉了控制中心 / 来了通知横幅又回来：接着放（用户暂停过的不续）
                    if self.isPlaying, !self.userPaused { self.player.playImmediately(atRate: self.effectiveRate) }
                }
            }
        }
        if fgObserver == nil {
            fgObserver = nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    if self.pip.active || self.pip.starting || self.pip.detached { self.pip.didEnterForeground() }
                    if !self.suspended, self.isRemoteOwner { HGAudioSession.activate() }
                }
            }
        }
    }

    /// 当前集（安全版）：空集/下标越界回 nil，内部逻辑一律用它判空
    var currentEpisode: HGEpisode? { episodes.indices.contains(index) ? episodes[index] : nil }
    func episode(at i: Int) -> HGEpisode? { episodes.indices.contains(i) ? episodes[i] : nil }
    /// 界面展示用：越界退回占位集（vid 空）不崩；播放/记录路径不要用它当真集
    var episode: HGEpisode { currentEpisode ?? HGEpisode(vid: "", number: max(1, index + 1)) }
    var title: String { external != nil && episodes.count == 1 ? series.series_title : "\(series.series_title) · \(episodeName)" }
    var episodeName: String { external.flatMap { $0.names.indices.contains(index) ? $0.names[index] : nil } ?? "第 \(episode.number) 集" }
    var hasNext: Bool { index + 1 < episodes.count }
    var rate: Float { library.rate }
    var effectiveRate: Float { boosting || lockedBoost ? 2 : library.rate }

    private var started = false
    /// 播放器是从专辑架接过来的：关掉播放页时把当前这台还给专辑架接着放
    private var returnsToShelf = false
    private(set) var stopped = false
    private var pendingStop: Task<Void, Never>?
    private var playingBeforeHide = false

    /// 滑动返回主界面自动进小窗继续播。开关关 / 用户已暂停 / 不支持时返回 false，照常返回暂停
    @discardableResult
    func beginSwipeBackPiP() -> Bool {
        guard !stopped, !userPaused, !sleepHold, failed == nil else { return false }
        return pip.beginDetached()
    }

    /// 播放页消失：可能只是横竖屏切换时重建（马上又出现），先停声音，0.6 秒内没回来才真正停掉
    func hide() {
        playingBeforeHide = isPlaying
        // 小窗开着 / 正在开 / 已 detached 到主界面：不暂停、不排 stop、不交还专辑架。
        // 之前这里无条件 pause + 0.6 秒后 stop，正是「小窗消失、声音还在 / 播放被掐」的一条路径；
        // 画面层挪进窗口 keeper 保活，关小窗时 onDetachedClosed 才真正 stop
        if pip.active || pip.starting || pip.detached {
            pip.installKeeperIfNeeded()
            pendingStop?.cancel(); pendingStop = nil
            return
        }
        // 要交还专辑架的：不暂停（停一下再接着放会顿、会回退一截），盒面先别自己起播，等 0.6 秒后接手这台
        if returnsToShelf && !pip.active && !pip.starting {
            HGShelfPreview.shared.awaitingReturn = true
            // 记下关的这一刻放到哪：画面层一拆一挂，播放器会退回上一个关键帧重解（实测退 0.3~1 秒），盒面接回后按这个时间纠正
            HGShelfPreview.shared.expect(player.currentTime().seconds)
            // 真关了（不是转屏重建）：不等 0.6 秒，立刻交还盒面，中间不留空档
            if HGRootRouter.shared.player == nil {
                stop()
                return
            }
        } else {
            player.pause()
        }
        pendingStop?.cancel()
        pendingStop = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.pendingStop = nil
            self.stop()
        }
    }

    func start() {
        // 刚 hide 又回来（横竖屏切换重建播放页）：接着放，不重新装片源、不回到起点
        if let p = pendingStop {
            p.cancel(); pendingStop = nil
            HGShelfPreview.shared.awaitingReturn = false
            HGTrace.log("player 重新出现 ep\(index + 1) pos=\(Int(position))，接着放")
            claimRemoteCommands()
            if playingBeforeHide, !userPaused, !suspended { player.playImmediately(atRate: effectiveRate); isPlaying = true }
            return
        }
        if started, !stopped, player.currentItem != nil {
            HGTrace.log("player 已在放 ep\(index + 1) pos=\(Int(position))，不重载")
            claimRemoteCommands()   // 重新成为当前会话：远程命令拿回来（挂起时 claim 内部会挡）
            return
        }
        // 第二次 start（推荐页切 tab 回来）：从停下的位置接着放
        let resumeAt = started && position > 1 ? position : startAt
        HGTrace.log("player start ep\(index + 1) at=\(Int(resumeAt)) again=\(started)")
        stopped = false
        if started { attachObservers(); watchAwake() }   // stop() 已作废常亮观察器，重新开始时要重挂
        started = true
        claimRemoteCommands()   // 预热会话 start 前已被 suspend，claim 会挡掉，不抢当前会话按键
        load(index, at: resumeAt)
        guard series.source == .hongguo else { return }
        let sid = series.series_id
        Task { [weak self] in self?.stats = try? await HGAPI.stats(series: sid) }
    }

    var episodeStat: HGEpisodeStat? { guard let ep = currentEpisode else { return nil }; return stats?.episodes.first { $0.vid == ep.vid } }

    /// 拖动进度时的预览画面（DouDuo 同款：节流 0.15 秒取一帧）。本地明文文件，取帧很快。
    func requestPreview(_ t: Double) {
        guard let gen = imageGenerator, Date().timeIntervalSince(lastPreviewAt) > 0.15 else { return }
        lastPreviewAt = Date()
        gen.cancelAllCGImageGeneration()
        gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: t, preferredTimescale: 600))]) { [weak self] _, cg, _, result, _ in
            guard result == .succeeded, let cg else { return }
            let img = UIImage(cgImage: cg)
            Task { @MainActor in self?.seekPreviewImage = img }
        }
    }
    func endPreview() { seekPreviewImage = nil }

    /// 截当前画面（原尺寸，精确到帧），本地明文文件直接取
    func snapshot() async -> UIImage? {
        guard let asset = player.currentItem?.asset else { return nil }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let t = player.currentTime()
        guard let (cg, _) = try? await gen.image(at: t) else { return nil }
        return UIImage(cgImage: cg)
    }

    func go(to i: Int) {
        guard episodes.indices.contains(i), i != index else { return }
        if !autoAdvanceArmed { autoAdvancePending = false }   // 手动选集不继承片尾自动跳集
        claimRemoteCommands()   // 用户在这个会话里选集 = 它是当前会话
        external?.stopped(index, position: position)   // 先报停再存：反过来 NAS 会在停止后又收到一条进度
        save(force: true)
        lockedBoost = false
        sleepHold = false
        load(i, at: 0)
    }
    /// 片尾自动切集进行中：下一集锁定/取源失败时继续往后找可播的，不把小窗掐掉
    private var autoAdvancePending = false
    private var autoAdvanceArmed = false
    func next(auto: Bool = false) {
        guard hasNext else { return }
        autoAdvancePending = auto
        autoAdvanceArmed = auto
        go(to: index + 1)
        autoAdvanceArmed = false
    }
    func previous() { if index > 0 { go(to: index - 1) } }

    /// 本季最后一集播完接下一季第 1 集：同一会话换剧集表，播放器/画面层/PiP 不变。
    /// 旧做法是 stop 旧会话建新会话，stop 里的 pip.teardown 直接把小窗停掉（本季播完小窗消失）。
    /// 新季首集锁定/取源失败走 autoAdvancePending 继续往后找，不掐窗
    @discardableResult
    func continueNextSeason(series newSeries: HGSeries, episodes newEpisodes: [HGEpisode]) -> Bool {
        guard !stopped, external == nil, !newEpisodes.isEmpty else { return false }
        save(force: true, finished: true)
        for s in [standby, prevSlot].compactMap({ $0 }) { s.player.pause(); s.player.replaceCurrentItem(with: nil) }
        standby = nil; prevSlot = nil
        posters = [:]; ambientSeeds = [:]; stats = nil
        lockedBoost = false; sleepHold = false; returnsToShelf = false
        series = newSeries; episodes = newEpisodes
        let r = HGPlayerRequest(series: newSeries, episodes: newEpisodes, index: 0, startAt: 0)
        if let requestID, Self.live[requestID] === self { Self.live[requestID] = nil }
        request = r
        if !feedMode { requestID = r.id; Self.live[r.id] = self }
        claimRemoteCommands()
        autoAdvancePending = true
        HGTrace.log("player 同会话接下一季 \(newSeries.series_id) pip=\(pip.active || pip.starting || pip.detached)")
        load(0, at: 0)
        return true
    }

    /// 定时关闭触发后按住不放：片源加载完也不自动起播；用户自己点播放 / 换集才解除
    private var sleepHold = false
    var soundingOrLoading: Bool {
        // pausedOnResign：拉着控制中心时只是临时停住，回来会自动接着放
        !suspended && !stopped && (player.timeControlStatus != .paused || (pausedOnResign && isPlaying) || (status != nil && !userPaused))
    }

    func holdForSleep() {
        sleepHold = true
        pausedOnResign = false
        player.pause()
        isPlaying = false
        userPaused = true
        clock.userToggle(position, playing: false, rate: Double(effectiveRate))
        save(force: true)
        updateNowPlaying()
    }

    func togglePlay() {
        guard !stopped, !suspended else { return }   // 挂起会话不许被任何路径点播唤醒
        claimRemoteCommands()   // 用户点播/暂停的会话成为远程命令主人（挂起会话 claim 被挡）
        sleepHold = false
        if player.timeControlStatus == .paused { player.playImmediately(atRate: effectiveRate) } else { player.pause() }
        isPlaying = player.timeControlStatus != .paused
        userPaused = !isPlaying
        clock.userToggle(position, playing: isPlaying, rate: Double(effectiveRate))
    }

    func seek(to t: Double) {
        let target = max(0, min(duration, t))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        position = target
        clock.seek(target, playing: isPlaying, rate: Double(effectiveRate))
    }

    func setRate(_ r: Float) {
        library.rate = r
        applyRate()
    }

    func setBoost(_ on: Bool) { boosting = on; applyRate() }
    func lockBoost() { lockedBoost = true; applyRate() }
    func unlockBoost() { lockedBoost = false; applyRate() }

    private func applyRate() {
        if player.timeControlStatus != .paused { player.rate = effectiveRate }
        clock.sync(position, playing: isPlaying, rate: Double(effectiveRate))
        updateNowPlaying()
    }

    func retry() { sleepHold = false; load(index, at: position) }

    /// 换清晰度任务/代次：切集、重试、停止、再换档都会作废旧任务，
    /// 旧任务回来不许按旧集/旧暂停状态重载当前集（串集）
    private var qualityTask: Task<Void, Never>?
    private var qualityGen = 0

    /// 换清晰度：记住设置，当前这集从原进度按新档位重新加载；预备好的下一集 / 上一集也作废重备。
    /// 暂停中换档重载完仍暂停，不误续播
    func setQuality(_ q: HGQuality) {
        let old = HGQuality.current
        HGQuality.current = q
        guard q != old, let ep = currentEpisode else { return }
        let vid = ep.vid, epIndex = index, at = position
        HGTrace.log("quality \(old.title) → \(q.title) ep\(epIndex + 1) at=\(Int(at)) 当前 \(playingTier)P")
        // 新档位跟现在放的一样（比如这集没有低档、本来就是往上取的那档）：不用重下
        if let info = HGMediaCache.tierInfo(vid), info.wanted(q) == info.chosen, playingTier == info.chosen {
            HGTrace.log("quality 本集只有 \(info.tiers.map { "\($0)P" })，\(q.title) 仍放 \(info.chosen)P，不用重下"); return
        }
        qualityTask?.cancel()
        qualityGen += 1
        let gen = qualityGen
        qualityTask = Task { [weak self] in
            // 每一步 await 回来都校验：代次没变、没取消、还停在同一集同一 vid、会话没停
            @MainActor func stillValid(_ session: HGPlaybackSession) -> Bool {
                gen == session.qualityGen && !Task.isCancelled && !session.stopped
                    && session.index == epIndex && session.currentEpisode?.vid == vid
            }
            guard let self, stillValid(self) else { return }
            HGTrace.log("quality 作废缓存 \(vid)")
            guard await HGMediaCache.shared.invalidate(vid) else { HGTrace.log("quality 投屏中，这集不换"); return }   // 正在投屏的那集不换
            guard stillValid(self) else { HGTrace.log("quality 已切集/作废，旧任务不重载"); return }
            HGTrace.log("quality 已作废，重新加载 ep\(epIndex + 1) at=\(Int(self.position))")
            for slot in [self.standby, self.prevSlot].compactMap({ $0 }) {
                _ = await HGMediaCache.shared.invalidate(slot.vid)
                guard stillValid(self) else { return }   // standby 可能已是新集的，不许回收/清空
                self.recycle(slot.player)
            }
            guard stillValid(self) else { return }
            self.standby = nil; self.prevSlot = nil
            self.posters[vid] = nil
            // 暂停状态和进度都按回来这一刻的最新值：等待期间用户暂停了就不续播，播放中也不回退到旧进度
            let shouldPlay = !self.userPaused && !self.sleepHold
            self.load(epIndex, at: self.position, autoplay: shouldPlay, fromQuality: true)
            if self.qualityGen == gen { self.qualityTask = nil }
        }
    }

    private func refreshTier(_ vid: String) {
        let info = HGMediaCache.tierInfo(vid)
        playingTier = info?.chosen ?? 0
        availableTiers = info?.tiers ?? []
    }

    func suspend() {
        // 小窗里不挂起：推荐页切 tab / 推详情 / 开全集都会走到这里，挂起会把小窗声音掐掉、窗也被系统收掉
        guard !pip.active, !pip.starting, !pip.detached else { return }
        suspended = true
        pip.setAutomaticStartSuspended(true)   // 挂起会话的控制器不许抢自动 PiP
        player.pause()
        isPlaying = false
        clock.userToggle(position, playing: false, rate: Double(effectiveRate))
        teardownRemoteCommands()   // 挂起就撤远程命令：锁屏键不许唤醒挂起/旧会话（非主人时不动别人的）
    }

    /// 暂停的 AVPlayer 不会自己解第一帧：item 就绪后 preroll，滑过来直接是画面、马上能播
    private func prime(_ item: AVPlayerItem) {
        primeObs?.invalidate(); primeObs = nil
        let go: () -> Void = { [weak self] in
            guard let self, self.suspended, self.player.currentItem === item, self.player.rate == 0 else { return }
            // 不 preroll：真机实测 preroll 后起播，播到 1.25 秒必定跳回 0（预解的那段缓冲用完后管线重建）。
            // item 已 readyToPlay、画面层已挂上，起播只差解第一帧（几十毫秒）
            self.frameReady = true
        }
        if item.status == .readyToPlay { go(); return }
        primeObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            guard it.status == .readyToPlay else { return }
            Task { @MainActor in self?.primeObs?.invalidate(); self?.primeObs = nil; go() }
        }
    }

    func resumeIfSuspended() {
        guard suspended, !stopped else { return }
        suspended = false
        pip.setAutomaticStartSuspended(false)
        claimRemoteCommands()   // 转正/回前台的会话重新成为远程命令唯一主人
        updateNowPlaying()
        // 用户暂停过 / 定时关闭按住 / 加载失败 / 没片源：只解除挂起，不误续播
        guard player.currentItem != nil, failed == nil, !userPaused, !sleepHold else {
            isPlaying = false
            clock.userToggle(position, playing: false, rate: Double(effectiveRate))
            return
        }
        switchT0 = CACurrentMediaTime(); switchArmed = position < 0.05
        player.playImmediately(atRate: effectiveRate)
        isPlaying = true
        clock.userToggle(position, playing: true, rate: Double(effectiveRate))
    }

    /// 退出 App：没开听书模式、也不在画中画 → 停声音。回来不自动续播（和 DouDuo 一致，避免突然出声）。
    func pauseForBackground() {
        player.pause()
        isPlaying = false
        userPaused = true
        clock.userToggle(position, playing: false, rate: Double(effectiveRate))
        save(force: true)
    }

    func stop() {
        pendingStop?.cancel(); pendingStop = nil
        qualityTask?.cancel(); qualityTask = nil; qualityGen += 1
        stopped = true
        pip.teardown()   // 会话结束不留孤儿小窗 / 孤儿声音（detached 关窗走 onDetachedClosed 到这里）
        onSeriesEnd = nil
        if let requestID { Self.live[requestID] = nil }
        HGTrace.log("player stop ep\(index + 1) pos=\(Int(position))")
        awakeObs?.invalidate(); awakeObs = nil
        HGScreenAwake.set(awakeKey, false)
        externalObs2?.invalidate(); externalObs2 = nil
        external?.stopped(index, position: position)
        save(force: true)
        external?.onClose?()
        loadTask?.cancel(); danmakuTask?.cancel(); aheadTask?.cancel()
        primeObs?.invalidate(); primeObs = nil
        let handsBack = returnsToShelf && !pip.active && !pip.starting && player.currentItem != nil
        if !handsBack { player.pause(); HGShelfPreview.shared.awaitingReturn = false }
        for s in [standby, prevSlot].compactMap({ $0 }) { s.player.pause(); s.player.replaceCurrentItem(with: nil) }
        standby = nil; prevSlot = nil
        if feedMode { player.replaceCurrentItem(with: nil) }
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if returnsToShelf, !pip.active, !pip.starting, let ep = currentEpisode, let item = player.currentItem,
           let out = videoOutput, let asset = item.asset as? AVURLAsset {
            returnsToShelf = false
            HGShelfPreview.shared.adopt(seriesID: series.id,
                                        HGPlayerHandoff(vid: ep.vid, player: player, item: item, output: out,
                                                        asset: asset, loader: streamLoader))
        } else if handsBack {
            // 本该交还却没交成：别让它在后台继续出声
            player.pause(); HGShelfPreview.shared.awaitingReturn = false
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stallObserver = nil; stallTask?.cancel(); stallTask = nil
        for o in [bgObserver, resignObserver, activeObserver, fgObserver].compactMap({ $0 }) { NotificationCenter.default.removeObserver(o) }
        bgObserver = nil; resignObserver = nil; activeObserver = nil; fgObserver = nil
        // 只撤自己的：旧会话 stop 不许清掉当前会话的远程按键/锁屏卡（挂起会话若是主人也一样撤）
        teardownRemoteCommands()
    }

    // MARK: 加载

    private var switchT0: CFTimeInterval = 0
    private var switchArmed = false
    private func load(_ i: Int, at offset: Double, autoplay: Bool = true, fromQuality: Bool = false) {
        guard episodes.indices.contains(i) else {
            // 空集/负数/超界/刷新变少：不崩、不串到别的集，明确失败
            status = nil; failed = "暂无可播放的集数"; isPlaying = false; player.pause()
            return
        }
        if !fromQuality { qualityTask?.cancel(); qualityTask = nil; qualityGen += 1 }   // 切集作废待回来的换档任务
        switchT0 = CACurrentMediaTime()
        loadTask?.cancel()
        let from = index
        index = i; failed = nil; userPaused = !autoplay   // 暂停中换档重载：activate 看到 userPaused 就不续播
        position = 0; duration = 0; danmaku = []; danmakuNotice = nil; frameReady = false
        aheadTask?.cancel()
        clock = DYDanmakuClock()
        let vid = episodes[i].vid
        // 下一集 / 上一集的播放器已经挂在那一页上：直接转正，不重新装片源（滑动中画面不断、环境光不重来）
        if !feedMode, episodes[i].locked != true,
           let s = [standby, prevSlot].compactMap({ $0 }).first(where: { $0.vid == vid }) {
            // 画中画只认它启动时那块画面层（= 当前播放器）：换播放器会让小窗停在上一集、新一集在后台没画面被系统停掉。
            // 小窗期间不换播放器，把预备好的片源挪到当前播放器上放
            if pip.active || pip.starting {
                HGTrace.log("full ep\(i + 1) 画中画中，预备片源挪到当前播放器 from ep\(from + 1)")
                status = nil
                startAtForDanmaku = offset
                loadDanmaku(vid)
                adoptIntoCurrent(s)
                // item 不能跨播放器复用：同一个 asset 新建 item（已下好的数据照用）
                attach(s.asset, offset: offset)
                prefetchAhead(from: i)
                return
            }
            HGTrace.log("full ep\(i + 1) 转正（\(s.player === standby?.player ? "下一集" : "上一集")预备好的）from ep\(from + 1)")
            status = nil
            startAtForDanmaku = offset
            loadDanmaku(vid)
            swapIn(s, from: from)
            // 从专辑架接过来的：盒面画面拆掉、播放页画面挂上时播放器会退回关键帧，按接手这一刻的位置纠正
            let handT = player.currentTime().seconds
            let fromShelf = returnsToShelf && from == i && handT.isFinite && abs(handT - offset) < 1.5
            activate(item: s.item, output: s.output, asset: s.asset, offset: offset)
            if fromShelf { HGRewindGuard.arm(player, from: handT, tag: "进播放页") }
            prefetchAhead(from: i)
            return
        }
        HGTrace.log("full ep\(i + 1) 现装片源 from ep\(from + 1) pip=\(pip.active || pip.starting)")
        // 有首帧海报就先不出转圈（缓存命中时零点几秒就接上，转圈一闪而过就是「闪一下」）；0.6 秒还没好再显示
        status = posters[episodes[i].vid] == nil ? "正在获取片源…" : nil
        if status == nil {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard let self, self.index == i, !self.frameReady, self.failed == nil, self.player.currentItem == nil else { return }
                self.status = "正在加载…"
            }
        }
        // 小窗开着不先暂停、不拆 item（拆了小窗消失）；留上一集最后一帧，
        // 片源到了 activate 里直接换 item 起播，画面层/小窗不变
        let inPiP = pip.active || pip.starting || pip.detached
        if !inPiP { player.pause(); player.replaceCurrentItem(with: nil) }
        setDisplayReady(false, for: player)
        if episodes[i].locked == true {
            status = nil; failed = "本集在来源平台需要解锁，暂不能播放"
            if autoAdvancePending, hasNext { next(auto: true) }
            else if feedMode && !sleepHold && !userPaused && !inPiP { onFeedEnd?() }   // 小窗中翻下一部换会话会停窗，停在当前集
            else { autoAdvancePending = false; isPlaying = false; player.pause() }
            return
        }
        startAtForDanmaku = offset
        loadDanmaku(vid)
        if external != nil { loadExternal(i, at: offset, attempt: 0); return }
        loadTask = Task { [weak self] in
            do {
                // 边下边播：文件头一到就开播（HGStream.swift）；整集已在缓存就直接放本地文件
                let playable = try await HGMediaCache.shared.stream(for: vid) { phase in
                    Task { @MainActor in
                        guard let self, self.index == i, self.player.currentItem == nil, self.status != nil else { return }
                        switch phase {
                        case .resolving: self.status = "正在获取片源…"
                        case .downloading(let p): self.status = p > 0 ? "正在加载 \(Int(p * 100))%" : "正在加载…"
                        case .decrypting: self.status = "正在处理视频…"
                        }
                    }
                }
                guard let self, !Task.isCancelled, self.index == i else { return }
                switch playable {
                case .file(let file):
                    self.streamLoader = nil
                    self.attach(AVURLAsset(url: file), offset: offset)
                    self.prefetchAhead(from: i)
                case .stream(let job):
                    let loader = HGStreamLoader(job)
                    self.streamLoader = loader
                    self.attach(loader.makeAsset(), offset: offset)
                    self.prefetchAhead(from: i)
                }
            } catch {
                guard let self, !Task.isCancelled, self.index == i else { return }
                self.status = nil
                self.failed = error.localizedDescription
                // 片尾自动切集取源失败：继续往后找可播集，不掐小窗；没有了就停
                if self.autoAdvancePending, self.hasNext { self.next(auto: true) }
                // 推荐流：放不了的（只有 ByteVC2、要解锁、取源失败）直接跳下一部，不停在报错页；暂停中不跳
                else if self.feedMode && !self.sleepHold && !self.userPaused && !self.pip.active && !self.pip.starting && !self.pip.detached { self.onFeedEnd?() }
                else { self.autoAdvancePending = false; self.isPlaying = false; self.player.pause() }
            }
        }
    }

    // MARK: 我的片源

    /// 放不了就换下一个办法（NAS 重转 / 换线路），都不行才报错
    private func loadExternal(_ i: Int, at offset: Double, attempt: Int) {
        guard let external else { return }
        loadTask?.cancel()
        externalObs2?.invalidate(); externalObs2 = nil
        subtitles = nil; audios = nil; subtitle = nil; audio = nil
        status = "正在加载…"
        loadTask = Task { [weak self] in
            let url: URL
            do { url = try await external.resolve(i, attempt: attempt) } catch {
                guard let self, !Task.isCancelled, self.index == i else { return }
                self.status = nil; self.failed = error.localizedDescription; return
            }
            guard let self, !Task.isCancelled, self.index == i, !self.stopped else { return }
            self.player.automaticallyWaitsToMinimizeStalling = true
            self.attach(AVURLAsset(url: url), offset: offset)
            guard let item = self.player.currentItem else { return }
            self.status = "正在加载…"
            self.externalObs2 = item.observe(\.status, options: [.initial, .new]) { [weak self] it, _ in
                Task { @MainActor in
                    guard let self, self.player.currentItem === it else { return }
                    if it.status == .readyToPlay {
                        self.loadTask?.cancel()
                        if self.status == "正在加载…" { self.status = nil }
                        external.started(i, at: offset)
                        await self.loadTracks(it)
                    } else if it.status == .failed { self.externalFailed(i, offset, attempt, it.error) }
                }
            }
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, self.player.currentItem === item, item.status == .unknown else { return }
            self.externalFailed(i, offset, attempt, nil)
        }
    }

    private func externalFailed(_ i: Int, _ offset: Double, _ attempt: Int, _ error: Error?) {
        guard let external, index == i, !stopped else { return }
        let at = position > 1 ? position : offset
        HGTrace.log("source ep\(i + 1) 第 \(attempt + 1) 次放不了 \(error?.localizedDescription ?? "超时")")
        externalObs2?.invalidate(); externalObs2 = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        isPlaying = false
        if external.canRetry(i, attempt: attempt, timedOut: error == nil) { loadExternal(i, at: at, attempt: attempt + 1); return }
        position = at   // 点「重试」从这里接着放
        status = nil
        failed = error.map { "放不出来：\($0.localizedDescription)" } ?? "连接超时，这个地址现在没有响应"
    }

    private func loadTracks(_ item: AVPlayerItem) async {
        let s = try? await item.asset.loadMediaSelectionGroup(for: .legible)
        let a = try? await item.asset.loadMediaSelectionGroup(for: .audible)
        guard player.currentItem === item else { return }
        subtitles = s; audios = a
        subtitle = s.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
        audio = a.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
    }
    func pickSubtitle(_ o: AVMediaSelectionOption?) {
        guard let subtitles else { return }
        player.currentItem?.select(o, in: subtitles); subtitle = o
    }
    func pickAudio(_ o: AVMediaSelectionOption) {
        guard let audios else { return }
        player.currentItem?.select(o, in: audios); audio = o
    }

    /// 把预备好的播放器转正：旧的当前集变成 previous（停在原画面），更早的 previous 回收
    private func swapIn(_ s: Slot, from: Int) {
        let old = player
        old.pause()
        if let timeObserver { old.removeTimeObserver(timeObserver) }
        timeObserver = nil
        let wasStandby = s.player === standby?.player
        let oldSlot: Slot? = {
            guard let item = old.currentItem, let out = videoOutput, let asset = item.asset as? AVURLAsset,
                  episodes.indices.contains(from) else { return nil }
            return Slot(vid: episodes[from].vid, player: old, item: item, output: out, asset: asset, loader: streamLoader)
        }()
        if wasStandby {
            if let p = prevSlot { recycle(p) }
            prevSlot = oldSlot
            standby = nil
        } else {
            // 往回滑到上一集：原来的当前集正好是新的下一集
            if let st = standby { recycle(st) }
            standby = oldSlot.map { o in
                o.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                return o
            }
            prevSlot = nil
        }
        if oldSlot == nil { recycle(old) }
        player = s.player
        streamLoader = s.loader
        addTimeObserver()
        watchAwake()
    }

    /// 画中画期间切集：预备好的片源交给当前播放器放（画面层 / 小窗不变）。
    /// 上一集 / 下一集的备用播放器一并回收，切完由 prefetchAhead 重新备下一集
    private func adoptIntoCurrent(_ s: Slot) {
        // 小窗开着时不先暂停：暂停那一下系统小窗会亮出大播放键；activate 里换片后马上 playImmediately
        if !(pip.active || pip.starting) { player.pause() }
        for o in [standby, prevSlot].compactMap({ $0 }) { recycle(o) }
        standby = nil; prevSlot = nil
        setDisplayReady(false, for: player)
        streamLoader = s.loader
    }

    /// 只看当前这台播放器：在放 / 缓冲中 = 常亮；暂停、放完、被停 = 交还系统息屏
    private func watchAwake() {
        awakeObs?.invalidate()
        let key = awakeKey
        awakeObs = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] p, _ in
            let on = p.timeControlStatus != .paused
            Task { @MainActor in
                guard let self else { HGScreenAwake.set(key, false); return }   // 会话没了，别把常亮留下
                guard self.player === p, !self.stopped else { return }
                HGScreenAwake.set(key, on)
            }
        }
    }

    private func recycle(_ s: Slot) { recycle(s.player) }
    private func recycle(_ p: AVPlayer) {
        guard p !== player else { return }
        p.pause()
        p.replaceCurrentItem(with: nil)
        setDisplayReady(false, for: p)
        spare = p
    }

    /// 给下一集开好播放器：装好片源、停着不放，画面层挂在它那一页上会先解出第一帧
    private func prepareStandby(_ vid: String, playable: HGMediaCache.Playable) {
        guard !feedMode, episodes.indices.contains(index + 1), episodes[index + 1].vid == vid, standby?.vid != vid else { return }
        if let st = standby { recycle(st) }
        let loader: HGStreamLoader?
        let asset: AVURLAsset
        switch playable {
        case .file(let url): loader = nil; asset = AVURLAsset(url: url)
        case .stream(let job): let l = HGStreamLoader(job); loader = l; asset = l.makeAsset()
        }
        let item = AVPlayerItem(asset: asset)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(out)   // 环境光取帧输出：起播前就挂（起播后再挂会让管线重建）
        item.audioTimePitchAlgorithm = .timeDomain
        let p = spare ?? AVPlayer()
        spare = nil
        p.automaticallyWaitsToMinimizeStalling = false
        p.allowsExternalPlayback = true
        p.pause()
        p.replaceCurrentItem(with: item)
        standby = Slot(vid: vid, player: p, item: item, output: out, asset: asset, loader: loader)
        HGTrace.log("full ep\(index + 2) 播放器预备好")
    }

    /// 预下后面几集 + 取首帧海报（推荐流每部只放第 1 集，不预下）
    /// 边下边播后：海报只要下一集的文件头 + 第一帧那点数据就能出，不等整集；一集下完再下下一集，不跟正在看的抢带宽
    private func prefetchAhead(from i: Int) {
        aheadTask?.cancel()
        guard !feedMode, external == nil, episodes.indices.contains(i) else { return }
        let vids = episodes.dropFirst(i + 1).prefix(Self.aheadCount).filter { $0.locked != true }.map(\.vid)
        let keep = Set([episodes[i].vid] + vids)
        posters = posters.filter { keep.contains($0.key) }
        ambientSeeds = ambientSeeds.filter { keep.contains($0.key) }
        aheadTask = Task { [weak self] in
            // 下一集的播放器马上备（连续快速上滑，等 1.2 秒就永远赶不上）；再后面的才让本集先缓冲一会
            for (k, vid) in vids.enumerated() {
                if k == 1 { try? await Task.sleep(for: .milliseconds(800)) }
                // 取消只是不再等，缓存里的下载照常跑完
                guard !Task.isCancelled, let playable = try? await HGMediaCache.shared.stream(for: vid) else { return }
                guard !Task.isCancelled else { return }
                self?.prepareStandby(vid, playable: playable)
                await self?.preparePoster(vid, playable: playable)
                if case .stream(let job) = playable { _ = try? await job.finishedFile() }
            }
        }
    }

    private func preparePoster(_ vid: String, playable: HGMediaCache.Playable) async {
        guard posters[vid] == nil else { return }
        var loader: HGStreamLoader?
        let asset: AVURLAsset
        switch playable {
        case .file(let url): asset = AVURLAsset(url: url)
        case .stream(let job): let l = HGStreamLoader(job); loader = l; asset = l.makeAsset()
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1080, height: 1080)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        let got = try? await gen.image(at: .zero)
        withExtendedLifetime(loader) {}
        guard let (cg, _) = got, !Task.isCancelled else { return }
        posters[vid] = UIImage(cgImage: cg)
        ambientSeeds[vid] = await Task.detached(priority: .utility) { DYVideoAmbient.image(from: cg) }.value
    }

    /// 弹幕：等本集时长出来后一次拉完整集（核心里按 30 秒窗 + cursor 续页，每页 200 条）。
    private var danmakuVid = ""
    private var startAtForDanmaku: Double = 0

    private func loadDanmaku(_ vid: String) {
        danmakuTask?.cancel()
        danmakuVid = vid
        guard series.source == .hongguo else { danmakuNotice = external == nil ? "该来源没有弹幕" : nil; return }
        let sid = series.series_id
        danmakuTask = Task { [weak self] in
            // 时长：先等播放器给出（最多 8 秒），拿不到按 1 小时
            var dur = 0.0
            for _ in 0..<40 {
                guard let self, !Task.isCancelled else { return }
                if self.duration > 0 { dur = self.duration; break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            let durationMs = dur > 0 ? Int(dur * 1000) + 1000 : 3_600_000
            do {
                let r = try await HGAPI.danmaku(series: sid, vid: vid, startMs: 0, durationMs: durationMs)
                guard let self, !Task.isCancelled, self.danmakuVid == vid else { return }
                self.danmaku = r.items
                self.danmakuNotice = r.items.isEmpty ? "本集暂无弹幕" : nil
            } catch {
                guard let self, !Task.isCancelled, self.danmakuVid == vid else { return }
                self.danmakuNotice = "弹幕源暂不可用"
            }
        }
    }

    /// 边下边播时 AVURLAsset 对资源 delegate 是弱引用：播放器自己持有，换集时换掉
    private var streamLoader: HGStreamLoader?

    private func attach(_ asset: AVURLAsset, offset: Double) {
        let item = AVPlayerItem(asset: asset)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(out)
        item.audioTimePitchAlgorithm = .timeDomain
        activate(item: item, output: out, asset: asset, offset: offset)
    }

    /// 让 item 成为当前集开始放（新装的或预备好转正的都走这里）
    private func activate(item: AVPlayerItem, output out: AVPlayerItemVideoOutput, asset: AVURLAsset, offset: Double) {
        autoAdvancePending = false
        videoOutput = out
        if let ep = currentEpisode { refreshTier(ep.vid) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if HGSleepTimer.shared.episodeEnded() { self.stopAtEpisodeEnd(); return }
                // 自动播放下一集（默认开，所有页面含画中画）：同一会话切下一集，
                // 播放器/画面层不变，小窗不消失。手动暂停/挂起/已停不自动续
                let inPiP = self.pip.active || self.pip.starting || self.pip.detached
                if HGAutoNextEpisode.enabled, !self.userPaused, !self.suspended, !self.stopped {
                    if self.hasNext { self.next(auto: true); return }
                    // 本季最后一集、没有下一集：完整页接下一季（同会话换集，小窗不消失；
                    // 查不到/没有下一季时播放页只提示，小窗停在最后一帧等用户关/回全屏，不收窗）。
                    // 推荐页小窗中不翻下一部（翻页换会话会停小窗），同样停在最后一帧；
                    // 推荐页非小窗照常翻下一部
                    self.save(force: true, finished: true); self.isPlaying = false
                    self.player.pause()
                    if self.feedMode {
                        if !inPiP { self.onFeedEnd?() }
                    } else {
                        self.onSeriesEnd?()
                    }
                    return
                }
                // 开关关 / 手动暂停 / 挂起：停在最后一帧，不自动下一集、不接下一季、不翻推荐；
                // 小窗保留（actionAtItemEnd=.none，不暂停系统会亮大播放键，这里明确暂停）
                self.save(force: true, finished: true); self.isPlaying = false
                self.player.pause()
            }
        }
        watchStall(item)
        if player.currentItem !== item { player.replaceCurrentItem(with: item) }
        switchArmed = !suspended   // 预热的（挂起）等转正时再计时
        let gen = AVAssetImageGenerator(asset: item.asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 360, height: 360)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        imageGenerator = gen
        seekPreviewImage = nil
        Task { [weak self] in
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let r = size.applying(transform)
                if abs(r.height) > 1 { self?.videoAspect = Double(abs(r.width) / abs(r.height)) }
                // 没有清晰度记录的老缓存：按画面短边认档位（这集有哪些档不知道，留空）
                if self?.playingTier == 0, self?.player.currentItem?.asset === asset {
                    self?.playingTier = Int(min(abs(r.width), abs(r.height)).rounded())
                }
            }
        }
        // 接过来的播放器已经在这个位置附近了：不再 seek（seek 会卡一下）
        let now = player.currentTime().seconds
        if offset > 1, !(now.isFinite && abs(now - offset) < 1.5) {
            player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        status = nil
        if !suspended && (sleepHold || userPaused) {
            // 定时关闭按住 / 暂停中换清晰度重载：装好停在原进度，不误续播
            player.pause()
            isPlaying = false
            userPaused = true
            clock.begin(offset, playing: false, rate: Double(effectiveRate))
        } else if suspended {
            isPlaying = false
            clock.begin(offset, playing: false, rate: Double(effectiveRate))
            prime(item)
        } else {
            player.playImmediately(atRate: effectiveRate)
            isPlaying = true
            clock.begin(offset, playing: true, rate: Double(effectiveRate))
        }
        save(force: true)
        updateNowPlaying()
    }

    /// 看完指定集数：切到下一集停在开头（记录也落在下一集）；没有下一集就回到本集开头
    private func stopAtEpisodeEnd() {
        sleepHold = true
        if !feedMode && hasNext {
            save(force: true)
            lockedBoost = false
            load(index + 1, at: 0)
        } else {
            save(force: true, finished: true)
            seek(to: 0)
            holdForSleep()
        }
    }

    /// 边下边播时数据没跟上：automaticallyWaitsToMinimizeStalling=false 的播放器缓冲一空就自己停（rate 归 0）、
    /// 之后数据到了也不会自己接着放——画面定在那一帧、又不是用户暂停。这里接住卡顿：显示缓冲中，攒够几秒再接着放
    private var stallObserver: NSObjectProtocol?
    private var stallTask: Task<Void, Never>?

    private func watchStall(_ item: AVPlayerItem) {
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stallTask?.cancel(); stallTask = nil
        stallObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recoverStall(item) }
        }
    }

    private func recoverStall(_ item: AVPlayerItem) {
        guard player.currentItem === item, !stopped, !suspended, !userPaused, stallTask == nil else { return }
        let t0 = CACurrentMediaTime()
        HGTrace.log("player ep\(index + 1) 卡住 pos=\(Int(position)) 缓冲到 \(Int(bufferedEnd(item, at: position)))")
        status = "正在缓冲…"
        stallTask = Task { [weak self] in
            // 被 watchStall / stop 取消时那边已清空，别把新换上的任务清掉
            defer { if !Task.isCancelled { self?.stallTask = nil } }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                let done: () -> Void = { if self.status == "正在缓冲…" { self.status = nil } }
                guard self.player.currentItem === item, !self.stopped, !self.suspended, !self.userPaused,
                      self.pendingStop == nil else { done(); return }
                if item.status == .failed {
                    HGTrace.log("player ep\(self.index + 1) 卡住后加载失败 \(item.error?.localizedDescription ?? "-")")
                    done(); self.failed = "视频加载中断，请重试"; return
                }
                // 别处已经接着放了（用户点了播放 / 拖了进度）
                if self.player.timeControlStatus == .playing { done(); return }
                // 拉了控制中心 / 来了通知被先停的：回来时由 didBecomeActive 接着放，这里不抢
                guard !self.pausedOnResign,
                      UIApplication.shared.applicationState == .active || HGBackgroundPlayback.enabled else { continue }
                let pos = self.player.currentTime().seconds
                let dur = item.duration.seconds
                let need = dur.isFinite && dur > 0 ? min(3, max(0.3, dur - pos - 0.2)) : 3
                guard self.bufferedEnd(item, at: pos) - pos >= need || item.isPlaybackLikelyToKeepUp else { continue }
                HGTrace.log("player ep\(self.index + 1) 缓冲够了接着放 pos=\(Int(pos)) 等了 \(Int((CACurrentMediaTime() - t0) * 1000))ms")
                done()
                self.player.playImmediately(atRate: self.effectiveRate)
                self.isPlaying = true
                self.clock.sync(pos, playing: true, rate: Double(self.effectiveRate))
                return
            }
        }
    }

    /// 从 pos 起连续缓冲到哪一秒
    private func bufferedEnd(_ item: AVPlayerItem, at pos: Double) -> Double {
        item.loadedTimeRanges.map(\.timeRangeValue)
            .first { $0.start.seconds <= pos + 0.1 && $0.end.seconds > pos }
            .map { $0.end.seconds } ?? pos
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        if switchArmed && t > 0.05 {
            switchArmed = false
            HGTrace.log("\(feedMode ? "feed" : "full") ep\(index + 1) 起播 \(Int((CACurrentMediaTime() - switchT0) * 1000))ms")
        }
        if t > 0.05 && !frameReady { frameReady = true }
        position = t
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
        isPlaying = player.timeControlStatus != .paused
        clock.sync(t, playing: isPlaying, rate: Double(player.rate > 0 ? player.rate : effectiveRate))
        // 久看提醒只算真的在看的时间：退到后台听书不算，小窗算
        if player.timeControlStatus == .playing, !suspended, pip.active || UIApplication.shared.applicationState == .active {
            HGWatchCare.shared.watching()
        }
        save(force: false)
        if Int(t * 4) % 4 == 0 { updateNowPlaying() }
    }

    private func save(force: Bool, finished: Bool = false) {
        guard !feedMode, let ep = currentEpisode else { return }
        guard force || Date().timeIntervalSince(lastSaved) > 5 else { return }
        lastSaved = Date()
        if let external {
            // 还没放出来时位置是 0，记下去会冲掉原来的进度
            guard let item = player.currentItem, item.status == .readyToPlay, position > 0 else { return }
            external.progress(index, position: finished ? duration : position, duration: duration, paused: !isPlaying)
            return
        }
        let pos = finished ? 0 : (duration > 0 && position > duration - 2 ? 0 : position)
        library.record(series, episode: index, position: pos)
        if finished || (duration > 0 && position >= duration * 0.9) { library.markWatched(series.id, episode: index) }
        library.reportCloud(series, vid: ep.vid, episode: index, position: pos, force: force)
    }

    // MARK: 锁屏 / 控制中心

    private var remoteArmed = false
    /// 远程命令/锁屏卡的唯一主人：只有当前/活跃会话能注册。
    /// 预热、挂起、旧会话不许清掉或抢走当前会话的按键，锁屏键也只唤醒主人
    private static weak var remoteOwner: HGPlaybackSession?
    private var isRemoteOwner: Bool { Self.remoteOwner === self }

    /// 成为当前会话时调用（start 转正 / resume / 用户点播选集 / 小窗恢复）。
    /// 挂起或已停止的会话直接挡掉，预热会话因此抢不到
    private func claimRemoteCommands() {
        guard !suspended, !stopped else { return }
        if isRemoteOwner, remoteArmed { HGAudioSession.activate(); return }   // 已是主人不重复注册（远程 handler 里也会走到这）
        if let owner = Self.remoteOwner, owner !== self { owner.remoteArmed = false }
        Self.remoteOwner = self
        HGAudioSession.activate()
        setupRemoteCommands()
    }

    /// 撤掉自己的远程命令（suspend/stop 时）：非主人只清自己的标记，
    /// 不动当前会话的按键和锁屏卡
    private func teardownRemoteCommands() {
        remoteArmed = false
        guard isRemoteOwner else { return }
        Self.remoteOwner = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        let c = MPRemoteCommandCenter.shared()
        let all = [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.nextTrackCommand, c.previousTrackCommand, c.changePlaybackPositionCommand]
        all.forEach { $0.removeTarget(nil); $0.isEnabled = false }
    }

    /// 远程命令处理统一校验：只有主人且未挂起/未停止才执行，旧 handler 残留也唤不醒旧会话
    private func remoteAction(_ body: () -> Void) -> MPRemoteCommandHandlerStatus {
        guard isRemoteOwner, !suspended, !stopped else { return .commandFailed }
        body()
        return .success
    }

    private func setupRemoteCommands() {
        guard isRemoteOwner, !suspended, !stopped else { remoteArmed = false; return }
        let c = MPRemoteCommandCenter.shared()
        let all = [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.nextTrackCommand, c.previousTrackCommand, c.changePlaybackPositionCommand]
        all.forEach { $0.removeTarget(nil) }
        guard HGNowPlaying.enabled else {
            all.forEach { $0.isEnabled = false }
            remoteArmed = false
            return
        }
        all.forEach { $0.isEnabled = true }
        remoteArmed = true
        c.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.remoteAction { if self?.player.timeControlStatus == .paused { self?.togglePlay() } } ?? .commandFailed }
        }
        c.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.remoteAction { if self?.player.timeControlStatus != .paused { self?.togglePlay() } } ?? .commandFailed }
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.remoteAction { self?.togglePlay() } ?? .commandFailed }
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                self?.remoteAction { if self?.feedMode == true { self?.onFeedEnd?() } else { self?.next() } } ?? .commandFailed
            }
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.remoteAction { self?.previous() } ?? .commandFailed }
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            return MainActor.assumeIsolated { self?.remoteAction { self?.seek(to: e.positionTime) } ?? .commandFailed }
        }
    }

    private func updateNowPlaying() {
        guard !suspended, !stopped else { return }   // 预热/挂起/已停的别改锁屏信息
        // 没主人时活跃会话可接管（如详情会话停掉后回到原会话）；有主人时非主人绝不抢、不覆盖
        if Self.remoteOwner == nil { claimRemoteCommands() }
        guard isRemoteOwner else { return }
        guard HGNowPlaying.enabled else {
            if remoteArmed { setupRemoteCommands() }
            if MPNowPlayingInfoCenter.default().nowPlayingInfo != nil { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
            return
        }
        guard let ep = currentEpisode else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        if !remoteArmed { setupRemoteCommands() }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: external != nil ? title : "第 \(ep.number) 集",
            MPMediaItemPropertyAlbumTitle: series.series_title,
            MPMediaItemPropertyArtist: series.series_title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(effectiveRate) : 0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
