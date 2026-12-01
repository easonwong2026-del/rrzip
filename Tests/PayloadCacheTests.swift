// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  载荷缓存的收口（PR #31 复审 P1 / P2）：
//  - close() 当场放走在途等待者、终止子进程；关窗后才到达的结果不进缓存
//  - 解压超时：等待者收到 .timedOut，子进程被终止，ScratchUsage 无残留 active，目录清理
//  - 真实 tar / 7zz 确实以载荷的 jobID 登记、结束后释放（超时 / 关窗终止得了真实子进程的前提）
//  - stat 取不到身份：来源打不开直接失败；短窗口内同一请求只解压一次，到期重建，数量有界
//

import Foundation

/// 与 `PayloadCache.testingExtractor` 同型的闭包
private typealias Extractor = @Sendable (ArchiveEngine, URL, String, URL, String?, UUID) throws -> Void

/// 会卡住的假引擎：起一个真进程（`sleep 30`）并以 jobID 登记到 TaskRegistry，
/// 像真实引擎一样等它退出、按是否被取消抛错。它自然退出要 30 秒，
/// 所以「子进程被终止了」不会和「它自己跑完了」混淆。
private final class HungEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [Process] = []
    private var launches = 0
    private var cancellations: [Bool] = []
    private var startedFlag = 0

    var extractor: Extractor { { [self] _, _, _, _, _, jobID in try run(jobID) } }

    var launchCount: Int { lock.lock(); defer { lock.unlock() }; return launches }
    var anyRunning: Bool { lock.lock(); defer { lock.unlock() }; return processes.contains { $0.isRunning } }
    var allTerminated: Bool { !anyRunning }
    /// 进程起好并登记的次数（测试用 waitUntil 轮询，不能阻塞主线程：解压任务要在主线程起跑）
    var startedCount: Int { lock.lock(); defer { lock.unlock() }; return startedFlag }
    /// 每个进程退出时 TaskRegistry 对它的 jobID 是否已标记取消
    var sawCancellation: [Bool] { lock.lock(); defer { lock.unlock() }; return cancellations }

    private func run(_ jobID: UUID) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        TaskRegistry.begin(process, for: jobID)
        lock.lock()
        processes.append(process)
        launches += 1
        startedFlag += 1
        lock.unlock()
        process.waitUntilExit()
        TaskRegistry.endProcess(process, for: jobID)
        let cancelled = TaskRegistry.wasCancelled(jobID)
        lock.lock(); cancellations.append(cancelled); lock.unlock()
        if cancelled { throw ArchiveError.cancelled }
    }
}

/// 阻塞到测试放行、然后照常写出文件的假引擎：模拟子进程恰好在 terminate 之前就
/// 退出的竞态——引擎没看到取消、正常交付结果。关窗后这份结果也不许进缓存。
private final class GatedEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var startedFlag = 0
    /// 后台线程上等放行（主线程不能等：解压任务要在主线程起跑）
    private let gate = DispatchSemaphore(value: 0)
    var startedCount: Int { lock.lock(); defer { lock.unlock() }; return startedFlag }

    var extractor: Extractor {
        { [self] _, _, entry, destination, _, _ in
            lock.lock(); startedFlag += 1; lock.unlock()
            gate.wait()
            FileManager.default.createFile(
                atPath: destination.appendingPathComponent(entry).path, contents: Data("x".utf8)
            )
        }
    }

    /// 放行：假引擎接着写出文件、正常返回
    func open() { gate.signal() }
}

/// 立刻写出小文件并计数的假引擎：用来数「到底解压了几次」
private final class CountingEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var launches = 0

    var launchCount: Int { lock.lock(); defer { lock.unlock() }; return launches }

    var extractor: Extractor {
        { [self] _, _, entry, destination, _, _ in
            lock.lock(); launches += 1; lock.unlock()
            FileManager.default.createFile(
                atPath: destination.appendingPathComponent(entry).path, contents: Data("x".utf8)
            )
        }
    }
}

