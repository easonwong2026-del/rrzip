// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  应用包识别与 fail-closed 安全审计回归。

import Darwin
import Foundation

private func auditScenario(_ name: String, _ body: (InstallerFixture) throws -> Void) {
    let root = fixtures.appendingPathComponent("audit-" + name, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body(InstallerFixture(root: root))
    } catch {
        expect(false, name, error.localizedDescription)
    }
}

private func expectAuditRejected(_ name: String, _ app: URL) {
    do {
        _ = try AppBundleSecurityAuditor.auditDeep(at: app)
        expect(false, name, "审计意外通过")
    } catch {
        expect(true, name)
    }
}

private func testSpecialFilesRejected() {
    auditScenario("special files") { fixture in
        let directory = try fixture.directory("fifo")
        let app = try fixture.app("Fifo.app", in: directory)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fixture.fm.createDirectory(at: resources, withIntermediateDirectories: true)
        expect(mkfifo(resources.appendingPathComponent("pipe").path, 0o600) == 0, "创建 FIFO 测试夹具")
        expectAuditRejected("拒绝应用包内的 FIFO 特殊文件", app)

        let socketDirectory = try fixture.directory("socket")
        let appWithSocket = try fixture.app("Socket.app", in: socketDirectory)
        let shortDirectory = URL(fileURLWithPath: "/private/tmp/rrzip-\(UUID().uuidString)", isDirectory: true)
        try fixture.fm.createDirectory(at: shortDirectory, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
        defer { try? fixture.fm.removeItem(at: shortDirectory) }
        let socketFile = shortDirectory.appendingPathComponent("socket")
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            socketFile.path.utf8CString.withUnsafeBytes { bytes.copyBytes(from: $0) }
        }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard status == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try fixture.fm.moveItem(at: socketFile, to: appWithSocket.appendingPathComponent("Contents/socket"))
        expectAuditRejected("拒绝应用包内绑定的 socket", appWithSocket)
    }
}

private func testSymlinkEscapesRejected() {
    auditScenario("symlinks") { fixture in
        let directory = try fixture.directory("escape")
        let app = try fixture.app("Escape.app", in: directory)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fixture.fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try fixture.fm.createSymbolicLink(atPath: resources.appendingPathComponent("leak").path,
                                          withDestinationPath: "../../../Outside")
        expectAuditRejected("拒绝逃逸出应用包的软链", app)

        let loopDirectory = try fixture.directory("loop")
        let loopApp = try fixture.app("Loop.app", in: loopDirectory)
        let loopResources = loopApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fixture.fm.createDirectory(at: loopResources, withIntermediateDirectories: true)
        try fixture.fm.createSymbolicLink(atPath: loopResources.appendingPathComponent("a").path,
                                          withDestinationPath: "b")
        try fixture.fm.createSymbolicLink(atPath: loopResources.appendingPathComponent("b").path,
                                          withDestinationPath: "a")
        expectAuditRejected("拒绝 2 跳循环软链", loopApp)

        // 大小写折叠歧义只能在大小写敏感卷上造出来：建一个 HFSX 映像再写两个只差大小写的名字。
        let caseRoot = try fixture.directory("case-image")
        let caseImage = caseRoot.appendingPathComponent("case.dmg")
        try fixture.run("/usr/bin/hdiutil", ["create", "-size", "16m", "-fs", "HFSX",
                                             "-volname", "rrzip-case-\(UUID().uuidString.prefix(6))",
                                             caseImage.path])
        let mountPoint = caseRoot.appendingPathComponent("mnt", isDirectory: true)
        try fixture.fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try fixture.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", mountPoint.path, caseImage.path])
        defer { fixture.detach(mountPoint.path) }
        let caseApp = try fixture.app("Case.app", in: mountPoint)
        let caseResources = caseApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fixture.fm.createDirectory(at: caseResources, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: caseResources.appendingPathComponent("Data.txt"))
        try Data("2".utf8).write(to: caseResources.appendingPathComponent("data.txt"))
        expectAuditRejected("拒绝大小写折叠后互相覆盖的条目", caseApp)
    }
}

