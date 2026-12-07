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

    fileprivate static func parseEntities(_ entities: [[String: Any]], source: URL) throws -> MountedDMG {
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

final class DMGMountRegistry: @unchecked Sendable {
    static let shared = DMGMountRegistry()

    fileprivate struct Registration {
        let root: URL
        let backend: DMGSession.Backend
        let mediaID: UInt64?
    }

    private let lock = NSLock()
    private let closed = OSAllocatedUnfairLock(initialState: false)
    private let externalInstallerMounts = OSAllocatedUnfairLock(initialState: Set<MountedDMG>())
    private var mounts: [MountedDMG: Registration] = [:]

    var count: Int { lock.withLock { mounts.count } }
    var isClosed: Bool { closed.withLock { $0 } }

    fileprivate func close() { closed.withLock { $0 = true } }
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
        let path = source.resolvingSymlinksInPath().path
        return lock.withLock { mounts.keys.contains { $0.source.resolvingSymlinksInPath().path == path } }
    }

    func withUnmountedSource(_ source: URL, _ body: () throws -> Void) rethrows -> Bool {
        let path = source.resolvingSymlinksInPath().path
        return try lock.withLock {
            guard !mounts.keys.contains(where: { $0.source.resolvingSymlinksInPath().path == path }) else { return false }
            try body()
            return true
        }
    }

    // 挂载和卸载一起串行，避免退出清理漏掉已挂载但尚未登记的设备。
    fileprivate func withMounts<T>(_ body: (inout [MountedDMG: Registration]) throws -> T) rethrows -> T {
        try lock.withLock { try body(&mounts) }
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
        let registry = DMGMountRegistry.shared
        return try registry.withMounts { _ in
            guard !registry.isClosed else { throw ArchiveError.cancelled }
            return try probe(url.standardizedFileURL, preferDiskutil: supportsDiskutilImage, run: runTool)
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

    static func verify(_ url: URL, password: String?, jobID: UUID) throws {
        try TaskRegistry.checkCancellation(jobID)
        // hdiutil 以 NUL 结束密码，拒绝会被截断的输入。
        guard password?.utf8.contains(0) != true else { throw DMGError.invalidImage("密码包含无效字符") }
        let result = try InstallerProcess.run(hdiutil, ["verify", "-nocache", "-stdinpass", url.standardizedFileURL.path],
                                              stdin: passwordData(password), jobID: jobID)
        guard result.status == 0 else { throw DMGError.invalidImage(result.message) }
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil) throws -> MountedDMG {
        try mount(url, password: password, jobID: jobID, preferDiskutil: supportsDiskutilImage, run: runTool)
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                      run: CommandRunner) throws -> MountedDMG {
        try mount(url, password: password, jobID: jobID, preferDiskutil: false, run: runTool, legacy: run)
    }

    static func mount(_ url: URL, password: String? = nil, jobID: UUID? = nil,
                      preferDiskutil: Bool, run: ToolRunner) throws -> MountedDMG {
        try mount(url, password: password, jobID: jobID, preferDiskutil: preferDiskutil, run: run) {
            try run(hdiutil, $0, $1)
        }
    }

    private static func mount(_ url: URL, password: String?, jobID: UUID?, preferDiskutil: Bool,
                              run: ToolRunner, legacy: CommandRunner) throws -> MountedDMG {
        let registry = DMGMountRegistry.shared
        guard !registry.isClosed else { throw ArchiveError.cancelled }
        try TaskRegistry.checkCancellation(jobID)
        let source = url.standardizedFileURL

        // diskutil info 自身也会临时连接设备，退出时同样要等它收尾。
        return try registry.withMounts { mounts in
            guard !registry.isClosed else { throw ArchiveError.cancelled }
            try TaskRegistry.checkCancellation(jobID)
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
                    return try attach(source, jobID: jobID, backend: .diskutil, mounts: &mounts, run: run) { point in
                        // diskutil 接受以 EOF 结束的密码。即使无密码也禁用交互提示。
                        try run(diskutil, ["image", "attach", "--plist", "--readOnly", "--nobrowse",
                                           "--mountPoint", point.path, "--stdinpassphrase", source.path],
                                passphrase.map { Data($0.utf8) } ?? Data())
                    }
                } catch is RetryWithHdiutil {
                    // 私有挂载点已经清理，可以安全地换后端。
                }
            }
            return try attach(source, jobID: jobID, backend: .hdiutil, mounts: &mounts, run: run) { point in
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
        do {
            // 保留 attach 的完整回执再响应取消，否则可能无法找到要卸载的设备。
            let result = try command(point)
            guard result.status == 0 else { throw DMGError.mountFailed(result.message) }
            mounted = try MountedDMG.parseAttachOutput(result.stdout, source: source)
            // 某些系统会返回用户已打开的卷。只管理本次私有目录内的挂载（多分区时每个卷都要在）。
            guard mounted.mountPoints.allSatisfy({ ownsMountPoint($0, in: root) }),
                  backend == .hdiutil || canonicalMountPath(mounted.mountPoint).path == point.path else {
                throw DMGError.mountFailed("映像已在其他位置挂载")
            }
        } catch {
            // 回执不完整时仍要清理已经挂入本次私有目录的卷。
            if let entities = attachedImages(run: run)?.first(where: { hasMount(in: root, entities: $0) }),
               let recovered = try? MountedDMG.parseEntities(entities, source: source),
               ownsMountPoint(recovered.mountPoint, in: root) {
                mounts[recovered] = registration(root: root, backend: backend, mounted: recovered)
                detachRegistered(recovered, from: &mounts, run: run)
                guard mounts[recovered] == nil else { throw error }
            }
            let removedRoot = removeMountRoot(root, backend: backend)
            guard !registry.isClosed else { throw ArchiveError.cancelled }
            try TaskRegistry.checkCancellation(jobID)
            if case ArchiveError.cancelled = error { throw error }
            if backend == .diskutil, removedRoot { throw RetryWithHdiutil() }
            throw error
        }
        mounts[mounted] = registration(root: root, backend: backend, mounted: mounted)
        if registry.isClosed || jobID.map(TaskRegistry.wasCancelled) == true {
            detachRegistered(mounted, from: &mounts, run: run)
            throw ArchiveError.cancelled
        }
        return mounted
    }

    private static func registration(root: URL, backend: Backend, mounted: MountedDMG) -> DMGMountRegistry.Registration {
        .init(root: root, backend: backend,
              mediaID: backend == .diskutil ? mediaRegistryID(mounted.deviceNode) : nil)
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
        detach(mounted, force: force, using: runTool)
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true, run: CommandRunner) {
        withoutActuallyEscaping(run) { runner in
            DMGMountRegistry.shared.withMounts {
                detachRegistered(mounted, from: &$0, force: force, run: runTool, runLegacyDetach: runner)
            }
        }
    }

    static func detach(_ mounted: MountedDMG, force: Bool = true, using run: ToolRunner) {
        DMGMountRegistry.shared.withMounts { detachRegistered(mounted, from: &$0, force: force, run: run) }
    }

    static func detachAll() {
        let registry = DMGMountRegistry.shared
        // 先关闭准入，再等待进行中的 attach 和卸载归还操作锁。
        registry.close()
        registry.withMounts { mounts in
            for mount in Array(mounts.keys) { detachRegistered(mount, from: &mounts, run: runTool) }
        }
    }

    private static func detachRegistered(_ mounted: MountedDMG, from mounts: inout Mounts, force: Bool = true,
                                         run: ToolRunner, runLegacyDetach: CommandRunner? = nil) {
        guard let mount = mounts[mounted] else { return }
        func isAttached() -> Bool {
            // 用户可能已在系统里卸载，设备编号也可能已分给另一个映像。
            // 介质 ID 在单独卸载卷后仍有效，也能区分复用同一 BSD 编号的设备。
            if let id = mount.mediaID { return mediaRegistryID(mounted.deviceNode) == id }
            return attachedImages(run: run)?.contains(where: {
                hasMount(in: mount.root, entities: $0) && $0.contains { $0["dev-entry"] as? String == mounted.deviceNode }
            }) != false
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
        if isAttached(), !eject(force: false), isAttached() {
            // 关窗和退出兜底都不能强制卸载交给系统安装程序的卷。
            guard force, DMGMountRegistry.shared.allowsForcedDetach(mounted),
                  eject(force: true) || !isAttached() else { return }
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

    private static func attachedImages(run: ToolRunner) -> [[[String: Any]]]? {
        guard let result = try? run(hdiutil, ["info", "-plist"], nil), result.status == 0,
              let images = plist(result.stdout)?["images"] as? [[String: Any]] else { return nil }
        return images.compactMap { $0["system-entities"] as? [[String: Any]] }
    }

    private static func hasMount(in root: URL, entities: [[String: Any]]) -> Bool {
        entities.contains { entity in
            guard let path = entity["mount-point"] as? String, path.hasPrefix("/") else { return false }
            return ownsMountPoint(URL(fileURLWithPath: path, isDirectory: true), in: root)
        }
    }

    private static func ownsMountPoint(_ point: URL, in root: URL) -> Bool {
        let point = canonicalMountPath(point)
        return point.path != root.path && (try? ArchivePathGuard.validateContained(point, within: root)) != nil
    }

    private static func canonicalMountPath(_ url: URL) -> URL {
        // Foundation 在 macOS 上可能保留 /var 别名，diskutil 回执则使用 /private/var。
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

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
            // 与访达默认视图一致：所有以 . 开头的隐藏项都不进列表。
            // DMG 的 .background / .bg / .VolumeIcon.icns 和系统卷元数据都靠这条规则过滤，
            // 隐藏目录要直接跳过枚举，避免子文件泄漏出来。
            if name.hasPrefix(".") {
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

    private static func runTool(_ executable: String, _ arguments: [String], _ input: Data?) throws -> InstallerProcess.Result {
        try InstallerProcess.run(executable, arguments, stdin: input)
    }

    fileprivate static func plist(_ data: Data) -> [String: Any]? {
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
