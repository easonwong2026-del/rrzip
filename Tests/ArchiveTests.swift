// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  归档读写：解析、列表、编辑、校验

import Foundation

/// decodeEscapes
func testDecodeEscapes() {
    print("decodeEscapes")
    expect(Tar.decodeEscapes(#"\350\257\264\346\230\216.txt"#) == "说明.txt", "中文转义还原")
    expect(Tar.decodeEscapes("plain.txt") == "plain.txt", "无转义原样返回")
    expect(Tar.decodeEscapes(#"a\040b"#) == "a b", "空格转义还原")
}

/// zip 列表
func testZipListing() {
    print("zip 列表")
    do {
        let entries = try Tar.list(fixtures.appendingPathComponent("basic.zip"))
        expect(entries.count == 6, "条目数 = 6", "实际 \(entries.count)")
        expect(entries.contains { $0.path == "说明.txt" }, "中文文件名")
        expect(entries.contains { $0.path == "带 空格.txt" }, "含空格文件名")
        expect(entries.contains { $0.path == "照片/" && $0.isDirectory }, "目录识别")
        expect(entries.first { $0.path == "照片/城市/001.jpg" }?.size == 200_000, "文件大小")
    } catch {
        expect(false, "zip 列表", "\(error)")
    }
}

/// 目录折叠
func testDirectoryFolding() {
    print("目录折叠")
    do {
        let entries = try Tar.list(fixtures.appendingPathComponent("basic.zip"))
        let root = ArchiveModel.children(of: "", in: entries)
        expect(root.count == 3, "根层 3 项（说明.txt / 带 空格.txt / 照片/）", "实际 \(root.map(\.path))")
        expect(root.first?.isDirectory == true, "目录排在前面")

        let inner = ArchiveModel.children(of: "照片/", in: entries)
        expect(inner.count == 2, "照片/ 下 2 项", "实际 \(inner.map(\.path))")
        expect(inner.first?.path == "照片/城市/", "子目录合并成一行")

        let deep = ArchiveModel.children(of: "照片/城市/", in: entries)
        expect(deep.count == 1 && deep[0].path == "照片/城市/001.jpg", "深层只显示文件")
    } catch {
        expect(false, "目录折叠", "\(error)")
    }
}

/// tar.gz 列表
func testTgzListing() {
    print("tar.gz 列表")
    do {
        let entries = try Tar.list(fixtures.appendingPathComponent("bundle.tgz"))
        expect(entries.contains { $0.path == "readme.txt" }, "tgz 条目")
    } catch {
        expect(false, "tgz 列表", "\(error)")
    }
}

/// 加密 7z
func testEncrypted7z() {
    print("加密 7z")
    let encrypted = fixtures.appendingPathComponent("secret.7z")
    if FileManager.default.fileExists(atPath: encrypted.path) {
        do {
            _ = try Tar.list(encrypted)
            expect(false, "无密码应报 needsPassword")
        } catch ArchiveError.needsPassword {
            expect(true, "无密码时报 needsPassword")
        } catch {
            // libarchive 可能直接失败，交给上层换引擎
            expect(true, "libarchive 拒绝（可回退 7-Zip）")
        }

        do {
            let entries = try SevenZip.list(encrypted, password: "pw123")
            expect(entries.count >= 1, "7-Zip 带密码可列出")
        } catch {
            expect(false, "7-Zip 带密码列出", "\(error)")
        }
    } else {
        print("  - 跳过（无 7zz 或样本未生成）")
    }
}

/// 格式识别
func testFormatDetection() {
    print("格式识别")
    do {
        let zip = fixtures.appendingPathComponent("basic.zip")
        let byExt = FormatDetector.detect(zip)
        expect(byExt?.format.id == "zip", "zip 按后缀识别", "实际 \(byExt?.format.id ?? "nil")")
        expect(byExt?.source == .fileExtension, "后缀来源标记")

        // 改名成 .bin：后缀无效，应当靠魔数认出来
        let renamed = fixtures.appendingPathComponent("renamed.bin")
        try? FileManager.default.removeItem(at: renamed)
        try FileManager.default.copyItem(at: zip, to: renamed)
        let byMagic = FormatDetector.detect(renamed)
        expect(byMagic?.format.id == "zip", "改名后按魔数识别", "实际 \(byMagic?.format.id ?? "nil")")
        expect(byMagic?.source == .magic, "魔数来源标记")

        // 复合后缀
        let tgz = fixtures.appendingPathComponent("bundle.tgz")
        let compound = FormatDetector.detect(tgz)
        expect(compound?.compound?.id == "tar.gz", "复合后缀识别", "实际 \(compound?.compound?.id ?? "nil")")
        expect(compound?.format.id == "tar", "复合后缀回到基础格式")

        // 无后缀的 7z
        if let sevenZ = try? Data(contentsOf: fixtures.appendingPathComponent("secret.7z")) {
            let bare = fixtures.appendingPathComponent("bare_archive")
            try? sevenZ.write(to: bare)
            let detected = FormatDetector.detect(bare)
            expect(detected?.format.id == "7zip", "无后缀按魔数识别 7z", "实际 \(detected?.format.id ?? "nil")")
        }

        // 非归档文件不应误判
        let text = fixtures.appendingPathComponent("plain.txt")
        try? "just text\n".write(to: text, atomically: true, encoding: .utf8)
        expect(FormatDetector.detect(text) == nil, "普通文本不误判为归档")
    } catch {
        expect(false, "格式识别", "\(error)")
    }
}

/// 原地编辑
func testInPlaceEditing() {
    print("原地编辑")
    if SevenZip.isAvailable {
        do {
            let work = fixtures.appendingPathComponent("edit")
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try "one\n".write(to: work.appendingPathComponent("1.txt"), atomically: true, encoding: .utf8)
            try "two\n".write(to: work.appendingPathComponent("2.txt"), atomically: true, encoding: .utf8)
            let sub = work.appendingPathComponent("子目录")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try "three\n".write(to: sub.appendingPathComponent("3.txt"), atomically: true, encoding: .utf8)

            let archive = fixtures.appendingPathComponent("edit.zip")
            try? FileManager.default.removeItem(at: archive)
            try SevenZip.create(at: archive, from: [work.appendingPathComponent("1.txt")], format: "zip", password: nil, volume: nil)
            expect(try SevenZip.list(archive).count == 1, "初始 1 项")

            try SevenZip.add(archive, items: [work.appendingPathComponent("2.txt")])
            expect(try SevenZip.list(archive).count == 2, "加入根目录后 2 项")

            try SevenZip.add(archive, items: [sub.appendingPathComponent("3.txt")], prefix: "子目录/")
            let afterPrefix = try SevenZip.list(archive)
            expect(afterPrefix.contains { $0.path == "子目录/3.txt" }, "带前缀加入落到子目录",
                   "实际 \(afterPrefix.map(\.path))")

            try SevenZip.remove(archive, entries: ["1.txt"])
            let afterRemove = try SevenZip.list(archive)
            expect(afterRemove.count == 2, "删除后 2 项", "实际 \(afterRemove.count)")
            expect(!afterRemove.contains { $0.path == "1.txt" }, "被删条目已消失")
        } catch {
            expect(false, "原地编辑", "\(error)")
        }
    } else {
        print("  - 跳过（未找到 7zz）")
    }
}

/// 子项索引
func testChildIndex() {
    print("子项索引")
    do {
        let entries = try Tar.list(fixtures.appendingPathComponent("basic.zip"))
        let index = ArchiveModel.buildChildIndex(entries)
        for prefix in ["", "照片/", "照片/城市/"] {
            let legacy = ArchiveModel.children(of: prefix, in: entries).map(\.path)
            let indexed = (index[prefix] ?? []).map(\.path)
            expect(legacy == indexed, "前缀「\(prefix)」与旧实现一致", "旧=\(legacy) 新=\(indexed)")
        }

        // 10 万条目：建一次索引应在秒级以内，之后取层是 O(1)
        var big: [ArchiveEntry] = []
        big.reserveCapacity(100_000)
        for i in 0..<100_000 {
            big.append(ArchiveEntry(path: "dir\(i % 200)/sub\(i % 50)/file\(i).txt",
                                    size: 1, modified: "2026-11-05 10:00", mode: "-rw-r--r--"))
        }
        let started = Date()
        let bigIndex = ArchiveModel.buildChildIndex(big)
        let elapsed = Date().timeIntervalSince(started)
        expect(bigIndex.count > 300, "10 万条目建出多级目录", "实际 \(bigIndex.count) 层")
        expect(elapsed < 10.0, "10 万条目建索引 < 10s（CI runner 偏慢，留足余量）", "实际 \(String(format: "%.3f", elapsed))s")

        let started2 = Date()
        _ = bigIndex["dir7/sub7/"]
        expect(Date().timeIntervalSince(started2) < 0.05, "取一层是常数时间")
    } catch {
        expect(false, "子项索引", "\(error)")
    }
}

/// 原子写入
func testAtomicWrite() {
    print("原子写入")
    do {
        let out = fixtures.appendingPathComponent("atomic.zip")
        try? FileManager.default.removeItem(at: out)
        try "OLD".write(to: out, atomically: true, encoding: .utf8)

        let src = fixtures.appendingPathComponent("atomic-src.txt")
        try "NEW".write(to: src, atomically: true, encoding: .utf8)

        try ArchiveModel.writeArchive(at: out, from: [src], format: .zip, password: "", volume: nil)
        let afterSuccess = try Tar.list(out)
        expect(afterSuccess.contains { $0.name == "atomic-src.txt" }, "成功后目标被新内容替换")

        // 用一个不存在的输入制造失败：原来的包必须原样还在
        let before = try Data(contentsOf: out)
        let missing = fixtures.appendingPathComponent("missing-\(UUID().uuidString).txt")
        do {
            try ArchiveModel.writeArchive(at: out, from: [missing], format: .zip, password: "", volume: nil)
            expect(false, "缺失输入时应当报错")
        } catch {
            let after = try Data(contentsOf: out)
            expect(before == after, "创建失败后原包逐字节未变")

            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: fixtures.path))?
                .filter { $0.hasPrefix(".atomic-") } ?? []
            expect(leftovers.isEmpty, "失败后不残留临时文件", "实际 \(leftovers)")
        }
    } catch {
        expect(false, "原子写入", "\(error)")
    }
}

/// 完整性校验
func testVerify() {
    print("完整性校验")
    if SevenZip.isAvailable {
        do {
            let good = fixtures.appendingPathComponent("basic.zip")
            do { try SevenZip.verify(good); expect(true, "正常包校验通过") }
            catch { expect(false, "正常包校验通过", "\(error)") }

            // 截掉一半字节，模拟下载不完整
            let broken = fixtures.appendingPathComponent("broken.zip")
            let data = try Data(contentsOf: good)
            try data.prefix(data.count / 2).write(to: broken)
            var failed = false
            do { try SevenZip.verify(broken) } catch { failed = true }
            expect(failed, "截断的包校验失败")
        } catch {
            expect(false, "完整性校验", "\(error)")
        }
    } else {
        print("  - 跳过（未找到 7zz）")
    }
}

func runArchiveTests() {
    testDecodeEscapes()
    testZipListing()
    testDirectoryFolding()
    testTgzListing()
    testTarVerboseMetadata()
    testSevenZipListingDiagnostics()
    testSevenZipVerifyPasswordDiagnostics()
    testEncrypted7z()
    testFormatDetection()
    testInPlaceEditing()
    testChildIndex()
    testArchiveEntryAndIndexAlgorithms()
    testBatchStashAndPathDedup()
    testParsersAndFormatDetection()
    testAtomicWrite()
    testVerify()
}

private func testTarVerboseMetadata() {
    print("bsdtar 列表 · 时间、locale 与文件类型")
    let calendar = Calendar(identifier: .gregorian)
    let now = calendar.date(from: DateComponents(year: 2026, month: 1, day: 5))!
    let link = Tar.parse(#"lrwxrwxrwx  0 0 0 0 Dec 31 21:48 docs/alias -> ../\350\257\264\346\230\216.txt"#, now: now)
    expect(link?.path == "docs/alias", "软链名剥离目标")
    expect(link?.symlinkTarget == "../说明.txt", "兼容非 UTF-8 locale 的八进制目标")
    expect(link?.modifiedDate.map { calendar.component(.year, from: $0) } == 2025, "年初正确解析去年最近日期")
    let regular = Tar.parse("-rwSr--r-T  0 0 0 12 Jan  5  2025 file -> name", now: now)
    expect(regular?.path == "file -> name", "普通文件名保留箭头")
    expect(regular?.mode == "-rwSr--r-T", "保留 S 与 T 权限位")
    expect(regular?.modifiedDate == calendar.date(from: DateComponents(year: 2025, month: 1, day: 5)),
           "带年份的不规则空格日期可解析")
    for mode in ["brw-rw----", "crw-rw----", "prw-r-----", "srwxrwxrwx"] {
        expect(Tar.parse("\(mode) 0 root wheel 0 Apr 25  2022 special")?.mode == mode, "支持 \(mode) 模式")
    }
    expect(Tar.parse("malformed listing") == nil, "拒绝无效列表行")

    let env = Process()
    env.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    env.arguments = ["LC_ALL=zh_CN.UTF-8", "LC_TIME=fr_FR.UTF-8",
                     Bundle.main.executableURL!.path, "--tar-locale", fixtures.path]
    do {
        try env.run()
        env.waitUntilExit()
        expect(env.terminationStatus == 0, "父进程 LC_ALL / LC_TIME 不影响英文日期或中文路径")
    } catch {
        expect(false, "运行 locale 回归测试", "\(error)")
    }
}

private func testSevenZipListingDiagnostics() {
    print("7-Zip 列表 · 密码与损坏诊断")
    guard SevenZip.isAvailable else { return }
    for ext in ["7z", "zip"] {
        let url = fixtures.appendingPathComponent("encrypted-name-broken.\(ext)")
        do {
            try Data("plain text".utf8).write(to: url)
            _ = try SevenZip.list(url)
            expect(false, "损坏 \(ext) 应报错")
        } catch ArchiveError.tool(let message) {
            expect(!message.isEmpty, "损坏 \(ext) 保留引擎诊断")
        } catch {
            expect(false, "损坏 \(ext) 被误判", "\(error)")
        }
    }
    let encrypted = fixtures.appendingPathComponent("secret.7z")
    for password in [nil, "wrong"] {
        do {
            _ = try SevenZip.list(encrypted, password: password)
            expect(false, "应识别头加密归档的缺失或错误密码")
        } catch ArchiveError.needsPassword {
            expect(true, "7-Zip 的明确密码诊断会弹出密码提示")
        } catch {
            expect(false, "7-Zip 加密诊断未识别", "\(error)")
        }
    }
    let listing = SevenZip.parseList("""
        Path = folder/link
        Size = 0
        Modified = 2025-01-05 13:24:19.312
        Mode = lrwxrwxrwx
        Symbolic Link = ../data

        Path = second-link
        Target = data
        """)
    expect(listing.first?.symlinkTarget == "../data", "读取 Symbolic Link 字段")
    expect(listing.last?.symlinkTarget == "data", "读取 Target 字段")
    let date = Calendar(identifier: .gregorian).date(
        from: DateComponents(year: 2025, month: 1, day: 5, hour: 13, minute: 24, second: 19))
    expect(listing.first?.modifiedDate == date, "7-Zip 时间保留秒")
    expect(listing.last?.modifiedDate == nil, "没有时间的条目保持无日期")
}

private func testSevenZipVerifyPasswordDiagnostics() {
    print("7-Zip 校验 · 条目密码诊断与批量跳过")
    guard SevenZip.isAvailable else { return }
    let input = fixtures.appendingPathComponent("src/说明.txt")
    let zip = fixtures.appendingPathComponent("verify-locked.zip")
    let seven = fixtures.appendingPathComponent("verify-locked.7z")
    do {
        try SevenZip.create(at: zip, from: [input], format: "zip", password: "pw123", volume: nil)
        try SevenZip.run(["a", "-t7z", "-y", "-ppw123", "-mhe=off", seven.path, "--", input.path],
                         captureOutput: false)
        for url in [zip, seven] {
            for password in [nil, "incorrect"] {
                do {
                    try SevenZip.verify(url, password: password)
                    expect(false, "加密载荷校验应要求密码")
                } catch ArchiveError.needsPassword {
                    expect(true, "正确识别 \(url.pathExtension) 载荷的密码诊断")
                }
            }
            try SevenZip.verify(url, password: "pw123")
            expect(true, "正确密码通过 \(url.pathExtension) 的实际完整性校验")
        }
        MainActor.assumeIsolated {
            let batch = BatchRunner(urls: [zip, seven], mode: .verify)
            batch.start()
            expect(waitUntil(10, { !batch.running }), "校验加密归档的批次会正常收尾")
            expect(batch.jobs.allSatisfy { $0.state == .skipped }, "批量校验把两种数据加密归档标记为跳过")
        }
    } catch { expect(false, "条目级密码诊断", "\(error)") }
}

private func testBatchStashAndPathDedup() {
    print("批量算法 · 暂存批量去重、同名冲突保序与单调碰撞游标")

    // 1. FinderJobPlanner.planExtraction(.newFolder) 在磁盘存在空洞时保持最小可用序号
    let gapDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-gap-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: gapDir) }
    do {
        try FileManager.default.createDirectory(at: gapDir.appendingPathComponent("dup", isDirectory: true),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gapDir.appendingPathComponent("dup 3", isDirectory: true),
                                                withIntermediateDirectories: true)
        let archives = (0..<3).map { gapDir.appendingPathComponent("dup.\($0 == 0 ? "zip" : "7z")") }
        let names = FinderJobPlanner.planExtraction(of: archives, mode: .newFolder)
            .map(\.destination.lastPathComponent)
        expect(names == ["dup 2", "dup 4", "dup 5"], "单调游标在磁盘存在序号空洞时仍选出最小可用序号",
               "实际=\(names)")

        // 2. UniquePath.file 单调游标：复合扩展名 + 磁盘/保留集合空洞
        let baseArchive = gapDir.appendingPathComponent("backup.tar.gz")
        try Data().write(to: baseArchive)
        var reserved: Set<String> = ["backup 3.tar.gz"]
        var cursor = 1
        var allocated: [String] = []
        for _ in 0..<3 {
            let url = UniquePath.file(baseArchive, avoidingFilenames: reserved, nextIndex: &cursor)
            reserved.insert(url.lastPathComponent.lowercased())
            allocated.append(url.lastPathComponent)
        }
        expect(allocated == ["backup 2.tar.gz", "backup 4.tar.gz", "backup 5.tar.gz"],
               "UniquePath.file 单调游标保留复合后缀并跳过磁盘与保留集空洞",
               "实际=\(allocated)")
        expect(cursor == 6, "UniquePath.file 单调游标递增至下一待探测序号", "实际=\(cursor)")

        // 3. InPlaceAddConflict.classify 并行集合去重并保留首次出现顺序
        let d1 = gapDir.appendingPathComponent("d1", isDirectory: true)
        let d2 = gapDir.appendingPathComponent("d2", isDirectory: true)
        try FileManager.default.createDirectory(at: d1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: d2, withIntermediateDirectories: true)
        let f1b = d1.appendingPathComponent("b.txt")
        let f1a = d1.appendingPathComponent("a.txt")
        let f2b = d2.appendingPathComponent("b.txt")
        let f2a = d2.appendingPathComponent("a.txt")
        for f in [f1b, f1a, f2b, f2a] { try Data("x".utf8).write(to: f) }
        let existing = [
            ArchiveEntry(path: "a.txt", size: 1, modified: "", mode: "-rw-r--r--"),
            ArchiveEntry(path: "b.txt", size: 1, modified: "", mode: "-rw-r--r--"),
            ArchiveEntry(path: "b.txt", size: 0, modified: "", mode: "drwxr-xr-x")
        ]
        let classified = InPlaceAddConflict.classify(items: [f1b, f1a, f2b, f2a], existing: existing)
        expect(classified == .overwritable(["b.txt", "a.txt"]),
               "InPlaceAddConflict.classify 保持首次出现顺序、去重且同名条目取首项",
               "实际=\(classified)")
    } catch {
        expect(false, "批量路径去重测试准备失败", "\(error)")
    }

    // 4. ArchiveModel.addSelectionToStash 批量去重与跨包保留
    MainActor.assumeIsolated {
        let model = ArchiveModel()
        let aURL = URL(fileURLWithPath: "/tmp/a.zip")
        let bURL = URL(fileURLWithPath: "/tmp/b.zip")
        let list = [
            ArchiveEntry(path: "dir/", size: 0, modified: "", mode: "drwxr-xr-x"),
            ArchiveEntry(path: "x.txt", size: 10, modified: "", mode: "-rw-r--r--"),
            ArchiveEntry(path: "y.txt", size: 20, modified: "", mode: "-rw-r--r--")
        ]
        model.trail = [ArchiveModel.Frame(archive: aURL, entries: list, engine: .libarchive)]
        model.selection = Set(list.map(\.id))
        model.addSelectionToStash()
        expect(model.stash.map(\.path) == ["x.txt", "y.txt"], "批量加入暂存跳过目录并保留顺序")
        model.selection = Set(list.map(\.id))
        model.addSelectionToStash()
        expect(model.stash.count == 2, "同包重复加入不产生重复项")
        model.trail = [ArchiveModel.Frame(archive: bURL, entries: list, engine: .libarchive)]
        model.selection = ["x.txt"]
        model.addSelectionToStash()
        expect(model.stash.count == 3, "不同归档同名路径允许共存")
        model.clearStash()
    }
}

private func testParsersAndFormatDetection() {
    print("解析与探测 · 静态格式表、零正则分卷与单遍字节扫描历法")

    // 1. FormatDetector.detectByExtension 复合后缀、分卷与前导点边界
    let fmBase = URL(fileURLWithPath: "/tmp")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent("a.TAR.GZ"))?.compound?.id == "tar.gz",
           "大写复合后缀 tar.gz 识别")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent("a.zip.001"))?.split?.id == "zip-numeric",
           "zip.001 分卷识别")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent("a.7Z.012"))?.split?.id == "7z-numeric",
           "大写 7Z.012 分卷识别")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent("a.Z01"))?.split?.id == "zip-spanned",
           "大写 Z01 分卷识别")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent("a.z1")) == nil,
           "一位数字 .z1 不误判为分卷")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent("a.zip.01")) == nil,
           "两位数字 .zip.01 不误判为分卷")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent(".zip")) == nil,
           "前导点 .zip 不误判为普通后缀")
    expect(FormatDetector.detectByExtension(fmBase.appendingPathComponent(".hidden.zip"))?.format.id == "zip",
           "前导点隐藏文件 .hidden.zip 正常识别为 zip")

    // 2. SevenZip.parseList 闰年、非法日期与属性权限段提取
    let parsed7z = SevenZip.parseList("""
        Path = leap.txt
        Size = 42
        Modified = 2024-02-29 12:30:45

        Path = bad-leap.txt
        Size = 7
        Modified = 2026-02-29 12:30:45

        Path = dir/sub
        Folder = +
        Size = 999
        Attributes = D drwxr-x---
        """)
    expect(parsed7z.count == 3, "解析三条 7z 边界测试记录")
    let expectedLeap = Calendar(identifier: .gregorian).date(
        from: DateComponents(year: 2024, month: 2, day: 29, hour: 12, minute: 30, second: 45))
    expect(parsed7z.first?.modifiedDate == expectedLeap, "闰年 2024-02-29 正常解析且与 Gregorian 一致")
    expect(parsed7z[1].modifiedDate == nil, "非闰年 2026-02-29 拒绝为 nil")
    expect(parsed7z[2].path == "dir/sub/" && parsed7z[2].size == 0 && parsed7z[2].mode == "drwxr-x---",
           "7z 目录条目补尾斜杠、归零大小并从 Attributes 提取 POSIX 权限")

    // 3. Tar.parse 设备号、硬链、扩展权限标记与闰年日期
    let calendar = Calendar(identifier: .gregorian)
    let refNow = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
    let devEntry = Tar.parse("crw-rw-rw-  0 root wheel 3, 2 Feb 29  2024 dev/null", now: refNow)
    expect(devEntry?.path == "dev/null" && devEntry?.size == 0
           && devEntry?.modifiedDate == calendar.date(from: DateComponents(year: 2024, month: 2, day: 29)),
           "Tar.parse 正确解析主次设备号与闰年日期")
    let hardEntry = Tar.parse("hrw-r--r--@ 0 root wheel 128 Feb 28 08:15 a/hard link to a/orig", now: refNow)
    expect(hardEntry?.path == "a/hard" && hardEntry?.symlinkTarget == nil && hardEntry?.mode == "hrw-r--r--@"
           && hardEntry?.size == 128,
           "Tar.parse 正确剥离硬链目标并保留扩展属性后缀")

    // 4. InProcessArchive.listSummary localtime_r 日期格式化与 C 指针权限裁剪与 DateFormatter 等价
    do {
        let summary = try InProcessArchive.listSummary(fixtures.appendingPathComponent("basic.zip"))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let allDatesMatch = summary.entries.allSatisfy { entry in
            guard let date = entry.modifiedDate else { return entry.modified == "—" }
            return entry.modified == formatter.string(from: date)
        }
        let allModesTrimmed = summary.entries.allSatisfy { entry in
            !entry.mode.isEmpty && entry.mode.first != " " && entry.mode.last != " "
        }
        expect(!summary.entries.isEmpty && allDatesMatch,
               "InProcessArchive.listSummary 栈缓冲日期格式化与 DateFormatter 严格一致")
        expect(allModesTrimmed, "InProcessArchive.listSummary C 指针权限字符串已去除首尾空白")
    } catch {
        expect(false, "InProcessArchive.listSummary 回归验证", "\(error)")
    }

    // 5. Tar.parse 超长数字防溢出回归（不得 SIGTRAP 崩溃且语义与旧实现等价）
    let overflowDay = Tar.parse("-rw-r--r-- 0 root wheel 10 Jan 99999999999999999999 2024 a.txt", now: refNow)
    expect(overflowDay?.path == "a.txt" && overflowDay?.size == 10 && overflowDay?.modifiedDate == nil,
           "Tar.parse 超长日期天字段不崩溃且 modifiedDate 为 nil")
    expect(Tar.parse("-rw-r--r-- 0 root wheel 10 Jan 1 99999999999999999999 a.txt", now: refNow) == nil,
           "Tar.parse 超长年份字段不崩溃并拒绝")
    expect(Tar.parse("-rw-r--r-- 0 root wheel 10 Jan 1 12:99999999999999999999 a.txt", now: refNow) == nil,
           "Tar.parse 超长分钟字段不崩溃并拒绝")

    // 6. Tar.parse 与 SevenZip.parseList 在 UTC≥0 夏令时回拨重叠时段与旧实现精确对齐
    let savedTZ = NSTimeZone.default
    defer { NSTimeZone.default = savedTZ }
    for (tzID, tarLine, tarNowComps, tarExpectedComps, szTime) in [
        (
            "Europe/London",
            "-rw-r--r-- 0 root wheel 10 Oct 27 01:30 a.txt",
            DateComponents(year: 2024, month: 11, day: 1),
            DateComponents(year: 2024, month: 10, day: 27, hour: 1, minute: 30),
            "2024-10-27 01:30:00"
        ),
        (
            "Australia/Sydney",
            "-rw-r--r-- 0 root wheel 10 Apr  7 02:30 a.txt",
            DateComponents(year: 2024, month: 4, day: 10),
            DateComponents(year: 2024, month: 4, day: 7, hour: 2, minute: 30),
            "2024-04-07 02:30:00"
        )
    ] {
        if let tz = TimeZone(identifier: tzID) {
            NSTimeZone.default = tz
            let cal = Calendar(identifier: .gregorian)
            let dstNow = cal.date(from: tarNowComps)!
            let expectedTar = cal.date(from: tarExpectedComps)
            let actualTar = Tar.parse(tarLine, now: dstNow)?.modifiedDate
            expect(actualTar == expectedTar,
                   "Tar.parse 在 \(tzID) 夏令时回拨重叠时段与 Calendar 精确一致",
                   "实际=\(String(describing: actualTar)) 期望=\(String(describing: expectedTar))")

            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let expectedSz = fmt.date(from: szTime)
            let actualSz = SevenZip.parseList("Path = dst.txt\nModified = \(szTime)\n").first?.modifiedDate
            expect(actualSz == expectedSz,
                   "SevenZip.parseList 在 \(tzID) 夏令时回拨重叠时段与 DateFormatter 精确一致",
                   "实际=\(String(describing: actualSz)) 期望=\(String(describing: expectedSz))")
        } else {
            expect(false, "加载测试时区 \(tzID)")
        }
    }
    if let london = TimeZone(identifier: "Europe/London") {
        NSTimeZone.default = london
        let gapEntry = SevenZip.parseList("Path = gap.txt\nModified = 2024-03-31 01:30:00\n").first
        expect(gapEntry?.modifiedDate == nil, "SevenZip.parseList 在 Europe/London 春季跳变不存在时刻返回 nil")
    }

    // 7. SevenZip.parseList CRLF (\r\n) 多条目解析回归
    let crlfEntries = SevenZip.parseList(
        "Path = a.txt\r\nSize = 42\r\nAttributes = A -rw-r--r--\r\n\r\nPath = b.txt\r\nSize = 7\r\n"
    )
    expect(crlfEntries.count == 2, "SevenZip.parseList 正确按 CRLF 空行拆出两条记录", "实际=\(crlfEntries.count)")
    expect(crlfEntries.first?.path == "a.txt" && crlfEntries.first?.size == 42
           && crlfEntries.first?.mode == "-rw-r--r--",
           "SevenZip.parseList CRLF 首条路径/大小/权限无尾 \\r 污染")
    expect(crlfEntries.last?.path == "b.txt" && crlfEntries.last?.size == 7,
           "SevenZip.parseList CRLF 次条路径与大小准确")
}

