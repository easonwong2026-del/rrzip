// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  进程内读归档：Quick Look 扩展起不了子进程，改走 libarchive。
//  这里拿它和 bsdtar 的结果对齐，保证两条路读同一份包得到同样的东西。

import AppKit
import Foundation

/// 与 `Tar.list` 逐项对齐：路径、大小、目录判定
func testInProcessMatchesTar() {
    print("进程内读取 · 与 bsdtar 对齐")
    for name in ["basic.zip", "bundle.tgz"] {
        let url = fixtures.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            expect(false, "样例包 \(name) 不存在")
            continue
        }
        do {
            let viaTar = try Tar.list(url, passphrase: nil)
            let viaLib = try InProcessArchive.list(url, passphrase: nil)
            expect(viaLib.count == viaTar.count, "\(name) 条目数一致",
                   "tar \(viaTar.count) / libarchive \(viaLib.count)")

            let tarMap = Dictionary(uniqueKeysWithValues: viaTar.map { ($0.path, $0) })
            var mismatch: String?
            for entry in viaLib {
                guard let other = tarMap[entry.path] else {
                    mismatch = "多出 \(entry.path)"; break
                }
                if other.size != entry.size { mismatch = "\(entry.path) 大小 \(other.size)≠\(entry.size)"; break }
                if other.isDirectory != entry.isDirectory { mismatch = "\(entry.path) 目录判定不一致"; break }
            }
            expect(mismatch == nil, "\(name) 每一项都对得上", mismatch ?? "")
        } catch {
            expect(false, "\(name) 进程内读取失败", "\(error)")
        }
    }
}

/// 改名 / 没后缀的包：按内容识别，不看后缀
func testInProcessSniffsContent() {
    print("进程内读取 · 按内容识别")
    let url = fixtures.appendingPathComponent("renamed.bin")
    guard FileManager.default.fileExists(atPath: url.path) else {
        expect(false, "样例包 renamed.bin 不存在")
        return
    }
    do {
        let entries = try InProcessArchive.list(url, passphrase: nil)
        expect(!entries.isEmpty, "改名的 zip 也能列出条目", "得到 \(entries.count) 项")
    } catch {
        expect(false, "改名的 zip 读取失败", "\(error)")
    }
}

/// 加密包：必须报「需要密码」，不能报成格式错误
func testInProcessEncryptedNeedsPassword() {
    print("进程内读取 · 加密包")
    let url = fixtures.appendingPathComponent("secret.7z")
    guard FileManager.default.fileExists(atPath: url.path) else {
        print("  - 没有 secret.7z（缺 7zz），跳过")
        return
    }
    do {
        _ = try InProcessArchive.list(url, passphrase: nil)
        expect(false, "加密包没报错")
    } catch ArchiveError.needsPassword {
        expect(true, "加密包报需要密码")
    } catch {
        expect(false, "加密包报错类型不对", "\(error)")
    }

    // libarchive 不支持「头加密」的 7z（bsdtar 原话：The archive header is
    // encrypted, but currently not supported），给了密码也一样。这种场景的正确
    // 表现就是继续提示去主程序——那里有 7zz。
    do {
        _ = try InProcessArchive.list(url, passphrase: "pw123")
        expect(false, "头加密 7z 应当仍报需要密码")
    } catch ArchiveError.needsPassword {
        expect(true, "头加密 7z 即使给了密码也如实上报（由主程序处理）")
    } catch {
        expect(false, "头加密 7z 报错类型不对", "\(error)")
    }
}

/// 不是压缩包：给出真实原因，而不是一句笼统的失败
func testInProcessRejectsGarbage() {
    print("进程内读取 · 非法文件")
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-garbage-\(UUID().uuidString).zip")
    defer { try? FileManager.default.removeItem(at: url) }
    do {
        try Data("not an archive at all".utf8).write(to: url)
        _ = try InProcessArchive.list(url, passphrase: nil)
        expect(false, "垃圾文件竟然读出来了")
    } catch {
        let text = error.localizedDescription
        expect(text.contains("无法识别"), "给出可读的原因", text)
    }
}

