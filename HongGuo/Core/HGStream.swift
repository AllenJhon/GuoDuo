import AVFoundation
import Foundation

/// 边下边播（2026-11-26）：红果 App 片源是 CENC 加密 MP4（moov 在前），以前要整集下完、整集解密才能播。
/// 现在一集只下一遍：先 Range 拿文件头（≈256KB，含 moov）算出解密后的文件头，AVPlayer 立刻就能开播；
/// 正文顺序下载、到一块解一块写进 episodes/<vid>.mp4.part，AVPlayer 通过 hgs:// 读已经到的部分；
/// 拖到还没下到的地方就单独 Range 取那一段现解现给。下完改名成 <vid>.mp4，预下 / 海报 / 再看照旧走本地文件。
/// moov 不在文件头（或文件头解析失败）时退回整集下载解密（老流程）。
final class HGProgressive: @unchecked Sendable {
    enum Ready { case stream, file(URL) }

    let vid: String
    private let target: URL
    private let part: URL
    private let session: URLSession
    private let onDone: @Sendable (Bool) -> Void
    private let lock = NSLock()

    private var plan: HGCencDecryptor.StreamPlan?
    private var variant: HGVariant?
    private var referer: String?
    private var headerLen = 0
    private var outLen = 0
    private var available = 0
    private var finished: URL?
    private var failure: Error?
    private var streamable = false
    private var dataWaiters: [(Int, CheckedContinuation<Void, Error>)] = []
    private var readyWaiters: [CheckedContinuation<Ready, Error>] = []
    private var doneWaiters: [CheckedContinuation<URL, Error>] = []
    private var progress: [@Sendable (HGMediaCache.Phase) -> Void] = []
    private var readHandle: FileHandle?
    private var lastFarLog = Date.distantPast
    private var task: Task<Void, Never>?
    /// cancel() 先置此旗（与 move 段共用同一把锁互斥）：旧任务之后的一切写盘 / 改名 / 回调都被拦下，
    /// 不会覆盖或删掉顶替它的新任务的文件
    private var cancelledFlag = false
    private var started = false

    static let headBytes = 256 * 1024
    /// 拖动目标离已下载位置超过这么多，就单独 Range 取，不等顺序下载
    static let farGap = 1_536 * 1024

    /// 按哪个清晰度设置取的源（设置改了，在下的旧任务不再复用）
    let pref: HGQuality
    private var tierInfo: HGTierInfo?

    init(vid: String, target: URL, session: URLSession, pref: HGQuality = HGQuality.current, onDone: @escaping @Sendable (Bool) -> Void) {
        self.vid = vid; self.target = target; self.session = session; self.pref = pref; self.onDone = onDone
        // 每任务独占的 .part 名（仍以 .part 结尾，启动清理照旧）：旧任务迟到的写 / 改名碰不到新任务的半成品
        part = target.deletingLastPathComponent()
            .appendingPathComponent(target.deletingPathExtension().lastPathComponent + ".\(UUID().uuidString).part")
    }

    private var isCancelledFlag: Bool { lock.withLock { cancelledFlag } }
    private func checkAlive() throws {
        if isCancelledFlag || Task.isCancelled { throw CancellationError() }
    }

    /// 下完 / 失败了（不会再有进展）
    var settled: Bool { lock.withLock { finished != nil || failure != nil } }

    private func writeTierInfo() {
        guard !isCancelledFlag, let t = tierInfo, let d = try? JSONEncoder().encode(t) else { return }
        try? d.write(to: HGMediaCache.tierURL(target), options: .atomic)
    }

    var totalLength: Int { lock.withLock { outLen } }

    func addProgress(_ p: (@Sendable (HGMediaCache.Phase) -> Void)?) {
        guard let p else { return }
        lock.withLock { if !cancelledFlag { progress.append(p) } }
    }

    private func report(_ ph: HGMediaCache.Phase) {
        if isCancelledFlag { return }
        for p in lock.withLock({ progress }) { p(ph) }
    }

