// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import CoreGraphics
import Foundation
import os

@MainActor
private final class PausedDMGWork {
    private(set) var started: Set<String> = []
    private(set) var cancelled: Set<String> = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func pause(_ name: String) async {
        started.insert(name)
        if !released { await withCheckedContinuation { waiting.append($0) } }
        if Task.isCancelled { cancelled.insert(name) }
    }

    func release() {
        released = true
        let readers = waiting
        waiting.removeAll()
        for reader in readers { reader.resume() }
    }
}

@MainActor
private func installFlowScenario(_ name: String, _ body: (InstallerFixture, ArchiveModel) throws -> Void) {
    let root = fixtures.appendingPathComponent("install-flow-" + name, isDirectory: true)
    let model = ArchiveModel()
    let firstMountCount = DMGMountRegistry.shared.count
    defer {
        model.closeWindow()
        expect(waitUntil { DMGMountRegistry.shared.count == firstMountCount }, "\(name) 清理了挂载")
    }
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body(InstallerFixture(root: root), model)
    } catch {
        expect(false, name, error.localizedDescription)
    }
}

@MainActor
private func openInstallArchive(_ url: URL, in model: ArchiveModel) -> Bool {
    model.openInSession(url)
    let opened = waitUntil { !model.isLoading && model.current?.archive == url }
    expect(opened, "窗口打开 \(url.lastPathComponent)", model.errorMessage ?? model.status)
    return opened
}

@MainActor
private func testNativeDiskImageBrowsing() {
    installFlowScenario("APFS 单应用与浏览") { fixture, model in
        let source = try fixture.directory("source")
        let icon = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Assets/AppIcon.icns")
        _ = try fixture.app("Example.app", in: source, version: "2.3", icon: icon)
        let folder = source.appendingPathComponent("Docs", isDirectory: true)
        try fixture.fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = Data("镜像文件".utf8)
        try data.write(to: folder.appendingPathComponent("说明.txt"))
        let external = source.appendingPathComponent("External")
        try fixture.fm.createSymbolicLink(atPath: external.path, withDestinationPath: "/Applications")
        let unsafe = source.appendingPathComponent("Unsafe", isDirectory: true)
        try fixture.fm.createDirectory(at: unsafe, withIntermediateDirectories: true)
        try fixture.fm.createSymbolicLink(at: unsafe.appendingPathComponent("External"), withDestinationURL: external)
        let hiddenOnly = source.appendingPathComponent("HiddenOnly", isDirectory: true)
        let hidden = hiddenOnly.appendingPathComponent(".hidden", isDirectory: true)
        try fixture.fm.createDirectory(at: hidden, withIntermediateDirectories: true)
        try fixture.fm.createSymbolicLink(at: hidden.appendingPathComponent("Escape"),
                                          withDestinationURL: URL(fileURLWithPath: "/Applications"))
        for name in ["LoopOnly", "ChainOnly"] {
            let directory = source.appendingPathComponent(name, isDirectory: true)
            let links = directory.appendingPathComponent(".hidden", isDirectory: true)
            try fixture.fm.createDirectory(at: links, withIntermediateDirectories: true)
        }
        // 2 跳循环：逐条看都在卷内，必须靠统一校验识别。
        try fixture.fm.createSymbolicLink(atPath: source.appendingPathComponent("LoopOnly/.hidden/a").path,
                                          withDestinationPath: "b")
        try fixture.fm.createSymbolicLink(atPath: source.appendingPathComponent("LoopOnly/.hidden/b").path,
                                          withDestinationPath: "a")
        // 多跳链式循环。
        for (name, target) in [("a", "b"), ("b", "c"), ("c", "a")] {
            try fixture.fm.createSymbolicLink(atPath: source.appendingPathComponent("ChainOnly/.hidden/\(name)").path,
                                              withDestinationPath: target)
        }
        let image = try fixture.image("single-apfs", from: source, fs: "APFS")
        let listings = OSAllocatedUnfairLock(initialState: 0)
        model.listDMGEntries = { root in
            listings.withLock { $0 += 1 }
            return try DMGSession.listEntries(in: root)
        }
        guard openInstallArchive(image, in: model),
              let flow = model.installation, case let .dmg(volume, .singleApp(app)) = flow.content,
              let initialFrame = model.current else {
            return expect(false, "APFS 镜像进入单应用流程")
        }
        expect(model.showsDMGInstallCard && !model.canBrowseArchive, "单应用 DMG 默认展示居中安装卡")
        expect(!initialFrame.entriesLoaded && initialFrame.entries.isEmpty && listings.withLock { $0 } == 0,
               "单应用卡片先于完整列表就绪")
        expect(app.displayName == "测试 Example" && app.shortVersion == "2.3" && app.size == nil,
               "单应用卡片先展示名称和版本")
        expect(model.status == "已就绪 · single-apfs.dmg", "安装卡状态栏显示就绪")
        expect(waitUntil { (flow.size(for: app) ?? 0) > 0 }, "单应用卡片后台回填体积")
        expect(listings.withLock { $0 } == 0, "计算应用大小无需列出镜像内容")
        expect(DMGMountRegistry.shared.count == 1, "窗口持有一个挂载")
        expect(model.visibleEntries.isEmpty && model.folderTree.isEmpty, "安装卡片期间索引可缓存空列表")
        if let payloadSource = model.makePayloadSource() {
            let entry = ArchiveEntry(path: "Unsafe/", size: 0, modified: "", mode: "d")
            var exportRejected = false
            Task {
                let payload = await model.heldPayloadURL(for: entry, source: payloadSource)
                if let url = payload.url { model.releaseHeldPayload(url, source: payloadSource) }
                exportRejected = payload.failure == .extractionFailed
            }
            expect(waitUntil { exportRejected }, "列表尚未加载时，目录导出仍检查指向卷外的软链")
            let hiddenEntry = ArchiveEntry(path: "HiddenOnly/", size: 0, modified: "", mode: "d")
            var hiddenRejected = false
            Task {
                let payload = await model.heldPayloadURL(for: hiddenEntry, source: payloadSource)
                if let url = payload.url { model.releaseHeldPayload(url, source: payloadSource) }
                hiddenRejected = payload.failure == .extractionFailed
            }
            expect(waitUntil { hiddenRejected }, "隐藏目录里的逃逸软链仍被目录导出拦截")
            for path in ["LoopOnly/", "ChainOnly/"] {
                let loopEntry = ArchiveEntry(path: path, size: 0, modified: "", mode: "d")
                var loopRejected = false
                Task {
                    let payload = await model.heldPayloadURL(for: loopEntry, source: payloadSource)
                    if let url = payload.url { model.releaseHeldPayload(url, source: payloadSource) }
                    loopRejected = payload.failure == .extractionFailed
                }
                expect(waitUntil { loopRejected }, "\(path) 的循环软链在目录导出时被拦截")
            }
        } else {
            expect(false, "安装卡片保留镜像的导出来源")
        }
        model.browseDiskImage()
        expect(model.isLoadingDMGEntries && model.showsDMGInstallCard, "浏览时保留卡片并显示加载状态")
        model.browseDiskImage()
        expect(waitUntil { model.canBrowseArchive && model.installation?.canReturnToCard == true },
               "切换到浏览列表并可返回卡片")
        expect(model.current?.entriesLoaded == true && model.current?.id != initialFrame.id && model.installation === flow,
               "列表更新换用新帧 ID 并保留安装流程")
        expect(model.folderTree.contains { $0.path == "Docs/" } && volume.isAvailable && DMGMountRegistry.shared.count == 1,
               "刷新目录索引并保持原卷挂载")
        expect(!model.isLoadingDMGEntries && model.status == "\(model.visibleEntries.count) 个项目 · single-apfs.dmg",
               "列表完成后状态栏显示当前层的项目数")
        testDMGAppIconState(model: model)
        let browsedID = model.current?.id
        let work = PausedDMGWork()
        defer { work.release() }
        model.submitJob(title: "正在解压", detail: image.lastPathComponent) { _ in
            model.status = "正在解压…"
            await work.pause("解压")
            return .succeeded
        }
        expect(waitUntil { work.started.contains("解压") }, "返回卡片前解压任务已开始")
        model.returnToInstallCard()
        expect(model.showsDMGInstallCard, "从浏览列表返回安装卡")
        expect(model.status == "正在解压…", "返回安装卡片保留正在运行的任务状态")
        work.release()
        expect(waitUntil { model.pendingJobCount == 0 }, "解压任务正常收尾")
        model.browseDiskImage()
        expect(model.canBrowseArchive && model.current?.id == browsedID && listings.withLock { $0 } == 1,
               "返回卡片后二次浏览立即复用列表，重复点击也只扫描一次")
        guard let docs = model.visibleEntries.first(where: { $0.path == "Docs/" }) else {
            return expect(false, "APFS 列表包含标准目录路径")
        }
        model.activate(docs)
        guard let frame = model.current, let file = model.visibleEntries.first(where: { $0.name == "说明.txt" }),
              let externalEntry = frame.entries.first(where: { $0.path == "External" }),
              let payloadSource = model.makePayloadSource() else {
            return expect(false, "子目录帧保留了镜像上下文")
        }
        expect(frame.installation?.volume === volume, "子目录共用当前挂载")
        var preview: URL?
        model.payloadURL(for: file) { preview = $0 }
        let mountedFile = volume.mounted.mountPoint.appendingPathComponent(file.path).resolvingSymlinksInPath()
        expect(preview?.path == mountedFile.path && (preview.flatMap { try? Data(contentsOf: $0) }) == data,
               "预览从挂载卷直接读取 APFS 文件", "预览路径 \(preview?.path ?? "无")，预期 \(mountedFile.path)")
        expect(model.cachedPayloadCount == 0, "镜像预览无需调用归档载荷缓存")
        model.payloadURL(for: externalEntry) { preview = $0 }
        expect(preview == nil, "禁止从只读卷读取指向卷外的链接")
        expect((try? DMGSession.entryURL("../outside", in: volume.mounted)) == nil, "禁止镜像路径穿越")

        guard let drag = EntryDrag.makeDrag(for: file, model: model) else {
            return expect(false, "镜像文件可创建访达拖出承诺")
        }
        let exported = fixture.root.appendingPathComponent("dragged.txt")
        let saved = fixture.root.appendingPathComponent("saved.txt")
        var copiesFinished = false
        Task {
            let dragError = await drag.promise.fulfill(to: exported)
            expect(dragError == nil && (try? Data(contentsOf: exported)) == data, "访达承诺直接复制 APFS 文件")
            if let payload = await model.heldPayloadURL(for: file, source: payloadSource).url {
                defer { model.releaseHeldPayload(payload, source: payloadSource) }
                let outcome: Void? = try? await SafeSave.commitInBackground(payload, to: saved)
                expect(outcome != nil && (try? Data(contentsOf: saved)) == data, "另存为使用挂载载荷安全提交")
            } else {
                expect(false, "另存为取得可读载荷")
            }
            copiesFinished = true
        }
        expect(waitUntil { copiesFinished }, "镜像另存与拖出均收尾")
        let defaults = UserDefaults.standard
        let revealKey = "rrzip.revealAfterExtract"
        let priorSetting = defaults.object(forKey: revealKey)
        defaults.set(false, forKey: revealKey)
        defer { defaults.set(priorSetting, forKey: revealKey) }
        let extraction = try fixture.directory("extraction")
        let extracted = extraction.appendingPathComponent(file.path)
        model.extract(entries: ["Docs/"], from: frame, to: extraction)
        expect(waitUntil { model.pendingJobCount == 0 }, "原生镜像提取任务收尾")
        expect((try? Data(contentsOf: extracted)) == data && model.errorMessage == nil, "选中目录原生提取成功")
        model.closeWindow()
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "关闭子目录窗口后释放 APFS 挂载")
    }
}

