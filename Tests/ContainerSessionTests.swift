// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  统一容器操作层回归：原生 DMG 判定、多卷命名契约、单卷/多卷 list 与 extract、
//  thumb 只接受常规文件、暂存歧义拒绝。

import Foundation

private func containerScenario(_ name: String, _ body: (InstallerFixture) throws -> Void) {
    let root = fixtures.appendingPathComponent("container-" + name, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body(InstallerFixture(root: root))
    } catch {
        expect(false, name, error.localizedDescription)
    }
}

private func testVolumeNaming() {
    expect(DMGVolumeNaming.sanitize("Data", index: 0) == "Data", "普通卷名原样保留")
    expect(DMGVolumeNaming.sanitize("", index: 1) == "卷2", "空卷名用持久分区序补名")
    expect(DMGVolumeNaming.sanitize("a/b:c\\d", index: 0) == "abcd", "剔除路径分隔符")
    expect(DMGVolumeNaming.sanitize(".hidden", index: 0) == "_.hidden", "点开头的卷名加前缀")
    expect(DMGVolumeNaming.sanitize("CON", index: 0) == "_CON", "保留名加前缀")
    expect(DMGVolumeNaming.sanitize("e\u{301}", index: 0) == "\u{00E9}", "Unicode 规范化到预组合形式")

    let duplicates = DMGVolumeNaming.identify([
        URL(fileURLWithPath: "/tmp/rrzip-a/Data", isDirectory: true),
        URL(fileURLWithPath: "/tmp/rrzip-b/Data", isDirectory: true)
    ])
    expect(duplicates.map(\.id) == ["Data", "Data-2"], "重名卷按持久分区序加序号")
    expect(duplicates.map(\.index) == [0, 1], "卷标识保留持久分区序")

    let folded = DMGVolumeNaming.identify([
        URL(fileURLWithPath: "/tmp/a/data", isDirectory: true),
        URL(fileURLWithPath: "/tmp/b/Data", isDirectory: true)
    ])
    expect(folded.map(\.id) == ["data", "Data-2"], "大小写折叠后仍唯一")
}

private func testNativeDMGDetection() {
    containerScenario("detect") { fixture in
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("detect", from: source)
        expect(ContainerOperations.isNativeDMG(image), "真实 DMG 判定为原生容器")
        let zip = fixtures.appendingPathComponent("basic.zip")
        expect(!ContainerOperations.isNativeDMG(zip), "ZIP 不走原生容器")
        expect(ContainerGate.canOpen(image), "主程序容器能力允许打开原生 DMG")
    }
}

private func testSingleVolumeListAndExtract() {
    containerScenario("single") { fixture in
        let source = try fixture.directory("source")
        try Data("hello".utf8).write(to: source.appendingPathComponent("File.txt"))
        let nested = try fixture.directory("source/repo")
        try Data("ignored".utf8).write(to: nested.appendingPathComponent(".gitignore"))
        let image = try fixture.image("single", from: source)
        do {
            let listed = try ContainerOperations.list(image, password: nil)
            expect(listed.contains { $0.path == "File.txt" }, "单卷列表是扁平路径")
            expect(!listed.contains { $0.path.hasPrefix("卷") && $0.path.hasSuffix("/File.txt") },
                   "单卷不加卷前缀")
            expect(listed.contains { $0.path == "repo/.gitignore" }, "数据层保留用户 dotfile")

            let destination = try fixture.directory("out")
            try ContainerOperations.extract(image, entries: [], to: destination, password: nil)
            expect(fixture.fm.fileExists(atPath: destination.appendingPathComponent("File.txt").path),
                   "单卷全部解压落到目标根目录")
            expect(fixture.fm.fileExists(atPath: destination.appendingPathComponent("repo/.gitignore").path),
                   "单卷全部解压保留用户 dotfile")

            // .skip：目标已存在时不覆盖。
            try Data("replaced".utf8).write(to: destination.appendingPathComponent("File.txt"))
            try ContainerOperations.extract(image, entries: [], to: destination, password: nil,
                                            onConflict: .skip)
            let kept = try String(contentsOf: destination.appendingPathComponent("File.txt"), encoding: .utf8)
            expect(kept == "replaced", "onConflict = .skip 保留已有文件")

            try ContainerOperations.extract(image, entries: [], to: destination, password: nil,
                                            onConflict: .overwrite)
            let replaced = try String(contentsOf: destination.appendingPathComponent("File.txt"), encoding: .utf8)
            expect(replaced == "hello", "onConflict = .overwrite 替换已有文件")

            expect(try ContainerOperations.extractSingleFile(image, entry: "File.txt",
                                                             to: fixture.directory("thumb"),
                                                             password: nil).lastPathComponent == "File.txt",
                   "thumb 取出已校验的常规文件")
            do {
                _ = try ContainerOperations.extractSingleFile(image, entry: "repo",
                                                              to: fixture.directory("thumb2"), password: nil)
                expect(false, "thumb 拒绝目录")
            } catch {
                expect(true, "thumb 拒绝目录")
            }
        } catch {
            expect(false, "单卷容器操作", error.localizedDescription)
        }
    }
}

