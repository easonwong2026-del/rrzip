// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  InProcessArchive.swift
//  rrzip
//
//  进程内读归档，不启动任何子进程。
//
//  主程序与 Quick Look 扩展共用系统 libarchive，密码通过内存传入。
//  macOS SDK 未提供头文件，这里按 ABI 声明必要的入口。
//

import Darwin
import Foundation

enum InProcessArchive {

    // MARK: - libarchive C API

    /// 按 ABI 声明：macOS 只给了 libarchive.tbd，没有 archive.h
    private enum C {
        @_silgen_name("archive_read_new")
        static func readNew() -> OpaquePointer?
        @_silgen_name("archive_read_support_filter_all")
        static func supportFilterAll(_ a: OpaquePointer) -> Int32
        @_silgen_name("archive_read_support_format_all")
        static func supportFormatAll(_ a: OpaquePointer) -> Int32
        @_silgen_name("archive_read_add_passphrase")
        static func addPassphrase(_ a: OpaquePointer, _ passphrase: UnsafePointer<CChar>) -> Int32
        @_silgen_name("archive_read_open_filename")
        static func openFilename(_ a: OpaquePointer, _ path: UnsafePointer<CChar>, _ block: Int) -> Int32
        @_silgen_name("archive_read_next_header")
        static func nextHeader(_ a: OpaquePointer, _ entry: UnsafeMutablePointer<OpaquePointer?>) -> Int32
        @_silgen_name("archive_read_free")
        static func readFree(_ a: OpaquePointer) -> Int32
        @_silgen_name("archive_error_string")
        static func errorString(_ a: OpaquePointer) -> UnsafePointer<CChar>?
        @_silgen_name("archive_entry_pathname")
        static func pathname(_ e: OpaquePointer) -> UnsafePointer<CChar>?
        @_silgen_name("archive_entry_size")
        static func size(_ e: OpaquePointer) -> Int64
        @_silgen_name("archive_entry_filetype")
        static func filetype(_ e: OpaquePointer) -> mode_t
        @_silgen_name("archive_entry_strmode")
        static func strmode(_ e: OpaquePointer) -> UnsafePointer<CChar>?
        @_silgen_name("archive_entry_symlink")
        static func symlink(_ e: OpaquePointer) -> UnsafePointer<CChar>?
        @_silgen_name("archive_entry_mtime")
        static func mtime(_ e: OpaquePointer) -> Int64
        @_silgen_name("archive_entry_mtime_nsec")
        static func mtimeNanos(_ e: OpaquePointer) -> Int
        @_silgen_name("archive_entry_mtime_is_set")
        static func hasMtime(_ e: OpaquePointer) -> Int32
        @_silgen_name("archive_entry_is_encrypted")
        static func isEncrypted(_ e: OpaquePointer) -> Int32
        @_silgen_name("archive_read_data")
        static func readData(_ a: OpaquePointer, _ buffer: UnsafeMutableRawPointer, _ size: Int) -> Int
        typealias ReadCallback = @convention(c) (
            OpaquePointer?, UnsafeMutableRawPointer?, UnsafeMutablePointer<UnsafeRawPointer?>?
        ) -> Int
        @_silgen_name("archive_read_support_format_zip_streamable")
        static func supportZIPStream(_ a: OpaquePointer) -> Int32
        @_silgen_name("archive_read_open")
        static func openStream(_ a: OpaquePointer, _ client: UnsafeMutableRawPointer,
                               _ open: OpaquePointer?, _ read: ReadCallback, _ close: OpaquePointer?) -> Int32
    }

    // MARK: - 列目录

    /// 与 `Tar.list` 同语义同结构：失败抛 `ArchiveError`，加密抛 `.needsPassword`。
    static func list(_ url: URL, passphrase: String? = nil,
                     isCancelled: (() -> Bool)? = nil) throws -> [ArchiveEntry] {
        if let entries = try IndexedZIP.withPlan(url, isCancelled: { isCancelled?() == true },
                                                 { $0.members.map(\.entry) }) { return entries }
        return try listWithLibarchive(url, passphrase: passphrase, isCancelled: isCancelled)
    }

