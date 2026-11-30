// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation

@MainActor
final class PayloadCache {
    /// 一次载荷请求为什么没成。界面靠它给用户一句人话，不能静默失败。
    enum Failure: Error, Equatable {
        /// 请求发起时来源归档已经锁定：密钥不在内存里，明文一个字节都不能出
        case locked
        /// 解压途中来源归档被锁定：旧请求的结果作废，不发布
        case lockedDuringExtraction
        /// 窗口已关闭
        case closed
        /// 解压本身失败（条目不存在、密码不对等）
        case extractionFailed
    }

    /// 一份已解出的临时副本。记住它归属哪个归档：锁定时要按归档整批失效。
    private struct Cached {
        let url: URL
        let archive: String
    }

    /// 同一 key 正在解压：后来的调用者登记在这里，共享同一次结果。
    /// `generation` 是发起时的锁定代次，代次一变这次解压的结果就不能再发布。
    private struct Pending {
        let archive: String
        let generation: UInt64
        var waiters: [(URL?, Failure?) -> Void]
    }

    /// 预览/导出缓存：key = 归档路径 + 修改时间 + 条目路径
    private var payloadCache: [String: Cached] = [:]
    /// 同一 key 正在解压
    private var payloadWaiters: [String: Pending] = [:]
    /// 归档的锁定代次（只增不减）。锁过一次再加一，解压途中被锁的请求回来时对不上。
    private var lockGenerations: [String: UInt64] = [:]
    /// 当前处于锁定状态的归档。只有被锁过的归档会进来，普通包永远不在。
    private var lockedArchives: Set<String> = []
    private var directory: URL?
    private var closed = false

    /// 正在解压的载荷数（测试与诊断用：「解压进行中」这个窗口需要可断言）
    private(set) var extractingPayloadCount = 0

    /// 临时副本的磁盘软预算。单个文件本身超预算时也照样解压，
    /// 只是它得等自己不再被占用、且比别的都老才会被回收。
    nonisolated static let diskBudget: Int64 = 1024 * 1024 * 1024

    // MARK: - 工作目录