    func start(source: HGSource?) {
        let go = lock.withLock { () -> Bool in
            if started || cancelledFlag { return false }
            started = true; return true
        }
        guard go else { return }
        task = Task.detached(priority: .userInitiated) { [self] in await self.run(source) }
    }

    func cancel() {
        lock.withLock { cancelledFlag = true }
        task?.cancel()
        fail(CancellationError())
    }

    // MARK: 等待

    /// 能开播了：.stream = 走 hgs://；.file = 已经整集下好（或退回了老流程）
    func ready() async throws -> Ready {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            if let f = finished { lock.unlock(); c.resume(returning: .file(f)); return }
            if let e = failure { lock.unlock(); c.resume(throwing: e); return }
            if streamable { lock.unlock(); c.resume(returning: .stream); return }
            readyWaiters.append(c); lock.unlock()
        }
    }

    func finishedFile() async throws -> URL {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            if let f = finished { lock.unlock(); c.resume(returning: f); return }
            if let e = failure { lock.unlock(); c.resume(throwing: e); return }
            doneWaiters.append(c); lock.unlock()
        }
    }

    private func waitData(_ n: Int) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if finished != nil { lock.unlock(); c.resume(); return }
            if let e = failure { lock.unlock(); c.resume(throwing: e); return }
            if available >= n { lock.unlock(); c.resume(); return }
            dataWaiters.append((n, c)); lock.unlock()
        }
    }

    /// 读解密后文件 [off, off+len) 的一段（可能比 len 短，至少 1 字节）
    func read(_ off: Int, _ len: Int) async throws -> Data {
        guard off >= 0, len > 0 else { return Data() }
        if isCancelledFlag { throw CancellationError() }
        let (avail, hdr, total, done) = lock.withLock { (available, headerLen, outLen, finished != nil) }
        guard off < total else { return Data() }
        let n = min(len, total - off)
        if !done, off >= hdr, off > avail + Self.farGap {
            let now = Date()
            if lock.withLock({ now.timeIntervalSince(lastFarLog) > 5 ? { lastFarLog = now; return true }() : false }) {
                HGTrace.log("stream \(vid) 跳读 @\(off / 1024)KB（已下 \(avail / 1024)KB）")
            }
            return try await fetchDecrypted(off, n)
        }
        try await waitData(min(off + n, off + 64 * 1024))
        let got = lock.withLock { finished != nil ? total : available }
        let m = min(n, max(0, got - off))
        guard m > 0, let h = lock.withLock({ readHandle }) else { throw HGError.message("视频读取失败") }
        return try lock.withLock {
            try h.seek(toOffset: UInt64(off))
            return try h.read(upToCount: m) ?? Data()
        }
    }

    /// 还没顺序下到的远处：单独 Range 取源文件对应区间，现场解密
    private func fetchDecrypted(_ outOff: Int, _ n: Int) async throws -> Data {
        guard let v = variant else { throw HGError.message("片源未就绪") }
        try checkAlive()
        let delta = plan?.delta ?? 0
        let src = outOff + delta
        guard src >= 0, src <= HGCencDecryptor.maxBytes, n > 0, n <= 4 * 1024 * 1024 else {
            throw HGError.message("视频读取位置无效")
        }
        // 服务器忽略 Range 返回 200 整集时流式跳过 src 字节、只留 n 字节，绝不整集进内存
        let (data, status, _) = try await fetchCapped(v, range: "bytes=\(src)-\(src + n - 1)", cap: n, skipIf200: src)
        guard status == 206 || status == 200 else { throw HGError.message("视频加载失败（HTTP \(status)）") }
        try checkAlive()
        var buf = [UInt8](data.prefix(n))
        if let plan { try HGCencDecryptor.decrypt(&buf, at: src, plan: plan) }
        return Data(buf)
    }

    // MARK: 下载

    private func run(_ given: HGSource?) async {
        do {
            report(.resolving)
            let first: HGSource
            if let given { first = given } else { first = try await HGAPI.source(vid) }
            var source = first
            var lastErr: Error = HGError.message("没有可用片源")
            for round in 0..<2 {
                if round == 1 {
                    // 绿果核心本地流整轮都放不出来（多为 HTTP 502）：换 JS 核心直连片源再试一轮，
                    // 不然同一集怎么点重试都还是同一条坏线路
                    guard Self.isLocalCore(first), !lock.withLock({ streamable }) else { break }
                    try Task.checkCancellation()
                    HGTrace.log("stream \(vid) 本地流失败（\(lastErr.localizedDescription)），换 JS 核心取源")
                    do { source = try await HGAPI.jsSource(vid) }
                    catch is CancellationError { throw CancellationError() }
                    catch { HGTrace.log("stream \(vid) JS 核心取源也失败：\(error.localizedDescription)"); break }
                }
                // 按清晰度设置排：选中的档在前，下不动再试相邻的档
                let (ordered, want) = HGQuality.ordered(source.variants, pref: pref)
                HGTrace.log("stream \(vid) 清晰度 \(pref.title) 网速 \(HGNetMeter.shared.bps.map { "\(Int($0 / 1000))kbps" } ?? "未测") → \(want.map { "\($0)P" } ?? "-")，可选 \(Set(source.variants.map(\.tier)).sorted(by: >).map { "\($0)P" })")
                for v in ordered.prefix(4) {
                    try Task.checkCancellation()
                    tierInfo = HGTierInfo(chosen: v.tier, variants: source.variants)
                    do {
                        if try await stream(v) { return }
                        // 不能边下边播（moov 在后面等）：整集下载解密
                        HGTrace.log("stream \(vid) 不能边下边播，退回整集下载")
                        let url = try await HGProgressive.whole(v, target: target, session: session, progress: { [weak self] in self?.report($0) })
                        try checkAlive()
                        writeTierInfo()
                        finish(url); return
                    } catch is CancellationError { throw CancellationError() }
                    catch { lastErr = error; resetForRetry() }
                }
            }
            throw lastErr
        } catch {
            if !(error is CancellationError) { HGTrace.log("stream \(vid) 失败：\(error.localizedDescription)") }
            fail(error)
            // 失败 / 取消后清掉自己的半成品（独占名，不碰新任务的）；已完成的不动
            if lock.withLock({ finished == nil }) { try? FileManager.default.removeItem(at: part) }
        }
    }

    /// 返回 false = 这个片源不适合边下边播（交给整集下载）
    private func stream(_ v: HGVariant) async throws -> Bool {
        let (head, total) = try await fetchHead(v)
        if total == 0 { return false }   // 200 且无 Content-Length：大小未知，退回整集下载落盘
        guard total > 0, total <= HGCencDecryptor.maxBytes else { throw HGError.message("视频大小无效") }
        var bytes = [UInt8](head)
        var p: HGCencDecryptor.StreamPlan?
        if let key = v.contentKey, !key.isEmpty {
            // moov 可能比 256KB 大：照 moov 的长度补齐
            let top = HGCencDecryptor.parseBoxes(bytes, 0, bytes.count)
            if top.first(where: { $0.typ == "moov" }) == nil {
                var off = 0
                while off + 8 <= bytes.count {
                    var size = Int(HGCencDecryptor.u32(bytes, off)); let typ = HGCencDecryptor.fourcc(bytes, off + 4)
                    var hdr = 8
                    if size == 1 {
                        guard off + 16 <= bytes.count else { return false }
                        let large = HGCencDecryptor.u64(bytes, off + 8)
                        guard large <= UInt64(Int.max) else { return false }   // largesize 溢出不 trap
                        size = Int(large); hdr = 16
                    } else if size == 0 { size = bytes.count - off }
                    if typ == "mdat" || size < hdr { return false }
                    if typ == "moov" {
                        guard size <= min(total, 16 * 1024 * 1024) - off else { return false }
                        let want = min(off + size + 64 * 1024, total)
                        guard want > bytes.count else { return false }
                        let (more, st, _) = try await fetchCapped(
                            v, range: "bytes=\(bytes.count)-\(want - 1)",
                            cap: want - bytes.count, skipIf200: bytes.count)
                        guard st == 206 || st == 200, !more.isEmpty else { return false }
                        bytes += [UInt8](more)
                        guard bytes.count <= 16 * 1024 * 1024 + 64 * 1024 else { return false }
                        break
                    }
                    if size > bytes.count - off { return false }   // 盒子超出已拿到的头，扫不下去了
                    off += size
                }
            }
            guard let made = try? HGCencDecryptor.streamPlan(head: bytes, total: total, keyHex: key) else { return false }
            p = made
        }
        try checkAlive()
        let header = p?.header ?? []
        let delta = p?.delta ?? 0
        let bodyStart = p?.bodyStart ?? 0
        let out = total - delta
        // 建 .part：先写解密后的文件头，再写文件头里已经带着的那段正文
        try checkAlive()
        _ = try? FileManager.default.removeItem(at: part)
        FileManager.default.createFile(atPath: part.path, contents: nil)
        let w = try FileHandle(forWritingTo: part)
        defer { try? w.close() }
        try w.write(contentsOf: Data(header))
        var src = bodyStart
        if bytes.count > bodyStart {
            var first = Array(bytes[bodyStart...])
            if let p { try HGCencDecryptor.decrypt(&first, at: src, plan: p) }
            try w.write(contentsOf: Data(first))
            src += first.count
        }
        let rh = try FileHandle(forReadingFrom: part)
        HGTrace.log("stream \(vid) 文件头就绪 \(bytes.count / 1024)KB/\(total / 1024)KB 加密=\(p != nil) 头\(header.count)B \(v.tier)P")
        writeTierInfo()   // 先于 resume()：播放器拿到 ready 时就能读到这集是哪一档
        lock.withLock {
            plan = p; variant = v; headerLen = header.count; outLen = out
            available = src - delta; readHandle = rh; streamable = true
        }
        resume()
        // 正文顺序下载（断了从断点续，最多 3 次）
        var tries = 0
        while src < total {
            try checkAlive()
            do {
                for try await chunk in chunks(v, from: src, limit: total - src) {
                    try checkAlive()   // 写盘前查取消：旧任务不许再往文件里写
                    #if DEBUG
                    // 测试用：模拟慢网（模拟器网太快，测不到「拖到还没下到的地方」）
                    if let kbps = Double(ProcessInfo.processInfo.environment["HG_STREAM_THROTTLE_KBPS"] ?? ""), kbps > 0 {
                        try await Task.sleep(for: .seconds(Double(chunk.count) / 1024 / kbps))
                    }
                    #endif
                    var b = [UInt8](chunk)
                    if b.count > total - src { b.removeLast(b.count - (total - src)) }
                    if let p { try HGCencDecryptor.decrypt(&b, at: src, plan: p) }
                    try w.write(contentsOf: Data(b))
                    src += b.count
                    HGNetMeter.shared.add(b.count)
                    lock.withLock { available = src - delta }
                    resume()
                    report(.downloading(Double(src) / Double(total)))
                    if src >= total { break }
                }
                if src < total { throw HGError.message("视频下载中断") }
            } catch is CancellationError { throw CancellationError() }
            catch {
                tries += 1
                if tries > 3 { throw error }
                try await Task.sleep(for: .milliseconds(500 * tries))
            }
        }
        try checkAlive()
        try w.synchronize()
        // 改名与 cancel() 置旗共用同一把锁：要么先改名完成（随后 invalidate 会删 target），
        // 要么先被取消（这里直接抛，绝不把半成品 / 新任务的文件挪到 target 上）
        lock.lock()
        if cancelledFlag { lock.unlock(); throw CancellationError() }
        do {
            _ = try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: part, to: target)
        } catch { lock.unlock(); throw error }
        lock.unlock()
        HGTrace.log("stream \(vid) 整集下完 \(total / 1024)KB")
        finish(target)
        return true
    }

    private func fetchHead(_ v: HGVariant) async throws -> (Data, Int) {
        // 只收文件头大小：服务器忽略 Range 返回 200 整集时也只留前 headBytes 并中止接收，
        // 整集大小取 Content-Length，正文随后由 chunks 流式落盘（或退回整集下载），不进内存
        let (d, status, total) = try await fetchCapped(v, range: "bytes=0-\(Self.headBytes - 1)", cap: Self.headBytes)
        if status == 200 { return (d, total > 0 ? total : (d.count < Self.headBytes ? d.count : 0)) }
        guard status == 206, total > 0 else { throw HGError.message("视频加载失败（HTTP \(status)）") }
        return (d, total)
    }

    private func request(_ v: HGVariant, range: String?, referer ref: String?) throws -> URLRequest {
        // 绿果核心的本地解密流是 http://127.0.0.1，其余片源只认 https
        guard let url = URL(string: v.url), url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else {
            throw HGError.message("片源地址无效")
        }
        var req = URLRequest(url: url)
        req.setValue(v.userAgent.isEmpty ? "Mozilla/5.0" : v.userAgent, forHTTPHeaderField: "User-Agent")
        if let ref, !ref.isEmpty { req.setValue(ref, forHTTPHeaderField: "Referer") }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        return req
    }

    /// 有上限的流式取数：最多收 cap 字节进内存（200 时先流式跳过 skipIf200 字节），
    /// 服务器忽略 Range 返回整集也不会 OOM。与老流程一致：403 时换一次 Referer 并记住选中的。
    /// 返回 (数据, 状态码, 总长)：206 取 Content-Range 的总长，200 取 Content-Length（未知为 0）。
    private func fetchCapped(_ v: HGVariant, range: String, cap: Int, skipIf200: Int = 0) async throws -> (Data, Int, Int) {
        let refs: [String?] = lock.withLock({ referer }).map { [$0] }
            ?? [v.referer.isEmpty ? nil : v.referer, v.referer.isEmpty ? "https://novelquickapp.com/" : nil]
        var last = 0
        for ref in refs {
            try checkAlive()
            let fetch = CappedFetch(cap: cap, skipIf200: skipIf200)
            let (d, status, total) = try await fetch.run(session: session, request: try request(v, range: range, referer: ref))
            last = status
            if last == 403 { continue }
            lock.withLock { referer = ref ?? "" }
            return (d, last, total)
        }
        return (Data(), last, 0)
    }

    private func chunks(_ v: HGVariant, from: Int, limit: Int) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { cont in
            do {
                let req = try request(v, range: "bytes=\(from)-", referer: lock.withLock { referer })
                let feed = ChunkFeed(cont, from: from, limit: limit)
                let t = session.dataTask(with: req)
                t.delegate = feed
                cont.onTermination = { _ in t.cancel() }
                t.resume()
            } catch { cont.finish(throwing: error) }
        }
    }

    // MARK: 状态

    private func resume() {
        lock.lock()
        let avail = available
        let ready = readyWaiters; readyWaiters = []
        var go: [CheckedContinuation<Void, Error>] = []
        dataWaiters.removeAll { if $0.0 <= avail { go.append($0.1); return true }; return false }
        lock.unlock()
        ready.forEach { $0.resume(returning: .stream) }
        go.forEach { $0.resume() }
    }

    private func finish(_ url: URL) {
        lock.lock()
        // 只回调一次：已失败 / 已取消 / 已完成后再 finish 直接丢弃（旧版会二次 onDone 覆盖状态）
        guard finished == nil, failure == nil, !cancelledFlag else { lock.unlock(); return }
        finished = url
        let r = readyWaiters, d = doneWaiters, w = dataWaiters
        readyWaiters = []; doneWaiters = []; dataWaiters = []
        lock.unlock()
        r.forEach { $0.resume(returning: streamable ? .stream : .file(url)) }
        d.forEach { $0.resume(returning: url) }
        w.forEach { $0.1.resume() }
        onDone(true)
    }

    private func fail(_ e: Error) {
        lock.lock()
        guard finished == nil, failure == nil else { lock.unlock(); return }
        failure = e
        let r = readyWaiters, d = doneWaiters, w = dataWaiters
        readyWaiters = []; doneWaiters = []; dataWaiters = []
        lock.unlock()
        r.forEach { $0.resume(throwing: e) }
        d.forEach { $0.resume(throwing: e) }
        w.forEach { $0.1.resume(throwing: e) }
        onDone(false)
    }

    /// 片源全是绿果核心的本地解密流（127.0.0.1）
    private static func isLocalCore(_ s: HGSource) -> Bool {
        !s.variants.isEmpty && s.variants.allSatisfy { URL(string: $0.url)?.host == "127.0.0.1" }
    }

    /// 换下一个片源前：还没开播的状态全部清掉
    private func resetForRetry() {
        lock.withLock {
            if !streamable {
                plan = nil; variant = nil; referer = nil; headerLen = 0; outLen = 0; available = 0
                try? readHandle?.close(); readHandle = nil
            }
        }
        if !lock.withLock({ streamable }) { try? FileManager.default.removeItem(at: part) }
    }

    // MARK: 老流程（整集下载 → 整集解密）

    static func whole(_ v: HGVariant, target: URL, session: URLSession,
                      progress: (@Sendable (HGMediaCache.Phase) -> Void)?) async throws -> URL {
        // 绿果核心的本地解密流是 http://127.0.0.1，其余片源只认 https
        guard let url = URL(string: v.url), url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1") else {
            throw HGError.message("片源地址无效")
        }
        if url.host == "127.0.0.1" { LVCore.shared.ensureMediaAlive() }
        var referers: [String?] = [v.referer.isEmpty ? nil : v.referer]
        referers.append(v.referer.isEmpty ? "https://novelquickapp.com/" : nil)
        var lastStatus = 0
        for referer in referers {
            var req = URLRequest(url: url)
            req.setValue(v.userAgent.isEmpty ? "Mozilla/5.0" : v.userAgent, forHTTPHeaderField: "User-Agent")
            if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
            let watcher = ProgressWatcher { progress?(.downloading($0)) }
            let file: URL, response: URLResponse
            do {
                (file, response) = try await session.download(for: req, delegate: watcher)
            } catch {
                if watcher.exceeded { throw HGError.message("视频大小无效") }   // 下载途中超上限被掐
                throw error
            }
            defer { try? FileManager.default.removeItem(at: file) }
            lastStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            if lastStatus == 403 { continue }
            guard lastStatus == 200 else { throw HGError.message("视频下载失败（HTTP \(lastStatus)）") }
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0, size <= HGCencDecryptor.maxBytes else { throw HGError.message("视频大小无效") }
            try Task.checkCancellation()
            var plain = try Data(contentsOf: file)
            try Task.checkCancellation()
            if let key = v.contentKey, !key.isEmpty {
                progress?(.decrypting)
                plain = try HGCencDecryptor.decrypt(plain, keyHex: key)
            }
            // 独占临时名 + 写 / 改名前查取消：被顶替的旧任务不许覆盖新任务已落地的文件
            let tmp = target.deletingLastPathComponent()
                .appendingPathComponent(target.deletingPathExtension().lastPathComponent + ".\(UUID().uuidString).part")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try Task.checkCancellation()
            try plain.write(to: tmp, options: .atomic)
            try Task.checkCancellation()
            _ = try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: tmp, to: target)
            return target
        }
        throw HGError.message("视频下载失败（HTTP \(lastStatus)）")
    }
}