@MainActor
private func testImagePresentationPlans() {
    installFlowScenario("多应用、安装包和纯数据") { fixture, model in
        let listings = OSAllocatedUnfairLock(initialState: 0)
        model.listDMGEntries = { root in
            listings.withLock { $0 += 1 }
            return try DMGSession.listEntries(in: root)
        }
        let multiple = try fixture.directory("multiple")
        _ = try fixture.app("Alpha.app", in: multiple)
        _ = try fixture.app("Beta.app", in: multiple)
        guard openInstallArchive(try fixture.image("multiple", from: multiple), in: model),
              let flow = model.installation, case .dmg(_, .multipleApps(let candidates)) = flow.content else {
            return expect(false, "真实多应用 DMG 进入多选安装卡")
        }
        expect(flow.showsCard && candidates.map(\.name) == ["Alpha.app", "Beta.app"], "多应用卡列出全部候选")
        expect(model.current?.entriesLoaded == false && listings.withLock { $0 } == 0,
               "多应用卡片先于完整列表就绪")
        expect(waitUntil { candidates.allSatisfy { (flow.size(for: $0) ?? 0) > 0 } },
               "多应用卡片逐一回填体积")
        expect(flow.selectedApps == Set(candidates.map(\.id)), "多应用默认全选")
        flow.select(candidates[0], false)
        expect(flow.selectedApps == [candidates[1].id], "多应用可取消勾选")
        flow.select(candidates[0], true)
        expect(flow.selectedApps.count == 2, "多应用可再次勾选")
        let packages = try fixture.directory("packages")
        for path in ["Alpha.pkg", "Beta.mpkg"] { try Data().write(to: packages.appendingPathComponent(path)) }
        guard openInstallArchive(try fixture.image("packages", from: packages), in: model),
              case .dmg(let volume, .installerPackages(let urls))? = model.installation?.content else {
            return expect(false, "真实 pkg/mpkg DMG 进入安装程序卡")
        }
        expect(model.showsDMGInstallCard && urls.map(\.lastPathComponent) == ["Alpha.pkg", "Beta.mpkg"],
               "安装程序卡显示每个安装包")
        expect(model.current?.entriesLoaded == false && listings.withLock { $0 } == 0
               && model.installation?.appSizes.isEmpty == true, "安装程序卡片无需提前扫描目录")
        var detachCommands: [[String]] = []
        let busy: DMGSession.CommandRunner = { arguments, _ in
            detachCommands.append(arguments)
            return (stdout: Data(), message: "resource busy", status: 1)
        }
        DMGSession.detach(volume.mounted, force: false, run: busy)
        expect(detachCommands == [["detach", volume.mounted.deviceNode]], "温和卸载失败后不尝试强制卸载")
        detachCommands.removeAll()
        DMGSession.detach(volume.mounted, run: busy)
        expect(detachCommands == [["detach", volume.mounted.deviceNode], ["detach", "-force", volume.mounted.deviceNode]],
               "尚未打开安装程序时保留默认卸载行为")
        volume.markExternalInstallerOpened()
        detachCommands.removeAll()
        DMGSession.detach(volume.mounted, run: busy)
        expect(detachCommands == [["detach", volume.mounted.deviceNode]],
               "交接给 Installer 后，默认清理路径也只尝试温和卸载")
        expect(DMGMountRegistry.shared.contains(source: volume.mounted.source)
               && urls.allSatisfy { fixture.fm.fileExists(atPath: $0.path) }, "占用中的安装包与挂载登记保留")
        model.browseDiskImage()
        expect(waitUntil { model.canBrowseArchive && volume.isAvailable }, "浏览安装包镜像时仍可读取安装程序")
        expect(waitUntil { DMGMountRegistry.shared.count == 1 }, "打开另一镜像释放前一挂载")
        model.returnHome()
        expect(model.current == nil && model.rootArchive == nil, "返回首页撤下窗口帧")
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "离开安装包镜像释放挂载")

        listings.withLock { $0 = 0 }
        let plain = try fixture.directory("plain")
        try Data("data".utf8).write(to: plain.appendingPathComponent("File.txt"))
        try Data("secret".utf8).write(to: plain.appendingPathComponent(".hidden.txt"))
        let plainBackground = try fixture.directory("plain/.background")
        try Data("bg".utf8).write(to: plainBackground.appendingPathComponent("bg.png"))
        let repo = try fixture.directory("plain/repo")
        let workflows = try fixture.directory("plain/repo/.github/workflows")
        try Data("cache/".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        try Data("LOCAL=1".utf8).write(to: repo.appendingPathComponent(".env"))
        try Data("name: CI".utf8).write(to: workflows.appendingPathComponent("ci.yml"))
        try fixture.fm.createSymbolicLink(atPath: plain.appendingPathComponent("Applications").path,
                                          withDestinationPath: "/Applications")
        let apps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        try fixture.alias(at: plain.appendingPathComponent("安装目标"), to: apps)
        try fixture.alias(at: repo.appendingPathComponent("Nested Shortcut"), to: apps)
        try fixture.alias(at: plain.appendingPathComponent("Other Alias"), to: fixture.root)
        let disk = try fixture.image("plain", from: plain)
        guard openInstallArchive(disk, in: model) else { return }
        expect(model.canBrowseArchive && !model.showsDMGInstallCard && model.installation?.canReturnToCard == false,
               "纯数据 DMG 直接浏览且无返回卡片入口")
        expect(model.current?.entriesLoaded == true && listings.withLock { $0 } == 1,
               "纯数据 DMG 提交帧之前完成扫描")
        expect(model.visibleEntries.contains { $0.path == "File.txt" }, "纯数据镜像内容可见")
        expect(!model.showHiddenFiles && model.visibleEntries.allSatisfy { !$0.path.hasPrefix(".") },
               "DMG 浏览默认隐藏点文件和点目录")
        expect(model.entries.contains { $0.path == ".background/bg.png" }
               && model.entries.contains { $0.path == "repo/.github/workflows/ci.yml" },
               "数据列表保留所有用户点文件")
        let alias = model.entries.first { $0.path == "安装目标" }
        expect(alias?.kind == .alias(target: "/Applications") && alias?.isSymlink == false,
               "挂载卷识别真实 Finder 替身并只读解析目标", alias?.helpText ?? "")
        expect(alias?.sizeColumnText == "—" && alias?.previewSizeText == "—"
               && alias?.kindDisplayName == "替身" && alias.map { FileKind($0).symbol } == "arrowshape.turn.up.right",
               "真实替身使用链接图标、替身类型和空大小")
        if let alias, let source = model.makePayloadSource() {
            var rejected = false
            model.payloadURL(for: alias, source: source) { url, failure in
                rejected = url == nil && failure == .extractionFailed
            }
            expect(rejected, "Finder 文件承诺不能通过挂载路径导出卷根替身")
        } else {
            expect(false, "真实替身提供文件承诺来源")
        }
        expect(model.entries.contains { $0.path == "Other Alias" && $0.isAlias && $0.linkTarget != "/Applications" },
               "其他目标的真实 Finder 替身也可识别")
        model.searchText = "ci.yml"
        expect(model.displayEntries.isEmpty, "搜索隐藏祖先下的普通文件时也过滤")
        expect(!model.entries(at: "repo/").contains { $0.name.hasPrefix(".") }
               && !model.folderTree.contains { $0.name == ".background" }, "分栏与侧栏沿用隐藏过滤")
        model.toggleHiddenFiles()
        expect(model.showHiddenFiles && model.displayEntries.map(\.path) == ["repo/.github/workflows/ci.yml"],
               "切换显示后同一搜索立即命中")
        expect(model.entries(at: "repo/").contains { $0.name == ".env" }
               && model.folderTree.contains { $0.name == ".background" }, "分栏与侧栏也显示点文件")
        model.selectAll()
        model.toggleHiddenFiles()
        expect(model.selection.isEmpty && model.displayEntries.isEmpty, "切回隐藏时清理不可见选中项")
        model.searchText = ""
        model.toggleHiddenFiles()
        model.jump(to: "repo/.github/workflows/")
        expect(model.current?.prefix == "repo/.github/workflows/", "可进入已显示的隐藏目录")
        model.toggleHiddenFiles()
        expect(model.current?.prefix == "repo/" && model.visibleEntries.allSatisfy { !$0.name.hasPrefix(".") },
               "在隐藏目录内关闭显示时回到最近的可见祖先")
        model.goBack()
        if let directory = model.visibleEntries.first(where: { $0.path == "repo/" }) {
            model.activate(directory)
            expect(model.status == "1 个项目 · repo", "进入目录后的状态栏只统计可见条目", model.status)
        } else {
            expect(false, "镜像可导航到 repo 目录")
        }
        if let frame = model.current {
            let destination = try fixture.directory("extract-all")
            let defaults = UserDefaults.standard
            let revealKey = "rrzip.revealAfterExtract"
            let previous = defaults.object(forKey: revealKey)
            let destinationKey = ExtractDestinationSetting.defaultsKey
            let previousDestination = defaults.object(forKey: destinationKey)
            defaults.set(false, forKey: revealKey)
            defaults.set(destination.path, forKey: destinationKey)
            defer {
                defaults.set(previous, forKey: revealKey)
                defaults.set(previousDestination, forKey: destinationKey)
            }
            model.extractAll()
            expect(waitUntil { model.pendingJobCount == 0 }, "全部提取任务结束")
            expect(Set((try? fixture.fm.contentsOfDirectory(atPath: destination.path)) ?? [])
                   == ["File.txt", ".hidden.txt", ".background", "Other Alias", "repo"],
                   "全部提取只跳过卷根指向 /Applications 的软链和 Finder 替身")
            for path in ["repo/.gitignore", "repo/.env", "repo/.github/workflows/ci.yml", ".background/bg.png"] {
                let original = try Data(contentsOf: plain.appendingPathComponent(path))
                expect((try? Data(contentsOf: destination.appendingPathComponent(path))) == original,
                       "隐藏状态下全量提取保留 \(path)")
            }
            for path in ["Other Alias", "repo/Nested Shortcut"] {
                let copied = destination.appendingPathComponent(path)
                expect((try? copied.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) == true,
                       "全量提取保留替身 \(path)")
            }
            let explicit = try fixture.directory("extract-explicit")
            model.extract(entries: ["安装目标"], from: frame, to: explicit)
            expect(waitUntil { model.pendingJobCount == 0 }, "显式提取任务结束")
            expect(model.errorMessage?.contains("安装目标") == true
                   && !fixture.fm.fileExists(atPath: explicit.appendingPathComponent("安装目标").path),
                   "显式选择指向 /Applications 的替身时报告路径错误")
            model.errorMessage = nil
        }
        let zip = fixtures.appendingPathComponent("basic.zip")
        guard openInstallArchive(zip, in: model) else { return }
        expect(model.installation == nil && model.canBrowseArchive, "普通多文件 ZIP 只有文件浏览")
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "换成普通归档卸载镜像")
        let staticAlias = repo.appendingPathComponent("Other Alias")
        try fixture.fm.copyItem(at: plain.appendingPathComponent("Other Alias"), to: staticAlias)
        for format in ["zip", "tar"] {
            guard openInstallArchive(disk, in: model) else { return }
            model.toggleHiddenFiles()
            model.toggleHiddenFiles()
            let archive = fixture.root.appendingPathComponent("dotfiles.\(format)")
            try Tar.create(at: archive, from: [repo.appendingPathComponent(".env"), staticAlias], format: format)
            guard openInstallArchive(archive, in: model) else { return }
            expect(model.showHiddenFiles && model.displayEntries.contains { $0.path == ".env" },
                   "同窗从切换过两次的 DMG 打开 \(format) 后恢复默认显示")
            expect(model.entries.contains { $0.path == "Other Alias" && $0.kind == .regularFile },
                   "\(format) 静态列表不猜测替身")
            model.toggleHiddenFiles()
            expect(!model.showHiddenFiles && !model.displayEntries.contains { $0.path == ".env" },
                   "\(format) 窗口也支持切换隐藏")
            let oldFrameID = model.current?.id
            model.loadFrame(url: archive, resetTrail: true)
            expect(waitUntil { !model.isLoading && model.current?.id != oldFrameID }
                   && !model.showHiddenFiles && !model.displayEntries.contains { $0.path == ".env" },
                   "原地刷新同一个 \(format) 保留开关")
        }

        guard openInstallArchive(disk, in: model) else { return }
        model.toggleHiddenFiles()
        guard openInstallArchive(disk, in: model) else { return }
        expect(model.showHiddenFiles && model.displayEntries.contains { $0.path == ".hidden.txt" },
               "同一 DMG 等待旧卷卸载后重开时保留开关")
        model.returnHome()
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "回到首页后卸载原镜像")
        let otherDisk = fixture.root.appendingPathComponent("another.dmg")
        try fixture.fm.copyItem(at: disk, to: otherDisk)
        guard openInstallArchive(otherDisk, in: model) else { return }
        expect(!model.showHiddenFiles && !model.displayEntries.contains { $0.path == ".hidden.txt" },
               "返回首页后打开另一个 DMG 恢复默认隐藏")
        model.toggleHiddenFiles()
        model.toggleHiddenFiles()
        model.returnHome()
        expect(model.showHiddenFiles, "返回首页时清除当前的隐藏文件开关")
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "首页清理另一个 DMG 的挂载")

        model.mountDMG = { _, _ in throw DMGError.hasLicenseAgreement }
        guard openInstallArchive(disk, in: model) else { return }
        if case .license? = model.installation?.content {
            expect(model.showsDMGInstallCard && model.errorMessage == nil, "EULA 用居中回退卡，无通用错误")
            expect(model.status == "需要阅读许可协议 · \(disk.lastPathComponent)", "EULA 卡状态栏显示许可提示")
        } else {
            expect(false, "许可协议挂载错误转入 EULA 回退态")
        }
        expect(ArchiveInstallFlow.diskImageMounterURL.path == "/System/Library/CoreServices/DiskImageMounter.app",
               "许可协议回退显式指定系统挂载器")
        expect(DMGMountRegistry.shared.count == 0, "EULA 回退不持有挂载")
    }
}

