import SwiftUI
import QuartzCore

// MARK: - 抖音式实时弹幕引擎
//
// 抖音行为：
//   1. 长弹幕跑得快、短弹幕跑得慢（每条用固定的「过屏时长」，而不是固定速度）；
//   2. 字体大一点；
//   3. 快进/拖动：清空屏上弹幕，从新位置重新出；
//   4. 开头不卡。
//
// 原来的做法：把整条视频的弹幕一次性排好（预先算每条的轨道和出场时刻），渲染层按时钟去「查表」。
// 长视频的弹幕是分段到达的（30 秒一段），每到一段就整片重排一次、并把屏上所有图层清掉重放，
// 于是开头几秒（各段陆续到达时）弹幕一跳一跳、一卡一卡。
//
// 现在改成实时调度（跟抖音一样）：
//   - 只维护「此刻在屏上的弹幕」。每帧看下一条该出场的弹幕，找一条右侧已腾出空位的轨道放进去；
//   - 新数据到了只是并入「待出场队列」，不影响已经在飞的弹幕；
//   - 每条一旦出场，它自己的起点和速度就固定，位置 = 起点 - (now - 出场时刻) × 自己的速度，绝不回头修；
//   - 跳转/暂停后重新开始就清屏，从当前时间往后排。

enum DYDanmakuStyle {
    /// 字号：设置里可选 小 15 / 中 17（默认，抖音大一号）/ 大 20；轨道高 = 字号 + 15
    static let fontKey = "hg.danmaku.font.v1"
    static let opacityKey = "hg.danmaku.opacity.v1"
    static let colorKey = "hg.danmaku.color.v1"

    /// 弹幕颜色：默认白 / 七彩预设 / 七彩渐变（借鉴 DYKiller：一条弹幕内红橙黄绿青蓝紫横向渐变，逐字变色）
    enum ColorChoice: String, CaseIterable, Identifiable {
        case white, red, orange, yellow, green, cyan, blue, purple, rainbow
        var id: String { rawValue }
        var title: String {
            switch self {
            case .white: "默认白"; case .red: "红"; case .orange: "橙"; case .yellow: "黄"
            case .green: "绿"; case .cyan: "青"; case .blue: "蓝"; case .purple: "紫"; case .rainbow: "七彩渐变"
            }
        }
        var uiColor: UIColor {
            switch self {
            case .white: .white
            case .red: UIColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)
            case .orange: UIColor(red: 1, green: 0.58, blue: 0, alpha: 1)
            case .yellow: UIColor(red: 1, green: 0.84, blue: 0.04, alpha: 1)
            case .green: UIColor(red: 0.2, green: 0.85, blue: 0.35, alpha: 1)
            case .cyan: UIColor(red: 0.1, green: 0.85, blue: 0.9, alpha: 1)
            case .blue: UIColor(red: 0.25, green: 0.55, blue: 1, alpha: 1)
            case .purple: UIColor(red: 0.7, green: 0.4, blue: 1, alpha: 1)
            case .rainbow: Self.rainbowPalette[0]
            }
        }
        /// DYKiller 固定彩虹色序（DKColorSchemePalette rainbow）：红橙黄绿青蓝紫
        static let rainbowPalette: [UIColor] = [
            UIColor(red: 1, green: 0, blue: 0, alpha: 1),          // #FF0000
            UIColor(red: 1, green: 0.5, blue: 0, alpha: 1),        // #FF8000
            UIColor(red: 1, green: 1, blue: 0, alpha: 1),          // #FFFF00
            UIColor(red: 0, green: 1, blue: 0, alpha: 1),          // #00FF00
            UIColor(red: 0, green: 1, blue: 1, alpha: 1),          // #00FFFF
            UIColor(red: 0, green: 0, blue: 1, alpha: 1),          // #0000FF
            UIColor(red: 0.5, green: 0, blue: 0.5, alpha: 1),      // #800080
        ]
    }

    /// 一条弹幕的文字色：七彩渐变按 DYKiller 同款做法——把红橙黄绿青蓝紫线性渐变
    /// 画进一张覆盖整条文字宽度的图案图，再用图案色填字，每个字按所在位置取色（逐字渐变）。
    /// 图案宽必须覆盖到渐变终点，否则文字范围内会折回起点（DYKiller DKColorSchemeRender 同注）
    static func foregroundColor(width: CGFloat, scale: CGFloat) -> UIColor {
        let choice = colorChoice
        guard choice == .rainbow, width > 1, width.isFinite else {
            return choice.uiColor.withAlphaComponent(0.95)
        }
        let scale = scale > 0 && scale.isFinite ? scale : 1
        let imageWidth = ceil(width * scale) / scale
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = scale
        fmt.opaque = false
        let image = UIGraphicsImageRenderer(size: CGSize(width: imageWidth, height: 1 / scale), format: fmt).image { ctx in
            let colors = ColorChoice.rainbowPalette.map { $0.withAlphaComponent(0.95).cgColor }
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                            colors: colors as CFArray, locations: nil) else { return }
            ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: 0),
                                             options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        return UIColor(patternImage: image)
    }
    static var colorChoice: ColorChoice {
        ColorChoice(rawValue: UserDefaults.standard.string(forKey: colorKey) ?? "") ?? .white
    }
    static let fontSizes: [(title: String, size: Double)] = [("小", 15), ("中", 17), ("大", 20)]
    static let opacities: [(title: String, value: Double)] = [("25%", 0.25), ("50%", 0.5), ("75%", 0.75), ("100%", 1)]
    static var fontSize: CGFloat {
        let v = UserDefaults.standard.double(forKey: fontKey)
        return CGFloat(min(28, max(12, v > 0 ? v : 17)))
    }
    static var laneHeight: CGFloat { fontSize + 15 }
    /// 一条弹幕从右边进屏到左边完全出屏用的时间：短的偏慢、长的偏快（抖音观感）
    /// 过屏时长按长度线性插值：屏宽的弹幕约 8.5s，宽度为屏宽 60% 以上的长弹幕约 6.0s
    static func travelSeconds(width: CGFloat, screen: CGFloat) -> Double {
        let ratio = Double(max(0, min(1, width / max(screen * 0.6, 1))))
        return 8.5 - 2.5 * ratio
    }
    /// 同一条轨道上后一条与前一条的最小间距（pt）
    static let gap: CGFloat = 24
    /// 待出场的弹幕最多能晚多少秒出来（轨道一直满就丢掉，跟抖音一样）
    static let maxDelay: Double = 2.5
}

