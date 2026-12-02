// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  访达扩展：菜单判定、任务计划与执行、转交

import Foundation
import os

/// 访达菜单判定
func testFinderMenu() {
    print("访达菜单判定")
    do {
        let zip = fixtures.appendingPathComponent("basic.zip")
        let renamed = fixtures.appendingPathComponent("renamed.bin")
        let text = fixtures.appendingPathComponent("src/说明.txt")
        let folder = fixtures.appendingPathComponent("src/照片")

        let single = FinderSelection.inspect([zip])
        expect(single.archives.count == 1 && single.plain.isEmpty, "单个包归到压缩包")
        expect(FinderMenuBuilder.actions(for: single) == [.open, .extractHere, .extractToFolder],
               "单包给 打开/解压到此处/解压到文件夹")
        expect(FinderMenuBuilder.title(for: .extractHere, in: single) == "解压到此处",
               "单包标题不带数量")
        expect(FinderMenuBuilder.title(for: .extractToFolder, in: single) == "解压到「basic」",
               "解压到文件夹带包名", FinderMenuBuilder.title(for: .extractToFolder, in: single))

        let byMagic = FinderSelection.inspect([renamed])
        expect(byMagic.archives.count == 1, "改名为 .bin 的 zip 按内容识别")
        expect(FinderMenuBuilder.actions(for: byMagic) == [.open, .extractHere, .extractToFolder],
               "改名包同样给解压菜单")

        let noBudget = FinderSelection.inspect([renamed], magicBudget: 0)
        expect(noBudget.plain.count == 1 && noBudget.archives.isEmpty,
               "魔数预算为 0 时不读文件，按普通文件处理")

        let many = FinderSelection.inspect([zip, renamed])
        expect(FinderMenuBuilder.actions(for: many) == [.open, .extractHere, .extractToFolder],
               "多包仍是 3 项")
        expect(FinderMenuBuilder.title(for: .open, in: many) == "用 rrzip 打开第一个",
               "多包打开文案说明只开第一个")
        expect(FinderMenuBuilder.title(for: .extractHere, in: many) == "解压 2 个压缩包到此处",
               "多包解压标题带数量")
        expect(FinderMenuBuilder.title(for: .extractToFolder, in: many) == "分别解压到同名文件夹",
               "多包解压到文件夹不拼包名")

        let oneFile = FinderSelection.inspect([text])
        expect(oneFile.archives.isEmpty && oneFile.plain.count == 1, "普通文件归到 plain")
        expect(FinderMenuBuilder.actions(for: oneFile) == [.compressZip, .compressSevenZip],
               "单个普通文件不给「分别压缩」")
        // 沙盒扩展里没有 7zz，7Z 那一项不能摆出来
        expect(FinderMenuBuilder.actions(for: oneFile, canCreate7z: false) == [.compressZip],
               "没有 7zz 时去掉「压缩为 7Z」")

        let twoItems = FinderSelection.inspect([text, folder])
        expect(twoItems.plain.count == 2, "目录算普通项目")
        expect(FinderMenuBuilder.actions(for: twoItems) == [.compressZip, .compressSevenZip, .compressEach],
               "多选普通项目给「分别压缩」")
        expect(FinderMenuBuilder.title(for: .compressZip, in: twoItems) == "压缩 2 个项目为 ZIP",
               "压缩标题带数量", FinderMenuBuilder.title(for: .compressZip, in: twoItems))

        let mixed = FinderSelection.inspect([zip, text])
        expect(FinderMenuBuilder.actions(for: mixed) == [.extractHere, .compressZip],
               "混合选择只留双方都成立的动作")
        expect(FinderMenuBuilder.unsupportedNote(for: mixed) == nil, "没有不支持项时不加说明")

        let empty = FinderSelection.inspect([])
        expect(FinderMenuBuilder.actions(for: empty).isEmpty, "空选择不出菜单")
    }
}