/// 造一个含 `说明.txt`（hello）的 zip：包路径与条目
private func makeHelloZip(in work: URL) -> (zip: URL, entry: ArchiveEntry)? {
    let fm = FileManager.default
    let src = work.appendingPathComponent("src", isDirectory: true)
    try? fm.createDirectory(at: src, withIntermediateDirectories: true)
    try? Data("hello\n".utf8).write(to: src.appendingPathComponent("说明.txt"))
    let zip = work.appendingPathComponent("hello.zip")
    guard (try? Tar.create(at: zip, from: [src.appendingPathComponent("说明.txt")], format: "zip")) != nil,
          let listed = try? Tar.list(zip), listed.contains(where: { $0.path == "说明.txt" }) else { return nil }
    return (zip, ArchiveEntry(path: "说明.txt", size: 6, modified: "", mode: "-"))
}

private func workDirectory(_ label: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-pcache-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 关窗时正在解压：等待者在 close() 返回前就收到 .closed（不等引擎）、子进程被终止、
/// 占位与 active 登记全部收尾、目录清理；关窗后的新请求直接失败。
private func testCloseReleasesInflightWaitersImmediately() {
    print("载荷缓存 · 关窗当场放走在途等待者并终止子进程")
    let work = workDirectory("close")
    defer { try? FileManager.default.removeItem(at: work) }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (zip, entry) = makeHelloZip(in: work) else {
            expect(false, "测试归档生成成功")
            return
        }
        let engine = HungEngine()
        let cache = PayloadCache()
        cache.testingExtractor = engine.extractor
        let frame = ArchiveModel.Frame(archive: zip, entries: [entry], engine: .libarchive)

        // 1. 同一条目两个请求：合并成一次解压，子进程以载荷的 jobID 登记
        var results: [(url: URL?, failure: PayloadCache.Failure?)] = []
        for _ in 0..<2 {
            cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { results.append(($0, $1)) }
        }
        expect(cache.inFlightJobIDs.count == 1, "两个请求合并成一次在途解压", "\(cache.inFlightJobIDs.count)")
        expect(waitUntil(10, interval: 0.001) { engine.startedCount == 1 }, "假引擎的子进程已起")
        let jobID = cache.inFlightJobIDs.first
        expect(jobID != nil && TaskRegistry.hasProcess(for: jobID!), "子进程以载荷的 jobID 登记")
        expect(results.isEmpty, "解压没结束前等待者挂着")

        // 2. 关窗：回调在 close() 返回前到达——不等引擎（引擎要 30 秒才自己退出）
        cache.close()
        expect(results.count == 2, "close() 返回前两个等待者都已被回调", "只回来 \(results.count) 个")
        expect(results.count == 2 && results.allSatisfy { $0.url == nil && $0.failure == .closed },
               "两条都是 .closed、都不交付",
               "\(results.map { $0.failure.map { "\($0)" } ?? "nil" })")
        expect(cache.cachedPayloadCount == 0 && cache.unverifiedCopyCount == 0, "关窗后缓存为空")
        var late: PayloadCache.Failure?
        cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { late = $1 }
        expect(late == .closed && engine.launchCount == 1, "关窗后的新请求立刻 .closed，不再起子进程")

        // 3. 子进程被终止，收尾干净：占位释放、active 归零、目录删除
        expect(waitUntil(10) { engine.allTerminated }, "在途子进程被终止（没等它自己退出）")
        // 进程退出与「取消标记」之间有一瞬间的先后（termination handler 运行时机），
        // 这里必须等，直接比较会在 CI 上偶发读到空数组。
        expect(waitUntil(10) { engine.sawCancellation == [true] }, "引擎看到的是取消",
               "\(engine.sawCancellation)")
        expect(waitUntil(10) { cache.inFlightJobIDs.isEmpty }, "在途登记已收尾")
        expect(jobID.map { !TaskRegistry.hasProcess(for: $0) } ?? false, "TaskRegistry 里的进程归属已释放")
        expect(!ScratchUsage.shared.isWorking && !ScratchUsage.shared.isActive(cache.scratch.path),
               "没有残留 active")
        expect(waitUntil(10) { cache.directoryCountOnDisk == 0 && cache.sizeOnDisk() == 0 },
               "临时目录已清理", "目录 \(cache.directoryCountOnDisk) / 字节 \(cache.sizeOnDisk())")
        expect(FileManager.default.fileExists(atPath: zip.path), "归档本身不受影响")
        ScratchUsage.shared.reset()
    }
}

