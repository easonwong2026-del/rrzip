// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation

/// 一层归档的条目
struct ArchiveEntry: Identifiable, Hashable {
    /// 用路径做标识：刷新列表后选中状态不会丢
    var id: String { path }
    let path: String
    let size: Int64
    let modified: String
    let mode: String
    let modifiedDate: Date?
    let symlinkTarget: String?

    init(path: String, size: Int64, modified: String, mode: String,
         modifiedDate: Date? = nil, symlinkTarget: String? = nil) {
        self.path = path
        self.size = size
        self.modified = modified
        self.mode = mode
        self.modifiedDate = modifiedDate
        self.symlinkTarget = symlinkTarget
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

    var ext: String {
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

    var isDirectory: Bool { mode.utf8.first == 0x64 || path.utf8.last == 0x2F }
    var isSymlink: Bool { mode.utf8.first == 0x6C || symlinkTarget != nil }
    var isAppBundle: Bool { isDirectory && !isSymlink && ext == "app" }
    var isArchive: Bool { ArchiveKind.isArchive(ext: ext) }

    /// 行悬停提示：符号链接带上目标，避免只看到 `13 B` 的文档名。
    var helpText: String {
        guard let symlinkTarget else { return path }
        return "\(path) → \(symlinkTarget)"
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

    var errorDescription: String? {
        switch self {
        case .tool(let message): return message
        case .cancelled: return "已取消"
        case .unsupported(let ext): return "暂不支持 .\(ext) 格式"
        case .needsPassword: return "该压缩包已加密，需要密码"
        case .engineUnavailable: return "7-Zip 引擎不可用，请重新构建应用"
        case .excessiveExpansion: return "归档声明的解压体积与膨胀比异常，已中止解压"
        case .unsafePath(let path): return "检测到不安全的归档路径，已中止操作：\(path)"
        }
    }
}

/// 解析该归档所用的引擎
enum ArchiveEngine {
    case libarchive
    case sevenZip

    /// 这个引擎在当前环境里能不能用。扩展进程拿不到 7zz，
    /// 试它只会把真正的错误盖成 engineUnavailable
    var isAvailable: Bool {
        switch self {
        case .libarchive: return true
        case .sevenZip: return SevenZip.isAvailable
        }
    }
}
