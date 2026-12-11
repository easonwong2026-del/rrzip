// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import CryptoKit
import Darwin
import Foundation

@MainActor
final class PayloadCache {
    /// 一次载荷请求为什么没成。界面靠它给用户一句人话，不能静默失败。
    enum Failure: Error, Equatable {
        /// 请求发起时来源归档已经锁定：密钥不在内存里，明文一个字节都不能出
        case locked
        /// 创建 provider 之后来源归档被锁定过（哪怕又重新解锁）：
        /// 旧 provider 不得再复用当时捕获的密码
        case lockChanged
        /// 同一路径上的文件已经不是创建 provider 时那个：不得解压、不得交付
        case sourceChanged
        /// 窗口已关闭
        case closed
        /// 解压本身失败（条目不存在、密码不对等）
        case extractionFailed
        /// 解压超过时限：子进程已终止，临时目录已清理
        case timedOut
    }

    /// 创建 provider 时磁盘上那个文件的身份。
    ///
    /// 五项必须**全部相等**才算同一个来源：
    /// - 同路径换包（新 inode、同大小同 mtime）靠设备号 + inode 认出来；
    /// - 同 inode 原地覆盖（内容、大小或 mtime 变了）靠大小与修改时间认出来；
    /// - 覆盖后把 mtime 拨回原值的，靠状态变更时间（ctime）认出来：
    ///   原地写入和 `utimensat` 都会刷新 ctime，普通用户拨不回去；
    /// - 个别文件系统写入不一定刷新 ctime，再叠一道采样内容指纹
    ///   （首尾各 64 KiB 的 SHA-256）兜底，多大的归档都不整份读。
    ///
    /// 任一项取不到就干脆不构造身份——没法证明是同一个文件，按「不可比」处理：
    /// 不命中缓存、不共享结果、必要时直接失败。宁可多解压一次，也不能把内容
    /// 可能已经变了的字节当成同一个来源交出去。
    struct SourceIdentity: Hashable, Sendable {
        /// 设备号 + inode：同一份文件的唯一标识。
        /// 这里直接 `stat` 而不是 `URL.resourceValues`：后者会在 URL 实例上缓存
        /// 资源值，同一个 URL 连续取两次拿到的是旧数据，同 inode 原地覆盖就漏了。
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let modified: Date
        /// 状态变更时间（ctime）：任何写入都刷新它，包括只为把 mtime 拨回去的
        /// `utimensat`。只比 mtime 的话，「原地覆盖 + 恢复时间戳」就伪装成
        /// 同一个文件，旧 provider 会把新内容当旧来源交付。
        let changed: Date
        /// 首尾各 64 KiB 采样内容的 SHA-256 摘要：ctime 之外的内容防线。
        /// 读取量封顶 128 KiB，指纹只存 32 字节，复核就是重读采样再比一次。
        /// 读不到（权限、I/O 错误）时为 nil，比对退回其余字段；一边读得到一边
        /// 读不到视为不同——宁可错杀，不能把换过的内容当同一个来源交出去。
        let fingerprint: Data?

        static func capture(_ url: URL) -> SourceIdentity? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            let seconds = TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
            let changedSeconds = TimeInterval(info.st_ctimespec.tv_sec)
                + TimeInterval(info.st_ctimespec.tv_nsec) / 1_000_000_000
            return SourceIdentity(
                device: UInt64(bitPattern: Int64(info.st_dev)),
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modified: Date(timeIntervalSince1970: seconds),
                changed: Date(timeIntervalSince1970: changedSeconds),
                fingerprint: Self.sampledFingerprint(url, size: Int64(info.st_size))
            )
        }

        /// 这个路径上还是不是当初那个文件：五项全等才算
        func matches(_ url: URL) -> Bool {
            Self.capture(url) == self
        }

        func matches(_ plan: IndexedZIP.Plan) -> Bool {
            plan.matches(device: device, inode: inode, size: size, modified: modified, changed: changed)
        }