/// 弹幕的内部身份：不能只用 id——换集/刷新后新条目可能与旧条目撞 id，
/// 只按 id 去重会把新条目当旧的丢掉。id+文本+时刻全同才算同一条（真重复）。
private struct DYDanmakuKey: Hashable {
    let id: String
    let text: String
    let offset: Double
}

/// 队列里的一条弹幕（带内部身份）
private struct DYQueuedDanmaku {
    let key: DYDanmakuKey
    let item: DYDanmaku
}

/// 一条正在屏上飞的弹幕
private struct DYFlying {
    let key: DYDanmakuKey
    let d: DYDanmaku
    let layer: CALayer
    let width: CGFloat
    let lane: Int
    var born: Double        // 出场时的视频时间
    let speed: CGFloat      // pt / 视频秒
    let screen: CGFloat
    func x(at t: Double) -> CGFloat { screen - CGFloat(t - born) * speed }
    /// 尾巴完全进屏、并且留够间距的时刻：之后同轨道才能放下一条（并且考虑后一条更快会追上）
    func tailX(at t: Double) -> CGFloat { x(at: t) + width }
}

final class DYDanmakuEngineView: UIView, DYDanmakuTappable {
    private let clip = CALayer()
    private var queue: [DYQueuedDanmaku] = []  // 当前 items 快照的全部弹幕（按 offset 排序）；跳回前面时从这里重排
    private var lastItems: [DYDanmaku]?        // 上次同步过的 items；没变就不重排队列
    private var cursor = 0                    // queue 中下一条要看的位置
    private var floor: Double = 0             // 本轮起点（上次清屏时刻）：offset 在它之前的弹幕本轮不出
    private var done = Set<DYDanmakuKey>()    // 本轮（上次清屏后）已出场或已丢弃的弹幕
    private var flying: [DYFlying] = []
    private var pool: [CALayer] = []
    private var images: [DYDanmakuKey: CGImage] = [:]
    private var sizes: [DYDanmakuKey: CGSize] = [:]
    private var lastShown: [String: Double] = [:]   // 去重：同文本 10s 内不重复
    private var link: CADisplayLink?
    private var clock = DYDanmakuClock()
    private var lanes = 0
    private var lastT: Double = -1
    private var deduplicate = true
    private var maxPerSecond = 4
    private var spawnedAt: [Double] = []      // 最近一秒的出场时刻（限流）
    // 诊断
    private var lastTS: CFTimeInterval = 0
    private var gaps: [Double] = []
    private var maxOn = 0
    private var spawned = 0
    private var dropped = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clip.masksToBounds = true
        layer.addSublayer(clip)
    }
    required init?(coder: NSCoder) { fatalError() }

    private var renderedFont: CGFloat = 0
    private var renderedColor: DYDanmakuStyle.ColorChoice?

    func update(items: [DYDanmaku], clock c: DYDanmakuClock, regionTop: CGFloat, regionHeight: CGFloat,
                lanes l: Int, density: DYDanmakuPolicy.Density, deduplicate dd: Bool,
                opacity: Double = 1, fontSize: CGFloat = DYDanmakuStyle.fontSize, carry: DYDanmakuCarry? = nil) {
        // 字号变了：缓存的文字图全作废，在飞的也清掉重出（位置按新轨道高）
        if renderedFont != fontSize {
            if renderedFont != 0 { images.removeAll(); sizes.removeAll(); restart(at: c.now(Date())) }
            renderedFont = fontSize
        }
        let choice = DYDanmakuStyle.colorChoice
        if renderedColor != choice {
            if renderedColor != nil { images.removeAll(); sizes.removeAll(); restart(at: c.now(Date())) }
            renderedColor = choice
        }
        let jumped = c.epoch != clock.epoch
        clock = c
        lanes = l
        deduplicate = dd
        maxPerSecond = density.maxPerSecond * 3   // 抖音密度：每秒能出的条数比原来宽
        CATransaction.begin(); CATransaction.setDisableActions(true)
        clip.frame = CGRect(x: 0, y: regionTop, width: bounds.width, height: regionHeight)
        clip.opacity = Float(max(0.1, min(1, opacity)))
        CATransaction.commit()
        sync(items, now: clock.now(Date()))
        if jumped { restart(at: clock.now(Date())) }
        if let carry, carry.fly !== self, !handedOff {
            if let prev = carry.fly { adopt(prev, at: clock.now(Date())) }
            carry.fly = self
        }
        if clock.playing { start() } else { stop() }
        render(clock.now(Date()))
    }

    /// 把队列同步成 items 这份快照（items 是整集的累计列表，分段到达就是列表变长）。
    /// 不能只往队列里加：换集/刷新时 items 被整份替换，只加不清会让旧弹幕残留到新集，
    /// 且新条目与旧条目撞 id 时会被当重复丢掉。所以以快照为准重建队列：
    /// 快照里没有的旧条目连同在飞图层、done、图片缓存一并清掉，还在的保持原状态不重出。
    /// cursor 重算为「本轮起点之后第一条还没处理过的」：分段新到的弹幕哪怕排在
    /// 原 cursor 指向的那条之前（还没到点的未来弹幕），也不会被 cursor 跳过。
    private func sync(_ items: [DYDanmaku], now: Double) {
        guard items != lastItems else { return }
        lastItems = items
        var seen = Set<DYDanmakuKey>()
        var next: [DYQueuedDanmaku] = []
        next.reserveCapacity(items.count)
        for d in items where d.offset.isFinite && d.offset >= 0 && !d.id.isEmpty {
            let key = DYDanmakuKey(id: d.id, text: d.text, offset: d.offset)
            if seen.insert(key).inserted { next.append(DYQueuedDanmaku(key: key, item: d)) }
        }
        next.sort {
            if $0.item.offset != $1.item.offset { return $0.item.offset < $1.item.offset }
            if $0.item.id != $1.item.id { return $0.item.id < $1.item.id }
            return $0.item.text < $1.item.text
        }
        let removed = Set(queue.map(\.key)).subtracting(seen)
        if !removed.isEmpty {
            // 在飞的不清：换集时上一集弹幕接着飞（上游 carry），只清还没出的队列痕迹
            let flyingKeys = Set(flying.map(\.key))
            done.subtract(removed.subtracting(flyingKeys))
            for key in removed where !flyingKeys.contains(key) { images[key] = nil; sizes[key] = nil }
            lastShown.removeAll()   // 换了一批弹幕，旧的同文本去重记录别压住新条目
            if now.isFinite, now < floor { floor = max(0, now) }   // 时间回到起点之前（换集）：起点跟着退
        }
        if items.isEmpty, now.isFinite { floor = max(0, now) }     // 清空（换集先置空）：下一批从当前时刻往后排
        queue = next
        cursor = queue.firstIndex { $0.item.offset >= floor && !done.contains($0.key) } ?? queue.count
    }

    /// 换集：上一集那一层还在飞的弹幕接过来接着飞。那一层拆掉超过 1 秒的不接（关了弹幕再开，旧的不该回来）
    private func adopt(_ prev: DYDanmakuEngineView, at t: Double) {
        guard prev.lastT >= 0, !prev.flying.isEmpty,
              prev.retiredAt.map({ Date().timeIntervalSince($0) < 1 }) ?? true else { return }
        prev.handedOff = true
        // 两集各有各的时间：出场时刻挪到这一集的时间上，位置原地接上
        let shift = t - prev.lastT
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for f in prev.flying {
            clip.addSublayer(f.layer)
            var g = f; g.born += shift
            flying.append(g)
        }
        CATransaction.commit()
        prev.flying.removeAll()
    }

    // MARK: 点弹幕

    private var held: (id: String, x: CGFloat)?

    func danmaku(at p: CGPoint) -> DYDanmaku? {
        let q = CGPoint(x: p.x - clip.frame.minX, y: p.y - clip.frame.minY)
        return flying.filter { $0.d.cid != nil && frame(of: $0).insetBy(dx: -10, dy: -5).contains(q) }
            .min { abs(frame(of: $0).midY - q.y) < abs(frame(of: $1).midY - q.y) }?.d
    }

    @discardableResult func hold(_ id: String?) -> CGRect? {
        if let old = held { flying.first { $0.d.id == old.id }?.layer.zPosition = 0 }
        held = nil
        guard let id, let f = flying.first(where: { $0.d.id == id }) else { return nil }
        held = (id, f.layer.position.x)
        f.layer.zPosition = 1
        return frame(of: f).offsetBy(dx: clip.frame.minX, dy: clip.frame.minY)
    }

    /// 屏上这条马上拿掉，后面也不再出
    func drop(_ cid: String) {
        for f in flying where f.d.cid == cid { f.layer.removeFromSuperlayer(); pool.append(f.layer) }
        flying.removeAll { $0.d.cid == cid }
        for q in queue where q.item.cid == cid { done.insert(q.key) }
    }

    private func frame(of f: DYFlying) -> CGRect { CGRect(origin: f.layer.position, size: f.layer.bounds.size) }

    }

    /// 时间自己退回去了：在飞的出场时刻跟着挪，位置原地接上
    private func rewind(from old: Double, to t: Double) {
        let shift = t - old
        for i in flying.indices { flying[i].born += shift }
        spawnedAt.removeAll(); lastShown.removeAll(); done.removeAll()
        cursor = queue.firstIndex { $0.item.offset >= t } ?? queue.count
        lastT = t
    }

    /// 跳转/重新开始：清屏，从 t 往后排
    private func restart(at t: Double) {
        let t = t.isFinite ? max(0, t) : 0
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for f in flying { f.layer.removeFromSuperlayer(); pool.append(f.layer) }
        CATransaction.commit()
        flying.removeAll()
        spawnedAt.removeAll()
        lastShown.removeAll()
        done.removeAll()
        // 从新位置往后排（抖音：快进/拖动后清屏，从当前时间重新出）
        floor = t
        cursor = queue.firstIndex { $0.item.offset >= t } ?? queue.count
        lastT = t
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() } else if clock.playing { start() }
    }

    private func start() {
        guard link == nil, window != nil else { return }
        let l = CADisplayLink(target: DYDanmakuEngineTick(self), selector: #selector(DYDanmakuEngineTick.tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
        lastTS = 0
    }

    func stop() { link?.invalidate(); link = nil }
    private var retiredAt: Date?
    /// 在飞的已经交给下一集那一层了：这一层不再往回接
    private var handedOff = false
    /// 这一层被拆掉了（换集、关弹幕）
    func retire() { stop(); retiredAt = Date() }

    fileprivate func tick(_ l: CADisplayLink) {
        if lastTS > 0 {
            gaps.append(l.timestamp - lastTS)
            if gaps.count >= 480 {
                let avg = gaps.reduce(0, +) / Double(gaps.count)
                let over = gaps.filter { $0 > 0.02 }.count
                let p95 = gaps.sorted()[Int(Double(gaps.count) * 0.95)]
                HGLog.log("DDDMFRAME fps=\(Int(1 / max(avg, 0.001))) p95=\(Int(p95 * 1000))ms over20ms=\(over)/\(gaps.count) maxOnScreen=\(maxOn) spawned=\(spawned) dropped=\(dropped) queue=\(queue.count - cursor) engine=live")
                gaps.removeAll(); maxOn = 0; spawned = 0; dropped = 0
            }
        }
        lastTS = l.timestamp
        let lead = l.targetTimestamp - CACurrentMediaTime()
        render(clock.now(Date().addingTimeInterval(max(0, lead))))
    }

    private func render(_ t: Double) {
        let w = bounds.width
        guard w > 0 else { return }
        // 时间倒退（不是用户跳转，比如循环回开头、换集）：在飞的接着飞，后面要出的从新位置排起
        if lastT >= 0, t + 0.5 < lastT { rewind(from: lastT, to: t) }
        lastT = t
        CATransaction.begin(); CATransaction.setDisableActions(true)
        spawn(upTo: t, screen: w)
        var keep: [DYFlying] = []
        keep.reserveCapacity(flying.count)
        for var f in flying {
            // 点中的那条停在原地：出场时刻跟着时间往后挪，放开后从这里接着飞
            if let held, held.id == f.d.id { f.born = t - Double((f.screen - held.x) / f.speed) }
            let x = f.x(at: t)
            if x + f.width < 0 {
                f.layer.removeFromSuperlayer(); pool.append(f.layer)
                continue
            }
            let s = f.layer.contentsScale
            f.layer.position = CGPoint(x: (x * s).rounded() / s, y: CGFloat(f.lane) * DYDanmakuStyle.laneHeight)
            keep.append(f)
        }
        flying = keep
        maxOn = max(maxOn, flying.count)
        CATransaction.commit()
    }

    /// 让到点的弹幕出场：找右侧空出来、而且不会被追尾的轨道
    private func spawn(upTo t: Double, screen: CGFloat) {
        // 没轨道（区域暂时为 0）只是这一帧不出，cursor 不能推到队尾，否则轨道恢复后未来弹幕全被跳过
        guard lanes > 0 else { return }
        spawnedAt.removeAll { t - $0 > 1 }
        while cursor < queue.count, queue[cursor].item.offset <= t {
            let queued = queue[cursor]
            let d = queued.item
            cursor += 1
            if done.contains(queued.key) { continue }
            if t - d.offset > DYDanmakuStyle.maxDelay { done.insert(queued.key); dropped += 1; continue }   // 太迟了，丢掉
            let textKey = DYDanmakuPolicy.normalized(d.text)
            if textKey.isEmpty { done.insert(queued.key); continue }
            if deduplicate, !d.mine, let last = lastShown[textKey], d.offset - last < 10 { done.insert(queued.key); continue }
            if spawnedAt.count >= maxPerSecond { cursor -= 1; break }   // 这一秒满了，下一帧再看
            let size = measure(queued)
            let travel = DYDanmakuStyle.travelSeconds(width: size.width, screen: screen)
            let speed = (screen + size.width) / CGFloat(travel)
            guard let lane = freeLane(at: t, width: size.width, speed: speed, screen: screen) else {
                // 轨道都满：先放回队列，下一帧再试（最多等 maxDelay）
                cursor -= 1
                break
            }
            let layer = pool.popLast() ?? CALayer()
            layer.anchorPoint = .zero
            layer.zPosition = 0
            layer.contentsScale = UIScreen.main.scale
            layer.contents = image(for: queued)
            layer.bounds = CGRect(origin: .zero, size: size)
            layer.position = CGPoint(x: screen, y: CGFloat(lane) * DYDanmakuStyle.laneHeight)
            clip.addSublayer(layer)
            flying.append(DYFlying(key: queued.key, d: d, layer: layer, width: size.width, lane: lane, born: t, speed: speed, screen: screen))
            lastShown[textKey] = d.offset
            done.insert(queued.key)
            spawnedAt.append(t)
            spawned += 1
        }
    }

    /// 一条轨道能放：上一条的尾巴已经离开右边缘至少 gap，且新的（可能更快）在上一条离屏之前追不上它
    private func freeLane(at t: Double, width: CGFloat, speed: CGFloat, screen: CGFloat) -> Int? {
        var lastOn = [DYFlying?](repeating: nil, count: lanes)
        for f in flying where f.lane < lanes {
            if let cur = lastOn[f.lane], cur.born >= f.born { continue }
            lastOn[f.lane] = f
        }
        for lane in 0..<lanes {
            guard let prev = lastOn[lane] else { return lane }
            let tail = prev.tailX(at: t)
            guard tail + DYDanmakuStyle.gap <= screen else { continue }
            if speed > prev.speed {
                // 新的更快：算它追上前一条尾巴的时刻，必须晚于前一条完全离开左边
                let prevExit = Double((prev.x(at: t) + prev.width) / prev.speed)          // 前一条还要多久离屏
                let catchUp = Double((screen - tail - DYDanmakuStyle.gap) / (speed - prev.speed))
                if catchUp < prevExit { continue }
            }
            return lane
        }
        return nil
    }

    private func measure(_ queued: DYQueuedDanmaku) -> CGSize {
        if let s = sizes[queued.key] { return s }
        _ = image(for: queued)
        return sizes[queued.key] ?? CGSize(width: 60, height: DYDanmakuStyle.laneHeight)
    }

    private func image(for queued: DYQueuedDanmaku) -> CGImage? {
        let d = queued.item
        if let i = images[queued.key] { return i }
        if images.count > 800 { images.removeAll(); sizes.removeAll() }
        let font = UIFont.systemFont(ofSize: DYDanmakuStyle.fontSize, weight: .semibold)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.7)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = CGSize(width: 0, height: 1)
        // 先量宽（含表情图），七彩渐变按整条宽度铺色带，再生成最终图
        let measureAttrs: [NSAttributedString.Key: Any] = [.font: font, .shadow: shadow]
        let size = HGEmoji.attributed(d.text, font: font, attributes: measureAttrs).size()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: DYDanmakuStyle.foregroundColor(width: size.width, scale: UIScreen.main.scale),
            .shadow: shadow,
        ]
        let text = HGEmoji.attributed(d.text, font: font, attributes: attrs)
        let pad: CGFloat = 3
        let box = CGSize(width: ceil(size.width) + pad * 2, height: ceil(size.height) + pad * 2)
        let fmt = UIGraphicsImageRendererFormat.preferred()
        fmt.opaque = false
        let img = UIGraphicsImageRenderer(size: box, format: fmt).image { _ in
            text.draw(at: CGPoint(x: pad, y: pad))
        }
        images[queued.key] = img.cgImage
        sizes[queued.key] = box
        return img.cgImage
    }
}