/// 关窗之后才返回的结果（引擎恰好在 terminate 前退出、没看到取消）：不发布、不进缓存、
/// 目录当场退休——第二道闸拦住它。
private func testCloseDiscardsLateResult() {
    print("载荷缓存 · 关窗后到达的结果不进缓存")
    let work = workDirectory("late")
    defer { try? FileManager.default.removeItem(at: work) }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (zip, entry) = makeHelloZip(in: work) else {
            expect(false, "测试归档生成成功")
            return
        }
        let engine = GatedEngine()
        let cache = PayloadCache()
        cache.testingExtractor = engine.extractor
        let frame = ArchiveModel.Frame(archive: zip, entries: [entry], engine: .libarchive)
        var results: [(url: URL?, failure: PayloadCache.Failure?)] = []
        cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { results.append(($0, $1)) }
        expect(waitUntil(10, interval: 0.001) { engine.startedCount == 1 }, "假引擎已起（卡在闸门前）")
        cache.close()
        expect(results.count == 1 && results[0].failure == .closed, "关窗当场放走等待者")

        engine.open()
        expect(waitUntil(10) { cache.inFlightJobIDs.isEmpty && !ScratchUsage.shared.isWorking },
               "解压任务带着结果回来并收尾")
        expect(results.count == 1, "没有第二次回调", "\(results.count)")
        expect(cache.cachedPayloadCount == 0 && cache.unverifiedCopyCount == 0,
               "关窗后到达的结果没有写进缓存", "索引 \(cache.cachedPayloadCount)")
        expect(cache.directoryCountOnDisk == 0, "结果目录已退休", "\(cache.directoryCountOnDisk)")
        ScratchUsage.shared.reset()
    }
}

/// 注入极短时限：等待者收到 .timedOut、子进程被终止、占位释放、ScratchUsage 无残留 active、
/// 目录清理；之后的请求照常。
private func testExtractionTimeoutFailsWaitersAndTerminatesEngine() {
    print("载荷缓存 · 解压超时放走等待者并终止子进程")
    let work = workDirectory("timeout")
    defer { try? FileManager.default.removeItem(at: work) }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (zip, entry) = makeHelloZip(in: work) else {
            expect(false, "测试归档生成成功")
            return
        }
        let engine = HungEngine()
        let cache = PayloadCache()
        cache.testingExtractor = engine.extractor
        cache.extractionTimeout = 0.1
        let frame = ArchiveModel.Frame(archive: zip, entries: [entry], engine: .libarchive)
        var results: [(url: URL?, failure: PayloadCache.Failure?)] = []
        let requested = Date()
        for _ in 0..<2 {
            cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { results.append(($0, $1)) }
        }
        expect(waitUntil(10, interval: 0.001) { engine.startedCount == 1 }, "子进程已起")
        let jobID = cache.inFlightJobIDs.first
        expect(jobID != nil && TaskRegistry.hasProcess(for: jobID!), "子进程以载荷的 jobID 登记")
        expect(results.isEmpty, "到点之前等待者挂着")

        expect(waitUntil(10) { results.count == 2 }, "到点后两个等待者都被放走", "只回来 \(results.count) 个")
        expect(results.count == 2 && results.allSatisfy { $0.url == nil && $0.failure == .timedOut },
               "两条都是 .timedOut、都不交付",
               "\(results.map { $0.failure.map { "\($0)" } ?? "nil" })")
        let elapsed = Date().timeIntervalSince(requested)
        expect(elapsed >= 0.09 && elapsed < 10, "放走发生在时限之后、远早于子进程自然退出的 30 秒",
               String(format: "%.2f 秒", elapsed))
        expect(waitUntil(10) { engine.allTerminated }, "子进程被终止")
        expect(waitUntil(10) { engine.sawCancellation == [true] }, "引擎看到的是取消",
               "\(engine.sawCancellation)")
        expect(waitUntil(10) { cache.inFlightJobIDs.isEmpty && !TaskRegistry.hasProcess(for: jobID!) },
               "占位与进程归属已释放")
        expect(!ScratchUsage.shared.isWorking && !ScratchUsage.shared.isActive(cache.scratch.path),
               "ScratchUsage 没有残留 active")
        expect(waitUntil(10) { cache.directoryCountOnDisk == 0 && cache.sizeOnDisk() == 0 },
               "临时目录已清理", "目录 \(cache.directoryCountOnDisk) / 字节 \(cache.sizeOnDisk())")
        expect(cache.cachedPayloadCount == 0 && cache.unverifiedCopyCount == 0, "超时的结果不进缓存")

        // 超时之后的请求照常：换一个立刻返回的引擎，正常交付
        let quick = CountingEngine()
        cache.testingExtractor = quick.extractor
        var again: URL?
        var againFailure: PayloadCache.Failure?
        cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { again = $0; againFailure = $1 }
        expect(waitUntil(10) { again != nil }, "超时之后再要照常解压交付")
        expect(againFailure == nil && quick.launchCount == 1 && engine.launchCount == 1,
               "新解压由新引擎完成，没再碰卡住的那个")
        expect(cache.inFlightJobIDs.isEmpty && !TaskRegistry.hasProcess, "没有残留登记")
        expect(!ScratchUsage.shared.isWorking, "没有残留 active")
        cache.close()
        ScratchUsage.shared.reset()
    }
}

