// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  主程序统一容器操作层。
//
//  静态归档仍由 `ArchiveService`（ARCHIVE_CORE）处理；原生 DMG 在这里走
//  `DMGMountCoordinator` 的私有只读挂载租约。CLI、访达、批量、系统服务与
//  暂存区都通过这一层，避免各自判断引擎、各自挂载。
//
//  多卷契约（Codex R4 / 风险 6）：无选择参数时覆盖全部可浏览卷；单卷扁平；
//  多卷的 list / extract / thumb 共用同一稳定卷 ID 与单段安全输出前缀。
//

import Foundation

enum ContainerGate {
    /// 主程序视角「这个包本机能不能开」。原生 DMG 不依赖 7-Zip。
    static func canOpen(_ url: URL) -> Bool {
        if ContainerOperations.isNativeDMG(url) { return true }
        return ArchiveService.canOpen(url)
    }
}

/// 稳定卷标识。只依赖卷名与持久分区序，不依赖临时挂载路径末尾。
struct DMGVolumeIdentity: Equatable, Sendable {
    let id: String
    let mountPoint: URL
    let index: Int
}

enum DMGVolumeNaming {
    private static let reservedNames: Set<String> = {
        var names: Set<String> = ["con", "prn", "aux", "nul"]
        for number in 1...9 {
            names.insert("com\(number)")
            names.insert("lpt\(number)")
        }
        return names
    }()

    static func identify(_ mountPoints: [URL]) -> [DMGVolumeIdentity] {
        var used: Set<String> = []
        return mountPoints.enumerated().map { index, point in
            let base = sanitize(point.lastPathComponent, index: index)
            var candidate = base
            var suffix = 2
            while used.contains(candidate.lowercased()) {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
            used.insert(candidate.lowercased())
            return DMGVolumeIdentity(id: candidate, mountPoint: point, index: index)
        }
    }

    /// 单段、可重建、大小写折叠后仍唯一的输出前缀。
    static func sanitize(_ raw: String, index: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar.value < 0x20 || scalar == "/" || scalar == ":" || scalar == "\\" { continue }
            scalars.append(scalar)
        }
        var name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." { name = "卷\(index + 1)" }
        if name.hasPrefix(".") { name = "_" + name }
        if reservedNames.contains(name.lowercased()) { name = "_" + name }
        return name
    }
}

enum ContainerOperations {
    static func isNativeDMG(_ url: URL) -> Bool {
        FormatDetector.detect(url)?.format.id == "dmg"
    }

    // MARK: - 列表

    static func list(_ url: URL, password: String?, jobID: UUID? = nil) throws -> [ArchiveEntry] {
        guard isNativeDMG(url) else {
            return try ArchiveService.list(url, password: password, jobID: jobID)
        }
        let lease = try DMGMountCoordinator.shared.acquire(url, password: password, jobID: jobID)
        defer { lease.release() }
        let volumes = DMGVolumeNaming.identify(lease.mounted.mountPoints)
        if volumes.count == 1 {
            return try DMGSession.listEntries(in: volumes[0].mountPoint, jobID: jobID)
        }
        var combined: [ArchiveEntry] = []
        for volume in volumes {
            try TaskRegistry.checkCancellation(jobID)
            let entries = try DMGSession.listEntries(in: volume.mountPoint, jobID: jobID)
            combined.append(contentsOf: entries.map { entry in
                ArchiveEntry(path: "\(volume.id)/\(entry.path)", size: entry.size, modified: entry.modified,
                             mode: entry.mode, modifiedDate: entry.modifiedDate,
                             symlinkTarget: entry.symlinkTarget)
            })
        }
        return combined
    }

    // MARK: - 校验

    static func verify(_ url: URL, password: String? = nil, jobID: UUID? = nil) throws {
        guard isNativeDMG(url) else {
            try ArchiveService.verify(url, password: password, jobID: jobID)
            return
        }
        // 先用不连接设备的探测判定加密与许可协议，再走原生 hdiutil verify。
        let info = try DMGSession.probe(url)
        if info.hasLicenseAgreement { throw DMGError.hasLicenseAgreement }
        if info.isEncrypted {
            guard let password, !password.isEmpty else { throw ArchiveError.needsPassword }
            // 错密码与「没有校验和」是两回事，先单独确认口令。
            try DMGSession.validatePassword(url, password: password)
        }
        guard let jobID else {
            let scratch = UUID()
            try TaskRegistry.claim(scratch)
            defer { TaskRegistry.release(scratch) }
            try DMGSession.verify(url, password: password, jobID: scratch)
            return
        }
        try DMGSession.verify(url, password: password, jobID: jobID)
    }

