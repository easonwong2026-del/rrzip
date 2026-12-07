// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Observation
import AVFoundation
import ImageIO
import PDFKit
import SwiftUI

/// 条目缩略图：按需解压 → 降采样（图片走 ImageIO，PDF 渲染首页）→ 内存缓存。
@MainActor
@Observable
final class ThumbnailStore {
    static let shared = ThumbnailStore()

    /// 条数与字节上限。设置页要照着这两个数说话，别再各写一遍
    static let countLimit = 400
    static let bytesLimit: Int64 = 64 * 1024 * 1024

    /// 生产用 shared；测试建独立实例，互不干扰
    init() {
        // 缩略图只是装饰：限制条数与总字节，超了让 NSCache 自己淘汰
        cache.countLimit = Self.countLimit
        cache.totalCostLimit = Int(Self.bytesLimit)
    }

    private let cache = NSCache<NSString, CGImageBox>()

    /// 设置里的「清理缓存」：缩略图不必留着
    func clear() {
        cache.removeAllObjects()
        AppBundleIconCache.shared.clear()
        // 失败记录也得清。只清 cache 的话，之前渲染失败的图片和 PDF
        // 会一直留在 failed 里，以后每次滚动回来都直接被挡掉、永远不重试。
        failed.removeAll()
        // 有渲染在跑时不动 inFlight：它结束时自己会摘除登记。
        // 清掉的话同一张图会被并发解两遍，还会多占一份临时文件。
        // version 自增用来通知界面重绘（缓存现在是空的）
        version &+= 1
    }
    /// 同 key 并发请求合并：正在渲染时后来的调用者（如悬停卡片）挂入等待列表，不再误返 nil
    @ObservationIgnored private var inFlight: [String: [(CGImage?) -> Void]] = [:]
    @ObservationIgnored private var activeRenders = 0
    private let maxConcurrentRenders = 4
    @ObservationIgnored private var pendingRenders: [() -> Void] = []
    /// 渲染失败的键：避免滚动回来时反复解压同一个坏文件
    @ObservationIgnored private var failed = Set<String>()
    /// 只在清理缓存时广播失效。单张结果仅交给等待同一个键的调用者。
    private(set) var version = 0

