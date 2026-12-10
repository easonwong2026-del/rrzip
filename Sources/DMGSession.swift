// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Darwin
import Foundation
import IOKit
import os

enum DMGError: LocalizedError, Equatable {
    case hasLicenseAgreement
    case alreadyOpen
    case mountedElsewhere
    case noChecksum
    case mountFailed(String)
    case invalidImage(String)

    var errorDescription: String? {
        switch self {
        case .hasLicenseAgreement: return "此映像包含软件许可协议，请使用系统磁盘映像挂载器打开"
        case .alreadyOpen: return "此映像已在 rrzip 窗口中打开，请先关闭对应窗口后再试"
        case .mountedElsewhere: return "映像已在其他位置挂载，请先在访达中推出后再试"
        case .noChecksum: return "此映像没有可供校验的校验和"
        case .mountFailed(let reason): return "无法挂载磁盘映像：\(reason)"
        case .invalidImage(let reason): return "无法读取磁盘映像：\(reason)"
        }
    }
}

struct DMGImageInfo: Equatable, Sendable {
    let isEncrypted: Bool
    let hasLicenseAgreement: Bool
    let format: String?

    static func parseImageInfo(_ data: Data) throws -> DMGImageInfo {
        guard let properties = DMGSession.plist(data),
              let flags = properties["Properties"] as? [String: Any] else {
            throw DMGError.invalidImage("缺少映像属性")
        }
        return DMGImageInfo(isEncrypted: flags["Encrypted"] as? Bool ?? false,
                            hasLicenseAgreement: flags["Software License Agreement"] as? Bool ?? false,
                            format: properties["Format"] as? String)
    }

    static func parseDiskutilInfo(_ data: Data) throws -> DMGImageInfo {
        guard let properties = DMGSession.plist(data),
              let format = properties["Image Format"] as? String, !format.isEmpty,
              let flags = properties["Encryption Info"] as? [String: Any],
              let encrypted = flags["Is Encrypted"] as? NSNumber,
              [0, 1].contains(encrypted) else {
            throw DMGError.invalidImage("缺少映像属性")
        }
        // diskutil 的回执没有 SLA 字段，调用方另行确认。
        return DMGImageInfo(isEncrypted: encrypted.boolValue, hasLicenseAgreement: false, format: format)
    }
}

struct MountedDMG: Equatable, Hashable, Sendable {
    let source: URL
    let deviceNode: String
    /// 映像可能带有多个可浏览卷；第一个是默认浏览目标。
    let mountPoints: [URL]

    let partitionOrder: [URL]
    var mountPoint: URL { mountPoints[0] }

    init(source: URL, deviceNode: String, mountPoints: [URL], partitionOrder: [URL]? = nil) {
        precondition(!mountPoints.isEmpty, "挂载卷列表不能为空")
        self.source = source
        self.deviceNode = deviceNode
        self.mountPoints = mountPoints
        self.partitionOrder = partitionOrder ?? mountPoints
    }

    /// 把指定卷提到首位。设备与来源不变，注册表仍按同一个挂载对象登记与卸载。
    func mounting(_ point: URL) -> MountedDMG {
        guard mountPoints.first != point, mountPoints.contains(point) else { return self }
        return MountedDMG(source: source, deviceNode: deviceNode,
                          mountPoints: [point] + mountPoints.filter { $0 != point }, partitionOrder: partitionOrder)
    }

    // 同一设备的所有卷属于同一次挂载：卷顺序变化不应让注册表找不到登记。
    static func == (lhs: MountedDMG, rhs: MountedDMG) -> Bool {
        lhs.deviceNode == rhs.deviceNode && lhs.source.standardizedFileURL == rhs.source.standardizedFileURL
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(deviceNode)
        hasher.combine(source.standardizedFileURL)
    }

    static func parseAttachOutput(_ data: Data, source: URL) throws -> MountedDMG {
        guard let entities = DMGSession.plist(data)?["system-entities"] as? [[String: Any]] else {
            throw DMGError.mountFailed("缺少挂载设备")
        }
        return try parseEntities(entities, source: source)
    }

    private static func deviceNode(in entity: [String: Any], whole: Bool = false) -> String? {
        guard let entry = entity["dev-entry"] as? String else { return nil }
        let node = entry.hasPrefix("/dev/") ? entry : "/dev/" + entry
        let pattern = whole ? #"\A/dev/disk[0-9]+\z"# : #"\A/dev/disk[0-9]+(s[0-9]+)*\z"#
        return node.range(of: pattern, options: .regularExpression) == nil ? nil : node
    }

