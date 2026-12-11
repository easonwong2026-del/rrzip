// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation

enum PackageKind: Hashable, Sendable {
    case app, installer, bundle
}

enum EntryKind: Hashable, Sendable {
    case regularFile, directory, package(PackageKind)
    case symlink(target: String?), alias(target: String?)
}

/// 一层归档的条目
struct ArchiveEntry: Identifiable, Hashable, Sendable {
    /// 用路径做标识：刷新列表后选中状态不会丢
    var id: String { path }
    let path: String
    let size: Int64
    let modified: String
    let mode: String
    let modifiedDate: Date?
    let kind: EntryKind

    init(path: String, size: Int64, modified: String, mode: String,
         modifiedDate: Date? = nil, symlinkTarget: String? = nil, kind: EntryKind? = nil) {
        self.path = path
        self.size = size
        self.modified = modified
        self.mode = mode
        self.modifiedDate = modifiedDate
        if let kind {
            self.kind = kind
        } else if mode.utf8.first == 0x6C || symlinkTarget != nil {
            self.kind = .symlink(target: symlinkTarget)
        } else if mode.utf8.first == 0x64 || path.utf8.last == 0x2F {
            switch Self.pathExtension(path) {
            case "app": self.kind = .package(.app)
            case "pkg", "mpkg": self.kind = .package(.installer)
            case "bundle", "framework", "prefpane": self.kind = .package(.bundle)
            default: self.kind = .directory
            }
        } else {
            self.kind = .regularFile
        }
    }

