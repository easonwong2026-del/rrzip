// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  挂载租约池回归：共享、单飞、加密口令隔离、写前票据、崩溃自愈与源回收保护。

import CryptoKit
import Darwin
import Foundation

private func coordinatorScenario(_ name: String, _ body: (InstallerFixture) throws -> Void) {
    let root = fixtures.appendingPathComponent("mount-lease-" + name, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body(InstallerFixture(root: root))
    } catch {
        expect(false, name, error.localizedDescription)
    }
}

private func acquire(_ coordinator: DMGMountCoordinator, _ image: URL, password: String? = nil,
                     tool: @escaping DMGSession.ToolRunner = DMGSession.runTool,
                     legacy: @escaping DMGSession.CommandRunner = {
                         try InstallerProcess.run("/usr/bin/hdiutil", $0, stdin: $1)
                     },
                     jobID: UUID? = nil) throws -> DMGMountLease {
    try coordinator.acquire(image, password: password, jobID: jobID,
                            preferDiskutil: DMGSession.supportsDiskutilImage, run: tool, legacy: legacy)
}

private func testLeaseSharingAndCounting() {
    coordinatorScenario("shared") { fixture in
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("shared", from: source)
        var attaches = 0
        // 两种后端都要计数：macOS 26 走 diskutil image attach，14/15 走 hdiutil attach。
        let countingTool: DMGSession.ToolRunner = { tool, arguments, input in
            if arguments.first == "attach" || Array(arguments.prefix(2)) == ["image", "attach"] { attaches += 1 }
            return try InstallerProcess.run(tool, arguments, stdin: input)
        }
        let countingLegacy: DMGSession.CommandRunner = { arguments, input in
            if arguments.first == "attach" { attaches += 1 }
            return try InstallerProcess.run("/usr/bin/hdiutil", arguments, stdin: input)
        }
        do {
            let first = try acquire(DMGMountCoordinator.shared, image, tool: countingTool, legacy: countingLegacy)
            let second = try acquire(DMGMountCoordinator.shared, image, tool: countingTool, legacy: countingLegacy)
            expect(attaches == 1, "同一映像的两次 acquire 只 attach 一次")
            expect(first.generation == second.generation, "共享同一挂载代次")
            expect(first.mounted.deviceNode == second.mounted.deviceNode, "共享同一设备")
            expect(DMGMountRegistry.shared.count == 1, "池里只有一个挂载记录")
            second.release()
            expect(DMGMountRegistry.shared.contains(source: image), "释放第一个租约后仍保持挂载")
            first.release()
            expect(!DMGMountRegistry.shared.contains(source: image), "最后一个租约释放后卸载")
            expect(!FileManager.default.fileExists(atPath: first.mounted.mountPoint.path), "卸载后私有挂载点消失")

            // 本机若支持 diskutil 后端，再强制走 hdiutil 分支验证同一份单飞逻辑。
            if DMGSession.supportsDiskutilImage {
                attaches = 0
                let hdiA = try DMGMountCoordinator.shared.acquire(image, password: nil, jobID: nil,
                                                                  preferDiskutil: false,
                                                                  run: countingTool, legacy: countingLegacy)
                let hdiB = try DMGMountCoordinator.shared.acquire(image, password: nil, jobID: nil,
                                                                  preferDiskutil: false,
                                                                  run: countingTool, legacy: countingLegacy)
                expect(attaches == 1, "强制 hdiutil 后端时两次 acquire 也只 attach 一次")
                hdiB.release()
                hdiA.release()
            }
        } catch {
            expect(false, "租约共享", error.localizedDescription)
        }
    }
}

private func testEncryptedLeaseIsolation() {
    coordinatorScenario("encrypted") { fixture in
        let source = try fixture.directory("source")
        try Data("secret".utf8).write(to: source.appendingPathComponent("secret.txt"))
        let password = "租约口令 " + UUID().uuidString
        let image = try fixture.image("encrypted-lease", from: source, password: password)
        do {
            let first = try acquire(DMGMountCoordinator.shared, image, password: password)
            expect(first.isEncrypted, "加密映像租约标记为加密")
            do {
                _ = try acquire(DMGMountCoordinator.shared, image, password: nil)
                expect(false, "无密码不得借用已解锁的加密挂载")
            } catch {
                if case ArchiveError.needsPassword = error {
                    expect(true, "无密码不得借用已解锁的加密挂载")
                } else {
                    expect(false, "无密码不得借用已解锁的加密挂载", error.localizedDescription)
                }
            }
            do {
                _ = try acquire(DMGMountCoordinator.shared, image, password: "incorrect")
                expect(false, "错误密码不得借用已解锁的加密挂载")
            } catch {
                if case ArchiveError.needsPassword = error {
                    expect(true, "错误密码不得借用已解锁的加密挂载")
                } else {
                    expect(false, "错误密码不得借用已解锁的加密挂载", error.localizedDescription)
                }
            }
            let same = try acquire(DMGMountCoordinator.shared, image, password: password)
            expect(same.generation == first.generation, "独立完成鉴权的调用方共享同一租约")
            same.release()
            first.release()
            expect(!DMGMountRegistry.shared.contains(source: image), "加密租约释放后卸载")
        } catch {
            expect(false, "加密租约", error.localizedDescription)
        }
    }
}

private func testDigestIsSaltedAndConstantTime() {
    let coordinator = DMGMountCoordinator(ticketDirectory: nil, writesTickets: false)
    _ = coordinator
    let key = SymmetricKey(size: .bits256)
    let digest = DMGMountCoordinator.digest("hunter2", key: key)
    expect(digest.count == 32, "口令摘要为 32 字节 HMAC-SHA256")
    expect(DMGMountCoordinator.digest("hunter2", key: key) == digest, "同一密钥摘要稳定")
    expect(DMGMountCoordinator.digest("hunter3", key: key) != digest, "不同口令摘要不同")
    expect(DMGMountCoordinator.constantTimeEqual(digest, digest), "常时间比较相等")
    expect(!DMGMountCoordinator.constantTimeEqual(digest, Data(digest.dropLast())), "长度不同直接不等")
}

