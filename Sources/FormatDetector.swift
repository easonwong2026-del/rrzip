// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//
//  FormatDetector.swift
//  rrzip
//
//  按后缀 + 魔数识别归档格式。
//  识别策略参考 MacPacker 的 ArchiveTypeDetector（GPL-3.0），
//  实现为本项目自行编写，见 NOTICE。
//

import Foundation

/// 识别结果
struct FormatDetection: Hashable {
    enum Source: String {
        case fileExtension
        case magic
    }

    let format: ArchiveFormatSpec
    /// 命中复合后缀时非空，例如 tar.gz
    let compound: CompoundSpec?
    /// 命中的分卷方案
    let split: SplitSpec?
    let source: Source

    /// 详情面板上显示的名字
    var displayName: String {
        if let compound { return compound.name }
        if split != nil { return format.name + "（分卷）" }
        return format.name
    }
}

/// 打开前的统一判定：识别格式 → 判断本机能不能开。
/// 所有入口（⌘O、拖放、访达打开、命令行）都必须走这里，不允许再按后缀前置拦截。
enum OpenGate {
    enum Decision: Equatable {
        case open(FormatDetection)
        case unrecognized
        case unsupported(FormatDetection)
    }

    static func decide(_ url: URL) -> Decision {
        guard let detection = FormatDetector.detect(url) else { return .unrecognized }
        return detection.format.isOpenable ? .open(detection) : .unsupported(detection)
    }
}

enum FormatDetector {
    /// 这些格式交给系统 bsdtar（libarchive）更快更稳；其余走内置 7-Zip
    static let libarchiveFormats: Set<String> = [
        "zip", "zipx", "7zip", "tar", "gzip", "bzip2", "xz", "lzma",
        "cpio", "xar", "pkg", "iso", "rar", "lha", "ar", "rpm", "cab", "z"
    ]

    // MARK: - 静态格式目录索引（由编译期常量 FormatCatalog 构造，非运行时结果缓存）

    private static let formatByID: [String: ArchiveFormatSpec] = {
        var map: [String: ArchiveFormatSpec] = [:]
        map.reserveCapacity(FormatCatalog.formats.count)
        for spec in FormatCatalog.formats where map[spec.id] == nil {
            map[spec.id] = spec
        }
        return map
    }()

    private static let formatByExtension: [String: ArchiveFormatSpec] = {
        var map: [String: ArchiveFormatSpec] = [:]
        for spec in FormatCatalog.formats {
            for ext in spec.extensions {
                let key = ext.lowercased()
                if map[key] == nil { map[key] = spec }
            }
        }
        return map
    }()

    private static let compoundByExtension: [String: (spec: CompoundSpec, base: ArchiveFormatSpec)] = {
        var map: [String: (CompoundSpec, ArchiveFormatSpec)] = [:]
        for spec in FormatCatalog.compounds {
            guard let firstID = spec.components.first, let base = formatByID[firstID] else { continue }
            for ext in spec.extensions {
                let key = ext.lowercased()
                if map[key] == nil { map[key] = (spec, base) }
            }
        }
        return map
    }()

    private static let maxCompoundDotCount: Int = {
        var maxDots = 0
        for ext in compoundByExtension.keys {
            let dots = ext.utf8.reduce(0) { $0 + ($1 == 0x2E ? 1 : 0) }
            if dots > maxDots { maxDots = dots }
        }
        return maxDots
    }()

    private enum SplitMatcher {
        case zipSpanned(SplitSpec, ArchiveFormatSpec)     // \.z[0-9]{2,}$
        case zipNumeric(SplitSpec, ArchiveFormatSpec)     // \.zip\.[0-9]{3,}$
        case sevenZipNumeric(SplitSpec, ArchiveFormatSpec) // \.7z\.[0-9]{3,}$
        case regex(SplitSpec, ArchiveFormatSpec, NSRegularExpression)