@MainActor
private func testLateMountAfterClose() {
    installFlowScenario("挂载完成前关窗") { fixture, model in
        let source = try fixture.directory("source")
        try Data().write(to: source.appendingPathComponent("Data.txt"))
        let image = try fixture.image("late", from: source)
        let finishMount = DispatchSemaphore(value: 0)
        defer { finishMount.signal() }
        model.mountDMG = { source, password in
            let mounted = try DMGSession.mount(source, password: password)
            if finishMount.wait(timeout: .now() + 15) != .success {
                DMGSession.detach(mounted)
                throw ArchiveError.cancelled
            }
            return mounted
        }
        model.openInSession(image)
        expect(waitUntil { DMGMountRegistry.shared.count == 1 }, "读帧提交前已挂载")
        expect(model.openingArchive == image && model.current == nil && model.isLoading && model.isOpeningDiskImage,
               "加载期间记录 DMG 文件名和挂载状态供窗口显示")
        model.closeWindow()
        finishMount.signal()
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "过期挂载回执仍卸载原设备")
        expect(model.current == nil && model.windowClosed, "过期挂载结果不覆盖已关闭窗口")
    }
}

@MainActor
private func testLazyImageExtraction() {
    installFlowScenario("未浏览的镜像提取") { fixture, model in
        let source = try fixture.directory("source")
        _ = try fixture.app("Example.app", in: source)
        let data = Data("镜像文件".utf8)
        try data.write(to: source.appendingPathComponent("Read Me.txt"))
        let image = try fixture.image("deferred", from: source)
        let pending = fixture.root.appendingPathComponent("pending-extraction.json")
        model.pendingExtractionURL = pending
        PendingExtraction.write(archives: [image], mode: .newFolder, to: pending)

        guard openInstallArchive(image, in: model), let frame = model.current else { return }
        let all = fixture.root.appendingPathComponent("deferred")
        expect(model.showsDMGInstallCard && !frame.entriesLoaded, "访达待解压保留安装卡片的延迟列表")
        expect(PendingExtraction.read(from: pending) == nil, "访达待解压已受理")
        expect((try? Data(contentsOf: all.appendingPathComponent("Read Me.txt"))) == data
               && fixture.fm.fileExists(atPath: all.appendingPathComponent("Example.app/Contents/MacOS/demo").path),
               "未浏览的镜像也能补齐条目并整包解压")

        let selected = try fixture.directory("selected")
        model.extract(entries: ["Read Me.txt"], from: frame, to: selected)
        expect(waitUntil { model.pendingJobCount == 0 }, "未浏览镜像的指定路径解压完成")
        expect((try? Data(contentsOf: selected.appendingPathComponent("Read Me.txt"))) == data
               && !fixture.fm.fileExists(atPath: selected.appendingPathComponent("Example.app").path),
               "按路径解压只复制选定的条目")
    }
}

@MainActor
private func testLazyBrowseFailure() {
    installFlowScenario("镜像列表加载失败与重试") { fixture, model in
        let source = try fixture.directory("source")
        _ = try fixture.app("Example.app", in: source)
        let image = try fixture.image("retry-browser", from: source)
        guard openInstallArchive(image, in: model), let flow = model.installation else { return }
        model.listDMGEntries = { _ in throw ArchiveError.tool("无法读取测试目录") }
        model.browseDiskImage()
        expect(waitUntil { !model.isLoadingDMGEntries && model.errorMessage?.contains("无法读取测试目录") == true },
               "列目录失败使浏览按钮恢复并显示错误")
        expect(model.showsDMGInstallCard && model.current?.entriesLoaded == false && flow.volume?.isAvailable == true,
               "列目录失败保留安装卡片和挂载")
        model.listDMGEntries = { try DMGSession.listEntries(in: $0) }
        model.browseDiskImage()
        expect(waitUntil { model.canBrowseArchive && model.current?.entriesLoaded == true }, "恢复后可重试浏览")
    }
}