/// 访达任务计划
func testFinderPlanning() {
    do {
        print("访达任务计划")
        do {
            let zip = fixtures.appendingPathComponent("basic.zip")

            // 设置：缺键不该让整份配置失效
            let partial = Data(#"{"secondLevel": false}"#.utf8)
            let settings = try JSONDecoder().decode(FinderSettings.self, from: partial)
            expect(settings.secondLevel == false, "读到显式配置项")
            expect(settings.enabled.count == FinderAction.allCases.count, "缺 enabled 时全部放行")
            expect(settings.extractStrategy == .newFolder, "缺 extractStrategy 时默认新建文件夹")
            expect(settings.filtered([.open, .extractHere]) == [.open, .extractHere], "默认全部开启")

            var onlyOpen = FinderSettings()
            onlyOpen.enabled = ["open"]
            expect(onlyOpen.filtered([.open, .extractHere, .compressZip]) == [.open],
                   "设置里关掉的项从菜单消失")

            // 设置落盘：设置页写、扩展读，中间不能有半截 JSON
            let settingsFile = fixtures.appendingPathComponent("finder.json")
            var saved = FinderSettings()
            saved.secondLevel = false
            saved.enabled = ["open", "extractHere"]
            saved.extractStrategy = .here
            FinderSettingsStore.save(saved, to: settingsFile)
            expect(FinderSettings.load(from: settingsFile) == saved, "写盘后能原样读回")
            expect(!FileManager.default.fileExists(
                atPath: fixtures.appendingPathComponent(".finder.json.tmp").path),
                "临时文件没有留在原地")

            // 解压到此处：落点是源目录，冲突一律跳过而不是覆盖
            let here = FinderJobPlanner.planExtraction(of: [zip], mode: .here)
            expect(here.count == 1, "一个包一条计划")
            expect(here[0].destination == zip.deletingLastPathComponent(), "落点是源目录")
            expect(here[0].onConflict == .skip, "解压到此处不覆盖")

            // 解压到包名文件夹：同名目录递增
            let work = fixtures.appendingPathComponent("plan-test", isDirectory: true)
            try? FileManager.default.removeItem(at: work)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let aZip = work.appendingPathComponent("a.zip")
            let aSeven = work.appendingPathComponent("a.7z")

            let fresh = FinderJobPlanner.planExtraction(of: [aZip], mode: .newFolder)
            expect(fresh[0].destination.lastPathComponent == "a", "解到包名文件夹")

            try FileManager.default.createDirectory(
                at: work.appendingPathComponent("a", isDirectory: true),
                withIntermediateDirectories: true)
            let taken = FinderJobPlanner.planExtraction(of: [aZip], mode: .newFolder)
            expect(taken[0].destination.lastPathComponent == "a 2", "目录已存在时递增", 
                   taken[0].destination.lastPathComponent)

            // 同一批里两个同名包不能都解到 a/ —— 第二个要预留避让
            let batch = FinderJobPlanner.planExtraction(of: [aZip, aSeven], mode: .newFolder)
            expect(batch[0].destination.lastPathComponent == "a 2", "批内第一个让开已有目录")
            expect(batch[1].destination.lastPathComponent == "a 3", "批内第二个继续避让",
                   batch[1].destination.lastPathComponent)

            // 通知文案：结论在前，数字在后
            var ok = JobOutcome()
            ok.succeeded = ["a.zip", "b.zip"]
            ok.destination = URL(fileURLWithPath: "/tmp/out")
            expect(FinderNoticeText.title(for: ok, verb: "解压") == "解压完成 · 2 个", "全部成功")
            expect(FinderNoticeText.body(for: ok) == "位置：out/", "副标题给落点")

            ok.skippedFiles = 3
            expect(FinderNoticeText.title(for: ok, verb: "解压") == "解压完成 2 个，跳过 3 个同名文件",
                   "跳过项报数量")

            var encrypted = JobOutcome()
            encrypted.needsPassword = ["secret.7z"]
            expect(FinderNoticeText.title(for: encrypted, verb: "解压") == "需要密码 · secret.7z",
                   "加密包优先报密码")
            expect(FinderNoticeText.body(for: encrypted)?.contains("输入密码") == true, "副标题说明怎么办")

            var broken = JobOutcome()
            broken.failed = [.init(name: "bad.zip", reason: "文件已损坏")]
            expect(FinderNoticeText.title(for: broken, verb: "解压") == "解压失败 · bad.zip", "全失败")
            expect(FinderNoticeText.body(for: broken) == "文件已损坏", "副标题给原因")

            let partialOutcome = JobOutcome(succeeded: ["a.zip"], skippedFiles: 0,
                                            needsPassword: [], failed: [.init(name: "b.7z", reason: "损坏")])
            expect(FinderNoticeText.title(for: partialOutcome, verb: "解压") == "解压完成 1 个，1 个失败",
                   "部分失败")
        }
    } catch {
        expect(false, "访达任务计划 抛出异常", "\(error)")
    }
}

/// 访达任务执行
func testFinderExecution() {
    print("访达任务执行")
    do {
        let zip = fixtures.appendingPathComponent("basic.zip")
        let work = fixtures.appendingPathComponent("exec-test", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        let localZip = work.appendingPathComponent("basic.zip")
        try FileManager.default.copyItem(at: zip, to: localZip)

        // 1. 解到包名文件夹
        let first = FinderJobRunner.extract([localZip], mode: .newFolder)
        expect(first.succeeded == ["basic.zip"], "第一次解压成功", "\(first.failed)")
        expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("basic/说明.txt").path),
               "解到包名子目录")

        // 2. 再解一次同一目录：应该另建 basic 2，不动第一份
        _ = FinderJobRunner.extract([localZip], mode: .newFolder)
        expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("basic 2/说明.txt").path),
               "重名目录递增，不覆盖上一份")

        // 3. 解到此处：目标已存在同名文件时必须跳过而不是覆盖
        let hereDir = work.appendingPathComponent("here", isDirectory: true)
        try FileManager.default.createDirectory(at: hereDir, withIntermediateDirectories: true)
        let hereZip = hereDir.appendingPathComponent("basic.zip")
        try FileManager.default.copyItem(at: zip, to: hereZip)

        _ = FinderJobRunner.extract([hereZip], mode: .here)
        let target = hereDir.appendingPathComponent("说明.txt")
        try "ADMIN".write(to: target, atomically: true, encoding: .utf8)

        let second = FinderJobRunner.extract([hereZip], mode: .here)
        let content = (try? String(contentsOf: target, encoding: .utf8)) ?? ""
        expect(content.contains("ADMIN"), "已存在的同名文件没有被覆盖", content)
        expect(second.skippedFiles == 4,
               "跳过数被记下来（basic.zip 里 4 个文件都已存在）", "\(second.skippedFiles)")

        // 4. 加密包：解压前就判出来，且不留空目录
        let secret = fixtures.appendingPathComponent("secret.7z")
        if FileManager.default.fileExists(atPath: secret.path) {
            let encrypted = FinderJobRunner.extract([secret], mode: .newFolder)
            expect(encrypted.needsPassword == ["secret.7z"], "加密包提前判为需要密码")
            expect(!FileManager.default.fileExists(atPath: fixtures.appendingPathComponent("secret").path),
                   "不给加密包留空目录")
        }
    } catch {
        expect(false, "访达任务执行", "\(error)")
    }
}

