// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Observation
import AVFoundation
import ImageIO
import PDFKit
import SwiftUI

struct MediaKey: Hashable {
    let archive: URL
    let identity: PayloadCache.SourceIdentity?
    let fallbackFrame: UUID?
    let volumeGeneration: UUID?
    let mountPoint: URL?
    let path: String
    let pixel: Int
    let generation: UInt64
    let version: Int
}

/// 图片、PDF、视频首帧和挂载卷上的包图标共享缓存与并发额度。
@MainActor
@Observable
final class ThumbnailStore {
    static let shared = ThumbnailStore()
    static let countLimit = 400
    static let bytesLimit: Int64 = 64 * 1024 * 1024

    private final class CacheKey: NSObject {
        let value: MediaKey
        init(_ value: MediaKey) { self.value = value }
        override var hash: Int { value.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? CacheKey)?.value == value }
    }

    private final class CachedImage {
        let image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }

    private final class Request {
        let render: () async throws -> CGImage?
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
        var task: Task<Void, Never>?

        init(render: @escaping () async throws -> CGImage?) { self.render = render }
    }

    private let cache = NSCache<CacheKey, CachedImage>()
    @ObservationIgnored private var requests: [MediaKey: Request] = [:]
    @ObservationIgnored private var pending: [MediaKey] = []
    @ObservationIgnored private var activeRenders = 0
    private(set) var version = 0

    init() {
        cache.countLimit = Self.countLimit
        cache.totalCostLimit = Int(Self.bytesLimit)
    }

    func clear() {
        version &+= 1
        cache.removeAllObjects()
        let obsolete = requests.values
        requests.removeAll()
        pending.removeAll()
        for request in obsolete {
            request.task?.cancel()
            for waiter in request.waiters.values { waiter.resume(returning: nil) }
            request.waiters.removeAll()
        }
    }

    private static let imageExts: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "bmp"
    ]
    private static let imageSizeLimit: Int64 = 12 * 1024 * 1024
    private static let pdfSizeLimit: Int64 = 40 * 1024 * 1024
    private static let videoSizeLimit: Int64 = 50 * 1024 * 1024
    // AVFoundation 不支持 MKV、AVI。
    nonisolated private static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mpg", "mpeg"]

    private func supports(_ entry: ArchiveEntry) -> Bool {
        guard entry.isRegularFile else { return false }
        if Self.imageExts.contains(entry.ext) { return entry.size <= Self.imageSizeLimit }
        if entry.ext == "pdf" { return entry.size <= Self.pdfSizeLimit }
        if Self.videoExts.contains(entry.ext) { return entry.size <= Self.videoSizeLimit }
        return false
    }

    func key(for entry: ArchiveEntry, model: ArchiveModel, maxPixel: CGFloat) -> MediaKey? {
        guard let frame = model.current, model.hasArchiveContents,
              !model.payloads.isLocked(frame.archive) else { return nil }
        let mountPoint = frame.installation?.volume?.mounted.mountPoint
        guard (entry.isPackage && mountPoint != nil) || supports(entry) else { return nil }
        return MediaKey(archive: frame.archive, identity: frame.expectedIdentity,
                        fallbackFrame: frame.expectedIdentity == nil ? frame.id : nil,
                        volumeGeneration: frame.installation?.volume?.generation, mountPoint: mountPoint, path: entry.path, pixel: Int(maxPixel.rounded()),
                        generation: model.payloads.generation(for: frame.archive), version: version)
    }

    func cached(forKey key: MediaKey) -> CGImage? {
        cache.object(forKey: CacheKey(key))?.image
    }

    /// 位图实际占的字节，包括按行对齐产生的填充。
    nonisolated static func cost(of image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }

    func loadMedia(for entry: ArchiveEntry, model: ArchiveModel, request: MediaKey) async -> CGImage? {
        let pixel = CGFloat(request.pixel)
        guard key(for: entry, model: model, maxPixel: pixel) == request else { return nil }
        return await load(request) {
            guard self.key(for: entry, model: model, maxPixel: pixel) == request else {
                throw ArchiveError.cancelled
            }
            let ext = entry.ext
            if let volume = model.installation?.volume {
                return try await volume.readInBackground { mounted in
                    let url = try DMGSession.entryURL(entry.path, in: mounted)
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                    guard entry.isPackage ? values.isDirectory == true : values.isRegularFile == true else {
                        throw ArchiveError.unsafePath(entry.path)
                    }
                    return entry.isPackage ? Self.packageIcon(at: url, pixel: pixel)
                        : Self.render(url: url, ext: ext, maxPixel: pixel)
                }
            }

            let url: URL? = await withCheckedContinuation { continuation in
                model.payloadURL(for: entry) { url in
                    if let url { ScratchUsage.shared.beginWork(on: url.path) }
                    continuation.resume(returning: url)
                }
            }
            guard let url else { throw ArchiveError.cancelled }
            defer { ScratchUsage.shared.endWork(on: url.path) }
            try Task.checkCancellation()
            let render = Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return nil as CGImage? }
                return Self.render(url: url, ext: ext, maxPixel: pixel)
            }
            return await withTaskCancellationHandler {
                await render.value
            } onCancel: {
                render.cancel()
            }
        }
    }

    /// 同一请求共享一次渲染。取消最后一个订阅者时丢弃排队工作或取消正在运行的任务。
    func load(_ key: MediaKey, render: @escaping () async throws -> CGImage?) async -> CGImage? {
        guard !Task.isCancelled, key.version == version else { return nil }
        if let hit = cache.object(forKey: CacheKey(key)) { return hit.image }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                if let existing = requests[key] {
                    existing.waiters[id] = continuation
                } else {
                    let request = Request(render: render)
                    request.waiters[id] = continuation
                    requests[key] = request
                    pending.append(key)
                    startNext()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiter(id, for: key) }
        }
    }

    private func cancelWaiter(_ id: UUID, for key: MediaKey) {
        guard let request = requests[key], let waiter = request.waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: nil)
        guard request.waiters.isEmpty else { return }
        requests.removeValue(forKey: key)
        if let task = request.task {
            task.cancel()
        } else {
            pending.removeAll { $0 == key }
        }
    }

    private func startNext() {
        guard activeRenders < 4, !pending.isEmpty else { return }
        let key = pending.removeFirst()
        guard let request = requests[key] else { return }
        activeRenders += 1
        request.task = Task {
            var image: CGImage?
            do {
                try Task.checkCancellation()
                image = try await request.render()
                try Task.checkCancellation()
                if requests[key] === request {
                    cache.setObject(CachedImage(image), forKey: CacheKey(key), cost: image.map(Self.cost) ?? 0)
                }
            } catch {
                image = nil
            }
            if requests[key] === request {
                requests.removeValue(forKey: key)
                for waiter in request.waiters.values { waiter.resume(returning: image) }
            }
            activeRenders -= 1
            startNext()
        }
    }

    nonisolated static func packageIcon(at url: URL, pixel: CGFloat) -> CGImage? {
        var rect = NSRect(x: 0, y: 0, width: pixel, height: pixel)
        return NSWorkspace.shared.icon(forFile: url.path).cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// 供命令行与测试调用：解压指定条目并渲染缩略图，不经过缓存
    nonisolated static func renderForTool(url: URL, ext: String, maxPixel: CGFloat) -> CGImage? {
        render(url: url, ext: ext, maxPixel: maxPixel)
    }

    // MARK: - 渲染

    nonisolated private static func render(url: URL, ext: String, maxPixel: CGFloat) -> CGImage? {
        if ext == "pdf" { return pdfFirstPage(url: url, maxPixel: maxPixel) }
        if videoExts.contains(ext) { return videoFirstFrame(url: url, maxPixel: maxPixel) }
        return downsample(url: url, maxPixel: maxPixel,
                          maxSourcePixels: InlinePreviewLimits.imageMaxSourcePixels)
    }

    /// 取视频首帧：优先 1 秒处（纯黑开场也能拿到画面），短片则取开头
    nonisolated private static func videoFirstFrame(url: URL, maxPixel: CGFloat) -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)

        // 先试 1 秒（避开纯黑开场），失败或短片时退回第一帧
        func frame(at seconds: Double) -> CGImage? {
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            return try? generator.copyCGImage(at: time, actualTime: nil)
        }
        return frame(at: 1.0) ?? frame(at: 0.0)
    }

    nonisolated static func downsample(url: URL, maxPixel: CGFloat, maxSourcePixels: Int? = nil) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        if let maxSourcePixels {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
                  width <= maxSourcePixels / height else { return nil }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// 渲染 PDF 首页。先画进位图再返回：NSImage 的延迟绘制在后台线程下拿不到结果，
    /// 而且位图能保证白底不透明，缩略图不会透出窗口背景。
    nonisolated private static func pdfFirstPage(url: URL, maxPixel: CGFloat) -> CGImage? {
        guard let document = PDFDocument(url: url),
              document.pageCount > 0,
              let page = document.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 1, bounds.height > 1 else { return nil }

        let scale = maxPixel / max(bounds.width, bounds.height)
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        // 用 CGContext 直接铺白底：NSColor / NSRect.fill 在离屏位图上不可靠
        let cg = context.cgContext
        cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        cg.saveGState()
        cg.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: cg)
        cg.restoreGState()
        NSGraphicsContext.restoreGraphicsState()

        return rep.cgImage
    }
}
struct EntryThumbnail: View {
    let entry: ArchiveEntry
    var model: ArchiveModel
    private let store = ThumbnailStore.shared
    @Environment(\.displayScale) private var displayScale
    @State private var readyRequest: MediaKey?
    var side: CGFloat = 20
    var corner: CGFloat = 3