    // MARK: - 解压

    /// 返回因同名而跳过的条目数。原生 DMG 在自己的挂载租约内完成全部预检与复制，
    /// 一次操作只 attach 一次；静态归档沿用原有的「先列后解」计数。
    @discardableResult
    static func extract(_ url: URL, entries: [String], to destination: URL,
                        password: String?,
                        onConflict: ArchiveConflictPolicy = .overwrite,
                        jobID: UUID? = nil,
                        preferredEngine: ArchiveEngine? = nil,
                        onProgress: (@Sendable (Double) -> Void)? = nil,
                        validateSelection: Bool = false) throws -> Int {
        guard isNativeDMG(url) else {
            var skipped = 0
            if onConflict == .skip {
                let listed = try ArchiveService.list(url, password: password, jobID: jobID)
                skipped = conflictCount(entries: listed, destination: destination)
            }
            try ArchiveService.extract(url, entries: entries, to: destination, password: password,
                                       onConflict: onConflict, jobID: jobID,
                                       preferredEngine: preferredEngine, onProgress: onProgress,
                                       validateSelection: validateSelection)
            return skipped
        }
        for entry in entries { try ArchivePathGuard.validateRelative(entry) }
        try TaskRegistry.checkCancellation(jobID)
        let lease = try DMGMountCoordinator.shared.acquire(url, password: password, jobID: jobID)
        defer { lease.release() }
        let volumes = DMGVolumeNaming.identify(lease.mounted.mountPoints)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        if volumes.count == 1 {
            let volume = volumes[0]
            let listed = try DMGSession.listEntries(in: volume.mountPoint, jobID: jobID)
            if validateSelection, !entries.isEmpty {
                let available = Set(listed.map(\.path))
                if let missing = entries.first(where: { !available.contains($0) }) {
                    throw ArchiveError.tool("镜像中未找到「\(missing)」")
                }
            }
            let mounted = lease.mounted.mounting(volume.mountPoint)
            let skipped = try DMGSession.copyEntries(listed, selecting: entries, in: mounted, to: destination,
                                                     onConflict: onConflict, jobID: jobID) { progress($0, onProgress) }
            return skipped
        }

        var skipped = 0
        if entries.isEmpty {
            for (index, volume) in volumes.enumerated() {
                try TaskRegistry.checkCancellation(jobID)
                let listed = try DMGSession.listEntries(in: volume.mountPoint, jobID: jobID)
                let target = destination.appendingPathComponent(volume.id, isDirectory: true)
                let mounted = lease.mounted.mounting(volume.mountPoint)
                skipped += try DMGSession.copyEntries(listed, selecting: [], in: mounted, to: target,
                                                      onConflict: onConflict, jobID: jobID) { value in
                    progress((Double(index) + value) / Double(volumes.count), onProgress)
                }
            }
            return skipped
        }

        // 显式选择：条目必须带卷 ID 前缀，未知卷或卷内不存在都明确报错。
        var grouped: [String: [String]] = [:]
        for entry in entries {
            let parts = entry.split(separator: "/", maxSplits: 1)
            guard parts.count == 2, let volume = volumes.first(where: { $0.id == String(parts[0]) }) else {
                throw ArchiveError.tool("未知卷或条目：\(entry)")
            }
            grouped[volume.id, default: []].append(String(parts[1]))
        }
        var completed = 0
        for volume in volumes {
            guard let paths = grouped[volume.id] else { continue }
            try TaskRegistry.checkCancellation(jobID)
            let listed = try DMGSession.listEntries(in: volume.mountPoint, jobID: jobID)
            let available = Set(listed.map(\.path))
            if let missing = paths.first(where: { !available.contains($0) }) {
                throw ArchiveError.tool("卷「\(volume.id)」中未找到「\(missing)」")
            }
            let target = destination.appendingPathComponent(volume.id, isDirectory: true)
            let mounted = lease.mounted.mounting(volume.mountPoint)
            skipped += try DMGSession.copyEntries(listed, selecting: paths, in: mounted, to: target,
                                                  onConflict: onConflict, jobID: jobID) { _ in
                progress(Double(completed + 1) / Double(grouped.count), onProgress)
            }
            completed += 1
        }
        return skipped
    }

