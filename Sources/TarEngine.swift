// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation

/// 系统 bsdtar（libarchive 3.7）
enum Tar {
    static let binary = "/usr/bin/tar"

    @discardableResult
    static func run(_ args: [String], cwd: URL? = nil, jobID: UUID? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = cwd }

        var env = ProcessInfo.processInfo.environment
        env["LANG"] = "en_US.UTF-8"
        env["LC_ALL"] = "en_US.UTF-8"
        env["COPYFILE_DISABLE"] = "1"
        process.environment = env

        // stderr 写临时文件而不是管道：两个管道顺序读会在错误输出超过缓冲区时互等
        let out = Pipe()
        defer { try? out.fileHandleForReading.close() }
        let errFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("rrzip-stderr-\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: errFile.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        defer { try? FileManager.default.removeItem(at: errFile) }
        let errHandle = try FileHandle(forWritingTo: errFile)
        var errClosed = false
        defer { if !errClosed { try? errHandle.close() } }

        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = errHandle
        try process.run()
        if let jobID { TaskRegistry.begin(process, for: jobID) }
        defer { if let jobID { TaskRegistry.endProcess(process, for: jobID) } }

        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let wasCancelled = jobID.map { TaskRegistry.wasCancelled($0) } ?? false
        try? errHandle.close()
        errClosed = true
        let errData = (try? Data(contentsOf: errFile)) ?? Data()

        // 主动取消也会让退出码非 0，先把它和真正的失败分开
        if wasCancelled { throw ArchiveError.cancelled }

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0
            || stderr.lowercased().contains("incorrect passphrase")
            || stderr.lowercased().contains("error exit delayed") {
            let reason = stderr.isEmpty ? stdout : stderr
            throw ArchiveError.tool(reason.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return stdout
    }

    static func list(_ archive: URL, passphrase: String? = nil) throws -> [ArchiveEntry] {
        var args: [String] = []
        if let passphrase, !passphrase.isEmpty { args += ["--passphrase", passphrase] }
        args += ["-tvf", archive.path]

        let raw: String
        do {
            raw = try run(args)
        } catch let ArchiveError.tool(message) {
            if looksEncrypted(message) { throw ArchiveError.needsPassword }
            throw ArchiveError.tool(message)
        }

        var entries: [ArchiveEntry] = []
        let now = Date()
        for line in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let entry = parse(String(line), now: now) else { continue }
            entries.append(entry)
        }
        return entries
    }

    static func looksEncrypted(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("passphrase")
            || lower.contains("password")
            || lower.contains("encrypted")
            || lower.contains("encryption")
    }

    private static let listingRegex = try! NSRegularExpression(
        pattern: #"^([bcdhlprswxstST?-]{10}[+@.]?)\s+\S+\s+\S+\s+\S+\s+(\d+(?:\s*,\s*\d+)?)\s+([A-Za-z]{3}\s+\d+\s+(?:\d{4}|\d{1,2}:\d{2}))\s+(.*)$"#
    )
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                 "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    static func parse(_ line: String, now: Date = Date()) -> ArchiveEntry? {
        guard let match = listingRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let modeRange = Range(match.range(at: 1), in: line),
              let sizeRange = Range(match.range(at: 2), in: line),
              let dateRange = Range(match.range(at: 3), in: line),
              let pathRange = Range(match.range(at: 4), in: line)
        else { return nil }

        let mode = String(line[modeRange])
        var pathname = line[pathRange]
        var symlinkTarget: String?
        if mode.hasPrefix("l"), let arrow = pathname.range(of: " -> ") {
            symlinkTarget = decodeEscapes(String(pathname[arrow.upperBound...]))
            pathname = pathname[..<arrow.lowerBound]
        } else if mode.hasPrefix("h"), let link = pathname.range(of: " link to ") {
            pathname = pathname[..<link.lowerBound]
        }
        let path = decodeEscapes(String(pathname))
        guard !path.isEmpty else { return nil }
        let modified = String(line[dateRange])
        return ArchiveEntry(path: path, size: Int64(line[sizeRange]) ?? 0, modified: modified,
                            mode: mode, modifiedDate: parseDate(modified, now: now),
                            symlinkTarget: symlinkTarget)
    }

    private static func parseDate(_ raw: String, now: Date) -> Date? {
        let fields = raw.split(whereSeparator: \.isWhitespace)
        guard fields.count == 3, let month = months.firstIndex(of: String(fields[0])),
              let day = Int(fields[1]) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        if let year = Int(fields[2]) {
            return calendar.date(from: DateComponents(year: year, month: month + 1, day: day))
        }
        let time = fields[2].split(separator: ":")
        guard time.count == 2, let hour = Int(time[0]), let minute = Int(time[1]) else { return nil }
        var parts = DateComponents(year: calendar.component(.year, from: now), month: month + 1,
                                   day: day, hour: hour, minute: minute)
        guard let date = calendar.date(from: parts) else { return nil }
        // bsdtar 对最近的条目省略年份，年初列上一年末的日期时需要回拨一年。
        if date.timeIntervalSince(now) > 24 * 60 * 60, let year = parts.year {
            parts.year = year - 1
            return calendar.date(from: parts)
        }
        return date
    }

