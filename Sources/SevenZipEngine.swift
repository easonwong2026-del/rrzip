// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import Foundation
import os

/// 应用内附带的 7-Zip 26.05（arm64）
/// 负责：创建 7z / 加密 / 分卷；以及 libarchive 读不了的加密头 7z
enum SevenZip {
    /// 依次尝试：主 bundle 的 Resources、以及「自己是 appex」时上级 app 的 Resources。
    /// 快捷查看和访达扩展里 `Bundle.main` 指向扩展自身，7zz 不在扩展包里；
    /// 这两条候选路径让三个 target 共用一份实现，不必各自注入。
    private static let candidates: [URL] = {
        var list: [URL] = []
        if let resources = Bundle.main.resourceURL {
            list.append(resources.appendingPathComponent("7zz"))
        }
        // <app>/Contents/PlugIns/<ext>.appex → <app>/Contents/Resources/7zz
        list.append(
            Bundle.main.bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/7zz")
        )
        return list
    }()

    /// 找一次就记住：每次解压都 stat 两个路径没必要。
    /// 两个扩展（快速查看 / 访达）是沙盒进程，spawn 包内 7zz 会被系统拒绝，
    /// 编译时用 ARCHIVE_EXTENSION 直接返回 nil，让 ArchiveService 只用 libarchive。
    /// zip / tar / rar / 非加密 7z 都读得动；dmg、加密 7z 在扩展里会明确报错，
    /// 而不是「菜单点了没反应」。
    private static let resolved: URL? = {
        #if ARCHIVE_EXTENSION
        return nil
        #else
        return candidates.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
        #endif
    }()

    static var binary: URL? { resolved }

    static var isAvailable: Bool { binary != nil }