/// URLSession 数据任务 → 一块一块的 Data（不攒整集）。
/// 服务器忽略 Range 返回 200 整集时流式跳过已下部分、其余照常落盘；产出总量钳在 limit 内，超限掐断。
private final class ChunkFeed: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let cont: AsyncThrowingStream<Data, Error>.Continuation
    private let from: Int
    private let limit: Int
    private var skip = 0
    private var yielded = 0
    private var done = false
    private let lock = NSLock()
    init(_ c: AsyncThrowingStream<Data, Error>.Continuation, from: Int, limit: Int) {
        cont = c; self.from = from; self.limit = max(limit, 0)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 206 {
            // Content-Range 起点对不上 = 服务器给了错区间，宁可失败重试也不写坏文件
            if let cr = http?.value(forHTTPHeaderField: "Content-Range"),
               let start = cr.split(separator: " ").last?.split(separator: "-").first.flatMap({ Int($0) }),
               start != from {
                lock.withLock { done = true }
                cont.finish(throwing: HGError.message("视频加载失败（区间不符）"))
                completionHandler(.cancel); return
            }
            skip = 0
        } else if code == 200 {
            skip = from   // 忽略 Range：整集从头来，流式跳过已有的部分
        } else {
            lock.withLock { done = true }
            cont.finish(throwing: HGError.message("视频加载失败（HTTP \(code)）"))
            completionHandler(.cancel); return
        }
        if response.expectedContentLength > Int64(skip + limit) {
            lock.withLock { done = true }
            cont.finish(throwing: HGError.message("视频大小无效"))
            completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var chunk = data
        lock.lock()
        if done { lock.unlock(); return }
        if skip > 0 {
            let drop = min(skip, chunk.count); skip -= drop; chunk = chunk.dropFirst(drop)
        }
        let room = limit - yielded
        if chunk.count > room { chunk = chunk.prefix(max(room, 0)) }
        yielded += chunk.count
        let full = yielded >= limit
        if full { done = true }
        lock.unlock()
        if !chunk.isEmpty { cont.yield(chunk) }
        if full { cont.finish(); dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let already = lock.withLock { () -> Bool in let d = done; done = true; return d }
        if already { return }
        if let error { cont.finish(throwing: error) } else { cont.finish() }
    }
}

/// 有上限的流式取数（文件头 / moov 补齐 / 跳读）：最多收 cap 字节，200 时先跳过 skipIf200 字节。
/// 收满即掐断连接返回，不等整集下完——服务器忽略 Range 也不会把整集塞进内存。
private final class CappedFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let cap: Int
    private let skipIf200: Int
    private var skip = 0
    private var data = Data()
    private var status = 0
    private var total = 0
    private var cont: CheckedContinuation<(Data, Int, Int), Error>?
    private var task: URLSessionDataTask?
    private var done = false
    private let lock = NSLock()
    init(cap: Int, skipIf200: Int) { self.cap = max(cap, 0); self.skipIf200 = max(skipIf200, 0) }

    func run(session: URLSession, request: URLRequest) async throws -> (Data, Int, Int) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.lock()
                cont = c
                let t = session.dataTask(with: request)
                task = t
                t.delegate = self
                lock.unlock()
                t.resume()
            }
        } onCancel: { [self] in
            lock.withLock { task }?.cancel()
        }
    }

    private func finish(_ result: Result<(Data, Int, Int), Error>) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let c = cont; cont = nil
        let t = task
        lock.unlock()
        t?.cancel()
        c?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        status = http?.statusCode ?? 0
        if status == 206 {
            total = Int((http?.value(forHTTPHeaderField: "Content-Range") ?? "").split(separator: "/").last ?? "") ?? 0
            skip = 0
        } else if status == 200 {
            total = response.expectedContentLength > 0 ? Int(response.expectedContentLength) : 0
            skip = skipIf200
        }
        if total > HGCencDecryptor.maxBytes {
            completionHandler(.cancel)
            finish(.failure(HGError.message("视频大小无效")))
            return
        }
        if status != 200 && status != 206 {
            completionHandler(.cancel)
            finish(.success((Data(), status, total)))
            return
        }
        completionHandler(.allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var piece = chunk
        lock.lock()
        if skip > 0 {
            let drop = min(skip, piece.count); skip -= drop; piece = piece.dropFirst(drop)
        }
        let room = cap - data.count
        if piece.count > room { piece = piece.prefix(max(room, 0)) }
        data.append(piece)
        let full = data.count >= cap
        let snapshot = (data, status, total)
        lock.unlock()
        if full { finish(.success(snapshot)) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            // 自己收满掐断触发的取消已在 finish 里处理；走到这里的都是真错误
            finish(.failure(error))
        } else {
            lock.lock(); let snapshot = (data, status, total); lock.unlock()
            finish(.success(snapshot))
        }
    }
}

