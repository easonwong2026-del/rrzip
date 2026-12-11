// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Darwin
import Foundation

enum ContainerGate {
    static func canOpen(_ url: URL) -> Bool {
        ContainerOperations.isNativeDMG(url) || ArchiveService.canOpen(url)
    }
}

enum ContainerOperations {
    static func isNativeDMG(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "dmg" || FormatDetector.detect(url)?.format.id == "dmg"
    }

    static func volumeIDs(_ names: [String]) -> [String] {
        let reserved = Set(["con", "prn", "aux", "nul"] + (1...9).flatMap { ["com\($0)", "lpt\($0)"] })
        var used: Set<String> = []
        func fold(_ name: String) -> String {
            name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
        }
        return names.enumerated().map { index, name in
            let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
            let parts = name.precomposedStringWithCanonicalMapping.components(separatedBy: invalid)
            var base = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty || base == "." || base == ".." { base = "卷\(index + 1)" }
            if base.hasPrefix(".") || reserved.contains(fold(base.components(separatedBy: ".")[0])) {
                base = "_" + base
            }
            var id = base
            var suffix = 2
            while !used.insert(fold(id)).inserted {
                id = "\(base)-\(suffix)"
                suffix += 1
            }
            return id
        }
    }

    private static func prefixes(_ mounted: MountedDMG) throws -> [String] {
        guard mounted.mountPoints.count > 1 else { return [""] }
        let names = try mounted.mountPoints.map { try $0.resourceValues(forKeys: [.volumeNameKey]).volumeName ?? "" }
        return volumeIDs(names).map { $0 + "/" }
    }

    static func list(_ url: URL, password: String?, jobID: UUID? = nil) throws -> [ArchiveEntry] {
        guard isNativeDMG(url) else { return try ArchiveService.list(url, password: password, jobID: jobID) }
        return try DMGSession.withMounted(url, password: password, jobID: jobID) { mounted in
            try zip(mounted.mountPoints, prefixes(mounted)).flatMap { point, prefix in
                try DMGSession.listEntries(in: point, jobID: jobID).map {
                    ArchiveEntry(path: prefix + $0.path, size: $0.size, modified: $0.modified, mode: $0.mode,
                                 modifiedDate: $0.modifiedDate, kind: $0.kind)
                }
            }
        }
    }

    static func verify(_ url: URL, password: String? = nil, jobID: UUID? = nil) throws {
        if isNativeDMG(url) {
            try DMGSession.verify(url, password: password, jobID: jobID)
        } else {
            try ArchiveService.verify(url, password: password, jobID: jobID)
        }
    }

    static func extract(_ url: URL, entries: [String], to destination: URL, password: String?,
                        onConflict: ArchiveConflictPolicy = .overwrite, jobID: UUID? = nil,
                        onProgress: (@Sendable (Double) -> Void)? = nil,
                        validateSelection: Bool = false, stashItem: Bool = false) throws {
        guard isNativeDMG(url) else {
            try ArchiveService.extract(url, entries: entries, to: destination, password: password,
                                       onConflict: onConflict, jobID: jobID, onProgress: onProgress,
                                       validateSelection: validateSelection)
            return
        }
        try entries.forEach { try ArchivePathGuard.validateRelative($0) }
        try DMGSession.withMounted(url, password: password, jobID: jobID) { mounted in
            if stashItem, mounted.mountPoints.count > 1 {
                throw ArchiveError.tool("暂存项缺少卷信息，请从磁盘映像直接导出该项目")
            }
            let prefixes = try prefixes(mounted)
            var grouped: [String: [String]] = [:]
            for entry in entries {
                guard let prefix = prefixes.first(where: { entry.hasPrefix($0) }) else {
                    throw ArchiveError.tool("磁盘映像中未找到卷或条目「\(entry)」")
                }
                grouped[prefix, default: []].append(String(entry.dropFirst(prefix.count)))
            }

            let volumes = try zip(mounted.mountPoints, prefixes).compactMap { point, prefix -> (URL, String, [ArchiveEntry])? in
                guard entries.isEmpty || grouped[prefix] != nil else { return nil }
                let list = try DMGSession.listEntries(in: point, jobID: jobID)
                let paths = grouped[prefix] ?? []
                let available = Set(list.map(\.path))
                if let missing = paths.first(where: { !available.contains($0) && !available.contains($0 + "/") }) {
                    throw ArchiveError.tool("磁盘映像中未找到「\(prefix + missing)」")
                }
                let selected = DMGSession.selectEntries(list, matching: paths)
                try DMGSession.validateCopyEntries(selected, explicitlySelected: !entries.isEmpty)
                return (point, prefix, selected)
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            try ArchiveService.validateExpansion(entries: volumes.flatMap { $0.2 }, compressedSize: size)
            for (index, volume) in volumes.enumerated() {
                try TaskRegistry.checkCancellation(jobID)
                let (point, prefix, selected) = volume
                let target = prefix.isEmpty ? destination : destination.appendingPathComponent(prefix, isDirectory: true)
                if !prefix.isEmpty {
                    var info = stat()
                    if lstat(target.path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR {
                        if onConflict == .skip { continue }
                        throw ArchiveError.unsafePath(target.path)
                    }
                }
                try DMGSession.copySelectedEntries(selected, in: mounted.mounting(point), to: target,
                                                   onConflict: onConflict, jobID: jobID) {
                    onProgress?((Double(index) + $0) / Double(volumes.count))
                }
            }
        }
    }

    static func extractSingleFile(_ url: URL, entry: String, to staging: URL, password: String?,
                                  jobID: UUID? = nil) throws -> URL {
        try ArchivePathGuard.validateRelative(entry)
        try extract(url, entries: [entry], to: staging, password: password, jobID: jobID, validateSelection: true)
        let produced = staging.appendingPathComponent(entry)
        var info = stat()
        guard lstat(produced.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ArchiveError.unsafePath(entry)
        }
        try ArchivePathGuard.validateContained(produced.resolvingSymlinksInPath(), within: staging.resolvingSymlinksInPath())
        return produced
    }
}


/// 系统服务在归档旁解压，保留同名文件。
struct ServiceExtractPlan: Equatable, Sendable {
    let destination: URL
    let onConflict: ArchiveConflictPolicy
}

enum ServiceExtraction {
    static func plan(for archive: URL) -> ServiceExtractPlan {
        .init(destination: archive.deletingLastPathComponent(), onConflict: .skip)
    }

    @discardableResult
    static func extract(_ archive: URL, password: String? = nil, jobID: UUID? = nil) throws -> Int {
        let plan = plan(for: archive)
        return try FinderJobRunner.extract(.init(archive: archive, destination: plan.destination,
                                                 onConflict: plan.onConflict),
                                           password: password, intoNewFolder: false, jobID: jobID, onProgress: nil).skipped
    }
}