    static func listWithLibarchive(_ url: URL, passphrase: String?, isCancelled: (() -> Bool)?) throws -> [ArchiveEntry] {
        try Reader().listSummary(url, passphrase: passphrase, limit: nil, isCancelled: isCancelled).entries
    }

    struct Summary: Sendable {
        let entries: [ArchiveEntry]
        let totalCount: Int
        let totalBytes: Int64
    }

    /// 流式摘要列目录：最多仅实例化前 `limit` 条 `ArchiveEntry`，超出部分只统计数量与大小，
    /// 避免 Quick Look 扩展在超大压缩包下因全量分配触发 Jetsam OOM。
    static func listSummary(
        _ url: URL,
        passphrase: String? = nil,
        limit: Int = 300,
        isCancelled: (() -> Bool)? = nil
    ) throws -> Summary {
        if let summary = try IndexedZIP.withPlan(url, isCancelled: { isCancelled?() == true }, { plan in
            Summary(entries: plan.members.prefix(max(0, limit)).map(\.entry),
                    totalCount: plan.members.count, totalBytes: plan.members.reduce(0) { $0 + Int64($1.size) })
        }) { return summary }
        let reader = Reader()
        return try reader.listSummary(url, passphrase: passphrase, limit: limit, isCancelled: isCancelled)
    }

    /// Give libarchive a single ZIP member with a neutral header and no ZIP metadata
    /// to interpret. Only the validated member's compressed data enters this stream.
    private final class ZIPStream {
        let source: FileHandle
        let buffer: UnsafeMutableRawPointer
        let capacity = 64 * 1024
        let header: Data
        var remaining: Int
        var sentHeader = false
        var sentEnd = false

        init(_ member: IndexedZIP.Member, source: FileHandle) {
            self.source = source
            buffer = .allocate(byteCount: capacity, alignment: MemoryLayout<UInt64>.alignment)
            remaining = Int(member.packed)
            var header = Data()
            func append<T: FixedWidthInteger>(_ value: T) {
                var value = value.littleEndian
                withUnsafeBytes(of: &value) { header.append(contentsOf: $0) }
            }
            append(UInt32(0x04034b50))
            append(UInt16(20))
            append(UInt16(0))
            append(member.method)
            append(UInt32(0))
            append(member.crc)
            append(member.packed)
            append(member.size)
            append(UInt16(1))
            append(UInt16(0))
            header.append(120)
            self.header = header
        }

        deinit { buffer.deallocate() }