/// 真实引擎：tar / 7zz 的解压子进程确实以载荷的 jobID 登记、结束后释放。
/// 用 384 MB 的条目让进程跑够久，登记窗口可观察。
private func testRealEngineRegistersUnderPayloadJobID() {
    print("载荷缓存 · 真实 tar / 7zz 以载荷 jobID 登记并在结束后释放")
    let work = workDirectory("real")
    defer { try? FileManager.default.removeItem(at: work) }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        do {
            let source = work.appendingPathComponent("large-data")
            try makeLargeCancellationFixture(at: source)
            let size = try fm.attributesOfItem(atPath: source.path)[.size] as? Int64 ?? -1
            let entry = ArchiveEntry(path: "large-data", size: size, modified: "", mode: "-")
            let tar = work.appendingPathComponent("large.tar")
            try Tar.create(at: tar, from: [source], format: "tar")
            var cases: [(archive: URL, engine: ArchiveEngine, name: String)] = [(tar, .libarchive, "tar")]
            if SevenZip.isAvailable {
                let zip = work.appendingPathComponent("large.zip")
                try SevenZip.create(at: zip, from: [source], format: "zip",
                                    password: nil, volume: nil, level: 1)
                cases.append((zip, .sevenZip, "7zz"))
            }

            for item in cases {
                let cache = PayloadCache()
                let frame = ArchiveModel.Frame(archive: item.archive, entries: [entry], engine: item.engine)
                var delivered: URL?
                var failure: PayloadCache.Failure?
                var done = false
                cache.url(for: entry, in: frame, password: nil, retaining: { [] }) {
                    delivered = $0
                    failure = $1
                    done = true
                }
                guard let jobID = cache.inFlightJobIDs.first else {
                    expect(false, "\(item.name)：请求后立即有在途登记")
                    continue
                }
                expect(waitUntil(10, interval: 0.001) { TaskRegistry.hasProcess(for: jobID) },
                       "\(item.name)：子进程以载荷的 jobID 登记")
                expect(waitUntil(30) { done }, "\(item.name)：解压完成")
                expect(delivered != nil && failure == nil, "\(item.name)：交付成功",
                       failure.map { "\($0)" } ?? "nil")
                let bytes = delivered.flatMap { try? fm.attributesOfItem(atPath: $0.path)[.size] as? Int64 } ?? -1
                expect(bytes == size, "\(item.name)：副本完整", "\(bytes) / \(size)")
                expect(waitUntil(10) { cache.inFlightJobIDs.isEmpty }, "\(item.name)：在途登记已释放")
                expect(!TaskRegistry.hasProcess(for: jobID), "\(item.name)：进程归属已释放")
                expect(!ScratchUsage.shared.isWorking, "\(item.name)：没有残留 active")
                expect(cache.cachedPayloadCount == 1, "\(item.name)：正常结果进缓存")
                cache.close()
                expect(waitUntil(10) { cache.directoryCountOnDisk == 0 }, "\(item.name)：关窗后目录清理")
            }
        } catch {
            expect(false, "真实引擎登记用例", "\(error)")
        }
        ScratchUsage.shared.reset()
    }
}

