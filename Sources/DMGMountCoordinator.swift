// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  进程级 DMG 挂载租约池。
//
//  设计要点（对应 Codex 评审 R1 / R2）：
//  - 短锁只保护内存状态字典；探测、attach、detach、hdiutil info 全部在锁外执行。
//  - 每个挂载代次有不可重用的 generation；最后释放先在锁内标记 detaching，
//    锁外卸载完成才移除同源占位。
//  - 单飞：同一源路径的并发 acquire 只跑一次 attach，其余等待者循环等待；
//    单个等待者取消只撤销自己，最后一个等待者取消才取消共享任务。
//  - 加密镜像：口令只存进程内随机密钥的 HMAC-SHA256 摘要，常时间比较。
//  - 写前票据：attach 之前先把 source/root/代次/启动身份落盘，回执到达后
//    在独立元数据文件里提交物理媒体与后端；崩溃后 cleanupOrphanedMounts() 复查。
//  - 源回收保护：withUnmountedSource 同时看本进程状态、其他进程的票据与外部挂载。
//

import CryptoKit
import Darwin
import Foundation
import os

/// 挂载归属。PR 1 只允许本次 rrzip 在私有 0o700 目录下创建的挂载；
/// 外部已挂载的映像明确拒绝，提示用户先在访达中推出。
enum MountOwnership: Equatable, Sendable {
    case ownedPrivate(root: URL, backend: DMGSession.Backend, mediaID: UInt64?)
}

enum MountPhase: String, Codable, Sendable {
    case attaching
    case mounted
    case detaching
}

/// 单次挂载借用句柄。引用语义，`release()` 严格幂等。
final class DMGMountLease: @unchecked Sendable {
    let id: UUID
    let mounted: MountedDMG
    let ownership: MountOwnership
    let generation: UInt64
    let isEncrypted: Bool
    private let onRelease: @Sendable (UUID) -> Void
    private let released = OSAllocatedUnfairLock(initialState: false)

    init(id: UUID = UUID(), mounted: MountedDMG, ownership: MountOwnership, generation: UInt64,
         isEncrypted: Bool, onRelease: @escaping @Sendable (UUID) -> Void) {
        self.id = id
        self.mounted = mounted
        self.ownership = ownership
        self.generation = generation
        self.isEncrypted = isEncrypted
        self.onRelease = onRelease
    }

    func release() {
        let first = released.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        if first { onRelease(id) }
    }

    deinit { release() }
}

/// 写前日志票据。`fd` 上的 `flock` 一直持有到卸载完成；
/// 进程被 SIGKILL 时内核自动释放，清理者据此判断票据是否仍然活跃。
final class MountTicket: @unchecked Sendable {
    struct Record: Codable, Sendable {
        var pid: Int32
        var bootID: String
        var source: String
        var root: String
        var generation: UInt64
        var phase: MountPhase
        var createdAt: Double
    }

    struct Commit: Codable, Sendable {
        var deviceNode: String
        var mountPoints: [String]
        var backend: String
        var mediaID: UInt64?
        var isEncrypted: Bool
        var committedAt: Double
        var pendingReview: Bool?
    }

    let id: UUID
    let fileURL: URL
    let metaURL: URL
    let record: Record
    let fd: Int32
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init?(directory: URL, record: Record) {
        let id = UUID()
        let fileURL = directory.appendingPathComponent("\(id.uuidString).json")
        let metaURL = directory.appendingPathComponent("\(id.uuidString).meta.json")
        let fd = open(fileURL.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            unlink(fileURL.path)
            return nil
        }
        self.id = id
        self.fileURL = fileURL
        self.metaURL = metaURL
        self.record = record
        self.fd = fd
        guard Self.write(record, to: fd) else {
            close(fd)
            unlink(fileURL.path)
            return nil
        }
    }