private func testMultiVolumeContract() {
    containerScenario("multi") { fixture in
        let image = fixture.root.appendingPathComponent("two.dmg")
        let suffix = UUID().uuidString.prefix(8)
        let names = ["rrzip-M1-\(suffix)", "rrzip-M2-\(suffix)"]
        let hdiutil = "/usr/bin/hdiutil"
        try fixture.run(hdiutil, ["create", "-size", "48m", "-layout", "GPTSPUD", "-fs", "HFS+",
                                  "-volname", names[0], image.path])
        let receipt = try fixture.run(hdiutil, ["attach", "-nomount", "-plist", image.path])
        let info = try PropertyListSerialization.propertyList(from: receipt, format: nil) as? [String: Any]
        let entities = info?["system-entities"] as? [[String: Any]]
        guard let node = entities?.first(where: { $0["content-hint"] as? String == "GUID_partition_scheme" })?["dev-entry"] as? String else {
            throw DMGError.mountFailed("测试映像未返回整盘设备")
        }
        defer { _ = try? fixture.run(hdiutil, ["detach", node]) }
        try fixture.run("/usr/sbin/diskutil", ["partitionDisk", node, "GPT",
                                               "HFS+", names[0], "20m", "HFS+", names[1], "0b"])
        for (index, name) in names.enumerated() {
            let partition = "\(node)s\(index + 1)"
            try fixture.run("/usr/sbin/diskutil", ["mount", partition])
            let mountPoint = URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true)
            try Data("data-\(index)".utf8).write(to: mountPoint.appendingPathComponent("File-\(index).txt"))
            try fixture.run("/usr/sbin/diskutil", ["unmount", partition])
        }
        try fixture.run(hdiutil, ["detach", node])

        do {
            let listed = try ContainerOperations.list(image, password: nil)
            expect(listed.contains { $0.path == "\(names[0])/File-0.txt" },
                   "多卷列表按稳定卷 ID 加前缀", "\(listed.map(\.path))")
            expect(listed.contains { $0.path == "\(names[1])/File-1.txt" }, "多卷列表覆盖第二个分区")

            let destination = try fixture.directory("multi-out")
            try ContainerOperations.extract(image, entries: [], to: destination, password: nil)
            expect(fixture.fm.fileExists(atPath: destination
                    .appendingPathComponent(names[0]).appendingPathComponent("File-0.txt").path),
                   "多卷全部解压各自落到卷子目录")
            expect(fixture.fm.fileExists(atPath: destination
                    .appendingPathComponent(names[1]).appendingPathComponent("File-1.txt").path),
                   "多卷全部解压不丢第二个分区")

            let selected = try fixture.directory("multi-selected")
            try ContainerOperations.extract(image, entries: ["\(names[1])/File-1.txt"],
                                            to: selected, password: nil, validateSelection: true)
            expect(fixture.fm.fileExists(atPath: selected
                    .appendingPathComponent(names[1]).appendingPathComponent("File-1.txt").path),
                   "显式选择按卷 ID 精确定位")

            do {
                try ContainerOperations.extract(image, entries: ["NoSuchVolume/File.txt"],
                                                to: try fixture.directory("multi-unknown"), password: nil)
                expect(false, "未知卷明确报错")
            } catch {
                expect(true, "未知卷明确报错")
            }
            do {
                try ContainerOperations.extract(image, entries: ["\(names[0])/Missing.txt"],
                                                to: try fixture.directory("multi-missing"), password: nil,
                                                validateSelection: true)
                expect(false, "卷内不存在的条目明确报错")
            } catch {
                expect(true, "卷内不存在的条目明确报错")
            }
            expect(try ContainerOperations.stashPathIsAmbiguous(image, path: "File-0.txt", password: nil),
                   "无卷信息的暂存项在多卷镜像里判定为歧义")
            expect(!(try ContainerOperations.stashPathIsAmbiguous(image, path: "\(names[0])/File-0.txt",
                                                                  password: nil)),
                   "带卷 ID 的暂存项不歧义")
        } catch {
            expect(false, "多卷契约", error.localizedDescription)
        }
    }
}