@MainActor
private func testCancelLazyImageReads() {
    installFlowScenario("取消镜像后台读取") { fixture, model in
        let source = try fixture.directory("source")
        _ = try fixture.app("Example.app", in: source)
        let image = try fixture.image("cancel-reads", from: source)
        let destination = try fixture.directory("applications")
        let basic = fixtures.appendingPathComponent("basic.zip")

        let actions: [(String, () -> Void)] = [
            ("安装", { model.installCurrentApp(trashSource: false, options: fixture.option(destination)) }),
            ("切包", { model.openInSession(basic) }),
            ("重新挂载", { model.openInSession(image) }),
            ("退休流程", { model.installation?.retire() }),
            ("回首页", { model.returnHome() }),
            ("关窗", { model.closeWindow() })
        ]
        for (action, perform) in actions {
            let reads = PausedDMGWork()
            defer {
                reads.release()
                model.testingBeforeListing = nil
            }
            model.listDMGEntries = { root in
                await reads.pause("列表")
                return try DMGSession.listEntries(in: root)
            }
            model.dmgDirectorySize = { app in
                await reads.pause("体积")
                return try DMGSession.directorySize(at: app)
            }
            guard openInstallArchive(image, in: model),
                  let flow = model.installation, let volume = flow.volume else { return }
            model.browseDiskImage()
            let readersStarted = waitUntil(30) { reads.started == ["列表", "体积"] }
            expect(readersStarted, "\(action)前两个后台读取均已开始")
            guard readersStarted else { return }
            model.dmgDirectorySize = { try DMGSession.directorySize(at: $0) }
            var mountingMessage: String?
            if action == "重新挂载" {
                model.testingBeforeListing = { [weak model] in mountingMessage = model?.openingArchiveMessage }
            }
            perform()
            switch action {
            case "安装":
                expect(waitUntil(30) { flow.isInstalling }, "后台读取暂停时仍可开始安装")
            case "切包":
                expect(waitUntil(30) { model.current?.archive == basic && !model.isLoading }, "后台读取暂停时仍可切包")
            default:
                expect(!volume.isAvailable, "\(action)后旧卷不接新读取")
            }
            expect(!model.isLoadingDMGEntries && fixture.fm.fileExists(atPath: volume.mounted.mountPoint.path),
                   "\(action)取消浏览反馈，旧卷仍等待读取结束")
            if action == "重新挂载" {
                expect(model.openingArchiveMessage == "正在卸载上一个映像…", "重开时先显示旧卷卸载提示")
            }
            reads.release()
            expect(waitUntil(30) { reads.cancelled == ["列表", "体积"] },
                   "\(action)取消列表与体积的后台任务")
            expect(waitUntil(30) { !fixture.fm.fileExists(atPath: volume.mounted.mountPoint.path) },
                   "\(action)之后旧挂载正常卸载")

            if action == "安装" {
                expect(waitUntil(30) { flow.result != nil && model.activeInstallation == nil }, "卸载后安装能完成")
            } else if action == "重新挂载" {
                expect(waitUntil(30) { model.installation?.volume?.isAvailable == true && model.installation !== flow },
                       "旧卷卸载后同一映像可重新打开")
                expect(mountingMessage == "正在挂载磁盘映像…", "旧卷卸载后切换到挂载提示")
                model.returnHome()
                expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "重新打开的卷也正常卸载")
            }
        }
    }
}

@MainActor
private func testEncryptedImagePrompt() {
    installFlowScenario("加密镜像") { fixture, model in
        let source = try fixture.directory("source")
        let password = "rrzip-test"
        try Data("locked".utf8).write(to: source.appendingPathComponent("File.txt"))
        let image = try fixture.image("encrypted", from: source, password: password)
        model.openInSession(image)
        expect(waitUntil { model.passwordRequest?.archive == image }, "真实加密镜像复用密码请求")
        expect(model.openingArchiveMessage == "等待输入密码…", "等待密码时加载卡显示对应提示")
        model.submitPassword(nil)
        expect(waitUntil { !model.isLoading && model.passwordRequest == nil }, "取消密钥请求结束加载")
        expect(model.openingArchive == nil && !model.isOpeningDiskImage, "取消密钥请求清理打开归档的加载态")
        expect(model.openingArchiveMessage == nil, "取消密码后清空加载卡文案")
        expect(model.current == nil && DMGMountRegistry.shared.count == 0, "取消解锁保持未打开态")
        model.openInSession(image)
        expect(waitUntil { model.passwordRequest != nil }, "可重新打开加密镜像")
        model.submitPassword("incorrect")
        expect(waitUntil { model.passwordRequest?.isRetry == true }, "错误密码触发重试请求")
        expect(model.openingArchiveMessage == "等待输入密码…", "重试密码时加载卡恢复等待提示")
        model.submitPassword(password)
        expect(waitUntil { !model.isLoading && model.current?.archive == image }, "正确密码解锁并浏览")
        expect(model.isEncrypted && model.visibleEntries.contains { $0.path == "File.txt" }, "加密状态和只读条目已提交")
        model.lockCurrent()
        expect(waitUntil { DMGMountRegistry.shared.count == 0 }, "重新锁定卸载已解密的卷")
    }
}

private func testInstallVersionLabels() {
    let choices: [(VersionRelation, String, String?)] = [
        (.freshInstall, "安装到应用程序", nil),
        (.upgrade(from: "1.1", to: "2.0"), "更新到应用程序", "当前 1.1 → 新版 2.0"),
        (.downgrade(from: "2.1", to: "1.3"), "替换为旧版本", "当前 2.1 → 镜像 1.3"),
        (.reinstall(version: "1.2"), "重新安装", "已安装 1.2"),
        (.replaceExisting, "替换应用程序", "已存在")
    ]
    for (relation, title, detail) in choices {
        expect(relation.installTitle == title, "版本按钮 · \(title)")
        expect(relation.installDetail == detail, "版本说明 · \(title)")
    }
}

@MainActor
private func testDMGInstallTransitions() {
    installFlowScenario("运行中应用与安装完成") { fixture, model in
        let source = try fixture.directory("source")
        let sourceApp = try fixture.app("Lark.app", in: source)
        try fixture.localize(sourceApp, as: "飞书")
        let image = try fixture.image("install", from: source)
        guard openInstallArchive(image, in: model), let flow = model.installation,
              case let .dmg(volume, .singleApp(app)) = flow.content else {
            return expect(false, "本地化应用进入单应用安装卡")
        }
        expect(app.displayName == "飞书", "安装卡使用应用的本地化名称")
        let mountPoint = volume.mounted.mountPoint
        let destination = try fixture.directory("applications")
        let installed = destination.appendingPathComponent("Lark.app")
        let trace = OSAllocatedUnfairLock(initialState: [String]())
        var hooks = ArchiveInstallFlow.Hooks()
        hooks.install = { input, options, admission, jobID, authorize, beforePublish in
            let stopped = trace.withLock {
                $0.append("install")
                return $0.contains("exit")
            }
            guard case .app(let candidate) = input else { throw InstallError.invalidAppBundle(input.name) }
            return try AppInstaller.installApp(from: candidate.sourceURL, options: options, jobID: jobID,
                                               admission: admission, authorize: authorize, beforePublish: beforePublish,
                                               checkRunning: { _, _ in stopped ? [] : [12345] })
        }
        hooks.exitApp = { _, _ in
            trace.withLock { $0.append("unexpected-exit") }
            return false
        }
        hooks.trash = { source in
            let exists = FileManager.default.fileExists(atPath: mountPoint.path)
            trace.withLock { $0.append(exists ? "trash-before-detach" : "trash-after-detach") }
            try FileManager.default.removeItem(at: source)
        }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(model.status == "正在安装「飞书」…", "开始安装时同步更新状态栏")
        expect(waitUntil { flow.runningAppName == "飞书" }, "运行中应用的退出确认使用本地化名称")
        expect(flow.phase == .installing(name: "飞书", completed: 0, total: 1), "安装中使用应用的本地化名称")
        expect(flow.isInstalling && model.formalWrites.appInstalls == 1, "确认期间安装保持进行态且计入收尾")
        flow.answerRunningApp(false)
        expect(waitUntil { model.activeInstallation == nil }, "取消确认结束当次安装")
        expect(model.status == "已就绪 · install.dmg", "取消安装后恢复状态栏")
        expect(flow.phase == .ready && trace.withLock { $0 } == ["install"], "取消后不请求退出、不重试、不卸载")
        expect(DMGMountRegistry.shared.count == 1 && fixture.fm.fileExists(atPath: image.path), "取消保留挂载与源镜像")

        hooks.confirmExit = { _ in true }
        hooks.exitApp = { _, _ in false }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { model.activeInstallation == nil }, "应用拒绝退出时结束当次安装")
        expect(model.status == "已就绪 · install.dmg", "安装失败后恢复状态栏")
        expect(model.notice?.contains("「飞书」未退出，请手动退出后重试") == true && flow.phase == .ready,
               "未退出提示手动处理并允许重试")
        expect(trace.withLock { $0 } == ["install", "install"], "应用未退出不执行替换")

        let work = PausedDMGWork()
        defer { work.release() }
        model.submitJob(title: "正在解压", detail: image.lastPathComponent) { _ in
            model.status = "正在解压…"
            await work.pause("解压")
            return .succeeded
        }
        expect(waitUntil { work.started.contains("解压") }, "安装前解压任务已开始")
        var failedHooks = hooks
        failedHooks.install = { _, _, _, _, _, _ in throw InstallError.copyFailed("测试安装失败") }
        model.installCurrentApp(trashSource: false, options: fixture.option(destination), hooks: failedHooks)
        expect(model.status == "正在解压…", "开始安装时保留解压任务状态")
        expect(waitUntil { model.activeInstallation == nil }, "解压期间失败的安装已收尾")
        expect(model.status == "正在解压…", "安装失败后保留解压任务状态")
        work.release()
        expect(waitUntil { model.job == nil }, "并行解压任务已收尾")

        hooks.confirmExit = { name in trace.withLock { $0.append("confirm-\(name)") }; return true }
        hooks.exitApp = { bundleID, url in
            if bundleID == "test.rrzip.installer", url.path == installed.path {
                trace.withLock { $0.append("exit") }
                return true
            }
            return false
        }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { model.activeInstallation == nil }, "确认退出后重试并收尾")
        expect(trace.withLock { $0 } == ["install", "install", "install", "confirm-飞书", "exit",
                                        "install", "trash-after-detach"], "确认、礼貌退出、安装、卸载、移废纸篓顺序正确")
        expect(flow.result?.applications.map(\.path) == [installed.path] && flow.result?.sourceTrashed == true,
               "安装完成态保存应用路径和源归档清理结果")
        expect(flow.result?.summary == "已安装「飞书」", "安装完成态继续使用应用的本地化名称")
        expect(model.status == "已安装「飞书」 · 源归档已移至废纸篓", "安装成功后状态栏显示摘要")
        expect(fixture.fm.fileExists(atPath: installed.appendingPathComponent("Contents/MacOS/demo").path),
               "再次安装真实拷贝了应用")
        expect(!fixture.fm.fileExists(atPath: image.path) && model.showsDMGInstallCard, "源镜像已移走、保留完成卡")
    }
}