/// stat 失败且来源根本打不开（不存在 / 无权限）：同步以 .sourceChanged 失败，
/// 不建临时目录、不起子进程。身份取不到但文件可读的才走退化槽。
private func testUnreadableSourceFailsWithoutExtracting() {
    print("载荷缓存 · 来源不存在 / 无权限直接失败，不建目录不起子进程")
    let work = workDirectory("unreadable")
    defer { try? FileManager.default.removeItem(at: work) }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        guard let (zip, entry) = makeHelloZip(in: work) else {
            expect(false, "测试归档生成成功")
            return
        }
        let engine = CountingEngine()
        let cache = PayloadCache()
        cache.testingExtractor = engine.extractor

        // 1. 路径不存在
        let missing = work.appendingPathComponent("不存在.zip")
        let missingFrame = ArchiveModel.Frame(archive: missing, entries: [entry], engine: .libarchive)
        var failure: PayloadCache.Failure?
        var done = false
        cache.url(for: entry, in: missingFrame, password: nil, retaining: { [] }) { failure = $1; done = true }
        expect(done && failure == .sourceChanged, "不存在的来源同步以 .sourceChanged 失败",
               failure.map { "\($0)" } ?? "nil")
        expect(engine.launchCount == 0 && cache.inFlightJobIDs.isEmpty && cache.directoryCountOnDisk == 0,
               "没有起子进程、没有建目录")
        expect(!ScratchUsage.shared.isWorking, "没有登记解压工作")

        // 2. 父目录无权限（stat 报 EACCES）
        let denied = work.appendingPathComponent("denied", isDirectory: true)
        try? fm.createDirectory(at: denied, withIntermediateDirectories: true)
        let secret = denied.appendingPathComponent("secret.zip")
        try? fm.copyItem(at: zip, to: secret)
        try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: denied.path) }
        expect(PayloadCache.SourceIdentity.capture(secret) == nil, "前置：无权限时取不到身份")
        let deniedFrame = ArchiveModel.Frame(archive: secret, entries: [entry], engine: .libarchive)
        failure = nil
        done = false
        cache.url(for: entry, in: deniedFrame, password: nil, retaining: { [] }) { failure = $1; done = true }
        expect(done && failure == .sourceChanged, "无权限的来源同步以 .sourceChanged 失败",
               failure.map { "\($0)" } ?? "nil")
        expect(engine.launchCount == 0 && cache.directoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "同样没有起子进程、没有建目录")

        // 3. 身份取不到但文件可读（个别文件系统的临时故障）：走退化槽，不直接失败
        cache.testingIdentityCapture = { _ in nil }
        let frame = ArchiveModel.Frame(archive: zip, entries: [entry], engine: .libarchive)
        var url: URL?
        cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { u, _ in url = u }
        expect(waitUntil(10) { url != nil } && engine.launchCount == 1, "可读来源照常解压")
        expect(cache.unverifiedCopyCount == 1 && cache.cachedPayloadCount == 0,
               "进的是未验证副本，不是正常缓存")
        cache.close()
        ScratchUsage.shared.reset()
    }
}

