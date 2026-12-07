// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation

/// 侧栏目录树节点（只包含目录）
struct FolderNode: Identifiable, Hashable {
    var optionalChildren: [FolderNode]? { children.isEmpty ? nil : children }
    let path: String        // 包内完整前缀，根为空串
    let name: String
    var children: [FolderNode]
    var id: String { path }
}

/// 列表排序：点表头切换，目录永远在前，组内按这一列排
enum SortKey: String, CaseIterable, Identifiable {
    case name, size, modified
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: return "名称"
        case .size: return "大小"
        case .modified: return "修改时间"
        }
    }
}

@MainActor
final class ArchiveIndex {
    // MARK: - 派生数据缓存
    //
    // SwiftUI 每次求值 body 都会多次访问这些属性，10 万条目的包上原来的
    // O(n) 重算会把滚动和切目录拖垮。这里按 Frame 建一次索引，之后按前缀 O(1) 取。

    private struct FrameCache {
        let frameID: UUID
        let showHiddenFiles: Bool
        let entries: [ArchiveEntry]
        /// 父目录前缀 → 该层的直接子项（已排序，目录在前）
        let childIndex: [String: [ArchiveEntry]]
        let tree: [FolderNode]
    }

    private var frameCache: FrameCache?
    /// 列表结果缓存。键里带 frame / 前缀 / 排序 / 关键词，
    /// 任何一项变了就重算——无搜索时也走缓存，否则每次重绘都要重排。
    private var listCache: (key: String, result: [ArchiveEntry])?
    private var revealIndexCache: (key: String, index: Int?)?

    private func cachedFrame(_ frame: ArchiveModel.Frame, showHiddenFiles: Bool) -> FrameCache {
        if let cache = frameCache, cache.frameID == frame.id, cache.showHiddenFiles == showHiddenFiles { return cache }
        let entries = showHiddenFiles ? frame.entries : frame.entries.filter { !ArchiveEntry.isHiddenPath($0.path) }
        let index = Self.buildChildIndex(entries)
        let cache = FrameCache(
            frameID: frame.id,
            showHiddenFiles: showHiddenFiles,
            entries: entries,
            childIndex: index,
            tree: Self.buildTree(from: index)
        )
        frameCache = cache
        return cache
    }

    func invalidateOrder() { listCache = nil }
    func invalidateSelection() { revealIndexCache = nil }

    func entries(in frame: ArchiveModel.Frame, at prefix: String, showHiddenFiles: Bool) -> [ArchiveEntry] {
        cachedFrame(frame, showHiddenFiles: showHiddenFiles).childIndex[prefix] ?? []
    }

    func folderTree(in frame: ArchiveModel.Frame, showHiddenFiles: Bool) -> [FolderNode] {
        cachedFrame(frame, showHiddenFiles: showHiddenFiles).tree
    }

    func firstSelectedIndex(in frame: ArchiveModel.Frame, columns: Bool, entries: [ArchiveEntry],
                            selection: Set<ArchiveEntry.ID>) -> Int? {
        let key = columns ? "columns|\(frame.id)|\(frame.prefix)" : listCache?.key ?? ""
        if let cached = revealIndexCache, cached.key == key { return cached.index }
        let index = entries.firstIndex { selection.contains($0.id) }
        revealIndexCache = (key, index)
        return index
    }

    func displayEntries(for frame: ArchiveModel.Frame, searchText: String,
                        sortKey: SortKey, sortAscending: Bool, showHiddenFiles: Bool = true) -> [ArchiveEntry] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "\(frame.id)|\(frame.prefix)|\(sortKey.rawValue)|\(sortAscending)|\(showHiddenFiles)|\(keyword)"
        if let cached = listCache, cached.key == key { return cached.result }