    private static let percentRegex = try? NSRegularExpression(pattern: #"(\d{1,3})%"#)
    private static let diagnosticBufferLimit = 65_536

    /// 测试用：按顺序保留最近 64 次 7zz 启动的脱敏参数，用来证明拦截发生在启动之前。
    private static let testingLaunches = OSAllocatedUnfairLock(initialState: [[String]]())
    static var launchLog: [[String]] { testingLaunches.withLock { $0 } }
    static func clearLaunchLog() {
        testingLaunches.withLock { $0 = [] }
    }

    @discardableResult
    static func run(_ args: [String], cwd: URL? = nil,
                    jobID: UUID? = nil,
                    captureOutput: Bool = true,
                    includeStdoutOnError: Bool = false,
                    onProgress: ((Double) -> Void)? = nil) throws -> String {
        guard let binary else { throw ArchiveError.engineUnavailable }
        let process = Process()
        process.executableURL = binary

        var fullArgs = args
        if onProgress != nil {
            // -bsp1：把百分比进度从 stderr 挪到 stdout，才和普通输出分得开
            fullArgs.insert("-bsp1", at: 1)
        }
        process.arguments = fullArgs
        if let cwd { process.currentDirectoryURL = cwd }
        let redactedArgs = fullArgs.map { argument in
            // 按字节识别 ASCII 开关，覆盖以组合字符开头的口令。
            let bytes = argument.utf8
            return bytes.starts(with: "-p".utf8) && bytes.count > 2 ? "-p***" : argument
        }
        testingLaunches.withLock { launches in
            launches.append(redactedArgs)
            if launches.count > 64 { launches.removeFirst(launches.count - 64) }
        }

        var env = ProcessInfo.processInfo.environment
        env["LANG"] = "en_US.UTF-8"
        process.environment = env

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

        // 有进度回调时边读边解析；非列表操作只保留最近 64 KB 用于错误诊断，防止大包进度输出 OOM
        var outData = Data()
        var tail = ""
        let handle = out.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if captureOutput {
                outData.append(chunk)
            } else {
                outData.append(chunk)
                if outData.count > diagnosticBufferLimit {
                    outData = Data(outData.suffix(diagnosticBufferLimit))
                }
            }
            guard onProgress != nil,
                  let text = String(data: chunk, encoding: .utf8) else { continue }
            tail += text
            if let percent = lastPercent(in: tail) { onProgress?(percent) }
            // 只留最后一点文本，避免长任务把内存吃掉
            if tail.count > 200 { tail = String(tail.suffix(80)) }
        }

        process.waitUntilExit()
        let wasCancelled = jobID.map { TaskRegistry.wasCancelled($0) } ?? false
        try? errHandle.close()
        errClosed = true
        let errData = (try? Data(contentsOf: errFile)) ?? Data()

        if wasCancelled { throw ArchiveError.cancelled }

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let stderr = String(data: errData, encoding: .utf8) ?? ""
            let reason = stderr.isEmpty ? stdout : (includeStdoutOnError ? stderr + "\n" + stdout : stderr)
            throw ArchiveError.tool(reason.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return stdout
    }

    /// 取文本里最后一个 `NN%`。
    /// 7zz 用 \b 退格原地刷新进度行，行内会堆着 0%、1%、2%…，按行取会拿到最早的。
    private static func lastPercent(in text: String) -> Double? {
        guard let regex = percentRegex else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last else { return nil }
        return Double(ns.substring(with: last.range(at: 1))).map { $0 / 100 }
    }

    /// 完整读一遍校验。损坏、密码不对都会抛错。
    static func verify(_ archive: URL, password: String? = nil, jobID: UUID? = nil) throws {
        var args = ["t", "-y"]
        if let password, !password.isEmpty { args.append("-p\(password)") }
        args += ["--", archive.path]
        do {
            try run(args, jobID: jobID, captureOutput: false, includeStdoutOnError: true)
        } catch let ArchiveError.tool(message) where looksEncrypted(message, archive: archive) {
            throw ArchiveError.needsPassword
        }
    }

    /// `7zz l -slt` 的块状输出解析
    static func list(_ archive: URL, password: String? = nil, jobID: UUID? = nil) throws -> [ArchiveEntry] {
        var args = ["l", "-slt", "-ba"]
        if let password, !password.isEmpty { args.append("-p\(password)") }
        args += ["--", archive.path]

        let raw: String
        do {
            raw = try run(args, jobID: jobID, includeStdoutOnError: true)
        } catch let ArchiveError.tool(message) where looksEncrypted(message, archive: archive) {
            throw ArchiveError.needsPassword
        }

        return parseList(raw)
    }

    private static func looksEncrypted(_ message: String, archive: URL) -> Bool {
        let archivePrefix = "ERROR: \(archive.path) : "
        return message.split(whereSeparator: \.isNewline).contains { line in
            let diagnostic: Substring
            if line.hasPrefix(archivePrefix) {
                diagnostic = line.dropFirst(archivePrefix.count)
            } else if line.hasPrefix("ERROR: ") {
                diagnostic = line.dropFirst("ERROR: ".count)
            } else {
                diagnostic = line
            }
            let text = diagnostic.trimmingCharacters(in: .whitespaces).lowercased()
            return text.hasPrefix("wrong password") || text.hasPrefix("can not open encrypted archive")
                || text.hasPrefix("cannot open encrypted archive") || text.hasPrefix("enter password")
                || text.hasPrefix("password is required") || text.hasPrefix("encrypted archive")
                || text.hasPrefix("data error in encrypted file") || text.hasPrefix("crc failed in encrypted file")
        }
    }

    static func parseList(_ raw: String) -> [ArchiveEntry] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"

        var entries: [ArchiveEntry] = []
        var current: [String: String] = [:]

        func flush() {
            defer { current = [:] }
            guard let path = current["Path"], !path.isEmpty else { return }
            let attributes = current["Attributes"]
            let posixMode = attributes?.split(whereSeparator: \.isWhitespace).last
                .flatMap { $0.count == 10 ? String($0) : nil }
            let mode = current["Mode"].flatMap { $0.isEmpty ? nil : $0 } ?? posixMode
            let isFolder = current["Folder"] == "+" || mode?.hasPrefix("d") == true
            let size = Int64(current["Size"] ?? "0") ?? 0
            let modified = current["Modified"] ?? ""
            entries.append(ArchiveEntry(
                path: path + (isFolder ? "/" : ""),
                size: isFolder ? 0 : size,
                modified: String(modified.prefix(16)),
                mode: mode ?? (isFolder ? "drwxr-xr-x" : attributes ?? "-rw-r--r--"),
                modifiedDate: formatter.date(from: String(modified.prefix(19))),
                symlinkTarget: (current["Symbolic Link"].flatMap { $0.isEmpty ? nil : $0 }
                    ?? current["Target"]).flatMap { $0.isEmpty ? nil : $0 }
            ))
        }

        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty { flush(); continue }
            guard let range = line.range(of: " = ") else { continue }
            let key = String(line[line.startIndex..<range.lowerBound])
            let value = String(line[range.upperBound...])
            current[key] = value
        }
        flush()
        return entries
    }

    /// listfile 的参数尾段。**必须写在 `--` 之前**：7-Zip 的 `--` 只终止开关解析，
    /// 同时会让 `@file` 退化成普通文件名。实测（26.05）：
    ///   `x -- a.7z @list` 解出 0 个文件、`d -- a.7z @list` 静默不删、
    ///   `a -- a.7z @list` 报 `@list` 不存在。
    /// 条目是从 listfile 读进来的，不会被当成开关，所以这里不需要 `--`；
    /// `-spd` 关掉通配符，条目里的 [ ] * ? 按字面匹配，避免误删 / 误取。
    private static func listTail(_ archive: URL, listFile: URL) -> [String] {
        ["-scsUTF-8", "-spd", archive.path, "@\(listFile.path)"]
    }

    static func extract(_ archive: URL, entries: [String], to destination: URL,
                        password: String? = nil, skipExisting: Bool = false,
                        jobID: UUID? = nil,
                        onProgress: ((Double) -> Void)? = nil) throws {
        for entry in entries { try ArchivePathGuard.validateRelative(entry) }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var args = ["x", "-y"]
        // -aos：已存在的文件跳过，不覆盖
        if skipExisting { args.append("-aos") }
        args.append("-o\(destination.path)")
        if let password, !password.isEmpty { args.append("-p\(password)") }
        var listFile: URL?
        defer {
            if let listFile { try? FileManager.default.removeItem(at: listFile) }
        }
        if !entries.isEmpty {
            let file = try ArchivePathGuard.writeListFile(entries)
            listFile = file
            args += listTail(archive, listFile: file)
        } else {
            args += ["--", archive.path]
        }
        do {
            try run(args, jobID: jobID, captureOutput: false, onProgress: onProgress)
        } catch let ArchiveError.tool(message) {
            let lower = message.lowercased()
            if lower.contains("wrong password")
                || lower.contains("password")
                || lower.contains("encrypted") {
                throw ArchiveError.needsPassword
            }
            throw ArchiveError.tool(message)
        }
    }

    /// format: "zip" | "7z" | "tar"
    static func create(
        at output: URL,
        from items: [URL],
        format: String,
        password: String?,
        volume: String?,
        level: Int? = nil,
        jobID: UUID? = nil,
        onProgress: ((Double) -> Void)? = nil
    ) throws {
        // 7-Zip 按文件基名入包，两个不同目录下的同名文件会直接失败：
        // "Duplicate filename on disk / errno=2"。提前拦成人话，
        // 别让用户对着 errno 发懵——反正这类选择也没法塞进同一个包。
        try ensureUniqueNames(items)

        guard ["zip", "7z", "tar"].contains(format) else {
            throw ArchiveError.unsupported(format)
        }
        if let volume, !volume.isEmpty {
            let validVolume = volume.range(of: #"^\d+[bkmgtBKMGT]?$"#, options: .regularExpression) != nil
            guard validVolume else {
                throw ArchiveError.tool("无效的分卷大小参数：\(volume)")
            }
        }

        var args = ["a", "-t\(format)", "-y"]
        // -mx=0 存而不压，9 是极限；不传则用 7zz 默认（5）
        if let level { args.append("-mx=\(max(0, min(9, level)))") }
        if let password, !password.isEmpty {
            args.append("-p\(password)")
            if format == "zip" { args.append("-mem=AES256") }
            if format == "7z" { args.append("-mhe=on") }
        }
        if let volume, !volume.isEmpty { args.append("-v\(volume)") }
        let listFile = try ArchivePathGuard.writeListFile(items.map(\.path))
        defer { try? FileManager.default.removeItem(at: listFile) }
        args += listTail(output, listFile: listFile)
        try run(args, jobID: jobID, captureOutput: false, onProgress: onProgress)
    }

    /// 不同目录下的同名项：7-Zip 会拒绝，提前给可读的提示。
    /// 同一目录不可能有两个同名文件，所以冲突必然来自跨目录多选。
    /// `create` 与 `add` 共用，原地添加的预检（`InPlaceAddPreflight`）也走这里。
    static func ensureUniqueNames(_ items: [URL]) throws {
        var seen: [String: URL] = [:]
        for item in items {
            let key = item.lastPathComponent.lowercased()
            if let previous = seen[key] {
                throw ArchiveError.tool(
                    "有两个「\(item.lastPathComponent)」在不同目录下：\n"
                    + "\(previous.deletingLastPathComponent().path)\n"
                    + "\(item.deletingLastPathComponent().path)\n"
                    + "请分开压缩，或先改掉其中一个的名字。"
                )
            }
            seen[key] = item
        }
    }

    // MARK: - 原地编辑

    /// 已有包的加密状态：哪些条目是加密的（路径与大小，验密码时挑最小的）、头是否加密。
    private struct EncryptionProbe {
        var encryptedEntries: [(path: String, size: Int64)] = []
        var encryptedHeader = false
    }

    /// 把文件加入归档。`prefix` 非空时放进对应子目录。
    /// 7-Zip 只保留文件基名，所以要落进子目录得先铺一层符号链接再以相对路径写入，
    /// 这样既不改目标内容，也不用复制大文件。
    ///
    /// 加密参数按已有包的实际状态补齐，只能比原来强、不能比原来弱：
    /// - 带密码写入 ZIP 时显式 `-mem=AES256`：新条目不会被降级成 ZipCrypto；
    /// - 7z 的头原本就加密时显式 `-mhe=on`：不把它降级成明文头。原本就是明文头的
    ///   7z 不加——那会把包的属性改掉，不是用户要的；
    /// - 已有包里有加密条目而没给密码：**拒绝写入**。实测 7zz 不会替你拦：加密 ZIP
    ///   里 `a` 不带 `-p` 会把新文件以明文混进去，之后不用密码就能解出它；
    /// - 给了密码时先验一次：头加密的包用密码列一遍目录，否则拿最小的一个加密条目 `t` 一次。
    ///   ZIP 的中央目录不加密，密码错了 7zz 照样 exit 0 并写出「两套密码」的畸形包；
    ///   验不过抛 `needsPassword`，原包不动。
    ///
    /// `formatType`（"zip" / "7z"）给改过名的包显式指定类型，防 7zz 误判。
    /// 没有后缀的已有归档 7zz 根本不能原地更新（`a` 会另建一个 `.7z`，实测 26.05）：
    /// 门禁先拦，这里再兜一层，CLI 直接调也踩不到。
    static func add(_ archive: URL, items: [URL], prefix: String = "", password: String? = nil,
                    formatType: String? = nil) throws {
        guard !items.isEmpty else { return }
        try ensureUniqueNames(items)
        try ArchivePathGuard.validateRelative(prefix, allowEmpty: true)
        if let formatType, !["zip", "7z"].contains(formatType) {
            throw ArchiveError.unsupported(formatType)
        }
        let format = formatType ?? FormatDetector.detect(archive)?.format.sevenZipType
        let secret = password.flatMap { $0.isEmpty ? nil : $0 }
        if FileManager.default.fileExists(atPath: archive.path), archive.pathExtension.isEmpty {
            throw ArchiveError.tool("7-Zip 只能原地更新带后缀的归档，\(archive.lastPathComponent) 没有后缀。\n请先改成 .zip 或 .7z 再添加文件。")
        }

        var base = ["a", "-y"]
        if let formatType { base.append("-t\(formatType)") }

        // 已有的包先问 7zz：有没有加密条目、头是不是加密的（一次 l，不解内容）
        var encryptedHeader = false
        if FileManager.default.fileExists(atPath: archive.path) {
            let probe = try probeEncryption(of: archive)
            encryptedHeader = probe.encryptedHeader
            if probe.encryptedHeader || !probe.encryptedEntries.isEmpty {
                guard let secret else {
                    throw ArchiveError.tool("该压缩包包含加密文件，当前未解锁。请先解压或通过密码解锁后再编辑。")
                }
                try verifyPassword(secret, for: archive, probe: probe)
            }
        } else if secret != nil, format == "7z" {
            encryptedHeader = true     // 新包与 create 对齐
        }
        if let secret {
            base.append("-p\(secret)")
            if format == "zip" { base.append("-mem=AES256") }
            if encryptedHeader { base.append("-mhe=on") }
        }

        // 写入阶段再报加密错误（理论上验过密码就不会）：同样说成 needsPassword，不吐英文原文
        func launch(_ listFile: URL, cwd: URL?) throws {
            do {
                try run(base + listTail(archive, listFile: listFile), cwd: cwd, captureOutput: false)
            } catch let ArchiveError.tool(message) where looksEncrypted(message, archive: archive) {
                throw ArchiveError.needsPassword
            }
        }
        if prefix.isEmpty {
            let listFile = try ArchivePathGuard.writeListFile(items.map(\.path))
            defer { try? FileManager.default.removeItem(at: listFile) }
            try launch(listFile, cwd: nil)
            return
        }

        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("rrzip-add-\(UUID().uuidString)", isDirectory: true)
        let folder = staging.appendingPathComponent(prefix, isDirectory: true)
        try ArchivePathGuard.validateContained(folder, within: staging)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        var relatives: [String] = []
        for item in items {
            try ArchivePathGuard.validateRelative(item.lastPathComponent)
            let target = folder.appendingPathComponent(item.lastPathComponent)
            try ArchivePathGuard.validateContained(target, within: staging)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: item)
            relatives.append(prefix + item.lastPathComponent)
        }
        let listFile = try ArchivePathGuard.writeListFile(relatives)
        defer { try? FileManager.default.removeItem(at: listFile) }
        try launch(listFile, cwd: staging)
    }

    /// 已有包的加密状态：`7zz l -slt -ba -p`（空密码，绝不交互）。
    /// 列得出来 → 头没加密，逐条看 `Encrypted = +`；报加密错误 → 头是加密的（只有 7z 会）。
    /// 只读目录不解内容，多大的包都快。
    private static func probeEncryption(of archive: URL) throws -> EncryptionProbe {
        let raw: String
        do {
            raw = try run(["l", "-slt", "-ba", "-p", "--", archive.path], includeStdoutOnError: true)
        } catch let ArchiveError.tool(message) where looksEncrypted(message, archive: archive) {
            return EncryptionProbe(encryptedEntries: [], encryptedHeader: true)
        }
        var probe = EncryptionProbe()
        var path: String?
        var size: Int64 = 0
        var encrypted = false
        func flush() {
            if encrypted, let path { probe.encryptedEntries.append((path, size)) }
            path = nil
            size = 0
            encrypted = false
        }
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let range = line.range(of: " = ") else { continue }
            let key = String(line[line.startIndex..<range.lowerBound])
            let value = String(line[range.upperBound...])
            switch key {
            case "Path": flush(); path = value
            case "Size": size = Int64(value) ?? 0
            case "Encrypted": encrypted = value == "+"
            default: break
            }
        }
        flush()
        return probe
    }

    /// 先验密码，验不过就不写。头加密的包：拿密码列一遍目录（只解头，不解内容）；
    /// 否则用最小的一个加密条目 `t` 一次，CRC 过了才算对。
    /// 密码不对时 7zz 报 Wrong password / Cannot open encrypted archive / Data Error in encrypted
    /// file，都映射成 needsPassword。
    private static func verifyPassword(_ password: String, for archive: URL,
                                       probe: EncryptionProbe) throws {
        if probe.encryptedHeader {
            do {
                _ = try run(["l", "-slt", "-ba", "-p\(password)", "--", archive.path], captureOutput: false)
            } catch let ArchiveError.tool(message) where looksEncrypted(message, archive: archive) {
                throw ArchiveError.needsPassword
            }
            return
        }
        guard let smallest = probe.encryptedEntries.min(by: { ($0.size, $0.path) < ($1.size, $1.path) }) else { return }
        let listFile = try ArchivePathGuard.writeListFile([smallest.path])
        defer { try? FileManager.default.removeItem(at: listFile) }
        do {
            try run(["t", "-y", "-p\(password)"] + listTail(archive, listFile: listFile),
                    captureOutput: false, includeStdoutOnError: true)
        } catch let ArchiveError.tool(message) where looksEncrypted(message, archive: archive) {
            throw ArchiveError.needsPassword
        }
    }

    /// 从归档里删除条目（路径是包内路径，目录要带结尾斜杠）
    static func remove(_ archive: URL, entries: [String], password: String? = nil) throws {
        guard !entries.isEmpty else { return }
        for entry in entries { try ArchivePathGuard.validateRelative(entry) }
        var args = ["d", "-y"]
        if let password, !password.isEmpty { args.append("-p\(password)") }
        let listFile = try ArchivePathGuard.writeListFile(entries)
        defer { try? FileManager.default.removeItem(at: listFile) }
        args += listTail(archive, listFile: listFile)
        try run(args, captureOutput: false)
    }
}