    private static let scratchRoot: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rrzip", isDirectory: true)
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        try? FileManager.default.removeItem(at: scratch)   // 上次运行留下的临时文件全部清掉
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch
    }()

    var scratch: URL {
        if let directory { return directory }
        let url = Self.scratchRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directory = url
        return url
    }

    func close() {
        closed = true
        payloadCache.removeAll()
        if let directory { ScratchUsage.shared.retire(directory) }
    }

    /// 来源归档被锁定：密钥已经从内存里清掉，锁定前解出的明文副本、
    /// 以及正在飞的载荷请求统统不能再用。不这么做的话，缓存命中和
    /// 解压途中的请求都会把明文继续交出去。
    ///
    /// 代次只增不减：锁定瞬间正在解压的请求回来时一定对不上，不会悄悄发布。
    func lock(_ archive: URL) {
        let path = archive.path
        lockGenerations[path, default: 0] &+= 1
        lockedArchives.insert(path)

        for (key, cached) in payloadCache where cached.archive == path {
            payloadCache[key] = nil
            // 明文留在缓存目录里同样算泄漏。retire 会立刻删，
            // 正被快速查看读着就等它放手再删。
            if let dir = unit(of: cached.url) {
                ScratchUsage.shared.retire(URL(fileURLWithPath: dir))
            }
        }
        for (key, pending) in payloadWaiters where pending.archive == path {
            payloadWaiters[key] = nil
            for waiter in pending.waiters { waiter(nil, .locked) }
        }
    }

    /// 重新拿到密钥：解除锁定标记，之后的请求可以再解压。
    /// 代次不回退——锁定前那些请求早就已经作废了。
    func unlock(_ archive: URL) {
        lockedArchives.remove(archive.path)
    }

    /// 这个归档现在是不是锁着的（测试与诊断用）
    func isLocked(_ archive: URL) -> Bool { lockedArchives.contains(archive.path) }

    /// 把某个 key 上排队的等待者全部放走——留一个就永久挂着
    private func failPending(key: String, with failure: Failure) {
        for waiter in payloadWaiters.removeValue(forKey: key)?.waiters ?? [] {
            waiter(nil, failure)
        }
    }

    /// 这次请求的锁定代次还对得上吗（锁过、关窗都算对不上）
    private func isCurrent(archive: String, generation: UInt64) -> Bool {
        !closed && !lockedArchives.contains(archive) && (lockGenerations[archive] ?? 0) == generation
    }

    private func freshScratch(_ name: String = UUID().uuidString) -> URL {
        let url = scratch.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 缓存与临时目录占用，设置页显示
    func sizeOnDisk() -> Int64 {
        CacheMaintenance.size(of: scratch)
    }

    /// 清掉缩略图、预览临时副本与解压缓存；不动任何压缩包。
    /// 队列里有任务在跑、或还有排队的任务，就直接返回「忙」——
    /// 只判 `job != nil` 会漏掉排队中的任务：清完它一开始跑，要读的副本已经没了。
    @discardableResult
    func clear(busy: Bool) -> CacheCleanupReport {
        let report = CacheMaintenance.purge([scratch], busy: busy)
        guard !report.blocked else { return report }

        payloadCache.removeAll()
        return report
    }

    /// 拖拽导出 / 预览用的临时文件（带缓存，同一份文件不重复解压）
    /// 异步版：预览面板和「另存为」都要等这份临时副本，
    /// 以前各自写一遍 withCheckedContinuation，收成一份
    func url(for entry: ArchiveEntry, in frame: ArchiveModel.Frame, password: String?,
             retaining retainedArchives: @escaping () -> [URL]) async -> URL? {
        let outcome: (URL?, Failure?) = await withCheckedContinuation { continuation in
            self.url(for: entry, in: frame, password: password, retaining: retainedArchives) {
                url, failure in
                // 交接期先兜住：回调返回后解压目录的登记就撤了，而等待者要等到
                // 下一轮 MainActor 才继续跑。这中间的副本既不在 active 也不在人手里。
                if let url { ScratchUsage.shared.hold(url) }
                continuation.resume(returning: (url, failure))
            }
        }
        // 调用方在同一轮次里接着用（自己 hold，或者立刻读），到这里交接可以放
        if let url = outcome.0 { ScratchUsage.shared.release(url) }
        return outcome.0
    }

    func url(for entry: ArchiveEntry, in frame: ArchiveModel.Frame, password: String?,
             retaining retainedArchives: @escaping () -> [URL],
             completion: @escaping (URL?, Failure?) -> Void) {
        if closed { return completion(nil, .closed) }
        let archive = frame.archive.path
        // 锁定检查必须排在缓存命中之前：锁包之前解出的明文副本，
        // 不能借缓存再交付一次
        guard !lockedArchives.contains(archive) else { return completion(nil, .locked) }

        let key = cacheKey(entry, in: frame)
        let generation = lockGenerations[archive] ?? 0
        if let cached = payloadCache[key], FileManager.default.fileExists(atPath: cached.url.path) {
            markUsed(cached.url)
            return completion(cached.url, nil)
        }

        // 详情栏、缩略图、悬停预览常常同时要同一份文件。第一份还在解的时候
        // 后来的人只排队等结果，不再各自起一次 7zz / tar。
        if payloadWaiters[key] != nil {
            payloadWaiters[key]?.waiters.append(completion)
            return
        }
        payloadWaiters[key] = Pending(archive: archive, generation: generation,
                                      waiters: [completion])

        let destination = freshScratch()
        let engine = frame.engine
        // 预览解压不走任务队列，清缓存看不到它。先在这里登记，
        // 再派任务——顺序反了就没用：调用方紧接着清缓存会漏判。
        // 带目录登记：自动回收也要知道这一份还在写，别删人家的半成品。
        ScratchUsage.shared.beginWork(on: destination.path)
        Task {
            defer { ScratchUsage.shared.endWork(on: destination.path) }

            var url: URL?
            // 第一道闸：排队期间被锁定（或窗口已关）就根本不解压
            if isCurrent(archive: archive, generation: generation) {
                extractingPayloadCount += 1
                url = try? await Task.detached { () -> URL in
                    // 先验路径、再解压：这条路径同时给预览和导出用，
                    // 恶意条目不该先写进暂存目录再被发现
                    try ArchivePathGuard.validateRelative(entry.path)
                    let file = destination.appendingPathComponent(entry.path)
                    try ArchivePathGuard.validateContained(file, within: destination)
                    switch engine {
                    case .libarchive:
                        try Tar.extract(frame.archive, entries: [entry.path], to: destination, passphrase: password)
                    case .sevenZip:
                        try SevenZip.extract(frame.archive, entries: [entry.path], to: destination, password: password)
                    }
                    guard FileManager.default.fileExists(atPath: file.path) else {
                        throw ArchiveError.tool("导出失败")
                    }
                    return file
                }.value
                extractingPayloadCount -= 1
            }

            // 第二道闸：解压途中归档被锁定（lock() 已经把等待者放走），
            // 或者窗口被关掉：这份明文一律不许发布。
            let pending = payloadWaiters[key]
            guard let pending, pending.generation == generation else {
                // 这次请求已经被 lock() 作废：结果丢掉，等着收尾删明文
                ScratchUsage.shared.retire(destination)
                return
            }
            guard isCurrent(archive: archive, generation: generation) else {
                failPending(key: key, with: lockedArchives.contains(archive)
                            ? .lockedDuringExtraction : .closed)
                ScratchUsage.shared.retire(destination)
                return
            }
            payloadWaiters[key] = nil

            if let url, !closed {
                payloadCache[key] = Cached(url: url, archive: archive)
                // 磁盘软预算：按字节回收最久未用的临时副本。
                // 这一次的目录还在 beginWork 里登记着，回收跳不过去就超预算，不会删它
                trimScratch(retaining: retainedArchives())
            }
            let delivered = closed ? nil : url
            let failure: Failure? = closed ? .closed : (url == nil ? .extractionFailed : nil)
            // 失败的路径也要把等待者全部放走：留一个就永久挂着
            for waiter in pending.waiters {
                waiter(delivered, failure)
            }
            // 没发布出去的明文（失败、关窗）当场退休，别留在缓存目录里
            if delivered == nil { ScratchUsage.shared.retire(destination) }
        }
    }

    /// 按字节回收 `scratch`：正在被界面占用的、正在写入的、正在浏览的嵌套包都不动。
    /// 候选全被占用就允许暂时超预算，不做「反复解压再删除」这种事。
    private func trimScratch(retaining archives: [URL]) {
        let keep = Set(archives.compactMap { unit(of: $0) })
        CacheMaintenance.trim(scratch, budget: Self.diskBudget, keep: keep)
        // 回收掉的目录在索引里也得摘掉，否则字典只增不减、还会指向已删文件
        prunePayloadIndex()
    }

    /// 索引只留还真实存在的副本。每次回收顺带跑一遍，开销是一次 stat。
    private func prunePayloadIndex() {
        payloadCache = payloadCache.filter { FileManager.default.fileExists(atPath: $0.value.url.path) }
    }

    /// 丢掉一份不再需要的临时副本：从索引里摘掉，并标记为「优先回收」。
    ///
    /// 不在这里直接删目录：这份副本可能同一时刻已经交给了快速查看、缩略图或
    /// 另存为，它们还没来得及 hold。硬删就是抽走别人手里的文件；改成把目录
    /// 时间戳打到最早，下一次回收优先带走它。
    func discardPayload(_ url: URL) {
        payloadCache = payloadCache.filter { $0.value.url.path != url.path }
        guard let dir = unit(of: url) else { return }
        CacheMaintenance.touch(dir, at: .distantPast)
    }

    /// 索引里还认得的副本数（测试与诊断用）
    var cachedPayloadCount: Int { payloadCache.count }

    /// 缓存命中时刷新「最近使用时间」，回收按这个时间排序才是真的 LRU
    private func markUsed(_ url: URL) {
        guard let dir = unit(of: url) else { return }
        CacheMaintenance.touch(dir)
    }

    /// 副本所在的顶层目录：`scratch/<UUID>/任意层/文件` → `scratch/<UUID>`。
    /// 回收、丢弃、刷新时间都以它为单位——条目带子目录时只删一层会留下空壳。
    private func unit(of url: URL) -> String? {
        CacheMaintenance.unit(of: url.path, in: scratch)
    }

    private func cacheKey(_ entry: ArchiveEntry, in frame: ArchiveModel.Frame) -> String {
        ThumbnailStore.cacheKey(archivePath: frame.archive.path, size: frame.archiveSize,
                                modified: frame.archiveModified, entry: entry.path, maxPixel: 0)
    }

}

