import SwiftUI
import UIKit
import CryptoKit
import ImageIO

/// 封面 / 头像缓存。
/// AsyncImage 每次出现都先显示占位、再走网络/URLCache 解码一遍，翻回来就是一闪一闪重新加载。
/// 这里两级：内存（解码好的 UIImage，命中时同步出图，不闪）+ 磁盘（Caches/hg-covers，按 URL 的 SHA256 存原始字节，
/// 重启 App 也不用重下）。磁盘超过上限时启动后按最久没用的先删。「缓存管理」清理会一起清掉。
final class HGImageCache: @unchecked Sendable {
    static let shared = HGImageCache()
    static let directoryName = "hg-covers"
    /// 磁盘上限 300MB；一张封面 30~80KB，够存几千张
    static let diskLimit: Int64 = 300 << 20
    /// 单图字节上限（封面 30~80KB，16MB 已极宽裕）：超限流式中止，不整包进内存
    static let maxBytes = 16 << 20
    /// 单图像素上限：4096×4096（解码位图约 64MB）；边长上限 8192，防解压炸弹 OOM
    static let maxPixels: Double = 4096 * 4096
    static let maxDimension: Double = 8192

    let directory: URL
    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var inflight: [String: (UUID, Task<UIImage?, Never>)] = [:]
    /// removeAll 代次：清理后迟到的下载不许把文件 / 内存条目写回来
    private var generation = 0
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = nil                       // 自己管磁盘，不再让 URLCache 存第二份
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 6
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    private init() {
        directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Self.directoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        memory.totalCostLimit = 80 << 20       // 解码后的位图，约 80MB
    }