private func testOrphanTicketCleanup() {
    coordinatorScenario("orphan") { fixture in
        let leaseDirectory = fixture.root.appendingPathComponent("leases", isDirectory: true)
        try fixture.fm.createDirectory(at: leaseDirectory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("orphan", from: source)
        let owner = DMGMountCoordinator(ticketDirectory: leaseDirectory)
        do {
            let lease = try acquire(owner, image)
            guard case .ownedPrivate(let root, let backend, _) = lease.ownership else {
                lease.release()
                return expect(false, "自有私有挂载")
            }
            // 存活进程的票据：flock 仍被持有，清理者必须跳过。
            let liveTickets = ((try? fixture.fm.contentsOfDirectory(atPath: leaseDirectory.path)) ?? [])
                .filter { $0.hasSuffix(".json") && !$0.hasSuffix(".meta.json") }
            let liveTicketName = liveTickets.first ?? ""
            expect(liveTickets.count == 1 && !liveTicketName.isEmpty, "挂载时写入一张写前票据")

            // 伪造一张「崩溃遗留」票据：没有 flock，描述同一个真实挂载。
            let id = UUID().uuidString
            let record = MountTicket.Record(pid: 1, bootID: DMGMountCoordinator.bootIdentifier(),
                                            source: image.path, root: root.path, generation: 999,
                                            phase: .attaching, createdAt: Date().timeIntervalSince1970)
            let ticketURL = leaseDirectory.appendingPathComponent("\(id).json")
            try JSONEncoder().encode(record).write(to: ticketURL)
            let commit = MountTicket.Commit(deviceNode: lease.mounted.deviceNode,
                                            mountPoints: lease.mounted.mountPoints.map(\.path),
                                            backend: backend.rawValue, mediaID: nil,
                                            isEncrypted: false, committedAt: Date().timeIntervalSince1970)
            try JSONEncoder().encode(commit)
                .write(to: leaseDirectory.appendingPathComponent("\(id).meta.json"))

            let healer = DMGMountCoordinator(ticketDirectory: leaseDirectory)
            healer.cleanupOrphanedMounts()
            expect(!fixture.fm.fileExists(atPath: root.path), "崩溃遗留的自有挂载被复查后卸载")
            expect(!fixture.fm.fileExists(atPath: ticketURL.path), "已处理的票据被移除")
            expect(fixture.fm.fileExists(atPath: leaseDirectory.appendingPathComponent(liveTicketName).path),
                   "仍被存活进程持有的票据绝对跳过")

            // attach 未取得 deviceNode 的票据保留待复查，绝不当成已完成。
            let pendingID = UUID().uuidString
            let pendingRecord = MountTicket.Record(pid: 1, bootID: "old-boot", source: image.path,
                                                   root: "/tmp/rrzip-nonexistent", generation: 1000,
                                                   phase: .attaching, createdAt: Date().timeIntervalSince1970)
            let pendingURL = leaseDirectory.appendingPathComponent("\(pendingID).json")
            try JSONEncoder().encode(pendingRecord).write(to: pendingURL)
            healer.cleanupOrphanedMounts()
            expect(fixture.fm.fileExists(atPath: pendingURL.path), "未取得 deviceNode 的票据保留待复查")
            lease.release()
        } catch {
            expect(false, "崩溃自愈", error.localizedDescription)
        }
    }
}

private func testUnmountedSourceGuard() {
    coordinatorScenario("source guard") { fixture in
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("source-guard", from: source)
        var removed = false
        do {
            let lease = try acquire(DMGMountCoordinator.shared, image)
            let mountedResult = DMGMountRegistry.shared.withUnmountedSource(image) {
                removed = true
            }
            expect(!mountedResult && !removed, "挂载期间拒绝回收源文件")
            lease.release()
            let idleResult = DMGMountRegistry.shared.withUnmountedSource(image) {
                removed = true
            }
            expect(idleResult && removed, "空闲后允许回收源文件")
        } catch {
            expect(false, "源回收保护", error.localizedDescription)
        }
    }
}

private func testDetachFailureKeepsRecord() {
    coordinatorScenario("detach busy") { fixture in
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("detach-busy", from: source)
        do {
            let lease = try acquire(DMGMountCoordinator.shared, image)
            let busy: DMGSession.ToolRunner = { _, _, _ in (Data(), "resource busy", 1) }
            DMGMountCoordinator.shared.overrideRelease(id: lease.id, force: false, legacy: nil, tool: busy)
            lease.release()
            expect(DMGMountRegistry.shared.contains(source: image), "温和卸载失败时保留挂载登记")
            // 换回真实工具收尾。
            DMGSession.detach(lease.mounted)
            expect(!DMGMountRegistry.shared.contains(source: image), "恢复后可以再次卸载")
        } catch {
            expect(false, "卸载失败保留登记", error.localizedDescription)
        }
    }
}

func runDMGMountCoordinatorTests() {
    // 前面的退出用例会把进程级池关掉；这里确认已完全卸载后重新打开准入。
    DMGMountCoordinator.shared.resetForTesting()
    testDigestIsSaltedAndConstantTime()
    testLeaseSharingAndCounting()
    testEncryptedLeaseIsolation()
    testOrphanTicketCleanup()
    testUnmountedSourceGuard()
    testDetachFailureKeepsRecord()
}