/// 观察下载任务的 Progress，节流后回报 0…1。
final class ProgressWatcher: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let report: (Double) -> Void
    private var observation: NSKeyValueObservation?
    private var last = Date.distantPast
    /// 下载途中超过整集上限被掐断（整集落盘也不能无限吃磁盘）
    private(set) var exceeded = false
    init(_ report: @escaping (Double) -> Void) { self.report = report }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            guard let self, Date().timeIntervalSince(self.last) > 0.15 else { return }
            self.last = Date()
            self.report(p.fractionCompleted)
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > Int64(HGCencDecryptor.maxBytes)
            || totalBytesExpectedToWrite > Int64(HGCencDecryptor.maxBytes) {
            exceeded = true
            downloadTask.cancel()
        }
    }
}

/// AVPlayer 读 hgs://<vid>.mp4 → 从 HGProgressive 拿解密后的字节。AVURLAsset 对 delegate 是弱引用，播放器要自己持有。
final class HGStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let queue = DispatchQueue(label: "hg.stream.loader")
    static let scheme = "hgs"
    let source: HGProgressive
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]   // 只在 queue 上读写

    init(_ p: HGProgressive) { source = p }

    func makeAsset() -> AVURLAsset {
        var comps = URLComponents(); comps.scheme = Self.scheme; comps.host = "stream"
        comps.path = "/\(HGMediaCache.safeName(source.vid)).mp4"
        let asset = AVURLAsset(url: comps.url ?? URL(fileURLWithPath: "/dev/null"))
        asset.resourceLoader.setDelegate(self, queue: Self.queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        let p = source
        tasks[id] = Task { [weak self] in
            await HGStreamLoader.serve(loadingRequest, p)
            HGStreamLoader.queue.async { self?.tasks[id] = nil }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        tasks.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }

    private static func serve(_ r: AVAssetResourceLoadingRequest, _ p: HGProgressive) async {
        do {
            let total = p.totalLength
            if let info = r.contentInformationRequest {
                info.contentType = AVFileType.mp4.rawValue
                info.contentLength = Int64(total)
                info.isByteRangeAccessSupported = true
            }
            if let dr = r.dataRequest {
                guard dr.requestedOffset >= 0, dr.requestedOffset <= Int64(total), dr.requestedLength >= 0 else {
                    if !r.isCancelled { r.finishLoading(with: HGError.message("视频读取位置无效")) }
                    return
                }
                var off = Int(dr.requestedOffset)
                let end = dr.requestsAllDataToEndOfResource ? total : min(total, off + min(dr.requestedLength, total))
                while off < end {
                    try Task.checkCancellation()
                    let d = try await p.read(off, min(512 * 1024, end - off))
                    if d.isEmpty { break }
                    try Task.checkCancellation()
                    dr.respond(with: d)
                    off += d.count
                }
            }
            if !Task.isCancelled { r.finishLoading() }
        } catch is CancellationError {
        } catch {
            if !r.isCancelled { r.finishLoading(with: error) }
        }
    }
}