private func testArchiveEntryAndIndexAlgorithms() {
    print("归档条目与索引 · UTF-8 切片命名、自然序排序、搜索过滤与前缀计数")

    // 1. ArchiveEntry.name / ext 与 NSString 边界严格一致
    let edgePaths = [
        "", "/", "///", "a/b", "a/b/", "a//b///", ".gitignore", "..", "...",
        "..a", ".a.txt", "foo.", "a.b/foo", "foo.TXT/", "照片/城市/001.JPG"
    ]
    for path in edgePaths {
        let entry = ArchiveEntry(path: path, size: 1, modified: "", mode: "-rw-r--r--")
        let ns = path as NSString
        let expectedName = ns.lastPathComponent.isEmpty ? path : ns.lastPathComponent
        let expectedExt = ns.pathExtension.lowercased()
        expect(entry.name == expectedName, "name 等价：\(path.debugDescription)",
               "实际=\(entry.name) 期望=\(expectedName)")
        expect(entry.ext == expectedExt, "ext 等价：\(path.debugDescription)",
               "实际=\(entry.ext) 期望=\(expectedExt)")
    }

    // 2. ArchiveIndex.sortEntries(.name) 与 localizedStandardCompare 严格等价
    let sortNames = [
        "file_10.txt", "file_2.txt", "file_1.txt", "file_01.txt", "file_001.txt",
        "a-b", "a_b", "a.b", "ab", "a", "A", "b", "B", "说明.txt", "照片.jpg",
        "café.txt", "cafe.txt", "-10", "-2", "1.10", "1.2", "99999999999999999999", "100000000000000000000"
    ]
    let unsortedEntries = sortNames.map {
        ArchiveEntry(path: "d/\($0)", size: 1, modified: "", mode: "-rw-r--r--")
    }
    let expectedAsc = unsortedEntries.sorted {
        $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }.map(\.path)
    let actualAsc = ArchiveIndex.sortEntries(unsortedEntries, by: .name, ascending: true).map(\.path)
    expect(actualAsc == expectedAsc, "sortEntries(.name, asc) 与 localizedStandardCompare 逐项等价")

    let expectedDesc = unsortedEntries.sorted {
        $1.name.localizedStandardCompare($0.name) == .orderedAscending
    }.map(\.path)
    let actualDesc = ArchiveIndex.sortEntries(unsortedEntries, by: .name, ascending: false).map(\.path)
    expect(actualDesc == expectedDesc, "sortEntries(.name, desc) 与 localizedStandardCompare 逐项等价")

    // 3. ArchiveIndex.filterEntries 与 localizedCaseInsensitiveContains 等价（含非 ASCII 与连字）
    let searchPool = [
        "alpha/BETA_123.txt", "docs/README.md", "照片/城市/001.jpg",
        "strasse/Straße.txt", "cafe/Café.txt", "fullwidth/ＡＢＣ.txt"
    ].map { ArchiveEntry(path: $0, size: 1, modified: "", mode: "-rw-r--r--") }
    for kw in ["beta", "README", "照片", "ss", "abc", "café", "不存在"] {
        let expected = searchPool.filter { $0.path.localizedCaseInsensitiveContains(kw) }.map(\.path)
        let actual = ArchiveIndex.filterEntries(searchPool, matching: kw).map(\.path)
        expect(actual == expected, "filterEntries(\(kw)) 与 Foundation 等价")
    }

    // 4. ArchiveIndex.childCount 与 children.count 一致，buildTree 支持乱序输入
    let mixedEntries = [
        ArchiveEntry(path: "b/2.txt", size: 1, modified: "", mode: "-rw-r--r--"),
        ArchiveEntry(path: "b/1.txt", size: 1, modified: "", mode: "-rw-r--r--"),
        ArchiveEntry(path: "a/sub/x.txt", size: 1, modified: "", mode: "-rw-r--r--"),
        ArchiveEntry(path: "a/sub/y.txt", size: 1, modified: "", mode: "-rw-r--r--"),
        ArchiveEntry(path: "root.txt", size: 1, modified: "", mode: "-rw-r--r--")
    ]
    for prefix in ["", "a/", "a/sub/", "b/", "missing/"] {
        expect(ArchiveIndex.childCount(of: prefix, in: mixedEntries)
               == ArchiveIndex.children(of: prefix, in: mixedEntries).count,
               "childCount 与 children.count 一致：\(prefix)")
    }
    let unsortedIndex: [String: [ArchiveEntry]] = [
        "": [
            ArchiveEntry(path: "z/", size: 0, modified: "", mode: "drwxr-xr-x"),
            ArchiveEntry(path: "a/", size: 0, modified: "", mode: "drwxr-xr-x"),
            ArchiveEntry(path: "a/", size: 0, modified: "", mode: "drwxr-xr-x")
        ]
    ]
    let tree = ArchiveIndex.buildTree(from: unsortedIndex)
    expect(tree.map(\.name) == ["a", "z"], "buildTree 对乱序/重复目录输入仍去重并排序")

    // 5. ext 对含空格后缀与 4+ 前导点与 NSString.pathExtension 一致
    for (path, expected) in [("foo.txt copy", ""), ("report.v1 final", ""),
                             ("backup.zip ", ""), ("a. ", "")] {
        let actual = ArchiveEntry(path: path, size: 1, modified: "", mode: "-rw-r--r--").ext
        expect(actual == expected, "ext 遇 ASCII 空格拒绝：\(path.debugDescription)",
               "实际=\(actual) 期望=\(expected)")
    }
    for (path, expected) in [("....txt", "txt"), ("a/....zip", "zip"), ("....zip", "zip")] {
        let actual = ArchiveEntry(path: path, size: 1, modified: "", mode: "-rw-r--r--").ext
        expect(actual == expected, "ext 4+ 前导点对齐 NSString：\(path.debugDescription)",
               "实际=\(actual) 期望=\(expected)")
    }
    expect(ArchiveEntry(path: "a/....zip", size: 1, modified: "", mode: "-rw-r--r--").isArchive,
           "4+ 前导点的 .zip 仍识别为归档格式")

    // 6. 65 位有效数字与混合非 ASCII 时排序回退 Foundation，与 localizedStandardCompare 一致
    let longDigits = "1" + String(repeating: "0", count: 64)
    func sortedByFoundation(_ names: [String]) -> [String] {
        names.map { ArchiveEntry(path: "d/\($0)", size: 1, modified: "", mode: "-rw-r--r--") }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map(\.path)
    }
    for names in [["2", longDigits], ["15", longDigits, "12é"], ["a", "B"], ["ch", "ci"]] {
        let entries = names.map {
            ArchiveEntry(path: "d/\($0)", size: 1, modified: "", mode: "-rw-r--r--")
        }
        let actual = ArchiveIndex.sortEntries(entries, by: .name, ascending: true).map(\.path)
        let expected = sortedByFoundation(names)
        expect(actual == expected, "sortEntries 与 localizedStandardCompare 一致：\(names.debugDescription)",
               "实际=\(actual) 期望=\(expected)")
    }

    // 7. 无尾 `/` 显式目录仍归入目录区并排在普通文件之前
    let explicitDirEntries = [
        ArchiveEntry(path: "b_dir", size: 0, modified: "", mode: "drwxr-xr-x"),
        ArchiveEntry(path: "z_dir/f.txt", size: 1, modified: "", mode: "-rw-r--r--"),
        ArchiveEntry(path: "a_file.txt", size: 1, modified: "", mode: "-rw-r--r--")
    ]
    let explicitChildren = ArchiveIndex.children(of: "", in: explicitDirEntries)
    expect(explicitChildren.map(\.path) == ["b_dir", "z_dir/", "a_file.txt"],
           "children 把无尾 / 显式目录排在普通文件之前",
           "实际=\(explicitChildren.map(\.path))")
    expect(ArchiveIndex.childCount(of: "", in: explicitDirEntries) == explicitChildren.count,
           "childCount 与 children.count 在显式目录场景一致")

    // 8. NFC 目录与 NFD 子文件规范等价（与 buildChildIndex 一致）
    let nfcDir = "caf\u{00E9}/"
    let nfdEntries = [
        ArchiveEntry(path: nfcDir, size: 0, modified: "", mode: "drwxr-xr-x"),
        ArchiveEntry(path: "cafe\u{0301}/a.txt", size: 1, modified: "", mode: "-rw-r--r--")
    ]
    expect(ArchiveIndex.childCount(of: nfcDir, in: nfdEntries) == 1,
           "childCount 对 NFC 前缀与 NFD 子文件规范等价",
           "实际=\(ArchiveIndex.childCount(of: nfcDir, in: nfdEntries))")
    expect(ArchiveIndex.children(of: nfcDir, in: nfdEntries).map(\.path) == ["cafe\u{0301}/a.txt"],
           "children 对 NFC 前缀与 NFD 子文件规范等价",
           "实际=\(ArchiveIndex.children(of: nfcDir, in: nfdEntries).map(\.path))")
    expect(ArchiveIndex.buildChildIndex(nfdEntries)[nfcDir]?.count == 1,
           "buildChildIndex 对 NFC/NFD 目录归为同一层",
           "实际=\(ArchiveIndex.buildChildIndex(nfdEntries)[nfcDir]?.count ?? -1)")
}