private func testPrivilegeBitsRejected() {
    auditScenario("privilege bits") { fixture in
        let directory = try fixture.directory("setuid")
        let app = try fixture.app("Setuid.app", in: directory)
        let executable = app.appendingPathComponent("Contents/MacOS/demo")
        try fixture.fm.setAttributes([.posixPermissions: 0o4755], ofItemAtPath: executable.path)
        expectAuditRejected("拒绝 setuid 可执行文件", app)

        let writableDirectory = try fixture.directory("world-writable")
        let writableApp = try fixture.app("Writable.app", in: writableDirectory)
        let resource = writableApp.appendingPathComponent("Contents/Resources/payload.txt")
        try fixture.fm.createDirectory(at: resource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: resource)
        try fixture.fm.setAttributes([.posixPermissions: 0o666], ofItemAtPath: resource.path)
        expectAuditRejected("拒绝全局可写的常规文件", writableApp)

        for relative in ["", "Contents/MacOS"] {
            let protected = writableApp.appendingPathComponent(relative)
            try fixture.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: resource.path)
            try fixture.fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: protected.path)
            expectAuditRejected("拒绝 0777 目录 \(relative)", writableApp)
            try fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protected.path)
        }
        try fixture.run("/bin/chmod", ["+a", "everyone allow add_file,delete_child", writableApp.path])
        expectAuditRejected("拒绝外层应用目录的危险写 ACL", writableApp)
        try fixture.run("/bin/chmod", ["-N", writableApp.path])
        try fixture.run("/bin/chmod", ["+a", "everyone allow write,delete", resource.path])
        expectAuditRejected("拒绝常规文件的危险写 ACL", writableApp)
        try fixture.run("/bin/chmod", ["-N", resource.path])
        try fixture.run("/bin/chmod", ["+a", "everyone allow read", resource.path])
        _ = try AppBundleSecurityAuditor.auditDeep(at: writableApp)
        expect(true, "只读 ACL 通过深审")
    }
}

private func testLegalFrameworkLinksAccepted() {
    auditScenario("framework") { fixture in
        let directory = try fixture.directory("framework")
        let app = try fixture.app("Framed.app", in: directory)
        let framework = app.appendingPathComponent("Contents/Frameworks/Foo.framework", isDirectory: true)
        let versionA = framework.appendingPathComponent("Versions/A", isDirectory: true)
        try fixture.fm.createDirectory(at: versionA, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: versionA.appendingPathComponent("Foo"))
        try fixture.fm.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path,
                                          withDestinationPath: "A")
        try fixture.fm.createSymbolicLink(atPath: framework.appendingPathComponent("Foo").path,
                                          withDestinationPath: "Versions/Current/Foo")
        do {
            let bundle = try AppBundleSecurityAuditor.auditDeep(at: app)
            expect(bundle.candidate.name == "Framed.app", "合法 Framework 内部相对链通过深审")
        } catch {
            expect(false, "合法 Framework 内部相对链通过深审", error.localizedDescription)
        }
    }
}

private func testMalformedPlistAndTerminalLinks() {
    auditScenario("plist") { fixture in
        let badDirectory = try fixture.directory("bad plist")
        let bad = try fixture.app("Bad.app", in: badDirectory)
        try Data("not a plist".utf8).write(to: bad.appendingPathComponent("Contents/Info.plist"))
        expect(AppBundleRecognizer.candidate(at: bad) == nil, "非字典 plist 识别为无效应用")

        let hugeDirectory = try fixture.directory("huge plist")
        let huge = try fixture.app("Huge.app", in: hugeDirectory)
        let payload = Data(repeating: 0x78, count: 5 * 1024 * 1024)
        try payload.write(to: huge.appendingPathComponent("Contents/Info.plist"))
        expect(AppBundleRecognizer.candidate(at: huge) == nil, "超过 4 MiB 的 plist 直接拒绝")

        let linkDirectory = try fixture.directory("terminal link")
        let real = try fixture.app("Real.app", in: linkDirectory)
        let link = linkDirectory.appendingPathComponent("Linked.app")
        try fixture.fm.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
        expect(AppBundleRecognizer.candidate(at: link) == nil, "外层 .app 本身是软链时拒绝")
        expect(AppBundleRecognizer.candidate(at: link, within: linkDirectory) == nil,
               "受信根内的末端软链同样拒绝")

        let parent = try fixture.directory("ancestor")
        let hidden = try fixture.directory("ancestor/hidden")
        let nested = try fixture.app("Nested.app", in: hidden)
        let alias = parent.appendingPathComponent("alias")
        try fixture.fm.createSymbolicLink(atPath: alias.path, withDestinationPath: hidden.path)
        let throughAlias = alias.appendingPathComponent(nested.lastPathComponent)
        expect(AppBundleRecognizer.candidate(at: throughAlias, within: parent) == nil,
               "祖先目录是软链时拒绝识别")

        let actualRoot = try fixture.directory("ancestor/hidden/Downloads")
        let trustedApp = try fixture.app("Trusted.app", in: actualRoot)
        let trustedRoot = alias.appendingPathComponent("Downloads", isDirectory: true)
        let logicalApp = trustedRoot.appendingPathComponent(trustedApp.lastPathComponent, isDirectory: true)
        expect(AppBundleRecognizer.noSymlinkAncestors(logicalApp, within: trustedRoot)
               && AppBundleRecognizer.candidate(at: logicalApp, within: trustedRoot) != nil,
               "受信根上方的软链允许读取本地应用")
        expect(!AppBundleRecognizer.noSymlinkAncestors(throughAlias, within: trustedRoot),
               "目标在受信根之外仍拒绝")
    }
}