@MainActor
private func testReopenFinishedDMG() {
    installFlowScenario("完成卡片重新打开") { fixture, model in
        let source = try fixture.directory("source")
        _ = try fixture.app("Example.app", in: source)
        let image = try fixture.image("reopen", from: source)
        let destination = try fixture.directory("applications")
        let registry = WindowSessionRegistry()
        registry.register(model)
        defer { registry.unregister(model.sessionID) }

        guard openInstallArchive(image, in: model), let initialFlow = model.installation else { return }
        expect(registry.route(image) == .focus(model.sessionID), "已挂载的同一 DMG 聚焦到当前窗口")
        model.installCurrentApp(trashSource: false, options: fixture.option(destination))
        expect(waitUntil { model.activeInstallation == nil && initialFlow.result != nil }, "保留源镜像的安装已完成")
        expect(DMGMountRegistry.shared.count == 0 && fixture.fm.fileExists(atPath: image.path),
               "完成卡片下设备已卸载，源镜像仍可重新打开")

        let route = registry.route(image)
        expect(route == .reuse(model.sessionID), "系统再次打开同一 DMG 时复用完成卡的窗口")
        guard case .reuse(let id) = route, let reopened = registry.model(id) else { return }
        reopened.openInSession(image)
        expect(registry.route(image) == .focus(model.sessionID), "重新挂载期间合并重复打开请求")
        expect(waitUntil { !reopened.isLoading && reopened.installation?.volume?.isAvailable == true },
               "复用窗口重新挂载 DMG")
        expect(reopened.installation !== initialFlow && reopened.installation?.phase == .ready,
               "重新打开提供可再次安装的卡片")
        reopened.browseDiskImage()
        expect(waitUntil { reopened.canBrowseArchive }, "重新打开的镜像可以浏览")
        reopened.returnToInstallCard()
        reopened.installCurrentApp(trashSource: false, options: fixture.option(destination))
        expect(waitUntil { reopened.activeInstallation == nil && reopened.installation?.result != nil },
               "重新打开后可以完成替换安装")
        reopened.returnHome()
        expect(reopened.current == nil && reopened.rootArchive == nil, "从完成卡片返回首页释放窗口")
        expect(registry.route(image) == .reuse(model.sessionID), "回到首页的窗口也能再次打开源 DMG")
    }
}

@MainActor
private func testWindowLeavesDuringCopy() {
    for closesWindow in [true, false] {
        installFlowScenario(closesWindow ? "拷贝中关窗" : "拷贝中换包") { fixture, model in
            let source = try fixture.directory("source")
            _ = try fixture.app("Example.app", in: source)
            let image = try fixture.image("copy", from: source)
            guard openInstallArchive(image, in: model), let flow = model.installation, let volume = flow.volume else { return }
            let destination = try fixture.directory("applications")
            let copying = OSAllocatedUnfairLock(initialState: false)
            let finishCopy = DispatchSemaphore(value: 0)
            defer { finishCopy.signal() }
            var hooks = ArchiveInstallFlow.Hooks()
            hooks.install = { input, options, admission, jobID, authorize, beforePublish in
                copying.withLock { $0 = true }
                guard case .app(let candidate) = input, finishCopy.wait(timeout: .now() + 15) == .success else {
                    throw InstallError.copyFailed("测试等待超时")
                }
                return try AppInstaller.installApp(from: candidate.sourceURL, options: options, jobID: jobID,
                                                   admission: admission, authorize: authorize, beforePublish: beforePublish)
            }
            model.installCurrentApp(trashSource: false, options: fixture.option(destination), hooks: hooks)
            expect(waitUntil { copying.withLock { $0 } }, "已开始读取安装来源")
            if closesWindow {
                model.closeWindow()
            } else {
                guard openInstallArchive(fixtures.appendingPathComponent("basic.zip"), in: model) else { return }
            }
            let newFrameStatus = model.status
            expect(DMGMountRegistry.shared.count == 1 && !volume.isAvailable, "离开镜像后不接新读取，现有拷贝保持挂载")
            expect(model.formalWrites.appInstalls == 1, "离开窗口后退出协调仍能看到安装")
            FormalWriteLedger.shared.setGate(.waiting)
            defer { FormalWriteLedger.shared.setGate(.idle) }
            finishCopy.signal()
            expect(waitUntil { !model.hasPendingWindowWork && DMGMountRegistry.shared.count == 0 }, "拷贝完成后统一卸载")
            expect(flow.result?.applications.count == 1 && fixture.fm.fileExists(atPath: image.path),
                   "离开未中断拷贝，未勾选则保留源 DMG")
            expect(model.installation == nil, "旧安装完成态不会覆盖新窗口内容")
            if !closesWindow {
                expect(model.status == newFrameStatus, "旧安装完成后保留新归档的状态栏")
            }
        }
    }
}

@MainActor
private func testZipInstallBanner() {
    installFlowScenario("ZIP 横幅和回收失败") { fixture, model in
        let source = try fixture.directory("source")
        let app = try fixture.app("Example.app", in: source)
        let archive = fixture.root.appendingPathComponent("app.zip")
        try fixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
        guard openInstallArchive(archive, in: model),
              let flow = model.installation, case .zip(let candidate) = flow.content else {
            return expect(false, "真实单应用 ZIP 产生安装横幅候选")
        }
        expect(candidate.name == "Example.app" && candidate.estimatedSize > 0, "ZIP 横幅候选包含名称和估算体积")
        expect(model.canBrowseArchive && !flow.bannerDismissed, "ZIP 默认浏览且横幅可见")
        model.dismissZipInstallBanner()
        expect(flow.bannerDismissed && model.canBrowseArchive, "关闭当前 ZIP 横幅保留列表")
        guard openInstallArchive(archive, in: model), let reopened = model.installation else { return }
        expect(reopened !== flow && !reopened.bannerDismissed, "重新打开 ZIP 恢复横幅")
        let destination = try fixture.directory("applications")
        var hooks = ArchiveInstallFlow.Hooks()
        hooks.trash = { _ in throw ArchiveError.tool("测试废纸篓不可用") }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { model.activeInstallation == nil }, "真实 ZIP 安装完成")
        expect(fixture.fm.fileExists(atPath: destination.appendingPathComponent("Example.app/Contents/MacOS/demo").path),
               "ZIP 通过应用安装器解包并落盘")
        expect(reopened.result?.applications.count == 1 && reopened.result?.sourceTrashed == false,
               "移废纸篓失败不覆盖已完成状态")
        expect(reopened.result?.notice?.contains("测试废纸篓不可用") == true && model.errorMessage == nil,
               "移废纸篓失败以柔和提示反馈")
        expect(model.canBrowseArchive && fixture.fm.fileExists(atPath: archive.path), "回收失败保留 ZIP 和文件浏览")

        guard openInstallArchive(archive, in: model), let finalFlow = model.installation else { return }
        hooks.trash = { try FileManager.default.removeItem(at: $0) }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { model.activeInstallation == nil }, "ZIP 替换安装及源归档清理收尾")
        expect(finalFlow.result?.sourceTrashed == true && !model.canBrowseArchive && model.installation === finalFlow,
               "移走 ZIP 后停用归档列表并保留完成横幅")
        expect(!model.recentArchives.contains { $0.url == archive }, "清理近期列表中的已回收归档")
        model.dismissZipInstallBanner()
        expect(model.current == nil, "关闭已回收归档的完成横幅回到首页")
    }
}

@MainActor
private func testCancelZipInstall() {
    installFlowScenario("取消 ZIP 安装与等待授权") { fixture, model in
        let source = try fixture.directory("source")
        let name = "Example.app"
        let app = try fixture.app(name, in: source, version: "2.0")
        let archive = fixture.root.appendingPathComponent("app.zip")
        try fixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
        guard openInstallArchive(archive, in: model), let flow = model.installation else { return }
        let destination = try fixture.directory("applications")
        let oldApp = try fixture.app(name, in: destination, version: "1.0")
        let plist = oldApp.appendingPathComponent("Contents/Info.plist")
        let original = try Data(contentsOf: plist)
        let receivedID = OSAllocatedUnfairLock(initialState: UUID?.none)
        let receivedCancel = OSAllocatedUnfairLock(initialState: false)
        let resumeCopy = DispatchSemaphore(value: 0)
        defer { resumeCopy.signal() }
        var hooks = ArchiveInstallFlow.Hooks()
        let install = hooks.install
        hooks.install = { input, options, admission, jobID, authorize, beforePublish in
            do {
                return try install(input, options, admission, jobID, authorize) {
                    receivedID.withLock { $0 = jobID }
                    guard resumeCopy.wait(timeout: .now() + 15) == .success else {
                        throw InstallError.copyFailed("测试等待超时")
                    }
                    try beforePublish()
                }
            } catch ArchiveError.cancelled {
                receivedCancel.withLock { $0 = true }
                throw ArchiveError.cancelled
            }
        }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        let copying = waitUntil { receivedID.withLock { $0 } != nil }
        expect(copying && flow.isInstalling && flow.canCancelInstall, "ZIP 已复制到同卷暂存，发布前仍可取消")
        guard let jobID = receivedID.withLock({ $0 }) else { return }
        let staged = try fixture.fm.contentsOfDirectory(atPath: destination.path)
        expect(staged.contains { $0.hasPrefix(".rrzip-install-") }, "发布前目标同卷已有暂存")
        flow.cancelInstall()
        expect(flow.isInstalling && !flow.canCancelInstall && flow.installProgressMessage == "正在取消安装…",
               "ZIP 在执行体收尾前显示正在取消")
        expect(TaskRegistry.wasCancelled(jobID), "取消的是 ZIP 安装钩子收到的任务 ID")
        resumeCopy.signal()
        expect(waitUntil { model.activeInstallation == nil }, "取消的 ZIP 安装收尾")
        expect(receivedCancel.withLock { $0 } && flow.phase == .ready && model.notice == "已取消安装",
               "ZIP 安装器观察到取消并回到就绪")
        expect(!TaskRegistry.wasCancelled(jobID) && model.formalWrites.isEmpty, "取消后释放任务 ID 和安装登记")
        let entries = try fixture.fm.contentsOfDirectory(atPath: destination.path)
        expect(entries == [name] && (try? Data(contentsOf: plist)) == original,
               "取消后目标只保留原样的旧应用")
        expect(fixture.fm.fileExists(atPath: archive.path), "取消后保留选中了回收的源 ZIP")

        try fixture.fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: destination.path)
        defer { try? fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path) }
        let resumeAuthorization = DispatchSemaphore(value: 0)
        defer { resumeAuthorization.signal() }
        hooks.install = { input, options, admission, jobID, authorize, beforePublish in
            receivedID.withLock { $0 = jobID }
            return try install(input, options, admission, jobID, authorize, beforePublish)
        }
        hooks.authorize = { _, _ in
            guard resumeAuthorization.wait(timeout: .now() + 15) == .success else {
                throw InstallError.copyFailed("测试等待超时")
            }
            throw InstallError.authorizationCancelled
        }
        model.installCurrentApp(trashSource: false, options: InstallOptions(destinationDirectory: destination), hooks: hooks)
        let authorizing = waitUntil { flow.isInstalling && flow.installProgressMessage == "正在等待授权，无法取消" }
        expect(authorizing && !flow.canCancelInstall, "ZIP 提权时禁用取消并显示原因")
        guard authorizing, let retryID = receivedID.withLock({ $0 }) else { return }
        flow.cancelInstall()
        expect(retryID != jobID && !TaskRegistry.wasCancelled(retryID), "重试使用新的 ID，等待授权时不提交取消")
        resumeAuthorization.signal()
        expect(waitUntil { model.activeInstallation == nil } && flow.phase == .ready && model.notice == "已取消安装",
               "系统取消授权后回到就绪")
    }
}

