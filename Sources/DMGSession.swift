// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Darwin
import Foundation
import IOKit
import os

enum DMGError: LocalizedError, Equatable {
    case hasLicenseAgreement
    case mountFailed(String)
    case invalidImage(String)

    var errorDescription: String? {
        switch self {
        case .hasLicenseAgreement: return "此映像包含软件许可协议，请使用系统磁盘映像挂载器打开"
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

    var mountPoint: URL { mountPoints[0] }

    init(source: URL, deviceNode: String, mountPoints: [URL]) {
        precondition(!mountPoints.isEmpty, "挂载卷列表不能为空")
        self.source = source
        self.deviceNode = deviceNode
        self.mountPoints = mountPoints
    }

    /// 把指定卷提到首位。设备与来源不变，注册表仍按同一个挂载对象登记与卸载。
    func mounting(_ point: URL) -> MountedDMG {
        guard mountPoints.first != point, mountPoints.contains(point) else { return self }
        return MountedDMG(source: source, deviceNode: deviceNode,
                          mountPoints: [point] + mountPoints.filter { $0 != point })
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

    static func parseEntities(_ entities: [[String: Any]], source: URL) throws -> MountedDMG {
        var mountPoints: [URL] = []
        var firstDevice: String?
        for entity in entities {
            guard let path = entity["mount-point"] as? String, path.hasPrefix("/"),
                  let device = deviceNode(in: entity) else {
                continue
            }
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

/// 旧 API 门面。状态在 `DMGMountCoordinator`，这里只转发，保证既有调用点与测试不变。
final class DMGMountRegistry: @unchecked Sendable {
    static let shared = DMGMountRegistry()

    var count: Int { DMGMountCoordinator.shared.mountedCount }
    var isClosed: Bool { DMGMountCoordinator.shared.isClosed }

    fileprivate func close() { DMGMountCoordinator.shared.beginShutdown() }
    fileprivate func markExternalInstallerOpened(_ mounted: MountedDMG) {
        DMGMountCoordinator.shared.markExternalInstallerOpened(mounted)
    }

    fileprivate func allowsForcedDetach(_ mounted: MountedDMG) -> Bool {
        DMGMountCoordinator.shared.allowsForcedDetach(mounted)
    }

    fileprivate func didDetach(_ mounted: MountedDMG) {}

    func contains(source: URL) -> Bool {
        DMGMountCoordinator.shared.contains(source: source)
    }

    func withUnmountedSource(_ source: URL, _ body: () throws -> Void) rethrows -> Bool {
        try DMGMountCoordinator.shared.withUnmountedSource(source, body)
    }
}

struct AttachedImage {
    let mounted: MountedDMG
    let root: URL
    let backend: DMGSession.Backend
    let mediaID: UInt64?
    let isEncrypted: Bool
}

enum DMGSession {
    static let hdiutil = "/usr/bin/hdiutil"
    static let diskutil = "/usr/sbin/diskutil"
    typealias CommandRunner = ([String], Data) throws -> InstallerProcess.Result
    typealias ToolRunner = (String, [String], Data?) throws -> InstallerProcess.Result

    enum Backend: String, Sendable { case diskutil, hdiutil }
    private struct RetryWithHdiutil: Error {}

    static let supportsDiskutilImage = detectDiskutilImage(
        macOSMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, run: runTool)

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

    static func probe(_ url: URL) throws -> DMGImageInfo {
        guard !DMGMountCoordinator.shared.isClosed else { throw ArchiveError.cancelled }
        return try probe(url.standardizedFileURL, preferDiskutil: supportsDiskutilImage, run: runTool)
    }

    static func probe(_ source: URL, preferDiskutil: Bool, run: ToolRunner) throws -> DMGImageInfo {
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

    /// 加密映像单独确认口令：imageinfo 能读出来就说明密码正确，失败统一 needsPassword。
    static func validatePassword(_ url: URL, password: String) throws {
        guard !password.isEmpty, !password.utf8.contains(0) else { throw ArchiveError.needsPassword }
        let result = try InstallerProcess.run(hdiutil, ["imageinfo", "-plist", "-stdinpass",
                                                        url.standardizedFileURL.path],
                                              stdin: passwordData(password))
        guard result.status == 0 else { throw ArchiveError.needsPassword }
    }

    static func verify(_ url: URL, password: String?, jobID: UUID) throws {
        try TaskRegistry.checkCancellation(jobID)
        // hdiutil 以 NUL 结束密码，拒绝会被截断的输入。
        guard password?.utf8.contains(0) != true else { throw DMGError.invalidImage("密码包含无效字符") }
        let result = try InstallerProcess.run(hdiutil, ["verify", "-nocache", "-stdinpass", url.standardizedFileURL.path],
                                              stdin: passwordData(password), jobID: jobID)
        guard result.status == 0 else {
            // 没有校验和的可读写镜像无法校验；imageinfo 能读时给出明确说明。
            let readable = (try? probe(url)) != nil
            let reason = readable ? "映像没有可校验的校验和，或内容已损坏" : "无法读取磁盘映像"
            throw DMGError.invalidImage("\(reason)：\(result.message)")
        }
    }

    // MARK: - 挂载（旧 API）

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil) throws -> MountedDMG {
        let lease = try DMGMountCoordinator.shared.acquire(url, password: password, jobID: jobID)
        DMGMountCoordinator.shared.retainLegacy(lease)
        return lease.mounted
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                      run: @escaping CommandRunner) throws -> MountedDMG {
        let lease = try DMGMountCoordinator.shared.acquire(url, password: password, jobID: jobID,
                                                          preferDiskutil: false, run: runTool, legacy: run)
        DMGMountCoordinator.shared.retainLegacy(lease)
        return lease.mounted
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                      preferDiskutil: Bool, run: @escaping ToolRunner) throws -> MountedDMG {
        let lease = try DMGMountCoordinator.shared.acquire(url, password: password, jobID: jobID,
                                                          preferDiskutil: preferDiskutil, run: run) {
            try run(hdiutil, $0, $1)
        }
        DMGMountCoordinator.shared.retainLegacy(lease)
        return lease.mounted
    }

    // MARK: - 挂载（协调器内部）

    static func makeMountRoot() throws -> URL {
        let root = canonicalMountPath(FileManager.default.temporaryDirectory)
            .appendingPathComponent("rrzip-dmg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    static func performAttach(source: URL, root: URL, password: String?, jobID: UUID?, internalJobID: UUID,
                              preferDiskutil: Bool, run: ToolRunner,
                              legacy: CommandRunner) throws -> AttachedImage {
        func checkCancellation() throws {
            try TaskRegistry.checkCancellation(jobID)
            try TaskRegistry.checkCancellation(internalJobID)
            if DMGMountCoordinator.shared.isClosed { throw ArchiveError.cancelled }
        }
        try checkCancellation()
        let info = try probe(source, preferDiskutil: preferDiskutil, run: run)
        let passphrase = info.isEncrypted ? password : nil
        if info.isEncrypted {
            guard let passphrase, !passphrase.isEmpty, !passphrase.utf8.contains(0) else {
                throw ArchiveError.needsPassword
            }
            let unlocked = try imageInfo(source.path, password: passphrase, run: legacy)
            if unlocked.hasLicenseAgreement { throw DMGError.hasLicenseAgreement }
        } else if info.hasLicenseAgreement {
            throw DMGError.hasLicenseAgreement
        }

        // diskutil 会截断密码里的换行符，含换行的密码仍交给 hdiutil。
        if preferDiskutil, passphrase?.rangeOfCharacter(from: .newlines) == nil {
            do {
                let mounted = try attach(source, root: root, jobID: jobID, internalJobID: internalJobID,
                                         backend: .diskutil, run: run) { point in
                    // diskutil 接受以 EOF 结束的密码。即使无密码也禁用交互提示。
                    try run(diskutil, ["image", "attach", "--plist", "--readOnly", "--nobrowse",
                                       "--mountPoint", point.path, "--stdinpassphrase", source.path],
                            passphrase.map { Data($0.utf8) } ?? Data())
                }
                return AttachedImage(mounted: mounted, root: root, backend: .diskutil,
                                     mediaID: mediaRegistryID(mounted.deviceNode), isEncrypted: info.isEncrypted)
            } catch is RetryWithHdiutil {
                // 私有挂载点已经清理，可以安全地换后端。
            }
        }
        // diskutil 回退时旧私有根已经清理，换一个全新的根再交给 hdiutil。
        let fallbackRoot = FileManager.default.fileExists(atPath: root.path) ? root : try makeMountRoot()
        let mounted = try attach(source, root: fallbackRoot, jobID: jobID, internalJobID: internalJobID,
                                 backend: .hdiutil, run: run) { point in
            try legacy(["attach", "-nobrowse", "-readonly", "-noautoopen", "-noverify", "-plist",
                        "-mountroot", point.deletingLastPathComponent().path, "-stdinpass", source.path],
                       passwordData(passphrase))
        }
        return AttachedImage(mounted: mounted, root: fallbackRoot, backend: .hdiutil,
                             mediaID: mediaRegistryID(mounted.deviceNode), isEncrypted: info.isEncrypted)
    }

    private static func attach(_ source: URL, root: URL, jobID: UUID?, internalJobID: UUID, backend: Backend,
                               run: ToolRunner, command: (URL) throws -> InstallerProcess.Result) throws -> MountedDMG {
        func checkCancellation() throws {
            try TaskRegistry.checkCancellation(jobID)
            try TaskRegistry.checkCancellation(internalJobID)
            if DMGMountCoordinator.shared.isClosed { throw ArchiveError.cancelled }
        }
        try checkCancellation()
        let point = diskutilMountPoint(in: root)
        do {
            // 保留 attach 的完整回执再响应取消，否则可能无法找到要卸载的设备。
            let result = try command(point)
            guard result.status == 0 else { throw DMGError.mountFailed(result.message) }
            let mounted = try MountedDMG.parseAttachOutput(result.stdout, source: source)
            // 某些系统会返回用户已打开的卷。只管理本次私有目录内的挂载（多分区时每个卷都要在）。
            guard mounted.mountPoints.allSatisfy({ ownsMountPoint($0, in: root) }),
                  backend == .hdiutil || canonicalMountPath(mounted.mountPoint).path == point.path else {
                throw DMGError.mountFailed("映像已在其他位置挂载，请先在访达中推出后再试")
            }
            try checkCancellation()
            return mounted
        } catch {
            // 回执不完整时仍要清理已经挂入本次私有目录的卷。
            if let entities = attachedImages(run: run)?.first(where: { hasMount(in: root, entities: $0) }),
               let recovered = try? MountedDMG.parseEntities(entities, source: source),
               ownsMountPoint(recovered.mountPoint, in: root) {
                _ = detachDevice(recovered.deviceNode, backend: backend, force: true, run: run, legacy: nil)
            }
            let removedRoot = removeMountRoot(root, backend: backend)
            if case ArchiveError.cancelled = error { throw error }
            if backend == .diskutil, removedRoot { throw RetryWithHdiutil() }
            throw error
        }
    }

    // MARK: - 卸载

    static func markExternalInstallerOpened(_ mounted: MountedDMG) {
        DMGMountCoordinator.shared.markExternalInstallerOpened(mounted)
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true) {
        DMGMountCoordinator.shared.releaseLegacy(mounted, force: force, legacy: nil)
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true, run: @escaping CommandRunner) {
        DMGMountCoordinator.shared.releaseLegacy(mounted, force: force, legacy: run)
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true, using run: @escaping ToolRunner) {
        DMGMountCoordinator.shared.releaseLegacy(mounted, force: force, legacy: nil, tool: run)
    }

    static func detachAll() {
        DMGMountCoordinator.shared.detachAll()
    }

    @discardableResult
    static func performDetach(_ record: DMGMountRecord, force: Bool, run: ToolRunner,
                              legacy: CommandRunner?) -> Bool {
        let detached = performDetach(record: record.root.path, deviceNode: record.mounted.deviceNode,
                                     backend: record.backend, mediaID: record.mediaID, force: force, run: run,
                                     legacy: legacy, allowForced: !record.externalInstallerOpened,
                                     mountPoints: record.mounted.mountPoints)
        if detached { record.ticket?.closeAndRemove() }
        return detached
    }

    @discardableResult
    static func performDetach(record rootPath: String, deviceNode: String, backend: Backend,
                              mediaID: UInt64?, force: Bool, run: ToolRunner,
                              legacy: CommandRunner? = nil, allowForced: Bool = true,
                              mountPoints: [URL] = []) -> Bool {
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        func isAttached() -> Bool {
            // 用户可能已在系统里卸载，设备编号也可能已分给另一个映像。
            // 介质 ID 在单独卸载卷后仍有效，也能区分复用同一 BSD 编号的设备。
            if let mediaID { return mediaRegistryID(deviceNode) == mediaID }
            guard let images = attachedImages(run: run) else { return false }
            return images.contains { entities in
                hasMount(in: root, entities: entities)
                    && entities.contains { $0["dev-entry"] as? String == deviceNode }
            }
        }
        func eject(force: Bool) -> Bool {
            detachDevice(deviceNode, backend: backend, force: force, run: run, legacy: legacy)
        }
        if isAttached(), !eject(force: false), isAttached() {
            // 关窗和退出兜底都不能强制卸载交给系统安装程序的卷。
            guard force, allowForced, eject(force: true) || !isAttached() else { return false }
        }
        _ = removeMountRoot(root, backend: backend)
        return true
    }

    private static func detachDevice(_ deviceNode: String, backend: Backend, force: Bool,
                                     run: ToolRunner, legacy: CommandRunner?) -> Bool {
        if let legacy {
            return (try? legacy(["detach"] + (force ? ["-force"] : []) + [deviceNode], Data()))?.status == 0
        }
        let useDiskutil = backend == .diskutil
        let arguments = [useDiskutil ? "eject" : "detach"] + (force ? [useDiskutil ? "force" : "-force"] : [])
            + [deviceNode]
        return (try? run(useDiskutil ? diskutil : hdiutil, arguments, Data()))?.status == 0
    }

    static func diskutilMountPoint(in root: URL) -> URL {
        root.appendingPathComponent("volume", isDirectory: true)
    }

    @discardableResult
    static func removeMountRoot(_ root: URL, backend: Backend) -> Bool {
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

    static func attachedImages(run: ToolRunner) -> [[[String: Any]]]? {
        guard let result = try? run(hdiutil, ["info", "-plist"], nil), result.status == 0,
              let images = plist(result.stdout)?["images"] as? [[String: Any]] else { return nil }
        return images.compactMap { $0["system-entities"] as? [[String: Any]] }
    }

    /// 指定设备此刻的挂载点；查询失败返回 nil（调用方必须保留票据，不能猜）。
    static func attachedEntities(forDevice deviceNode: String, run: ToolRunner) -> [URL]? {
        guard let result = try? run(hdiutil, ["info", "-plist"], nil), result.status == 0,
              let images = plist(result.stdout)?["images"] as? [[String: Any]] else { return nil }
        var points: [URL] = []
        for image in images {
            guard let entities = image["system-entities"] as? [[String: Any]],
                  entities.contains(where: { $0["dev-entry"] as? String == deviceNode }) else { continue }
            for entity in entities {
                guard let path = entity["mount-point"] as? String, path.hasPrefix("/") else { continue }
                points.append(URL(fileURLWithPath: path, isDirectory: true))
            }
        }
        return points
    }

    static func imageAttachedExternally(source: URL) -> Bool {
        guard let images = plistImages(run: runTool) else { return true }
        let key = canonicalMountPath(source).path
        return images.contains { image in
            guard let path = image["image-path"] as? String else { return false }
            return canonicalMountPath(URL(fileURLWithPath: path)).path == key
        }
    }

    private static func plistImages(run: ToolRunner) -> [[String: Any]]? {
        guard let result = try? run(hdiutil, ["info", "-plist"], nil), result.status == 0,
              let images = plist(result.stdout)?["images"] as? [[String: Any]] else { return nil }
        return images
    }

    static func hasMount(in root: URL, entities: [[String: Any]]) -> Bool {
        entities.contains { entity in
            guard let path = entity["mount-point"] as? String, path.hasPrefix("/") else { return false }
            return ownsMountPoint(URL(fileURLWithPath: path, isDirectory: true), in: root)
        }
    }

    private static func ownsMountPoint(_ point: URL, in root: URL) -> Bool {
        let point = canonicalMountPath(point)
        return point.path != root.path && (try? ArchivePathGuard.validateContained(point, within: root)) != nil
    }

    static func canonicalMountPath(_ url: URL) -> URL {
        // Foundation 在 macOS 上可能保留 /var 别名，diskutil 回执则使用 /private/var。
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    static func mediaRegistryID(_ node: String) -> UInt64? {
        let name = String(node.dropFirst("/dev/".count))
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        guard media != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS ? id : nil
    }

    // MARK: - 列表

    /// 卷根系统元数据：只有这些名字在卷根被剔除。用户目录里的同名项、真实 dotfile 全部保留。
    private static let rootMetadata: Set<String> = [
        ".fseventsd", ".Spotlight-V100", ".Trashes", ".DocumentRevisions-V100",
        ".TemporaryItems", ".VolumeIcon.icns", ".com.apple.timemachine.donotpresent"
    ]

    static func listEntries(in mountPoint: URL, jobID: UUID? = nil) throws -> [ArchiveEntry] {
        try checkReadCancellation(jobID)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
                                         .contentModificationDateKey]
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
        var entries: [ArchiveEntry] = []
        for case let file as URL in files {
            try checkReadCancellation(jobID)
            let name = file.lastPathComponent
            let values = try file.resourceValues(forKeys: keys)
            // 数据层只剔除不可恢复的卷噪声：卷根系统元数据与任意层的 .DS_Store。
            // 用户目录里的 .gitignore / .env / .github 必须保留，否则解压会静默丢文件。
            if name == ".DS_Store" { continue }
            if files.level == 1, rootMetadata.contains(name) {
                if values.isDirectory == true { files.skipDescendants() }
                continue
            }
            let filePath = file.path
            let path = filePath.utf8.starts(with: prefix.utf8)
                ? String(decoding: filePath.utf8.dropFirst(prefixLength), as: UTF8.self)
                : file.pathComponents.suffix(files.level).joined(separator: "/")
            let isLink = values.isSymbolicLink == true
            let isDirectory = !isLink && values.isDirectory == true
            let target = isLink ? try FileManager.default.destinationOfSymbolicLink(atPath: filePath) : nil
            let modified = values.contentModificationDate
            entries.append(ArchiveEntry(path: isDirectory ? path + "/" : path,
                                        size: isDirectory ? 0 : Int64(values.fileSize ?? 0),
                                        modified: modified.map { formatter.string(from: $0) } ?? "—",
                                        mode: isDirectory ? "d" : isLink ? "l" : "-",
                                        modifiedDate: modified, symlinkTarget: target))
        }
        if let readError { throw readError }
        try checkReadCancellation(jobID)
        entries.sort { $0.path < $1.path }
        try checkReadCancellation(jobID)
        return entries
    }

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
            if password != nil { throw ArchiveError.needsPassword }
            throw DMGError.invalidImage(result.message)
        }
        return try DMGImageInfo.parseImageInfo(result.stdout)
    }

    private static func passwordData(_ password: String?) -> Data {
        password.map { Data(($0 + "\0").utf8) } ?? Data()
    }

    static func runTool(_ executable: String, _ arguments: [String], _ input: Data?) throws -> InstallerProcess.Result {
        try InstallerProcess.run(executable, arguments, stdin: input)
    }

    static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

enum InstallerProcess {
    typealias Result = (stdout: Data, message: String, status: Int32)

    static func run(_ executable: String, _ arguments: [String], stdin: Data? = nil,
                    jobID: UUID? = nil) throws -> Result {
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
        let errorData = (try? Data(contentsOf: errorFile)) ?? Data()
        let message = String(decoding: errorData.isEmpty ? data : errorData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (data, message, process.terminationStatus)
    }
}
