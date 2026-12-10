// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Darwin
import Foundation

struct InstallerFixture {
    let root: URL
    let fm = FileManager.default

    func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func app(_ name: String, in directory: URL, version: String = "1.9",
             build: String = "1", packageType: String = "APPL", executableMode: Int = 0o755,
             declaresExecutable: Bool = true, executableName: String = "demo",
             bundleName: String? = nil, displayName: String? = nil, icon: URL? = nil) throws -> URL {
        let app = directory.appendingPathComponent(name, isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        var info: [String: Any] = [
            "CFBundleDisplayName": displayName ?? "测试 \(app.deletingPathExtension().lastPathComponent)",
            "CFBundleIdentifier": "test.rrzip.installer",
            "CFBundleShortVersionString": version, "CFBundleVersion": build,
            "CFBundlePackageType": packageType
        ]
        if let bundleName { info["CFBundleName"] = bundleName }
        if declaresExecutable { info["CFBundleExecutable"] = executableName }
        if let icon {
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            try fm.createDirectory(at: resources, withIntermediateDirectories: true)
            try fm.copyItem(at: icon, to: resources.appendingPathComponent(icon.lastPathComponent))
            info["CFBundleIconFile"] = icon.lastPathComponent
        }
        try plist(info).write(to: contents.appendingPathComponent("Info.plist"))
        let executable = macOS.appendingPathComponent(executableName)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: executableMode], ofItemAtPath: executable.path)
        return app
    }

    /// iOS/iPadOS 在 Mac 上的包装：外层 `.app` 里放 `Wrapper/<name>.app`，
    /// 可执行文件直接位于内层包根目录，`WrappedBundle` 通常是指向它的软链。
    @discardableResult
    func wrappedApp(_ name: String, in directory: URL, version: String = "3.0",
                    identifier: String = "test.rrzip.wrapped", useSymlink: Bool = true,
                    executableMode: Int = 0o755) throws -> URL {
        let outer = directory.appendingPathComponent(name, isDirectory: true)
        let inner = outer.appendingPathComponent("Wrapper", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        let stem = (name as NSString).deletingPathExtension
        try plist(["CFBundlePackageType": "APPL", "CFBundleIdentifier": identifier,
                   "CFBundleShortVersionString": version, "CFBundleVersion": "7",
                   "CFBundleDisplayName": "包裹 \(stem)", "CFBundleExecutable": stem])
            .write(to: inner.appendingPathComponent("Info.plist"))
        let executable = inner.appendingPathComponent(stem)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try fm.setAttributes([.posixPermissions: executableMode], ofItemAtPath: executable.path)
        if useSymlink {
            try fm.createSymbolicLink(atPath: outer.appendingPathComponent("WrappedBundle").path,
                                      withDestinationPath: "Wrapper/\(name)")
        }
        return outer
    }

    func image(_ name: String, from source: URL, fs: String = "HFS+", password: String? = nil) throws -> URL {
        let image = root.appendingPathComponent(name + ".dmg")
        var arguments = ["create", "-fs", fs, "-format", "UDZO", "-srcfolder", source.path,
                         "-volname", "rrzip-\(name)-\(UUID().uuidString.prefix(8))"]
        if password != nil { arguments += ["-encryption", "AES-128", "-stdinpass"] }
        arguments.append(image.path)
        try run("/usr/bin/hdiutil", arguments, input: password.map { Data(($0 + "\0").utf8) })
        return image
    }

    @discardableResult
    func run(_ executable: String, _ arguments: [String], input: Data? = nil) throws -> Data {
        let result = try InstallerProcess.run(executable, arguments, stdin: input)
        guard result.status == 0 else { throw ArchiveError.tool(result.message) }
        return result.stdout
    }

    func detach(_ deviceOrMountPoint: String) {
        do {
            try run("/usr/bin/hdiutil", ["detach", deviceOrMountPoint])
        } catch {
            do { try run("/usr/bin/hdiutil", ["detach", "-force", deviceOrMountPoint]) }
            catch { expect(false, "清理测试挂载", error.localizedDescription) }
        }
    }

    func option(_ destination: URL) -> InstallOptions {
        InstallOptions(destinationDirectory: destination, allowAdminAuthorization: false)
    }

    func localize(_ app: URL, as name: String) throws {
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let locale = Locale.preferredLanguages.first ?? "en"
        try plist([locale: ["CFBundleDisplayName": name]])
            .write(to: resources.appendingPathComponent("InfoPlist.loctable"))
    }

    func alias(at file: URL, to target: URL) throws {
        let data = try target.bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(data, to: file)
    }
}

private func plist(_ dictionary: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
}

private func installerScenario(_ name: String, _ body: (InstallerFixture) throws -> Void) {
    let root = fixtures.appendingPathComponent("installer-" + name, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body(InstallerFixture(root: root))
    } catch {
        expect(false, name, error.localizedDescription)
    }
}

private func expectInstallerFailure(_ name: String, _ matches: (Error) -> Bool, _ operation: () throws -> Void) {
    do {
        try operation()
        expect(false, name, "操作意外成功")
    } catch {
        expect(matches(error), name, error.localizedDescription)
    }
}

private func needsDMGPassword(_ error: Error) -> Bool {
    if case ArchiveError.needsPassword = error { return true }
    return false
}

private func testDMGPlists() {
    installerScenario("DMG plist") { fixture in
        for (encrypted, license) in [(false, false), (true, false), (false, true), (true, true)] {
            let data = try plist(["Format": "UDZO", "Properties": [
                "Encrypted": encrypted, "Software License Agreement": license
            ]])
            let info = try DMGImageInfo.parseImageInfo(data)
            expect(info == DMGImageInfo(isEncrypted: encrypted, hasLicenseAgreement: license, format: "UDZO"),
                   "解析映像属性（加密 \(encrypted)，许可 \(license)）")
        }
        expectInstallerFailure("缺少 Properties 的 plist 被拒绝", { $0 is DMGError }) {
            _ = try DMGImageInfo.parseImageInfo(plist(["Format": "UDZO"]))
        }
        let source = fixture.root.appendingPathComponent("示例.dmg")
        let single = try MountedDMG.parseAttachOutput(
            plist(["system-entities": [["dev-entry": "/dev/disk4s1", "mount-point": "/Volumes/Sample"]]]),
            source: source
        )
        expect(single.source == source && single.deviceNode == "/dev/disk4s1", "单分区无根设备时使用挂载分区")
        expect(single.mountPoint.path == "/Volumes/Sample", "读出单分区挂载路径")
        expect(single.mountPoints.map(\.path) == ["/Volumes/Sample"], "单分区保留一个挂载卷")
        let multiple = try MountedDMG.parseAttachOutput(plist(["system-entities": [
            ["dev-entry": "/dev/disk5"],
            ["dev-entry": "/dev/disk4", "content-hint": "GUID_partition_scheme"],
            ["dev-entry": "/dev/disk4s1"],
            ["dev-entry": "/dev/disk5s1", "mount-point": "/private/tmp/rrzip mount/测试卷"],
            ["dev-entry": "/dev/disk5s2", "mount-point": "/private/tmp/rrzip mount/第二卷"]
        ]]), source: source)
        expect(multiple.deviceNode == "/dev/disk4", "APFS 选择物理根设备用于卸载")
        expect(multiple.mountPoint.path == "/private/tmp/rrzip mount/测试卷", "保留首个嵌套挂载路径与空格")
        expect(multiple.mountPoints.map(\.path)
               == ["/private/tmp/rrzip mount/测试卷", "/private/tmp/rrzip mount/第二卷"],
               "保留全部挂载卷而不只第一个")
        expectInstallerFailure("无挂载卷的 attach 输出被拒绝", { $0 is DMGError }) {
            _ = try MountedDMG.parseAttachOutput(plist(["system-entities": [["dev-entry": "/dev/disk4"]]]),
                                                 source: source)
        }
    }
}

private func testDiskutilDMGPlists() {
    installerScenario("diskutil image plist") { fixture in
        for encrypted in [0, 1] {
            let info = try DMGImageInfo.parseDiskutilInfo(plist([
                "Image Format": "UDZO", "Encryption Info": ["Is Encrypted": encrypted]
            ]))
            expect(info.isEncrypted == (encrypted == 1) && info.format == "UDZO",
                   "diskutil 解析整数加密标记 \(encrypted)")
        }
        for flag in [2 as Any, "1" as Any] {
            expectInstallerFailure("diskutil 拒绝无效加密标记", { $0 is DMGError }) {
                _ = try DMGImageInfo.parseDiskutilInfo(plist([
                    "Image Format": "UDZO", "Encryption Info": ["Is Encrypted": flag]
                ]))
            }
        }
        expectInstallerFailure("diskutil 拒绝缺少映像格式的回执", { $0 is DMGError }) {
            _ = try DMGImageInfo.parseDiskutilInfo(plist(["Encryption Info": ["Is Encrypted": 0]]))
        }
        let mounted = try MountedDMG.parseAttachOutput(plist(["system-entities": [
            ["dev-entry": "disk6", "content-hint": "Apple_APFS_Container"],
            ["dev-entry": "disk5", "content-hint": "GUID_partition_scheme"],
            ["dev-entry": "disk5s1", "content-hint": "Apple_APFS"],
            ["dev-entry": "disk6s1", "mount-point": "/private/tmp/示例 mount/volume"]
        ]]), source: fixture.root)
        expect(mounted.deviceNode == "/dev/disk5" && mounted.mountPoint.path == "/private/tmp/示例 mount/volume",
               "diskutil APFS 回执将裸设备名规范化并选择物理整盘")
        for invalid in [["dev-entry": "disk5s1", "mount-point": "relative/volume"],
                        ["dev-entry": "disk5/../disk6", "mount-point": "/private/tmp/volume"]] {
            expectInstallerFailure("diskutil 拒绝异常挂载回执", { $0 is DMGError }) {
                _ = try MountedDMG.parseAttachOutput(plist(["system-entities": [invalid]]), source: fixture.root)
            }
        }
    }
}

private func testDMGBackendSelection() {
    let attachHelp = Data("--readOnly --nobrowse --mountPoint".utf8)
    expect(DMGSession.detectDiskutilImage(macOSMajorVersion: 27) { executable, arguments, _ in
        (attachHelp, "",
         executable == "/usr/sbin/diskutil" && arguments == ["image", "attach", "--help"] ? 0 : 1)
    }, "按 diskutil 挂载能力选择后端")
    let oldSystemsUseDiskutil = [14, 15].contains { version in
        DMGSession.detectDiskutilImage(macOSMajorVersion: version) { _, _, _ in (attachHelp, "", 0) }
    }
    expect(!oldSystemsUseDiskutil, "macOS 14/15 即使列出新版挂载选项也使用 hdiutil")
    expect(!DMGSession.detectDiskutilImage(macOSMajorVersion: 26) { _, _, _ in
        (Data("diskutil [-v] <verb> <options>".utf8), "", 0)
    }, "返回通用帮助时继续使用 hdiutil")
    expect(!DMGSession.detectDiskutilImage(macOSMajorVersion: 26) { _, _, _ in
        (Data(), "did not recognize verb", 1)
    }, "拒绝 image 子命令时回退到 hdiutil")
    if #available(macOS 27.0, *) {
        expect(DMGSession.supportsDiskutilImage, "macOS 27 提供 diskutil image")
    } else {
        // 运行时允许 macOS 26 上支持相同命令的版本启用新后端。
        expect(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 || !DMGSession.supportsDiskutilImage,
               "macOS 14/15 继续使用 hdiutil")
    }
}