        let base: [ArchiveEntry]
        if keyword.isEmpty {
            base = entries(in: frame, at: frame.prefix, showHiddenFiles: showHiddenFiles)
        } else {
            let searchable = showHiddenFiles ? frame.entries : cachedFrame(frame, showHiddenFiles: false).entries
            base = Self.filterEntries(searchable, matching: keyword)
        }
        let result = Self.sortEntries(base, by: sortKey, ascending: sortAscending)
        listCache = (key, result)
        return result
    }

    // MARK: - 搜索过滤（零缓存单次调用）

    /// 与 `entry.path.localizedCaseInsensitiveContains(keyword)` 等价的过滤实现。
    /// 契约：`keyword` 为空时直接原样透传 `entries`（调用方 `displayEntries` 已提前拦截空关键词，
    /// 因为 Foundation 对空关键词返回 false 即空数组），不做逐项 Foundation 比较。
    /// 非土耳其式 locale 下，对纯 ASCII 关键词和纯 ASCII 路径使用每调用现建的
    /// Boyer-Moore-Horspool 字节搜索，遇到任何非 ASCII 字节自动回退到 Foundation。
    nonisolated static func filterEntries(_ entries: [ArchiveEntry], matching keyword: String) -> [ArchiveEntry] {
        guard !keyword.isEmpty else { return entries }

        // 零缓存运行时探针：土耳其/阿塞拜疆/太鲁阁等 locale 下 "I"/"i" 的大小写折叠不对称，
        // 逐字节 ASCII 折叠会与 Foundation 不等价，此时整体回退 Foundation。
        let safeASCIILocale = "I".localizedCaseInsensitiveContains("i")
            && "i".localizedCaseInsensitiveContains("I")
        let needleBytes = Array(keyword.utf8)
        let needleIsASCII = safeASCIILocale && needleBytes.allSatisfy { $0 < 0x80 }

        guard needleIsASCII else {
            return entries.filter { $0.path.localizedCaseInsensitiveContains(keyword) }
        }

        let m = needleBytes.count
        var lowerNeedle = [UInt8](repeating: 0, count: m)
        for i in 0..<m {
            let b = needleBytes[i]
            lowerNeedle[i] = (b >= 65 && b <= 90) ? (b | 32) : b
        }
        // Boyer-Moore-Horspool 坏字符跳跃表（128 项 ASCII 表，局部构建、调用结束即释放）
        var shift = [Int](repeating: m, count: 128)
        if m > 1 {
            for i in 0..<(m - 1) {
                let c = Int(lowerNeedle[i])
                shift[c] = m - 1 - i
            }
        }
        let lastByte = lowerNeedle[m - 1]

        var result: [ArchiveEntry] = []
        for entry in entries {
            let matched: Bool = entry.path.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                let n = buf.count
                // 扫描高比特位：若有任意非 ASCII 字节（>= 0x80），交由 Foundation 处理连字/全角等语义
                var highBit: UInt8 = 0
                for i in 0..<n { highBit |= buf[i] }
                if (highBit & 0x80) != 0 {
                    return entry.path.localizedCaseInsensitiveContains(keyword)
                }
                guard n >= m else { return false }
                var pos = 0
                let limit = n - m
                while pos <= limit {
                    let rawTail = buf[pos + m - 1]
                    let tail = (rawTail >= 65 && rawTail <= 90) ? (rawTail | 32) : rawTail
                    if tail == lastByte {
                        var j = m - 2
                        while j >= 0 {
                            let rb = buf[pos + j]
                            let lb = (rb >= 65 && rb <= 90) ? (rb | 32) : rb
                            if lb != lowerNeedle[j] { break }
                            j -= 1
                        }
                        if j < 0 { return true }
                    }
                    pos += shift[Int(tail)]
                }
                return false
            } ?? entry.path.localizedCaseInsensitiveContains(keyword)
            if matched { result.append(entry) }
        }
        return result
    }

    // MARK: - 排序（Schwartzian 键提取 + ASCII 自然序快路径）

    /// 当前 locale 是否确认不含 ASCII 字母二合字母（digraph contraction）与大小写反转，
    /// 从而保证纯可打印 ASCII 字符在主权重上的自然序快路径与 `localizedStandardCompare` 完全等价。
    ///
    /// 仅靠 languageCode 白名单不足以判断：`en_US_POSIX` 的 languageCode 仍是 `en` 但大小写排序反转，
    /// `AppleCollationOrder`（如 `cs`）可在 en/zh 区域另设二合字母顺序。因此这里叠加三层零缓存判定：
    /// 标识符/POSIX 排除、`AppleCollationOrder` 安全集合、以及每次调用现做的两条 Foundation 探针。
    nonisolated private static func allowsASCIINaturalFastPath() -> Bool {
        if Locale.current.identifier.uppercased().contains("POSIX") { return false }
        if Locale.current.collation.identifier == "posix" { return false }
        if let order = UserDefaults.standard.string(forKey: "AppleCollationOrder"), !order.isEmpty {
            switch order {
            case "standard", "en", "zh", "ja", "ko", "pinyin", "stroke":
                break
            default:
                return false
            }
        }
        guard let code = Locale.current.language.languageCode?.identifier else { return false }
        switch code {
        case "en", "zh", "ja", "ko":
            break
        default:
            return false
        }
        // 轻量探针：直接以 Foundation 实测确认无大小写反转、无二合字母收缩
        guard "a".localizedStandardCompare("B") == .orderedAscending else { return false }
        guard "ch".localizedStandardCompare("ci") == .orderedAscending else { return false }
        return true
    }

    nonisolated private static func isPrintableASCII(_ s: String) -> Bool {
        s.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            for i in 0..<buf.count {
                let b = buf[i]
                if b < 0x20 || b > 0x7E { return false }
            }
            return true
        } ?? s.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7E }
    }

    /// 与 `a.localizedStandardCompare(b)` 严格等价的纯可打印 ASCII 快路径：
    /// 仅在相同前缀后遇到「不同无符号数值的连续数字段」或「不同小写字母的 ASCII 字母」时直接判定；
    /// 任何标点差异、大小写平局、前导零平局或长度差异全部返回 nil 回退到 Foundation。
    nonisolated private static func fastCompareASCII(_ a: String, _ b: String) -> ComparisonResult? {
        let result: ComparisonResult?? = a.utf8.withContiguousStorageIfAvailable { ab -> ComparisonResult? in
            let inner: ComparisonResult?? = b.utf8.withContiguousStorageIfAvailable { bb -> ComparisonResult? in
                let ac = ab.count
                let bc = bb.count
                var i = 0
                while i < ac && i < bc {
                    let ca = ab[i]
                    let cb = bb[i]
                    let aDigit = ca >= 48 && ca <= 57
                    let bDigit = cb >= 48 && cb <= 57
                    if aDigit && bDigit {
                        var ja = i
                        var jb = i
                        while ja < ac && ab[ja] == 48 { ja += 1 }
                        while jb < bc && bb[jb] == 48 { jb += 1 }
                        let sigA = ja
                        let sigB = jb
                        while ja < ac && ab[ja] >= 48 && ab[ja] <= 57 { ja += 1 }
                        while jb < bc && bb[jb] >= 48 && bb[jb] <= 57 { jb += 1 }
                        let lenA = ja - sigA
                        let lenB = jb - sigB
                        // Foundation 的 localizedStandardCompare 数字段只在 64 位有效数字内做数值比较，
                        // 65 位起退回逐字符比较。超过即回退，避免与 Foundation 结果反转并破坏严格弱序。
                        if lenA > 64 || lenB > 64 { return nil }
                        if lenA != lenB {
                            return lenA < lenB ? .orderedAscending : .orderedDescending
                        }
                        var k = 0
                        while k < lenA {
                            let da = ab[sigA + k]
                            let db = bb[sigB + k]
                            if da != db {
                                return da < db ? .orderedAscending : .orderedDescending
                            }
                            k += 1
                        }
                        if ja != jb { return nil }
                        i = ja
                        continue
                    }
                    if ca == cb {
                        i += 1
                        continue
                    }
                    let la = (ca >= 65 && ca <= 90) ? (ca | 32) : ca
                    let lb = (cb >= 65 && cb <= 90) ? (cb | 32) : cb
                    if la >= 97 && la <= 122 && lb >= 97 && lb <= 122 && la != lb {
                        return la < lb ? .orderedAscending : .orderedDescending
                    }
                    return nil
                }
                return ac == bc ? .orderedSame : nil
            }
            return inner ?? nil
        }
        return result ?? nil
    }

    nonisolated private static func compareNames(
        _ a: String, _ aASCII: Bool,
        _ b: String, _ bASCII: Bool,
        fastLocale: Bool
    ) -> ComparisonResult {
        if fastLocale && aASCII && bASCII, let fast = fastCompareASCII(a, b) {
            return fast
        }
        return a.localizedStandardCompare(b)
    }

    /// 预提取 name + ASCII 标志后排序，避免 O(N log N) 次重复拆路径与 ICU 调用。
    nonisolated private static func sortByName(_ entries: [ArchiveEntry], ascending: Bool = true) -> [ArchiveEntry] {
        guard entries.count > 1 else { return entries }
        let fastLocale = allowsASCIINaturalFastPath()
        var keyed: [(name: String, ascii: Bool, idx: Int)] = []
        keyed.reserveCapacity(entries.count)
        for i in entries.indices {
            let name = entries[i].name
            keyed.append((name, fastLocale ? isPrintableASCII(name) : false, i))
        }
        keyed.sort { lhs, rhs in
            if ascending {
                return compareNames(lhs.name, lhs.ascii, rhs.name, rhs.ascii, fastLocale: fastLocale) == .orderedAscending
            } else {
                return compareNames(rhs.name, rhs.ascii, lhs.name, lhs.ascii, fastLocale: fastLocale) == .orderedAscending
            }
        }
        var out: [ArchiveEntry] = []
        out.reserveCapacity(entries.count)
        for item in keyed { out.append(entries[item.idx]) }
        return out
    }

    /// 目录永远在前（跟访达一致），组内按当前列排
    nonisolated static func sortEntries(_ list: [ArchiveEntry], by sortKey: SortKey, ascending: Bool) -> [ArchiveEntry] {
        var dirs: [ArchiveEntry] = []
        var files: [ArchiveEntry] = []
        for entry in list {
            if entry.isDirectory { dirs.append(entry) } else { files.append(entry) }
        }
        let sortedDirs = sortByName(dirs, ascending: true)
        let sortedFiles: [ArchiveEntry]
        switch sortKey {
        case .name:
            sortedFiles = sortByName(files, ascending: ascending)
        case .size, .modified:
            if files.count <= 1 {
                sortedFiles = files
            } else {
                let fastLocale = allowsASCIINaturalFastPath()
                sortedFiles = files.sorted { a, b in
                    switch sortKey {
                    case .size:
                        if a.size != b.size { return ascending ? a.size < b.size : a.size > b.size }
                    case .modified:
                        switch (a.modifiedDate, b.modifiedDate) {
                        case (let left?, let right?) where left != right:
                            return ascending ? left < right : left > right
                        case (_?, nil): return true
                        case (nil, _?): return false
                        default: break
                        }
                    case .name:
                        break
                    }
                    let an = a.name
                    let bn = b.name
                    return compareNames(an, fastLocale ? isPrintableASCII(an) : false,
                                        bn, fastLocale ? isPrintableASCII(bn) : false,
                                        fastLocale: fastLocale) == .orderedAscending
                }
            }
        }
        return sortedDirs + sortedFiles
    }

    nonisolated private static func lastSlashIndex<C: BidirectionalCollection>(
        in utf8: C, before end: C.Index
    ) -> C.Index? where C.Element == UInt8 {
        var idx = end
        while idx > utf8.startIndex {
            let prev = utf8.index(before: idx)
            if utf8[prev] == 0x2F { return prev }
            idx = prev
        }
        return nil
    }

    private struct DirBucket {
        let path: String
        var dirEntry: ArchiveEntry?
        var subdirIDs: [Int] = []
        var files: [ArchiveEntry] = []
    }

    /// 一次遍历建立「父前缀 → 子项」索引；显式目录和路径里隐含的目录都会补齐。
    /// 使用平铺整数 ID 目录桶 + 零拷贝 Substring 父前缀查找，消除逐文件父路径字符串分配与二次哈希。
    nonisolated static func buildChildIndex(_ entries: [ArchiveEntry]) -> [String: [ArchiveEntry]] {
        var buckets: [DirBucket] = [DirBucket(path: "", dirEntry: nil)]
        var idByPrefix: [Substring: Int] = [""[...]: 0]

        func ensureDirectory(_ slice: Substring, modified: String, modifiedDate: Date?) -> Int {
            if let existing = idByPrefix[slice] { return existing }
            let utf8 = slice.utf8
            let trimmedEnd = utf8.index(before: utf8.endIndex)
            let parentID: Int
            if let slash = lastSlashIndex(in: utf8, before: trimmedEnd) {
                let parentEnd = utf8.index(after: slash)
                parentID = ensureDirectory(slice[slice.startIndex..<parentEnd],
                                           modified: modified, modifiedDate: modifiedDate)
            } else {
                parentID = 0
            }
            let dirPath = String(slice)
            let id = buckets.count
            let entry = ArchiveEntry(path: dirPath, size: 0, modified: modified, mode: "drwxr-xr-x",
                                     modifiedDate: modifiedDate)
            buckets.append(DirBucket(path: dirPath, dirEntry: entry))
            idByPrefix[dirPath[...]] = id
            buckets[parentID].subdirIDs.append(id)
            return id
        }

        for entry in entries {
            if entry.isDirectory {
                let dirPath = entry.path.utf8.last == 0x2F ? entry.path : entry.path + "/"
                guard !dirPath.isEmpty else { continue }
                let id = ensureDirectory(dirPath[...], modified: entry.modified, modifiedDate: entry.modifiedDate)
                buckets[id].dirEntry = ArchiveEntry(
                    path: buckets[id].path, size: 0, modified: entry.modified, mode: entry.mode,
                    modifiedDate: entry.modifiedDate, kind: entry.kind
                )
            } else {
                let utf8 = entry.path.utf8
                if let slash = lastSlashIndex(in: utf8, before: utf8.endIndex) {
                    let parentEnd = utf8.index(after: slash)
                    let parentSlice = entry.path[entry.path.startIndex..<parentEnd]
                    let parentID = ensureDirectory(parentSlice, modified: entry.modified, modifiedDate: entry.modifiedDate)
                    buckets[parentID].files.append(entry)
                } else {
                    buckets[0].files.append(entry)
                }
            }
        }

        var index: [String: [ArchiveEntry]] = [:]
        index.reserveCapacity(buckets.count)
        for bucket in buckets {
            if bucket.subdirIDs.isEmpty && bucket.files.isEmpty { continue }
            var subdirs: [ArchiveEntry] = []
            subdirs.reserveCapacity(bucket.subdirIDs.count)
            for id in bucket.subdirIDs {
                if let dirEntry = buckets[id].dirEntry { subdirs.append(dirEntry) }
            }
            let sortedDirs = sortByName(subdirs, ascending: true)
            let sortedFiles = sortByName(bucket.files, ascending: true)
            if sortedDirs.isEmpty {
                index[bucket.path] = sortedFiles
            } else if sortedFiles.isEmpty {
                index[bucket.path] = sortedDirs
            } else {
                var combined = sortedDirs
                combined.append(contentsOf: sortedFiles)
                index[bucket.path] = combined
            }
        }
        return index
    }

    /// 由子项索引反推目录树。
    /// 若输入索引各层目录已去重且严格按自然序排列（`buildChildIndex` 的输出天然满足），
    /// 直接 O(D) 构树，跳过冗余 Set 哈希与 O(D log D) 重排。
    nonisolated static func buildTree(from index: [String: [ArchiveEntry]]) -> [FolderNode] {
        let fastLocale = allowsASCIINaturalFastPath()
        var childrenByParent: [String: [String]] = [:]
        childrenByParent.reserveCapacity(index.count)

        for (parent, items) in index {
            var names: [String] = []
            var alreadyStrictlySorted = true
            var prevName: String?
            var prevASCII = false

            for item in items {
                guard item.isDirectory else { continue }
                let name = item.name
                let ascii = fastLocale ? isPrintableASCII(name) : false
                if let prev = prevName, alreadyStrictlySorted {
                    if compareNames(prev, prevASCII, name, ascii, fastLocale: fastLocale) != .orderedAscending {
                        alreadyStrictlySorted = false
                    }
                }
                prevName = name
                prevASCII = ascii
                names.append(name)
            }
            guard !names.isEmpty else { continue }
            if !alreadyStrictlySorted {
                let unique = Array(Set(names))
                var keyed = unique.map { (name: $0, ascii: fastLocale ? isPrintableASCII($0) : false) }
                keyed.sort {
                    compareNames($0.name, $0.ascii, $1.name, $1.ascii, fastLocale: fastLocale) == .orderedAscending
                }
                names = keyed.map(\.name)
            }
            childrenByParent[parent] = names
        }

        func build(_ prefix: String) -> [FolderNode] {
            guard let names = childrenByParent[prefix] else { return [] }
            return names.map { name in
                let path = prefix + name + "/"
                return FolderNode(path: path, name: name, children: build(path))
            }
        }
        return build("")
    }

    /// 前缀是否可安全走逐字节快路径：纯 ASCII 且为空或以 `/` 结尾。
    /// 非 ASCII 前缀（NFC/NFD 目录，如 `caf\u{00E9}/` 与 `cafe\u{0301}/`）必须回退
    /// `String.hasPrefix`，否则规范等价的目录会在字形簇中间被切开而漏匹配。
    nonisolated private static func isByteSafePrefix(_ prefix: String) -> Bool {
        guard prefix.utf8.allSatisfy({ $0 < 0x80 }) else { return false }
        return prefix.isEmpty || prefix.utf8.last == 0x2F
    }

    /// 统计某前缀下直接子项数量（不构造 ArchiveEntry、不排序），供 `pushFolder` 状态栏计数使用。
    nonisolated static func childCount(of prefix: String, in entries: [ArchiveEntry]) -> Int {
        var seenDirs = Set<Substring>()
        var seenFiles = Set<Substring>()

        if Self.isByteSafePrefix(prefix) {
            let prefixBytes = Array(prefix.utf8)
            let prefixLen = prefixBytes.count
            for entry in entries {
                let path = entry.path
                let utf8 = path.utf8
                guard utf8.count > prefixLen else { continue }
                var idx = utf8.startIndex
                var matched = true
                for b in prefixBytes {
                    if utf8[idx] != b { matched = false; break }
                    idx = utf8.index(after: idx)
                }
                guard matched else { continue }
                let restStart = idx
                var slashIdx: String.UTF8View.Index?
                var scan = restStart
                while scan < utf8.endIndex {
                    if utf8[scan] == 0x2F { slashIdx = scan; break }
                    scan = utf8.index(after: scan)
                }
                if let slash = slashIdx {
                    seenDirs.insert(path[restStart..<slash])
                } else {
                    seenFiles.insert(path[restStart..<utf8.endIndex])
                }
            }
        } else {
            for entry in entries {
                let path = entry.path
                guard path.hasPrefix(prefix) else { continue }
                let restStart = path.index(path.startIndex, offsetBy: prefix.count)
                guard restStart < path.endIndex else { continue }
                let rest = path[restStart...]
                if let slash = rest.firstIndex(of: "/") {
                    seenDirs.insert(path[restStart..<slash])
                } else {
                    seenFiles.insert(rest)
                }
            }
        }
        return seenDirs.count + seenFiles.count
    }

    /// 把扁平路径折叠成一层目录视图
    nonisolated static func children(of prefix: String, in entries: [ArchiveEntry]) -> [ArchiveEntry] {
        var seenDirs = Set<Substring>()
        var seenFiles = Set<Substring>()
        var dirs: [ArchiveEntry] = []
        var files: [ArchiveEntry] = []

        if Self.isByteSafePrefix(prefix) {
            let prefixBytes = Array(prefix.utf8)
            let prefixLen = prefixBytes.count
            for entry in entries {
                let path = entry.path
                let utf8 = path.utf8
                guard utf8.count > prefixLen else { continue }
                var idx = utf8.startIndex
                var matched = true
                for b in prefixBytes {
                    if utf8[idx] != b { matched = false; break }
                    idx = utf8.index(after: idx)
                }
                guard matched else { continue }
                let restStart = idx
                var slashIdx: String.UTF8View.Index?
                var scan = restStart
                while scan < utf8.endIndex {
                    if utf8[scan] == 0x2F { slashIdx = scan; break }
                    scan = utf8.index(after: scan)
                }
                if let slash = slashIdx {
                    let dirSlice = path[restStart..<slash]
                    if seenDirs.insert(dirSlice).inserted {
                        let dirPath = String(path[path.startIndex...slash])
                        dirs.append(ArchiveEntry(path: dirPath, size: 0, modified: entry.modified,
                                                 mode: "drwxr-xr-x"))
                    }
                } else {
                    let fileSlice = path[restStart..<utf8.endIndex]
                    if seenFiles.insert(fileSlice).inserted {
                        // 无尾 `/` 的显式目录（7zz / tar 常见）仍按目录归位
                        if entry.isDirectory { dirs.append(entry) } else { files.append(entry) }
                    }
                }
            }
        } else {
            for entry in entries {
                let path = entry.path
                guard path.hasPrefix(prefix) else { continue }
                let restStart = path.index(path.startIndex, offsetBy: prefix.count)
                guard restStart < path.endIndex else { continue }
                let rest = path[restStart...]
                if let slash = rest.firstIndex(of: "/") {
                    let dirSlice = path[restStart..<slash]
                    if seenDirs.insert(dirSlice).inserted {
                        let dirPath = String(path[path.startIndex...slash])
                        dirs.append(ArchiveEntry(path: dirPath, size: 0, modified: entry.modified,
                                                 mode: "drwxr-xr-x"))
                    }
                } else if seenFiles.insert(rest).inserted {
                    if entry.isDirectory { dirs.append(entry) } else { files.append(entry) }
                }
            }
        }
        return sortByName(dirs, ascending: true) + sortByName(files, ascending: true)
    }

}