    /// 目标目录里已存在多少个包内同名文件（只数文件，不数目录，且过滤越界路径）。
    private static func conflictCount(entries: [ArchiveEntry], destination: URL) -> Int {
        entries.filter { entry in
            guard !entry.isDirectory else { return false }
            guard (try? ArchivePathGuard.validateRelative(entry.path)) != nil else { return false }
            let target = destination.appendingPathComponent(entry.path)
            guard (try? ArchivePathGuard.validateContained(target, within: destination)) != nil else { return false }
            return FileManager.default.fileExists(atPath: target.path)
        }.count
    }

    /// 只取一个已校验的普通文件（`--thumb` 与预览用）。多卷时接受 `<卷 ID>/<路径>`。
    static func extractSingleFile(_ url: URL, entry: String, to staging: URL, password: String?,
                                  jobID: UUID? = nil) throws -> URL {
        try ArchivePathGuard.validateRelative(entry)
        try ArchivePathGuard.validateContained(staging.appendingPathComponent(entry), within: staging)
        try extract(url, entries: [entry], to: staging, password: password, onConflict: .overwrite,
                    jobID: jobID, validateSelection: true)
        // 多卷的条目本身就以「卷 ID/子路径」命名，产物路径与 entry 一致，无需再挂一次。
        let produced = staging.appendingPathComponent(entry)
        let resolved = produced.resolvingSymlinksInPath()
        try ArchivePathGuard.validateContained(resolved, within: staging.resolvingSymlinksInPath())
        guard (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ArchiveError.unsafePath(entry)
        }
        return resolved
    }

    /// 旧暂存项没有卷信息：多卷映像里无法判断该从哪一卷取，明确拒绝而不是静默选错卷。
    static func stashPathIsAmbiguous(_ url: URL, path: String, password: String?,
                                     jobID: UUID? = nil) throws -> Bool {
        guard isNativeDMG(url) else { return false }
        let lease = try DMGMountCoordinator.shared.acquire(url, password: password, jobID: jobID)
        defer { lease.release() }
        let volumes = DMGVolumeNaming.identify(lease.mounted.mountPoints)
        guard volumes.count > 1 else { return false }
        return !volumes.contains { path.hasPrefix($0.id + "/") }
    }

    private static func progress(_ value: Double, _ handler: (@Sendable (Double) -> Void)?) {
        handler?(min(max(value, 0), 1))
    }
}

// MARK: - 系统「服务」入口

/// 服务菜单（App.swift 的 `extractHereWithRrzip`）解压时的落点与冲突策略。
///
/// 与访达右键的「解压到此处」对齐：解到包所在目录，同名文件一律跳过。
/// 单独立一个类型不是为了好看：这条入口原先直接调 `ArchiveService.extract`，
/// 而那个方法的默认策略是 `.overwrite`，等于用户在访达里点「用 rrzip 解压到此处」
/// 就把同目录里同名文件静默换掉了。服务入口没有确认界面、没有进度、没有回滚，
/// 替用户做这个决定就是丢数据。
struct ServiceExtractPlan: Equatable, Sendable {
    let destination: URL
    let onConflict: ArchiveConflictPolicy
}

enum ServiceExtraction {

    /// 服务入口的固定语义：解到包旁边，已存在的同名文件不碰
    static func plan(for archive: URL) -> ServiceExtractPlan {
        ServiceExtractPlan(destination: archive.deletingLastPathComponent(),
                           onConflict: .skip)
    }

    /// 服务入口执行解压。`password` 目前恒为 nil（服务菜单收不到密码），
    /// 留参数是为了和容器操作层的签名对齐，不额外造分支。
    static func extract(_ archive: URL, password: String? = nil) throws {
        let plan = plan(for: archive)
        try ContainerOperations.extract(archive, entries: [], to: plan.destination,
                                        password: password, onConflict: plan.onConflict)
    }
}