func runInProcessArchiveTests() {
    testInProcessMatchesTar()
    testInProcessSniffsContent()
    testInProcessEncryptedNeedsPassword()
    testInProcessRejectsGarbage()
    testOpenFailureIsNotPasswordPrompt()
    testInProcessEncryptedZip()
    testInProcessMetadata()
    testZipAndSevenZipLinkMetadata()
    testStreamingSummary()
    testPreviewProviderCompletion()
    testPreviewProviderEntryKinds()
    testIndexedZIP()
    testIndexedZIPSummaryLimit()
    MainActor.assumeIsolated { testIndexedZIPModelAndJobs() }
}

private func testPreviewProviderEntryKinds() {
    let fm = FileManager.default
    let directory = fixtures.appendingPathComponent("preview-kinds")
    let archive = fixtures.appendingPathComponent("preview-kinds.tar")
    do {
        let app = directory.appendingPathComponent("Example.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        let link = directory.appendingPathComponent("Shortcut")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "Example.app")
        try Tar.create(at: archive, from: [app, link], format: "tar")
        MainActor.assumeIsolated {
            let provider = PreviewProvider(nibName: nil, bundle: nil)
            var finished = false
            provider.preparePreviewOfFile(at: archive) { _ in finished = true }
            expect(waitUntil { finished }, "快速查看完成含应用包和软链的真实归档")
            guard let scroll = provider.view.subviews.compactMap({ $0 as? NSScrollView }).first,
                  let table = scroll.documentView as? NSTableView else {
                return expect(false, "快速查看提供实际条目表格")
            }
            let styles = (0..<table.numberOfRows).compactMap { row -> (String, Bool, String)? in
                guard let name = provider.tableView(table, viewFor: table.tableColumns[0], row: row) as? NSTableCellView,
                      let size = provider.tableView(table, viewFor: table.tableColumns[1], row: row) as? NSTextField,
                      let text = name.textField?.stringValue else { return nil }
                return (text, name.imageView?.image != nil, size.stringValue)
            }
            for name in ["Example.app", "Shortcut"] {
                expect(styles.contains { $0.0 == name && $0.1 && $0.2 == "—" },
                       "快速查看为 \(name) 显示图标和空大小")
            }
        }
    } catch {
        expect(false, "快速查看条目语义夹具", error.localizedDescription)
    }
}

private func testStreamingSummary() {
    print("快速查看 · 流式总大小、条目限额和副标题")
    let fm = FileManager.default
    let source = fixtures.appendingPathComponent("preview-summary")
    let archive = fixtures.appendingPathComponent("preview-summary.tar")
    do {
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        let count = 303
        let bytes = Data(repeating: 25, count: 17)
        for index in 0..<count { try bytes.write(to: source.appendingPathComponent("\(index).txt")) }
        try Tar.create(at: archive, from: [source], format: "tar")
        let summary = try InProcessArchive.listSummary(archive)
        expect(summary.entries.count == 300, "预览只分配前 300 条")
        expect(summary.totalCount == count + 1, "总数包含第 300 项之后的条目和目录")
        expect(summary.totalBytes == Int64(count * bytes.count), "总大小统计截断范围之外的文件且不计目录")
        let zero = try InProcessArchive.listSummary(archive, limit: 0)
        expect(zero.entries.isEmpty && zero.totalCount == summary.totalCount && zero.totalBytes == summary.totalBytes,
               "零条分配仍可统计整包大小")
        expect(FileKind(summary.entries[0]).symbol == "folder.fill", "目录使用文件夹图标")
        expect(FileKind(ext: "png").symbol == "photo.fill" && FileKind(ext: "pdf").symbol == "doc.text.fill",
               "图片和 PDF 预览使用不同符号")

        MainActor.assumeIsolated {
            expect(PreviewProvider.subtitle(format: "TAR", totalCount: summary.totalCount, totalBytes: summary.totalBytes)
                   == "TAR · 共 304 个项目 · 总大小 5.0 KB · 仅显示前 300 项",
                   "副标题包含格式、总数、总大小与截断提示")
            expect(PreviewProvider.subtitle(format: nil, totalCount: 0, totalBytes: 0) == "归档 · 共 0 个项目",
                   "未知格式与空归档省略大小")
            expect(!PreviewProvider.subtitle(format: "ZIP", totalCount: 300, totalBytes: 1).contains("仅显示"),
                   "正好 300 条无需截断提示")
        }
    } catch { expect(false, "流式摘要测试", "\(error)") }
}

private func testInProcessEncryptedZip() {
    print("进程内读取 · ZIP 密码验证")
    guard SevenZip.isAvailable else { return }
    let url = fixtures.appendingPathComponent("secret-zip.zip")
    do {
        let empty = fixtures.appendingPathComponent("0-empty.txt")
        try Data().write(to: empty)
        try SevenZip.create(at: url, from: [empty, fixtures.appendingPathComponent("src/说明.txt")],
                            format: "zip", password: "pw123", volume: nil)
        for password in [nil, "wrong", ""] {
            do {
                _ = try ArchiveService.list(url, password: password)
                expect(false, "缺失或错误 ZIP 密码应被拒绝")
            } catch ArchiveError.needsPassword {
                expect(true, "缺失或错误 ZIP 密码报告需要密码")
            }
        }
        let result = try ArchiveService.listWithEngine(url, password: "pw123")
        expect(result.engine == .libarchive, "AES ZIP 使用进程内引擎")
        expect(result.entries.map(\.path) == ["0-empty.txt", "说明.txt"], "正确密码列出空文件及中文条目")
        expect(result.entries.first?.size == 0, "开头的零字节条目不能代替后续密码验证")
        expect(result.entries.last?.size == 6, "加密条目保留真实大小")
    } catch {
        expect(false, "加密 ZIP 列目录测试", "\(error)")
    }
}

private func testInProcessMetadata() {
    print("进程内读取 · 模式、mtime 和软链")
    let fm = FileManager.default
    let source = fixtures.appendingPathComponent("libarchive-meta", isDirectory: true)
    let url = fixtures.appendingPathComponent("libarchive-meta.tar")
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    do {
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("中文 -> 文件.txt")
        try Data("test".utf8).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o751, .modificationDate: date], ofItemAtPath: file.path)
        let link = source.appendingPathComponent("链接")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: file.lastPathComponent)
        try Tar.create(at: url, from: [source], format: "tar")
        let rows = try InProcessArchive.list(url)
        let actualFile = rows.first { $0.name == file.lastPathComponent }
        let actualLink = rows.first { $0.name == link.lastPathComponent }
        expect(actualFile?.mode == "-rwxr-x--x", "普通文件保留权限位")
        expect(actualFile?.modifiedDate == date, "保留归档中精确到秒的 mtime")
        expect(actualLink?.mode.hasPrefix("l") == true, "真实模式识别软链")
        expect(actualLink?.symlinkTarget == file.lastPathComponent, "软链目标保留中文与箭头")
        expect(rows.first { $0.isDirectory }?.mode.hasPrefix("d") == true, "目录模式以 d 开头")
        expect(actualFile?.symlinkTarget == nil, "普通文件名中的箭头不被当作软链分隔符")
        let tarLink = try Tar.list(url).first { $0.name == link.lastPathComponent }
        expect(tarLink?.symlinkTarget == file.lastPathComponent, "bsdtar 兼容列表也保留真实软链目标")
    } catch {
        expect(false, "进程内条目元数据测试", "\(error)")
    }
}

