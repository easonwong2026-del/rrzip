// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation

/// 归档路径与参数安全校验，防范 Zip Slip、目录穿越及选项/listfile 注入
enum ArchivePathGuard {
    static func validateRelative(_ path: String, allowEmpty: Bool = false) throws {
        if path.isEmpty {
            if allowEmpty { return }
            throw ArchiveError.unsafePath(path)
        }
        if isAbsolute(path) || hasListSeparator(path) {
            throw ArchiveError.unsafePath(path)
        }
        let segments = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        if segments.contains("..") {
            throw ArchiveError.unsafePath(path)
        }
    }

    private static func hasListSeparator(_ path: String) -> Bool {
        path.utf8.contains { $0 == 0 || $0 == 10 || $0 == 13 }
    }

    private static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") || path.hasPrefix("\\") ||
            (path.utf8.first.map { (65...90).contains($0) || (97...122).contains($0) } == true &&
             path.utf8.dropFirst().first == 58)
    }

    static func validateSymlink(_ target: String, at path: String) throws {
        try validateSymlinks([(path, target)])
    }

    static func validateSymlinks(_ links: [(path: String, target: String)], entryPaths: [String] = []) throws {
        guard !links.isEmpty else { return }
        for link in links {
            try validateRelative(link.path)
            guard !link.target.isEmpty, !isAbsolute(link.target), !hasListSeparator(link.target) else {
                throw ArchiveError.unsafePath("\(link.path) -> \(link.target)")
            }
        }

        // 两个引擎/格式对反斜杠的处理可能不同，两种路径解释都必须留在根目录内。
        try validateSymlinks(links, entryPaths: entryPaths, splitting: { $0 == "/" })
        if links.contains(where: { $0.path.contains("\\") || $0.target.contains("\\") }) ||
            entryPaths.contains(where: { $0.contains("\\") }) {
            try validateSymlinks(links, entryPaths: entryPaths, splitting: { $0 == "/" || $0 == "\\" })
        }
    }

    private static func validateSymlinks(
        _ links: [(path: String, target: String)], entryPaths: [String],
        splitting isSeparator: (Character) -> Bool
    ) throws {
        var targets: [String: [Substring]] = [:]
        for (path, target) in links {
            let key = path.split(whereSeparator: isSeparator).filter { $0 != "." }
                .joined(separator: "/").lowercased()
            let parts = target.split(whereSeparator: isSeparator)
            if let prior = targets.updateValue(parts, forKey: key), prior != parts {
                throw ArchiveError.unsafePath(path)
            }
        }
        // 归档可以包含指向目录的软链。其他归档条目不得借这些软链改变落点。
        for path in entryPaths + links.map(\.path) {
            var parent = ""
            for component in path.split(whereSeparator: isSeparator).filter({ $0 != "." }).dropLast() {
                if !parent.isEmpty { parent += "/" }
                parent += component.lowercased()
                if targets[parent] != nil { throw ArchiveError.unsafePath(path) }
            }
        }
        for (path, target) in links {
            var resolved = Array(path.split(whereSeparator: isSeparator).filter { $0 != "." }.dropLast())
            var pending = Array(target.split(whereSeparator: isSeparator).reversed())
            var hops = 0
            while let component = pending.popLast() {
                switch component {
                case ".": continue
                case "..":
                    guard resolved.popLast() != nil else { throw ArchiveError.unsafePath("\(path) -> \(target)") }
                default:
                    resolved.append(component)
                    let key = resolved.joined(separator: "/").lowercased()
                    if let nested = targets[key] {
                        hops += 1
                        guard hops <= 40 else { throw ArchiveError.unsafePath(path) }
                        resolved.removeLast()
                        pending.append(contentsOf: nested.reversed())
                    }
                }
            }
        }
    }

    static func validateContained(_ child: URL, within base: URL) throws {
        let basePath = base.standardizedFileURL.path
        let childPath = child.standardizedFileURL.path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard childPath == basePath || childPath.hasPrefix(prefix) else {
            throw ArchiveError.unsafePath(child.path)
        }
    }

    static func guardTarOperand(_ name: String) -> String {
        if name.hasPrefix("-") || name.hasPrefix("@") {
            return "./" + name
        }
        return name
    }

    static func writeListFile(_ items: [String]) throws -> URL {
        // 创建归档时会传绝对源路径，只检查 listfile 的分隔符。
        if let invalid = items.first(where: hasListSeparator) {
            throw ArchiveError.unsafePath(invalid)
        }
        let listURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rrzip-list-\(UUID().uuidString).txt")
        let body = items.joined(separator: "\n") + "\n"
        guard let data = body.data(using: .utf8) else {
            throw ArchiveError.tool("无法编码条目列表")
        }
        let created = FileManager.default.createFile(
            atPath: listURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw ArchiveError.tool("无法创建临时条目列表文件")
        }
        return listURL
    }
}