    private func key(_ url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 内存命中（同步，给视图第一帧用，命中就不显示占位）
    func cached(_ url: URL) -> UIImage? { memory.object(forKey: key(url) as NSString) }

    /// 原始字节（给取主色用）：磁盘 → 网络。磁盘命中也要验可解码，坏文件删掉重下，不返回毒化字节
    func data(_ url: URL) async -> Data? {
        if url.isFileURL { return Self.readCapped(url) }
        let k = key(url)
        let file = directory.appendingPathComponent(k)
        if let d = Self.readCapped(file) {
            if Self.validatedImage(d) != nil { return d }
            try? FileManager.default.removeItem(at: file)   // 毒化条目：删掉，走网络重下
        }
        _ = await image(url)
        guard let d = Self.readCapped(file), Self.validatedImage(d) != nil else { return nil }
        return d
    }

    /// 读文件前先看大小，超上限不读（防磁盘里躺着的巨型坏文件被整包载入内存）
    private static func readCapped(_ file: URL) -> Data? {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= maxBytes else { return nil }
        return try? Data(contentsOf: file)
    }

    /// 字节 → 可用图片：可解码且像素 / 边长在上限内才算数（错误页、截断图、解压炸弹都拒绝）
    private static func validatedImage(_ bytes: Data) -> UIImage? {
        guard !bytes.isEmpty, bytes.count <= maxBytes, let img = UIImage(data: bytes) else { return nil }
        let w = Double(img.size.width * img.scale), h = Double(img.size.height * img.scale)
        guard w > 0, h > 0, w <= maxDimension, h <= maxDimension, w * h <= maxPixels else { return nil }
        return img
    }

    /// 内存 → 磁盘 → 网络；同一个地址同时只下一次
    func image(_ url: URL) async -> UIImage? {
        let k = key(url)
        if let hit = memory.object(forKey: k as NSString) { return hit }
        lock.lock()
        if let t = inflight[k] { lock.unlock(); return await t.1.value }
        let token = UUID()
        let gen = generation
        let task = Task.detached(priority: .userInitiated) { [self] () -> UIImage? in
            let file = directory.appendingPathComponent(k)
            var bytes = url.isFileURL ? Self.readCapped(url) : Self.readCapped(file)   // 离线封面直接读本地
            if let cached = bytes, Self.validatedImage(cached) == nil {
                // 磁盘毒化（200 错误页 / 截断图曾被写盘）：删掉重下，不再永远命中坏图
                if !url.isFileURL { try? FileManager.default.removeItem(at: file) }
                bytes = nil
            }
            if bytes != nil, !url.isFileURL {
                // 摸一下修改时间，超限清理时按「最久没用」删
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            } else if bytes == nil, !url.isFileURL {
                if let d = await download(url) {
                    bytes = d
                    // 写盘前已在 download 里验过可解码 + 上限；清理代次变了就不写回
                    if lock.withLock({ generation == gen }) { try? d.write(to: file, options: .atomic) }
                }
            }
            guard let bytes, let img = Self.validatedImage(bytes) else { return nil }
            // 提前解码，滚动时不卡主线程
            let ready = img.preparingForDisplay() ?? img
            let cost = Int(min(Double(ready.size.width * ready.size.height * ready.scale * ready.scale * 4),
                               Double(80 << 20)))
            if lock.withLock({ generation == gen }) {
                memory.setObject(ready, forKey: k as NSString, cost: cost)
            }
            return ready
        }
        inflight[k] = (token, task)
        lock.unlock()
        let img = await task.value
        lock.lock(); if inflight[k]?.0 == token { inflight[k] = nil }; lock.unlock()
        return img
    }

    /// 流式下载单图：状态须 200、类型须 image/*（缺失 / octet-stream 放行靠解码兜底）、
    /// Content-Length 与实际字节都受 maxBytes 上限，超限立即中止；验可解码后才返回（供写盘）。
    private func download(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (stream, resp) = try? await session.bytes(for: req) else { return nil }
        let http = resp as? HTTPURLResponse
        guard http?.statusCode == 200 else { return nil }
        if let type = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           !type.hasPrefix("image/"), !type.hasPrefix("application/octet-stream") { return nil }
        if resp.expectedContentLength > Int64(Self.maxBytes) { return nil }
        var d = Data()
        d.reserveCapacity(min(max(Int(resp.expectedContentLength), 0), Self.maxBytes))
        do {
            for try await byte in stream {
                d.append(byte)
                if d.count > Self.maxBytes { return nil }   // 超限中止，不继续攒内存
            }
        } catch { return nil }
        guard Self.validatedImage(d) != nil else { return nil }   // 200 错误页到此被拦，不落盘
        return d
    }

    // MARK: 小图（片塔）

    private func thumbKey(_ url: URL, _ longest: CGFloat) -> NSString { "\(key(url))@\(Int(longest))" as NSString }
    func cachedThumb(_ url: URL, longest: CGFloat) -> UIImage? { memory.object(forKey: thumbKey(url, longest)) }

    /// 只解码到最长边 longest 像素；跟原图共用一份磁盘缓存。滑走了（任务取消）就不再下
    func thumb(_ url: URL, longest: CGFloat) async -> UIImage? {
        let k = thumbKey(url, longest)
        if let hit = memory.object(forKey: k) { return hit }
        let file = directory.appendingPathComponent(key(url))
        let work = Task.detached(priority: .userInitiated) { [self] () -> UIImage? in
            var bytes = try? Data(contentsOf: url.isFileURL ? url : file)
            if let b = bytes, !url.isFileURL, Self.validatedImage(b) == nil {
                try? FileManager.default.removeItem(at: file)   // 毒缓存自愈，重新下
                bytes = nil
            }
            if bytes != nil {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            } else if !url.isFileURL, let d = await download(url) {
                bytes = d
                try? d.write(to: file, options: .atomic)
            }
            guard !Task.isCancelled, let bytes, let src = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: longest
                  ] as CFDictionary) else { return nil }
            let img = UIImage(cgImage: cg)
            memory.setObject(img, forKey: k, cost: cg.bytesPerRow * cg.height)
            return img
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// 清理：内存 + 磁盘全部
    @discardableResult
    func removeAll() -> Bool {
        lock.lock()
        generation += 1                 // 在途下载迟到完成也不许写回
        let tasks = inflight.values.map { $0.1 }
        inflight.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
        memory.removeAllObjects()
        let fm = FileManager.default
        let ok = (try? fm.removeItem(at: directory)) != nil || !fm.fileExists(atPath: directory.path)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        return ok
    }

    /// 启动后台：磁盘超过上限就按最久没用的先删，删到上限的 80%
    func trimIfNeeded() {
        Task.detached(priority: .background) { [directory] in
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
            var rows: [(URL, Int64, Date)] = files.compactMap {
                guard let v = try? $0.resourceValues(forKeys: Set(keys)) else { return nil }
                return ($0, Int64(v.fileSize ?? 0), v.contentModificationDate ?? .distantPast)
            }
            var total = rows.reduce(0) { $0 + $1.1 }
            guard total > Self.diskLimit else { return }
            rows.sort { $0.2 < $1.2 }
            for (url, size, _) in rows where total > Self.diskLimit * 8 / 10 {
                if (try? fm.removeItem(at: url)) != nil { total -= size }
            }
        }
    }
}

/// AsyncImage 的替身：内存命中第一帧就出图（不闪占位），否则磁盘 / 网络加载后淡入
struct HGCachedImage<Placeholder: View>: View {
    let url: URL?
    /// true = 完整显示不裁切（台标）；默认铺满
    var fit = false
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var loaded: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        let now = (loadedURL == url ? loaded : nil) ?? url.flatMap { HGImageCache.shared.cached($0) }
        ZStack {
            if let now {
                Image(uiImage: now).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else { loaded = nil; loadedURL = nil; return }
            if HGImageCache.shared.cached(url) != nil { return }
            let img = await HGImageCache.shared.image(url)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { loaded = img; loadedURL = url }
        }
    }
}