        func matches(_ lowerName: String) -> FormatDetection? {
            switch self {
            case let .zipSpanned(split, base):
                return Self.matchesZSpanned(lowerName)
                    ? FormatDetection(format: base, compound: nil, split: split, source: .fileExtension) : nil
            case let .zipNumeric(split, base):
                return Self.matchesNumericSplit(lowerName, middle: ".zip.")
                    ? FormatDetection(format: base, compound: nil, split: split, source: .fileExtension) : nil
            case let .sevenZipNumeric(split, base):
                return Self.matchesNumericSplit(lowerName, middle: ".7z.")
                    ? FormatDetection(format: base, compound: nil, split: split, source: .fileExtension) : nil
            case let .regex(split, base, re):
                let range = NSRange(lowerName.startIndex..., in: lowerName)
                return re.firstMatch(in: lowerName, range: range) != nil
                    ? FormatDetection(format: base, compound: nil, split: split, source: .fileExtension) : nil
            }
        }

        private static func matchesZSpanned(_ lowerName: String) -> Bool {
            let utf8 = lowerName.utf8
            var idx = utf8.endIndex
            var digits = 0
            while idx > utf8.startIndex {
                let prev = utf8.index(before: idx)
                let b = utf8[prev]
                if b >= 48 && b <= 57 {
                    digits += 1
                    idx = prev
                } else {
                    break
                }
            }
            guard digits >= 2, idx > utf8.startIndex else { return false }
            let zIdx = utf8.index(before: idx)
            guard utf8[zIdx] == 0x7A, zIdx > utf8.startIndex else { return false }
            return utf8[utf8.index(before: zIdx)] == 0x2E
        }

        private static func matchesNumericSplit(_ lowerName: String, middle: StaticString) -> Bool {
            let utf8 = lowerName.utf8
            var idx = utf8.endIndex
            var digits = 0
            while idx > utf8.startIndex {
                let prev = utf8.index(before: idx)
                let b = utf8[prev]
                if b >= 48 && b <= 57 {
                    digits += 1
                    idx = prev
                } else {
                    break
                }
            }
            guard digits >= 3 else { return false }
            var m = middle.utf8CodeUnitCount
            let ptr = middle.utf8Start
            while m > 0 {
                guard idx > utf8.startIndex else { return false }
                idx = utf8.index(before: idx)
                m -= 1
                if utf8[idx] != ptr[m] { return false }
            }
            return true
        }
    }

    private static let splitMatchers: [SplitMatcher] = {
        FormatCatalog.splits.compactMap { split in
            guard let base = formatByID[split.format] else { return nil }
            switch split.pattern {
            case "\\.z[0-9]{2,}$":
                return .zipSpanned(split, base)
            case "\\.zip\\.[0-9]{3,}$":
                return .zipNumeric(split, base)
            case "\\.7z\\.[0-9]{3,}$":
                return .sevenZipNumeric(split, base)
            default:
                guard let re = try? NSRegularExpression(pattern: split.pattern, options: [.caseInsensitive]) else {
                    return nil
                }
                return .regex(split, base, re)
            }
        }
    }()