    /// 回退后端时私有根会换一个；票据在同一个 inode 上重写，不替换被 flock 的文件。
    func updateRoot(_ url: URL) {
        var updated = record
        updated.root = url.path
        guard let data = try? JSONEncoder().encode(updated) else { return }
        ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        _ = data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            return Darwin.write(fd, base, buffer.count)
        }
        fsync(fd)
    }

    func commit(_ commit: Commit) {
        guard let data = try? JSONEncoder().encode(commit) else { return }
        let temporary = metaURL.deletingLastPathComponent()
            .appendingPathComponent(".\(metaURL.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, metaURL.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            return
        }
    }

    func closeAndRemove() {
        let first = closed.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard first else { return }
        close(fd)
        unlink(fileURL.path)
        unlink(metaURL.path)
    }

    private static func write(_ record: Record, to fd: Int32) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count <= 0 { return offset }
                offset += count
            }
            return offset
        }
        guard written == data.count else { return false }
        fsync(fd)
        return true
    }
}

/// 一个源路径的挂载记录（值类型，只在池锁内读写）。
struct DMGMountRecord: Sendable {
    let key: String
    let generation: UInt64
    let mounted: MountedDMG
    let root: URL
    let backend: DMGSession.Backend
    let mediaID: UInt64?
    let isEncrypted: Bool
    let passphraseDigest: Data?
    var leaseCount: Int
    var phase: MountPhase
    var externalInstallerOpened: Bool
    let ticket: MountTicket?
}

final class DMGMountCoordinator: @unchecked Sendable {
    static let shared = DMGMountCoordinator()

    struct InFlight {
        let internalJobID: UUID
        var waiters: Int = 0
        var done = false
    }

    private let condition = NSCondition()
    private var records: [String: DMGMountRecord] = [:]
    private var inFlight: [String: InFlight] = [:]
    private var reservations: Set<String> = []
    private var leases: [UUID: LeaseOptions] = [:]

    struct LeaseOptions {
        let key: String
        let generation: UInt64
        let force: Bool
        let legacy: DMGSession.CommandRunner?
        let tool: DMGSession.ToolRunner?
    }
    private var legacyLeases: [String: [DMGMountLease]] = [:]
    private var closed = false
    private var generationCounter: UInt64 = 0
    private let processKey = SymmetricKey(size: .bits256)
    private let ticketDirectory: URL
    private let writesTickets: Bool

    /// 生产用单例使用用户缓存目录；测试可注入独立目录。
    init(ticketDirectory: URL? = nil, writesTickets: Bool = true) {
        self.writesTickets = writesTickets
        if let ticketDirectory {
            self.ticketDirectory = ticketDirectory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.ticketDirectory = base.appendingPathComponent("rrzip/dmg-leases", isDirectory: true)
        }
        if writesTickets {
            try? FileManager.default.createDirectory(at: self.ticketDirectory,
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            _ = chmod(self.ticketDirectory.path, 0o700)
        }
    }

    // MARK: - 查询

    var mountedCount: Int { condition.lock(); defer { condition.unlock() }; return records.count }
    var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }
    var inFlightCount: Int { condition.lock(); defer { condition.unlock() }; return inFlight.count }
    var hasActiveMounts: Bool { mountedCount > 0 || inFlightCount > 0 }

    func contains(source: URL) -> Bool {
        let key = Self.canonicalKey(source)
        condition.lock()
        defer { condition.unlock() }
        return records[key] != nil || inFlight[key] != nil
    }

    /// 这个路径是否落在某个自有挂载卷内；返回该卷的挂载点，供识别检查祖先软链。
    func mountRoot(containing url: URL) -> URL? {
        let path = url.standardizedFileURL.path
        condition.lock()
        defer { condition.unlock() }
        for record in records.values {
            for point in record.mounted.mountPoints {
                let root = point.standardizedFileURL.path
                let prefix = root.hasSuffix("/") ? root : root + "/"
                if path.hasPrefix(prefix) { return point }
            }
        }
        return nil
    }

    func generation(for source: URL) -> UInt64? {
        let key = Self.canonicalKey(source)
        condition.lock()
        defer { condition.unlock() }
        return records[key]?.generation
    }

