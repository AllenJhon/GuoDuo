import Foundation
import CryptoKit

/// 每集一个 HGProgressive（见 HGStream.swift）：边下边解密写进 episodes/<vid>.mp4.part，下完改名 <vid>.mp4。
/// 播放器拿 stream(for:) 边下边播；预下 / 推荐存货 / 海报等用 file(for:) 等整集落地。同一集只下一遍。
/// 只保留最近几集，避免占满空间。
actor HGMediaCache {
    static let shared = HGMediaCache()

    enum Phase: Equatable { case resolving, downloading(Double), decrypting }

    /// 能开播了：stream = 交给 HGStreamLoader 边下边播；file = 本地已经有整集
    enum Playable { case stream(HGProgressive), file(URL) }

    private let dir: URL
    private var inflight: [String: HGProgressive] = [:]
    /// 每集当前任务的代次令牌：invalidate / 清理 / 换清晰度重下时换掉或移除，
    /// 旧任务迟到的 done 回调、以及旧调用方 await 醒来后的 touch 都凭它被识别为过期并丢弃
    private var jobTokens: [String: UUID] = [:]
    /// order 里存的是安全文件名（safeName 的结果），不是原始 vid
    private var order: [String] = []
    /// 推荐缓存 10 部（横竖各 5）+ 正在看的剧前后几集
    private let keep = 24
    /// 推荐存货占的名额（备 8 部 + 慢片后台下的几部）；其余 10 个名额给正在看的剧
    private static let pinBudget = 14
    /// 播放缓存上限（MB）：-1 = 默认（只按集数淘汰）；0 = 关闭（只留正在看和预下的）；其余为体积上限
    static let limitKey = "hg.cacheLimitMB"
    nonisolated static var limitMB: Int {
        UserDefaults.standard.object(forKey: limitKey) == nil ? -1 : UserDefaults.standard.integer(forKey: limitKey)
    }
    /// 最近用过的这几集不按体积淘汰（正在看的和前后相邻的）
    private static let recentKeep = 3
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30
        c.allowsExpensiveNetworkAccess = true
        c.timeoutIntervalForResource = 300
        c.httpCookieAcceptPolicy = .never
        return URLSession(configuration: c)
    }()

    init() {
        dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("episodes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 上次的缓存留着（推荐存货下次打开直接用）；只清半截文件，按修改时间重建淘汰顺序
        let fm = FileManager.default
        // 缓存格式代号：换了出片方式（如绿果核心改过 HEVC 等级标注）时整目录清一次，避免旧的坏文件只出声音
        let gen = "lvcore-2", genKey = "hg.episodeCacheGen"
        if UserDefaults.standard.string(forKey: genKey) != gen {
            for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where Self.isContained(f, in: dir) { try? fm.removeItem(at: f) }
            UserDefaults.standard.set(gen, forKey: genKey)
        }
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files where f.pathExtension == "part" && Self.isContained(f, in: dir) { try? fm.removeItem(at: f) }
        order = files.filter { $0.pathExtension == "mp4" && Self.safeName($0.deletingPathExtension().lastPathComponent) == $0.deletingPathExtension().lastPathComponent }
            .sorted { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast
                    < (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast }
            .map { $0.deletingPathExtension().lastPathComponent }
    }

    /// 推荐存货：淘汰时跳过（存安全文件名，与 order 同一口径）
    private var pinned = Set<String>()
    func setPinned(_ vids: Set<String>) { pinned = Set(vids.map(Self.safeName)) }
    /// 正在投到电视的那集：手机接着刷别的时不能被淘汰（电视还在从手机上拉）
    private var castPin: String?
    func setCastPin(_ vid: String?) { castPin = vid.map(Self.safeName) }

    /// vid → 安全文件名：正常 id（字母数字 - _ 与内部单点）原样用，兼容已有缓存；
    /// 空串、"."、".."、含 "/"、"\\"、".."、首尾点、控制字符或过长的，一律哈希成 h-<sha256>，
    /// 拼进路径后绝不可能跳出缓存目录（路径穿越防护）。
    nonisolated static func safeName(_ vid: String) -> String {
        let ok = !vid.isEmpty && vid.count <= 128 && !vid.hasPrefix(".") && !vid.hasSuffix(".")
            && !vid.contains("..")
            && vid.unicodeScalars.allSatisfy { s in
                (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9")
                    || s == "-" || s == "_" || s == "."
            }
        if ok { return vid }
        return "h-" + SHA256.hash(data: Data(vid.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 删除前校验：目标必须严格位于预期目录内（标准化后按路径边界比对，目录本身不算）
    nonisolated static func isContained(_ url: URL, in directory: URL) -> Bool {
        let base = directory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base + "/")
    }

    private func targetURL(_ vid: String) -> URL { dir.appendingPathComponent("\(Self.safeName(vid)).mp4") }

    /// 同步判断（不进 actor）：推荐存货恢复时用
    nonisolated static func hasFile(_ vid: String) -> Bool {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("episodes", isDirectory: true)
        return FileManager.default.fileExists(atPath: d.appendingPathComponent("\(safeName(vid)).mp4").path)
    }

    /// 每集旁边的清晰度记录：<vid>.q（这集下的是哪一档、一共有哪些档）
    nonisolated static func tierURL(_ mp4: URL) -> URL { mp4.deletingPathExtension().appendingPathExtension("q") }
    nonisolated static func tierInfo(_ vid: String) -> HGTierInfo? {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("episodes", isDirectory: true)
        let url = tierURL(d.appendingPathComponent("\(safeName(vid)).mp4"))
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= 64 * 1024, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(HGTierInfo.self, from: data)
    }

    /// 缓存的这集不是现在要的清晰度：选了固定档位、而缓存的档位跟它该放的不一样（没记录的老缓存也算）。
    /// 自动档不因网速变化重下，缓存的就用
    private func isStale(_ vid: String) -> Bool {
        let pref = HGQuality.current
        guard pref != .auto else { return false }
        guard let info = Self.tierInfo(vid) else { return true }
        return info.wanted(pref).map { $0 != info.chosen } ?? false
    }

    private func remove(_ vid: String) {
        let t = targetURL(vid)
        for u in [t, t.appendingPathExtension("part"), Self.tierURL(t)] where Self.isContained(u, in: dir) {
            try? FileManager.default.removeItem(at: u)
        }
        order.removeAll { $0 == Self.safeName(vid) }
    }

    /// 换清晰度：停掉这集在下的、删掉缓存，下次播放按新档位重取。正在投屏的那集不动（电视还在拉）
    func invalidate(_ vid: String) -> Bool {
        guard Self.safeName(vid) != castPin else { return false }
        jobTokens[vid] = nil            // 先作废代次：旧任务迟到的回调 / 旧调用方醒来后都不会再碰缓存
        inflight.removeValue(forKey: vid)?.cancel()
        remove(vid)
        return true
    }

    /// 只停掉这集在下的任务（离线删除 / 清理时用），已落地的缓存文件不动。
    /// 注意：同一集若正被播放器共用同一任务，播放会收到取消并可重试起新任务。
    func cancelJob(_ vid: String) {
        jobTokens[vid] = nil
        inflight.removeValue(forKey: vid)?.cancel()
    }

    private func job(_ vid: String, source: HGSource?, progress: (@Sendable (Phase) -> Void)?) -> HGProgressive {
        if let p = inflight[vid] {
            // 清晰度设置改过：按旧设置在下的不要了（自动档照用）
            if p.pref == HGQuality.current || HGQuality.current == .auto { p.addProgress(progress); return p }
            HGTrace.log("cache \(vid) 清晰度改了（\(p.pref.title) → \(HGQuality.current.title)），重下")
            inflight[vid] = nil; jobTokens[vid] = nil; p.cancel()
        }
        let token = UUID()
        let p = HGProgressive(vid: vid, target: targetURL(vid), session: session) { [weak self] ok in
            Task { await self?.done(vid, ok: ok, token: token) }
        }
        p.addProgress(progress)
        inflight[vid] = p
        jobTokens[vid] = token
        p.start(source: source)
        return p
    }

    private func done(_ vid: String, ok: Bool, token: UUID) {
        // 代次不符 = 已被 invalidate / 清理 / 新任务顶替：迟到回调整体丢弃，不清新任务、不 touch 已删的集
        guard jobTokens[vid] == token else { return }
        if inflight[vid]?.settled == true { inflight[vid] = nil }
        if ok { touch(vid) }
    }

    /// 播放用：文件头一到就能开播，不等整集
    func stream(for vid: String, source: HGSource? = nil, progress: (@Sendable (Phase) -> Void)? = nil) async throws -> Playable {
        if let offline = HGOffline.localFile(vid) { return .file(offline) }   // 离线下载过：直接放本地
        let target = targetURL(vid)
        if FileManager.default.fileExists(atPath: target.path) {
            if isStale(vid) { HGTrace.log("cache \(vid) 缓存清晰度不符，按 \(HGQuality.current.title) 重下"); remove(vid) }
            else { touch(vid); return .file(target) }
        }
        let p = job(vid, source: source, progress: progress)
        let token = jobTokens[vid]
        let ready = try await p.ready()
        // await 期间被 invalidate / 清理 / 换任务顶替：不再把已取消的任务交给播放器
        guard jobTokens[vid] == token else { throw CancellationError() }
        switch ready {
        case .stream: return .stream(p)
        case .file(let u): return .file(u)
        }
    }

    /// 等整集落地（预下、推荐存货、离线、海报）
    func file(for vid: String, source: HGSource? = nil, progress: (@Sendable (Phase) -> Void)? = nil) async throws -> URL {
        if let offline = HGOffline.localFile(vid) { return offline }
        let target = targetURL(vid)
        if FileManager.default.fileExists(atPath: target.path) {
            if isStale(vid) { remove(vid) } else { touch(vid); return target }
        }
        let p = job(vid, source: source, progress: progress)
        let token = jobTokens[vid]
        let url = try await p.finishedFile()
        // await 期间被删 / 顶替：不 touch（否则已删的集会以幽灵条目回到淘汰顺序里）
        guard jobTokens[vid] == token else { throw CancellationError() }
        touch(vid)
        return url
    }

    /// 储存空间页「清理缓存」：停掉在下的、删掉整集缓存目录重建（正在播放的那集 AVPlayer 已打开文件句柄，照常播完）
    func clearForStorage() -> Bool {
        jobTokens.removeAll()           // 先作废全部代次，再取消、删目录
        inflight.values.forEach { $0.cancel() }
        inflight.removeAll()
        order.removeAll()
        let ok = DYStorageFiles.resetCacheDirectory(dir)
        return ok && DYStorageFiles.removeVideoWork()
    }

    func prefetch(_ vid: String) {
        guard inflight[vid] == nil, !FileManager.default.fileExists(atPath: targetURL(vid).path) else { return }
        _ = job(vid, source: nil, progress: nil)
    }

    private func touch(_ vid: String) {
        let name = Self.safeName(vid)
        order.removeAll { $0 == name }
        order.append(name)
        var i = 0
        while order.count - pinned.count > keep - Self.pinBudget, i < order.count {
            let old = order[i]
            if pinned.contains(old) || old == castPin { i += 1; continue }
            order.remove(at: i)
            let f = dir.appendingPathComponent("\(old).mp4")
            if Self.isContained(f, in: dir) { try? FileManager.default.removeItem(at: f) }
            let q = Self.tierURL(f)
            if Self.isContained(q, in: dir) { try? FileManager.default.removeItem(at: q) }
        }
        enforceLimit()
    }

    /// 按设置的体积上限淘汰最久没用的整集；推荐存货、投屏中、正在下和最近几集不动
    func enforceLimit() {
        let mb = Self.limitMB
        guard mb >= 0 else { return }
        let budget = Int64(mb) << 20
        func bytes(_ name: String) -> Int64 {
            let u = dir.appendingPathComponent("\(name).mp4")
            return Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total = order.reduce(Int64(0)) { $0 + bytes($1) }
        let recent = Set(order.suffix(Self.recentKeep))
        var i = 0
        while total > budget, i < order.count {
            let old = order[i]
            if pinned.contains(old) || old == castPin || recent.contains(old)
                || inflight.values.contains(where: { Self.safeName($0.vid) == old }) { i += 1; continue }
            total -= bytes(old)
            remove(old)
        }
    }

    /// 已经下好解密的本地文件（不触发下载）
    func cachedFile(_ vid: String) -> URL? {
        let u = targetURL(vid)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}