        func next() throws -> Int {
            let block: Data
            if !sentHeader {
                sentHeader = true
                block = header
            } else if remaining > 0 {
                let count = min(remaining, capacity)
                guard let data = try source.read(upToCount: count), data.count == count else {
                    throw ArchiveError.tool("ZIP 条目数据不完整")
                }
                remaining -= count
                block = data
            } else if !sentEnd {
                sentEnd = true
                block = Data([0x50, 0x4b, 0x05, 0x06] + Array(repeating: 0, count: 18))
            } else {
                return 0
            }
            block.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: block.count)
            return block.count
        }
    }

    static func readZIPMember(_ member: IndexedZIP.Member, source: FileHandle, to file: FileHandle?,
                              jobID: UUID?, progress: (Int64) -> Void) throws {
        try source.seek(toOffset: member.offset)
        let stream = ZIPStream(member, source: source)
        try withExtendedLifetime(stream) {
            guard let handle = C.readNew() else { throw ArchiveError.tool("无法初始化 libarchive") }
            defer { _ = C.readFree(handle) }
            func failure() -> ArchiveError {
                let reason = C.errorString(handle).map { String(cString: $0) } ?? "无法读取 ZIP 条目"
                return .tool("\(member.path)：\(reason)")
            }
            guard C.supportZIPStream(handle) == 0,
                  C.openStream(handle, Unmanaged.passUnretained(stream).toOpaque(), nil, { _, client, buffer in
                      guard let client, let buffer else { return -1 }
                      let stream = Unmanaged<ZIPStream>.fromOpaque(client).takeUnretainedValue()
                      buffer.pointee = UnsafeRawPointer(stream.buffer)
                      return (try? stream.next()) ?? -1
                  }, nil) == 0 else { throw failure() }
            var entry: OpaquePointer?
            guard C.nextHeader(handle, &entry) == 0 else { throw failure() }
            var buffer = Data(count: 64 * 1024)
            var total: Int64 = 0
            while true {
                try TaskRegistry.checkCancellation(jobID)
                let count = buffer.withUnsafeMutableBytes { raw in
                    C.readData(handle, raw.baseAddress!, raw.count)
                }
                guard count >= 0 else { throw failure() }
                if count == 0 { break }
                total += Int64(count)
                guard total <= Int64(member.size) else { throw failure() }
                try file?.write(contentsOf: buffer.prefix(count))
                progress(total)
            }
            guard total == Int64(member.size), stream.remaining == 0,
                  C.nextHeader(handle, &entry) == 1 else { throw failure() }
        }
    }

    private struct Reader {
        private let ok: Int32 = 0
        private let eof: Int32 = 1
        private let retry: Int32 = -10
        private let warn: Int32 = -20

        func listSummary(
            _ url: URL,
            passphrase: String?,
            limit: Int?,
            isCancelled: (() -> Bool)?
        ) throws -> Summary {
            guard let handle = C.readNew() else {
                throw ArchiveError.tool("无法初始化 libarchive")
            }
            defer { _ = C.readFree(handle) }

            _ = C.supportFilterAll(handle)
            _ = C.supportFormatAll(handle)
            if let passphrase, !passphrase.isEmpty {
                let status = passphrase.withCString { C.addPassphrase(handle, $0) }
                guard status == ok else { throw Self.mapError(handle, fallback: "无法设置归档密码") }
            }

            let opened = url.path.withCString { C.openFilename(handle, $0, 64 * 1024) }
            guard opened >= warn else {
                throw Self.mapError(handle, fallback: "无法读取归档", ignoringPath: url.path)
            }

            var lazyFormatter: DateFormatter?
            func formatTimestamp(_ seconds: Int64, fallbackDate: Date) -> String {
                var sec = time_t(seconds)
                var t = tm()
                if localtime_r(&sec, &t) != nil {
                    let year = Int(t.tm_year) + 1900
                    let month = Int(t.tm_mon) + 1
                    let day = Int(t.tm_mday)
                    let hour = Int(t.tm_hour)
                    let minute = Int(t.tm_min)
                    if year >= 1583 && year <= 9999 {
                        var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                                  UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
                            UInt8(48 + (year / 1000) % 10),
                            UInt8(48 + (year / 100) % 10),
                            UInt8(48 + (year / 10) % 10),
                            UInt8(48 + year % 10),
                            45, // '-'
                            UInt8(48 + (month / 10) % 10),
                            UInt8(48 + month % 10),
                            45, // '-'
                            UInt8(48 + (day / 10) % 10),
                            UInt8(48 + day % 10),
                            32, // ' '
                            UInt8(48 + (hour / 10) % 10),
                            UInt8(48 + hour % 10),
                            58, // ':'
                            UInt8(48 + (minute / 10) % 10),
                            UInt8(48 + minute % 10)
                        )
                        return withUnsafeBytes(of: &buf) { raw in
                            String(decoding: raw, as: UTF8.self)
                        }
                    }
                }
                let fmt = lazyFormatter ?? {
                    let f = DateFormatter()
                    f.locale = Locale(identifier: "en_US_POSIX")
                    f.dateFormat = "yyyy-MM-dd HH:mm"
                    lazyFormatter = f
                    return f
                }()
                return fmt.string(from: fallbackDate)
            }

            func trimMode(_ ptr: UnsafePointer<CChar>) -> String {
                var start = 0
                var len = strlen(ptr)
                while start < len && (ptr[start] == 32 || ptr[start] == 9) { start += 1 }
                while len > start && (ptr[len - 1] == 32 || ptr[len - 1] == 9) { len -= 1 }
                let raw = UnsafeRawBufferPointer(start: ptr.advanced(by: start), count: len - start)
                return String(decoding: raw, as: UTF8.self)
            }

            var entries: [ArchiveEntry] = []
            if let limit { entries.reserveCapacity(max(0, min(limit, 512))) }
            var totalCount = 0
            var totalBytes: Int64 = 0
            var verifiedPassword = false

            while true {
                if isCancelled?() == true { throw ArchiveError.cancelled }
                var raw: OpaquePointer?
                let status = C.nextHeader(handle, &raw)
                if status == eof { break }
                if status == retry { continue }
                if status < warn {
                    throw Self.mapError(handle, fallback: "无法读取归档")
                }
                guard let entry = raw, let pathPointer = C.pathname(entry) else { continue }
                let pathLength = strlen(pathPointer)
                guard pathLength > 0 else { continue }

                // ZIP 的文件名不需解密。用首个能读到数据的加密条目触发密码检查，
                // 后续条目交给完整性校验或解压验证，避免每个条目都派生密钥。
                if !verifiedPassword, C.isEncrypted(entry) != 0 {
                    guard let passphrase, !passphrase.isEmpty else { throw ArchiveError.needsPassword }
                    var byte: UInt8 = 0
                    let count = C.readData(handle, &byte, 1)
                    if count < 0 { throw Self.mapError(handle, fallback: "无法读取加密条目") }
                    verifiedPassword = count > 0
                }
                totalCount += 1
                let isDirectory = (C.filetype(entry) & S_IFMT) == S_IFDIR
                    || pathPointer[pathLength - 1] == 47
                let size = isDirectory ? 0 : C.size(entry)
                if size > 0 { totalBytes += min(size, Int64.max - totalBytes) }
                if let limit, entries.count >= limit { continue }
                let path = String(cString: pathPointer)
                let hasMtime = C.hasMtime(entry) != 0
                let mtimeSec = hasMtime ? C.mtime(entry) : 0
                let modifiedDate: Date? = hasMtime
                    ? Date(timeIntervalSince1970: Double(mtimeSec) + Double(C.mtimeNanos(entry)) / 1e9) : nil
                let modifiedText = modifiedDate.map { formatTimestamp(mtimeSec, fallbackDate: $0) } ?? "—"
                let mode = C.strmode(entry).map(trimMode)
                entries.append(ArchiveEntry(
                    path: path,
                    size: size,
                    modified: modifiedText,
                    mode: mode ?? "----------",
                    modifiedDate: modifiedDate,
                    symlinkTarget: C.symlink(entry).map { String(cString: $0) }
                ))
            }
            return Summary(entries: entries, totalCount: totalCount, totalBytes: totalBytes)
        }

        /// libarchive 的错误字符串只在这一层有意义；加密要单独认出来，
        /// 否则调用方只能看到一句泛泛的失败
        private static func mapError(_ handle: OpaquePointer, fallback: String,
                                     ignoringPath path: String? = nil) -> ArchiveError {
            let message = C.errorString(handle).map { String(cString: $0) } ?? fallback
            let diagnostic = path.map { message.replacingOccurrences(of: $0, with: "") } ?? message
            if Tar.looksEncrypted(diagnostic) { return .needsPassword }
            // 最常见的一条翻成人话，其余保持 libarchive 原文（比一句笼统的
            // 「请重新构建应用」有用得多）
            if message.lowercased().contains("unrecognized archive format") {
                return .tool("无法识别这个压缩包的格式（文件可能损坏，或者不是压缩包）")
            }
            return .tool(message)
        }

    }
}