@MainActor
private func testQuitAfterZipPublish() {
    installFlowScenario("ZIP 最终发布与退出") { fixture, model in
        let source = try fixture.directory("source")
        let app = try fixture.app("Example.app", in: source, version: "2.0")
        let archive = fixture.root.appendingPathComponent("app.zip")
        try fixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
        guard openInstallArchive(archive, in: model), let flow = model.installation else { return }
        let destination = try fixture.directory("applications")
        try fixture.app("Example.app", in: destination, version: "1.0")
        let coordinator = TerminationCoordinator()
        coordinator.host = model
        coordinator.defersPrompt = false
        coordinator.ask = { .cancelAndQuit }
        defer { FormalWriteLedger.shared.reset() }
        let committing = OSAllocatedUnfairLock(initialState: UUID?.none)
        let published = OSAllocatedUnfairLock(initialState: false)
        let publish = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        defer { publish.signal(); finish.signal() }
        var hooks = ArchiveInstallFlow.Hooks()
        let install = hooks.install
        hooks.install = { input, options, admission, jobID, authorize, beforePublish in
            let url = try install(input, options, admission, jobID, authorize) {
                try beforePublish()
                committing.withLock { $0 = jobID }
                guard publish.wait(timeout: .now() + 15) == .success else {
                    throw InstallError.copyFailed("测试等待超时")
                }
            }
            published.withLock { $0 = true }
            guard finish.wait(timeout: .now() + 15) == .success else { throw InstallError.copyFailed("测试等待超时") }
            return url
        }
        hooks.trash = { try FileManager.default.removeItem(at: $0) }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { committing.withLock { $0 } != nil }, "进入最终提交后暂停实际发布")
        guard let jobID = committing.withLock({ $0 }) else { return }
        expect(!flow.canCancelInstall && flow.installProgressMessage == "正在完成安装…"
               && AppInstaller.inspectExistingApp(named: "Example.app", in: destination)?.shortVersion == "1.0",
               "旧版仍在时就已关闭最终发布的取消入口")
        flow.cancelInstall()
        expect(!TaskRegistry.wasCancelled(jobID), "进入最终发布后拒绝取消")
        publish.signal()
        expect(waitUntil { published.withLock { $0 } }, "新版已发布但安装结果尚未交回流程")
        expect(!flow.canCancelInstall && model.activeInstallation === flow
               && AppInstaller.inspectExistingApp(named: "Example.app", in: destination)?.shortVersion == "2.0",
               "最终发布返回前保持禁用取消并保留新版")
        expect(coordinator.requestTermination() == .terminateLater && coordinator.state == .cancelling
               && coordinator.terminateCount == 0 && !TaskRegistry.wasCancelled(jobID), "退出等待已进入最终提交的任务")
        expect(fixture.fm.fileExists(atPath: archive.path), "源 ZIP 等安装结果确认后才回收")
        finish.signal()
        expect(waitUntil { coordinator.terminateCount == 1 && model.activeInstallation == nil }, "最终提交和回收收尾后退出")
        expect(flow.result?.sourceTrashed == true && !fixture.fm.fileExists(atPath: archive.path),
               "最终提交成功且未受理取消，按原选择回收源 ZIP")
    }
}

@MainActor
private func testQuitWhileWaitingForInstallLock() {
    installFlowScenario("取消等待安装锁的 ZIP") { fixture, first in
        let registry = WindowSessionRegistry()
        let second = registry.makeModel()
        registry.register(first)
        registry.register(second)
        defer { second.closeWindow() }
        let destination = try fixture.directory("applications")
        let name = "Example.app"
        try fixture.app(name, in: destination, version: "1.0")
        func makeZip(_ version: String) throws -> URL {
            let folder = try fixture.directory(version)
            let app = try fixture.app(name, in: folder, version: version)
            let zip = folder.appendingPathComponent("app.zip")
            try fixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
            return zip
        }
        let firstZip = try makeZip("2.0")
        let secondZip = try makeZip("3.0")
        guard openInstallArchive(firstZip, in: first), let firstFlow = first.installation,
              openInstallArchive(secondZip, in: second), let secondFlow = second.installation else { return }
        try fixture.fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: destination.path)
        defer { try? fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path) }
        let releaseAuthorization = DispatchSemaphore(value: 0)
        defer { releaseAuthorization.signal() }
        var firstHooks = ArchiveInstallFlow.Hooks()
        firstHooks.authorize = { script, _ in
            guard releaseAuthorization.wait(timeout: .now() + 30) == .success else {
                throw InstallError.copyFailed("测试等待超时")
            }
            let result = try InstallerProcess.run("/bin/sh", ["-c", script])
            guard result.status == 0 else { throw InstallError.copyFailed(result.message) }
        }
        first.installCurrentApp(trashSource: false, options: InstallOptions(destinationDirectory: destination), hooks: firstHooks)
        let authorizing = waitUntil { firstFlow.installProgressMessage == "正在等待授权，无法取消" }
        expect(authorizing, "第一个同名 ZIP 安装持锁等待模拟授权")
        guard authorizing else { return }
        try fixture.fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)

        let blocked = OSAllocatedUnfairLock(initialState: Optional<(id: UUID, staging: URL)>.none)
        var secondHooks = ArchiveInstallFlow.Hooks()
        secondHooks.install = { input, options, admission, jobID, authorize, beforePublish in
            guard case let .zip(archive, candidate, password) = input else { throw InstallError.invalidAppBundle(input.name) }
            return try AppInstaller.installAppFromZip(archive: archive, candidate: candidate, password: password,
                                                      options: options, jobID: jobID, admission: admission,
                                                      authorize: authorize, beforePublish: beforePublish, onLockWait: { app in
                blocked.withLock { $0 = (jobID, app.deletingLastPathComponent().deletingLastPathComponent()) }
            })
        }
        second.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: secondHooks)
        expect(waitUntil { blocked.withLock { $0 } != nil }, "第二个同名 ZIP 解包后实际等待安装锁")
        guard let worker = blocked.withLock({ $0 }) else { return }
        let beforeCancel = try fixture.fm.contentsOfDirectory(atPath: destination.path)
        expect(fixture.fm.fileExists(atPath: worker.staging.path) && beforeCancel == [name]
               && AppInstaller.inspectExistingApp(named: name, in: destination)?.shortVersion == "1.0",
               "等待者已持有 ZIP 解包暂存，同一目标尚未开始复制或发布")

        let coordinator = TerminationCoordinator()
        coordinator.host = registry
        coordinator.defersPrompt = false
        coordinator.ask = { .cancelAndQuit }
        defer { FormalWriteLedger.shared.reset() }
        expect(coordinator.workload.appInstalls == 2 && coordinator.requestTermination() == .terminateLater,
               "两个安装计入退出收尾")
        expect(TaskRegistry.wasCancelled(worker.id), "取消并退出标记等待安装锁的任务")
        expect(waitUntil(5) { second.activeInstallation == nil }, "持锁安装仍在授权时等待者独立退出")
        expect(secondFlow.phase == .ready && second.notice == "已取消安装" && fixture.fm.fileExists(atPath: secondZip.path)
               && !fixture.fm.fileExists(atPath: worker.staging.path), "等待者清理 ZIP 暂存并保留源归档")
        expect(first.activeInstallation === firstFlow && coordinator.workload.appInstalls == 1
               && coordinator.terminateCount == 0, "退出只等待仍在授权的安装")
        releaseAuthorization.signal()
        expect(waitUntil { coordinator.terminateCount == 1 && first.activeInstallation == nil }, "持锁安装结束后正常退出")
        expect(AppInstaller.inspectExistingApp(named: name, in: destination)?.shortVersion == "2.0"
               && firstFlow.result?.applications.count == 1 && secondFlow.installed.isEmpty,
               "同一目标只由持锁安装发布，等待者没有覆盖它")
    }
}