extension ArchiveModel {
    var visibleEntries: [ArchiveEntry] {
        guard let frame = current else { return [] }
        return entries(at: frame.prefix)
    }

    var folderTree: [FolderNode] {
        guard let frame = current else { return [] }
        return archiveIndex.folderTree(in: frame, showHiddenFiles: showHiddenFiles)
    }

    func entries(at prefix: String) -> [ArchiveEntry] {
        guard let frame = current else { return [] }
        return archiveIndex.entries(in: frame, at: prefix, showHiddenFiles: showHiddenFiles)
    }

    var displayEntries: [ArchiveEntry] {
        guard let frame = current else { return [] }
        return archiveIndex.displayEntries(for: frame, searchText: searchText,
                                           sortKey: sortKey, sortAscending: sortAscending, showHiddenFiles: showHiddenFiles)
    }

    func sortEntries(_ entries: [ArchiveEntry]) -> [ArchiveEntry] {
        ArchiveIndex.sortEntries(entries, by: sortKey, ascending: sortAscending)
    }

    var firstSelectedIndex: Int? {
        guard !selection.isEmpty, let frame = current else { return nil }
        return archiveIndex.firstSelectedIndex(in: frame, columns: isShowingColumns,
                                               entries: selectionOrder, selection: selection)
    }