private func testDMGBackendMounts() {
    installerScenario("diskutil backend") { fixture in
        let diskutil = "/usr/sbin/diskutil"
        let hdiutil = "/usr/bin/hdiutil"
        let supportsDiskutil = DMGSession.supportsDiskutilImage
        let source = try fixture.directory("source")
        try Data("volume contents".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("native", from: source, fs: "APFS")
        var commands: [[String]] = []
        let trace: DMGSession.ToolRunner = { tool, arguments, input in
            commands.append([tool] + arguments)
            return try InstallerProcess.run(tool, arguments, stdin: input)
        }
        for preferDiskutil in [false, supportsDiskutil] {
            commands.removeAll()
            let mounted = try DMGSession.mount(image, preferDiskutil: preferDiskutil, run: trace)
            defer { DMGSession.detach(mounted) }
            let root = mounted.mountPoint.deletingLastPathComponent()
            let permissions = try fixture.fm.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int
            let contents = try String(contentsOf: mounted.mountPoint.appendingPathComponent("payload.txt"), encoding: .utf8)
            expect(permissions == 0o700 && contents == "volume contents", "实际后端只通过私有目录读取 APFS")
            var ejectAttempts: [[String]] = []
            DMGSession.markExternalInstallerOpened(mounted)
            DMGSession.detach(mounted, using: { tool, arguments, input in
                if arguments.first == "eject" || arguments.first == "detach" {
                    ejectAttempts.append([tool] + arguments)
                    return (Data(), "busy", 1)
                }
                return try InstallerProcess.run(tool, arguments, stdin: input)
            })
            expect(ejectAttempts == [[preferDiskutil ? diskutil : hdiutil, preferDiskutil ? "eject" : "detach", mounted.deviceNode]]
                   && DMGMountRegistry.shared.contains(source: image), "安装器占用期间两个后端都禁止强制弹出")
            let unmountedButAttached: Bool
            if preferDiskutil {
                try fixture.run(diskutil, ["unmountDisk", mounted.deviceNode])
                unmountedButAttached = fixture.fm.fileExists(atPath: mounted.deviceNode)
            } else {
                unmountedButAttached = false
            }
            expect(unmountedButAttached == preferDiskutil, "diskutil unmountDisk 只卸载文件系统")
            DMGSession.detach(mounted, using: trace)
            let expected = [[hdiutil, "info"]] + (preferDiskutil
                ? [[diskutil, "image", "info"], [diskutil, "image", "attach"], [diskutil, "eject"]]
                : [[hdiutil, "isencrypted"], [hdiutil, "imageinfo"], [hdiutil, "attach"], [hdiutil, "detach"]])
            expect(commands.count == expected.count && zip(commands, expected).allSatisfy { $0.starts(with: $1) },
                   preferDiskutil ? "现代 APFS 流程调用 diskutil 探测、挂载及弹出" : "关闭能力开关后完整走旧后端",
                   "\(commands)")
            expect(!fixture.fm.fileExists(atPath: root.path), "弹出后移除私有父目录")
        }

        let racing = try DMGSession.mount(image, preferDiskutil: supportsDiskutil, run: trace)
        defer { DMGSession.detach(racing) }
        var externallyEjected = false
        DMGSession.detach(racing, using: { tool, arguments, input in
            if let verb = arguments.first, verb == "eject" || verb == "detach" {
                if arguments.count == 3 {
                    try fixture.run(tool, [verb, racing.deviceNode])
                    externallyEjected = true
                    return (Data(), "device already gone", 1)
                }
                return (Data(), "busy", 1)
            }
            return try InstallerProcess.run(tool, arguments, stdin: input)
        })
        expect(externallyEjected && !DMGMountRegistry.shared.contains(source: image)
               && !fixture.fm.fileExists(atPath: racing.mountPoint.deletingLastPathComponent().path),
               "外部在强制卸载期间抢先弹出时移除挂载登记和私有目录")

        commands.removeAll()
        let cancellation = UUID()
        try TaskRegistry.claim(cancellation)
        defer { TaskRegistry.release(cancellation) }
        var cancelledRoot: URL?
        expectInstallerFailure("取消发生在真实 attach 回执返回前时就地弹出", {
            if case ArchiveError.cancelled = $0 { return true }
            return false
        }) {
            _ = try DMGSession.mount(image, jobID: cancellation, preferDiskutil: supportsDiskutil) { tool, args, input in
                let receipt = try trace(tool, args, input)
                if args.first == "attach" || Array(args.prefix(2)) == ["image", "attach"] {
                    let mounted = try MountedDMG.parseAttachOutput(receipt.stdout, source: image)
                    cancelledRoot = mounted.mountPoint.deletingLastPathComponent()
                    TaskRegistry.cancel(cancellation)
                }
                return receipt
            }
        }
        expect(cancelledRoot.map { !fixture.fm.fileExists(atPath: $0.path) } == true
               && !DMGMountRegistry.shared.contains(source: image), "取消后清理真实设备和私有目录")

        var damagedRoot: URL?
        expectInstallerFailure("损坏回执清理私有挂载并报告原错误", { $0 is DMGError }) {
            _ = try DMGSession.mount(image, preferDiskutil: supportsDiskutil) { tool, args, input in
                let receipt = try trace(tool, args, input)
                if (args.first == "attach" || Array(args.prefix(2)) == ["image", "attach"]), receipt.status == 0 {
                    let mounted = try MountedDMG.parseAttachOutput(receipt.stdout, source: image)
                    damagedRoot = mounted.mountPoint.deletingLastPathComponent()
                    return (Data(), "damaged response", 0)
                }
                return receipt
            }
        }
        expect(damagedRoot.map { !fixture.fm.fileExists(atPath: $0.path) } == true,
               "损坏回执清理已经挂载的卷和私有目录")

        let password = "测试 pipe ' $ " + UUID().uuidString
        let encrypted = try fixture.image("encrypted-backend", from: source, password: password)
        var modernPassword: Data?
        let decrypted = try DMGSession.mount(encrypted, password: password, preferDiskutil: supportsDiskutil) {
            tool, args, input in
            if Array(args.prefix(2)) == ["image", "attach"], !args.contains(where: { $0.contains(password) }) {
                modernPassword = input
            }
            return try trace(tool, args, input)
        }
        defer { DMGSession.detach(decrypted) }
        let secret = try String(contentsOf: decrypted.mountPoint.appendingPathComponent("payload.txt"), encoding: .utf8)
        expect(secret == "volume contents" && modernPassword == (supportsDiskutil ? Data(password.utf8) : nil),
               "实际支持的后端解密并读取，diskutil 的密码通过 EOF 结束的 stdin 传入")
        DMGSession.detach(decrypted)
        expect(!fixture.fm.fileExists(atPath: decrypted.mountPoint.deletingLastPathComponent().path),
               "加密后端弹出后清理私有目录")

        let multilinePassword = password + "\r\nsecond line"
        let multiline = try fixture.image("multiline-password", from: source, password: multilinePassword)
        commands.removeAll()
        let unlocked = try DMGSession.mount(multiline, password: multilinePassword, preferDiskutil: supportsDiskutil, run: trace)
        defer { DMGSession.detach(unlocked) }
        expect(commands.last?.starts(with: [hdiutil, "attach"]) == true
               && fixture.fm.fileExists(atPath: unlocked.mountPoint.appendingPathComponent("payload.txt").path),
               "把含换行的真实加密映像交给 hdiutil，完整保留密码")
    }
}

private func testPrivateMountOwnership() {
    installerScenario("private mount ownership") { fixture in
        let input = try fixture.directory("input")
        try Data("private".utf8).write(to: input.appendingPathComponent("file.txt"))
        let image = try fixture.image("ownership", from: input)
        var ownedRoot: URL?
        expectInstallerFailure("操作抛错时仍卸载私有卷", { ($0 as? DMGError) == .noChecksum }) {
            try DMGSession.withMounted(image) { mounted in
                ownedRoot = mounted.mountPoint.deletingLastPathComponent()
                expect(mounted.mountPoints.allSatisfy(DMGSession.isReadOnly), "每个私有卷均通过只读检查")
                expectInstallerFailure("本进程打开的镜像提示关闭对应窗口", {
                    ($0 as? DMGError) == .alreadyOpen
                        && $0.localizedDescription == "此映像已在 rrzip 窗口中打开，请先关闭对应窗口后再试"
                }) {
                    try DMGSession.withMounted(image) { _ in }
                }
                throw DMGError.noChecksum
            }
        }
        expect(ownedRoot.map { !fixture.fm.fileExists(atPath: $0.path) } == true, "操作错误后清理私有目录")
        let external = try fixture.directory("outside-mount")
        func checkExternalMount() throws {
            try fixture.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-mountpoint", external.path, image.path])
            defer { fixture.detach(external.path) }
            expectInstallerFailure("拒绝采用已在外部挂载的卷", { ($0 as? DMGError) == .mountedElsewhere }) {
                try DMGSession.withMounted(image) { _ in }
            }
            var triedToTrash = false
            let allowed = DMGMountRegistry.shared.withUnmountedSource(image) { triedToTrash = true }
            expect(!allowed && !triedToTrash && fixture.fm.fileExists(atPath: external.appendingPathComponent("file.txt").path),
                   "外部挂载保留且不允许回收源文件")
        }
        try checkExternalMount()

        var attachCount = 0
        var cleanupCount = 0
        expectInstallerFailure("混合回执直接报告外部挂载", { ($0 as? DMGError) == .mountedElsewhere }) {
            _ = try DMGSession.mount(image, preferDiskutil: true) { tool, args, input in
                if let index = args.firstIndex(of: "--mountPoint") {
                    attachCount += 1
                    return (try plist(["system-entities": [
                        ["dev-entry": "/dev/disk420", "content-hint": "GUID_partition_scheme"],
                        ["dev-entry": "/dev/disk420s1", "mount-point": args[index + 1]],
                        ["dev-entry": "/dev/disk420s2", "mount-point": external.path]
                    ]]), "", 0)
                }
                if args.first == "attach" || args.first == "detach" || args.first == "eject" {
                    cleanupCount += 1
                    return (Data(), "unexpected tool call", 1)
                }
                return try InstallerProcess.run(tool, args, stdin: input)
            }
        }
        expect(attachCount == 1 && cleanupCount == 0, "外部卷混在回执时不会卸载或换后端")
    }
}

private func testDMGLicenseFallback() {
    installerScenario("diskutil license fallback") { fixture in
        let source = try fixture.directory("source")
        try Data("licensed".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("licensed", from: source)
        let original = try Data(contentsOf: image)
        // 在真实 UDIF 夹具的 XML 资源表加入许可，保留已有块映射。
        var footer = Data(original.suffix(512))
        let (offset, length) = footer.withUnsafeBytes { bytes in
            (Int(UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 216, as: UInt64.self))),
             Int(UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 224, as: UInt64.self))))
        }
        guard var xml = try PropertyListSerialization.propertyList(from: original.subdata(in: offset..<(offset + length)),
                                                                   format: nil) as? [String: Any],
              var resources = xml["resource-fork"] as? [String: Any] else {
            throw DMGError.invalidImage("测试映像缺少 UDIF 资源表")
        }
        let buttons = Data([0, 6, 7]) + Data("English\u{1}A\u{1}D\u{1}P\u{1}S\u{1}M".utf8)
        resources["STR#"] = [["Attributes": "0x0000", "Data": buttons, "ID": 5000, "Name": "English"]]
        resources["TEXT"] = [["Attributes": "0x0000", "Data": Data("Sample SLA".utf8), "ID": 5000, "Name": "English"]]
        resources["LPic"] = [["Attributes": "0x0000", "Data": Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0]),
                              "ID": 5000, "Name": ""]]
        xml["resource-fork"] = resources
        let encoded = try plist(xml)
        withUnsafeBytes(of: UInt64(encoded.count).bigEndian) { footer.replaceSubrange(224..<232, with: $0) }
        try (original.prefix(offset) + encoded + footer).write(to: image)

        let info = try DMGSession.probe(image)
        expect(info.hasLicenseAgreement, "真实 UDIF 许可协议通过旧后端探测")
        expectInstallerFailure("真实许可协议映像拒绝后台挂载", { ($0 as? DMGError) == .hasLicenseAgreement }) {
            let mounted = try DMGSession.mount(image)
            DMGSession.detach(mounted)
        }
        expect(!DMGMountRegistry.shared.contains(source: image), "许可协议预检未登记挂载")
        expectInstallerFailure("校验拒绝带许可协议的镜像", { ($0 as? DMGError) == .hasLicenseAgreement }) {
            try ContainerOperations.verify(image)
        }
        let encrypted = fixture.root.appendingPathComponent("licensed-encrypted.dmg")
        let password = "verify password"
        try fixture.run("/usr/bin/hdiutil", ["convert", image.path, "-format", "UDZO", "-o", encrypted.path,
                                             "-encryption", "AES-128", "-stdinpass"], input: Data((password + "\0").utf8))
        expectInstallerFailure("加密许可协议镜像首先验证密码", needsDMGPassword) {
            try ContainerOperations.verify(encrypted, password: "incorrect")
        }
        expectInstallerFailure("加密许可协议镜像在密码正确后仍拒绝校验", { ($0 as? DMGError) == .hasLicenseAgreement }) {
            try ContainerOperations.verify(encrypted, password: password)
        }
    }
}