    fileprivate static func parseEntities(_ entities: [[String: Any]], source: URL) throws -> MountedDMG {
        var mountPoints: [URL] = []
        var firstDevice: String?
        for entity in entities where entity["mount-point"] != nil {
            guard let path = entity["mount-point"] as? String, path.hasPrefix("/"),
                  let device = deviceNode(in: entity) else { throw DMGError.mountFailed("挂载点回执无效") }
            mountPoints.append(URL(fileURLWithPath: path, isDirectory: true))
            if firstDevice == nil { firstDevice = device }
        }
        guard !mountPoints.isEmpty, let fallbackDevice = firstDevice else {
            throw DMGError.mountFailed("映像没有可浏览的挂载卷")
        }
        // APFS 的挂载分区常在另一个合成磁盘上，卸载时仍需使用映像的物理设备。
        let partitionMaps = ["GUID_partition_scheme", "Apple_partition_scheme", "FDisk_partition_scheme"]
        let wholeDisks = entities.filter { deviceNode(in: $0, whole: true) != nil }
        let root = wholeDisks.first { partitionMaps.contains($0["content-hint"] as? String ?? "") }
            ?? wholeDisks.first
        return MountedDMG(source: source, deviceNode: root.flatMap { deviceNode(in: $0) } ?? fallbackDevice,
                          mountPoints: mountPoints)
    }
}

final class DMGMountRegistry: @unchecked Sendable {
    static let shared = DMGMountRegistry()

    fileprivate struct Registration {
        let root: URL
        let backend: DMGSession.Backend
        let mediaID: UInt64?
    }

    private let lock = NSLock()
    private struct Activity: Sendable {
        var closed = false
        var attaching: Set<UUID> = []
    }
    private let activity = OSAllocatedUnfairLock(initialState: Activity())
    private let externalInstallerMounts = OSAllocatedUnfairLock(initialState: Set<MountedDMG>())
    private var mounts: [MountedDMG: Registration] = [:]

    var count: Int { lock.withLock { mounts.count } }
    var isClosed: Bool { activity.withLock { $0.closed } }

    fileprivate func beginAttach(_ id: UUID) throws {
        let admitted = activity.withLock { !$0.closed && $0.attaching.insert(id).inserted }
        guard admitted else { throw ArchiveError.cancelled }
    }

    fileprivate func endAttach(_ id: UUID) { activity.withLock { _ = $0.attaching.remove(id) } }

    fileprivate func close() -> Bool {
        let attaching = activity.withLock { state in
            state.closed = true
            return state.attaching
        }
        attaching.forEach(TaskRegistry.cancel)
        guard lock.try() else { return true }
        defer { lock.unlock() }
        return !mounts.isEmpty || !attaching.isEmpty
    }
    fileprivate func markExternalInstallerOpened(_ mounted: MountedDMG) {
        externalInstallerMounts.withLock { _ = $0.insert(mounted) }
    }

    fileprivate func allowsForcedDetach(_ mounted: MountedDMG) -> Bool {
        externalInstallerMounts.withLock { !$0.contains(mounted) }
    }

    fileprivate func didDetach(_ mounted: MountedDMG) {
        externalInstallerMounts.withLock { _ = $0.remove(mounted) }
    }

    func contains(source: URL) -> Bool {
        lock.withLock { Self.contains(source: source, in: mounts) }
    }

    fileprivate static func contains(source: URL, in mounts: [MountedDMG: Registration]) -> Bool {
        let path = source.resolvingSymlinksInPath().path
        return mounts.keys.contains { $0.source.resolvingSymlinksInPath().path == path }
    }

    func withUnmountedSource(_ source: URL, _ body: () throws -> Void) rethrows -> Bool {
        let path = DMGSession.canonicalMountPath(source).path
        return try lock.withLock {
            guard !mounts.keys.contains(where: { DMGSession.canonicalMountPath($0.source).path == path }),
                  DMGSession.isSourceDetached(source) else { return false }
            try body()
            return true
        }
    }

    func readOnlyMountRoot(containing url: URL) -> URL? {
        lock.withLock {
            mounts.keys.lazy.flatMap(\.mountPoints).first { point in
                let root = DMGSession.canonicalMountPath(point)
                return DMGSession.ownsMountPoint(url, in: root) && DMGSession.isReadOnly(root) && DMGSession.isReadOnly(url)
            }
        }
    }