private func testOpenFailureIsNotPasswordPrompt() {
    let missing = fixtures.appendingPathComponent("missing-encrypted-password.zip")
    do {
        _ = try InProcessArchive.list(missing)
        expect(false, "不存在的归档应报告打开失败")
    } catch ArchiveError.tool(let message) {
        expect(message.contains(missing.lastPathComponent), "文件名中的密码字样不改变打开失败诊断")
    } catch {
        expect(false, "文件名引发了错误的诊断类型", "\(error)")
    }
}

private func testZipAndSevenZipLinkMetadata() {
    print("进程内读取 · ZIP 与 7z 的真实软链元数据")
    guard SevenZip.isAvailable else { return }
    let fm = FileManager.default
    let folder = fixtures.appendingPathComponent("packed-links", isDirectory: true)
    do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("safe content".utf8).write(to: folder.appendingPathComponent("document"))
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("alias").path, withDestinationPath: "document")
        for format in ["zip", "7z"] {
            let archive = folder.appendingPathComponent("links.\(format)")
            try SevenZip.run(["a", "-t\(format)", "-snl", "-y", archive.path, "document", "alias"],
                             cwd: folder, captureOutput: false)
            let rows = try InProcessArchive.list(archive)
            let link = rows.first { $0.path == "alias" }
            expect(link?.isSymlink == true, "\(format) 进程内列表识别软链")
            expect(link?.symlinkTarget == "document", "\(format) 进程内列表读取包内链接目标")
            let fromSevenZip = try SevenZip.list(archive).first { $0.path == "alias" }
            expect(fromSevenZip?.isSymlink == true, "\(format) 的 7-Zip 属性也能识别软链")
            try ArchiveService.validateExtraction(entries: rows, compressedSize: nil)
            expect(true, "\(format) 可核实的包内软链通过预检")
        }
    } catch { expect(false, "真实 ZIP/7z 软链元数据", "\(error)") }
}

