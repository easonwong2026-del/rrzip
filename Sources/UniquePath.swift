// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  UniquePath.swift
//  rrzip
//
//  「重名就加序号」的唯一实现。
//  主程序（新建压缩包、解锁后续解压）和访达扩展（解到包名文件夹）都要用，
//  以前两边各写了一份，改规则时要记得改两处。
//

import Darwin
import Foundation

enum UniquePath {

    private static let maxAttempts = 10_000

    /// 按后缀长度降序排列的复合扩展名表（来自静态格式目录），避免每次调用重复展开与排序。
    private static let compoundSuffixes: [String] = FormatCatalog.compounds
        .flatMap(\.extensions)
        .map { "." + $0.lowercased() }
        .sorted { $0.count > $1.count }

    /// 拆分复合扩展名（如 `backup.tar.gz` → `("backup", "tar.gz")`），普通文件按单后缀拆分
    private static func splitNameAndExtension(_ filename: String) -> (base: String, ext: String) {
        let lower = filename.lowercased()
        for suffix in compoundSuffixes {
            if lower.hasSuffix(suffix), filename.count > suffix.count {
                let splitIndex = filename.index(filename.endIndex, offsetBy: -suffix.count)
                return (String(filename[..<splitIndex]), String(filename[filename.index(after: splitIndex)...]))
            }
        }
        let ns = filename as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? filename : ns.deletingPathExtension
        return (base, ext)
    }

    /// 文件版：`a.zip` → `a 2.zip`，`backup.tar.gz` → `backup 2.tar.gz`
    static func file(_ url: URL, avoidingFilenames reserved: Set<String> = []) -> URL {
        var cursor = 1
        return file(url, avoidingFilenames: reserved, nextIndex: &cursor)
    }

    /// 批量分配同基名文件时的单调游标版本：调用方只在集合中递增插入不删除，
    /// 已知 `2..<nextIndex` 均被占用时直接从 `nextIndex` 继续探测，将批内复杂度从 O(K²) 降至 O(K)。
    static func file(_ url: URL, avoidingFilenames reserved: Set<String> = [], nextIndex: inout Int) -> URL {
        func occupied(_ candidate: URL) -> Bool {
            fileExists(candidate) || reserved.contains(candidate.lastPathComponent.lowercased())
        }
        if nextIndex <= 1 {
            if !occupied(url) {
                nextIndex = 2
                return url
            }
            nextIndex = 2
        }
        let folder = url.deletingLastPathComponent()
        let (base, ext) = splitNameAndExtension(url.lastPathComponent)
        var index = max(2, nextIndex)
        while index <= maxAttempts + 1 {
            let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !occupied(candidate) {
                nextIndex = index + 1
                return candidate
            }
            index += 1
        }
        nextIndex = maxAttempts + 2
        let fallback = ext.isEmpty
            ? "\(base) \(UUID().uuidString.prefix(8))"
            : "\(base) \(UUID().uuidString.prefix(8)).\(ext)"
        return folder.appendingPathComponent(fallback)
    }

    private static func fileExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// 目录版：`a` → `a 2`。
    /// `reserved` 用于同一批多选：两个包都叫 a，不能都解到 a/
    static func directory(_ url: URL, avoiding reserved: Set<String> = []) -> URL {
        var cursor = 1
        return directory(url, avoiding: reserved, nextIndex: &cursor)
    }

    /// 批量分配同基名目录时的单调游标版本：将同基名碰撞的探测次数从 O(K²) 降至 O(K)。
    static func directory(_ url: URL, avoiding reserved: Set<String> = [], nextIndex: inout Int) -> URL {
        func occupied(_ candidate: URL) -> Bool {
            fileExists(candidate) || reserved.contains(candidate.path)
        }
        if nextIndex <= 1 {
            if !occupied(url) {
                nextIndex = 2
                return url
            }
            nextIndex = 2
        }
        let parent = url.deletingLastPathComponent()
        let base = url.lastPathComponent
        var index = max(2, nextIndex)
        while index <= maxAttempts + 1 {
            let candidate = parent.appendingPathComponent("\(base) \(index)", isDirectory: true)
            if !occupied(candidate) {
                nextIndex = index + 1
                return candidate
            }
            index += 1
        }
        nextIndex = maxAttempts + 2
        return parent.appendingPathComponent("\(base) \(UUID().uuidString.prefix(8))", isDirectory: true)
    }
}