@MainActor
private func testQuitDuringMultiAppInstall(afterFirstPublish: Bool = false) {
    installFlowScenario(afterFirstPublish ? "首个应用发布后取消多应用安装" : "退出时取消多应用安装") { fixture, model in
        let source = try fixture.directory("source")
        let destination = try fixture.directory("applications")
        for name in ["A.app", "B.app", "C.app"] { try fixture.app(name, in: source, version: "2.0") }
        try fixture.app("B.app", in: destination, version: "1.0")
        let image = try fixture.image("multi-cancel", from: source)
        guard openInstallArchive(image, in: model), let flow = model.installation else { return }
        let registry = WindowSessionRegistry()
        registry.register(model)
        let coordinator = TerminationCoordinator()
        coordinator.host = registry
        coordinator.defersPrompt = false
        coordinator.ask = { .cancelAndQuit }
        defer { FormalWriteLedger.shared.reset() }
        let staged = OSAllocatedUnfairLock(initialState: UUID?.none)
        let resumeCommit = DispatchSemaphore(value: 0)
        defer { resumeCommit.signal() }
        var hooks = ArchiveInstallFlow.Hooks()
        hooks.install = { input, options, admission, jobID, authorize, beforePublish in
            guard case .app(let app) = input else { throw InstallError.invalidAppBundle(input.name) }
            func pause() {
                staged.withLock { $0 = jobID }
                _ = resumeCommit.wait(timeout: .now() + 15)
            }
            var checks = 0
            let url = try AppInstaller.installApp(from: app.sourceURL, options: options, jobID: jobID,
                                                 admission: admission, authorize: authorize, beforePublish: beforePublish,
                                                 checkRunning: { _, _ in
                checks += 1
                if !afterFirstPublish, app.name == "B.app", checks == 2 { pause() }
                return []
            })
            if afterFirstPublish, app.name == "A.app" { pause() }
            return url
        }
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { staged.withLock { $0 } != nil }, "多应用安装到达预定取消点")
        guard let jobID = staged.withLock({ $0 }) else { return }
        let beforeCancel = try fixture.fm.contentsOfDirectory(atPath: destination.path)
        if afterFirstPublish {
            expect(flow.canCancelInstall && flow.installed.isEmpty && Set(beforeCancel) == ["A.app", "B.app"],
                   "首个应用已发布尚未回报，可以取消后续安装")
        } else {
            expect(beforeCancel.contains { $0.hasPrefix(".rrzip-install-") }, "第二个应用已写入同卷暂存尚未发布")
        }
        expect(coordinator.requestTermination() == .terminateLater && coordinator.state == .cancelling,
               "取消并退出等待安装收尾")
        expect(TaskRegistry.wasCancelled(jobID) && coordinator.terminateCount == 0, "退出协调取消安装且等待清理")
        resumeCommit.signal()
        expect(waitUntil { coordinator.terminateCount == 1 && model.activeInstallation == nil }, "回滚后正常退出")
        let afterCancel = try fixture.fm.contentsOfDirectory(atPath: destination.path)
        expect(Set(afterCancel) == ["A.app", "B.app"] && flow.installed.map(\.lastPathComponent) == ["A.app"],
               "保留已完成的 A 和先前的 B，后续 C 未安装，暂存已清理")
        expect(AppInstaller.inspectExistingApp(named: "B.app", in: destination)?.shortVersion == "1.0",
               "取消安装保留 B 的旧版本")
        expect(flow.phase == .ready && model.notice == "已安装 1 个应用。已取消安装"
               && fixture.fm.fileExists(atPath: image.path), "部分安装给出取消提示并保留源 DMG")
    }
}

@MainActor
private func testNestedZipKeepsSource() {
    installFlowScenario("嵌套 ZIP 禁用回收") { fixture, model in
        let source = try fixture.directory("source")
        let app = try fixture.app("Nested.app", in: source)
        let zip = fixture.root.appendingPathComponent("nested.zip")
        try fixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])
        let outer = fixture.root.appendingPathComponent("outer.tar")
        try Tar.create(at: outer, from: [zip], format: "tar")
        guard openInstallArchive(outer, in: model),
              let entry = model.visibleEntries.first(where: { $0.name == "nested.zip" }) else {
            return expect(false, "外层归档含有单应用 ZIP")
        }
        model.toggleHiddenFiles()
        model.enter(entry)
        expect(waitUntil { model.isNested && !model.isLoading }, "从外层归档进入嵌套 ZIP")
        expect(model.showHiddenFiles, "进入嵌套 ZIP 后恢复其默认显示策略")
        guard let nested = model.current, let flow = model.installation, case .zip = flow.content else {
            return expect(false, "嵌套 ZIP 仍识别安装候选")
        }
        expect(!model.canTrashInstallSource && nested.archive != zip, "嵌套 ZIP 横幅隐藏废纸篓选项")
        guard let appFolder = model.visibleEntries.first(where: \.isDirectory) else {
            return expect(false, "嵌套 ZIP 含有应用目录")
        }
        model.activate(appFolder)
        expect(model.isNested && !model.canTrashInstallSource && model.installation === flow,
               "进入嵌套 ZIP 的子目录后仍禁用废纸篓选项")
        let didTrash = OSAllocatedUnfairLock(initialState: false)
        var hooks = ArchiveInstallFlow.Hooks()
        hooks.trash = { _ in didTrash.withLock { $0 = true } }
        let destination = try fixture.directory("applications")
        model.installCurrentApp(trashSource: true, options: fixture.option(destination), hooks: hooks)
        expect(waitUntil { model.activeInstallation == nil && flow.result != nil }, "嵌套 ZIP 完成真实安装")
        expect(!didTrash.withLock { $0 } && flow.result?.sourceTrashed == false, "嵌套 ZIP 忽略开启的废纸篓偏好")
        expect(fixture.fm.fileExists(atPath: nested.archive.path) && model.canBrowseArchive,
               "安装完成后内部副本仍可继续浏览")
    }
}

private func testDMGSelectEntriesTrieEdgeCases() {
    print("DMG · 分段前缀树条目筛选边界（前缀隔离、空选与纯斜杠）")
    let dmgEntries = [
        ArchiveEntry(path: "Applications", size: 13, modified: "", mode: "l", symlinkTarget: "/Applications"),
        ArchiveEntry(path: "应用程序", size: 13, modified: "", mode: "l", symlinkTarget: "/Applications"),
        ArchiveEntry(path: " ", size: 14, modified: "", mode: "l", symlinkTarget: "/Applications/"),
        ArchiveEntry(path: "Alias", size: 128, modified: "", mode: "-", kind: .alias(target: "/Applications/")),
        ArchiveEntry(path: "Unresolved", size: 128, modified: "", mode: "-", kind: .alias(target: nil)),
        ArchiveEntry(path: "Different Target", size: 128, modified: "", mode: "-", kind: .alias(target: "/Applications-old")),
        ArchiveEntry(path: "Other Link", size: 13, modified: "", mode: "l", symlinkTarget: "/Users/Shared"),
        ArchiveEntry(path: "Sub/Link", size: 13, modified: "", mode: "l", symlinkTarget: "/Applications"),
        ArchiveEntry(path: "App/", size: 0, modified: "", mode: "d"),
        ArchiveEntry(path: "App/a.txt", size: 1, modified: "", mode: "-"),
        ArchiveEntry(path: "App/sub/c.txt", size: 1, modified: "", mode: "-"),
        ArchiveEntry(path: "Apple/b.txt", size: 1, modified: "", mode: "-")
    ]
    expect(
        DMGSession.selectEntries(dmgEntries, matching: []).map(\.path)
            == ["Unresolved", "Different Target", "Other Link", "Sub/Link", "App/", "App/a.txt", "App/sub/c.txt", "Apple/b.txt"],
        "全部解压只跳过卷根明确指向 /Applications 的快捷方式，保留解析失败的替身"
    )
    expect(
        DMGSession.selectEntries(dmgEntries, matching: ["应用程序"]).map(\.path) == ["应用程序"],
        "显式单选仍返回快捷方式，交由路径守卫拦截"
    )
    do {
        try ArchivePathGuard.validateSymlinks([("应用程序", "/Applications")])
        expect(false, "显式选择绝对路径软链仍被路径守卫拦截")
    } catch {
        expect(true, "显式选择绝对路径软链仍被路径守卫拦截")
    }
    expect(
        DMGSession.selectEntries(dmgEntries, matching: ["App/"]).map(\.path)
            == ["App/", "App/a.txt", "App/sub/c.txt"],
        "选中 App/ 命中其自身与子树且不误匹配同前缀兄弟目录 Apple/"
    )
    expect(
        DMGSession.selectEntries(dmgEntries, matching: ["App/sub"]).map(\.path) == ["App/sub/c.txt"],
        "选中深层子目录 App/sub 仅命中其子树"
    )
    expect(
        DMGSession.selectEntries(dmgEntries, matching: ["///"]).isEmpty,
        "纯斜杠选择路径返回空集而不退化为空选"
    )
}

@MainActor
private func testDMGAppIconState(model: ArchiveModel) {
    let store = ThumbnailStore()
    let pixel = EntryThumbnail.pixelSize(side: 64, scale: 2, isPackage: true)
    expect(pixel == 128, "64pt Retina 应用图标请求 128 像素")
    guard let entry = model.entries.first(where: \.isAppBundle),
          let key = store.key(for: entry, model: model, maxPixel: pixel) else {
        return expect(false, "真实挂载卷提供应用图标请求")
    }
    var realIcon: CGImage?
    var loaded = false
    Task {
        realIcon = await store.loadMedia(for: entry, model: model, request: key)
        loaded = true
    }
    expect(waitUntil { loaded }, "挂载卷应用图标异步读取完成")
    guard let realIcon else { return expect(false, "系统能读取测试应用的图标") }
    expect(realIcon.width >= 128 && realIcon.height >= 128, "真实 .icns 选择了 Retina 位图",
           "\(realIcon.width) × \(realIcon.height)")
    expect(store.cached(forKey: key) === realIcon, "包图标进入共享的缩略图缓存")
    store.clear()
    expect(store.cached(forKey: key) == nil, "清理媒体缓存也移除应用图标")
    guard let request = store.key(for: entry, model: model, maxPixel: pixel) else {
        return expect(false, "清理后可发起应用图标的新请求")
    }

    let pause = PausedDMGWork()
    defer { pause.release() }
    var renderCount = 0
    var sharedImage: CGImage?
    let renderer = Task {
        sharedImage = await store.load(request) {
            renderCount += 1
            await pause.pause("图标")
            return realIcon
        }
    }
    expect(waitUntil { pause.started.contains("图标") }, "共享渲染已开始但图标尚未就绪")
    var readyRequest: MediaKey?
    var completed = false
    var started = false
    let first = Task {
        started = true
        readyRequest = await EntryThumbnail.completedRequest(request, entry: entry, model: model, store: store)
        completed = true
    }
    expect(waitUntil { started } && !completed && readyRequest == nil, "渲染挂起期间单元格不会提前置为就绪")
    first.cancel()
    expect(waitUntil { completed } && readyRequest == nil, "取消的单元格及时返回且请求仍未就绪")
    completed = false
    started = false
    Task {
        started = true
        readyRequest = await EntryThumbnail.completedRequest(request, entry: entry, model: model, store: store)
        completed = true
    }
    expect(waitUntil { started } && !completed, "重入等待同一在途图标")
    pause.release()
    expect(waitUntil { completed && sharedImage != nil }, "重入和原有订阅者都完成")
    expect(readyRequest == request && renderCount == 1 && sharedImage === realIcon,
           "只渲染一次且在图标完成后标记请求就绪")
    renderer.cancel()

    store.clear()
    guard let obsolete = store.key(for: entry, model: model, maxPixel: pixel) else {
        return expect(false, "清理前有可取消的图标请求")
    }
    let obsoletePause = PausedDMGWork()
    defer { obsoletePause.release() }
    var discarded = false
    Task {
        discarded = await store.load(obsolete) {
            await obsoletePause.pause("旧图标")
            return realIcon
        } == nil
    }
    expect(waitUntil { obsoletePause.started.contains("旧图标") }, "旧请求正在处理")
    store.clear()
    expect(waitUntil { discarded }, "清理立即释放旧请求的等待方")
    obsoletePause.release()
    expect(waitUntil { obsoletePause.cancelled.contains("旧图标") }, "清理取消在途渲染")
    expect(store.cached(forKey: obsolete) == nil, "过期结果不能填回缓存")
}