/// 访达转交
func testPendingHandoff() {
    print("访达转交")
    do {
        let noticeURL = fixtures.appendingPathComponent("pending-notice.json")
        PendingNotice.write(title: "跳过 3 个", message: "已存在", to: noticeURL)
        let notice = PendingNotice.take(from: noticeURL)
        expect(notice?.title == "跳过 3 个", "提示能读回")
        expect(notice?.message == "已存在", "正文能读回")
        expect(PendingNotice.take(from: noticeURL) == nil, "读一次就清掉")

        let extractURL = fixtures.appendingPathComponent("pending-extract.json")
        PendingExtraction.write(archives: [URL(fileURLWithPath: "/tmp/a.7z")],
                                mode: .newFolder, to: extractURL)
        let pending = PendingExtraction.read(from: extractURL)
        expect(pending?.mode == .newFolder, "解压意图能读回")
        expect(pending?.archives.first?.hasSuffix("a.7z") == true, "包路径能读回")
        PendingExtraction.clear(extractURL)
        expect(PendingExtraction.read(from: extractURL) == nil, "清掉后读不到")
    }
}

func runFinderTests() {
    testFinderMenu()
    testFinderPlanning()
    testFinderExecution()
    testPendingHandoff()
    testFinderMagicVolumePolicy()
    testFinderAtomicCompression()
    testFinderServiceAtomicCompression()
    testFinderRevealGuard()
    testFinderRevealPaths()
    testFinderRevealResults()
    testFinderRevealReuse()
}