    // MARK: - 取得租约

    func acquire(_ url: URL, password: String?, jobID: UUID?) throws -> DMGMountLease {
        try acquire(url, password: password, jobID: jobID, preferDiskutil: DMGSession.supportsDiskutilImage,
                    run: DMGSession.runTool, legacy: { try DMGSession.runTool("/usr/bin/hdiutil", $0, $1) })
    }

    func acquire(_ url: URL, password: String?, jobID: UUID?,
                 preferDiskutil: Bool, run: @escaping DMGSession.ToolRunner,
                 legacy: @escaping DMGSession.CommandRunner) throws -> DMGMountLease {
        let source = url.standardizedFileURL
        let key = Self.canonicalKey(source)
        let deadline = Date().addingTimeInterval(600)
        while true {
            try TaskRegistry.checkCancellation(jobID)
            if Date() > deadline { throw ArchiveError.tool("等待磁盘映像挂载超时") }

            var leaderFlight: InFlight?
            var shouldWait = false
            var grant: DMGMountRecord?
            var detaching = false
            condition.lock()
            if closed {
                condition.unlock()
                throw ArchiveError.cancelled
            }
            if reservations.contains(key) {
                condition.unlock()
                throw ArchiveError.tool("磁盘映像正在被回收，请稍后重试")
            }
            if let record = records[key] {
                if record.phase == .mounted {
                    if let digest = record.passphraseDigest {
                        guard let password, !password.isEmpty,
                              Self.constantTimeEqual(Self.digest(password, key: processKey), digest) else {
                            condition.unlock()
                            throw ArchiveError.needsPassword
                        }
                    }
                    var updated = record
                    updated.leaseCount += 1
                    records[key] = updated
                    grant = updated
                } else {
                    // detaching：等锁外卸载完成后重试，绝不在旧代次卸载期间重新 attach。
                    detaching = true
                }
            } else if var flight = inFlight[key] {
                flight.waiters += 1
                inFlight[key] = flight
                shouldWait = true
            } else {
                generationCounter += 1
                let flight = InFlight(internalJobID: UUID())
                inFlight[key] = flight
                leaderFlight = flight
            }
            condition.unlock()

            if let grant {
                return makeLease(grant, force: true, legacy: nil)
            }
            if detaching {
                try waitForDetach(key: key, jobID: jobID)
                continue
            }
            if shouldWait {
                switch waitForFlight(key: key, jobID: jobID) {
                case .retry: continue
                case .cancelled: throw ArchiveError.cancelled
                }
            }
            if let flight = leaderFlight {
                return try lead(key: key, source: source, password: password, jobID: jobID,
                                flight: flight, preferDiskutil: preferDiskutil, run: run, legacy: legacy)
            }
        }
    }

    private enum WaitOutcome { case retry, cancelled }

    private func waitForFlight(key: String, jobID: UUID?) -> WaitOutcome {
        condition.lock()
        defer {
            if var flight = inFlight[key] {
                flight.waiters = max(0, flight.waiters - 1)
                inFlight[key] = flight
                if flight.waiters == 0 && !flight.done {
                    TaskRegistry.cancel(flight.internalJobID)
                }
            }
            condition.unlock()
        }
        while true {
            if closed { return .cancelled }
            if inFlight[key] == nil { return .retry }
            if let jobID, TaskRegistry.wasCancelled(jobID) { return .cancelled }
            if Task.isCancelled { return .cancelled }
            _ = condition.wait(until: Date().addingTimeInterval(0.05))
        }
    }