    var name: String {
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x2F { break }
            end = prev
        }
        if end == utf8.startIndex {
            return utf8.isEmpty ? path : "/"
        }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == 0x2F { break }
            start = prev
        }
        return String(path[start..<end])
    }

    var ext: String { Self.pathExtension(path) }

    private static func pathExtension(_ path: String) -> String {
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x2F { break }
            end = prev
        }
        guard end > utf8.startIndex else { return "" }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == 0x2F { break }
            start = prev
        }
        var firstNonDot = start
        while firstNonDot < end, utf8[firstNonDot] == 0x2E {
            firstNonDot = utf8.index(after: firstNonDot)
        }
        // 全是点（"." / ".." / "..."）：NSString.pathExtension 返回空
        guard firstNonDot < end else { return "" }
        // 对齐 NSString.pathExtension 的前导点规则：1–3 个前导点不参与分隔，
        // 4 个及以上允许最后一个前导点作分隔符（"....txt" -> "txt"）。
        let leadingDots = utf8.distance(from: start, to: firstNonDot)
        let lowerBound = leadingDots >= 4 ? utf8.index(before: firstNonDot) : firstNonDot
        var cursor = end
        while cursor > lowerBound {
            let prev = utf8.index(before: cursor)
            let byte = utf8[prev]
            // NSString.pathExtension 遇到 ASCII 空格即拒绝（"foo.txt copy" -> ""）
            if byte == 0x20 { return "" }
            if byte == 0x2E {
                let extStart = cursor
                guard extStart < end else { return "" }
                return Self.lowercasedASCIIFast(path, from: extStart, to: end)
            }
            cursor = prev
        }
        return ""
    }

    var isDirectory: Bool { kind == .directory || isPackage }
    var isPackage: Bool { if case .package = kind { return true }; return false }
    var isRegularFile: Bool { kind == .regularFile }
    var isSymlink: Bool { if case .symlink = kind { return true }; return false }
    var isAlias: Bool { if case .alias = kind { return true }; return false }
    var isLinkLike: Bool { isSymlink || isAlias }
    var isAppBundle: Bool { kind == .package(.app) }
    var isArchive: Bool { isRegularFile && ArchiveKind.isArchive(ext: ext) }

    var symlinkTarget: String? {
        if case let .symlink(target) = kind { return target }
        return nil
    }

    var linkTarget: String? {
        if case let .alias(target) = kind { return target }
        return symlinkTarget
    }

    /// 点目录下的条目也要从搜索和目录树中隐藏。
    static func isHiddenPath(_ path: String) -> Bool {
        var atStart = true
        for byte in path.utf8 {
            if atStart && byte == 0x2E { return true }
            atStart = byte == 0x2F
        }
        return false
    }

    var sizeColumnText: String { isRegularFile ? displaySize : "—" }
    var previewSizeText: String { isLinkLike ? sizeColumnText : kindDisplayName }

    var kindDisplayName: String {
        switch kind {
        case .regularFile: return displaySize
        case .directory: return "文件夹"
        case .package(.app): return "应用程序"
        case .package(.installer): return "安装包"
        case .package(.bundle): return "软件包"
        case .symlink: return "符号链接"
        case .alias: return "替身"
        }
    }

    var helpText: String {
        guard isLinkLike else { return path }
        if let linkTarget { return "\(path) → \(linkTarget)" }
        return "\(path) · \(kindDisplayName)"
    }

    private static func lowercasedASCIIFast(
        _ source: String, from start: String.UTF8View.Index, to end: String.UTF8View.Index
    ) -> String {
        let utf8 = source.utf8
        var hasUpper = false
        var idx = start
        while idx < end {
            let b = utf8[idx]
            if b >= 0x80 { return String(source[start..<end]).lowercased() }
            if b >= 65 && b <= 90 { hasUpper = true }
            idx = utf8.index(after: idx)
        }
        if !hasUpper { return String(source[start..<end]) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.distance(from: start, to: end))
        idx = start
        while idx < end {
            let b = utf8[idx]
            bytes.append((b >= 65 && b <= 90) ? (b | 32) : b)
            idx = utf8.index(after: idx)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    var displaySize: String { ByteFormatter.string(size) }
}

enum ArchiveKind {
    /// 可识别的后缀全部来自格式目录（含 jar / apk / cbz 这类别名）
    static let readable: Set<String> = {
        var set = Set(FormatCatalog.formats.flatMap(\.extensions))
        set.formUnion(FormatCatalog.compounds.flatMap(\.extensions))
        return set
    }()

    static let writable: Set<String> = ["zip", "7z", "tar", "tgz"]

    static func isArchive(ext: String) -> Bool { readable.contains(ext) }
}

enum ByteFormatter {
    static func string(_ bytes: Int64) -> String {
        if bytes < 0 { return "—" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024 && idx < units.count - 1 { value /= 1024; idx += 1 }
        return idx == 0 ? "\(bytes) B" : String(format: "%.1f %@", value, units[idx])
    }
}

enum ArchiveError: LocalizedError {
    case tool(String)
    case cancelled
    case unsupported(String)
    case needsPassword
    case engineUnavailable
    case unsafePath(String)
    case excessiveExpansion
    case extractionTypeConflict(String)

    var errorDescription: String? {
        switch self {
        case .tool(let message): return message
        case .cancelled: return "已取消"
        case .unsupported(let ext): return "暂不支持 .\(ext) 格式"
        case .needsPassword: return "该压缩包已加密，需要密码"
        case .engineUnavailable: return "7-Zip 引擎不可用，请重新构建应用"
        case .excessiveExpansion: return "归档声明的解压体积与膨胀比异常，已中止解压"
        case .unsafePath(let path): return "检测到不安全的归档路径，已中止操作：\(path)"
        case .extractionTypeConflict(let path): return "无法解压：目标已有不同类型的同名项目「\(path)」"
        }
    }
}

/// 解析该归档所用的引擎
enum ArchiveEngine {
    case indexedZIP
    case libarchive
    case sevenZip

    /// 这个引擎在当前环境里能不能用。扩展进程拿不到 7zz，
    /// 试它只会把真正的错误盖成 engineUnavailable
    var isAvailable: Bool {
        switch self {
        case .indexedZIP, .libarchive: return true
        case .sevenZip: return SevenZip.isAvailable
        }
    }
}