private func testFinderRevealGuard() {
    print("访达 · 在访达中显示的唯一出口与测试期抑制")
    MainActor.assumeIsolated {
        let key = FinderReveal.suppressionKey
        expect(FinderReveal.shouldReveal(in: [:]), "没设开关时照旧唤起")
        expect(!FinderReveal.shouldReveal(in: [key: "1"]), "=1 时跳过")
        expect(!FinderReveal.shouldReveal(in: [key: "true"]), "=true 时跳过")
        expect(!FinderReveal.shouldReveal(in: [key: " YES "]), "大小写与首尾空白不敏感")
        expect(FinderReveal.shouldReveal(in: [key: "0"]), "=0 不算打开开关")
        expect(FinderReveal.shouldReveal(in: [key: ""]), "空值不算打开开关")
        expect(FinderReveal.shouldReveal(in: ["RRZIP_OTHER": "1"]), "别的变量不影响")

        let spy = RevealSpy()
        let original = FinderReveal.activate
        FinderReveal.activate = { spy.urls.append(contentsOf: $0) }
        defer { FinderReveal.activate = original }

        let target = fixtures.appendingPathComponent("basic.zip")
        FinderReveal.reveal(target, in: [:])
        expect(spy.urls == [target], "默认路径仍然唤起，且只唤起一次")
        spy.urls.removeAll()
        let other = fixtures.appendingPathComponent("bundle.tgz")
        FinderReveal.reveal([other, target, other, target], in: [:])
        expect(spy.urls == [other, target], "同步交付去重后的路径，保留首次出现顺序")
        spy.urls.removeAll()
        FinderReveal.reveal(target, in: [key: "1"])
        FinderReveal.reveal(target, in: [key: "true"])
        FinderReveal.reveal([target, target], in: [key: "yes"])
        expect(spy.urls.isEmpty, "三种写法都挡住，不抛给 NSWorkspace")
        FinderReveal.reveal([], in: [:])
        expect(spy.urls.isEmpty, "空列表不唤起")

        // 测试入口（scripts/test.sh）必须默认带上这个变量，否则每轮都新开访达窗口
        expect(!FinderReveal.shouldReveal(in: ProcessInfo.processInfo.environment),
               "测试进程里的抑制开关已打开（检查 scripts/test.sh 的 export）")
    }
}

@MainActor
private final class RevealSpy {
    var urls: [URL] = []
}

private func testFinderRevealPaths() {
    print("访达 · 显示路径规范化与共同父目录")
    let directory = fixtures.appendingPathComponent("src", isDirectory: true)
    let link = fixtures.appendingPathComponent("reveal-link", isDirectory: true)
    do {
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
    } catch {
        expect(false, "创建显示路径软链夹具", "\(error)")
        return
    }
    defer { try? FileManager.default.removeItem(at: link) }

    let first = directory.appendingPathComponent("说明.txt")
    let second = directory.appendingPathComponent("readme.txt")
    let linkedFirst = link.appendingPathComponent(first.lastPathComponent)
    let other = fixtures.appendingPathComponent("basic.zip")
    let parent = URL(fileURLWithPath: directory.path, isDirectory: false)
    expect(FinderReveal.normalize([second, linkedFirst, first, second]) == [second, first],
           "显示路径解析软链并去重，保留首次出现顺序")
    expect(FinderReveal.normalize([link, directory, parent]) == [parent],
           "目录软链与末尾斜杠规范化为同一路径")
    let root = URL(fileURLWithPath: "/", isDirectory: true)
    expect(FinderReveal.normalize([root, root]) == [root], "根目录保留末尾斜杠")
    expect(FinderReveal.commonParentDirectory(of: [first]) == parent, "单文件返回规范化父目录")
    expect(FinderReveal.commonParentDirectory(of: [linkedFirst, second, first]) == parent,
           "同目录多文件及软链共享父目录")
    expect(FinderReveal.commonParentDirectory(of: [directory, root]) == nil, "跨目录返回 nil")
    expect(FinderReveal.commonParentDirectory(of: [first, other]) == nil, "跨目录文件返回 nil")
    expect(FinderReveal.commonParentDirectory(of: []) == nil, "空列表返回 nil")
}