private func testDMGMultiPartitionFallback() {
    installerScenario("diskutil multi partition fallback") { fixture in
        let hdiutil = "/usr/bin/hdiutil"
        let diskutil = "/usr/sbin/diskutil"
        let image = fixture.root.appendingPathComponent("two-partitions.dmg")
        let suffix = UUID().uuidString.prefix(8)
        let names = ["rrzip-A-\(suffix)", "rrzip-B-\(suffix)"]
        try fixture.run(hdiutil, ["create", "-size", "48m", "-layout", "GPTSPUD", "-fs", "HFS+",
                                  "-volname", names[0], image.path])
        let receipt = try fixture.run(hdiutil, ["attach", "-nomount", "-nobrowse", "-plist", image.path])
        let info = try PropertyListSerialization.propertyList(from: receipt, format: nil) as? [String: Any]
        let entities = info?["system-entities"] as? [[String: Any]]
        guard let node = entities?.first(where: { $0["content-hint"] as? String == "GUID_partition_scheme" })?["dev-entry"] as? String else {
            throw DMGError.mountFailed("测试映像未返回整盘设备")
        }
        var needsDetach = true
        defer { if needsDetach { fixture.detach(node) } }
        let attachedInfo = try fixture.run(hdiutil, ["info", "-plist"])
        let attachedImages = (try PropertyListSerialization.propertyList(from: attachedInfo, format: nil)
                              as? [String: Any])?["images"] as? [[String: Any]]
        guard attachedImages?.contains(where: { attached in
            guard let path = attached["image-path"] as? String,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath() == image.resolvingSymlinksInPath(),
                  let attachedEntities = attached["system-entities"] as? [[String: Any]] else { return false }
            return attachedEntities.contains { $0["dev-entry"] as? String == node }
        }) == true else {
            throw DMGError.mountFailed("测试映像与整盘设备归属不符")
        }
        let hfsType = "%48465300-0000-11AA-AA11-00306543ECAC%"
        try fixture.run(diskutil, ["partitionDisk", "-noEFI", node, "GPT",
                                  hfsType, "%noformat%", "20m", hfsType, "%noformat%", "0b"])
        for (index, name) in names.enumerated() {
            let slice = "\(node)s\(index + 1)"
            let raw = "/dev/r" + String(slice.dropFirst("/dev/".count))
            try fixture.run("/sbin/newfs_hfs", ["-v", name, raw])
            let point = try fixture.directory("private-volume-\(index)")
            try fixture.run(diskutil, ["mount", "nobrowse", "-mountPoint", point.path, slice])
            try Data(name.utf8).write(to: point.appendingPathComponent("payload.txt"))
            let layout = point.appendingPathComponent(".background", isDirectory: true)
            try fixture.fm.createDirectory(at: layout, withIntermediateDirectories: false)
            try Data(name.utf8).write(to: layout.appendingPathComponent("user.txt"))
            try fixture.fm.createSymbolicLink(atPath: point.appendingPathComponent("Applications").path,
                                              withDestinationPath: "/Applications")
            try fixture.alias(at: point.appendingPathComponent("安装目标"), to: URL(fileURLWithPath: "/Applications"))
            let repo = point.appendingPathComponent("repo", isDirectory: true)
            try fixture.fm.createDirectory(at: repo, withIntermediateDirectories: false)
            try Data(name.utf8).write(to: repo.appendingPathComponent(".env"))
            if index == 1 {
                _ = try fixture.app("Second.app", in: point)
                let deep = point.appendingPathComponent("Utilities/Editors", isDirectory: true)
                try fixture.fm.createDirectory(at: deep, withIntermediateDirectories: true)
                _ = try fixture.app("RRZipFixture.app", in: deep)
            }
        }
        try fixture.run(hdiutil, ["detach", node])
        needsDetach = false
        expectInstallerFailure("可写 DMG 没有校验和时给出明确提示", { ($0 as? DMGError) == .noChecksum }) {
            try ContainerOperations.verify(image)
        }
        var failedRoot: URL?
        var failure: String?
        let supportsDiskutil = DMGSession.supportsDiskutilImage
        let mounted = try DMGSession.mount(image, preferDiskutil: supportsDiskutil) { tool, args, input in
            let result = try InstallerProcess.run(tool, args, stdin: input)
            if Array(args.prefix(2)) == ["image", "attach"], result.status != 0,
               let index = args.firstIndex(of: "--mountPoint") {
                failedRoot = URL(fileURLWithPath: args[index + 1]).deletingLastPathComponent()
                failure = result.message
            }
            return result
        }
        defer { DMGSession.detach(mounted) }
        expect(failedRoot.map { !fixture.fm.fileExists(atPath: $0.path) && failure?.isEmpty == false } ?? !supportsDiskutil,
               "实际多分区映像触发 diskutil 回退并移除失败挂载点")
        let root = mounted.mountPoint.deletingLastPathComponent()
        let contents = try fixture.fm.contentsOfDirectory(atPath: root.path)
        expect(Set(contents) == Set(names), "hdiutil 将两个卷均挂入私有目录")
        expect(mounted.mountPoints.count == 2, "挂载对象保留两个可浏览卷", "\(mounted.mountPoints)")
        MainActor.assumeIsolated {
            let entry = ArchiveEntry(path: "Second.app/", size: 0, modified: "—", mode: "d")
            let first = ArchiveModel()
            let other = ArchiveModel()
            let identity = PayloadCache.SourceIdentity.capture(image)
            for (model, point) in zip([first, other], mounted.mountPoints) {
                let flow = ArchiveInstallFlow(source: image, content: .dmg(DMGVolume(mounted.mounting(point)), .plainFiles))
                model.trail = [.init(archive: image, entries: [entry], engine: .libarchive,
                                     expectedIdentity: identity, installation: flow)]
            }
            let store = ThumbnailStore()
            let keyA = store.key(for: entry, model: first, maxPixel: 128)
            let keyB = store.key(for: entry, model: other, maxPixel: 128)
            expect(keyA != nil && keyB != nil && keyA != keyB && keyA?.identity == keyB?.identity
                   && keyA?.mountPoint != keyB?.mountPoint, "同一真实多分区镜像的同名包按卷隔离媒体缓存")
        }
        let secondPoint = mounted.mountPoints.first { $0.lastPathComponent == names[1] }
        let (contentVolume, plan) = AppInstaller.inspectMountedDMG(in: mounted)
        if case .singleApp(let candidate) = plan {
            expect(contentVolume.mountPoint == secondPoint && candidate.name == "Second.app",
                   "首卷无应用时切换第二卷作为安装与浏览目标")
            let contentEntries = try DMGSession.listEntries(in: contentVolume.mountPoint)
            expect(contentEntries.contains { $0.path == "Second.app/" }, "选中卷的浏览列表包含应用包")
        } else {
            expect(false, "第二分区的应用应被识别")
        }
        DMGSession.detach(mounted)
        let attached = try fixture.run(hdiutil, ["info", "-plist"])
        expect(!fixture.fm.fileExists(atPath: root.path) && attached.range(of: Data(image.lastPathComponent.utf8)) == nil,
               "多分区回退结束后两个卷、设备和私有目录均已清理")
        let fixtureRoot = fixture.root
        try MainActor.assumeIsolated {
            try verifyVolumeSwitching(image: image, names: names, fixture: InstallerFixture(root: fixtureRoot))
        }
        let cli = try fixture.directory("cli")
        let finder = try fixture.directory("finder")
        let batchRoot = try fixture.directory("batch")
        expect(CLI.run(["--extract", image.path, "-o", cli.path]) == 0, "CLI 全卷提取")
        _ = try FinderJobRunner.extract(.init(archive: image, destination: finder, onConflict: .skip), password: nil)
        MainActor.assumeIsolated {
            let batch = BatchRunner(urls: [image], mode: .extract)
            batch.destination = batchRoot
            batch.start()
            expect(waitUntil { !batch.running && batch.jobs.first?.state == .done }, "批量全卷提取")
        }
        for output in [cli, finder, batchRoot.appendingPathComponent("two-partitions")] {
            expect(fixture.fm.fileExists(atPath: output.appendingPathComponent(names[0] + "/.background/user.txt").path)
                   && !fixture.fm.fileExists(atPath: output.appendingPathComponent(names[1] + "/.background").path)
                   && names.allSatisfy { name in
                       fixture.fm.fileExists(atPath: output.appendingPathComponent(name + "/repo/.env").path)
                       && !fixture.fm.fileExists(atPath: output.appendingPathComponent(name + "/安装目标").path)
                       && (try? fixture.fm.destinationOfSymbolicLink(atPath: output.appendingPathComponent(name + "/Applications").path)) == nil
                   },
                   "全卷提取保留数据卷用户内容，跳过安装装饰和两卷快捷方式")
        }
        let listed = try ContainerOperations.list(image, password: nil)
        expect(Set(listed.filter { $0.name == "payload.txt" }.map(\.path)) == Set(names.map { $0 + "/payload.txt" }),
               "按真实卷名区分两卷的同名文件", "\(listed.map(\.path))")
        expect(ContainerOperations.volumeIDs(["Data", "data", "cafe\u{301}", "CAFÉ", "CON.txt", "", "a/b:c\\d"])
               == ["Data", "data-2", "café", "CAFÉ-2", "_CON.txt", "卷6", "a_b_c_d"],
               "卷前缀处理折叠重名、规范化、保留名、空卷名和路径分隔符")
        let target = try fixture.directory("export")
        let existing = target.appendingPathComponent(names[0] + "/payload.txt")
        try fixture.fm.createDirectory(at: existing.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = Data("old".utf8)
        try old.write(to: existing)
        try ContainerOperations.extract(image, entries: [], to: target, password: nil, onConflict: .skip)
        expect(try Data(contentsOf: existing) == old
               && Data(contentsOf: target.appendingPathComponent(names[1] + "/payload.txt")) == Data(names[1].utf8),
               "多卷解压覆盖全部数据并按要求跳过冲突")
        try ContainerOperations.extract(image, entries: [names[0] + "/payload.txt"], to: target,
                                        password: nil, onConflict: .overwrite)
        expect(try Data(contentsOf: existing) == Data(names[0].utf8), "多卷显式覆盖")
        let invalid = fixture.root.appendingPathComponent("invalid-selection")
        expectInstallerFailure("目标卷全部列出并校验后才开始复制", { $0 is ArchiveError }) {
            try ContainerOperations.extract(image, entries: [names[0] + "/payload.txt", names[1] + "/missing"],
                                            to: invalid, password: nil)
        }
        expect(!fixture.fm.fileExists(atPath: invalid.path), "第二卷选择失败时首卷也未复制")
        expectInstallerFailure("无卷信息的暂存项无法在多卷镜像中定位", { $0.localizedDescription.contains("卷信息") }) {
            _ = try ArchiveStash.exportStashItem(StashItem(archive: image, path: "payload.txt", size: 1),
                                                to: target, layout: .original, password: nil)
        }
    }
}

private func testNativeDMGInstall() {
    installerScenario("DMG install") { fixture in
        let initial = try fixture.directory("initial")
        let updated = try fixture.directory("updated")
        let destination = try fixture.directory("Applications")
        let sourceApp = try fixture.app("Example.app", in: initial)
        let nextApp = try fixture.app("Example.app", in: updated, version: "1.10", build: "2")
        try Data("old".utf8).write(to: sourceApp.appendingPathComponent("old-version-only"))
        try Data().write(to: initial.appendingPathComponent(".DS_Store"))
        try fixture.fm.createSymbolicLink(atPath: initial.appendingPathComponent("Applications").path,
                                         withDestinationPath: "/Applications")
        let quarantine = "0083;00000000;rrzip-tests;"
        try fixture.run("/usr/bin/xattr", ["-w", "com.apple.quarantine", quarantine, nextApp.path])
        let image = try fixture.image("example", from: initial)
        let update = try fixture.image("example-update", from: updated, fs: "APFS")
        let info = try DMGSession.probe(image)
        expect(info.format == "UDZO" && !info.isEncrypted && !info.hasLicenseAgreement, "真实 HFS+ 映像预检")
        let mounted = try DMGSession.mount(image)
        defer { DMGSession.detach(mounted) }
        expect(DMGMountRegistry.shared.count == 1, "挂载进入进程注册表")
        let readOnly = try mounted.mountPoint.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly
        expect(readOnly == true, "真实磁盘映像以只读方式挂载")
        let entries = try DMGSession.listEntries(in: mounted.mountPoint)
        expect(entries.contains { $0.path == "Example.app/Contents/MacOS/demo" && $0.size > 0 && $0.modifiedDate != nil },
               "列出映像内应用文件的相对路径、大小与日期", "\(entries.map(\.path))")
        expect(entries.contains { $0.path == "Applications" && $0.symlinkTarget == "/Applications" },
               "浏览仍列出 Applications 软链")
        expect(!entries.contains { $0.path.contains(".DS_Store") || $0.path.hasPrefix(".fseventsd") },
               "浏览过滤系统卷元数据")
        guard case .singleApp(let initialApp) = AppInstaller.inspectMountedDMG(at: mounted.mountPoint) else {
            return expect(false, "真实 HFS+ DMG 识别单应用")
        }
        expect(initialApp.displayName == "测试 Example" && initialApp.bundleIdentifier == "test.rrzip.installer",
               "从挂载应用读取显示名和标识")
        expect(AppInstaller.inspectExistingApp(named: initialApp.name, in: destination) == nil, "安装前没有同名应用")
        expect(AppInstaller.compareVersions(installed: nil, candidate: initialApp) == .freshInstall, "首次安装")
        let installed = try AppInstaller.installApp(from: initialApp.sourceURL, options: fixture.option(destination))
        expect(installed == destination.resolvingSymlinksInPath().appendingPathComponent(initialApp.name, isDirectory: true),
               "应用落盘到目标目录")
        let existing = AppInstaller.inspectExistingApp(named: initialApp.name, in: destination)
        expect(existing?.shortVersion == "1.9" && existing?.bundleVersion == "1", "读取旧版应用版本")
        expect(fixture.fm.isExecutableFile(atPath: installed.appendingPathComponent("Contents/MacOS/demo").path),
               "复制保留可执行权限")

        let mountedUpdate = try DMGSession.mount(update)
        defer { DMGSession.detach(mountedUpdate) }
        expect(DMGMountRegistry.shared.count == 2, "APFS 与 HFS+ 挂载会话独立")
        guard case .singleApp(let newApp) = AppInstaller.inspectMountedDMG(at: mountedUpdate.mountPoint) else {
            return expect(false, "真实 APFS DMG 识别单应用")
        }
        expect(AppInstaller.compareVersions(installed: existing, candidate: newApp) == .upgrade(from: "1.9", to: "1.10"),
               "版本数字段自然排序")
        let mountedAttribute = try fixture.run("/usr/bin/xattr", ["-p", "com.apple.quarantine", newApp.sourceURL.path])
        expect(!String(decoding: mountedAttribute, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               "挂载卷提供有效的 quarantine")
        try AppInstaller.installApp(from: newApp.sourceURL, options: fixture.option(destination))
        let current = AppInstaller.inspectExistingApp(named: initialApp.name, in: destination)
        expect(current?.shortVersion == "1.10" && current?.bundleVersion == "2", "原子替换发布新版本")
        expect(!fixture.fm.fileExists(atPath: installed.appendingPathComponent("old-version-only").path),
               "替换没有混入旧版文件")
        let attribute = try fixture.run("/usr/bin/xattr", ["-p", "com.apple.quarantine", installed.path])
        expect(attribute == mountedAttribute, "替换保留挂载卷上新版应用的 quarantine")
        let remaining = try fixture.fm.contentsOfDirectory(atPath: destination.path)
        expect(remaining == ["Example.app"], "直接安装清理同卷临时目录")
        DMGSession.detach(mountedUpdate)
        expect(!fixture.fm.fileExists(atPath: mountedUpdate.mountPoint.path), "APFS 整盘卸载后挂载点消失")
        expect(DMGMountRegistry.shared.count == 1, "单次卸载注销对应会话")

        let didDetach = DispatchSemaphore(value: 0)
        var lateMountPoint: URL?
        expectInstallerFailure("退出开始后拒绝登记已经 attach 的卷", {
            if case ArchiveError.cancelled = $0 { return true }
            return false
        }) {
            _ = try DMGSession.mount(update, preferDiskutil: DMGSession.supportsDiskutilImage) { tool, arguments, input in
                let result = try InstallerProcess.run(tool, arguments, stdin: input)
                guard arguments.first == "attach" || Array(arguments.prefix(2)) == ["image", "attach"] else {
                    return result
                }
                lateMountPoint = (try? MountedDMG.parseAttachOutput(result.stdout, source: update))?.mountPoint
                DispatchQueue.global(qos: .utility).async {
                    DMGSession.detachAll()
                    didDetach.signal()
                }
                expect(waitUntil(5) { DMGMountRegistry.shared.isClosed }, "退出在 in-flight attach 完成前关闭准入")
                return result
            }
        }
        expect(didDetach.wait(timeout: .now() + 5) == .success, "退出等待在途挂载清理")
        expect(lateMountPoint.map { !fixture.fm.fileExists(atPath: $0.path) } == true, "被拒绝的挂载已就地卸载")
        expect(!fixture.fm.fileExists(atPath: mounted.mountPoint.path), "退出兜底卸载 HFS+")
        expect(DMGMountRegistry.shared.count == 0, "卸载后注册表归零")
        expectInstallerFailure("退出后拒绝新挂载", {
            if case ArchiveError.cancelled = $0 { return true }
            return false
        }) {
            _ = try DMGSession.mount(update)
        }
    }
}

private func testAppBundleVariants() {
    installerScenario("bundle variants") { fixture in
        // 复现 Muse-15.1.dmg：Info.plist 省略 CFBundleExecutable，可执行文件与包同名。
        let museDirectory = try fixture.directory("muse")
        let muse = try fixture.app("Muse.app", in: museDirectory, version: "15.1", build: "15",
                                   declaresExecutable: false, executableName: "Muse", bundleName: "Muse")
        if case .singleApp(let app) = AppInstaller.inspectMountedDMG(at: museDirectory) {
            expect(app.name == "Muse.app" && app.shortVersion == "15.1" && app.displayName == "测试 Muse",
                   "省略 CFBundleExecutable 时按包名回退识别应用")
            expect(app.sourceURL == muse, "回退识别仍指向外层应用包")
        } else {
            expect(false, "省略 CFBundleExecutable 的应用应识别为单应用")
        }

        let emptyDirectory = try fixture.directory("empty-exec")
        let empty = try fixture.app("Empty.app", in: emptyDirectory, declaresExecutable: false,
                                    executableName: "Empty")
        try plist(["CFBundlePackageType": "APPL", "CFBundleExecutable": ""])
            .write(to: empty.appendingPathComponent("Contents/Info.plist"))
        if case .singleApp = AppInstaller.inspectMountedDMG(at: emptyDirectory) {
            expect(true, "空 CFBundleExecutable 按包名回退")
        } else {
            expect(false, "空 CFBundleExecutable 按包名回退")
        }

        let nameDirectory = try fixture.directory("name-fallback")
        _ = try fixture.app("Different.app", in: nameDirectory, declaresExecutable: false,
                            executableName: "Launcher", bundleName: "Launcher")
        if case .singleApp(let app) = AppInstaller.inspectMountedDMG(at: nameDirectory) {
            expect(app.name == "Different.app", "包名回退失败后使用 CFBundleName 定位可执行文件")
        } else {
            expect(false, "CFBundleName 回退应识别应用")
        }

        let missingDirectory = try fixture.directory("missing-exec")
        _ = try fixture.app("Missing.app", in: missingDirectory, declaresExecutable: false,
                            executableName: "Other")
        expect(AppInstaller.inspectMountedDMG(at: missingDirectory) == .plainFiles,
               "缺少可执行文件时仍拒绝应用包")

        let invalidDirectory = try fixture.directory("invalid-exec")
        let invalid = try fixture.app("Invalid.app", in: invalidDirectory, declaresExecutable: false,
                                      executableName: "Invalid")
        try plist(["CFBundlePackageType": "APPL", "CFBundleExecutable": "../Invalid"])
            .write(to: invalid.appendingPathComponent("Contents/Info.plist"))
        expect(AppInstaller.inspectMountedDMG(at: invalidDirectory) == .plainFiles,
               "非法的 CFBundleExecutable 不得回退绕过")

        let questionsDirectory = try fixture.directory("question-type")
        _ = try fixture.app("Question.app", in: questionsDirectory, packageType: "????")
        if case .singleApp = AppInstaller.inspectMountedDMG(at: questionsDirectory) {
            expect(true, "CFBundlePackageType ???? 识别为应用")
        } else {
            expect(false, "CFBundlePackageType ???? 识别为应用")
        }
        for type in ["BNDL", "FMWK", "XPC!"] {
            let directory = try fixture.directory("type-\(type)")
            _ = try fixture.app("Type.app", in: directory, packageType: type)
            expect(AppInstaller.inspectMountedDMG(at: directory) == .plainFiles,
                   "明确非应用包类型 \(type) 仍被拒绝")
        }

        let linkDirectory = try fixture.directory("linked-exec")
        let linked = try fixture.app("Linked.app", in: linkDirectory)
        let linkedExecutable = linked.appendingPathComponent("Contents/MacOS/demo")
        try fixture.fm.removeItem(at: linkedExecutable)
        try fixture.fm.createSymbolicLink(at: linkedExecutable, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        expect(AppInstaller.inspectMountedDMG(at: linkDirectory) == .plainFiles,
               "可执行文件软链逃逸出应用包时拒绝")

        let wrappedDirectory = try fixture.directory("wrapped")
        let wrapped = try fixture.wrappedApp("Wrapped.app", in: wrappedDirectory)
        if case .singleApp(let app) = AppInstaller.inspectMountedDMG(at: wrappedDirectory) {
            expect(app.displayName == "包裹 Wrapped" && app.shortVersion == "3.0"
                   && app.bundleVersion == "7" && app.sourceURL == wrapped,
                   "WrappedBundle 读取内层名称、版本并保留外层安装源")
        } else {
            expect(false, "WrappedBundle 应识别为单应用")
        }

        let wrapperOnlyDirectory = try fixture.directory("wrapper-only")
        _ = try fixture.wrappedApp("WrapperOnly.app", in: wrapperOnlyDirectory, useSymlink: false)
        if case .singleApp(let app) = AppInstaller.inspectMountedDMG(at: wrapperOnlyDirectory) {
            expect(app.name == "WrapperOnly.app", "没有 WrappedBundle 软链时扫描 Wrapper/*.app")
        } else {
            expect(false, "Wrapper/*.app 应识别为单应用")
        }

        let noExecDirectory = try fixture.directory("wrapped-no-exec")
        _ = try fixture.wrappedApp("NoExec.app", in: noExecDirectory, executableMode: 0o644)
        expect(AppInstaller.inspectMountedDMG(at: noExecDirectory) == .plainFiles,
               "WrappedBundle 内层可执行文件缺少执行位时拒绝")

        let outside = try fixture.directory("wrapped-outside")
        _ = try fixture.wrappedApp("Outside.app", in: outside)
        let escapeParent = try fixture.directory("wrapped-escape")
        let escape = escapeParent.appendingPathComponent("Escape.app", isDirectory: true)
        try fixture.fm.createDirectory(at: escape, withIntermediateDirectories: true)
        try fixture.fm.createSymbolicLink(at: escape.appendingPathComponent("WrappedBundle"),
                                          withDestinationURL: outside.appendingPathComponent("Outside.app"))
        expect(AppInstaller.inspectMountedDMG(at: escapeParent) == .plainFiles,
               "WrappedBundle 软链逃逸出外层包时拒绝")

        // 逃逸 WrappedBundle 与合法 Wrapper/ 共存：存在即必须合法，禁止回退。
        let coexistParent = try fixture.directory("wrapped-coexist")
        let coexist = try fixture.wrappedApp("Coexist.app", in: coexistParent)
        try fixture.fm.removeItem(at: coexist.appendingPathComponent("WrappedBundle"))
        try fixture.fm.createSymbolicLink(at: coexist.appendingPathComponent("WrappedBundle"),
                                          withDestinationURL: outside.appendingPathComponent("Outside.app"))
        expect(AppInstaller.inspectMountedDMG(at: coexistParent) == .plainFiles,
               "逃逸 WrappedBundle 与合法 Wrapper 共存时拒绝整包")

        // Wrapper 内合法应用与逃逸软链共存：必须 fail-closed。
        let wrapperEscapeParent = try fixture.directory("wrapper-escape")
        let wrapperEscape = try fixture.wrappedApp("WrapperEscape.app", in: wrapperEscapeParent, useSymlink: false)
        try fixture.fm.createSymbolicLink(at: wrapperEscape.appendingPathComponent("Wrapper/Escape.app"),
                                          withDestinationURL: outside.appendingPathComponent("Outside.app"))
        expect(AppInstaller.inspectMountedDMG(at: wrapperEscapeParent) == .plainFiles,
               "Wrapper 内逃逸软链与合法应用共存时拒绝整包")

        // WrappedBundle 指向自身（"."）：不得被当作合法内层包。
        let selfParent = try fixture.directory("wrapped-self")
        let selfApp = try fixture.wrappedApp("Self.app", in: selfParent, useSymlink: false)
        try fixture.fm.createSymbolicLink(atPath: selfApp.appendingPathComponent("WrappedBundle").path,
                                          withDestinationPath: ".")
        expect(AppInstaller.inspectMountedDMG(at: selfParent) == .plainFiles,
               "WrappedBundle 自引用时拒绝整包")
    }
}

private func testSingleDirectoryWrapperPlan() {
    installerScenario("single wrapper") { fixture in
        let volume = try fixture.directory("volume")
        let payload = try fixture.directory("volume/Payload")
        let app = try fixture.app("Payload.app", in: payload)
        let background = try fixture.directory("volume/.background")
        try Data("bg".utf8).write(to: background.appendingPathComponent("background.png"))
        try Data("x".utf8).write(to: volume.appendingPathComponent("Read Me.txt"))
        if case .singleApp(let candidate) = AppInstaller.inspectMountedDMG(at: volume) {
            expect(candidate.sourceURL == app, "单层包裹目录向下探测一层找到应用")
        } else {
            expect(false, "单层包裹目录应识别为单应用")
        }

        let packagesVolume = try fixture.directory("packages-volume")
        let packageFolder = try fixture.directory("packages-volume/Installer")
        try Data().write(to: packageFolder.appendingPathComponent("Setup.pkg"))
        if case .installerPackages(let urls) = AppInstaller.inspectMountedDMG(at: packagesVolume) {
            expect(urls.map(\.lastPathComponent) == ["Setup.pkg"], "单层包裹目录内的 pkg 也可识别")
        } else {
            expect(false, "单层包裹目录应识别安装包")
        }

        let ambiguous = try fixture.directory("ambiguous")
        _ = try fixture.directory("ambiguous/One")
        let two = try fixture.directory("ambiguous/Two")
        _ = try fixture.app("Two.app", in: two)
        expect(AppInstaller.inspectMountedDMG(at: ambiguous) == .plainFiles,
               "多个同级子目录时不猜测安装载荷")

        // 已被拒收的 .app 不能被当成包裹目录继续向下探测。
        let rejectedParent = try fixture.directory("rejected-app")
        let broken = try fixture.directory("rejected-app/Broken.app")
        _ = try fixture.app("Inner.app", in: broken)
        expect(AppInstaller.inspectMountedDMG(at: rejectedParent) == .plainFiles,
               "拒收的 .app 不会被当作包裹目录穿透")
    }
}

private func testMultiVolumeSelection() {
    installerScenario("multi volume plans") { fixture in
        let source = fixture.root.appendingPathComponent("multi.dmg")
        let first = try fixture.directory("vol1")
        let second = try fixture.directory("vol2")
        try Data("readme".utf8).write(to: first.appendingPathComponent("Read Me.txt"))
        let app = try fixture.app("Second.app", in: second)
        let mounted = MountedDMG(source: source, deviceNode: "/dev/disk42", mountPoints: [first, second])
        expect(mounted.mountPoint == first && mounted.mountPoints == [first, second], "多卷挂载保留返回顺序")
        let (volume, plan) = AppInstaller.inspectMountedDMG(in: mounted)
        if case .singleApp(let candidate) = plan {
            expect(volume.mountPoint == second && candidate.name == "Second.app" && candidate.sourceURL == app,
                   "首卷为普通文件时选用第二卷的应用并同步挂载点")
        } else {
            expect(false, "第二卷的应用应被选中")
        }
        expect(volume == mounted && volume.hashValue == mounted.hashValue, "卷顺序变化不影响挂载对象身份")

        let firstVolume = try fixture.directory("vol-app")
        _ = try fixture.app("First.app", in: firstVolume)
        let both = MountedDMG(source: source, deviceNode: "/dev/disk43", mountPoints: [firstVolume, second])
        let (chosen, chosenPlan) = AppInstaller.inspectMountedDMG(in: both)
        if case .singleApp(let candidate) = chosenPlan {
            expect(chosen.mountPoint == firstVolume && candidate.name == "First.app",
                   "首卷含应用时保持首卷为浏览目标")
        } else {
            expect(false, "首卷应用应优先")
        }
        expect(mounted.mounting(first).mountPoints == mounted.mountPoints, "已经位于首位的卷不改变挂载顺序")
    }
}

private func testDMGHiddenEntriesAndKinds() {
    installerScenario("DMG hidden entries") { fixture in
        let volume = try fixture.directory("volume")
        let background = try fixture.directory("volume/.background")
        try Data("bg".utf8).write(to: background.appendingPathComponent("background.png"))
        let bg = try fixture.directory("volume/.bg")
        try Data("bg".utf8).write(to: bg.appendingPathComponent("bg.png"))
        try Data().write(to: volume.appendingPathComponent(".DS_Store"))
        try Data("icon".utf8).write(to: volume.appendingPathComponent(".VolumeIcon.icns"))
        let app = try fixture.app("Muse.app", in: volume, version: "15.1",
                                  declaresExecutable: false, executableName: "Muse")
        _ = try fixture.directory("volume/Install.pkg")
        _ = try fixture.directory("volume/Support.bundle")
        try Data("flat".utf8).write(to: volume.appendingPathComponent("Flat.pkg"))
        try Data().write(to: app.appendingPathComponent("Contents/.DS_Store"))
        try fixture.fm.createSymbolicLink(atPath: volume.appendingPathComponent("Applications").path,
                                          withDestinationPath: "/Applications")
        try Data("hello".utf8).write(to: volume.appendingPathComponent("说明.txt"))

        let entries = try DMGSession.listEntries(in: volume)
        expect(entries.contains {
            $0.path == "Muse.app/" && $0.kind == .package(.app) && FileKind($0).symbol == "app.fill"
                && $0.previewSizeText == "应用程序" && $0.sizeColumnText == "—"
        },
               "列表把 .app 识别为应用包")
        expect(entries.contains { $0.path == "Install.pkg/" && $0.kind == .package(.installer)
            && $0.previewSizeText == "安装包" && $0.isDirectory }, "目录型 pkg 仍可浏览并显示安装包语义")
        expect(entries.contains { $0.path == "Support.bundle/" && $0.kind == .package(.bundle)
            && $0.previewSizeText == "软件包" }, "bundle 显示软件包语义")
        expect(entries.contains { $0.path == "Flat.pkg" && $0.kind == .regularFile && !$0.isDirectory },
               "扁平 pkg 保持普通文件语义")
        expect(entries.contains { $0.path == "Applications" && FileKind($0).symbol == "link" },
               "列表把符号链接识别为链接")
        let link = entries.first { $0.path == "Applications" }
        expect(link?.kind == .symlink(target: "/Applications") && link?.sizeColumnText == "—"
               && link?.previewSizeText == "—", "符号链接的列表与预览都不显示字节数")
        expect(link?.helpText == "Applications → /Applications", "符号链接悬停提示显示目标")
        expect(link.map { $0.accessibilityDescription.contains("/Applications") } == true,
               "符号链接可访问性描述包含目标而不是大小")
        expect(!entries.contains { $0.path == ".background/background.png" }
               && entries.contains { $0.path == ".bg/bg.png" }
               && entries.contains { $0.path == "Muse.app/Contents/.DS_Store" }
               && entries.allSatisfy { $0.path != ".DS_Store" && $0.path != ".VolumeIcon.icns" },
               "保留用户点文件并排除系统元数据", "\(entries.map(\.path))")
        expect(entries.contains { $0.path == "说明.txt" }, "普通文件仍可见")
    }
}

private func testDMGAliasSizeLimits() {
    installerScenario("DMG alias size limits") { fixture in
        let source = try fixture.directory("source")
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let dataAlias = source.appendingPathComponent("Large Data Alias")
        let resourceAlias = source.appendingPathComponent("Large Resource Alias")
        for alias in [dataAlias, resourceAlias] { try fixture.alias(at: alias, to: applications) }
        let size = 4 * 1024 * 1024 + 1
        do {
            let dataFork = try FileHandle(forWritingTo: dataAlias)
            defer { try? dataFork.close() }
            try dataFork.truncate(atOffset: UInt64(size))
        }
        let resourceFork = Data(repeating: 0xA5, count: size)
        let wroteFork = resourceFork.withUnsafeBytes {
            setxattr(resourceAlias.path, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        guard wroteFork == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let directory = try fixture.directory("source/Flagged")
        let payload = Data("目录内容".utf8)
        try payload.write(to: directory.appendingPathComponent("payload.txt"))
        // FinderInfo 的大端 flags 字段从第 8 字节开始，kIsAlias 为 0x8000。
        var finderInfo = [UInt8](repeating: 0, count: 32)
        finderInfo[8] = 0x80
        guard setxattr(directory.path, "com.apple.FinderInfo", &finderInfo, finderInfo.count, 0, XATTR_NOFOLLOW) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        let image = try fixture.image("aliases", from: source)
        let destination = try fixture.directory("extracted")
        try DMGSession.withMounted(image) { mounted in
            let entries = try DMGSession.listEntries(in: mounted.mountPoint)
            for original in [dataAlias, resourceAlias] {
                let name = original.lastPathComponent
                let url = mounted.mountPoint.appendingPathComponent(name)
                let bytes = original == dataAlias
                    ? try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    : getxattr(url.path, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW)
                let bookmark = try URL.bookmarkData(withContentsOf: url)
                var stale = false
                let target = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                     relativeTo: nil, bookmarkDataIsStale: &stale)
                expect(bytes == size && target.path == "/Applications",
                       "\(name) 在镜像内保留超限文件叉与可解析的 /Applications 书签", "大小 \(bytes ?? -1)")
                expect(entries.first { $0.path == name }?.kind == .alias(target: nil),
                       "\(name) 超限时仍列为替身，但不解析目标")
            }
            let flagged = mounted.mountPoint.appendingPathComponent("Flagged", isDirectory: true)
            let infoSize = getxattr(flagged.path, "com.apple.FinderInfo", &finderInfo, finderInfo.count, 0, XATTR_NOFOLLOW)
            expect(infoSize == finderInfo.count && finderInfo[8] & 0x80 != 0, "真实挂载卷保留目录的 Finder Alias 标记")
            expect(entries.contains { $0.path == "Flagged/" && $0.kind == .directory && $0.mode == "d" },
                   "带替身标记的目录保持目录语义")
            try DMGSession.copyEntries(entries, selecting: [], in: mounted, to: destination, jobID: nil) { _ in }
        }
        let copiedData = destination.appendingPathComponent(dataAlias.lastPathComponent)
        let copiedResource = destination.appendingPathComponent(resourceAlias.lastPathComponent)
        expect((try? copiedData.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size,
               "全量解压保留超过上限的替身数据叉")
        expect(getxattr(copiedResource.path, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW) == size,
               "全量解压保留超过上限的替身资源叉")
        expect((try? Data(contentsOf: destination.appendingPathComponent("Flagged/payload.txt"))) == payload,
               "全量解压保留带替身标记目录的子项")
    }
}

private func testMuseStyleDMGInstall() {
    installerScenario("Muse style DMG") { fixture in
        let source = try fixture.directory("source")
        _ = try fixture.app("Muse.app", in: source, version: "15.1", build: "15",
                            declaresExecutable: false, executableName: "Muse", bundleName: "Muse")
        try Data().write(to: source.appendingPathComponent(".DS_Store"))
        try fixture.fm.createSymbolicLink(atPath: source.appendingPathComponent("Applications").path,
                                          withDestinationPath: "/Applications")
        let image = try fixture.image("Muse-15.1", from: source)
        let mounted = try DMGSession.mount(image)
        defer { DMGSession.detach(mounted) }
        guard case .singleApp(let candidate) = AppInstaller.inspectMountedDMG(at: mounted.mountPoint) else {
            return expect(false, "省略 CFBundleExecutable 的真实 DMG 识别为单应用")
        }
        expect(candidate.name == "Muse.app" && candidate.shortVersion == "15.1"
               && candidate.displayName == "测试 Muse", "真实镜像读取应用名与版本")
        let destination = try fixture.directory("Applications")
        let installed = try AppInstaller.installApp(from: candidate.sourceURL, options: fixture.option(destination))
        expect(fixture.fm.isExecutableFile(atPath: installed.appendingPathComponent("Contents/MacOS/Muse").path),
               "回退识别的应用可正常安装并保留执行权限")
    }
}

private func testWrappedBundleDMGInstall() {
    installerScenario("wrapped DMG") { fixture in
        let source = try fixture.directory("source")
        _ = try fixture.wrappedApp("IOSApp.app", in: source)
        let image = try fixture.image("wrapped", from: source)
        let mounted = try DMGSession.mount(image)
        defer { DMGSession.detach(mounted) }
        guard case .singleApp(let candidate) = AppInstaller.inspectMountedDMG(at: mounted.mountPoint) else {
            return expect(false, "真实 WrappedBundle 镜像识别为单应用")
        }
        expect(candidate.displayName == "包裹 IOSApp" && candidate.shortVersion == "3.0",
               "真实 WrappedBundle 读取内层展示名与版本")
        let destination = try fixture.directory("Applications")
        let installed = try AppInstaller.installApp(from: candidate.sourceURL, options: fixture.option(destination))
        expect(fixture.fm.isExecutableFile(atPath:
                installed.appendingPathComponent("Wrapper/IOSApp.app/IOSApp").path),
               "WrappedBundle 安装复制外层包并保留内层可执行权限")
        expect(AppInstaller.inspectExistingApp(named: "IOSApp.app", in: destination)?.shortVersion == "3.0",
               "安装后的 WrappedBundle 也能读取版本")
    }
}

private func testSingleDirectoryWrapperDMG() {
    installerScenario("wrapper dir DMG") { fixture in
        let source = try fixture.directory("source")
        let payload = try fixture.directory("source/Payload")
        _ = try fixture.app("Payload.app", in: payload, version: "2.0")
        let image = try fixture.image("wrapped-dir", from: source)
        let mounted = try DMGSession.mount(image)
        defer { DMGSession.detach(mounted) }
        guard case .singleApp(let candidate) = AppInstaller.inspectMountedDMG(at: mounted.mountPoint) else {
            return expect(false, "单层包裹目录的真实 DMG 识别为单应用")
        }
        expect(candidate.sourceURL.path.contains("/Payload/Payload.app"),
               "包裹目录内的应用作为安装源")
        let entries = try DMGSession.listEntries(in: mounted.mountPoint)
        expect(entries.contains { $0.path == "Payload/" }, "浏览仍能从卷根进入包裹目录")
    }
}

private func testDMGContentPlans() {
    installerScenario("DMG plans") { fixture in
        let packages = try fixture.directory("packages")
        try fixture.app("Main.app", in: packages)
        try Data().write(to: packages.appendingPathComponent("Install.pkg"))
        try fixture.fm.createDirectory(at: packages.appendingPathComponent("Tools.mpkg"),
                                       withIntermediateDirectories: true)
        let packageImage = try DMGSession.mount(fixture.image("packages", from: packages))
        defer { DMGSession.detach(packageImage) }
        if case .installerPackages(let urls) = AppInstaller.inspectMountedDMG(at: packageImage.mountPoint) {
            expect(urls.map(\.lastPathComponent) == ["Install.pkg", "Tools.mpkg"], "顶层 pkg 和 mpkg 优先于应用")
        } else {
            expect(false, "真实安装器 DMG 分类")
        }

        let multiple = try fixture.directory("multiple")
        for name in ["A.app", "B.APP", "Uninstall.app", "Some Helper.app", "Updater.app", ".Hidden.app"] {
            try fixture.app(name, in: multiple)
        }
        try fixture.app("NoExecute.app", in: multiple, executableMode: 0o644)
        try fixture.app("WrongType.app", in: multiple, packageType: "BNDL")
        try fixture.fm.createSymbolicLink(atPath: multiple.appendingPathComponent("Alias.app").path,
                                         withDestinationPath: "A.app")
        let background = try fixture.directory("multiple/.background")
        try Data("bg".utf8).write(to: background.appendingPathComponent("background.png"))
        let multipleImage = try DMGSession.mount(fixture.image("multi", from: multiple))
        defer { DMGSession.detach(multipleImage) }
        if case .multipleApps(let apps) = AppInstaller.inspectMountedDMG(at: multipleImage.mountPoint) {
            expect(apps.map(\.name) == ["A.app", "B.APP"], "多应用 DMG 排除隐藏、软链、辅助和无效应用")
        } else {
            expect(false, "真实多应用 DMG 分类")
        }
        let multipleEntries = try DMGSession.listEntries(in: multipleImage.mountPoint)
        expect(!multipleEntries.contains { $0.path == ".background/background.png" },
               "安装卷过滤根 .background 装饰", "\(multipleEntries.map(\.path))")

        let plain = try fixture.directory("plain")
        try Data().write(to: plain.appendingPathComponent("Data.txt"))
        let plainImage = try DMGSession.mount(fixture.image("data", from: plain))
        defer { DMGSession.detach(plainImage) }
        expect(AppInstaller.inspectMountedDMG(at: plainImage.mountPoint) == .plainFiles, "真实纯数据 DMG 分类")
        let entries = try DMGSession.listEntries(in: plainImage.mountPoint)
        expect(entries.contains { $0.path == "Data.txt" }, "可以浏览纯数据 DMG")

        let helpers = try fixture.directory("helpers")
        try fixture.app("Updater.app", in: helpers)
        if case .singleApp(let app) = AppInstaller.inspectMountedDMG(at: helpers) {
            expect(app.name == "Updater.app", "只有辅助应用时保留候选")
        } else {
            expect(false, "只有辅助应用时仍可安装")
        }
    }
}

private func testDMGRelativePathsAndSize() {
    installerScenario("DMG paths and size") { fixture in
        let root = try fixture.directory("镜像 根")
        let nested = root.appendingPathComponent("目录/.Trashes", isDirectory: true)
        try fixture.fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fixture.fm.createDirectory(at: root.appendingPathComponent(".Trashes"),
                                       withIntermediateDirectories: true)
        let unicodeName = "\u{0301} 百分号 %.txt"
        try Data(repeating: 1, count: 3).write(to: root.appendingPathComponent(unicodeName))
        try Data(repeating: 1, count: 5).write(to: nested.appendingPathComponent("内容.txt"))
        try Data(repeating: 1, count: 7).write(to: nested.appendingPathComponent(".DS_Store"))
        try fixture.fm.createSymbolicLink(atPath: root.appendingPathComponent("链接").path,
                                         withDestinationPath: "目录/.Trashes")
        let alias = fixture.root.appendingPathComponent("alias")
        try fixture.fm.createSymbolicLink(atPath: alias.path, withDestinationPath: root.path)
        let entries = try DMGSession.listEntries(in: URL(fileURLWithPath: alias.path + "/./", isDirectory: true))
        let paths = ["目录/", "目录/.Trashes/", "目录/.Trashes/内容.txt", unicodeName, "链接"].sorted()
        expect(entries.map { Data($0.path.utf8) } == paths.map { Data($0.utf8) },
               "规范化卷路径后逐字节保留相对路径，保留嵌套同名目录并过滤 .DS_Store",
               "\(entries.map(\.path))")
        expect(entries.first { $0.path == "链接" }?.symlinkTarget == "目录/.Trashes", "目录软链保留原目标")
        let size = try DMGSession.directorySize(at: root)
        expect(size == 8, "应用大小跳过 .DS_Store 且不跟随目录软链")
    }
}

private func testEncryptedDMG() {
    installerScenario("Encrypted DMG") { fixture in
        let plain = try fixture.directory("source")
        try Data("encrypted".utf8).write(to: plain.appendingPathComponent("secret.txt"))
        let password = "测试 pipe ' $ " + UUID().uuidString
        let image = try fixture.image("encrypted", from: plain, password: password)
        let info = try DMGSession.probe(image)
        expect(info.isEncrypted && info.format == nil, "无密码时探测真实 AES-128 DMG")
        expectInstallerFailure("加密 DMG 缺密码", needsDMGPassword) { _ = try DMGSession.mount(image) }
        expectInstallerFailure("加密 DMG 错密码", needsDMGPassword) {
            _ = try DMGSession.mount(image, password: "incorrect")
        }
        let nulPassword = password + "\0suffix"
        expectInstallerFailure("挂载拒绝含 NUL 的加密 DMG 密码", needsDMGPassword) {
            let mounted = try DMGSession.mount(image, password: nulPassword)
            DMGSession.detach(mounted)
        }
        let verification = UUID()
        try TaskRegistry.claim(verification)
        defer { TaskRegistry.release(verification) }
        try DMGSession.verify(image, password: password, jobID: verification)
        expectInstallerFailure("整盘校验拒绝含 NUL 的加密 DMG 密码", {
            if case DMGError.invalidImage = $0 { return true }
            return false
        }) {
            try DMGSession.verify(image, password: nulPassword, jobID: verification)
        }
        let licensed = try plist(["Properties": ["Encrypted": true, "Software License Agreement": true]])
        expectInstallerFailure("加密 DMG 解锁后仍会拒绝带许可协议的挂载", {
            ($0 as? DMGError) == .hasLicenseAgreement
        }) {
            _ = try DMGSession.mount(image, password: password) { arguments, _ in
                expect(arguments.first == "imageinfo", "发现许可协议前只查询映像属性")
                return (licensed, "", 0)
            }
        }
        var commands: [String] = []
        let mounted = try DMGSession.mount(image, password: password) { arguments, input in
            commands.append(arguments[0])
            if arguments.first == "attach" {
                expect(arguments.contains("-noverify"), "挂载跳过全量校验")
            }
            expect(arguments.contains("-stdinpass") && !arguments.contains { $0.contains(password) },
                   "\(arguments[0]) 参数包含 -stdinpass，密码只走管道")
            expect(input == Data((password + "\0").utf8), "\(arguments[0]) 的标准输入以 NUL 结束")
            return try InstallerProcess.run("/usr/bin/hdiutil", arguments, stdin: input)
        }
        defer { DMGSession.detach(mounted) }
        expect(commands == ["imageinfo", "attach"], "用密码先预检许可协议再挂载")
        let entries = try DMGSession.listEntries(in: mounted.mountPoint)
        expect(entries.contains { $0.path == "secret.txt" }, "通过 stdin 密码挂载并列出加密映像")
        DMGSession.detach(mounted)
        expect(DMGMountRegistry.shared.count == 0, "加密映像挂载清理完毕")
    }
}

private func testSingleAppZip() {
    let plistEntry = ArchiveEntry(path: "Example.app/Contents/Info.plist", size: 100, modified: "", mode: "-")
    let executable = ArchiveEntry(path: "Example.app/Contents/MacOS/demo", size: 42, modified: "", mode: "-")
    let noise = ["__MACOSX/._Example.app", ".DS_Store", "._Example.app"].map {
        ArchiveEntry(path: $0, size: 1, modified: "", mode: "-")
    }
    let entries = [plistEntry, executable]
    expect(AppInstaller.inspectZipEntries(entries + noise) ==
           ZipAppCandidate(name: "Example.app", entryPrefix: "Example.app/", displayName: "Example", estimatedSize: 142),
           "ZIP 索引允许 macOS 元数据")
    for path in ["Second.app/", "readme.txt", "folder/readme.txt", "/Example.app/extra", "Example.app/../extra"] {
        let extra = ArchiveEntry(path: path, size: 0, modified: "", mode: "-")
        expect(AppInstaller.inspectZipEntries(entries + [extra]) == nil, "ZIP 拒绝附加条目 \(path)")
    }
    expect(AppInstaller.inspectZipEntries([executable]) == nil, "ZIP 应用必须有 Info.plist")
    expect(AppInstaller.inspectZipEntries([plistEntry]) == nil, "ZIP 应用必须有 MacOS 文件")

    installerScenario("ZIP install") { fixture in
        let source = try fixture.directory("source")
        let destination = try fixture.directory("Applications")
        let app = try fixture.app("Example.app", in: source)
        let link = app.appendingPathComponent("Contents/demo-link")
        try fixture.fm.createSymbolicLink(atPath: link.path, withDestinationPath: "MacOS/demo")
        let zip = fixture.root.appendingPathComponent("signed app.zip")
        try fixture.run("/usr/bin/ditto", ["-ck", "--sequesterRsrc", "--keepParent", "--", app.path, zip.path])
        let listed = try ArchiveService.list(zip, password: nil)
        guard let candidate = AppInstaller.inspectZipEntries(listed) else {
            return expect(false, "真实 ditto 单应用 ZIP 识别")
        }
        expect(candidate.name == "Example.app" && candidate.estimatedSize > 0, "真实 ZIP 候选包含名称与估算大小")
        let installed = try AppInstaller.installAppFromZip(archive: zip, candidate: candidate,
                                                         options: fixture.option(destination))
        expect(fixture.fm.isExecutableFile(atPath: installed.appendingPathComponent("Contents/MacOS/demo").path),
               "ditto 解压安装保留执行权限")
        let installedLink = try fixture.fm.destinationOfSymbolicLink(
            atPath: installed.appendingPathComponent("Contents/demo-link").path)
        expect(installedLink == "MacOS/demo", "ditto 解压安装保留应用内部软链")
        expect(AppInstaller.inspectExistingApp(named: candidate.name, in: destination)?.shortVersion == "1.9",
               "从 ZIP 安装真实合法应用")

        try fixture.fm.removeItem(at: link)
        try fixture.fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../../outside")
        let unsafe = fixture.root.appendingPathComponent("unsafe.zip")
        try fixture.run("/usr/bin/ditto", ["-ck", "--keepParent", "--", app.path, unsafe.path])
        expectInstallerFailure("ZIP 解压前拒绝逃逸软链", {
            if case ArchiveError.unsafePath = $0 { return true }
            return false
        }) {
            _ = try AppInstaller.installAppFromZip(archive: unsafe, candidate: candidate,
                                                  options: fixture.option(destination))
        }
    }
}

private func testInstallVersionAndGuards() {
    installerScenario("Install guards") { fixture in
        let source = try fixture.directory("source")
        let directory = try fixture.directory("Applications")
        let app = try fixture.app("Example.app", in: source, version: "2.0", build: "10")
        let target = try fixture.app("Example.app", in: directory, version: "1.0")
        guard case .singleApp(let candidate) = AppInstaller.inspectMountedDMG(at: source) else {
            return expect(false, "测试应用合法")
        }
        for (version, build, expected): (String?, String?, VersionRelation) in [
            ("2.1", "1", .downgrade(from: "2.1", to: "2.0")),
            ("2.0", "9", .upgrade(from: "9", to: "10")),
            ("2.0", "11", .downgrade(from: "11", to: "10")),
            ("2.0", "10", .reinstall(version: "2.0")),
            ("2.0", nil, .reinstall(version: "2.0")),
            (nil, nil, .replaceExisting)
        ] {
            let existing = ExistingAppInfo(url: target, bundleIdentifier: nil, shortVersion: version, bundleVersion: build)
            expect(AppInstaller.compareVersions(installed: existing, candidate: candidate) == expected,
                   "版本判定 \(version ?? "无短版本")/\(build ?? "无构建号")")
        }
        let ledger = FormalWriteLedger.shared
        expectInstallerFailure("运行中的应用拒绝替换", {
            ($0 as? InstallError) == .appIsRunning(name: candidate.displayName, bundleID: candidate.bundleIdentifier)
        }) {
            try AppInstaller.installApp(from: app, options: fixture.option(directory), checkRunning: { id, url in
                expect(id == candidate.bundleIdentifier && url.lastPathComponent == target.lastPathComponent,
                       "查运行状态同时提供 bundle ID 和目标路径")
                expect(ledger.summary() == FormalWriteSummary(appInstalls: 1), "检查运行状态前已登记安装")
                return [12345]
            })
        }
        expect(ledger.isEmpty, "安装失败仍注销账本")
        expect(AppInstaller.inspectExistingApp(named: candidate.name, in: directory)?.shortVersion == "1.0",
               "运行中拦截保留旧应用")
        let jobID = UUID()
        try TaskRegistry.claim(jobID)
        defer { TaskRegistry.release(jobID) }
        var runningChecks = 0
        expectInstallerFailure("复制后取消仍保留旧应用", {
            if case ArchiveError.cancelled = $0 { return true }
            return false
        }) {
            try AppInstaller.installApp(from: app, options: fixture.option(directory), jobID: jobID,
                                        checkRunning: { _, _ in
                runningChecks += 1
                if runningChecks == 2 { TaskRegistry.cancel(jobID) }
                return []
            })
        }
        expect(AppInstaller.inspectExistingApp(named: candidate.name, in: directory)?.shortVersion == "1.0",
               "取消没有发布新应用")
        let remaining = try fixture.fm.contentsOfDirectory(atPath: directory.path)
        expect(remaining == ["Example.app"], "取消清理安装暂存")

        defer { ledger.setGate(.idle) }
        for gate in [FormalWriteGate.waiting, .cancelling] {
            ledger.setGate(gate)
            expectInstallerFailure("退出闸门 \(gate.rawValue) 拒绝安装", {
                ($0 as? InstallError) == .rejectedByTermination
            }) {
                try AppInstaller.installApp(from: app, options: fixture.option(directory), checkRunning: { _, _ in
                    expect(false, "退出来临时不得进行安装预检查")
                    return []
                })
            }
        }
    }
}

private func testInstallDrainsBeforeQuit() {
    MainActor.assumeIsolated {
        let ledger = FormalWriteLedger.shared
        guard let token = ledger.begin(.appInstall, label: "Example.app") else {
            return expect(false, "退出前登记应用安装")
        }
        defer { ledger.reset() }
        let coordinator = TerminationCoordinator()
        coordinator.defersPrompt = false
        coordinator.ask = { .cancelAndQuit }
        expect(coordinator.workload.appInstalls == 1 && coordinator.workload.formalWrites == 1,
               "退出协调将应用安装计入必须等待的写入")
        expect(coordinator.requestTermination() == .terminateLater, "应用安装进行中请求退出会挂起")
        expect(coordinator.state == .cancelling && coordinator.terminateCount == 0,
               "取消并退出等待应用安装完成")
        ledger.end(token)
        coordinator.noteWorkDrained()
        expect(coordinator.terminateCount == 1, "应用安装收尾后才退出")
    }
}

private func testLocalizedDisplayNames() {
    installerScenario("Localized display names") { fixture in
        let app = try fixture.app("Lark.app", in: fixture.root)
        let base = "测试 Lark"
        let chinese = ["zh-Hans-CN"]
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        let hans = resources.appendingPathComponent("zh-Hans.lproj", isDirectory: true)
        let hansStrings = hans.appendingPathComponent("InfoPlist.strings")
        try fixture.fm.createDirectory(at: hans, withIntermediateDirectories: true)
        try Data(#""CFBundleDisplayName" = "飞书"; "CFBundleName" = "备用名称";"#.utf8).write(to: hansStrings)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == "飞书",
               "简体中文优先读取文本 InfoPlist.strings 的 CFBundleDisplayName")
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: ["en-US"]) == base,
               "英文未匹配时使用 Info.plist 名称")
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: ["zh-Hant-TW"]) == base,
               "繁体中文未匹配时使用 Info.plist 名称")
        expect(AppInstaller.localizedDisplayName(at: app, info: [:], preferredLanguages: ["fr"]) == "Lark",
               "无匹配本地化与 Info.plist 名称时回退到文件名")
        expect(AppInstaller.localizedDisplayName(at: app, info: ["CFBundleDisplayName": "", "CFBundleName": "Lark Base"],
                                                 preferredLanguages: ["fr"]) == "Lark Base",
               "空的 Info.plist 显示名回退到 CFBundleName")

        let loctable = resources.appendingPathComponent("InfoPlist.loctable")
        try PropertyListSerialization.data(fromPropertyList: ["zh-Hans": ["CFBundleDisplayName": "飞书工作台"],
                                                               "en": ["CFBundleName": "Lark English"]],
                                           format: .binary, options: 0).write(to: loctable)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == "飞书工作台",
               "本地化表同语言名称优先于 InfoPlist.strings")
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: ["en-GB"]) == "Lark English",
               "使用仅在 InfoPlist.loctable 中出现的语言")
        try plist(["zh-Hans": ["CFBundleDisplayName": ""]]).write(to: loctable)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == "飞书",
               "本地化表缺少名称时继续读取同语言的 InfoPlist.strings")

        try fixture.fm.removeItem(at: loctable)
        try fixture.fm.removeItem(at: hans)
        let region = resources.appendingPathComponent("zh_CN.lproj", isDirectory: true)
        let regionStrings = region.appendingPathComponent("InfoPlist.strings")
        try fixture.fm.createDirectory(at: region, withIntermediateDirectories: true)
        let binary = try PropertyListSerialization.data(fromPropertyList: ["CFBundleDisplayName": "", "CFBundleName": "飞书"],
                                                         format: .binary, options: 0)
        try binary.write(to: regionStrings)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == "飞书",
               "兼容 zh_CN 和二进制 InfoPlist.strings，显示名为空时使用 CFBundleName")

        let outside = try fixture.directory("outside")
        let outsideStrings = outside.appendingPathComponent("InfoPlist.strings")
        try binary.write(to: outsideStrings)
        try fixture.fm.removeItem(at: regionStrings)
        try fixture.fm.createSymbolicLink(at: regionStrings, withDestinationURL: outsideStrings)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == base,
               "拒绝包外的 InfoPlist.strings 软链")
        try fixture.fm.removeItem(at: region)
        try fixture.fm.createSymbolicLink(at: region, withDestinationURL: outside)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == base,
               "拒绝包外的 .lproj 软链")
        let outsideTable = outside.appendingPathComponent("InfoPlist.loctable")
        try plist(["zh-Hans": ["CFBundleDisplayName": "包外名称"]]).write(to: outsideTable)
        try fixture.fm.createSymbolicLink(at: loctable, withDestinationURL: outsideTable)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == base,
               "拒绝包外的 InfoPlist.loctable 软链")
        try fixture.fm.removeItem(at: resources)
        try fixture.fm.createSymbolicLink(at: resources, withDestinationURL: outside)
        expect(AppInstaller.localizedDisplayName(at: app, preferredLanguages: chinese) == base,
               "拒绝包外的 Resources 软链")
    }
}