private func testPreviewProviderCompletion() {
    print("快速查看 · 取消与完成回调")
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let provider = PreviewProvider(nibName: nil, bundle: nil)
        var first = 0
        var second = 0
        var allOnMain = true
        provider.preparePreviewOfFile(at: fixtures.appendingPathComponent("basic.zip")) { _ in
            allOnMain = allOnMain && Thread.isMainThread
            first += 1
        }
        provider.preparePreviewOfFile(at: fixtures.appendingPathComponent("bundle.tgz")) { _ in
            allOnMain = allOnMain && Thread.isMainThread
            second += 1
        }
        expect(waitUntil(10, { first > 0 && second > 0 }), "替换预览后两个请求都交付完成回调")
        expect(first == 1 && second == 1 && allOnMain, "快速查看给每个请求在主线程回调一次")
        let displayed = provider.view.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
        let expectedFormat = FormatDetector.detect(fixtures.appendingPathComponent("bundle.tgz"))?.displayName
        expect(displayed.contains(PreviewProvider.subtitle(format: expectedFormat, totalCount: 1, totalBytes: 2)),
               "实际预览副标题呈现最新请求的格式和大小")

        var released: PreviewProvider? = PreviewProvider(nibName: nil, bundle: nil)
        weak var weakProvider: PreviewProvider?
        weakProvider = released
        var called = false
        released?.preparePreviewOfFile(at: fixtures.appendingPathComponent("bundle.tgz")) { _ in
            called = Thread.isMainThread
        }
        released = nil
        expect(weakProvider == nil, "后台准备不保留已释放的控制器")
        expect(waitUntil(10, { called }), "控制器释放后仍完成系统回调")
    }
}