    /// 最后释放者正在锁外卸载：等它收尾再重新走命中/attach 逻辑。
    private func waitForDetach(key: String, jobID: UUID?) throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(120)
        while let record = records[key], record.phase != .mounted {
            try TaskRegistry.checkCancellation(jobID)
            if Task.isCancelled || closed { throw ArchiveError.cancelled }
            guard Date() < deadline else { throw ArchiveError.tool("等待磁盘映像卸载超时") }
            _ = condition.wait(until: Date().addingTimeInterval(0.05))
        }
    }

    private func lead(key: String, source: URL, password: String?, jobID: UUID?, flight: InFlight,
                      preferDiskutil: Bool, run: @escaping DMGSession.ToolRunner,
                      legacy: @escaping DMGSession.CommandRunner) throws -> DMGMountLease {
        try? TaskRegistry.claim(flight.internalJobID)
        defer {
            TaskRegistry.release(flight.internalJobID)
            condition.lock()
            if var current = inFlight[key], current.internalJobID == flight.internalJobID {
                current.done = true
                inFlight[key] = current
                inFlight[key] = nil
            }
            condition.broadcast()
            condition.unlock()
        }

        let generation = nextGeneration()
        let root = try DMGSession.makeMountRoot()
        let ticket = makeTicket(source: source, root: root, generation: generation)
        do {
            let attached = try DMGSession.performAttach(source: source, root: root, password: password,
                                                       jobID: jobID, internalJobID: flight.internalJobID,
                                                       preferDiskutil: preferDiskutil, run: run, legacy: legacy)
            if attached.root != root { ticket?.updateRoot(attached.root) }
            ticket?.commit(MountTicket.Commit(deviceNode: attached.mounted.deviceNode,
                                              mountPoints: attached.mounted.mountPoints.map(\.path),
                                              backend: attached.backend.rawValue,
                                              mediaID: attached.mediaID,
                                              isEncrypted: attached.isEncrypted,
                                              committedAt: Date().timeIntervalSince1970))
            let digest = attached.isEncrypted ? password.map { Self.digest($0, key: processKey) } : nil
            let record = DMGMountRecord(key: key, generation: generation, mounted: attached.mounted,
                                        root: attached.root, backend: attached.backend,
                                        mediaID: attached.mediaID, isEncrypted: attached.isEncrypted,
                                        passphraseDigest: digest, leaseCount: 1, phase: .mounted,
                                        externalInstallerOpened: false, ticket: ticket)
            condition.lock()
            let rejected = closed || TaskRegistry.wasCancelled(flight.internalJobID)
                || jobID.map(TaskRegistry.wasCancelled) == true
            if !rejected { records[key] = record }
            condition.broadcast()
            condition.unlock()
            guard !rejected else {
                DMGSession.performDetach(record, force: true, run: run, legacy: nil)
                throw ArchiveError.cancelled
            }
            return makeLease(record, force: true, legacy: nil)
        } catch {
            ticket?.closeAndRemove()
            if records[key]?.generation != generation {
                DMGSession.removeMountRoot(root, backend: preferDiskutil ? .diskutil : .hdiutil)
            }
            throw error
        }
    }

    private func nextGeneration() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        generationCounter += 1
        return generationCounter
    }

    private func makeTicket(source: URL, root: URL, generation: UInt64) -> MountTicket? {
        guard writesTickets else { return nil }
        let record = MountTicket.Record(pid: ProcessInfo.processInfo.processIdentifier,
                                        bootID: Self.bootIdentifier(), source: source.path,
                                        root: root.path, generation: generation,
                                        phase: .attaching, createdAt: Date().timeIntervalSince1970)
        return MountTicket(directory: ticketDirectory, record: record)
    }

    private func makeLease(_ record: DMGMountRecord, force: Bool,
                           legacy: DMGSession.CommandRunner?) -> DMGMountLease {
        let lease = DMGMountLease(mounted: record.mounted,
                                  ownership: .ownedPrivate(root: record.root, backend: record.backend,
                                                           mediaID: record.mediaID),
                                  generation: record.generation, isEncrypted: record.isEncrypted) { [weak self] id in
            self?.release(id: id)
        }
        condition.lock()
        leases[lease.id] = LeaseOptions(key: record.key, generation: record.generation,
                                         force: force, legacy: legacy, tool: nil)
        condition.unlock()
        return lease
    }

    // MARK: - 释放

    func release(id: UUID) {
        var action: DMGMountRecord?
        condition.lock()
        guard let info = leases.removeValue(forKey: id),
              var record = records[info.key], record.generation == info.generation else {
            condition.unlock()
            return
        }
        record.leaseCount -= 1
        if record.leaseCount > 0 {
            records[info.key] = record
            condition.unlock()
            return
        }
        record.phase = .detaching
        records[info.key] = record
        action = record
        condition.broadcast()
        condition.unlock()

        guard let action else { return }
        let detached = DMGSession.performDetach(action, force: info.force, run: info.tool ?? DMGSession.runTool,
                                                legacy: info.legacy)
        if detached {
            finishDetach(action)
        } else {
            // 温和卸载失败且不允许强制（例如已交接系统安装程序）：保留登记，后续还能再试。
            restoreAfterFailedDetach(action)
        }
    }

    private func restoreAfterFailedDetach(_ record: DMGMountRecord) {
        condition.lock()
        if var current = records[record.key], current.generation == record.generation {
            current.phase = .mounted
            current.leaseCount = 0
            records[record.key] = current
        }
        condition.broadcast()
        condition.unlock()
    }

    /// 让指定租约在释放时使用调用方给的工具（测试注入 / 旧的 detach 重载）。
    func overrideRelease(id: UUID, force: Bool, legacy: DMGSession.CommandRunner?,
                         tool: DMGSession.ToolRunner? = nil) {
        condition.lock()
        if let info = leases[id] {
            leases[id] = LeaseOptions(key: info.key, generation: info.generation, force: force,
                                      legacy: legacy ?? info.legacy, tool: tool ?? info.tool)
        }
        condition.unlock()
    }

    private func finishDetach(_ record: DMGMountRecord) {
        condition.lock()
        if records[record.key]?.generation == record.generation { records[record.key] = nil }
        condition.broadcast()
        condition.unlock()
    }

    // MARK: - 旧 API（DMGSession.mount / detach）

    func retainLegacy(_ lease: DMGMountLease) {
        let key = Self.canonicalKey(lease.mounted.source)
        condition.lock()
        legacyLeases[key, default: []].append(lease)
        condition.unlock()
    }

    func releaseLegacy(_ mounted: MountedDMG, force: Bool, legacy: DMGSession.CommandRunner?,
                       tool: DMGSession.ToolRunner? = nil) {
        let key = Self.canonicalKey(mounted.source)
        condition.lock()
        var lease: DMGMountLease?
        if var pending = legacyLeases[key] {
            if let index = pending.lastIndex(where: { $0.mounted.deviceNode == mounted.deviceNode }) {
                lease = pending.remove(at: index)
            }
            legacyLeases[key] = pending.isEmpty ? nil : pending
        }
        condition.unlock()
        if let lease, lease.mounted.deviceNode == mounted.deviceNode {
            overrideRelease(id: lease.id, force: force, legacy: legacy, tool: tool)
            lease.release()
            return
        }
        // 不是通过 mount() 登记的挂载：按设备身份强制卸载。
        forceDetach(source: mounted.source, deviceNode: mounted.deviceNode, force: force,
                    legacy: legacy, tool: tool)
    }

    func forceDetach(source: URL, deviceNode: String?, force: Bool, legacy: DMGSession.CommandRunner?,
                     tool: DMGSession.ToolRunner? = nil) {
        let key = Self.canonicalKey(source)
        var action: DMGMountRecord?
        condition.lock()
        if var record = records[key], deviceNode == nil || record.mounted.deviceNode == deviceNode {
            record.leaseCount = 0
            record.phase = .detaching
            records[key] = record
            action = record
        }
        condition.broadcast()
        condition.unlock()
        guard let action else { return }
        if DMGSession.performDetach(action, force: force, run: tool ?? DMGSession.runTool, legacy: legacy) {
            finishDetach(action)
        } else {
            restoreAfterFailedDetach(action)
        }
    }

    func markExternalInstallerOpened(_ mounted: MountedDMG) {
        let key = Self.canonicalKey(mounted.source)
        condition.lock()
        if var record = records[key], record.mounted.deviceNode == mounted.deviceNode {
            record.externalInstallerOpened = true
            records[key] = record
        }
        condition.unlock()
    }

    func allowsForcedDetach(_ mounted: MountedDMG) -> Bool {
        let key = Self.canonicalKey(mounted.source)
        condition.lock()
        defer { condition.unlock() }
        return records[key]?.externalInstallerOpened != true
    }

    // MARK: - 退出

    /// 测试用：确认已完全卸载后重新打开准入。生产不会在关闭后再次打开。
    func resetForTesting() {
        condition.lock()
        if records.isEmpty && inFlight.isEmpty && legacyLeases.isEmpty { closed = false }
        condition.broadcast()
        condition.unlock()
    }

    func beginShutdown() {
        condition.lock()
        closed = true
        let flights = Array(inFlight.values)
        condition.broadcast()
        condition.unlock()
        for flight in flights { TaskRegistry.cancel(flight.internalJobID) }
    }

    /// 同步排空：先封禁准入、取消在途 attach，等待其收尾（有界），再卸载全部自有挂载。
    func detachAll(timeout: TimeInterval = 20) {
        beginShutdown()
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while !inFlight.isEmpty, Date() < deadline {
            _ = condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        let pending = Array(records.values)
        condition.unlock()
        for record in pending {
            DMGSession.performDetach(record, force: true, run: DMGSession.runTool, legacy: nil)
            finishDetach(record)
        }
        condition.lock()
        let leftover = legacyLeases.values.flatMap { $0 }
        legacyLeases.removeAll()
        condition.unlock()
        for lease in leftover { lease.release() }
    }

    /// 退出阶段的异步排空：主线程不等待任何子进程。
    func drainForTermination(timeout: TimeInterval = 20) {
        beginShutdown()
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        while !inFlight.isEmpty, Date() < deadline {
            _ = condition.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        let pending = Array(records.values)
        condition.unlock()
        for record in pending {
            DMGSession.performDetach(record, force: true, run: DMGSession.runTool, legacy: nil)
            finishDetach(record)
        }
    }

    // MARK: - 源回收保护

    func withUnmountedSource(_ source: URL, _ body: () throws -> Void) rethrows -> Bool {
        let key = Self.canonicalKey(source)
        condition.lock()
        if closed || records[key] != nil || inFlight[key] != nil || reservations.contains(key) {
            condition.unlock()
            return false
        }
        reservations.insert(key)
        condition.unlock()
        defer {
            condition.lock()
            reservations.remove(key)
            condition.broadcast()
            condition.unlock()
        }
        if ticketInUseByOtherProcess(sourceKey: key) { return false }
        if DMGSession.imageAttachedExternally(source: source) { return false }
        try body()
        return true
    }

    private func ticketInUseByOtherProcess(sourceKey: String) -> Bool {
        guard writesTickets,
              let names = try? FileManager.default.contentsOfDirectory(atPath: ticketDirectory.path) else {
            return false
        }
        for name in names where name.hasSuffix(".json") && !name.hasSuffix(".meta.json") {
            let url = ticketDirectory.appendingPathComponent(name)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 { return true }
            _ = flock(fd, LOCK_UN)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_size > 0, info.st_size <= 64 * 1024 else { continue }
            var data = Data(count: Int(info.st_size))
            let read = data.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return Darwin.read(fd, base, buffer.count)
            }
            guard read > 0, let record = try? JSONDecoder().decode(MountTicket.Record.self, from: data),
                  Self.canonicalKey(URL(fileURLWithPath: record.source)) == sourceKey else { continue }
            return true
        }
        return false
    }

    // MARK: - 崩溃自愈

    /// 启动后后台执行。`EWOULDBLOCK` 说明另一个存活进程（例如并行 CLI）持有票据，绝对跳过。
    func cleanupOrphanedMounts(run: DMGSession.ToolRunner? = nil) {
        let run = run ?? DMGSession.runTool
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: ticketDirectory.path) else {
            return
        }
        let bootID = Self.bootIdentifier()
        for name in names.sorted() where name.hasSuffix(".json") && !name.hasSuffix(".meta.json") {
            review(ticketNamed: name, bootID: bootID, run: run)
        }
    }

    private func review(ticketNamed name: String, bootID: String, run: DMGSession.ToolRunner) {
        let url = ticketDirectory.appendingPathComponent(name)
        let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { return } // 仍被存活进程持有
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0, info.st_size <= 64 * 1024 else {
            unlink(url.path)
            return
        }
        var data = Data(count: Int(info.st_size))
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return Darwin.read(fd, base, buffer.count)
        }
        guard read > 0, let record = try? JSONDecoder().decode(MountTicket.Record.self, from: data) else {
            unlink(url.path)
            return
        }
        let metaURL = ticketDirectory.appendingPathComponent(name.replacingOccurrences(of: ".json", with: ".meta.json"))
        let commit = (try? Data(contentsOf: metaURL))
            .flatMap { try? JSONDecoder().decode(MountTicket.Commit.self, from: $0) }
        guard let commit, commit.pendingReview != true else {
            // attach 未取得 deviceNode 就崩溃：保留待复查记录，绝不当成已完成。
            if commit == nil {
                let pending = MountTicket.Commit(deviceNode: "", mountPoints: [], backend: "",
                                                 mediaID: nil, isEncrypted: false,
                                                 committedAt: Date().timeIntervalSince1970,
                                                 pendingReview: true)
                if let encoded = try? JSONEncoder().encode(pending) {
                    try? encoded.write(to: metaURL, options: .atomic)
                }
            }
            return
        }

        // 归属核验：设备此刻仍挂载，且每个挂载点都在票据的私有根内。
        guard let entities = DMGSession.attachedEntities(forDevice: commit.deviceNode, run: run) else {
            // hdiutil 查询失败：不猜，保留票据等下次复查。
            return
        }
        if entities.isEmpty {
            // 设备已不在，清掉私有根与票据。
            DMGSession.removeMountRoot(URL(fileURLWithPath: record.root, isDirectory: true), backend: .hdiutil)
            unlink(metaURL.path)
            unlink(url.path)
            return
        }
        let root = URL(fileURLWithPath: record.root, isDirectory: true)
        let owned = entities.allSatisfy { point in
            let canonical = DMGSession.canonicalMountPath(point)
            return (try? ArchivePathGuard.validateContained(canonical, within: DMGSession.canonicalMountPath(root))) != nil
                && canonical.path != DMGSession.canonicalMountPath(root).path
        }
        guard owned else {
            // 归属不明或已被外部换挂：禁止卸载整盘。
            return
        }
        // 跨重启忽略旧媒体 ID：只有同一次启动且 ID 一致才额外确认。
        if record.bootID == bootID, let mediaID = commit.mediaID,
           DMGSession.mediaRegistryID(commit.deviceNode) != mediaID {
            return
        }
        guard DMGSession.performDetach(record: record.root, deviceNode: commit.deviceNode,
                                       backend: DMGSession.Backend(rawValue: commit.backend) ?? .hdiutil,
                                       mediaID: commit.mediaID, force: true, run: run) else {
            return
        }
        unlink(metaURL.path)
        unlink(url.path)
    }

    // MARK: - 工具

    static func canonicalKey(_ url: URL) -> String {
        DMGSession.canonicalMountPath(url.standardizedFileURL).path
    }

    static func digest(_ password: String, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(password.utf8), using: key))
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }

    static func bootIdentifier() -> String {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctl(&mib, 2, &time, &size, nil, 0) == 0 else { return "unknown" }
        return "\(time.tv_sec).\(time.tv_usec)"
    }
}
