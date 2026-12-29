import Foundation
import JavaScriptCore

/// 在 JavaScriptCore 里跑上游红果核心（签名 / 设备注册 / 目录 / 搜索 / 取源）。
/// 所有 JS 调用都串行在 `queue` 上；Native.* 桥与安卓版同名同语义。
final class HGCore: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = HGCore()
    /// JS 桥单响应上限：目录 / 搜索 / 取源 JSON 远小于此；超限流式掐断，不整包进内存再 base64 放大
    private static let maxResponseBytes = 16 << 20

    private let queue = DispatchQueue(label: "hg.core.js")
    private var context: JSContext!
    private var callSeq = 0
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private var tasks: [Int: URLSessionTask] = [:]
    /// 流式接收中的响应（taskIdentifier → 上下文），delegate 回调线程与 JS queue 并发访问，靠 bufferLock
    private struct Incoming {
        let id: Int
        let url: URL
        let binary: Bool
        var response: HTTPURLResponse?
        var data = Data()
        var tooLarge = false
    }
    private var incoming: [Int: Incoming] = [:]
    private let bufferLock = NSLock()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()
    var log: (String) -> Void = { print("[HG]", $0) }

    private override init() {
        super.init()
        queue.sync { self.boot() }
    }

    private func boot() {
        let ctx = JSContext()!
        ctx.exceptionHandler = { [weak self] _, value in self?.log("JS 异常: \(value?.toString() ?? "?")") }
        let native = JSValue(newObjectIn: ctx)!
        func def(_ name: String, _ block: Any) { native.setObject(block, forKeyedSubscript: name as NSString) }
        let b64 = { (s: String) in Data(base64Encoded: s) ?? Data() }

        def("log", { [weak self] (s: String) in
            self?.log(s)
            // 发评论、取源的结果落到真机日志，方便拉回来看（不含 cookie / 密钥 / 地址）
            if s.hasPrefix("comment/") || s.hasPrefix("source ") || s.hasPrefix("video_detail") || s.hasPrefix("account write") || s.hasPrefix("account read") { HGTrace.log(s) }
        } as @convention(block) (String) -> Void)
        def("timer", { [weak self] (id: Int, ms: Double) in
            self?.queue.asyncAfter(deadline: .now() + ms / 1000) {
                self?.context.objectForKeyedSubscript("__timerFire")?.call(withArguments: [id])
            }
        } as @convention(block) (Int, Double) -> Void)
        def("random", { (n: Int) in HGNativeCrypto.random(n).base64EncodedString() } as @convention(block) (Int) -> String)
        def("digest", { [weak self] (alg: String, data: String) -> String? in
            self?.guarded { try HGNativeCrypto.digest(alg, b64(data)).base64EncodedString() }
        } as @convention(block) (String, String) -> String?)
        def("crypt", { [weak self] (decrypt: Bool, alg: String, key: String, iv: String, padding: Bool, data: String) -> String? in
            self?.guarded { try HGNativeCrypto.crypt(decrypt: decrypt, algorithm: alg, key: b64(key), iv: b64(iv), padding: padding, data: b64(data)).base64EncodedString() }
        } as @convention(block) (Bool, String, String, String, Bool, String) -> String?)
        def("gzip", { [weak self] (data: String) -> String? in
            self?.guarded { try HGNativeCrypto.gzip(b64(data)).base64EncodedString() }
        } as @convention(block) (String) -> String?)
        def("gunzip", { [weak self] (data: String, limit: Int) -> String? in
            self?.guarded { try HGNativeCrypto.gunzip(b64(data), limit: min(limit, 2 * 1024 * 1024)).base64EncodedString() }
        } as @convention(block) (String, Int) -> String?)
        def("request", { [weak self] (id: Int, raw: String) in self?.request(id: id, raw: raw) } as @convention(block) (Int, String) -> Void)
        def("cancel", { [weak self] (id: Int) in
            guard let self else { return }
            let task = self.tasks.removeValue(forKey: id)
            if let task { self.bufferLock.withLock { self.incoming[task.taskIdentifier] = nil } }
            task?.cancel()
        } as @convention(block) (Int) -> Void)
        def("kvGet", { (k: String) -> String? in HGKeychain.get(k) } as @convention(block) (String) -> String?)
        def("kvSet", { (k: String, v: String) in HGKeychain.set(k, v) } as @convention(block) (String, String) -> Void)
        def("kvDel", { (k: String) in HGKeychain.delete(k) } as @convention(block) (String) -> Void)
        def("done", { [weak self] (callId: Int, json: String) in self?.finish(callId: callId, json: json) } as @convention(block) (Int, String) -> Void)
        ctx.setObject(native, forKeyedSubscript: "Native" as NSString)

        // 先用热更下来、验签通过的核心（HGCoreUpdater），没有或跑挂了再用 App 自带的
        context = ctx
        if HGCore.overrideScript == nil, let hot = HGCoreUpdater.localScript() {
            ctx.evaluateScript(hot.text, withSourceURL: hot.url)
            if let hg = ctx.objectForKeyedSubscript("HG"), !hg.isUndefined {
                version = hot.version
                HGTrace.log("core hot: 用热更核心 v\(hot.version)")
                return
            }
            HGTrace.log("core hot: v\(hot.version) 加载失败，删掉退回自带核心")
            HGCoreUpdater.discardLocal()
            boot()
            return
        }
        guard let url = Bundle.main.url(forResource: "hgcore", withExtension: "js") ?? HGCore.overrideScript,
              let script = try? String(contentsOf: url, encoding: .utf8) else { log("找不到 hgcore.js"); return }
        version = 0
        ctx.evaluateScript(script, withSourceURL: url)
    }

    /// 当前 JS 核心的热更版本；0 = App 自带
    private(set) var version = 0

    /// 热更下好新核心后换上：等手上的调用跑完（不打断正在取的源），再重建 JS 环境。
    func reloadWhenIdle() {
        queue.async {
            guard self.pending.isEmpty, self.tasks.isEmpty else {
                self.queue.asyncAfter(deadline: .now() + 2) { self.reloadWhenIdle() }
                return
            }
            self.boot()
        }
    }

    /// 启动后查一次热更新，有新的就换上
    static func startHotUpdate() {
        Task.detached(priority: .utility) {
            if await HGCoreUpdater.checkForUpdate() { HGCore.shared.reloadWhenIdle() }
        }
    }

    /// 命令行自测时指定 hgcore.js 路径（App 内走 Bundle）。
    nonisolated(unsafe) static var overrideScript: URL?

    /// Native 原语出错时抛回 JS（JS 侧 try/catch 能接住）。
    private func guarded(_ body: () throws -> String) -> String? {
        do { return try body() } catch {
            context.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: context)
            return nil
        }
    }

    // MARK: - 网络（对应 shims/transport.js）

    private func request(id: Int, raw: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let urlString = obj["url"] as? String, let url = URL(string: urlString), url.scheme == "https" else {
            reply(id, ["error": "请求地址无效", "code": "ERR_NETWORK"]); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = (obj["method"] as? String) ?? "GET"
        req.timeoutInterval = max(0.5, min(30, ((obj["timeout"] as? Double) ?? 15000) / 1000))
        for (k, v) in (obj["headers"] as? [String: Any]) ?? [:] {
            if ["host", "connection", "accept-encoding", "content-length"].contains(k.lowercased()) { continue }
            req.setValue("\(v)", forHTTPHeaderField: k)
        }
        if req.httpMethod == "POST", let body = obj["body"] as? String { req.httpBody = Data(base64Encoded: body) }
        let task = session.dataTask(with: req)
        bufferLock.withLock {
            incoming[task.taskIdentifier] = Incoming(id: id, url: url, binary: obj["binary"] as? Bool == true)
        }
        tasks[id] = task
        task.resume()
    }

    // 流式接收：Content-Length 或实际字节超上限立即掐断（旧版 completion handler 整包进内存无上限）
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let over = response.expectedContentLength > Int64(Self.maxResponseBytes)
        bufferLock.withLock {
            incoming[dataTask.taskIdentifier]?.response = response as? HTTPURLResponse
            if over { incoming[dataTask.taskIdentifier]?.tooLarge = true }
        }
        completionHandler(over ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let over = bufferLock.withLock { () -> Bool in
            guard var inc = incoming[dataTask.taskIdentifier] else { return true }
            if inc.data.count + data.count > Self.maxResponseBytes {
                inc.tooLarge = true; inc.data = Data()
                incoming[dataTask.taskIdentifier] = inc
                return true
            }
            inc.data.append(data)
            incoming[dataTask.taskIdentifier] = inc
            return false
        }
        if over { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let inc = bufferLock.withLock({ incoming.removeValue(forKey: task.taskIdentifier) }) else { return }
        queue.async { [weak self] in
            guard let self, self.tasks.removeValue(forKey: inc.id) != nil else { return } // 已取消
            if inc.tooLarge {
                self.reply(inc.id, ["error": "响应过大", "code": "ERR_NETWORK"])
                return
            }
            if let error = error as NSError? {
                let timed = error.code == NSURLErrorTimedOut
                self.reply(inc.id, ["error": timed ? "网络超时，请重试" : "网络请求失败，请检查网络后重试", "code": timed ? "ETIMEDOUT" : "ERR_NETWORK"])
                return
            }
            let http = inc.response
            var headers: [String: Any] = [:]
            if let loc = http?.value(forHTTPHeaderField: "Location") { headers["location"] = loc }
            // URLSession 把多条 Set-Cookie 合并成一行，按 HTTPCookie 拆开还原成 name=value。
            if let http, let fields = http.allHeaderFields as? [String: String],
               fields.keys.contains(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }) {
                headers["set-cookie"] = HTTPCookie.cookies(withResponseHeaderFields: fields, for: inc.url).map { "\($0.name)=\($0.value)" }
            }
            let status = http?.statusCode ?? 0
            let payload = (200..<300).contains(status) ? inc.data : Data()
            let body = inc.binary ? payload.base64EncodedString() : String(decoding: payload, as: UTF8.self)
            self.reply(inc.id, ["status": status, "headers": headers, "data": body])
        }
    }

    /// 签名绑定最终 URL：一律不自动跟随跳转，交给 JS 判断。
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private func reply(_ id: Int, _ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        context.objectForKeyedSubscript("__nativeResponse")?.call(withArguments: [id, String(decoding: data, as: UTF8.self)])
    }

    // MARK: - 调用 JS 导出的 HG.*

    private func finish(callId: Int, json: String) {
        guard let cont = pending.removeValue(forKey: callId) else { return }
        guard json.utf8.count <= Self.maxResponseBytes else {
            cont.resume(throwing: HGError.message("核心返回数据过大")); return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            cont.resume(throwing: HGError.message("核心返回无效数据")); return
        }
        if obj["ok"] as? Bool == true { cont.resume(returning: obj["value"] ?? NSNull()) }
        else {
            let e = obj["error"] as? [String: Any]
            cont.resume(throwing: HGError.js((e?["message"] as? String) ?? "未知错误", code: (e?["code"] as? String) ?? ""))
        }
    }

    func call(_ method: String, _ args: [Any]) async throws -> Any {
        let callId: Int = queue.sync { callSeq += 1; return callSeq }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    guard let hg = self.context?.objectForKeyedSubscript("HG"), !hg.isUndefined else {
                        cont.resume(throwing: HGError.message("核心未加载")); return
                    }
                    self.pending[callId] = cont
                    hg.invokeMethod(method, withArguments: [callId] + args)
                }
            }
        } onCancel: {
            self.queue.async { self.context?.objectForKeyedSubscript("HG")?.invokeMethod("cancel", withArguments: [callId]) }
        }
    }

    func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