private func testVerifyContract() {
    containerScenario("verify") { fixture in
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("payload.txt"))
        let image = try fixture.image("verify", from: source)
        do {
            try ContainerOperations.verify(image)
            expect(true, "原生 DMG 走 hdiutil verify")
        } catch {
            expect(false, "原生 DMG 走 hdiutil verify", error.localizedDescription)
        }
        let encryptedSource = try fixture.directory("encrypted-source")
        try Data("secret".utf8).write(to: encryptedSource.appendingPathComponent("secret.txt"))
        let password = "校验口令 " + UUID().uuidString
        let encrypted = try fixture.image("verify-encrypted", from: encryptedSource, password: password)
        do {
            try ContainerOperations.verify(encrypted)
            expect(false, "加密 DMG 无密码不得校验")
        } catch {
            if case ArchiveError.needsPassword = error {
                expect(true, "加密 DMG 无密码不得校验")
            } else {
                expect(false, "加密 DMG 无密码不得校验", error.localizedDescription)
            }
        }
        do {
            try ContainerOperations.verify(encrypted, password: "incorrect")
            expect(false, "加密 DMG 错误密码明确报 needsPassword")
        } catch {
            if case ArchiveError.needsPassword = error {
                expect(true, "加密 DMG 错误密码明确报 needsPassword")
            } else {
                expect(false, "加密 DMG 错误密码明确报 needsPassword", error.localizedDescription)
            }
        }
        do {
            try ContainerOperations.verify(encrypted, password: password)
            expect(true, "加密 DMG 正确密码可校验")
        } catch {
            expect(false, "加密 DMG 正确密码可校验", error.localizedDescription)
        }
    }
}

private func testEntryPointsUseContainerLayer() {
    containerScenario("entry points") { fixture in
        let source = try fixture.directory("source")
        try Data("payload".utf8).write(to: source.appendingPathComponent("File.txt"))
        let image = try fixture.image("entry", from: source)
        let destination = try fixture.directory("finder-out")
        let plan = PlannedExtraction(archive: image, destination: destination, onConflict: .skip)
        do {
            let skipped = try FinderJobRunner.extract(plan, password: nil)
            expect(skipped == 0
                   && fixture.fm.fileExists(atPath: destination.appendingPathComponent("File.txt").path),
                   "访达执行体走统一容器层解压原生 DMG")
        } catch {
            expect(false, "访达执行体走统一容器层解压原生 DMG", error.localizedDescription)
        }

        do {
            try ServiceExtraction.extract(image)
            let beside = image.deletingLastPathComponent().appendingPathComponent("File.txt")
            expect(fixture.fm.fileExists(atPath: beside.path), "系统服务入口解压原生 DMG 到包旁边")
            try? fixture.fm.removeItem(at: beside)
        } catch {
            expect(false, "系统服务入口解压原生 DMG 到包旁边", error.localizedDescription)
        }

        expect(FinderService.classify(ArchiveError.needsPassword).contains("密码"), "服务失败分类：密码缺失")
        expect(FinderService.classify(DMGError.hasLicenseAgreement).contains("许可协议"), "服务失败分类：许可协议")
        expect(FinderService.classify(ArchiveError.cancelled) == "已取消", "服务失败分类：取消")
    }
}

func runContainerSessionTests() {
    DMGMountCoordinator.shared.resetForTesting()
    testVolumeNaming()
    testNativeDMGDetection()
    testSingleVolumeListAndExtract()
    testMultiVolumeContract()
    testVerifyContract()
    testEntryPointsUseContainerLayer()
}