    /// bsdtar 在非 UTF-8 locale 下会把非 ASCII 字节打印成 \NNN 八进制转义
    static func decodeEscapes(_ input: String) -> String {
        guard input.contains("\\") else { return input }
        var out: [UInt8] = []
        let chars = Array(input)
        var index = 0
        func octal(_ c: Character) -> Bool { c >= "0" && c <= "7" }
        while index < chars.count {
            if chars[index] == "\\", index + 3 < chars.count,
               octal(chars[index + 1]), octal(chars[index + 2]), octal(chars[index + 3]),
               let byte = UInt8(String(chars[(index + 1)...(index + 3)]), radix: 8) {
                out.append(byte)
                index += 4
                continue
            }
            out.append(contentsOf: String(chars[index]).utf8)
            index += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func extract(_ archive: URL, entries: [String], to destination: URL,
                        passphrase: String? = nil, keepExisting: Bool = false,
                        jobID: UUID? = nil) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var args: [String] = []
        if let passphrase, !passphrase.isEmpty { args += ["--passphrase", passphrase] }
        // 目标已存在同名文件时默认覆盖；keepExisting 走 bsdtar 的跳过语义
        if keepExisting { args.append("--keep-old-files") }
        for entry in entries { try ArchivePathGuard.validateRelative(entry) }
        args += ["-xf", archive.path, "-C", destination.path]
        if !entries.isEmpty {
            args.append("--")
            args.append(contentsOf: entries)
        }
        do {
            try run(args, jobID: jobID)
        } catch let ArchiveError.tool(message) where looksEncrypted(message) {
            throw ArchiveError.needsPassword
        }
    }

    static func create(at output: URL, from items: [URL], format: String,
                       gzipLevel: Int? = nil, jobID: UUID? = nil) throws {
        var args: [String] = []
        switch format {
        case "zip": args = ["-a", "-cf", output.path]
        case "tar": args = ["-cf", output.path]
        case "tgz": args = ["-czf", output.path]
        default: throw ArchiveError.unsupported(format)
        }
        if format == "tgz", let gzipLevel {
            args += ["--options", "gzip:compression-level=\(gzipLevel)"]
        }
        guard let first = items.first else { throw ArchiveError.tool("没有要压缩的内容") }

        // 以第一项的父目录为工作目录、传相对名。
        // 直接传绝对路径的话，包内会存成 Users/xxx/Documents/foo/…，
        // 解压出来凭空多出好几层；用户看到的就是「压出来的包是坏的」。
        let parent = first.deletingLastPathComponent()
        let relatives = items.map { item -> String in
            item.deletingLastPathComponent().path == parent.path
                ? ArchivePathGuard.guardTarOperand(item.lastPathComponent)
                : item.path   // 跨目录的少数情况退回绝对路径，至少不丢内容
        }
        args.append("--")
        args.append(contentsOf: relatives)
        try run(args, cwd: parent, jobID: jobID)
    }

    /// 用系统 ditto 打 zip。单源压缩走这条路：
    /// tar 的 zip 实现只 store（不压缩），1.3 GB 的目录压完还是 1.3 GB；
    /// ditto 走 deflate，而且 `--keepParent` 天然只保留源文件名，不会带绝对路径。
    ///
    /// 它是真进程，所以也要登记归属：没有 7zz 的机器上这是唯一的 ZIP 路径，
    /// 不登记的话「取消」按下去什么都不会发生。
    static func createZip(at output: URL, from item: URL, jobID: UUID? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent",
                             "--", item.path, output.path]

        var env = ProcessInfo.processInfo.environment
        env["COPYFILE_DISABLE"] = "1"
        process.environment = env

        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe

        try process.run()
        if let jobID { TaskRegistry.begin(process, for: jobID) }

        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let wasCancelled = jobID.map { TaskRegistry.wasCancelled($0) } ?? false
        if let jobID { TaskRegistry.endProcess(process, for: jobID) }

        // 被取消时 ditto 的退出码也是非 0，得先分辨出来，
        // 否则用户点「取消」会收到一条「压缩失败」的错误框
        if wasCancelled { throw ArchiveError.cancelled }

        guard process.terminationStatus == 0 else {
            let message = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ArchiveError.tool(message.isEmpty ? "压缩失败：\(item.lastPathComponent)" : message)
        }
    }
}