    static func pixelSize(side: CGFloat, scale: CGFloat, isPackage: Bool) -> CGFloat {
        let pixel = (side * scale).rounded()
        return isPackage ? pixel : max(160, pixel)
    }

    @MainActor
    static func completedRequest(_ request: MediaKey, entry: ArchiveEntry, model: ArchiveModel,
                                 store: ThumbnailStore) async -> MediaKey? {
        _ = await store.loadMedia(for: entry, model: model, request: request)
        guard !Task.isCancelled,
              store.key(for: entry, model: model, maxPixel: CGFloat(request.pixel)) == request else { return nil }
        return request
    }

    var body: some View {
        let pixel = Self.pixelSize(side: side, scale: displayScale, isPackage: entry.isPackage)
        let request = store.key(for: entry, model: model, maxPixel: pixel)
        let ready = readyRequest == request
        let cached = request.flatMap { store.cached(forKey: $0) }
        Group {
            if let image = cached, entry.isPackage {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: side, height: side)
            } else if let image = cached {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: corner))
                    .overlay(
                        RoundedRectangle(cornerRadius: corner)
                            .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
                    )
            } else {
                KindBadge(kind: FileKind(entry), side: side, corner: corner)
            }
        }
        .task(id: request) {
            guard let request, cached == nil else { return }
            if ready { readyRequest = nil }
            if let completed = await Self.completedRequest(request, entry: entry, model: model, store: store) {
                readyRequest = completed
            }
        }
    }
}