private func testIndexedZIP() {
    print("进程内读取 · ZIP 按中央目录定位 Store/Deflate 数据")
    let fm = FileManager.default
    let work = fixtures.appendingPathComponent("indexed-output", isDirectory: true)
    let archive = fixtures.appendingPathComponent("indexed-mixed.bin")
    let legacyPath = "虚构账册/星河明细.csv"
    do {
        let expected = try Data(contentsOf: fixtures.appendingPathComponent("indexed-expected.csv"))
        let old = try ArchiveService.listWithEngine(fixtures.appendingPathComponent("indexed-legacy.zip"), password: nil)
        expect(old.engine == .indexedZIP && old.entries.map(\.path) == ["虚构账册/", legacyPath, "ascii.txt"],
               "旧式 GBK ZIP 使用一致的兼容路径")
        let listing = try ArchiveService.listWithEngine(archive, password: nil)
        let paths = ["虚构账册/", legacyPath, "中央名称.txt", "共同名称.txt", "保留原名.csv", "标准标志.csv", "±.txt", "crc.txt"]
        expect(listing.engine == .indexedZIP && listing.entries.map(\.path) == paths,
               "反排中央目录仍按本地位置关联，保留显式和无标志 UTF-8")
        let summary = try InProcessArchive.listSummary(archive, limit: 3)
        expect(summary.entries.map(\.path) == Array(paths.prefix(3)) && summary.totalCount == paths.count
               && summary.totalBytes == listing.entries.reduce(0, { $0 + $1.size }),
               "Quick Look 摘要共用名称规则并保留条目上限")
        let pick = work.appendingPathComponent("picked")
        let file = try ContainerOperations.extractSingleFile(archive, entry: "中央名称.txt", to: pick, password: nil)
        expect(try Data(contentsOf: file) == Data("central\n".utf8), "仅中央 Unicode Path 的选中提取交付对应正文")
        expect(!fm.fileExists(atPath: pick.appendingPathComponent("fallback.txt").path), "选中提取没有写出备用名")
        let directory = work.appendingPathComponent("directory")
        try ArchiveService.extract(archive, entries: ["虚构账册"], to: directory, password: nil)
        expect(try Data(contentsOf: directory.appendingPathComponent(legacyPath)) == expected,
               "选中目录保留 Deflate 数据与 GBK CSV 正文")
        expect(try fm.contentsOfDirectory(atPath: directory.path) == ["虚构账册"], "选中目录只写该目录的条目")
        let all = work.appendingPathComponent("all")
        try ArchiveService.extract(archive, entries: [], to: all, password: nil)
        let bodies = [legacyPath: expected, "中央名称.txt": Data("central\n".utf8),
                      "共同名称.txt": Data("both\n".utf8), "保留原名.csv": Data("untagged\n".utf8),
                      "标准标志.csv": Data("flagged\n".utf8), "±.txt": Data("valid UTF-8 wins\n".utf8), "crc.txt": Data()]
        for (path, body) in bodies.sorted(by: { $0.key < $1.key }) {
            expect(try Data(contentsOf: all.appendingPathComponent(path)) == body, "整包验证 \(path) 的原始字节")
        }
        expect(Set(try fm.contentsOfDirectory(atPath: all.path)) == Set(paths.map { $0.split(separator: "/").first.map(String.init) ?? $0 }),
               "整包没有备用名或重复副本")

        for bad in ["indexed-conflict.zip", "indexed-duplicate.zip", "indexed-parent-alias.zip", "indexed-file-parent.zip"] {
            do {
                _ = try ArchiveService.list(fixtures.appendingPathComponent(bad), password: nil)
                expect(false, "拒绝名称元数据冲突或重复条目 \(bad)")
            } catch {
                expect(true, "拒绝名称元数据冲突或重复条目 \(bad)")
            }
        }
        for (source, selection) in [(archive, ["不存在.txt"]),
                                    (fixtures.appendingPathComponent("indexed-corrupt.zip"), [String]())] {
            let output = work.appendingPathComponent(source.lastPathComponent + "-failed")
            do {
                try ArchiveService.extract(source, entries: selection, to: output, password: nil)
                expect(false, "缺失选择或 CRC 错误必须失败")
            } catch {
                expect((try? fm.contentsOfDirectory(atPath: output.path))?.isEmpty != false,
                       "缺失选择或 CRC 错误不发布文件或留下暂存目录")
            }
        }
        for name in ["indexed-unsupported.zip", "indexed-normal.zip"] {
            let result = try ArchiveService.listWithEngine(fixtures.appendingPathComponent(name), password: nil)
            expect(result.engine == .libarchive, "\(name) 使用既有 ZIP 引擎")
        }
        let cancelled = UUID()
        try TaskRegistry.claim(cancelled)
        defer { TaskRegistry.release(cancelled) }
        TaskRegistry.cancel(cancelled)
        do {
            try ArchiveService.extract(archive, entries: [], to: work.appendingPathComponent("cancelled"),
                                       password: nil, jobID: cancelled)
            expect(false, "ZIP 兼容路径执行已取消任务")
        } catch ArchiveError.cancelled {
            expect(true, "ZIP 兼容路径尊重任务取消")
        }
    } catch {
        expect(false, "ZIP 兼容验收", "\(error)")
    }
}