private func testFinderRevealResults() {
    print("访达 · 复用脚本结果解析")
    expect(FinderReveal.parseReuseResult(.success(" reused\n")) == .reused,
           "识别成功复用，容许输出首尾空白")
    expect(FinderReveal.parseReuseResult(.success("not_found\n")) == .notFound,
           "识别没有匹配窗口")
    expect(FinderReveal.parseReuseResult(.failure(number: -1743, message: nil)) == .permissionDenied,
           "按 AppleScript 错误码识别拒绝授权")
    expect(FinderReveal.parseReuseResult(.failure(number: nil, message: "execution error: (-1743)")) == .permissionDenied,
           "从错误消息中回退读取拒绝授权错误码")
    expect(FinderReveal.parseReuseResult(.failure(number: nil, message: "Not authorized to send Apple events")) == .permissionDenied,
           "按 Apple Events 错误消息识别拒绝授权")
    expect(FinderReveal.parseReuseResult(.failure(number: -1708, message: "reused")) == .failed,
           "其它 AppleScript 错误视为失败")
    expect(FinderReveal.parseReuseResult(.success("unexpected")) == .failed,
           "无法识别的成功输出视为失败")
    expect(FinderReveal.parseReuseResult(.success(nil)) == .failed, "缺少 AppleScript 输出视为失败")
}

private enum RevealEvent: Equatable {
    case finderRunning
    case reuse(URL, [URL])
    case fallback([URL])
}

private func testFinderRevealReuse() {
    print("访达 · 复用、回退、权限会话缓存与串行执行")
    MainActor.assumeIsolated {
        let originalRunning = FinderReveal.isFinderRunning
        let originalReuse = FinderReveal.reuseExistingWindow
        let originalFallback = FinderReveal.fallbackActivate
        defer {
            FinderReveal.isFinderRunning = originalRunning
            FinderReveal.reuseExistingWindow = originalReuse
            FinderReveal.fallbackActivate = originalFallback
            FinderReveal.resetAutomationDeniedForTesting()
        }
        FinderReveal.resetAutomationDeniedForTesting()

        let first = fixtures.appendingPathComponent("basic.zip")
        let second = fixtures.appendingPathComponent("bundle.tgz")
        let other = fixtures.appendingPathComponent("src/说明.txt")
        let parent = URL(fileURLWithPath: fixtures.path, isDirectory: false)
        let barrier = [first, other]
        let events = OSAllocatedUnfairLock(initialState: [RevealEvent]())
        let fallbackOpenedWindow = OSAllocatedUnfairLock(initialState: false)
        FinderReveal.isFinderRunning = {
            events.withLock { $0.append(.finderRunning) }
            return true
        }
        FinderReveal.fallbackActivate = { items in
            if items == [first] { fallbackOpenedWindow.withLock { $0 = true } }
            events.withLock { $0.append(.fallback(items)) }
        }

        @MainActor func expectEvents(_ expected: [RevealEvent], _ name: String) {
            // 跨目录请求必定回退，作为前面请求全部执行完毕的标记。
            FinderReveal.reveal(barrier, in: [:])
            let drained = waitUntil { events.withLock { $0.last == .fallback(barrier) } }
            let observed = events.withLock { current in
                defer { current.removeAll() }
                return current
            }
            expect(drained && observed == expected + [.fallback(barrier)], name, "\(observed)")
        }

        FinderReveal.reuseExistingWindow = { parent, items in
            events.withLock { $0.append(.reuse(parent, items)) }
            return .reused
        }
        FinderReveal.reveal([first, second], in: [:])
        expectEvents([.finderRunning, .reuse(parent, [first, second])], "复用成功时只选中同目录产物")

        FinderReveal.reuseExistingWindow = { parent, items in
            events.withLock { $0.append(.reuse(parent, items)) }
            if items == [first] { return .notFound }
            return fallbackOpenedWindow.withLock { $0 } ? .reused : .failed
        }
        FinderReveal.reveal(first, in: [:])
        FinderReveal.reveal(second, in: [:])
        expectEvents([.finderRunning, .reuse(parent, [first]), .fallback([first]),
                      .finderRunning, .reuse(parent, [second])],
                     "无匹配窗口先回退，紧随其后的请求复用第一次打开的窗口")

        FinderReveal.reuseExistingWindow = { parent, items in
            events.withLock { $0.append(.reuse(parent, items)) }
            return .failed
        }
        FinderReveal.reveal(second, in: [:])
        expectEvents([.finderRunning, .reuse(parent, [second]), .fallback([second])], "脚本失败时回退")

        FinderReveal.reuseExistingWindow = { parent, items in
            events.withLock { $0.append(.reuse(parent, items)) }
            return .permissionDenied
        }
        FinderReveal.reveal(first, in: [:])
        FinderReveal.reveal(second, in: [:])
        expectEvents([.finderRunning, .reuse(parent, [first]), .fallback([first]), .fallback([second])],
                     "拒绝自动化权限后回退，会话内跳过后续脚本")
        FinderReveal.resetAutomationDeniedForTesting()

        FinderReveal.reveal([second, other], in: [:])
        expectEvents([.fallback([second, other])], "跨目录直接回退")

        FinderReveal.isFinderRunning = {
            events.withLock { $0.append(.finderRunning) }
            return false
        }
        FinderReveal.reveal(second, in: [:])
        expectEvents([.finderRunning, .fallback([second])], "访达未运行时直接回退")

        FinderReveal.reveal(second)
        expectEvents([], "测试进程中的抑制变量跳过运行状态查询、脚本与回退")
    }
}