    nonisolated static func buildChildIndex(_ entries: [ArchiveEntry]) -> [String: [ArchiveEntry]] {
        ArchiveIndex.buildChildIndex(entries)
    }

    nonisolated static func buildTree(from index: [String: [ArchiveEntry]]) -> [FolderNode] {
        ArchiveIndex.buildTree(from: index)
    }

    nonisolated static func children(of prefix: String, in entries: [ArchiveEntry]) -> [ArchiveEntry] {
        ArchiveIndex.children(of: prefix, in: entries)
    }

    func toggleSort(_ key: SortKey) {
        if sortKey == key {
            sortAscending.toggle()
        } else {
            sortKey = key
            sortAscending = true
        }
    }

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 归档格式的展示名
    var archiveFormatName: String {
        guard let frame = current else { return "" }
        if let detection = frame.detection { return detection.displayName }
        let ext = frame.archive.pathExtension.uppercased()
        return ext.isEmpty ? "未知格式" : ext + " 归档"
    }

    /// 识别方式，显示在详情面板（内容识别 = 后缀不可靠）
    var detectionSourceText: String {
        guard let detection = current?.detection else { return "" }
        return detection.source == .magic ? "按内容识别" : "按后缀识别"
    }

    /// 全包条目数
    var totalEntryCount: Int { current?.entries.count ?? 0 }

    /// 归档本身的修改时间
    var archiveModifiedText: String {
        guard let frame = current, let date = frame.archiveModified else { return "—" }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy 年 M 月 d 日 HH:mm"
        return formatter.string(from: date)
    }

    /// 当前归档的大小，显示在状态栏
    var archiveSizeText: String {
        guard let frame = current, let size = frame.archiveSize else { return "" }
        return ByteFormatter.string(size)
    }

}