@MainActor
private func testIndexedZIPModelAndJobs() {
    let fm = FileManager.default
    let work = fixtures.appendingPathComponent("indexed-jobs", isDirectory: true)
    let archive = work.appendingPathComponent("ledger.zip")
    let path = "虚构账册/星河明细.csv"
    let model = ArchiveModel()
    defer { model.closeWindow() }
    do {
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        try fm.copyItem(at: fixtures.appendingPathComponent("indexed-legacy.zip"), to: archive)
        let bytes = try Data(contentsOf: fixtures.appendingPathComponent("indexed-expected.csv"))
        model.loadFrame(url: archive, resetTrail: true)
        guard (waitUntil { model.current != nil }), let frame = model.current,
              let entry = frame.entries.first(where: { $0.path == path }), let source = model.makePayloadSource() else {
            expect(false, "窗口通过实际读取路径打开 GBK ZIP")
            return
        }
        expect(frame.engine == .indexedZIP, "窗口保存兼容读取方案")
        let provider = PreviewProvider(nibName: nil, bundle: nil)
        var quickLookDone = false
        provider.preparePreviewOfFile(at: archive) { _ in quickLookDone = true }
        let quickLookFinished = waitUntil { quickLookDone }
        let table = provider.view.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }.first
        let names = table.map { table in
            (0..<table.numberOfRows).compactMap { row in
                let cell = provider.tableView(table, viewFor: table.tableColumns[0], row: row) as? NSTableCellView
                return cell?.textField?.stringValue
            }
        }
        expect(quickLookFinished && names?.contains(entry.name) == true, "实际快速查看控制器显示 GBK 文件名")
        var preview: URL?
        var previewDone = false
        model.payloadURL(for: entry) { preview = $0; previewDone = true }
        expect(waitUntil(15, { previewDone }) && preview.flatMap { try? Data(contentsOf: $0) } == bytes,
               "双击和预览共用的窗口载荷保留原始 CSV")
        let drag = EntryDrag.Promise(entry: entry, model: model, source: source)
        let drop = work.appendingPathComponent(drag.fileName)
        var dragDone = false
        var dragError: Error?
        Task { @MainActor in
            dragError = await drag.fulfill(to: drop)
            dragDone = true
        }
        expect(waitUntil(15, { dragDone }) && dragError == nil && (try? Data(contentsOf: drop)) == bytes,
               "真实文件承诺按兼容名称交付 CSV")
        for (name, paths) in [("window-selection", [path]), ("window-all", [])] {
            let output = work.appendingPathComponent(name)
            model.extract(entries: paths, from: frame, to: output)
            expect(waitUntil(15, { model.pendingJobCount == 0 })
                   && (try? Data(contentsOf: output.appendingPathComponent(path))) == bytes,
                   "窗口 \(name) 交付正确名称和正文")
        }
        let batch = BatchRunner(urls: [archive], mode: .extract)
        let batchOutput = work.appendingPathComponent("batch")
        batch.destination = batchOutput
        batch.start()
        expect(waitUntil(15, { !batch.running }) && batch.finishedCount == 1 && batch.failureCount == 0
               && (try? Data(contentsOf: batchOutput.appendingPathComponent("ledger/" + path))) == bytes,
               "批量任务复用兼容提取")
        for mode in [FinderSettings.ExtractStrategy.here, .newFolder] {
            let finder = FinderJobRunner.extract([archive], mode: mode)
            expect(finder.succeeded == ["ledger.zip"]
                   && finder.destination.flatMap { try? Data(contentsOf: $0.appendingPathComponent(path)) } == bytes,
                   "访达 \(mode) 执行体复用兼容提取")
        }
        let staleOutput = work.appendingPathComponent("stale")
        try Data(contentsOf: archive).write(to: archive, options: .atomic)
        model.extract(entries: [path], from: frame, to: staleOutput)
        expect(waitUntil(15, { model.pendingJobCount == 0 }) && model.status == "解压失败"
               && !fm.fileExists(atPath: staleOutput.path), "旧窗口条目不从同路径换版的 ZIP 提取")
    } catch {
        expect(false, "窗口、批量和访达 ZIP 兼容入口", "\(error)")
    }
}

private func testIndexedZIPSummaryLimit() {
    do {
        let archive = fixtures.appendingPathComponent("indexed-summary.zip")
        let listing = try ArchiveService.list(archive, password: nil)
        let summary = try InProcessArchive.listSummary(archive)
        expect(summary.totalCount == 302 && summary.totalBytes == 302 && summary.entries.count == 300,
               "兼容 ZIP 摘要最多 300 行，统计保留未展示的条目")
        expect(summary.entries == Array(listing.prefix(300))
               && summary.entries.first?.path == "虚构账册/条目000.txt",
               "摘要和全量列表共用反排中央目录的名称与顺序")
        let zero = try InProcessArchive.listSummary(archive, limit: 0)
        expect(zero.entries.isEmpty && zero.totalCount == 302 && zero.totalBytes == 302,
               "兼容 ZIP 零行摘要也保留总数和大小")
        let duplicate = fixtures.appendingPathComponent("indexed-summary-duplicate.zip")
        do {
            _ = try InProcessArchive.listSummary(duplicate)
            expect(false, "兼容 ZIP 摘要应检查展示上限之后的重复条目")
        } catch {
            expect(error.localizedDescription.contains("路径冲突"), "兼容 ZIP 摘要校验展示上限之后的重复条目")
        }
    } catch {
        expect(false, "兼容 ZIP 限额摘要", error.localizedDescription)
    }
}