private func testFinderMagicVolumePolicy() {
    print("访达 · 魔数探测只读取本地现有内容")
    expect(FinderSelection.allowsMagic(volumeIsLocal: true, downloadingStatus: nil), "普通本地文件可读魔数")
    expect(FinderSelection.allowsMagic(volumeIsLocal: true, downloadingStatus: .current), "已下载的 iCloud 文件可读魔数")
    expect(!FinderSelection.allowsMagic(volumeIsLocal: false, downloadingStatus: nil), "网络卷跳过魔数")
    expect(!FinderSelection.allowsMagic(volumeIsLocal: true, downloadingStatus: .notDownloaded), "iCloud 占位文件跳过魔数")
    expect(!FinderSelection.allowsMagic(volumeIsLocal: nil, downloadingStatus: nil), "卷类型无法确认时跳过魔数")

    let unknown = fixtures.appendingPathComponent("renamed.bin")
    let known = fixtures.appendingPathComponent("basic.zip")
    var checked: [URL] = []
    let selection = FinderSelection.inspect([unknown, known]) { url in checked.append(url); return false }
    expect(selection.plain == [unknown], "禁止读魔数时把未知后缀当普通文件")
    expect(selection.archives == [known], "已知后缀无须读取魔数")
    expect(checked == [unknown], "只有未知后缀进入本地内容检查")
}