@MainActor
func verifyVolumeSwitching(image: URL, names: [String], fixture: InstallerFixture) throws {
    let model = ArchiveModel()
    defer { model.closeWindow() }
    let wrapper = fixture.root.appendingPathComponent("outer.tar")
    try Tar.create(at: wrapper, from: [image], format: "tar")
    guard openInstallArchive(wrapper, in: model), let outer = model.current,
          let nested = model.visibleEntries.first(where: { $0.name == image.lastPathComponent }) else {
        return expect(false, "外层归档包含真实双分区镜像")
    }
    model.enter(nested)
    guard waitUntil(15, { model.showsDMGInstallCard }), let flow = model.installation,
          let original = flow.volume, let data = original.mounted.mountPoints.last else {
        return expect(false, "真实两卷镜像打开安装卡")
    }
    let appPoint = original.mounted.mountPoint
    model.browseDiskImage()
    expect(waitUntil { model.canBrowseArchive }, "安装卷可主动浏览")
    let source = model.makePayloadSource()
    model.searchText = "payload"
    if let entry = model.displayEntries.first { model.select(entry) }
    let gate = PausedDMGWork()
    defer { gate.release() }
    model.listDMGEntries = { point in
        await gate.pause("迟到的卷列表")
        return try DMGSession.listEntries(in: point)
    }
    model.switchVolume(to: data)
    expect(waitUntil { gate.started.contains("迟到的卷列表") }, "后台读取已开始")
    model.switchVolume(to: appPoint)
    gate.release()
    expect(waitUntil { gate.cancelled.contains("迟到的卷列表") }, "迟到的读取收到取消")
    model.listDMGEntries = { try DMGSession.listEntries(in: $0) }
    expect(model.installation === flow && !model.isSwitchingVolume, "快速切回当前卷撤销前一个请求")
    model.switchVolume(to: data)
    expect(waitUntil { model.installation?.volume?.mounted.mountPoint == data }, "数据卷完成切换")
    expect(model.trail.first?.id == outer.id && model.searchText.isEmpty && model.selection.isEmpty
           && model.canBrowseArchive && model.installation?.canReturnToCard == false, "切卷保留外层栈并重置浏览状态")
    if let source, let entry = source.frame.entries.first(where: { $0.path == "payload.txt" }) {
        var bytes: Data?
        model.payloadURL(for: entry, source: source) { url, _ in bytes = url.flatMap { try? Data(contentsOf: $0) } }
        expect(bytes == Data(names[1].utf8), "切卷后旧拖拽来源仍读取安装卷")
    } else { expect(false, "已绑定安装卷拖拽来源") }
    let guiDestination = try fixture.directory("gui-current-volume")
    if let frame = model.current {
        model.extract(entries: [], from: frame, to: guiDestination)
        expect(waitUntil { model.job == nil && model.queuedCount == 0 }
               && fixture.fm.fileExists(atPath: guiDestination.appendingPathComponent(".background/user.txt").path),
               "GUI 全部解压保留当前数据卷的用户布局目录")
    }
    model.switchVolume(to: appPoint)
    expect(waitUntil { model.installation?.volume?.mounted.mountPoint == appPoint && model.canBrowseArchive },
           "切回安装卷恢复用户选择的列表")
    model.jump(to: "Utilities/Editors")
    guard let entry = model.visibleEntries.first(where: { $0.isAppBundle }), let frame = model.current,
          let candidate = ArchiveModel.listedCandidate(entry, mounted: original.mounted) else {
        return expect(false, "真实两层目录中识别应用")
    }
    model.select(entry)
    let destination = try fixture.directory("private-applications")
    model.installCurrentApp(trashSource: true, options: fixture.option(destination), listedApp: candidate, frameID: frame.id)
    expect(model.activeInstallation != nil, "列表安装在返回前完成准入")
    model.switchVolume(to: data)
    expect(!model.isSwitchingVolume, "安装期间拒绝切卷")
    expect(waitUntil { model.activeInstallation == nil } && fixture.fm.fileExists(atPath: destination.appendingPathComponent(candidate.name).path)
           && model.current?.id == frame.id && model.canBrowseArchive && fixture.fm.fileExists(atPath: frame.archive.path),
           "列表安装完成且保持浏览与源映像")
    model.closeWindow()
    expect(waitUntil { !original.isAvailable && !fixture.fm.fileExists(atPath: appPoint.path) }, "关窗释放所有卷")
}

func runDMGInstallFlowTests() {
    print("DMG 安装卡、ZIP 横幅与窗口生命周期")
    testDMGSelectEntriesTrieEdgeCases()
    MainActor.assumeIsolated {
        testNativeDiskImageBrowsing()
        testImagePresentationPlans()
        testLateMountAfterClose()
        testLazyImageExtraction()
        testLazyBrowseFailure()
        testCancelLazyImageReads()
        testEncryptedImagePrompt()
        testBatchAndStashDMG()
        testInstallVersionLabels()
        testDMGInstallTransitions()
        testReopenFinishedDMG()
        testWindowLeavesDuringCopy()
        testZipInstallBanner()
        testCompatibleZipInstallAdmission()
        testCancelZipInstall()
        testQuitAfterZipPublish()
        testQuitWhileWaitingForInstallLock()
        testQuitDuringMultiAppInstall()
        testQuitDuringMultiAppInstall(afterFirstPublish: true)
        testNestedZipKeepsSource()
    }
}

@MainActor
private func testBatchAndStashDMG() {
    installFlowScenario("DMG 批量与暂存锁定") { fixture, model in
        let source = try fixture.directory("data")
        let payload = Data("payload".utf8)
        try payload.write(to: source.appendingPathComponent("file.txt"))
        let image = try fixture.image("batch-disk", from: source)
        let destination = try fixture.directory("batch-output")
        let batch = BatchRunner(urls: [image], mode: .extract)
        batch.destination = destination
        batch.start()
        expect(waitUntil(15) { !batch.running && batch.jobs.first?.state == .done }, "批量解压原生 DMG")
        expect(try Data(contentsOf: destination.appendingPathComponent("batch-disk/file.txt")) == payload,
               "批量解压发布 DMG 内容")
        let checked = BatchRunner(urls: [image], mode: .verify)
        checked.start()
        expect(waitUntil(15) { !checked.running && checked.jobs.first?.state == .done }, "批量校验原生 DMG")

        let item = StashItem(archive: image, path: "file.txt", size: Int64(payload.count))
        let exported = try ArchiveStash.exportStashItem(item, to: destination, layout: .flat, password: nil)
        expect(!exported.skipped && (try? Data(contentsOf: exported.url)) == payload, "暂存区导出单卷 DMG")

        let privateImage = try fixture.image("stash-locked", from: source, password: "stash password")
        model.passwords[privateImage.path] = "stash password"
        guard openInstallArchive(privateImage, in: model) else { return }
        model.addToStash(archive: privateImage, path: "file.txt", size: Int64(payload.count))
        let gate = PausedDMGWork()
        defer { gate.release() }
        model.submitJob(title: "占位任务", detail: "") { _ in
            await gate.pause("queue")
            return .succeeded
        }
        let lockedDestination = try fixture.directory("locked-output")
        let packed = lockedDestination.appendingPathComponent("output.zip")
        model.exportStash(to: lockedDestination)
        model.packStash(to: packed)
        expect(model.queuedCount == 2, "导出和打包都等待占位任务")
        model.lockCurrent()
        gate.release()
        expect(waitUntil(15) { model.job == nil && model.queuedCount == 0 }, "锁定后两个暂存任务都收尾")
        expect(try fixture.fm.contentsOfDirectory(atPath: lockedDestination.path).isEmpty
               && model.stash.count == 1 && model.errorMessage?.contains("已锁定") == true,
               "锁定后排队的导出和打包不复用旧密码")
    }
}

@MainActor
private func testCompatibleZipInstallAdmission() {
    installFlowScenario("兼容名称 ZIP 安装准入") { fixture, model in
        let archive = fixtures.appendingPathComponent("indexed-app.zip")
        let listing = try ArchiveService.listWithEngine(archive, password: nil)
        guard let candidate = AppInstaller.inspectZipEntries(listing.entries) else {
            return expect(false, "合成 ZIP 的目录结构符合单应用候选")
        }
        expect(listing.engine == .indexedZIP && candidate.name == "示例应用.app",
               "应用 ZIP 夹具仅中央目录的名称触发兼容路径")
        guard openInstallArchive(archive, in: model) else { return }
        expect(model.installation == nil && model.canBrowseArchive, "兼容名称 ZIP 保持浏览且不显示安装横幅")
        let target = try fixture.directory("applications")
        do {
            _ = try AppInstaller.installAppFromZip(archive: archive, candidate: candidate,
                                                    options: fixture.option(target))
            expect(false, "安装器应拒绝兼容名称 ZIP")
        } catch InstallError.incompatibleZipNames {
            expect(try fixture.fm.contentsOfDirectory(atPath: target.path).isEmpty,
                   "安装器在提取与发布前拒绝兼容名称 ZIP")
        }
    }
}
