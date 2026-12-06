// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Darwin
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
        let hasDotDot: Bool = path.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let n = buf.count
            var segStart = 0
            var i = 0
            while i < n {
                let b = buf[i]
                if b == 0x2F || b == 0x5C {
                    if i - segStart == 2 && buf[segStart] == 0x2E && buf[segStart + 1] == 0x2E {
                        return true
                    }
                    segStart = i + 1
                }
                i += 1
            }
            return i - segStart == 2 && buf[segStart] == 0x2E && buf[segStart + 1] == 0x2E
        } ?? {
            let utf8 = path.utf8
            var segStart = utf8.startIndex
            var idx = segStart
            while idx < utf8.endIndex {
                let b = utf8[idx]
                if b == 0x2F || b == 0x5C {
                    if isDotDot(utf8, from: segStart, to: idx) { return true }
                    idx = utf8.index(after: idx)
                    segStart = idx
                } else {
                    idx = utf8.index(after: idx)
                }
            }
            return isDotDot(utf8, from: segStart, to: idx)
        }()
        if hasDotDot {
            throw ArchiveError.unsafePath(path)
        }
    }

    private static func isDotDot(
        _ utf8: String.UTF8View, from start: String.UTF8View.Index, to end: String.UTF8View.Index
    ) -> Bool {
        guard start < end, utf8[start] == 0x2E else { return false }
        let second = utf8.index(after: start)
        guard second < end, utf8[second] == 0x2E else { return false }
        return utf8.index(after: second) == end
    }

    private static func hasListSeparator(_ path: String) -> Bool {
        path.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            let n = buf.count
            if memchr(base, 0, n) != nil || memchr(base, 10, n) != nil || memchr(base, 13, n) != nil {
                return true
            }
            return false
        } ?? path.utf8.contains { $0 == 0 || $0 == 10 || $0 == 13 }
    }

    private static func containsBackslash(_ path: String) -> Bool {
        path.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return memchr(base, 0x5C, buf.count) != nil
        } ?? path.utf8.contains(0x5C)
    }

    private static func isAbsolute(_ path: String) -> Bool {
        let utf8 = path.utf8
        guard let first = utf8.first else { return false }
        if first == 0x2F || first == 0x5C { return true }
        if (first >= 65 && first <= 90) || (first >= 97 && first <= 122) {
            let second = utf8.index(after: utf8.startIndex)
            return second < utf8.endIndex && utf8[second] == 58
        }
        return false
    }

    static func validateSymlink(_ target: String, at path: String) throws {
        try validateSymlinks([(path, target)])
    }

    static func validateSymlinks(_ links: [(path: String, target: String)], entryPaths: [String] = []) throws {
        guard !links.isEmpty else { return }
        var hasBackslash = false
        for link in links {
            try validateRelative(link.path)
            guard !link.target.isEmpty, !isAbsolute(link.target), !hasListSeparator(link.target) else {
                throw ArchiveError.unsafePath("\(link.path) -> \(link.target)")
            }
            if !hasBackslash, (containsBackslash(link.path) || containsBackslash(link.target)) {
                hasBackslash = true
            }
        }

        // 两个引擎/格式对反斜杠的处理可能不同，两种路径解释都必须留在根目录内。
        try validateSymlinks(links, entryPaths: entryPaths, splitBackslash: false)
        if !hasBackslash {
            for path in entryPaths {
                if containsBackslash(path) {
                    hasBackslash = true
                    break
                }
            }
        }
        if hasBackslash {
            try validateSymlinks(links, entryPaths: entryPaths, splitBackslash: true)
        }
    }

    /// 平铺整数索引分段前缀树节点：记录 `parent` 索引以支持 O(1) 向上回退（".."），
    /// 将前缀查重与软链多跳展开从 O(D²) 降至 O(D)（未命中分支在首段 O(1) 早退）。
    private struct SymlinkTrieNode {
        let parent: Int
        var children: [String: Int] = [:]
        var rawTarget: [String]?
        var lowerTarget: [String]?
    }

    @inline(__always)
    private static func lowercasedSegment(
        _ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int
    ) -> String {
        var hasUpper = false
        var i = start
        while i < end {
            let b = buf[i]
            if b >= 0x80 { return String(decoding: buf[start..<end], as: UTF8.self).lowercased() }
            if b >= 65 && b <= 90 { hasUpper = true }
            i += 1
        }
        if !hasUpper { return String(decoding: buf[start..<end], as: UTF8.self) }
        let len = end - start
        return String(unsafeUninitializedCapacity: len) { out in
            for k in 0..<len {
                let b = buf[start + k]
                out[k] = (b >= 65 && b <= 90) ? (b | 32) : b
            }
            return len
        }
    }

    @inline(__always)
    private static func withUTF8Buffer<R>(_ s: String, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        if let result = try s.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        let arr = Array(s.utf8)
        return try arr.withUnsafeBufferPointer(body)
    }

    private static func forEachPathSegment(
        in buf: UnsafeBufferPointer<UInt8>, splitBackslash: Bool, omitDot: Bool,
        _ body: (Int, Int) throws -> Bool
    ) rethrows {
        let n = buf.count
        var i = 0
        while i < n {
            while i < n {
                let b = buf[i]
                if b == 0x2F || (splitBackslash && b == 0x5C) { i += 1 } else { break }
            }
            guard i < n else { break }
            let segStart = i
            while i < n {
                let b = buf[i]
                if b == 0x2F || (splitBackslash && b == 0x5C) { break }
                i += 1
            }
            if omitDot, i - segStart == 1, buf[segStart] == 0x2E { continue }
            if try !body(segStart, i) { break }
        }
    }

    private static func validateSymlinks(
        _ links: [(path: String, target: String)], entryPaths: [String],
        splitBackslash: Bool
    ) throws {
        var nodes: [SymlinkTrieNode] = [SymlinkTrieNode(parent: -1)]
        nodes.reserveCapacity(links.count * 2 + 1)

        // 1. 构建软链路径的分段前缀树，同时记下每条软链的父目录节点索引（供阶段 3 直接 O(1) 起步）
        var linkParentNodes: [Int] = []
        linkParentNodes.reserveCapacity(links.count)
        var linkLowerTargets: [[String]] = []
        linkLowerTargets.reserveCapacity(links.count)

        for (path, target) in links {
            var cur = 0
            withUTF8Buffer(path) { buf in
                forEachPathSegment(in: buf, splitBackslash: splitBackslash, omitDot: true) { s, e in
                    let seg = lowercasedSegment(buf, start: s, end: e)
                    if let next = nodes[cur].children[seg] {
                        cur = next
                    } else {
                        let next = nodes.count
                        nodes.append(SymlinkTrieNode(parent: cur))
                        nodes[cur].children[seg] = next
                        cur = next
                    }
                    return true
                }
            }
            var rawParts: [String] = []
            var lowerParts: [String] = []
            withUTF8Buffer(target) { buf in
                forEachPathSegment(in: buf, splitBackslash: splitBackslash, omitDot: false) { s, e in
                    rawParts.append(String(decoding: buf[s..<e], as: UTF8.self))
                    lowerParts.append(lowercasedSegment(buf, start: s, end: e))
                    return true
                }
            }
            if let prior = nodes[cur].rawTarget {
                if prior != rawParts { throw ArchiveError.unsafePath(path) }
            } else {
                nodes[cur].rawTarget = rawParts
                nodes[cur].lowerTarget = lowerParts
            }
            linkParentNodes.append(nodes[cur].parent)
            linkLowerTargets.append(lowerParts)
        }

        // 2. 归档可以包含指向目录的软链。其他归档条目不得借这些软链改变落点。
        // 使用 1 段前瞻沿前缀树向下匹配：任一段不在树中立即早退，不拆分剩余路径。
        func checkNoParentIsSymlink(_ path: String) throws {
            var cur = 0
            var prevHadTarget = false
            try withUTF8Buffer(path) { buf in
                try forEachPathSegment(in: buf, splitBackslash: splitBackslash, omitDot: true) { s, e in
                    if prevHadTarget { throw ArchiveError.unsafePath(path) }
                    guard !nodes[cur].children.isEmpty else { return false }
                    let seg = lowercasedSegment(buf, start: s, end: e)
                    guard let next = nodes[cur].children[seg] else { return false }
                    cur = next
                    prevHadTarget = (nodes[cur].lowerTarget != nil)
                    return true
                }
            }
        }

        for path in entryPaths {
            try checkNoParentIsSymlink(path)
        }
        for (path, _) in links {
            try checkNoParentIsSymlink(path)
        }

        // 3. 沿前缀树 (curNode, offTrieDepth) 状态机展开软链目标（最多 40 跳）：
        // 无需重扫软链路径，无需路径栈拷贝，每步 O(1) 转移。
        var pending: [String] = []
        for idx in links.indices {
            let (path, target) = links[idx]
            let parentNode = linkParentNodes[idx]
            var curNode = parentNode >= 0 ? parentNode : 0
            var offTrieDepth = 0

            pending.removeAll(keepingCapacity: true)
            let parts = linkLowerTargets[idx]
            for i in stride(from: parts.count - 1, through: 0, by: -1) {
                pending.append(parts[i])
            }
            var hops = 0
            while let component = pending.popLast() {
                if component == "." { continue }
                if component == ".." {
                    if offTrieDepth > 0 {
                        offTrieDepth -= 1
                    } else if curNode > 0 {
                        curNode = nodes[curNode].parent
                    } else {
                        throw ArchiveError.unsafePath("\(path) -> \(target)")
                    }
                    continue
                }
                if offTrieDepth > 0 {
                    offTrieDepth += 1
                    continue
                }
                if let nextNode = nodes[curNode].children[component] {
                    if let nested = nodes[nextNode].lowerTarget {
                        hops += 1
                        guard hops <= 40 else { throw ArchiveError.unsafePath(path) }
                        for i in stride(from: nested.count - 1, through: 0, by: -1) {
                            pending.append(nested[i])
                        }
                    } else {
                        curNode = nextNode
                    }
                } else {
                    offTrieDepth = 1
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