    private static let imageExts: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "bmp"
    ]
    /// 超过 12 MB 的图片不做缩略图，避免为了看一眼解压 20 MB
    private static let imageSizeLimit: Int64 = 12 * 1024 * 1024
    /// PDF 首页渲染稍贵，阈值放宽到 40 MB
    private static let pdfSizeLimit: Int64 = 40 * 1024 * 1024
    /// 视频只取一张首帧，但解压本身要落盘，限制到 50 MB 避免网格滚动瞬间解压数 GB
    private static let videoSizeLimit: Int64 = 50 * 1024 * 1024
    /// AVFoundation 能解的容器（mkv/avi 不在此列，避免白跑一趟）
    nonisolated private static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mpg", "mpeg"]

    /// NSCache 只收对象，包一层
    final class CGImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    func supports(_ entry: ArchiveEntry) -> Bool {
        guard !entry.isDirectory else { return false }
        if Self.imageExts.contains(entry.ext) { return entry.size <= Self.imageSizeLimit }
        if entry.ext == "pdf" { return entry.size <= Self.pdfSizeLimit }
        if Self.videoExts.contains(entry.ext) { return entry.size <= Self.videoSizeLimit }
        return false
    }

    func cacheKey(for entry: ArchiveEntry, model: ArchiveModel, maxPixel: CGFloat) -> String {
        let frame = model.current
        let key = Self.cacheKey(
            archivePath: frame?.archive.path ?? "",
            size: frame?.archiveSize,
            modified: frame?.archiveModified,
            entry: entry.path,
            maxPixel: maxPixel
        )
        return key
    }

    /// 缓存键 = 包路径 + 包修改时间 + 包大小 + 条目路径 + 像素档位。
    ///
    /// 只带路径是不够的：同一个位置换个同名压缩包，条目路径和尺寸都一样，
    /// 旧缩略图会被当成命中直接显示出来。带上修改时间和大小之后，
    /// 换包必然换键，旧键的失败记录也不再拦着新包重试。
    nonisolated static func cacheKey(archivePath: String, size: Int64?, modified: Date?,
                                     entry: String, maxPixel: CGFloat) -> String {
        // 毫秒精度：APFS 的修改时间就在这个量级，秒级会漏掉「同一秒内被替换」
        let stamp = Int64(((modified?.timeIntervalSince1970 ?? 0) * 1000).rounded())
        return "\(archivePath)|\(stamp)|\(size ?? 0)|\(entry)|\(Int(maxPixel.rounded()))"
    }

    /// 测试与诊断：模拟一次渲染失败（生产路径由 load 写入）
    func noteFailure(_ key: String) { failed.insert(key) }
    /// 已经记下的失败条数
    var failedCount: Int { failed.count }

    func cached(forKey key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    /// `maxPixel` 越大越清晰，同时用于缓存分档（列表 20pt / 网格 56pt / 悬停 640px）
    func thumbnail(
        for entry: ArchiveEntry,
        model: ArchiveModel,
        maxPixel: CGFloat = 160,
        completion: @escaping (CGImage?) -> Void
    ) {
        load(entry, model: model, maxPixel: maxPixel, completion: completion)
    }

    /// 位图实际占的字节。NSCache 的 `totalCostLimit` 靠这个才真正生效——
    /// 以前 `setObject` 不带 cost，64 MiB 的上限等于没设。
    nonisolated static func cost(of image: CGImage) -> Int {
        max(1, image.bytesPerRow * image.height)
    }

    private func load(
        _ entry: ArchiveEntry,
        model: ArchiveModel,
        maxPixel: CGFloat,
        completion: @escaping (CGImage?) -> Void
    ) {
        let keyString = cacheKey(for: entry, model: model, maxPixel: maxPixel)
        if let hit = cached(forKey: keyString) {
            completion(hit)
            return
        }
        guard supports(entry), !failed.contains(keyString) else {
            completion(nil)
            return
        }
        if inFlight[keyString] != nil {
            inFlight[keyString]?.append(completion)
            return
        }
        inFlight[keyString] = [completion]

        let ext = entry.ext
        let work: () -> Void = { [weak self] in
            guard let self else { return }
            guard self.cacheKey(for: entry, model: model, maxPixel: maxPixel) == keyString else {
                self.finishRender(key: keyString, image: nil, recordFailure: false)
                return
            }
            model.payloadURL(for: entry) { url in
                guard let url else {
                    Task { @MainActor in
                        self.finishRender(key: keyString, image: nil, recordFailure: false)
                    }
                    return
                }
                // 渲染要读这个临时文件：清缓存不能删，自动按预算回收也不能。
                // 登记带上文件路径，回收按目录前缀就能认出这一份正在被读。
                ScratchUsage.shared.beginWork(on: url.path)
                Task.detached(priority: .utility) {
                    let image = Self.render(url: url, ext: ext, maxPixel: maxPixel)
                    await MainActor.run {
                        ScratchUsage.shared.endWork(on: url.path)
                        self.finishRender(key: keyString, image: image, recordFailure: image == nil)
                    }
                }
            }
        }
        enqueueRender(work)
    }

    private func enqueueRender(_ work: @escaping () -> Void) {
        if activeRenders < maxConcurrentRenders {
            activeRenders += 1
            work()
        } else {
            pendingRenders.append(work)
        }
    }

    private func finishRender(key: String, image: CGImage?, recordFailure: Bool) {
        let waiters = inFlight.removeValue(forKey: key) ?? []
        if let image {
            cache.setObject(CGImageBox(image), forKey: key as NSString, cost: Self.cost(of: image))
        } else if recordFailure {
            failed.insert(key)
        }
        for waiter in waiters { waiter(image) }

        if !pendingRenders.isEmpty {
            let next = pendingRenders.removeFirst()
            next()
        } else {
            activeRenders = max(0, activeRenders - 1)
        }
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

/// 单元格只保存已就绪的请求键，位图由共享缓存管理。
struct EntryThumbnail: View {
    let entry: ArchiveEntry
    var model: ArchiveModel
    private let store = ThumbnailStore.shared
    @State private var readyRequest: String?
    var side: CGFloat = 20
    var corner: CGFloat = 3

    /// 大图标要更清晰，按显示尺寸给 2 倍像素
    private var pixel: CGFloat { max(160, side * 2) }

    /// 已挂载 DMG 里的 `.app` 图标结果。绑定加载时的 request：
    /// 切包、切条目或清缓存后 request 变化，旧图立即失效，不会被下一个同名字段复用。
    @State private var appIcon: AppIconState?

    var body: some View {
        let key = store.cacheKey(for: entry, model: model, maxPixel: pixel)
        let request = "\(key)|\(store.version)"
        let ready = readyRequest == request
        let cached = store.cached(forKey: key)
        // 卷不可用（已卸载/正在卸载）时立即撤下真实图标，只留应用包徽标。
        let icon = entry.isAppBundle && model.installation?.volume?.isAvailable == true
            ? appIcon?.image(matching: request) : nil
        Group {
            if let image = cached {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: corner))
                    .overlay(
                        RoundedRectangle(cornerRadius: corner)
                            .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
                    )
            } else if let icon {
                Image(decorative: icon, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: side, height: side)
                    .accessibilityHidden(true)
            } else {
                KindBadge(kind: FileKind(entry), side: side, corner: corner)
            }
        }
        .task(id: request) {
            guard cached == nil, !ready else { return }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                store.thumbnail(for: entry, model: model, maxPixel: pixel) { _ in done.resume() }
            }
            guard !Task.isCancelled else { return }
            readyRequest = request
            await loadAppIcon(for: request, key: key)
        }
    }

    /// 图标读取必须走卷的读锁并在后台执行：主线程不做同步文件 I/O，
    /// 也不会在卸载/重挂载期间绕过 DMGVolume 的可用性检查。
    @MainActor
    private func loadAppIcon(for request: String, key: String) async {
        guard entry.isAppBundle, let volume = model.installation?.volume, volume.isAvailable else { return }
        if let hit = AppBundleIconCache.shared.icon(forKey: key) {
            appIcon = AppIconState(request: request, image: hit)
            return
        }
        let path = entry.path
        let loaded = try? await volume.readInBackground { mounted in
            try AppBundleIconLoader.load(path: path, in: mounted)
        }
        guard !Task.isCancelled else { return }
        if let image = loaded?.image {
            AppBundleIconCache.shared.store(image, forKey: key)
        }
        appIcon = AppIconState(request: request, image: loaded?.image)
    }
}

