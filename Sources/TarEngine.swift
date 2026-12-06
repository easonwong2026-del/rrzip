// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Darwin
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

    private static func isModeChar(_ b: UInt8) -> Bool {
        switch b {
        case 0x62, 0x63, 0x64, 0x68, 0x6C, 0x70, 0x72, 0x73, 0x77, 0x78, 0x74, // b c d h l p r s w x t
             0x53, 0x54, 0x3F, 0x2D: // S T ? -
            return true
        default:
            return false
        }
    }

    private static func isSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0B || b == 0x0C
    }

    private static func parseMonth(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8) -> Int? {
        let code = (UInt32(b0) << 16) | (UInt32(b1) << 8) | UInt32(b2)
        switch code {
        case 0x4A616E: return 1  // Jan
        case 0x466562: return 2  // Feb
        case 0x4D6172: return 3  // Mar
        case 0x417072: return 4  // Apr
        case 0x4D6179: return 5  // May
        case 0x4A756E: return 6  // Jun
        case 0x4A756C: return 7  // Jul
        case 0x417567: return 8  // Aug
        case 0x536570: return 9  // Sep
        case 0x4F6374: return 10 // Oct
        case 0x4E6F76: return 11 // Nov
        case 0x446563: return 12 // Dec
        default: return nil
        }
    }

    private static func daysFromCivil(year y0: Int, month m: Int, day d: Int) -> Int64 {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return Int64(era * 146_097 + doe - 719_468)
    }

    private static func civilYearFromDays(_ z0: Int64) -> Int {
        let z = z0 + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let m = mp + (mp < 10 ? 3 : -9)
        return Int(y + (m <= 2 ? 1 : 0))
    }

    private static func isValidCivilDate(year: Int, month: Int, day: Int) -> Bool {
        guard month >= 1 && month <= 12 && day >= 1 else { return false }
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            maxDay = leap ? 29 : 28
        default: return false
        }
        return day <= maxDay
    }

    private static func makeLocalDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, tz: TimeZone) -> Date? {
        guard year >= 1583, isValidCivilDate(year: year, month: month, day: day), hour <= 23, minute <= 59 else {
            return Calendar(identifier: .gregorian).date(from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute
            ))
        }
        let utcGuess = daysFromCivil(year: year, month: month, day: day) * 86_400
            + Int64(hour * 3600 + minute * 60)
        let off1 = Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: Double(utcGuess))))
        let candidate = utcGuess - off1
        let off2 = Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: Double(candidate))))
        if off1 == off2,
           Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: Double(candidate - 7200)))) == off2,
           Int64(tz.secondsFromGMT(for: Date(timeIntervalSince1970: Double(candidate + 7200)))) == off2 {
            return Date(timeIntervalSince1970: Double(candidate))
        }
        return Calendar(identifier: .gregorian).date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute
        ))
    }

    /// 单遍 UTF-8 解析 `bsdtar -tvf` 单行输出，替代每行 NSRegularExpression 与重复 Calendar 构造。
    static func parse(_ line: String, now: Date = Date()) -> ArchiveEntry? {
        func parseBuffer(_ buf: UnsafeBufferPointer<UInt8>) -> ArchiveEntry? {
            let n = buf.count
            guard n >= 12 else { return nil }
            // 1. 权限字段：[bcdhlprswxstST?-]{10}[+@.]?
            for i in 0..<10 {
                if !isModeChar(buf[i]) { return nil }
            }
            var pos = 10
            if pos < n && (buf[pos] == 0x2B || buf[pos] == 0x40 || buf[pos] == 0x2E) {
                pos += 1
            }
            let modeEnd = pos

            @inline(__always)
            func skipSpaces() -> Bool {
                let start = pos
                while pos < n && isSpace(buf[pos]) { pos += 1 }
                return pos > start
            }
            @inline(__always)
            func skipToken() -> Bool {
                let start = pos
                while pos < n && !isSpace(buf[pos]) { pos += 1 }
                return pos > start
            }

            // 跳过 links / user / group 三列
            guard skipSpaces(), skipToken(), skipSpaces(), skipToken(), skipSpaces(), skipToken(), skipSpaces() else {
                return nil
            }

            // 2. 大小字段：\d+(?:\s*,\s*\d+)?
            let sizeStart = pos
            var sizeVal: Int64 = 0
            var sizeOverflow = false
            while pos < n && buf[pos] >= 48 && buf[pos] <= 57 {
                let (m, o1) = sizeVal.multipliedReportingOverflow(by: 10)
                let (a, o2) = m.addingReportingOverflow(Int64(buf[pos] - 48))
                if o1 || o2 { sizeOverflow = true } else { sizeVal = a }
                pos += 1
            }
            guard pos > sizeStart else { return nil }
            var isDevicePair = false
            let afterFirstDigits = pos
            var look = pos
            while look < n && isSpace(buf[look]) { look += 1 }
            if look < n && buf[look] == 0x2C { // ','
                look += 1
                while look < n && isSpace(buf[look]) { look += 1 }
                let minorStart = look
                while look < n && buf[look] >= 48 && buf[look] <= 57 { look += 1 }
                if look > minorStart {
                    isDevicePair = true
                    pos = look
                } else {
                    pos = afterFirstDigits
                }
            }
            guard skipSpaces() else { return nil }

            // 3. 日期字段：[A-Za-z]{3}\s+\d+\s+(?:\d{4}|\d{1,2}:\d{2})
            let dateStart = pos
            guard pos + 3 <= n else { return nil }
            let b0 = buf[pos], b1 = buf[pos + 1], b2 = buf[pos + 2]
            @inline(__always) func isAlpha(_ b: UInt8) -> Bool {
                (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            }
            guard isAlpha(b0) && isAlpha(b1) && isAlpha(b2) else { return nil }
            let month = parseMonth(b0, b1, b2)
            pos += 3
            guard skipSpaces() else { return nil }
            let dayStart = pos
            var day = 0
            var dayOverflow = false
            while pos < n && buf[pos] >= 48 && buf[pos] <= 57 {
                let (m, o1) = day.multipliedReportingOverflow(by: 10)
                let (a, o2) = m.addingReportingOverflow(Int(buf[pos] - 48))
                if o1 || o2 { dayOverflow = true } else { day = a }
                pos += 1
            }
            guard pos > dayStart, skipSpaces() else { return nil }
            let ytStart = pos
            var firstNum = 0
            while pos < n && buf[pos] >= 48 && buf[pos] <= 57 {
                if pos - ytStart >= 4 { return nil }
                firstNum = firstNum * 10 + Int(buf[pos] - 48)
                pos += 1
            }
            let firstDigits = pos - ytStart
            var parsedYear: Int?
            var parsedHour: Int?
            var parsedMin: Int?
            if pos < n && buf[pos] == 0x3A { // ':'
                guard firstDigits == 1 || firstDigits == 2 else { return nil }
                pos += 1
                let minStart = pos
                var minute = 0
                while pos < n && buf[pos] >= 48 && buf[pos] <= 57 {
                    if pos - minStart >= 2 { return nil }
                    minute = minute * 10 + Int(buf[pos] - 48)
                    pos += 1
                }
                guard pos - minStart == 2 else { return nil }
                parsedHour = firstNum
                parsedMin = minute
            } else {
                guard firstDigits == 4 else { return nil }
                parsedYear = firstNum
            }
            let dateEnd = pos
            guard skipSpaces() else { return nil }

            // 4. 路径（以及软链/硬链目标）
            let pathStart = pos
            let mode = String(decoding: buf[0..<modeEnd], as: UTF8.self)
            var rawPath = String(decoding: buf[pathStart..<n], as: UTF8.self)
            var symlinkTarget: String?
            if buf[0] == 0x6C, let arrow = rawPath.range(of: " -> ") { // 'l'
                symlinkTarget = decodeEscapes(String(rawPath[arrow.upperBound...]))
                rawPath = String(rawPath[..<arrow.lowerBound])
            } else if buf[0] == 0x68, let link = rawPath.range(of: " link to ") { // 'h'
                rawPath = String(rawPath[..<link.lowerBound])
            }
            let path = decodeEscapes(rawPath)
            guard !path.isEmpty else { return nil }

            let modified = String(decoding: buf[dateStart..<dateEnd], as: UTF8.self)
            var modifiedDate: Date?
            if let month, !dayOverflow {
                let tz = NSTimeZone.default
                if let year = parsedYear {
                    modifiedDate = makeLocalDate(year: year, month: month, day: day, hour: 0, minute: 0, tz: tz)
                } else if let hour = parsedHour, let minute = parsedMin {
                    let nowLocalSec = Int64(floor(now.timeIntervalSince1970)) + Int64(tz.secondsFromGMT(for: now))
                    let nowDays = nowLocalSec >= 0 ? (nowLocalSec / 86_400) : ((nowLocalSec - 86_399) / 86_400)
                    let currentYear = civilYearFromDays(nowDays)
                    if let candidate = makeLocalDate(year: currentYear, month: month, day: day,
                                                     hour: hour, minute: minute, tz: tz) {
                        if candidate.timeIntervalSince(now) > 24 * 60 * 60 {
                            modifiedDate = makeLocalDate(year: currentYear - 1, month: month, day: day,
                                                         hour: hour, minute: minute, tz: tz)
                        } else {
                            modifiedDate = candidate
                        }
                    }
                }
            }

            return ArchiveEntry(
                path: path,
                size: (isDevicePair || sizeOverflow) ? 0 : sizeVal,
                modified: modified,
                mode: mode,
                modifiedDate: modifiedDate,
                symlinkTarget: symlinkTarget
            )
        }

        if let result = line.utf8.withContiguousStorageIfAvailable(parseBuffer) {
            return result
        }
        let contiguous = Array(line.utf8)
        return contiguous.withUnsafeBufferPointer(parseBuffer)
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