    // 挂载和卸载一起串行，避免退出清理漏掉已挂载但尚未登记的设备。
    fileprivate func withMounts<T>(_ body: (inout [MountedDMG: Registration]) throws -> T) rethrows -> T {
        try lock.withLock { try body(&mounts) }
    }

    fileprivate func drain(until deadline: Date, _ body: (inout [MountedDMG: Registration]) -> Void) {
        guard lock.lock(before: deadline) else { return }
        defer { lock.unlock() }
        body(&mounts)
    }
}

enum DMGSession {
    private static let hdiutil = "/usr/bin/hdiutil"
    private static let diskutil = "/usr/sbin/diskutil"
    typealias CommandRunner = ([String], Data) throws -> InstallerProcess.Result
    typealias ToolRunner = (String, [String], Data?) throws -> InstallerProcess.Result
    private typealias Mounts = [MountedDMG: DMGMountRegistry.Registration]

    fileprivate enum Backend { case diskutil, hdiutil }
    private struct RetryWithHdiutil: Error {}

    static let supportsDiskutilImage = detectDiskutilImage(
        macOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) { try runTool($0, $1, $2) }

    static func detectDiskutilImage(macOSMajorVersion: Int, run: ToolRunner) -> Bool {
        // macOS 15 可能列出新命令的选项，但旧版挂载行为仍走 hdiutil。
        guard macOSMajorVersion >= 26,
              let result = try? run(diskutil, ["image", "attach", "--help"], nil), result.status == 0 else {
            return false
        }
        // 旧版 diskutil 的未知子命令也可能打印帮助。确认我们使用的挂载选项确实存在。
        let help = String(decoding: result.stdout, as: UTF8.self) + result.message
        return help.contains("--mountPoint") && help.contains("--readOnly") && help.contains("--nobrowse")
    }

    static func probe(_ url: URL, preferDiskutil: Bool = false, jobID: UUID? = nil) throws -> DMGImageInfo {
        try probe(url.standardizedFileURL, preferDiskutil: preferDiskutil) {
            try runTool($0, $1, $2, jobID: jobID)
        }
    }

    private static func probe(_ source: URL, preferDiskutil: Bool, run: ToolRunner) throws -> DMGImageInfo {
        // hdiutil 不接受 --。绝对路径不会被解析成选项。
        if preferDiskutil,
           let result = try? run(diskutil, ["image", "info", "--plist", "--stdinpassphrase", source.path], Data()),
           result.status == 0,
           let info = try? DMGImageInfo.parseDiskutilInfo(result.stdout), !info.isEncrypted,
           hasOnlyStandardUDIFResources(source) {
            return info
        }
        let status = try run(hdiutil, ["isencrypted", "-plist", source.path], nil)
        guard status.status == 0, let encrypted = plist(status.stdout)?["encrypted"] as? Bool else {
            throw DMGError.invalidImage(status.message)
        }
        // 加密映像的格式和许可协议只能在提供密码后读取。
        if encrypted { return DMGImageInfo(isEncrypted: true, hasLicenseAgreement: false, format: nil) }
        return try imageInfo(source.path, password: nil) { try run(hdiutil, $0, $1) }
    }