        func sameImageAfterMount(as current: Self) -> Bool {
            // hdiutil caches the checksum in a source xattr, which advances ctime.
            // The mounted frame uses the full post-mount identity for all later checks.
            device == current.device && inode == current.inode && size == current.size
                && modified == current.modified && fingerprint == current.fingerprint
        }

        /// `stat` 失败，而且失败原因说明来源根本打不开：不存在、无权限、
        /// 路径分量不是目录、软链成环。这几种情形解压也必然打不开来源，
        /// 调用方直接失败——不建临时目录、不起子进程。
        /// 其余错误码（I/O、临时性故障）不算：那种来源也许还能解，按未验证请求兜底。
        static func isUnreadable(_ url: URL) -> Bool {
            var info = stat()
            guard stat(url.path, &info) != 0 else { return false }
            switch errno {
            case ENOENT, EACCES, ENOTDIR, ELOOP: return true
            default: return false
            }
        }

        /// 首 64 KiB + 末 64 KiB 的采样指纹。大文件只读这两个窗口，
        /// 读取量封顶 128 KiB；比文件小的只读一份（头尾重叠）。
        private static func sampledFingerprint(_ url: URL, size: Int64) -> Data? {
            let sample = 64 * 1024
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: sample) else { return nil }
            var bytes = head
            if size > Int64(sample) {
                do { try handle.seek(toOffset: UInt64(size) - UInt64(sample)) }
                catch { return nil }
                guard let tail = try? handle.read(upToCount: sample) else { return nil }
                bytes.append(tail)
            }
            return Data(SHA256.hash(data: bytes))
        }
    }

    /// 缓存查找键：来源文件身份 + 条目路径 + 是否目录。
    ///
    /// 不能再像以前那样把路径、时间、大小、条目拼成一个字符串：路径和条目名
    /// 允许出现任何字符（包括分隔符），拼起来会碰撞——不同来源互相命中缓存、
    /// 共用等待队列，甚至把别人的失败回调一起放走。
    struct SourceKey: Hashable, Sendable {
        let identity: SourceIdentity
        let entry: String
        let isDirectory: Bool
    }

    /// 一份已解出的临时副本。`identity` 是产生它时的来源身份：
    /// 命中要求与当前请求的身份完全一致。
    private struct Cached {
        let url: URL
        let archive: String
        let identity: SourceIdentity
    }

    /// 一个在排队的请求。失败原因跟着请求走：同一组等待者可能来自不同归档
    ///（硬链接 / 软链接共享同一份文件身份），路径各是各的、被作废的原因也不
    /// 一定一样，所以各自记着自己的来源路径——交付前逐个复核，谁失效谁
    /// 以自己的原因失败，不能拿生产方的路径替所有人校验。
    private struct Waiter {
        let file: URL
        let completion: (URL?, Failure?) -> Void
    }

    /// 缓存槽：能证明身份的来源用结构化键；取不到身份时按「归档路径 + 条目」
    /// 退化——只用于短窗口内复用，不进正常缓存，不同路径不共享。
    private enum CacheSlot: Hashable {
        case identified(SourceKey)
        case unverified(UnverifiedKey)
    }

    /// 取不到身份的请求的退化键。路径进键是为了不跨来源共享；没有身份，
    /// 同路径换包就认不出来，所以这种副本只允许在短窗口内复用
    /// （`unverifiedReuseWindow`），到期退休、再要重新解压。
    struct UnverifiedKey: Hashable, Sendable {
        let archive: String
        let entry: String
        let isDirectory: Bool
    }

    /// 等待队列的键：缓存槽 + 锁定代次。代次进键之后，同一份文件不同代次的
    /// 请求天然分开排队，锁定/失效只需要处理自己这一组。
    private struct PendingKey: Hashable {
        let slot: CacheSlot
        let generation: UInt64
    }

    /// 预览/导出缓存：结构化来源键，不再拼字符串
    private var payloadCache: [SourceKey: Cached] = [:]
    /// 同一来源、同一代次正在解压：后来的调用者只排队等结果
    private var payloadWaiters: [PendingKey: [Waiter]] = [:]
    /// 一次在途解压：jobID 让关窗 / 超时能终止子进程，timer 到点放走等待者。
    /// 解压任务回来时 `finishInFlight` 释放占位、停表。
    private struct InFlight {
        let jobID: UUID
        let destination: URL
        let timer: Task<Void, Never>
    }
    private var inFlight: [PendingKey: InFlight] = [:]
    /// 未验证副本：只在短窗口内复用，到期退休（目录一起删）。绝不进 `payloadCache`。
    private struct Unverified {
        let url: URL
        let directory: URL
        let timer: Task<Void, Never>
    }
    private var unverifiedCopies: [UnverifiedKey: Unverified] = [:]
    /// 归档的锁定代次（只增不减）。锁过一次再加一，解压途中被锁的请求回来时对不上。
    private var lockGenerations: [String: UInt64] = [:]
    /// 当前处于锁定状态的归档。只有被锁过的归档会进来，普通包永远不在。
    private var lockedArchives: Set<String> = []
    /// 副本目录（一次解压的顶层目录）→ 来源归档。
    /// `discardPayload` 只把副本从索引里摘掉，目录还在磁盘上，所以必须单独记着
    /// 它是哪个归档解出来的：锁定时要连它一起退休，不能只看索引。
    private var payloadOwners: [String: String] = [:]
    private var directory: URL?
    private var closed = false

    /// 正在解压的载荷数（测试与诊断用：「解压进行中」这个窗口需要可断言）
    private(set) var extractingPayloadCount = 0

    /// 在途解压的 jobID（测试与诊断用）：验证子进程确实以它登记、结束后释放
    var inFlightJobIDs: [UUID] { inFlight.values.map(\.jobID) }

    /// 短窗口内的未验证副本数（测试与诊断用）
    var unverifiedCopyCount: Int { unverifiedCopies.count }

    /// 一次载荷解压的时限（秒）。它只管「窗口还开着、子进程却不结束」的情形：
    /// 关窗由 `close()` 当场放走等待者，不等这个时限。
    ///
    /// 取 120 秒：
    /// - 内嵌预览最大的载荷是 800 MB 视频（`InlinePreviewLimits.media`），120 秒
    ///   只要求约 6.7 MB/s 的持续吞吐——比任何本地盘和常见的 SMB / Wi-Fi 都慢；
    /// - 拖出 / 另存为没有大小上限，慢盘上几个 GB 要几十秒到几分钟，再短就会把
    ///   正常的大文件导出误判成卡死；
    /// - 缩略图渲染槽在等副本期间一直被占着（`maxConcurrentRenders`），
    ///   所以也不能不设上限。
    nonisolated static let defaultExtractionTimeout: TimeInterval = 120
    var extractionTimeout: TimeInterval = PayloadCache.defaultExtractionTimeout

    /// 未验证副本的复用窗口（秒）：缩略图 → 悬停 → 详情栏 → 快速查看对同一条目的
    /// 连发请求相隔几百毫秒，3 秒足够合并它们；窗口从最后一次使用算起。
    nonisolated static let defaultUnverifiedReuseWindow: TimeInterval = 3
    var unverifiedReuseWindow: TimeInterval = PayloadCache.defaultUnverifiedReuseWindow

    /// 测试用：替换真实引擎。闭包在后台线程调用；拿到 jobID 后应像真实引擎一样
    /// 用 `TaskRegistry.begin` / `endProcess` 登记子进程，超时与关窗才终止得了它。
    var testingExtractor: (@Sendable (_ engine: ArchiveEngine, _ archive: URL, _ entryPath: String,
                                      _ destination: URL, _ password: String?, _ jobID: UUID) throws -> Void)?

    /// 测试用：替换身份捕获；返回 nil 模拟 `stat` 失败的文件系统
    var testingIdentityCapture: ((URL) -> SourceIdentity?)?

    /// 临时副本的磁盘软预算。单个文件本身超预算时也照样解压，
    /// 只是它得等自己不再被占用、且比别的都老才会被回收。
    nonisolated static let diskBudget: Int64 = 1024 * 1024 * 1024

    /// 归属表最多记这么多份副本目录。磁盘预算按字节算，一堆零字节副本能一直
    /// 待在预算下面，所以数量要单独设限；超了按最久未用退休（目录一起删）。
    nonisolated static let maxOwnedDirectories = 32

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

    /// 关窗：等待者**当场**以 `.closed` 结束，不等引擎返回；在途子进程终止；
    /// 全部副本目录退休（含未验证副本）。被占用的目录等放手再删。
    ///
    /// 以前只置 `closed`、清索引，`payloadWaiters` 要等后台解压返回才拿到错误：
    /// 大文件或损坏包会让 continuation 与子进程一直悬着。
    func close() {
        closed = true
        payloadCache.removeAll()
        // 1. 先放走全部等待者：closed 已置位，每条都按 .closed 回调，就在这一帧内到达
        for key in Array(payloadWaiters.keys) {
            failWaiters(key, producing: .closed)
        }
        // 2. 终止在途子进程。占位（claim）与 endWork 留给解压任务回来时收尾，
        //    active 登记与子进程生命周期严格配对，不会留下永远 active 的目录
        for flight in inFlight.values {
            flight.timer.cancel()
            TaskRegistry.cancel(flight.jobID)
        }
        // 3. 未验证副本不再复用；目录随整个窗口目录一起退休
        for key in Array(unverifiedCopies.keys) { unverifiedCopies[key]?.timer.cancel() }
        unverifiedCopies.removeAll()
        payloadOwners.removeAll()
        if let directory { ScratchUsage.shared.retire(directory) }
    }

    /// 归档的当前锁定代次（创建来源时记下来，导出时要求它没变过）
    func generation(for archive: URL) -> UInt64 {
        lockGenerations[archive.path] ?? 0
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
        }
        // 未验证副本也是明文：同样退休，且不再复用
        for key in unverifiedCopies.keys.filter({ $0.archive == path }) {
            retireUnverified(key)
        }
        // 退休该归档的全部副本目录，而不只是索引里还在的：
        // discardPayload 之后目录仍在磁盘上，那里同样有明文。
        // 还在被快速查看读着就等它放手再删。
        for dir in payloadOwners.filter({ $0.value == path }).map(\.key) {
            payloadOwners[dir] = nil
            ScratchUsage.shared.retire(URL(fileURLWithPath: dir))
        }
        // 只放走被锁这个归档的等待者：同一组里可能有共享文件身份的其他归档
        //（硬链接 / 软链接），它们没被锁，提取结果还能用。
        for key in Array(payloadWaiters.keys) {
            guard var waiters = payloadWaiters[key],
                  waiters.contains(where: { $0.file.path == path }) else { continue }
            let pivot = waiters.partition { $0.file.path == path }
            payloadWaiters[key] = pivot == 0 ? nil : Array(waiters[..<pivot])
            for waiter in waiters[pivot...] { waiter.completion(nil, .locked) }
        }
    }

    /// 重新拿到密钥：解除锁定标记，之后的请求可以再解压。
    /// 代次不回退——锁定前那些请求早就已经作废了。
    func unlock(_ archive: URL) {
        lockedArchives.remove(archive.path)
    }

    /// 这个归档现在是不是锁着的（测试与诊断用）
    func isLocked(_ archive: URL) -> Bool { lockedArchives.contains(archive.path) }

    /// 放走这一组等待者：每条按自己的状态给原因，状态看着正常的也用产出方的
    /// 原因明确失败——宁可让用户重拖一次，也不把可能已经变了的字节交出去，
    /// 更不能让回调永久挂着。
    private func failWaiters(_ key: PendingKey, producing reason: Failure) {
        guard let waiters = payloadWaiters.removeValue(forKey: key) else { return }
        let identity: SourceIdentity?
        if case .identified(let sourceKey) = key.slot {
            identity = sourceKey.identity
        } else {
            identity = nil
        }
        for waiter in waiters {
            // 逐个用等待者自己的路径复核：同组里的硬链接可能一个换包一个没动，
            // 各自的失效原因不一样。状态看着正常的等待者用产出方的原因明确
            // 失败——宁可让用户重拖一次，也不把可能已经变了的字节交出去，
            // 更不能让回调永久挂着。
            let own = validate(archive: waiter.file.path, generation: key.generation,
                                   identity: identity, file: waiter.file)
            waiter.completion(nil, own ?? reason)
        }
    }

    /// 这次请求的目录没人要了：从归属表里摘掉，并退休（没人占用就立刻删）
    private func retireDirectory(_ destination: URL) {
        payloadOwners[ScratchUsage.canonical(destination.path)] = nil
        ScratchUsage.shared.retire(destination)
    }

    /// 这次请求还能不能继续 / 结果能不能发布。nil = 可以，否则是失败原因。
    /// 锁定、锁后解锁（代次变了）、换包、关窗都算不行。
    /// 文件承诺兑现完拷贝之后还要再问一次（`ArchiveModel.validatePayloadSource`）：
    /// 拷贝期间被锁定就得把刚写出去的撤回来。
    func validate(archive: String, generation: UInt64,
                  identity: SourceIdentity?, file: URL) -> Failure? {
        if closed { return .closed }
        if lockedArchives.contains(archive) { return .locked }
        if (lockGenerations[archive] ?? 0) != generation { return .lockChanged }
        if let identity, !identity.matches(file) { return .sourceChanged }
        return nil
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
        prunePayloadIndex()
        return report
    }

    /// 副本目录真被删掉的才从归属表里摘掉：被占着暂时没删的还要留着，
    /// 否则锁定时就找不到它了。
    private func prunePayloadOwners() {
        payloadOwners = payloadOwners.filter { FileManager.default.fileExists(atPath: $0.key) }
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
             identity sourceIdentity: SourceIdentity? = nil, lockGeneration: UInt64? = nil,
             retaining retainedArchives: @escaping () -> [URL],
             completion: @escaping (URL?, Failure?) -> Void) {
        if closed { return completion(nil, .closed) }
        let archive = frame.archive.path
        // 身份与代次都要排在缓存命中之前：锁前解出的明文不能借缓存再交付，
        // 同一路径换了包也不能把旧内容当新来源交出去
        let generation = lockGeneration ?? lockGenerations[archive] ?? 0
        // 绑定来源用创建 provider 时那份身份；预览/缩略图这条路径现取一份。
        let identity = sourceIdentity ?? captureIdentity(frame.archive)
        if let failure = validate(archive: archive, generation: generation,
                                      identity: identity, file: frame.archive) {
            return completion(nil, failure)
        }

        let slot: CacheSlot
        if let identity {
            slot = .identified(SourceKey(identity: identity, entry: entry.path, isDirectory: entry.isDirectory))
        } else {
            // stat 都失败、且原因说明来源打不开（不存在 / 无权限）：解压也打不开它，
            // 直接失败，不建临时目录、不起子进程
            if SourceIdentity.isUnreadable(frame.archive) { return completion(nil, .sourceChanged) }
            // 其余 stat 失败（个别文件系统的临时故障）按未验证请求兜底：
            // 同一归档 + 条目在短窗口内复用同一份副本，不进正常缓存、不跨路径共享
            let key = UnverifiedKey(archive: archive, entry: entry.path, isDirectory: entry.isDirectory)
            slot = .unverified(key)
            if let copy = takeUnverifiedCopy(key) {
                markUsed(copy)
                return completion(copy, nil)
            }
        }

        // 身份是键的一部分，命中天然就是「同一个文件、同一个条目」；
        // 这里再比一次产生时的身份，把这个不变式写明，也挡住将来改坏键的改动
        if case .identified(let sourceKey) = slot,
           let cached = payloadCache[sourceKey],
           cached.identity == sourceKey.identity,
           FileManager.default.fileExists(atPath: cached.url.path) {
            markUsed(cached.url)
            return completion(cached.url, nil)
        }

        let pendingKey = PendingKey(slot: slot, generation: generation)
        let waiter = Waiter(file: frame.archive, completion: completion)
        // 详情栏、缩略图、悬停预览常常同时要同一份文件。第一份还在解的时候
        // 后来的人只排队等结果，不再各自起一次 7zz / tar。
        if payloadWaiters[pendingKey] != nil {
            payloadWaiters[pendingKey]?.append(waiter)
            return
        }
        payloadWaiters[pendingKey] = [waiter]

        // 每次解压都开一个随机目录。以前按来源键算「稳定目录名」，好让 provider
        // 在请求发起前就把落点公布给访达——那条路已经撤掉：副本在承诺兑现时由
        // 持有者拷进访达给的目录，没有任何公布出去的地址，自然也就没有
        // 「释放后公布的 URL 消失、实际路径却可读」那种对不上的生命周期。
        let destination = freshScratch()
        // 记下这次解压的目录属于哪个归档：discardPayload 之后索引里看不到它了，
        // 锁定时仍然要能把这份明文退休
        payloadOwners[ScratchUsage.canonical(destination.path)] = archive
        // 先占位再派任务：关窗 / 超时的 cancel 无论早于还是晚于子进程登记，
        // TaskRegistry 都保证进程被终止（早于就登记时终止，晚于就当场终止）。
        // 占位在解压任务回来时 release，不会泄漏到下一次解压。
        let jobID = UUID()
        do {
            try TaskRegistry.claim(jobID)
        } catch {
            // 全新 UUID 不会被预取消；真发生了也只能按关窗收场
            payloadOwners[ScratchUsage.canonical(destination.path)] = nil
            return failWaiters(pendingKey, producing: .closed)
        }
        let engine = frame.engine
        let source = frame.archive
        let extractor = testingExtractor
        // 预览解压不走任务队列，清缓存看不到它。先在这里登记，
        // 再派任务——顺序反了就没用：调用方紧接着清缓存会漏判。
        // 带目录登记：自动回收也要知道这一份还在写，别删人家的半成品。
        ScratchUsage.shared.beginWork(on: destination.path)
        // 归属表有数量上限（零字节副本撑不大字节预算），登记完就收敛一次
        trimOwners()
        // 时限到点：终止子进程、放走等待者、退休目录。占位与 endWork 留给解压任务
        // 回来时收尾，active 登记与子进程生命周期严格配对。
        let timeout = extractionTimeout
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            self?.timedOut(pendingKey)
        }
        inFlight[pendingKey] = InFlight(jobID: jobID, destination: destination, timer: timer)
        Task {
            defer {
                finishInFlight(pendingKey)
                ScratchUsage.shared.endWork(on: destination.path)
            }

            // 第一道闸：排队期间被锁定 / 换包 / 关窗就根本不解压
            if let failure = validate(archive: archive, generation: generation,
                                           identity: identity, file: frame.archive) {
                failWaiters(pendingKey, producing: failure)
                retireDirectory(destination)
                return
            }
            // 等待者已经被超时 / 关窗放走：没有人在等结果，不再起子进程
            guard payloadWaiters[pendingKey] != nil else {
                retireDirectory(destination)
                return
            }
            extractingPayloadCount += 1
            let extracted = try? await Task.detached { () -> URL in
                // 先验路径、再解压：这条路径同时给预览和导出用，
                // 恶意条目不该先写进暂存目录再被发现
                try ArchivePathGuard.validateRelative(entry.path)
                let file = destination.appendingPathComponent(entry.path)
                try ArchivePathGuard.validateContained(file, within: destination)
                if let extractor {
                    try extractor(engine, source, entry.path, destination, password, jobID)
                } else {
                    try ArchiveService.extract(source, entries: [entry.path], to: destination,
                                               password: password, jobID: jobID, preferredEngine: engine,
                                               allowEngineFallback: false,
                                               validateZIPSource: { identity?.matches($0) == true })
                }
                guard FileManager.default.fileExists(atPath: file.path) else {
                    throw ArchiveError.tool("导出失败")
                }
                return file
            }.value
            extractingPayloadCount -= 1

            // 第二道闸：解压途中被锁定 / 换包 / 关窗：这份明文一律不许发布
            if let failure = validate(archive: archive, generation: generation,
                                           identity: identity, file: frame.archive) {
                failWaiters(pendingKey, producing: failure)
                retireDirectory(destination)
                return
            }
            // lock() / 超时 / 关窗已经把等待者放走的情形：结果直接丢掉，收尾时删明文
            guard let waiters = payloadWaiters.removeValue(forKey: pendingKey) else {
                retireDirectory(destination)
                return
            }

            let delivered = closed ? nil : extracted
            let failure: Failure? = closed ? .closed : (extracted == nil ? .extractionFailed : nil)
            if let delivered {
                switch slot {
                case .identified(let sourceKey):
                    payloadCache[sourceKey] = Cached(url: delivered, archive: archive,
                                                     identity: sourceKey.identity)
                case .unverified(let key):
                    // 未验证副本不进正常缓存：只在短窗口内复用，到期退休
                    keepUnverifiedCopy(key, url: delivered, directory: destination)
                }
                // 磁盘软预算：按字节回收最久未用的临时副本（未验证副本同样计入）。
                // 这一次的目录还在 beginWork 里登记着，回收跳不过去就超预算，不会删它
                trimScratch(retaining: retainedArchives())
            }
            // 交付前逐个复核：同键合并的等待者路径各是各的（硬链接共享身份），
            // 生产方校验的只是自己的路径。失效的等待者以自己的原因失败，
            // 其余照常交付——不能因为一个等待者的路径被换掉，整组跟着陪葬；
            // 失败路径同样每条回调都放走，留一个就永久挂着。
            let waiterIdentity: SourceIdentity?
            if case .identified(let sourceKey) = slot { waiterIdentity = sourceKey.identity }
            else { waiterIdentity = nil }
            for waiter in waiters {
                let own = validate(archive: waiter.file.path, generation: pendingKey.generation,
                                       identity: waiterIdentity, file: waiter.file)
                if let own {
                    waiter.completion(nil, own)
                } else {
                    waiter.completion(delivered, failure)
                }
            }
            // 没发布出去的明文（失败、关窗）当场退休，别留在缓存目录里
            if delivered == nil { retireDirectory(destination) }
        }
    }

    // MARK: - 在途解压的收尾

    /// 解压任务回来（无论成败）：停表、释放占位。在 `defer` 里调用，
    /// 紧接着 `endWork`，这样 active 登记与子进程生命周期严格配对。
    private func finishInFlight(_ key: PendingKey) {
        guard let flight = inFlight.removeValue(forKey: key) else { return }
        flight.timer.cancel()
        TaskRegistry.release(flight.jobID)
    }

    /// 到点了：先终止子进程，再放走这一组的全部等待者，退休目录。
    /// `inFlight` 的条目留给解压任务回来时收尾（release 占位、endWork）——
    /// 子进程被 terminate 后引擎会带着 `.cancelled` 很快返回，不会留下永远 active 的目录。
    private func timedOut(_ key: PendingKey) {
        guard let flight = inFlight[key] else { return }
        TaskRegistry.cancel(flight.jobID)
        failWaiters(key, producing: .timedOut)
        retireDirectory(flight.destination)
    }

    // MARK: - 未验证副本（stat 取不到身份）

    /// 身份捕获入口；测试可用 `testingIdentityCapture` 替换成「取不到」。
    private func captureIdentity(_ url: URL) -> SourceIdentity? {
        if let testingIdentityCapture { return testingIdentityCapture(url) }
        return SourceIdentity.capture(url)
    }

    /// 短窗口内复用：副本还在磁盘上就直接给，不再解压；每次命中从当下重新起窗口。
    private func takeUnverifiedCopy(_ key: UnverifiedKey) -> URL? {
        guard let copy = unverifiedCopies[key] else { return nil }
        guard FileManager.default.fileExists(atPath: copy.url.path) else {
            retireUnverified(key)
            return nil
        }
        keepUnverifiedCopy(key, url: copy.url, directory: copy.directory)
        return copy.url
    }

    /// 登记一份未验证副本，并挂一个到点退休的 timer。窗口从最后一次使用算起。
    private func keepUnverifiedCopy(_ key: UnverifiedKey, url: URL, directory: URL) {
        unverifiedCopies[key]?.timer.cancel()
        let window = unverifiedReuseWindow
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(window))
            guard !Task.isCancelled else { return }
            self?.retireUnverified(key)
        }
        unverifiedCopies[key] = Unverified(url: url, directory: directory, timer: timer)
    }

    /// 退休一份未验证副本：停表、从归属表摘掉、目录退休（被占用的等放手再删）
    private func retireUnverified(_ key: UnverifiedKey) {
        guard let copy = unverifiedCopies.removeValue(forKey: key) else { return }
        copy.timer.cancel()
        retireDirectory(copy.directory)
    }

    /// 按字节回收 `scratch`：正在被界面占用的、正在写入的、正在浏览的嵌套包都不动。
    /// 候选全被占用就允许暂时超预算，不做「反复解压再删除」这种事。
    private func trimScratch(retaining archives: [URL]) {
        let keep = Set(archives.compactMap { unit(of: $0) })
        CacheMaintenance.trim(scratch, budget: Self.diskBudget, keep: keep)
        // 回收掉的目录在索引里也得摘掉，否则字典只增不减、还会指向已删文件
        prunePayloadIndex()
    }

    /// 归属表超上限时按最久未用退休目录。零字节副本撑不大字节预算，
    /// 所以数量必须单独设限；退休要连目录一起删——只删映射会给锁包留下明文。
    private func trimOwners() {
        let excess = payloadOwners.count - Self.maxOwnedDirectories
        guard excess > 0 else { return }
        // 正在写入、或者已经交给快速查看/预览的副本不动：硬删就是把
        // 别人手里的文件抽走，和字节预算回收的口径保持一致。
        let candidates = payloadOwners.keys
            .filter { !ScratchUsage.shared.isActive($0) && !ScratchUsage.shared.isHeld($0) }
            .map { (directory: $0, used: usedAt($0)) }
            .sorted { $0.used < $1.used }
        for candidate in candidates.prefix(excess) {
            payloadOwners[candidate.directory] = nil
            ScratchUsage.shared.retire(URL(fileURLWithPath: candidate.directory))
        }
        prunePayloadIndex()
    }

    /// 目录的「最近使用时间」：命中缓存会 touch，丢弃的副本打到最早
    private func usedAt(_ directory: String) -> Date {
        (try? URL(fileURLWithPath: directory)
            .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            ?? .distantPast
    }

    /// 索引只留还真实存在的副本。每次回收顺带跑一遍，开销是一次 stat。
    /// 未验证副本同理：文件没了就摘掉、停表。
    private func prunePayloadIndex() {
        payloadCache = payloadCache.filter { FileManager.default.fileExists(atPath: $0.value.url.path) }
        for key in unverifiedCopies.keys.filter({
            !FileManager.default.fileExists(atPath: unverifiedCopies[$0]!.url.path)
        }) {
            unverifiedCopies[key]?.timer.cancel()
            unverifiedCopies[key] = nil
        }
        prunePayloadOwners()
    }

    /// 丢掉一份不再需要的临时副本：从索引里摘掉，并标记为「优先回收」。
    ///
    /// 不在这里直接删目录：这份副本可能同一时刻已经交给了快速查看、缩略图或
    /// 另存为，它们还没来得及 hold。硬删就是抽走别人手里的文件；改成把目录
    /// 时间戳打到最早，下一次回收优先带走它。
    func discardPayload(_ url: URL) {
        payloadCache = payloadCache.filter { $0.value.url.path != url.path }
        // 未验证副本不再复用：立即退休（被占用的等放手），下一次请求重新解压
        for key in unverifiedCopies.keys.filter({ unverifiedCopies[$0]!.url.path == url.path }) {
            retireUnverified(key)
        }
        guard let dir = unit(of: url) else { return }
        CacheMaintenance.touch(dir, at: .distantPast)
    }

    /// 索引里还认得的副本数（测试与诊断用）
    var cachedPayloadCount: Int { payloadCache.count }

    /// 归属表里的副本目录数（测试与诊断用）
    var ownedDirectoryCount: Int { payloadOwners.count }

    /// 缓存目录下真实存在的副本目录数（测试与诊断用）
    var directoryCountOnDisk: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: scratch.path))?.count ?? 0
    }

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
