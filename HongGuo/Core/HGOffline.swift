import Foundation
import Observation
import CryptoKit

/// 离线下载：坐飞机没网也能看。
/// 解密好的整集 MP4 存在 Application Support/Downloads/<剧>/<集>.mp4（不进 iCloud 备份、不进相册、不能导出），
/// 封面一起存一份。一次只下一集，失败自动重试 2 次；播放时 HGMediaCache 先查这里，有就直接放本地文件。
@MainActor @Observable
final class HGOffline {
    static let shared = HGOffline()
    /// 离线播放模式：首页换成「离线影片」专辑架（「我的 → 离线」切换）
    static let modeKey = "hg.offline.mode"

    enum State: Codable, Equatable {
        case queued, downloading(Double), done, failed(String)
        var isDone: Bool { self == .done }
    }

    struct Item: Codable, Identifiable, Equatable {
        let vid: String
        let number: Int
        var state: State
        var bytes: Int64 = 0
        /// 点下载的时间，按它先进先出；旧数据没有就排最前
        var queuedAt: Date?
        var id: String { vid }
    }

    struct Series: Codable, Identifiable, Equatable {
        var series: HGSeries
        /// 整部剧的集列表（离线播放按它排，进度记的集号跟在线一致）
        var episodes: [HGEpisode]
        var items: [Item]
        var addedAt = Date()
        var id: String { series.id }
        var doneCount: Int { items.filter(\.state.isDone).count }
        var pendingCount: Int { items.filter { !$0.state.isDone }.count }
        var failedCount: Int { items.filter { if case .failed = $0.state { true } else { false } }.count }
        var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
        /// 正在下的那集进度（0…1），没在下 = nil
        var activeProgress: Double? {
            for i in items { if case .downloading(let p) = i.state { return p } }
            return nil
        }
    }

    private(set) var all: [Series] = []
    private var worker: Task<Void, Never>?
    /// 当前 worker 的身份：旧 worker 收尾时凭它判断自己是否已被顶替，不误清新 worker
    private var workerID: UUID?
    /// 删除 / 清理代次：递增即作废一切在途 run（挪文件、标 done、进度回调、封面落盘都先核对）
    private var generation = 0
    /// 正在下的那集（删除命中它时要停 worker + 取消媒体任务）
    private var activeVid: String?
    private let root: URL
    private let index: URL
    /// 后台 actor（HGMediaCache）读：vid → 已下好的本地文件
    private nonisolated(unsafe) static var doneFiles: [String: URL] = [:]
    private static let lock = NSLock()

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = base.appendingPathComponent(DYStorageFiles.offlineDirectoryName, isDirectory: true)
        index = base.appendingPathComponent("offline.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var excluded = root
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        if let data = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode([Series].self, from: data) {
            // 上次中途被杀的那集重新排队
            all = saved.map { s in
                var s = s
                s.items = s.items.map { var i = $0; if case .downloading = i.state { i.state = .queued }; return i }
                return s
            }
        }
        refreshIndex()
        if all.contains(where: { $0.items.contains { $0.state == .queued } }) { pump() }
    }

    // MARK: 查询