    private static func hasOnlyStandardUDIFResources(_ source: URL) -> Bool {
        // diskutil 不报告 SLA。只对资源均已识别的单段 UDIF 省略 hdiutil 的许可检查。
        guard let file = try? FileHandle(forReadingFrom: source) else { return false }
        defer { try? file.close() }
        guard fgetxattr(file.fileDescriptor, "com.apple.ResourceFork", nil, 0, 0, 0) == -1, errno == ENOATTR,
              let end = try? file.seekToEnd(), end >= 512,
              (try? file.seek(toOffset: end - 512)) != nil,
              let footer = try? file.read(upToCount: 512), footer.count == 512,
              footer.starts(with: "koly".utf8) else { return false }
        let (version, segmentCount, resourceLength, xmlOffset, xmlLength) = footer.withUnsafeBytes { bytes in
            (UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
             UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 60, as: UInt32.self)),
             UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 48, as: UInt64.self)),
             UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 216, as: UInt64.self)),
             UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 224, as: UInt64.self)))
        }
        guard version == 4, segmentCount <= 1, resourceLength == 0,
              xmlOffset <= end - 512, xmlLength <= end - 512 - xmlOffset,
              xmlLength > 0, xmlLength <= 16 * 1024 * 1024,
              (try? file.seek(toOffset: xmlOffset)) != nil,
              let data = try? file.read(upToCount: Int(xmlLength)), data.count == Int(xmlLength),
              let resources = plist(data)?["resource-fork"] as? [String: Any], resources["blkx"] != nil else {
            return false
        }
        return resources.keys.allSatisfy { $0 == "blkx" || $0 == "plst" }
    }

    static func verify(_ url: URL, password: String?, jobID: UUID? = nil) throws {
        guard password?.utf8.contains(0) != true else { throw DMGError.invalidImage("密码包含无效字符") }
        let source = url.standardizedFileURL
        let info = try probe(source, preferDiskutil: false, jobID: jobID)
        let passphrase = try checkedPassword(password, for: info, source: source) {
            try runTool(hdiutil, $0, $1, jobID: jobID)
        }
        let result = try runTool(hdiutil, ["verify", "-nocache", "-stdinpass", source.path],
                                 passwordData(passphrase), jobID: jobID, timeout: 900)
        let message = result.message.lowercased()
        if message.contains("no checksum") || message.contains("not contain a checksum") {
            throw DMGError.noChecksum
        }
        guard result.status == 0 else { throw DMGError.invalidImage(result.message) }
    }

    private static func checkedPassword(_ password: String?, for info: DMGImageInfo, source: URL,
                                        run: CommandRunner) throws -> String? {
        if info.hasLicenseAgreement { throw DMGError.hasLicenseAgreement }
        guard info.isEncrypted else { return nil }
        guard let password, !password.isEmpty, !password.utf8.contains(0) else { throw ArchiveError.needsPassword }
        let unlocked = try imageInfo(source.path, password: password, run: run)
        if unlocked.hasLicenseAgreement { throw DMGError.hasLicenseAgreement }
        return password
    }

    static func withMounted<T>(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                               body: (MountedDMG) throws -> T) throws -> T {
        let mounted = try mount(url, password: password, jobID: jobID)
        defer { detach(mounted) }
        return try body(mounted)
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil) throws -> MountedDMG {
        let id = jobID ?? UUID()
        if jobID == nil { try TaskRegistry.claim(id) }
        defer { if jobID == nil { TaskRegistry.release(id) } }
        let registry = DMGMountRegistry.shared
        try registry.beginAttach(id)
        defer { registry.endAttach(id) }
        return try mount(url, password: password, jobID: id, preferDiskutil: supportsDiskutilImage,
                         run: { try runTool($0, $1, $2, jobID: id) }, cleanup: { try runTool($0, $1, $2, timeout: 5) })
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                      run: CommandRunner) throws -> MountedDMG {
        try mount(url, password: password, jobID: jobID, preferDiskutil: false,
                  run: { try runTool($0, $1, $2) }, legacy: run)
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                      preferDiskutil: Bool, run: ToolRunner, cleanup: ToolRunner? = nil) throws -> MountedDMG {
        try mount(url, password: password, jobID: jobID, preferDiskutil: preferDiskutil,
                  run: run, cleanup: cleanup) {
            try run(hdiutil, $0, $1)
        }
    }

    private static func mount(_ url: URL, password: String?, jobID: UUID?, preferDiskutil: Bool,
                              run: ToolRunner, cleanup: ToolRunner? = nil,
                              legacy: CommandRunner) throws -> MountedDMG {
        let registry = DMGMountRegistry.shared
        guard !registry.isClosed else { throw ArchiveError.cancelled }
        try TaskRegistry.checkCancellation(jobID)
        let source = url.standardizedFileURL
        func recover(_ tool: String, _ args: [String], _ input: Data?) throws -> InstallerProcess.Result {
            if let cleanup { return try cleanup(tool, args, input) }
            return try run(tool, args, input)
        }

        // diskutil info 自身也会临时连接设备，退出时同样要等它收尾。
        return try registry.withMounts { mounts in
            guard !registry.isClosed else { throw ArchiveError.cancelled }
            try TaskRegistry.checkCancellation(jobID)
            if DMGMountRegistry.contains(source: source, in: mounts) { throw DMGError.alreadyOpen }
            if attachedImages(run: run)?.contains(where: { sameSource(source, image: $0) }) == true {
                throw DMGError.mountedElsewhere
            }
            let info = try probe(source, preferDiskutil: preferDiskutil, run: run)
            let passphrase = try checkedPassword(password, for: info, source: source, run: legacy)

            // diskutil 会截断密码里的换行符，含换行的密码仍交给 hdiutil。
            if preferDiskutil, passphrase?.rangeOfCharacter(from: .newlines) == nil {
                do {
                    return try attach(source, jobID: jobID, backend: .diskutil, mounts: &mounts, run: recover) { point in
                        // diskutil 接受以 EOF 结束的密码。即使无密码也禁用交互提示。
                        try run(diskutil, ["image", "attach", "--plist", "--readOnly", "--nobrowse",
                                           "--mountPoint", point.path, "--stdinpassphrase", source.path],
                                passphrase.map { Data($0.utf8) } ?? Data())
                    }
                } catch is RetryWithHdiutil {
                    // 私有挂载点已经清理，可以安全地换后端。
                }
            }
            return try attach(source, jobID: jobID, backend: .hdiutil, mounts: &mounts, run: recover) { point in
                try legacy(["attach", "-nobrowse", "-readonly", "-noautoopen", "-noverify", "-plist",
                            "-mountroot", point.deletingLastPathComponent().path, "-stdinpass", source.path],
                           passwordData(passphrase))
            }
        }
    }

    private static func attach(_ source: URL, jobID: UUID?, backend: Backend, mounts: inout Mounts,
                               run: ToolRunner, command: (URL) throws -> InstallerProcess.Result) throws -> MountedDMG {
        let registry = DMGMountRegistry.shared
        guard !registry.isClosed else { throw ArchiveError.cancelled }
        try TaskRegistry.checkCancellation(jobID)
        let root = canonicalMountPath(FileManager.default.temporaryDirectory)
            .appendingPathComponent("rrzip-dmg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let point = diskutilMountPoint(in: root)
        let mounted: MountedDMG
        var safeToRetry = false
        do {
            let result = try command(point)
            guard result.status == 0 else {
                safeToRetry = true
                throw DMGError.mountFailed(result.message)
            }
            mounted = try MountedDMG.parseAttachOutput(result.stdout, source: source)
            guard mounted.mountPoints.allSatisfy({ ownsMountPoint($0, in: root) }) else {
                throw DMGError.mountedElsewhere
            }
        } catch DMGError.mountedElsewhere {
            _ = removeMountRoot(root, backend: backend)
            throw DMGError.mountedElsewhere
        } catch {
            // 回执被取消或损坏时，仅凭整组私有挂载点确认设备归属。
            let images = attachedImages(run: run)
            for image in images ?? [] {
                guard let entities = image["system-entities"] as? [[String: Any]],
                      let recovered = try? MountedDMG.parseEntities(entities, source: source) else { continue }
                if recovered.mountPoints.contains(where: { ownsMountPoint($0, in: root) }) {
                    guard recovered.mountPoints.allSatisfy({ ownsMountPoint($0, in: root) }) else {
                        throw DMGError.mountedElsewhere
                    }
                    mounts[recovered] = registration(root: root, backend: backend, mounted: recovered)
                    detachRegistered(recovered, from: &mounts, run: run)
                    guard mounts[recovered] == nil else { throw error }
                } else if Self.sameSource(source, image: image) {
                    _ = removeMountRoot(root, backend: backend)
                    throw DMGError.mountedElsewhere
                }
            }
            let removedRoot = removeMountRoot(root, backend: backend)
            guard !registry.isClosed else { throw ArchiveError.cancelled }
            try TaskRegistry.checkCancellation(jobID)
            if backend == .diskutil, safeToRetry, images != nil, removedRoot { throw RetryWithHdiutil() }
            throw error
        }
        mounts[mounted] = registration(root: root, backend: backend, mounted: mounted)
        guard mounted.mountPoints.allSatisfy(isReadOnly) else {
            detachRegistered(mounted, from: &mounts, run: run)
            throw DMGError.mountFailed("挂载卷不是只读卷")
        }
        if registry.isClosed || jobID.map(TaskRegistry.wasCancelled) == true {
            detachRegistered(mounted, from: &mounts, run: run)
            throw ArchiveError.cancelled
        }
        return mounted
    }

    private static func registration(root: URL, backend: Backend, mounted: MountedDMG) -> DMGMountRegistry.Registration {
        .init(root: root, backend: backend,
              mediaID: mediaRegistryID(mounted.deviceNode))
    }

    private static func mediaRegistryID(_ node: String) -> UInt64? {
        let name = String(node.dropFirst("/dev/".count))
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        guard media != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS ? id : nil
    }

    static func markExternalInstallerOpened(_ mounted: MountedDMG) {
        DMGMountRegistry.shared.markExternalInstallerOpened(mounted)
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true) {
        detach(mounted, force: force) { try runTool($0, $1, $2, timeout: 5) }
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true, run: CommandRunner) {
        withoutActuallyEscaping(run) { runner in
            DMGMountRegistry.shared.withMounts {
                detachRegistered(mounted, from: &$0, force: force, run: { try runTool($0, $1, $2) }, runLegacyDetach: runner)
            }
        }
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true, using run: ToolRunner) {
        DMGMountRegistry.shared.withMounts { detachRegistered(mounted, from: &$0, force: force, run: run) }
    }

    static func beginShutdown() -> Bool { DMGMountRegistry.shared.close() }

    static func detachAll() {
        let registry = DMGMountRegistry.shared
        _ = beginShutdown()
        let deadline = Date().addingTimeInterval(15)
        registry.drain(until: deadline) { mounts in
            for mount in Array(mounts.keys) {
                detachRegistered(mount, from: &mounts) { tool, args, input in
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else { throw ArchiveError.cancelled }
                    return try runTool(tool, args, input, timeout: min(5, remaining))
                }
            }
        }
    }

    private static func detachRegistered(_ mounted: MountedDMG, from mounts: inout Mounts, force: Bool = true,
                                         run: ToolRunner, runLegacyDetach: CommandRunner? = nil) {
        guard let mount = mounts[mounted] else { return }
        func isAttached() -> Bool? {
            if let id = mount.mediaID { return mediaRegistryID(mounted.deviceNode) == id }
            guard let images = attachedImages(run: run) else { return nil }
            return images.contains { image in
                guard let entities = image["system-entities"] as? [[String: Any]],
                      let current = try? MountedDMG.parseEntities(entities, source: mounted.source) else { return false }
                return current.deviceNode == mounted.deviceNode
                    && current.mountPoints.allSatisfy { ownsMountPoint($0, in: mount.root) }
            }
        }
        func eject(force: Bool) -> Bool {
            if let runLegacyDetach {
                return (try? runLegacyDetach(["detach"] + (force ? ["-force"] : []) + [mounted.deviceNode], Data()))?.status == 0
            }
            let useDiskutil = mount.backend == .diskutil
            let arguments = [useDiskutil ? "eject" : "detach"] + (force ? [useDiskutil ? "force" : "-force"] : [])
                + [mounted.deviceNode]
            return (try? run(useDiskutil ? diskutil : hdiutil, arguments, Data()))?.status == 0
        }
        guard let attached = isAttached() else { return }
        if attached, !eject(force: false), isAttached() != false {
            // 关窗和退出兜底都不能强制卸载交给系统安装程序的卷。
            guard force, DMGMountRegistry.shared.allowsForcedDetach(mounted),
                  isAttached() == true, eject(force: true) || isAttached() == false else { return }
        }
        mounts.removeValue(forKey: mounted)
        DMGMountRegistry.shared.didDetach(mounted)
        _ = removeMountRoot(mount.root, backend: mount.backend)
    }

    private static func diskutilMountPoint(in root: URL) -> URL {
        root.appendingPathComponent("volume", isDirectory: true)
    }

    private static func removeMountRoot(_ root: URL, backend: Backend) -> Bool {
        if backend == .diskutil {
            let point = diskutilMountPoint(in: root)
            // 失败时可能留下 .autodiskmounted。只有目录已回到临时卷时才能移除标记。
            if rmdir(point.path) != 0, errno == ENOTEMPTY {
                var parent = stat()
                var child = stat()
                if lstat(root.path, &parent) == 0, lstat(point.path, &child) == 0,
                   child.st_mode & S_IFMT == S_IFDIR, child.st_dev == parent.st_dev {
                    _ = unlink(point.appendingPathComponent(".autodiskmounted").path)
                    _ = rmdir(point.path)
                }
            }
        }
        return rmdir(root.path) == 0 || errno == ENOENT
    }

    private static func attachedImages(run: ToolRunner) -> [[String: Any]]? {
        guard let result = try? run(hdiutil, ["info", "-plist"], nil), result.status == 0,
              let images = plist(result.stdout)?["images"] as? [[String: Any]] else { return nil }
        return images
    }

    private static func sameSource(_ source: URL, image: [String: Any]) -> Bool {
        guard let path = image["image-path"] as? String else { return false }
        if canonicalMountPath(URL(fileURLWithPath: path)).path == canonicalMountPath(source).path { return true }
        var first = stat()
        var second = stat()
        return stat(source.path, &first) == 0 && stat(path, &second) == 0
            && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    fileprivate static func isSourceDetached(_ source: URL) -> Bool {
        guard let images = attachedImages(run: { try runTool($0, $1, $2, timeout: 5) }) else { return false }
        return images.allSatisfy { $0["image-path"] is String && !sameSource(source, image: $0) }
    }

    static func isReadOnly(_ point: URL) -> Bool {
        var fs = statfs()
        return statfs(point.path, &fs) == 0 && (fs.f_flags & UInt32(MNT_RDONLY)) != 0
    }

    fileprivate static func ownsMountPoint(_ point: URL, in root: URL) -> Bool {
        let point = canonicalMountPath(point)
        return point.path.hasPrefix(root.path + "/")
    }

    static func canonicalMountPath(_ url: URL) -> URL {
        // Foundation 在 macOS 上可能保留 /var 别名，diskutil 回执则使用 /private/var。
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    static func listEntries(in mountPoint: URL, jobID: UUID? = nil) throws -> [ArchiveEntry] {
        try checkReadCancellation(jobID)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isAliasFileKey,
                                         .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let root = mountPoint.resolvingSymlinksInPath()
        let rootPath = root.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let prefixLength = prefix.utf8.count
        var readError: Error?
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                         errorHandler: { _, error in
                                                             readError = error
                                                             return false
                                                         }) else {
            throw DMGError.mountFailed("无法读取挂载卷")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var packageDepth: Int?
        var entries: [ArchiveEntry] = []
        for case let file as URL in files {
            try checkReadCancellation(jobID)
            let name = file.lastPathComponent
            let values = try file.resourceValues(forKeys: keys)
            if let depth = packageDepth, files.level <= depth { packageDepth = nil }
            if packageDepth == nil, values.isDirectory == true,
               AppInstaller.isPackageDirectory(file) { packageDepth = files.level }
            let layout = files.level == 1 && name == ".background" && values.isDirectory == true
                && AppInstaller.inspectMountedDMG(at: root) != .plainFiles
            if (packageDepth == nil && name == ".DS_Store" && values.isRegularFile == true)
                || (files.level == 1 && (volumeMetadata.contains(name) || layout)) {
                if values.isDirectory == true { files.skipDescendants() }
                continue
            }
            let filePath = file.path
            let path = filePath.utf8.starts(with: prefix.utf8)
                ? String(decoding: filePath.utf8.dropFirst(prefixLength), as: UTF8.self)
                : file.pathComponents.suffix(files.level).joined(separator: "/")
            let isLink = values.isSymbolicLink == true
            let isAlias = !isLink && values.isRegularFile == true && values.isAliasFile == true
            let isDirectory = !isLink && values.isDirectory == true
            let target = isLink ? try FileManager.default.destinationOfSymbolicLink(atPath: filePath) : nil
            let kind: EntryKind? = isAlias ? .alias(target: aliasTarget(at: file)) : nil
            let modified = values.contentModificationDate
            let mode = isDirectory ? "d" : isLink ? "l" : values.isRegularFile == true ? "-" : "?"
            entries.append(ArchiveEntry(path: isDirectory ? path + "/" : path,
                                        size: isDirectory ? 0 : Int64(values.fileSize ?? 0),
                                        modified: modified.map { formatter.string(from: $0) } ?? "—",
                                        mode: mode,
                                        modifiedDate: modified, symlinkTarget: target, kind: kind))
        }
        if let readError { throw readError }
        try checkReadCancellation(jobID)
        entries.sort { $0.path < $1.path }
        try checkReadCancellation(jobID)
        return entries
    }

    private static func aliasTarget(at file: URL) -> String? {
        let maxBytes = 4 * 1024 * 1024
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maxBytes else { return nil }
        let resourceSize = getxattr(file.path, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW)
        guard resourceSize >= 0 ? resourceSize <= maxBytes : errno == ENOATTR else { return nil }
        guard let data = try? URL.bookmarkData(withContentsOf: file) else { return nil }
        var stale = false
        return try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                        relativeTo: nil, bookmarkDataIsStale: &stale).path
    }

    private static let volumeMetadata: Set<String> = [".fseventsd", ".Spotlight-V100", ".Trashes",
        ".DocumentRevisions-V100", ".TemporaryItems", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent"]

    // 安装卡片展示用的估算体积：不跟随软链，硬链接按文件条目计。
    static func directorySize(at directory: URL) throws -> Int64 {
        try checkReadCancellation(nil)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        var readError: Error?
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                                         errorHandler: { _, error in
                                                             readError = error
                                                             return false
                                                         }) else {
            throw DMGError.mountFailed("无法读取应用程序包")
        }
        var size: Int64 = 0
        for case let file as URL in files {
            try checkReadCancellation(nil)
            if file.lastPathComponent == ".DS_Store" {
                files.skipDescendants()
                continue
            }
            let values = try file.resourceValues(forKeys: keys)
            if values.isSymbolicLink != true, values.isRegularFile == true {
                size += min(max(0, Int64(values.fileSize ?? 0)), Int64.max - size)
            }
        }
        if let readError { throw readError }
        try checkReadCancellation(nil)
        return size
    }

    private static func checkReadCancellation(_ jobID: UUID?) throws {
        if Task.isCancelled { throw ArchiveError.cancelled }
        try TaskRegistry.checkCancellation(jobID)
    }

    private static func imageInfo(_ path: String, password: String?, run: CommandRunner) throws -> DMGImageInfo {
        let result = try run(["imageinfo", "-plist", "-stdinpass", path], passwordData(password))
        guard result.status == 0 else {
            let message = result.message.lowercased()
            if password != nil, ["authentication error", "incorrect password", "认证错误", "認證錯誤"]
                .contains(where: message.contains) {
                throw ArchiveError.needsPassword
            }
            throw DMGError.invalidImage(result.message)
        }
        return try DMGImageInfo.parseImageInfo(result.stdout)
    }

    private static func passwordData(_ password: String?) -> Data {
        password.map { Data(($0 + "\0").utf8) } ?? Data()
    }

    private static func runTool(_ executable: String, _ arguments: [String], _ input: Data?, jobID: UUID? = nil,
                                timeout: TimeInterval = 120) throws -> InstallerProcess.Result {
        try InstallerProcess.run(executable, arguments, stdin: input, jobID: jobID, timeout: timeout)
    }

    fileprivate static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

enum InstallerProcess {
    typealias Result = (stdout: Data, message: String, status: Int32)

    static func run(_ executable: String, _ arguments: [String], stdin: Data? = nil,
                    jobID: UUID? = nil, timeout: TimeInterval? = nil) throws -> Result {
        try TaskRegistry.checkCancellation(jobID)
        let fm = FileManager.default
        let errorFile = fm.temporaryDirectory.appendingPathComponent("rrzip-install-stderr-\(UUID().uuidString)")
        guard fm.createFile(atPath: errorFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ArchiveError.tool("无法创建安装日志临时文件")
        }
        defer { try? fm.removeItem(at: errorFile) }
        let stderr = try FileHandle(forWritingTo: errorFile)
        defer { try? stderr.close() }

        let input = stdin.map { _ in Pipe() }
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = input ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = stderr
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "DITTONORSRC")
        process.environment = environment
        try process.run()
        let timeoutTask = DispatchWorkItem {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        if let timeout { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutTask) }
        defer { timeoutTask.cancel() }
        if let jobID { TaskRegistry.begin(process, for: jobID) }
        defer { if let jobID { TaskRegistry.endProcess(process, for: jobID) } }

        if let input, let stdin {
            let writer = input.fileHandleForWriting
            // 外部工具可能在读完 stdin 前就退出。
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            if !stdin.isEmpty { try? writer.write(contentsOf: stdin) }
            try? writer.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try TaskRegistry.checkCancellation(jobID)
        if timeout != nil, process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL {
            throw ArchiveError.tool("磁盘映像工具执行超时")
        }
        let errorData = (try? Data(contentsOf: errorFile)) ?? Data()
        let message = String(decoding: errorData.isEmpty ? data : errorData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (data, message, process.terminationStatus)
    }
}