/// stat 取不到身份的请求：短窗口内同一归档 + 条目只解压一次（并发合并 + 顺序复用），
/// 到期退休后可重建；不跨路径共享（硬链接也只认路径）；计入归属表上限；锁定 / 关窗退休。
private func testUnverifiedRequestsShareCopyWithinWindow() {
    print("载荷缓存 · 未验证请求短窗口内复用、到期重建、数量有界")
    let work = workDirectory("unverified")
    defer { try? FileManager.default.removeItem(at: work) }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        guard let (zip, entry) = makeHelloZip(in: work) else {
            expect(false, "测试归档生成成功")
            return
        }
        let engine = CountingEngine()
        let cache = PayloadCache()
        cache.testingIdentityCapture = { _ in nil }
        cache.testingExtractor = engine.extractor
        cache.unverifiedReuseWindow = 0.3
        let frame = ArchiveModel.Frame(archive: zip, entries: [entry], engine: .libarchive)

        // 1. 并发三连 + 紧随其后的顺序请求：只解压一次
        var urls: [URL?] = []
        for _ in 0..<3 {
            cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { url, _ in urls.append(url) }
        }
        expect(waitUntil(10) { urls.count == 3 }, "三个并发请求都拿到结果", "\(urls.count)")
        expect(engine.launchCount == 1, "并发请求合并成一次解压", "\(engine.launchCount)")
        expect(urls[0] != nil && Set(urls.compactMap { $0?.path }).count == 1, "三份是同一个副本")
        expect(waitUntil(5) { !ScratchUsage.shared.isWorking }, "解压工作已收尾")
        var later: URL?
        cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { url, _ in later = url }
        expect(later != nil && engine.launchCount == 1, "窗口内的后续请求直接复用，不再解压",
               "\(engine.launchCount)")
        expect(later?.path == urls[0]?.path, "复用的是同一份副本")
        expect(cache.cachedPayloadCount == 0, "未验证副本不进正常缓存")
        expect(cache.unverifiedCopyCount == 1 && cache.ownedDirectoryCount == 1, "但计入归属表",
               "副本 \(cache.unverifiedCopyCount) / 归属 \(cache.ownedDirectoryCount)")

        // 2. 窗口到期：副本退休、目录删除；再要就重新解压
        expect(waitUntil(10) { cache.unverifiedCopyCount == 0 && cache.directoryCountOnDisk == 0 },
               "窗口到期后副本退休、目录删除", "副本 \(cache.unverifiedCopyCount) / 目录 \(cache.directoryCountOnDisk)")
        expect(engine.launchCount == 1, "到期本身不触发解压")
        var again: URL?
        cache.url(for: entry, in: frame, password: nil, retaining: { [] }) { u, _ in again = u }
        expect(waitUntil(10) { again != nil } && engine.launchCount == 2, "超出窗口后重新解压",
               "\(engine.launchCount)")
        expect(again.map { $0.path != later?.path } ?? false, "重建落在新目录")

        // 3. 不跨来源：同一 inode 的硬链接、另一个路径——各自解压，副本各归各的
        let twin = work.appendingPathComponent("twin.zip")
        try? fm.linkItem(at: zip, to: twin)
        let twinFrame = ArchiveModel.Frame(archive: twin, entries: [entry], engine: .libarchive)
        var other: URL?
        cache.url(for: entry, in: twinFrame, password: nil, retaining: { [] }) { u, _ in other = u }
        expect(waitUntil(10) { other != nil } && engine.launchCount == 3, "另一个路径不共享，自己解压",
               "\(engine.launchCount)")
        expect(other.map { $0.path != again?.path } ?? false, "是另一份副本")
        expect(cache.unverifiedCopyCount == 2, "两份未验证副本各归各的", "\(cache.unverifiedCopyCount)")

        // 4. 锁定只退休被锁归档的未验证副本
        cache.lock(zip)
        expect(cache.unverifiedCopyCount == 1, "锁定只摘掉被锁归档的副本", "\(cache.unverifiedCopyCount)")
        expect(!fm.fileExists(atPath: again?.path ?? "x"), "被锁归档的副本已退休")
        expect(fm.fileExists(atPath: other?.path ?? ""), "未锁路径的副本不受影响")
        cache.unlock(zip)

        // 5. 数量有界：40 个不同条目都走未验证槽，归属表 / 副本数 / 磁盘目录都不超过上限
        var misses = 0
        for index in 0..<40 {
            let item = ArchiveEntry(path: String(format: "e%02d.txt", index), size: 1, modified: "", mode: "-")
            var finished = false
            cache.url(for: item, in: frame, password: nil, retaining: { [] }) { _, _ in finished = true }
            if !waitUntil(10, { finished }) { misses += 1 }
        }
        expect(misses == 0, "40 个条目都有结果", "缺 \(misses) 个")
        expect(engine.launchCount == 43, "每个新条目各解压一次", "\(engine.launchCount)")
        expect(cache.ownedDirectoryCount <= PayloadCache.maxOwnedDirectories,
               "归属表不超过上限", "\(cache.ownedDirectoryCount)")
        expect(cache.unverifiedCopyCount <= PayloadCache.maxOwnedDirectories,
               "未验证副本随退休一起收敛", "\(cache.unverifiedCopyCount)")
        expect(cache.directoryCountOnDisk <= PayloadCache.maxOwnedDirectories,
               "磁盘目录不超过上限", "\(cache.directoryCountOnDisk)")
        expect(!ScratchUsage.shared.isWorking, "全部解压工作已收尾")

        // 6. 关窗：未验证副本全部退休
        cache.close()
        expect(cache.unverifiedCopyCount == 0 && cache.ownedDirectoryCount == 0, "关窗清空登记")
        expect(waitUntil(10) { cache.directoryCountOnDisk == 0 }, "关窗后目录清理", "\(cache.directoryCountOnDisk)")
        ScratchUsage.shared.reset()
    }
}

func runPayloadCacheTests() {
    testCloseReleasesInflightWaitersImmediately()
    testCloseDiscardsLateResult()
    testExtractionTimeoutFailsWaitersAndTerminatesEngine()
    testRealEngineRegistersUnderPayloadJobID()
    testUnreadableSourceFailsWithoutExtracting()
    testUnverifiedRequestsShareCopyWithinWindow()
}