private func testAppleScriptExecution() {
    MainActor.assumeIsolated {
        let source = """
        on run argv
            set shellOutput to do shell script (item 1 of argv)
            return shellOutput & (item 2 of argv)
        end run
        """
        let payload = #"含 "双引号"、'单引号' 与 空格 \"#
        var reply: AppInstaller.AuthorizedExecutionResult?
        var failure: AppInstaller.AuthorizedExecutionResult?
        Task {
            (reply, failure) = await Task.detached {
                (AppInstaller.executeAppleScript(source: source, arguments: ["printf '%s' '中文 '", payload]),
                 AppInstaller.executeAppleScript(source: source, arguments: ["exit 42", payload]))
            }.value
        }
        expect(waitUntil { failure != nil }, "后台线程完成真实 AppleScript 执行")
        expect(reply == .success("中文 " + payload), "真实 Apple Event 保留引号、空格和中文参数")
        if case let .failure(number, message) = failure {
            expect(number == 42 && message?.isEmpty == false, "从真实 AppleScript 错误字典读取退出码 42 和消息")
        } else {
            expect(false, "真实 AppleScript 返回非零退出码")
        }
    }
}

private func testAuthorizedInstall() {
    installerScenario("Authorization") { fixture in
        let source = try fixture.directory("source")
        let directory = try fixture.directory("dest ' $ \u{60}")
        let name = "Example 中文 [test] ' $ \u{60}.app"
        let app = try fixture.app(name, in: source, version: "2.0")
        let displayName = "飞书 \"工作台\""
        try fixture.localize(app, as: displayName)
        let target = try fixture.app(name, in: directory)
        let denied = try fixture.directory("denied")
        try fixture.fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: denied.path)
        defer { try? fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: denied.path) }

        for path in ["relative.app", "/absolute\0path.app"] {
            expectInstallerFailure("拒绝无效的 shell 路径", { $0 is InstallError }) {
                _ = try AppInstaller.shellQuote(path)
            }
        }
        let quoted = try AppInstaller.shellQuote(target.path)
        let roundTrip = try fixture.run("/bin/sh", ["-c", "printf '%s' \(quoted)"])
        expect(String(decoding: roundTrip, as: UTF8.self) == target.path, "shell 路径转义保留空格、引号、美元与反引号")
        let script = try AppInstaller.authorizationScript(source: app, destination: target)
        do {
            let executable = target.appendingPathComponent("Contents/MacOS/demo")
            let holderSource = fixture.root.appendingPathComponent("hold.c")
            try "#include <unistd.h>\nint main(void) { sleep(30); return 0; }\n"
                .write(to: holderSource, atomically: true, encoding: .utf8)
            try fixture.fm.removeItem(at: executable)
            try fixture.run("/usr/bin/clang", ["-O0", holderSource.path, "-o", executable.path])
            let process = Process()
            process.executableURL = executable
            try process.run()
            defer {
                if process.isRunning { process.terminate() }
                process.waitUntilExit()
            }
            let executableLoaded = waitUntil(2, interval: 0.05) {
                let result = try? InstallerProcess.run("/usr/sbin/lsof", [
                    "-n", "-P", "-a", "-p", String(process.processIdentifier), "-F", "f", executable.path
                ])
                return result.map { String(decoding: $0.stdout, as: UTF8.self).split(separator: "\n").contains("ftxt") }
                    ?? false
            }
            let result = try InstallerProcess.run("/usr/bin/env", ["LC_ALL=C", "/bin/sh", "-c", script])
            let running = process.isRunning
            expect(executableLoaded && result.status == 42 && running, "提权脚本在替换前识别正在运行的目标",
                   "status=\(result.status), running=\(running), executableLoaded=\(executableLoaded) \(result.message)")
            expect(AppInstaller.inspectExistingApp(named: name, in: directory)?.shortVersion == "1.9",
                   "提权脚本因应用仍在运行而退出时保留旧版")
            expect(try fixture.fm.contentsOfDirectory(atPath: directory.path) == [name],
                   "复检拦截清理提权暂存")
        }
        let failingScript = script.replacingOccurrences(of: #"/bin/mv -fhn -- "$new" "$dir/""#, with: "/usr/bin/false")
        expectInstallerFailure("提权脚本发布动作失败时回滚", { $0 is ArchiveError }) {
            try fixture.run("/bin/sh", ["-c", failingScript])
        }
        expect(AppInstaller.inspectExistingApp(named: name, in: directory)?.shortVersion == "1.9",
               "提权脚本回滚保留原应用")
        let rollbackFailure = failingScript.replacingOccurrences(of: #"/bin/mv -fhn -- "$old" "$dir/""#,
                                                                  with: "/usr/bin/false")
        expectInstallerFailure("提权脚本报告回滚失败", { $0.localizedDescription.contains("备份保留") }) {
            try fixture.run("/bin/sh", ["-c", rollbackFailure])
        }
        let staged = try fixture.fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        if let work = staged.first(where: { $0.lastPathComponent.hasPrefix(".rrzip-install-") }) {
            let backup = work.appendingPathComponent("backup", isDirectory: true)
            expect(AppInstaller.inspectExistingApp(named: name, in: backup)?.shortVersion == "1.9",
                   "回滚失败时保留完整旧版")
            try fixture.fm.moveItem(at: backup.appendingPathComponent(name), to: target)
            try fixture.fm.removeItem(at: work)
        } else {
            expect(false, "回滚失败时保留完整旧版")
        }

        let lock = directory.appendingPathComponent(".rrzip-install.lock")
        try fixture.fm.createDirectory(at: lock, withIntermediateDirectories: false)
        defer { try? fixture.fm.removeItem(at: lock) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        Thread.sleep(forTimeInterval: 0.15)
        expect(process.isRunning && AppInstaller.inspectExistingApp(named: name, in: directory)?.shortVersion == "1.9",
               "授权发布等待另一进程持有的安装锁")
        try fixture.fm.removeItem(at: lock)
        process.waitUntilExit()
        expect(process.terminationStatus == 0, "跨进程安装锁释放后继续发布")
        expect(AppInstaller.inspectExistingApp(named: name, in: directory)?.shortVersion == "2.0",
               "提权脚本按字面路径完成替换")
        let remaining = try fixture.fm.contentsOfDirectory(atPath: directory.path)
        expect(remaining == [name], "提权成功与回滚后均清理暂存与备份")

        let deniedApp = denied.resolvingSymlinksInPath().appendingPathComponent(name).path
        expectInstallerFailure("禁止提权时报告目录不可写", {
            ($0 as? InstallError) == .destinationNotWritable(deniedApp)
        }) {
            try AppInstaller.installApp(from: app, options: fixture.option(denied))
        }
        for (number, message) in [(42, "该命令退出时状态为非零。"), (nil, "execution error (42)")] {
            expectInstallerFailure("提权脚本退出码 42 映射为正在运行的应用 · \(message)", {
                ($0 as? InstallError) == .appIsRunning(name: displayName, bundleID: "test.rrzip.installer")
            }) {
                try AppInstaller.installApp(from: app, options: InstallOptions(destinationDirectory: denied),
                                            authorize: { script, prompt in
                    try AppInstaller.runAuthorizedScript(script, prompt: prompt) { _, _ in
                        .failure(number: number, message: message)
                    }
                }, checkRunning: { _, _ in [] })
            }
        }
        expectInstallerFailure("系统取消管理员授权的错误映射", {
            ($0 as? InstallError) == .authorizationCancelled
        }) {
            try AppInstaller.installApp(from: app, options: InstallOptions(destinationDirectory: denied),
                                        authorize: { script, prompt in
                try AppInstaller.runAuthorizedScript(script, prompt: prompt) { source, arguments in
                    expect(source == """
                           on run argv
                               do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges
                           end run
                           """, "执行器接收固定 AppleScript 源码")
                    expect(arguments == [script, prompt] && script.contains("rrzip-install-source-"),
                           "shell 脚本和提示通过 AppleScript 参数按原样传入")
                    expect(prompt == "rrzip 需要管理员权限以安装「\(displayName)」到应用程序。",
                           "首次安装的提权提示包含应用的本地化名称")
                    return .failure(number: -128, message: nil)
                }
            }, checkRunning: { _, _ in [] })
        }
        try fixture.fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: target.path)
        defer { try? fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path) }
        expectInstallerFailure("其它提权脚本错误映射为拷贝失败", {
            ($0 as? InstallError) == .copyFailed("无法发布新版")
        }) {
            try AppInstaller.installApp(from: app, options: InstallOptions(destinationDirectory: directory),
                                        authorize: { script, prompt in
                expect(prompt == "rrzip 需要管理员权限以更新「\(displayName)」到应用程序。",
                       "替换应用的提权提示包含应用的本地化名称")
                try AppInstaller.runAuthorizedScript(script, prompt: prompt) { _, _ in
                    .failure(number: 1, message: "无法发布新版")
                }
            }, checkRunning: { _, _ in [] })
        }
        for message in ["用户已取消。 (-128)", "User canceled.", "User cancelled."] {
            expectInstallerFailure("提权取消按错误消息回退判定 · \(message)", {
                ($0 as? InstallError) == .authorizationCancelled
            }) {
                try AppInstaller.runAuthorizedScript(script, prompt: "") { _, _ in .failure(number: nil, message: message) }
            }
        }
        expectInstallerFailure("缺少 AppleScript 错误详情时给出提示", {
            ($0 as? InstallError) == .copyFailed("执行管理员授权脚本失败")
        }) {
            try AppInstaller.runAuthorizedScript(script, prompt: "") { _, _ in .failure(number: nil, message: nil) }
        }
        expect(FormalWriteLedger.shared.isEmpty, "取消管理员授权后账本归零")
    }
}

func runDMGInstallerTests() {
    print("DMG 挂载与应用安装")
    testDMGPlists()
    testDiskutilDMGPlists()
    testDMGBackendSelection()
    testDMGBackendMounts()
    testPrivateMountOwnership()
    testDMGLicenseFallback()
    testDMGMultiPartitionFallback()
    testAppBundleVariants()
    testSingleDirectoryWrapperPlan()
    testMultiVolumeSelection()
    testDMGHiddenEntriesAndKinds()
    testDMGAliasSizeLimits()
    testMuseStyleDMGInstall()
    testWrappedBundleDMGInstall()
    testSingleDirectoryWrapperDMG()
    testDMGContentPlans()
    testLocalizedDisplayNames()
    testDMGRelativePathsAndSize()
    testEncryptedDMG()
    testSingleAppZip()
    testInstallVersionAndGuards()
    testInstallDrainsBeforeQuit()
    testAppleScriptExecution()
    testAuthorizedInstall()
    // 模拟进程退出后，注册表永久关闭。
    runAppBundleAuditTests()
    testNativeDMGInstall()
}