/// 请求键与图标绑定。request 不匹配时返回 nil，保证切包后不会显示上一个包的同名应用图标。
struct AppIconState {
    let request: String
    let image: CGImage?

    func image(matching currentRequest: String) -> CGImage? {
        request == currentRequest ? image : nil
    }
}

/// 跨线程传回的图标载荷。CGImage 不可变，只在后台读取后交给主线程展示。
struct LoadedAppIcon: @unchecked Sendable {
    let image: CGImage
}

enum AppBundleIconLoader {
    /// 在 `DMGVolume.readInBackground` 的读锁保护下解析包路径并取系统图标。
    static func load(path: String, in mounted: MountedDMG) throws -> LoadedAppIcon? {
        let url = try DMGSession.entryURL(path, in: mounted)
        guard let image = NSWorkspace.shared.icon(forFile: url.path)
            .cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return LoadedAppIcon(image: image)
    }
}

private final class CGImageBox {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

/// 列表里 `.app` 的真实图标缓存。与缩略图缓存一起按条数上限回收，
/// `ThumbnailStore.clear()` 也会同步清空这里。
@MainActor
final class AppBundleIconCache {
    static let shared = AppBundleIconCache()
    static let countLimit = 128

    private let cache = NSCache<NSString, CGImageBox>()

    init() {
        cache.countLimit = Self.countLimit
    }

    func icon(forKey key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    func store(_ image: CGImage, forKey key: String) {
        cache.setObject(CGImageBox(image), forKey: key as NSString)
    }

    func clear() {
        cache.removeAllObjects()
    }
}