    private static func lowercasedASCIIFast(_ input: String) -> String {
        let utf8 = input.utf8
        var hasUpper = false
        for b in utf8 {
            if b >= 0x80 { return input.lowercased() }
            if b >= 65 && b <= 90 { hasUpper = true }
        }
        if !hasUpper { return input }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count)
        for b in utf8 {
            bytes.append((b >= 65 && b <= 90) ? (b | 32) : b)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 按后缀识别：复合后缀 → 分卷 → 普通格式
    static func detectByExtension(_ url: URL) -> FormatDetection? {
        let name = lowercasedASCIIFast(url.lastPathComponent)
        let utf8 = name.utf8
        guard !utf8.isEmpty else { return nil }

        // 栈上记录末尾最多 2 个 '.'（若将来目录出现更多段复合后缀再按需收集），消除每调用堆数组分配。
        var dot1: String.UTF8View.Index?
        var dot2: String.UTF8View.Index?
        var extraDots: [String.UTF8View.Index]?
        let wantedDots = maxCompoundDotCount + 1
        var cursor = utf8.endIndex
        var found = 0
        while cursor > utf8.startIndex && found < wantedDots {
            let prev = utf8.index(before: cursor)
            if utf8[prev] == 0x2E {
                found += 1
                if found == 1 {
                    dot1 = prev
                } else if found == 2 {
                    dot2 = prev
                } else {
                    if extraDots == nil { extraDots = [] }
                    extraDots?.append(prev)
                }
            }
            cursor = prev
        }

        // 1. 复合后缀，长后缀优先
        if let extraDots {
            for i in stride(from: extraDots.count - 1, through: 0, by: -1) {
                let afterDot = utf8.index(after: extraDots[i])
                if afterDot < utf8.endIndex,
                   let hit = compoundByExtension[String(name[afterDot..<utf8.endIndex])] {
                    return FormatDetection(format: hit.base, compound: hit.spec, split: nil, source: .fileExtension)
                }
            }
        }
        if let dot2 {
            let afterDot = utf8.index(after: dot2)
            if afterDot < utf8.endIndex,
               let hit = compoundByExtension[String(name[afterDot..<utf8.endIndex])] {
                return FormatDetection(format: hit.base, compound: hit.spec, split: nil, source: .fileExtension)
            }
        }
        guard let lastDot = dot1 else { return nil }
        let extStart = utf8.index(after: lastDot)
        let singleExt = extStart < utf8.endIndex ? String(name[extStart..<utf8.endIndex]) : ""
        if !singleExt.isEmpty, let hit = compoundByExtension[singleExt] {
            return FormatDetection(format: hit.base, compound: hit.spec, split: nil, source: .fileExtension)
        }

        // 2. 分卷片段（x.zip.001 / x.z01），零正则状态机匹配
        for matcher in splitMatchers {
            if let hit = matcher.matches(name) { return hit }
        }

        // 3. 普通后缀（与 URL.pathExtension 一致：跳过前导点且末位不为点）
        guard !singleExt.isEmpty else { return nil }
        var firstNonDot = utf8.startIndex
        while firstNonDot < utf8.endIndex, utf8[firstNonDot] == 0x2E {
            firstNonDot = utf8.index(after: firstNonDot)
        }
        guard lastDot > firstNonDot else { return nil }
        if let spec = formatByExtension[singleExt] {
            return FormatDetection(format: spec, compound: nil, split: nil, source: .fileExtension)
        }
        return nil
    }

    /// 按魔数识别：读头部 64 KB 与尾部 512 B
    static func detectByMagic(_ url: URL) -> FormatDetection? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let headerData = try? handle.read(upToCount: 65536), !headerData.isEmpty else { return nil }
        let header = [UInt8](headerData)

        var trailer: [UInt8] = []
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64, size > 0 {
            let tailSize = min(Int64(512), size)
            if (try? handle.seek(toOffset: UInt64(size - tailSize))) != nil,
               let tailData = try? handle.read(upToCount: Int(tailSize)) {
                trailer = [UInt8](tailData)
            }
        }

        for spec in FormatCatalog.formats where !spec.rules.isEmpty {
            for group in spec.rules where matches(group, header: header, trailer: trailer) {
                return FormatDetection(format: spec, compound: nil, split: nil, source: .magic)
            }
        }
        return nil
    }

    /// 先看后缀，后缀说不清再看内容
    static func detect(_ url: URL) -> FormatDetection? {
        if let byExtension = detectByExtension(url) { return byExtension }
        return detectByMagic(url)
    }

    /// 该文件该用哪个引擎先试
    static func prefersSevenZip(_ url: URL) -> Bool {
        guard let detection = detect(url) else { return false }
        return !libarchiveFormats.contains(detection.format.id)
    }

    // MARK: - 规则求值

    private static func matches(_ group: MagicGroup, header: [UInt8], trailer: [UInt8]) -> Bool {
        if group.matchAll {
            return group.tests.allSatisfy { matches($0, header: header, trailer: trailer) }
        }
        return group.tests.contains { matches($0, header: header, trailer: trailer) }
    }

    private static func matches(_ test: MagicTest, header: [UInt8], trailer: [UInt8]) -> Bool {
        let buffer = test.fromEnd ? trailer : header
        // fromEnd 的 offset 是从文件末尾起算（512 = 贴尾），换算成缓冲区下标
        let start = test.fromEnd ? buffer.count - test.offset : test.offset
        let end = start + test.bytes.count
        guard start >= 0, end <= buffer.count else { return false }
        return buffer[start..<end].elementsEqual(test.bytes)
    }
}
