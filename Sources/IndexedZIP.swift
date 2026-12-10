// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import CoreFoundation
import Darwin
import Foundation

/// The central directory supplies identity and names. A verified local header supplies
/// the exact byte range passed to the decompressor. Neither depends on engine iteration.
enum IndexedZIP {
    struct Member {
        let offset: UInt64
        let packed: UInt32
        let size: UInt32
        let crc: UInt32
        let method: UInt16
        let path: String
        let isDirectory: Bool
        let permissions: mode_t
        let date: Date?

        var entry: ArchiveEntry {
            let chars = (0..<9).reversed().map { shift in
                permissions & (1 << shift) == 0 ? "-" : ["x", "w", "r"][shift % 3]
            }.joined()
            let style = Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash)
                .time(includingFractionalSeconds: false).timeSeparator(.colon).dateTimeSeparator(.space)
            let text = date.map { String($0.formatted(style).prefix(16)) } ?? "—"
            return ArchiveEntry(path: path, size: Int64(size), modified: text,
                                mode: (isDirectory ? "d" : "-") + chars, modifiedDate: date)
        }
    }

    struct Plan {
        fileprivate let source: FileHandle
        fileprivate let version: stat
        let members: [Member]

        func matches(device: UInt64, inode: UInt64, size: Int64, modified: Date, changed: Date) -> Bool {
            let mtime = version.st_mtimespec
            let ctime = version.st_ctimespec
            return UInt64(bitPattern: Int64(version.st_dev)) == device && version.st_ino == inode
                && version.st_size == size
                && Date(timeIntervalSince1970: Double(mtime.tv_sec) + Double(mtime.tv_nsec) / 1e9) == modified
                && Date(timeIntervalSince1970: Double(ctime.tv_sec) + Double(ctime.tv_nsec) / 1e9) == changed
        }

        func checkVersion(_ url: URL) throws {
            try Self.checkVersion(of: source, at: url, against: version)
        }

        fileprivate static func checkVersion(of source: FileHandle, at url: URL, against version: stat) throws {
            var fdInfo = stat()
            var pathInfo = stat()
            guard fstat(source.fileDescriptor, &fdInfo) == 0, stat(url.path, &pathInfo) == 0,
                  Self.sameVersion(version, fdInfo), Self.sameVersion(version, pathInfo) else {
                throw ArchiveError.tool("解压期间归档已更换或修改")
            }
        }

        private static func sameVersion(_ lhs: stat, _ rhs: stat) -> Bool {
            lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size
                && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
                && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
                && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
                && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
        }
    }

    private struct Central {
        let dosDate: UInt16
        let dosTime: UInt16
        let raw: Data
        let extra: Data
        let local: UInt64
        let flags: UInt16
        let method: UInt16
        let packed: UInt32
        let size: UInt32
        let crc: UInt32
        let isDirectory: Bool
        let permissions: mode_t
    }

    static func withPlan<T>(_ url: URL, isCancelled: () -> Bool = { false },
                            _ use: (Plan) throws -> T) throws -> T? {
        try withMetadata(url, limit: nil, isCancelled: isCancelled) { source, version, metadata in
            try use(Plan(source: source, version: version, members: metadata.members))
        }
    }

    static func summary(_ url: URL, limit: Int, isCancelled: () -> Bool) throws -> InProcessArchive.Summary? {
        try withMetadata(url, limit: max(0, limit), isCancelled: isCancelled) { _, _, metadata in
            InProcessArchive.Summary(entries: metadata.members.map(\.entry),
                                     totalCount: metadata.count, totalBytes: metadata.bytes)
        }
    }

    private struct Metadata {
        var members: [Member] = []
        var count: Int
        var bytes: Int64 = 0
    }

    private static func withMetadata<T>(_ url: URL, limit: Int?, isCancelled: () -> Bool,
                                        _ use: (FileHandle, stat, Metadata) throws -> T) throws -> T? {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? source.close() }
        var version = stat()
        guard fstat(source.fileDescriptor, &version) == 0, version.st_mode & S_IFMT == S_IFREG,
              version.st_size >= 22,
              try read(source, at: 0, count: 4).zip32(0) == 0x04034b50 else { return nil }
        guard let metadata = try parse(source, size: UInt64(version.st_size), limit: limit, isCancelled: isCancelled)
        else { return nil }
        try Plan.checkVersion(of: source, at: url, against: version)
        return try use(source, version, metadata)
    }

    private static func parse(_ source: FileHandle, size: UInt64, limit: Int?,
                              isCancelled: () -> Bool) throws -> Metadata? {
        let tailSize = Int(min(size, 22 + 65_535))
        let tail = try read(source, at: size - UInt64(tailSize), count: tailSize)
        guard let end = (0...(tailSize - 22)).reversed().first(where: {
            tail.zip32($0) == 0x06054b50 && $0 + 22 + Int(tail.zip16($0 + 20)) == tailSize
        }) else { return nil }
        let count = Int(tail.zip16(end + 10))
        let length = Int(tail.zip32(end + 12))
        let start = UInt64(tail.zip32(end + 16))
        // ZIP64、分卷、自解压前缀和异常大的目录使用原有引擎。
        guard tail.zip32(end + 4) == 0, Int(tail.zip16(end + 8)) == count, count < 65_535,
              length <= 8 * 1024 * 1024, start + UInt64(length) == size - UInt64(tailSize - end)
        else { return nil }
        let directory = try read(source, at: start, count: length)
        // 只保留中央记录位置，按本地头顺序验证，逐项释放临时字段。
        var positions: [(record: UInt32, local: UInt32)] = []
        positions.reserveCapacity(count)
        var cursor = 0
        var increasing = true
        for _ in 0..<count {
            if isCancelled() { throw ArchiveError.cancelled }
            guard cursor + 46 <= length, directory.zip32(cursor) == 0x02014b50 else { return nil }
            let position = cursor
            cursor += 46 + Int(directory.zip16(position + 28)) + Int(directory.zip16(position + 30))
                + Int(directory.zip16(position + 32))
            guard cursor <= length, let item = try centralRecord(directory, at: position) else { return nil }
            let local = UInt32(item.local)
            if let last = positions.last, last.local >= local { increasing = false }
            positions.append((UInt32(position), local))
        }
        guard cursor == length else { return nil }
        if !increasing { positions.sort { $0.local < $1.local } }
        guard positions.first?.local == 0 else { return nil }

        let rowLimit = min(limit ?? count, count)
        var metadata = Metadata(count: count)
        metadata.members.reserveCapacity(rowLimit)
        var names = PathIndex()
        var needsCompatibility = false
        var nameError: Error?
        for (index, position) in positions.enumerated() {
            if isCancelled() { throw ArchiveError.cancelled }
            guard let item = try centralRecord(directory, at: Int(position.record)) else { return nil }
            let next = index + 1 < count ? UInt64(positions[index + 1].local) : start
            guard item.local + 30 + UInt64(item.raw.count) <= next, next <= start else { throw invalidMetadata() }
            let header = try read(source, at: item.local, count: 30 + item.raw.count)
            let nameSize = Int(header.zip16(26))
            let extraSize = Int(header.zip16(28))
            let dataOffset = item.local + 30 + UInt64(nameSize + extraSize)
            let dataEnd = dataOffset + UInt64(item.packed)
            guard header.zip32(0) == 0x04034b50, header.zip16(6) == item.flags,
                  header.zip16(8) == item.method, nameSize == item.raw.count, dataEnd <= next,
                  header.dropFirst(30).elementsEqual(item.raw) else { throw invalidMetadata() }
            let extra = try read(source, at: dataOffset - UInt64(extraSize), count: extraSize)
            guard try supportedExtra(extra) else { return nil }
            if item.flags & 8 == 0, dataEnd < next { return nil }
            try validateSizes(item, header: header, source: source, dataEnd: dataEnd, next: next)
            // 名称错误留到结构检查后报告，保留不受支持的 ZIP 整包回退。
            guard nameError == nil else { continue }
            do {
                let rawUTF8 = String(data: item.raw, encoding: .utf8)
                let name = try resolveName(item, local: extra, utf8: rawUTF8)
                if !needsCompatibility, rawUTF8.map({ sameName($0, name) }) != true {
                    needsCompatibility = true
                    // 原名未改变的前缀条目直接从已验证的中央目录补进校验索引。
                    for previous in positions.prefix(index) {
                        if isCancelled() { throw ArchiveError.cancelled }
                        guard let record = try centralRecord(directory, at: Int(previous.record))
                        else { throw invalidMetadata() }
                        let path = String(decoding: record.raw, as: UTF8.self)
                        names.append(memberPath(path, directory: record.isDirectory), directory: record.isDirectory)
                    }
                }
                let path = memberPath(name, directory: item.isDirectory)
                if needsCompatibility { names.append(path, directory: item.isDirectory) }
                metadata.bytes += Int64(item.size)
                if index < rowLimit {
                    metadata.members.append(.init(offset: dataOffset, packed: item.packed, size: item.size,
                                                  crc: item.crc, method: item.method, path: path,
                                                  isDirectory: item.isDirectory, permissions: item.permissions,
                                                  date: dosDate(item.dosDate, time: item.dosTime)))
                }
            } catch ArchiveError.cancelled {
                throw ArchiveError.cancelled
            } catch {
                nameError = error
            }
        }
        if let nameError { throw nameError }
        // 无须兼容处理时保留既有引擎和普通 ZIP 的元数据行为。
        guard needsCompatibility else { return nil }
        try names.validate(isCancelled: isCancelled)
        return metadata
    }

    private static func centralRecord(_ directory: Data, at position: Int) throws -> Central? {
        let nameStart = position + 46
        let nameEnd = nameStart + Int(directory.zip16(position + 28))
        let extraEnd = nameEnd + Int(directory.zip16(position + 30))
        let flags = directory.zip16(position + 8)
        let method = directory.zip16(position + 10)
        let packed = directory.zip32(position + 20)
        let size = directory.zip32(position + 24)
        let offset = directory.zip32(position + 42)
        let attributes = directory.zip32(position + 38)
        let system = directory[position + 5]
        let mode = mode_t(attributes >> 16)
        let type = mode & S_IFMT
        guard nameStart < nameEnd, directory.zip16(position + 34) == 0,
              flags & ~0x080e == 0, method == 0 || method == 8,
              packed != .max, size != .max, offset != .max,
              method != 0 || packed == size, system == 0 || system == 3 || system == 19,
              type == 0 || type == S_IFREG || type == S_IFDIR else { return nil }
        let raw = directory.subdata(in: nameStart..<nameEnd)
        let extra = directory.subdata(in: nameEnd..<extraEnd)
        guard !raw.starts(with: "__MACOSX/".utf8), try supportedExtra(extra) else { return nil }
        let isDirectory = raw.last == 47 || type == S_IFDIR || attributes & 0x10 != 0
        guard !isDirectory || size == 0 else { return nil }
        let permissions = mode == 0 ? mode_t(isDirectory ? 0o755 : 0o644) : mode & 0o777
        return Central(dosDate: directory.zip16(position + 14), dosTime: directory.zip16(position + 12),
                       raw: raw, extra: extra, local: UInt64(offset), flags: flags, method: method,
                       packed: packed, size: size, crc: directory.zip32(position + 16),
                       isDirectory: isDirectory, permissions: permissions)
    }

    private static func validateSizes(_ item: Central, header: Data, source: FileHandle,
                                      dataEnd: UInt64, next: UInt64) throws {
        let expected = [item.crc, item.packed, item.size]
        let local = [header.zip32(14), header.zip32(18), header.zip32(22)]
        guard item.size != 0 || item.crc == 0 else { throw invalidMetadata() }
        if item.flags & 8 == 0 {
            guard dataEnd == next, local == expected else { throw invalidMetadata() }
            return
        }
        let length = next - dataEnd
        guard (length == 12 || length == 16),
              zip(local, expected).allSatisfy({ $0 == 0 || $0 == $1 }) else { throw invalidMetadata() }
        let descriptor = try read(source, at: dataEnd, count: Int(length))
        let offset = length == 16 ? 4 : 0
        guard (offset == 0 || descriptor.zip32(0) == 0x08074b50),
              [descriptor.zip32(offset), descriptor.zip32(offset + 4), descriptor.zip32(offset + 8)] == expected
        else { throw invalidMetadata() }
    }

    private static func supportedExtra(_ data: Data) throws -> Bool {
        var fields = ExtraFields(data)
        while let field = try fields.next() {
            switch field.id {
            case 0x7075, 0x6375, 0x5455, 0x7875, 0x7855, 0x000a: continue
            default: return false
            }
        }
        return true
    }

    private struct ExtraFields {
        let data: Data
        var cursor = 0
        init(_ data: Data) { self.data = data }

        mutating func next() throws -> (id: UInt16, content: Data)? {
            guard cursor < data.count else { return nil }
            guard cursor + 4 <= data.count else { throw invalidMetadata() }
            let id = data.zip16(cursor)
            let start = cursor + 4
            cursor = start + Int(data.zip16(cursor + 2))
            guard cursor <= data.count else { throw invalidMetadata() }
            return (id, data.subdata(in: start..<cursor))
        }
    }

    private static func resolveName(_ item: Central, local: Data, utf8: String?) throws -> String {
        guard !item.raw.contains(0) else { throw invalidMetadata() }
        var unicode: String?
        let nameCRC = item.extra.isEmpty && local.isEmpty ? nil : crc32(item.raw)
        for extra in [item.extra, local] {
            var fields = ExtraFields(extra)
            while let field = try fields.next() {
                let data = field.content
                guard field.id == 0x7075, data.count > 5, data[0] == 1, data.zip32(1) == nameCRC,
                      let name = String(data: data.dropFirst(5), encoding: .utf8) else { continue }
                if let previous = unicode, !sameName(previous, name) { throw invalidMetadata() }
                unicode = name
            }
        }
        let declaresUTF8 = item.flags & 0x0800 != 0
        if declaresUTF8, let utf8 {
            guard unicode.map({ sameName($0, utf8) }) != false else { throw invalidMetadata() }
            return utf8
        }
        if let name = unicode ?? utf8 { return name }
        guard !declaresUTF8 else { throw invalidMetadata() }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GBK_95.rawValue)))
        guard let decoded = String(data: item.raw, encoding: encoding),
              decoded.data(using: encoding) == item.raw else {
            throw ArchiveError.tool("ZIP 条目名没有可用的 Unicode 或 GBK 编码")
        }
        return decoded
    }

    private static func sameName(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }

    private static func memberPath(_ name: String, directory: Bool) -> String {
        directory && name.utf8.last != 47 ? name + "/" : name
    }

    /// 只存路径字节和偏移。碰撞校验覆盖未展示的条目，但不用保留对应的 Member 或 ArchiveEntry。
    private struct PathIndex {
        private struct Path {
            let start: UInt32
            let end: UInt32
            let directory: Bool

            var range: Range<Int> { Int(start)..<Int(end) }
        }

        private var bytes: [UInt8] = []
        private var paths: [Path] = []
        private var oversizedPath: String?

        mutating func append(_ path: String, directory: Bool) {
            guard oversizedPath == nil else { return }
            let length = path.utf8.count - (path.utf8.last == 47 ? 1 : 0)
            guard length < Int(MAXPATHLEN) else { oversizedPath = path; return }
            let start = bytes.count
            bytes.append(contentsOf: path.utf8)
            paths.append(Path(start: UInt32(start), end: UInt32(bytes.count), directory: directory))
        }

        func validate(isCancelled: () -> Bool) throws {
            if let oversizedPath { throw ArchiveError.unsafePath(oversizedPath) }
            let locale = Locale(identifier: "en_US_POSIX")
            var keys: [UInt8] = []
            var records: [(key: Path, original: Path)] = []
            records.reserveCapacity(paths.count)
            for path in paths {
                if isCancelled() { throw ArchiveError.cancelled }
                let original = bytes[path.range]
                let trailingSlash = original.last == 47
                let clean = trailingSlash ? original.dropLast() : original
                let name = String(decoding: original, as: UTF8.self)
                try ArchivePathGuard.validateRelative(name)
                guard clean.count < Int(MAXPATHLEN), !clean.contains(92), path.directory || !trailingSlash,
                      clean.split(separator: 47, omittingEmptySubsequences: false)
                        .allSatisfy({ !$0.isEmpty && !$0.elementsEqual([46]) }) else {
                    throw ArchiveError.unsafePath(name)
                }
                let start = keys.count
                keys.append(contentsOf: String(decoding: clean, as: UTF8.self)
                    .folding(options: .caseInsensitive, locale: locale).precomposedStringWithCanonicalMapping.utf8)
                keys.append(47)
                records.append((Path(start: UInt32(start), end: UInt32(keys.count), directory: path.directory), path))
            }
            // 同一目录的成员在排序后连续。只比较相邻路径的同名父级。
            records.sort { keys[$0.key.range].lexicographicallyPrecedes(keys[$1.key.range]) }
            for (previous, current) in zip(records, records.dropFirst()) {
                if isCancelled() { throw ArchiveError.cancelled }
                let oldKey = keys[previous.key.range]
                let newKey = keys[current.key.range]
                var shared = 0
                var prefix = true
                for (lhs, rhs) in zip(oldKey, newKey) {
                    if lhs != rhs { prefix = false; break }
                    if lhs == 47 { shared += 1 }
                }
                let duplicate = prefix && oldKey.count == newKey.count
                let fileIsParent = prefix && !previous.key.directory && oldKey.count < newKey.count
                let sameParents = shared == 0 || zip(bytes[previous.original.range].split(separator: 47),
                                                     bytes[current.original.range].split(separator: 47))
                    .prefix(shared).allSatisfy({ $0.elementsEqual($1) })
                guard !duplicate, !fileIsParent, sameParents else {
                    let name = String(decoding: bytes[current.original.range], as: UTF8.self)
                    throw ArchiveError.tool("ZIP 条目路径冲突：\(name)")
                }
            }
        }
    }

    private static func selectedMembers(_ paths: [String], in plan: Plan, jobID: UUID?) throws -> IndexSet {
        if paths.isEmpty { return IndexSet(integersIn: plan.members.indices) }
        var selected = IndexSet()
        let requested = Set(paths)
        var unmatched = requested
        for (index, member) in plan.members.enumerated() {
            try TaskRegistry.checkCancellation(jobID)
            if requested.contains(member.path) {
                unmatched.remove(member.path)
                selected.insert(index)
            }
            let bytes = member.path.utf8
            for slash in bytes.indices where bytes[slash] == 47 {
                let parent = String(decoding: bytes[..<slash], as: UTF8.self)
                let directory = parent + "/"
                if requested.contains(parent) || requested.contains(directory) {
                    unmatched.remove(parent)
                    unmatched.remove(directory)
                    selected.insert(index)
                }
            }
        }
        if let path = paths.first(where: { unmatched.contains($0) }) {
            throw ArchiveError.tool("ZIP 中未找到「\(path)」")
        }
        return selected
    }

    static func extract(_ plan: Plan, from archive: URL, selecting paths: [String], to destination: URL,
                        onConflict: ArchiveConflictPolicy, jobID: UUID?,
                        onProgress: (@Sendable (Double) -> Void)?) throws -> Int {
        let allBytes = plan.members.reduce(Int64(0)) { $0 + Int64($1.size) }
        try ArchiveService.validateExpansion(total: Double(allBytes), compressedSize: plan.version.st_size)
        let selected = try selectedMembers(paths, in: plan, jobID: jobID)
        let skipped = try ExtractionStage.extract(into: destination, jobID: jobID, onConflict: onConflict) { stage in
            var directories: [(URL, Member)] = []
            var written: Int64 = 0
            var reportedPercent: Int64 = 0
            let total = paths.isEmpty ? allBytes : selected.reduce(Int64(0)) { $0 + Int64(plan.members[$1].size) }
            for index in selected {
                try TaskRegistry.checkCancellation(jobID)
                let member = plan.members[index]
                let output = stage.appendingPathComponent(member.path)
                try ArchivePathGuard.validateContained(output, within: stage)
                if member.isDirectory {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    // 目录通常没有数据，Deflate 空流也经过 CRC 校验。
                    try InProcessArchive.readZIPMember(member, source: plan.source, to: nil,
                                                       jobID: jobID, progress: { _ in })
                    directories.append((output, member))
                } else {
                    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard fd >= 0 else { throw ArchiveError.unsafePath(member.path) }
                    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    try InProcessArchive.readZIPMember(member, source: plan.source, to: file,
                                                       jobID: jobID) { bytes in
                        guard let onProgress, total > 0 else { return }
                        let percent = (written + bytes) * 100 / total
                        if percent > reportedPercent, percent < 100 {
                            reportedPercent = percent
                            onProgress(Double(percent) / 100)
                        }
                    }
                    try file.close()
                    try applyMetadata(member, to: output)
                }
                written += Int64(member.size)
            }
            for (url, member) in directories.sorted(by: { $0.0.path.count > $1.0.path.count }) {
                try applyMetadata(member, to: url)
            }
            try plan.checkVersion(archive)
        }
        onProgress?(1)
        return skipped
    }

    private static func applyMetadata(_ member: Member, to output: URL) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: member.permissions]
        if let date = member.date { attributes[.modificationDate] = date }
        try FileManager.default.setAttributes(attributes, ofItemAtPath: output.path)
    }

    private static func dosDate(_ date: UInt16, time: UInt16) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: Int(date >> 9) + 1980,
                                                   month: Int(date >> 5 & 15), day: Int(date & 31),
                                                   hour: Int(time >> 11), minute: Int(time >> 5 & 63),
                                                   second: Int(time & 31) * 2))
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        (0..<8).reduce(UInt32(value)) { crc, _ in (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
    }

    private static func crc32(_ bytes: Data) -> UInt32 {
        ~bytes.reduce(UInt32.max) { crc, byte in
            crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
        }
    }

    private static func invalidMetadata() -> ArchiveError {
        .tool("ZIP 中央目录、本地头或 Unicode 路径元数据不一致")
    }

    private static func read(_ source: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            guard let address = buffer.baseAddress else { throw invalidMetadata() }
            var filled = 0
            while filled < count {
                let received = pread(source.fileDescriptor, address.advanced(by: filled), count - filled,
                                     off_t(offset) + off_t(filled))
                if received < 0, errno == EINTR { continue }
                guard received > 0 else { throw invalidMetadata() }
                filled += received
            }
        }
        return data
    }
}

private extension Data {
    func zip16(_ index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }

    func zip32(_ index: Int) -> UInt32 {
        UInt32(zip16(index)) | UInt32(zip16(index + 2)) << 16
    }
}