/// CADisplayLink 强引用 target：弱引用中转，视图销毁不泄漏
private final class DYDanmakuEngineTick: NSObject {
    weak var view: DYDanmakuEngineView?
    init(_ v: DYDanmakuEngineView) { view = v }
    @objc func tick(_ l: CADisplayLink) {
        guard let view else { l.invalidate(); return }
        MainActor.assumeIsolated { view.tick(l) }
    }
}

struct DYDanmakuLiveSurface: UIViewRepresentable {
    let items: [DYDanmaku]
    let clock: DYDanmakuClock
    let regionTop: CGFloat
    let regionHeight: CGFloat
    let lanes: Int
    let density: DYDanmakuPolicy.Density
    let deduplicate: Bool
    var opacity: Double = 1
    var fontSize: CGFloat = DYDanmakuStyle.fontSize
    var carry: DYDanmakuCarry? = nil
    /// 触控板上那一层：只登记给点弹幕用，不接上一集的
    var consoleCarry: DYDanmakuCarry? = nil

    func makeUIView(context: Context) -> DYDanmakuEngineView { DYDanmakuEngineView() }
    func updateUIView(_ v: DYDanmakuEngineView, context: Context) {
        consoleCarry?.console = v
        v.update(items: items, clock: clock, regionTop: regionTop, regionHeight: regionHeight,
                 lanes: lanes, density: density, deduplicate: deduplicate, opacity: opacity, fontSize: fontSize, carry: carry)
    }
    static func dismantleUIView(_ v: DYDanmakuEngineView, coordinator: ()) { v.retire() }
}