private func testWrappedBundleFlatLocalization() {
    auditScenario("wrapped localization") { fixture in
        let directory = try fixture.directory("wrapped")
        let app = try fixture.wrappedApp("Flat.app", in: directory)
        let inner = app.appendingPathComponent("Wrapper/Flat.app", isDirectory: true)
        let strings = ["CFBundleDisplayName": "平铺名称"]
        let data = try PropertyListSerialization.data(fromPropertyList: strings, format: .xml, options: 0)
        let localized = inner.appendingPathComponent("zh-Hans.lproj", isDirectory: true)
        try fixture.fm.createDirectory(at: localized, withIntermediateDirectories: true)
        try data.write(to: localized.appendingPathComponent("InfoPlist.strings"))
        let name = AppBundleRecognizer.localizedDisplayName(at: app, preferredLanguages: ["zh-Hans"])
        expect(name == "平铺名称", "WrappedBundle 内层平铺 .lproj 读出本地化名", name)
        try fixture.fm.removeItem(at: localized)
        for number in 0..<260 {
            try Data().write(to: inner.appendingPathComponent("asset-\(number)"))
        }
        try PropertyListSerialization.data(fromPropertyList: ["zh-Hans": strings], format: .xml, options: 0)
            .write(to: inner.appendingPathComponent("InfoPlist.loctable"))
        try fixture.fm.removeItem(at: app.appendingPathComponent("WrappedBundle"))
        expect(AppBundleRecognizer.localizedDisplayName(at: app, preferredLanguages: ["zh-Hans"]) == "平铺名称",
               "仅 Wrapper 的大包保留根级 loctable 显示名")
        do {
            _ = try AppBundleSecurityAuditor.auditDeep(at: app)
            expect(true, "平铺本地化目录不触发深审误报")
        } catch {
            expect(false, "平铺本地化目录不触发深审误报", error.localizedDescription)
        }
    }
}

private func testInstallRejectsBeforeAuthorization() {
    auditScenario("install gate") { fixture in
        let directory = try fixture.directory("evil")
        let app = try fixture.app("Evil.app", in: directory)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fixture.fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try fixture.fm.createSymbolicLink(atPath: resources.appendingPathComponent("leak").path,
                                          withDestinationPath: "../../../Outside")
        let destination = try fixture.directory("Applications")
        var authorized = false
        do {
            _ = try AppInstaller.installApp(from: app,
                                            options: InstallOptions(destinationDirectory: destination,
                                                                    allowAdminAuthorization: true),
                                            authorize: { _, _ in authorized = true })
            expect(false, "安装前深审拒绝逃逸软链")
        } catch {
            expect(true, "安装前深审拒绝逃逸软链")
        }
        expect(!authorized, "拒绝发生在管理员授权之前")
        let remaining = (try? fixture.fm.contentsOfDirectory(atPath: destination.path)) ?? []
        expect(remaining.isEmpty, "被拒绝的安装没有发布任何内容")
    }
}

private func testAuthorizationPublishesSnapshot() {
    auditScenario("authorization snapshot") { fixture in
        let app = try fixture.app("Snapshot.app", in: fixture.directory("source"))
        let marker = app.appendingPathComponent("Contents/marker")
        let approved = Data("before authorization".utf8)
        try approved.write(to: marker)
        let destination = try fixture.directory("restricted")
        try fixture.fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: destination.path)
        defer { try? fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path) }
        let url = try AppInstaller.installApp(from: app, options: .init(destinationDirectory: destination),
                                              authorize: { script, _ in
            try Data("during authorization".utf8).write(to: marker)
            try fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            try fixture.run("/bin/sh", ["-c", script])
        }, checkRunning: { _, _ in [] })
        expect(try Data(contentsOf: url.appendingPathComponent("Contents/marker")) == approved,
               "授权期间源文件变化不会替换深审时的快照")
    }
}

func runAppBundleAuditTests() {
    testSpecialFilesRejected()
    testSymlinkEscapesRejected()
    testPrivilegeBitsRejected()
    testLegalFrameworkLinksAccepted()
    testMalformedPlistAndTerminalLinks()
    testWrappedBundleFlatLocalization()
    testInstallRejectsBeforeAuthorization()
    testAuthorizationPublishesSnapshot()
}