    /// 已下好的集（不触发下载）；HGMediaCache 在播放前先问这里
    nonisolated static func localFile(_ vid: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        guard let url = doneFiles[vid], FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// 从第 from 集起往后第一集下好的；后面都没有就从头找
    nonisolated static func firstDownloaded(_ eps: [HGEpisode], from: Int) -> Int? {
        for i in eps.indices where i >= from && localFile(eps[i].vid) != nil { return i }
        for i in eps.indices where localFile(eps[i].vid) != nil { return i }
        return nil
    }

    func entry(_ seriesID: String) -> Series? { all.first { $0.id == seriesID } }

    func state(_ vid: String) -> State? {
        for s in all { if let i = s.items.first(where: { $0.vid == vid }) { return i.state } }
        return nil
    }

    /// 有下好集数的剧（离线专辑架用），最近加的在前
    var playable: [Series] { all.filter { $0.doneCount > 0 } }

    /// 离线播放用的「详情」：整部剧的集列表 + 存在本地的封面
    func detail(_ seriesID: String) -> HGDetail? {
        guard let e = entry(seriesID) else { return nil }
        return HGDetail(series_id: e.series.series_id, series_title: e.series.series_title,
                        cover: e.series.cover, description: e.series.description, episodes: e.episodes)
    }

    /// 本地封面（file://），没存到就用原地址
    func coverURL(_ s: HGSeries) -> URL? {
        let f = coverFile(s.id)
        return FileManager.default.fileExists(atPath: f.path) ? f : s.coverURL
    }

    // MARK: 操作

    func enqueue(_ series: HGSeries, detail: HGDetail, episodes: [HGEpisode]) {
        var entry = entry(series.id) ?? Series(series: series, episodes: detail.episodes, items: [])
        entry.series = series
        entry.episodes = detail.episodes
        let now = Date()
        for ep in episodes where ep.locked != true && !entry.items.contains(where: { $0.vid == ep.vid }) {
            entry.items.append(Item(vid: ep.vid, number: ep.number, state: .queued, queuedAt: now))
        }
        // 之前失败的同集重新排队
        let wanted = Set(episodes.map(\.vid))
        for i in entry.items.indices where wanted.contains(entry.items[i].vid) {
            if case .failed = entry.items[i].state { entry.items[i].state = .queued; entry.items[i].queuedAt = now }
        }
        entry.items.sort { $0.number < $1.number }
        if let at = all.firstIndex(where: { $0.id == series.id }) { all[at] = entry } else { all.insert(entry, at: 0) }
        save(); pump()
        saveCover(series)
    }

    func retryFailed(_ seriesID: String) {
        guard let s = all.firstIndex(where: { $0.id == seriesID }) else { return }
        let now = Date()
        for i in all[s].items.indices {
            if case .failed = all[s].items[i].state { all[s].items[i].state = .queued; all[s].items[i].queuedAt = now }
        }
        save(); pump()
    }

    /// 删整部（vids = nil）或其中几集；还没下的直接从队列里拿掉。
    /// 命中正在下 / 排队的那集时：作废代次、停 worker、取消 HGMediaCache 里对应的任务，
    /// 旧 run 醒来后凭代次不符直接退出，不会把文件挪回来变成孤儿；其余排队集随后重新 pump。
    func delete(seriesID: String, vids: Set<String>? = nil) {
        guard let s = all.firstIndex(where: { $0.id == seriesID }) else { return }
        let targets = all[s].items.filter { vids == nil || vids!.contains($0.vid) }
        let hitsActive = activeVid.map { a in targets.contains { $0.vid == a } } ?? false
        if hitsActive {
            generation += 1
            worker?.cancel(); worker = nil; workerID = nil
            // 只取消正在下的那集的媒体任务：排队集还没起任务，取消只会误伤播放器共用的任务
            if let a = activeVid { Task { await HGMediaCache.shared.cancelJob(a) } }
            activeVid = nil
        }
        for i in targets {
            let f = file(seriesID, i.vid)
            if Self.isContained(f, in: root) { try? FileManager.default.removeItem(at: f) }
        }
        all[s].items.removeAll { t in targets.contains { $0.vid == t.vid } }
        if all[s].items.isEmpty {
            let dir = folder(seriesID)
            if Self.isContained(dir, in: root) { try? FileManager.default.removeItem(at: dir) }
            all.remove(at: s)
        }
        save(); refreshIndex()
        if hitsActive { pump() }        // 队列里还有别的集：起新 worker 接着下（旧 worker 凭代次退出）
    }

    /// 只停掉还没下完的（已下好的留着）
    func cancelPending(_ seriesID: String) {
        guard let s = all.firstIndex(where: { $0.id == seriesID }) else { return }
        let pending = Set(all[s].items.filter { !$0.state.isDone }.map(\.vid))
        delete(seriesID: seriesID, vids: pending)
    }

    // MARK: 串行下载

    private func pump() {
        guard worker == nil else { return }   // 防重复 worker：同一时刻只许一个
        let id = UUID(); workerID = id
        let gen = generation
        worker = Task { [weak self] in
            while let self, self.workerID == id, self.generation == gen, !Task.isCancelled,
                  let (sid, vid) = self.nextQueued() {
                await self.run(seriesID: sid, vid: vid, generation: gen)
            }
            // 只有自己还是当前 worker 时才清位；已被顶替的旧 worker 不许把新 worker 的位置清掉
            if let self, self.workerID == id { self.worker = nil; self.workerID = nil; self.activeVid = nil }
        }
    }

    private func nextQueued() -> (String, String)? {
        // 先点的先下：按点击时间排，同一次点的按集号
        var best: (sid: String, vid: String, at: Date, number: Int)?
        for s in all {
            for i in s.items where i.state == .queued {
                let at = i.queuedAt ?? .distantPast
                if let b = best, (at, i.number) >= (b.at, b.number) { continue }
                best = (s.id, i.vid, at, i.number)
            }
        }
        return best.map { ($0.sid, $0.vid) }
    }

    private func run(seriesID: String, vid: String, generation gen: Int) async {
        // 代次仍有效、这集还在队列里、任务没被取消，才许继续（删除 / 清理后旧 run 在此退出）
        func alive() -> Bool { gen == generation && !Task.isCancelled && state(vid) != nil }
        let target = file(seriesID, vid)
        guard Self.isContained(target, in: root) else { return }
        activeVid = vid
        defer { if gen == generation, activeVid == vid { activeVid = nil } }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        update(vid) { $0.state = .downloading(0) }
        if let s = entry(seriesID)?.series { saveCover(s) }
        var lastError = "下载失败"
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt) * 3)) }
            guard alive() else { return }          // 下的途中被删 / 清理了
            do {
                // 走播放同一条取源 + 解密管线，整集落地后从播放缓存挪进离线目录
                let cached = try await HGMediaCache.shared.file(for: vid) { phase in
                    if case .downloading(let p) = phase {
                        Task { @MainActor in
                            guard HGOffline.shared.generation == gen else { return }
                            HGOffline.shared.update(vid) { if !$0.state.isDone { $0.state = .downloading(p) } }
                        }
                    }
                }
                // 挪文件前再核对代次：清理后旧 run 不许把整集挪回离线目录变成孤儿
                guard alive() else { return }
                let fm = FileManager.default
                if Self.isContained(target, in: root) { try? fm.removeItem(at: target) }
                do { try fm.moveItem(at: cached, to: target) } catch { try fm.copyItem(at: cached, to: target) }
                guard alive() else {   // 挪完瞬间被删（理论上 MainActor 内不会交错，兜底清掉孤儿）
                    if Self.isContained(target, in: root) { try? fm.removeItem(at: target) }
                    return
                }
                let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                update(vid) { $0.state = .done; $0.bytes = size }
                save(); refreshIndex()
                return
            } catch is CancellationError {
                return                              // 被删除 / 清理取消：不标失败、不重试
            } catch {
                guard alive() else { return }
                lastError = error.localizedDescription
                let code = (error as? HGError)?.code
                if code == "UNSUPPORTED_CODEC" || code == "LOCKED" { break }
            }
        }
        guard alive() else { return }
        update(vid) { $0.state = .failed(lastError) }
        save()
    }

    private func update(_ vid: String, _ change: (inout Item) -> Void) {
        for s in all.indices {
            if let i = all[s].items.firstIndex(where: { $0.vid == vid }) { change(&all[s].items[i]); return }
        }
    }

    // MARK: 文件

    private func folder(_ seriesID: String) -> URL { root.appendingPathComponent(Self.safe(seriesID), isDirectory: true) }
    func file(_ seriesID: String, _ vid: String) -> URL { folder(seriesID).appendingPathComponent("\(Self.safe(vid)).mp4") }
    private func coverFile(_ seriesID: String) -> URL { folder(seriesID).appendingPathComponent("cover.jpg") }
    /// id → 安全文件名：正常 id 原样用（兼容已下载的目录）；空串、"."、".."、含 "/"、"\\"、":"、
    /// ".."、首尾点、控制字符或过长的哈希成 h-<sha256>。旧版 safe("..") 原样返回，
    /// folder("..") 会指向 Application Support 本身、删除时递归删掉整个目录——这里堵死。
    private static func safe(_ s: String) -> String {
        let ok = !s.isEmpty && s.count <= 128 && !s.hasPrefix(".") && !s.hasSuffix(".")
            && !s.contains("..")
            && s.unicodeScalars.allSatisfy { c in
                (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9")
                    || c == "-" || c == "_" || c == "."
            }
        if ok { return s }
        return "h-" + SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    /// 删除前校验：目标必须严格位于离线根目录内（根目录本身不算）
    private static func isContained(_ url: URL, in directory: URL) -> Bool {
        url.standardizedFileURL.path.hasPrefix(directory.standardizedFileURL.path + "/")
    }

    /// 封面跟视频一起下到本机（离线专辑架、详情页没网也有图）；没下到的每下一集都再补一次
    private func saveCover(_ s: HGSeries) {
        guard let url = s.coverURL else { return }
        let target = coverFile(s.id)
        guard Self.isContained(target, in: root) else { return }
        if FileManager.default.fileExists(atPath: target.path) {
            // 已存封面若是旧版毒化的错误页 / 超限文件，删掉重下，不再永远命中坏图
            let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let head = (try? FileHandle(forReadingFrom: target).read(upToCount: 12)) ?? Data()
            if size > 0, size <= 16 << 20, Self.looksLikeImage(head) { return }
            try? FileManager.default.removeItem(at: target)
        }
        let gen = generation
        let seriesID = s.id
        Task.detached(priority: .utility) {
            var d = await HGImageCache.shared.data(url)
            if d == nil || d!.isEmpty {
                // 直连兜底同样设上限并验图片魔数，错误页不许落盘毒化封面
                if let (raw, resp) = try? await URLSession.shared.data(from: url),
                   (resp as? HTTPURLResponse)?.statusCode == 200, raw.count <= 16 << 20,
                   Self.looksLikeImage(raw) { d = raw }
            }
            guard let d, !d.isEmpty, d.count <= 16 << 20, Self.looksLikeImage(d) else { return }
            // 落盘前核对代次与条目还在：删除 / 清理后不许把封面目录重建出来
            let stillWanted = await MainActor.run {
                HGOffline.shared.generation == gen && HGOffline.shared.entry(seriesID) != nil
            }
            guard stillWanted else { return }
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: target, options: .atomic)
        }
    }

    /// JPEG / PNG / GIF / WebP 魔数（封面落盘前的最低限度校验）
    private nonisolated static func looksLikeImage(_ d: Data) -> Bool {
        let b = [UInt8](d.prefix(12))
        if b.count >= 3, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF { return true }
        if b.count >= 8, Array(b[0..<8]) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] { return true }
        if b.count >= 4, Array(b[0..<4]) == Array("GIF8".utf8) { return true }
        if b.count >= 12, Array(b[0..<4]) == Array("RIFF".utf8), Array(b[8..<12]) == Array("WEBP".utf8) { return true }
        if b.count >= 12, Array(b[4..<8]) == Array("ftyp".utf8),
           ["heic", "heix", "mif1", "avif"].contains(String(bytes: b[8..<12], encoding: .ascii) ?? "") { return true }
        return false
    }

    func hasCover(_ seriesID: String) -> Bool { FileManager.default.fileExists(atPath: coverFile(seriesID).path) }

    // MARK: 清理

    /// 看过的集：断点那集之前的都算（断点那集正在看，留着）
    func watchedVids(_ e: Series) -> Set<String> {
        guard let p = HGLibrary.shared.progress(for: e.id) else { return [] }
        let before = Set(e.episodes.prefix(max(0, p.episodeIndex)).map(\.vid))
        return Set(e.items.filter { $0.state.isDone && before.contains($0.vid) }.map(\.vid))
    }

    var watchedBytes: Int64 {
        all.reduce(0) { sum, e in let w = watchedVids(e); return sum + e.items.filter { w.contains($0.vid) }.reduce(0) { $0 + $1.bytes } }
    }
    var watchedCount: Int { all.reduce(0) { $0 + watchedVids($1).count } }
    var totalBytes: Int64 { all.reduce(0) { $0 + $1.bytes } }

    /// 一键清理已看过的集（每部剧断点之前的）
    func cleanWatched() {
        for e in all { let w = watchedVids(e); if !w.isEmpty { delete(seriesID: e.id, vids: w) } }
    }

    /// 全部清理：作废代次、停 worker、取消媒体缓存里在下的任务，再删光离线视频和封面。
    /// 不逐部走 delete()（那会在清理途中重新 pump 起新 worker）；旧 run 醒来凭代次退出，不挪回孤儿。
    func cleanAll() {
        generation += 1
        worker?.cancel(); worker = nil; workerID = nil
        if let a = activeVid { Task { await HGMediaCache.shared.cancelJob(a) } }
        activeVid = nil
        all = []; save(); refreshIndex()
        // 只删自己构造的离线根目录（目录名核对，防 root 被改坏时误删上级）
        if root.lastPathComponent == DYStorageFiles.offlineDirectoryName {
            try? FileManager.default.removeItem(at: root)
        }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: index, options: .atomic) }
    }

    private func refreshIndex() {
        var map: [String: URL] = [:]
        for s in all { for i in s.items where i.state.isDone { map[i.vid] = file(s.id, i.vid) } }
        Self.lock.lock(); Self.doneFiles = map; Self.lock.unlock()
    }
}