/// 内嵌预览（详情栏 / 悬停）的大小上限。
///
/// 音频、视频要整份解压到临时目录才能播，超过上限的条目一旦解压就是几百 MB
/// 的磁盘写入和 I/O，最后还是播不了。所以先按条目大小判断，再决定动不动解压。
enum InlinePreviewLimits {
    static let media: Int64 = 800 * 1024 * 1024
    static let image: Int64 = 80 * 1024 * 1024
    static let pdf: Int64 = 150 * 1024 * 1024
    static let imageMaxPixel: CGFloat = 4096
    // 部分解码器会在生成缩略图前展开源位图，单独限制原图像素数。
    static let imageMaxSourcePixels = 64_000_000
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mpg", "mpeg"]
    static let audioExts: Set<String> = ["mp3", "m4a", "aac", "wav", "aiff", "flac", "ogg"]

    static func isMedia(_ ext: String) -> Bool {
        videoExts.contains(ext) || audioExts.contains(ext)
    }

    static func exceedsLimit(_ size: Int64, for ext: String) -> Bool {
        if isMedia(ext) { return size > media }
        if imageExts.contains(ext) { return size > image }
        if ext == "pdf" { return size > pdf }
        return false
    }

    /// 已知大小超过上限：不解压，也不生成临时副本。
    ///
    /// 大小未知（`size < 0`，个别归档不写这一列）时判不了，仍然解压，
    /// 由调用方拿到临时文件后按实际大小复核——宁可白解一次，也不能凭猜测
    /// 把本来能预览的文件挡在门外。
    static func skipsExtraction(_ entry: ArchiveEntry) -> Bool {
        !entry.isDirectory && exceedsLimit(entry.size, for: entry.ext)
    }
}