private func testFinderAtomicCompression() {
    print("访达 · 原子发布、重名和失败清理")
    let fm = FileManager.default
    let folder = fixtures.appendingPathComponent("finder-atomic", isDirectory: true)
    do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("report.txt")
        let original = folder.appendingPathComponent("report.zip")
        let bytes = Data("用户已有的文件".utf8)
        try Data("新内容".utf8).write(to: source)
        try bytes.write(to: original)
        let result = FinderJobRunner.compress([source], format: .zip, each: false)
        expect(result.succeeded == ["report.txt"] && result.failed.isEmpty, "成功压缩后才报告发布完成")
        let oldBytes = try Data(contentsOf: original)
        expect(oldBytes == bytes, "已有同名文件逐字节保留")
        let generated = folder.appendingPathComponent("report 2.zip")
        expect((try? InProcessArchive.list(generated).contains { $0.path == "report.txt" }) == true,
               "重名走 UniquePath 并产出完整 ZIP")

        let missing = folder.appendingPathComponent("missing.txt")
        let failure = FinderJobRunner.compress([missing], format: .zip, each: false)
        expect(failure.succeeded.isEmpty && failure.failed.count == 1, "压缩失败报告真实错误")
        let names = try fm.contentsOfDirectory(atPath: folder.path)
        expect(!names.contains("missing.zip") && !names.contains { $0.hasPrefix(".rrzip-") },
               "失败和成功都不留下隐藏暂存文件，失败不发布残包")

        let staged = folder.appendingPathComponent(".staged")
        try Data("ready".utf8).write(to: staged)
        let published = try FinderJobRunner.publish(staged, as: original)
        expect(published.lastPathComponent == "report 3.zip", "发布阶段重新检查被占用的名称")
        expect(!fm.fileExists(atPath: staged.path), "原子移动后暂存路径消失")
        let dangling = folder.appendingPathComponent("report 4.zip")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: "nothing")
        expect(UniquePath.file(original).lastPathComponent == "report 5.zip", "断开的软链名称也视为占用")
        let dir = folder.appendingPathComponent("extract")
        try fm.createSymbolicLink(atPath: dir.path, withDestinationPath: "missing-folder")
        expect(UniquePath.directory(dir).lastPathComponent == "extract 2", "目录名也避让断开的软链")
        expect(FinderJobRunner.compress([], format: .zip, each: false).succeeded.isEmpty, "空选择安全返回")
    } catch { expect(false, "原子发布测试", "\(error)") }
}

private func testFinderServiceAtomicCompression() {
    print("访达服务 · 写盘期间的产物重名")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let folder = fixtures.appendingPathComponent("finder-service-atomic", isDirectory: true)
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let source = makeNoiseFile(at: folder.appendingPathComponent("报告.bin"), megabytes: 30)
            let target = folder.appendingPathComponent("报告.zip")
            let numbered = folder.appendingPathComponent("报告 2.zip")
            let competingBytes = Data("另一任务的产物".utf8)

            func hasStage() -> Bool {
                let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
                return names.contains { $0.hasPrefix(".报告-") }
            }

            @MainActor
            func checkCollision(_ label: String, compress: @escaping @MainActor () async -> URL?) throws {
                var output: URL?
                var done = false
                Task { @MainActor in
                    output = await compress()
                    done = true
                }
                expect(waitUntil(10, interval: 0.002) { hasStage() || done } && hasStage(),
                       "\(label) 写入隐藏暂存文件")
                try competingBytes.write(to: target, options: .withoutOverwriting)
                expect(waitUntil(10) { done }, "\(label) 完成")
                expect((try? Data(contentsOf: target)) == competingBytes, "\(label) 保留竞争者的文件")
                expect(output == numbered, "\(label) 返回重名避让后的真实路径", "\(String(describing: output))")
                expect((try? InProcessArchive.list(numbered).map(\.path)) == [source.lastPathComponent],
                       "\(label) 产出完整 ZIP")
                expect(!hasStage(), "\(label) 清理隐藏暂存文件")
                try fm.removeItem(at: target)
                try fm.removeItem(at: numbered)
            }

            try checkCollision("分别压缩") {
                let outcome = await FinderService.compressEach([source]).value
                return outcome.failed.isEmpty && outcome.made.count == 1 ? outcome.made.first : nil
            }
            try checkCollision("合并压缩") {
                let outcome = await FinderService.compressMerged([source]).value
                return outcome.failure == nil ? outcome.output : nil
            }

            let missing = folder.appendingPathComponent("缺失.txt")
            let existing = folder.appendingPathComponent("缺失.zip")
            try competingBytes.write(to: existing)
            var failure: FinderCompressResult?
            let task = FinderService.compressMerged([missing])
            Task { failure = await task.value }
            expect(waitUntil(10) { failure != nil }, "访达服务压缩失败后返回")
            expect(failure?.failure != nil && failure?.output == nil, "压缩失败报告错误且不返回产物")
            expect(try Data(contentsOf: existing) == competingBytes, "压缩失败不触碰已有同名文件")
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            expect(!names.contains("缺失 2.zip") && !names.contains { $0.hasPrefix(".缺失-") },
                   "压缩失败后不留下发布文件或隐藏暂存文件")
        } catch { expect(false, "访达服务原子发布测试", "\(error)") }
    }
}
