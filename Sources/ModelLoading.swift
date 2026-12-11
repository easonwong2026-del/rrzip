// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import AppKit
import Foundation

extension ArchiveModel {
    // MARK: - 打开

    func open(url: URL) {
        if let routeOpen { return routeOpen([url], self) }
        openInSession(url)
    }

    func openInSession(_ url: URL) {
        guard !windowClosed else { return }
        // 统一走格式识别：后缀说不清时读魔数，改过名 / 没后缀的包也能打开。
        // 这里不能再按后缀前置拦截，否则拖入、⌘O、访达打开三条路径都和 README 的承诺不一致。
        switch OpenGate.decide(url) {
        case .open:
            loadFrame(url: url, resetTrail: true)
        case .unrecognized:
            errorMessage = "无法识别这个文件：\(url.lastPathComponent)\n后缀不认识，内容也不像已知的压缩包。"
        case .unsupported(let detection):
            errorMessage = "\(detection.displayName) 目前只能识别，打不开（本机引擎不支持）。"
        }
    }

    func openWithPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "选择要打开的压缩包"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        if let routeOpen {
            routeOpen(urls, self)
        } else if urls.count > 1 {
            batchRequest = BatchRequest(urls: urls, mode: .extract)
        } else if let url = urls.first {
            open(url: url)
        }
    }

    /// 菜单里的「批量处理…」
    func pickBatch() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "选择要批量处理的压缩包"
        panel.prompt = "下一步"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        batchRequest = BatchRequest(urls: panel.urls, mode: .extract)
    }

    /// 校验当前打开的包
    func verifyCurrent() {
        guard hasArchiveContents, let frame = current else { return }
        let password = passwords[frame.archive.path]
        let name = frame.archive.lastPathComponent
        submitJob(title: "正在校验", detail: name) { [weak self] jobID in
            guard let self else { return .cancelled }
            self.status = "正在校验 \(name)…"
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ContainerOperations.verify(frame.archive, password: password, jobID: jobID)
                }.value
                try TaskRegistry.checkCancellation(jobID)
                self.status = "校验通过 · \(name)"
                return .succeeded
            } catch ArchiveError.cancelled {
                self.status = "已取消校验"
                return .cancelled
            } catch {
                self.status = "校验失败"
                return .failed(error.localizedDescription)
            }
        }
    }

    var isOpeningDiskImage: Bool { openingPhase == .detaching || openingPhase == .mounting }
    var openingArchiveMessage: String? {
        switch openingPhase {
        case .detaching: return "正在卸载上一个映像…"
        case .mounting: return "正在挂载磁盘映像…"
        case .waitingPassword: return "等待输入密码…"
        case .reading: return "正在读取归档…"
        case nil: return nil
        }
    }
    var rootArchive: URL? { openingArchive ?? trail.first?.archive }
    var shouldReopenRootArchive: Bool {
        guard openingArchive == nil, let installation = trail.first?.installation else { return false }
        return installation.result != nil && installation.volume?.isAvailable == false
    }
    var canReuseWindow: Bool {
        rootArchive == nil && !isLoading && passwordRequest == nil
            && batchRequest == nil && pendingCreate == nil && errorMessage == nil
    }

    func loadFrame(url: URL, resetTrail: Bool, restorePrefix: String? = nil) {
        guard !windowClosed else {
            if !resetTrail { ScratchUsage.shared.release(url) }
            return
        }
        let parentFrameID = resetTrail ? nil : current?.id
        // 同一映像重开时会先清空 trail 等旧卷卸载，提前记住是否换包。
        let switchedArchive = current?.archive.path != url.path
        loadTask?.cancel()
        installation?.cancelEntriesLoad()
        loadGeneration &+= 1
        let generation = loadGeneration
        let previousMount = trail.compactMap { $0.installation?.volume }
            .first { $0.mounted.source.standardizedFileURL == url.standardizedFileURL }
        let detaching = resetTrail ? previousMount?.detachWhenIdle() : nil
        let detection = FormatDetector.detect(url)
        let phaseAfterDetach: OpeningPhase = detection?.format.id == "dmg" ? .mounting : .reading
        openingArchive = resetTrail ? url : nil
        openingPhase = resetTrail ? (detaching == nil ? phaseAfterDetach : .detaching) : nil
        isLoading = true
        status = "正在读取 \(url.lastPathComponent)…"
        // 先退休旧帧并取消它的读取，再等待同一映像卸载。
        if isOpeningDiskImage {
            trail = []
            selection = []
            searchText = ""
        }
        loadTask = Task {
            defer {
                if loadGeneration == generation {
                    openingArchive = nil
                    openingPhase = nil
                }
            }
            if let detaching {
                await detaching.value
                guard generation == loadGeneration, !Task.isCancelled else { return }
                openingPhase = phaseAfterDetach
            }
            await performLoad(
                url: url,
                detection: detection,
                resetTrail: resetTrail,
                restorePrefix: restorePrefix,
                generation: generation,
                parentFrameID: parentFrameID,
                switchedArchive: switchedArchive
            )
        }
    }

    func returnHome() {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        openingArchive = nil
        openingPhase = nil
        resetHiddenFilesPreference()
        trail = []
        selection = []
        searchText = ""
        isLoading = job != nil
        status = "拖入一个压缩包，或按 ⌘O 打开"
    }

    private func performLoad(
        url: URL,
        detection: FormatDetection?,
        resetTrail: Bool,
        restorePrefix: String? = nil,
        generation: UInt64,
        parentFrameID: UUID?,
        switchedArchive: Bool
    ) async {
        // 嵌套包在 enter() 里挂过占用：从解压完成一直兜到它进 trail。
        // 这里所有出口（成功、读失败、等密码时被取消）都要放掉，否则那份临时
        // 目录永远占着、回收也动不了它。非嵌套包的路径上没有 hold，release 是空操作。
        defer { ScratchUsage.shared.release(url) }
        guard generation == loadGeneration, !Task.isCancelled else { return }

        var passphrase = passwords[url.path]
        // 载荷锁定代次必须与读密码在同一段主 Actor 同步代码里快照：
        // 放到第一个 await 之后就不算数了——await 期间用户可以按下锁定，
        // 那样快照到的是锁定之后的代次，拿它批准提交刚读到的旧密码正好反了。
        let lockGenerationBeforeLoad = payloads.generation(for: url)
        let nativeDMG = detection?.format.id == "dmg"
        testingBeforeListing?()
        // 列表之前的文件版本。列表解出来的条目必须对应「读出它的那个文件」：
        // 只取列表之后的身份，会漏掉「列表 → 取身份」之间被换包的窗口，
        // 结果 Frame 同时持有 A 的条目和 B 的身份，拖出去的就是 B 的字节。
        let versionBeforeListing = await Task.detached {
            PayloadCache.SourceIdentity.capture(url)
        }.value
        var listing: (entries: [ArchiveEntry], engine: ArchiveEngine)?
        var installation: ArchiveInstallFlow?
        var entriesLoaded = true
        var committed = false
        defer {
            if !committed { installation?.retire() }
        }
        let mountDMG = self.mountDMG
        let list = listDMGEntries
        while generation == loadGeneration, !Task.isCancelled {
            do {
                let password = passphrase
                if nativeDMG {
                    let task = Task.detached(priority: .userInitiated) {
                        let mounted = try mountDMG(url, password)
                        do {
                            if Task.isCancelled { throw ArchiveError.cancelled }
                            // 多分区映像的首卷可能只是额外数据；选中带安装内容的卷后，
                            // 卡片、列表和后续复制都使用同一个 mountPoint。
                            let (volume, plan) = AppInstaller.inspectMountedDMG(in: mounted)
                            let entries = plan == .plainFiles ? try await list(volume.mountPoint) : []
                            return (volume, entries, plan)
                        } catch {
                            DMGSession.detach(mounted)
                            throw error
                        }
                    }
                    let (mounted, entries, plan) = try await withTaskCancellationHandler {
                        try await task.value
                    } onCancel: {
                        task.cancel()
                    }
                    installation = ArchiveInstallFlow(source: url, content: .dmg(DMGVolume(mounted), plan))
                    listing = (entries, .libarchive)
                    entriesLoaded = plan == .plainFiles
                } else {
                    listing = try await Task.detached(priority: .userInitiated) {
                        try ArchiveService.listWithEngine(url, password: password)
                    }.value
                }
                break
            } catch ArchiveError.needsPassword {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                if openingArchive != nil { openingPhase = .waitingPassword }
                let typed = await askPassword(for: url, wrong: passphrase != nil)
                guard generation == loadGeneration, !Task.isCancelled else { return }
                guard let typed else { return finishLocked() }
                if openingArchive != nil { openingPhase = nativeDMG ? .mounting : .reading }
                passphrase = typed
            } catch DMGError.hasLicenseAgreement {
                listing = ([], .libarchive)
                installation = ArchiveInstallFlow(source: url, content: .license)
                break
            } catch {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                isLoading = false
                status = "读取失败"
                errorMessage = error.localizedDescription
                return
            }
        }

        // 若加载期间已切换到另一个归档，静默丢弃过期结果，防止 ABA 覆写新状态
        guard generation == loadGeneration, !Task.isCancelled else { return }

        guard let (entries, engine) = listing else {
            isLoading = false
            status = "读取失败"
            return
        }

        // 列表产生时的文件身份在这里一次取全（设备号 / inode / 大小 / mtime /
        // ctime / 采样指纹）：它就是拖拽来源的「期望版本」。列表解出来之后
        // 同路径换包或原地覆盖，靠它对得出来；顺便把大小与修改时间带给详情栏
        testingAfterListing?()
        let identity = await Task.detached {
            PayloadCache.SourceIdentity.capture(url)
        }.value
        guard generation == loadGeneration, !Task.isCancelled else { return }
        if !resetTrail, current?.id != parentFrameID {
            isLoading = job != nil
            return
        }
        // 列表前后必须是同一个文件版本，否则这份列表讲的是 A、文件已经是 B：
        // 继续打开会让「A 的条目 + B 的身份」同时挂在同一个 Frame 上。
        switch (versionBeforeListing, identity) {
        case let (before?, after?) where installation?.volume != nil && before.sameImageAfterMount(as: after):
            break
        case let (before?, after?) where before != after:
            isLoading = false
            status = "读取失败"
            errorMessage = "归档在读取期间被修改，请重新打开"
            return
        case (nil, nil):
            break   // 连身份都取不到：允许浏览，但拖拽会因缺少期望版本而被拒
        case (.some, .none), (.none, .some):
            isLoading = false
            status = "读取失败"
            errorMessage = "归档在读取期间被修改，请重新打开"
            return
        default:
            break
        }
        // 密码与解锁状态只在两个条件同时成立时提交：列表仍是这个文件版本，
        // 且这次加载期间没有被锁定（代次未变）。否则那份密码已经过期，
        // 写回去等于让一次锁定失效——旧 provider 又能解出明文。
        if nativeDMG, payloads.generation(for: url) != lockGenerationBeforeLoad {
            return finishLocked()
        }
        if let passphrase, payloads.generation(for: url) == lockGenerationBeforeLoad {
            passwords[url.path] = passphrase
            stashStore.remember(passphrase, for: url)
            unlocked.insert(url.path)
            // 重新拿到密钥，之前因锁定被作废的请求可以再解压了
            payloads.unlock(url)
        }
        if engine != .indexedZIP, detection?.format.id == "zip", detection?.split == nil,
           url.pathExtension.lowercased() == "zip",
           let candidate = AppInstaller.inspectZipEntries(entries) {
            installation = ArchiveInstallFlow(source: url, content: .zip(candidate))
        }
        let frame = Frame(
            archive: url, entries: entries, engine: engine, detection: detection,
            isNested: !resetTrail,
            archiveSize: identity?.size,
            archiveModified: identity?.modified,
            expectedIdentity: identity,
            installation: installation,
            entriesLoaded: entriesLoaded
        )
        // 换包就是换浏览上下文：旧关键词留在输入框里，新包会被旧条件筛成
        // 「没有匹配的文件」，看起来像空包。打开另一个包、进嵌套包都按这个语义走。
        if resetTrail || switchedArchive { searchText = "" }
        if switchedArchive { resetHiddenFilesPreference() }
        if resetTrail {
            trail = [frame]
            recordRecent(url)
        } else {
            trail.append(frame)
        }
        committed = true
        selection = []
        isLoading = false
        if installation?.showsCard == true {
            if case .license? = installation?.content {
                status = "需要阅读许可协议 · \(url.lastPathComponent)"
            } else {
                status = "已就绪 · \(url.lastPathComponent)"
            }
        } else {
            if let prefix = restorePrefix, !prefix.isEmpty {
                jump(to: prefix)          // 编辑后回到原来那一层
            }
            status = "\(visibleEntries.count) 个项目 · \(url.lastPathComponent)"
        }
        installation?.calculateAppSizes(using: dmgDirectorySize)
        // 加载期间被锁定过：继续显示锁定态，别用条目数把提示盖掉
        if payloads.isLocked(url) {
            status = "已锁定 · \(entries.count) 个项目"
        }

        // 这次打开如果是访达右键「解压」撞上加密包转过来的，解锁完就接着解
        if resetTrail, hasArchiveContents {
            resumePendingExtractionIfNeeded(for: url)
        }
    }

    /// 访达那边点的「解压到此处 / 解压到包名」因为要密码没做完。
    /// 把包交过来只是手段，真正要做的事记在 PendingExtraction 里，这里收尾。
    private func resumePendingExtractionIfNeeded(for url: URL) {
        guard let pending = PendingExtraction.read(from: pendingExtractionURL),
              pending.archives.contains(url.path) else { return }
        let remaining = pending.archives.filter { $0 != url.path }
        if remaining.isEmpty {
            PendingExtraction.clear(pendingExtractionURL)
        } else {
            PendingExtraction.write(archives: remaining.map { URL(fileURLWithPath: $0) },
                                    mode: pending.mode, to: pendingExtractionURL)
        }

        // 太久以前的记录不动手：用户可能只是顺手打开了同名的另一个包
        guard Date().timeIntervalSince(pending.createdAt) < PendingExtraction.validInterval,
              let frame = current, frame.archive.path == url.path else { return }

        let destination: URL
        switch pending.mode {
        case .here:
            destination = url.deletingLastPathComponent()
        case .newFolder:
            let parent = url.deletingLastPathComponent()
            let base = url.deletingPathExtension().lastPathComponent
            destination = Self.uniqueDirectory(
                parent.appendingPathComponent(base.isEmpty ? "归档" : base, isDirectory: true))
        }
        status = "解压到 \(destination.lastPathComponent)…"
        extract(entries: [], from: frame, to: destination)
    }

    private func finishLocked() {
        isLoading = false
        status = "已加密，未解锁"
    }

    // MARK: - 密码询问

    /// 悬起一个密码询问。采用 FIFO 队列串行展示，避免后台解压与前台打开
    /// 同时触发密码弹窗时互相覆盖 continuation 导致崩溃或队列死锁。
    func askPassword(for archive: URL, wrong: Bool) async -> String? {
        let request = PasswordRequest(archive: archive, isRetry: wrong)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: nil) }
                let item = PendingPasswordPrompt(request: request, continuation: continuation)
                if activePasswordPrompt == nil && passwordRequest == nil {
                    activePasswordPrompt = item
                    passwordRequest = request
                } else {
                    passwordPromptQueue.append(item)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in self?.cancelPasswordPrompt(request.id) }
        }
    }

    private func cancelPasswordPrompt(_ id: UUID) {
        if activePasswordPrompt?.request.id == id {
            submitPassword(nil, requestID: id)
        } else if let index = passwordPromptQueue.firstIndex(where: { $0.request.id == id }) {
            passwordPromptQueue.remove(at: index).continuation.resume(returning: nil)
        }
    }

    /// 弹窗回调；nil 表示取消。恢复当前队头后自动弹出下一条排队请求。
    func submitPassword(_ value: String?, requestID: UUID? = nil) {
        if let requestID, requestID != activePasswordPrompt?.request.id { return }
        guard passwordRequest != nil || activePasswordPrompt != nil else { return }
        let currentPrompt = activePasswordPrompt
        activePasswordPrompt = nil
        passwordRequest = nil
        currentPrompt?.continuation.resume(returning: value)

        if !passwordPromptQueue.isEmpty {
            let next = passwordPromptQueue.removeFirst()
            activePasswordPrompt = next
            passwordRequest = next.request
        }
        notifyWorkDrainedIfNeeded()
    }

    /// 退出取消时一次性放行所有挂起的密码询问（含当前弹窗与排队项）
    func cancelAllPasswordPrompts() {
        let active = activePasswordPrompt
        let queued = passwordPromptQueue
        activePasswordPrompt = nil
        passwordPromptQueue.removeAll()
        passwordRequest = nil
        active?.continuation.resume(returning: nil)
        for item in queued {
            item.continuation.resume(returning: nil)
        }
    }

    // MARK: - 嵌套浏览

    var canGoBack: Bool { trail.count > 1 }

    func enter(_ entry: ArchiveEntry) {
        guard entry.isArchive, hasArchiveContents, let origin = current?.id else { return }
        let generation = loadGeneration
        isLoading = true
        status = "正在展开 \(entry.name)…"

        Task {
            guard let extracted = await extractNested(entry) else {
                guard generation == loadGeneration, !windowClosed else { return }
                isLoading = false
                status = "展开失败"
                return
            }
            guard generation == loadGeneration, !windowClosed, current?.id == origin else {
                ScratchUsage.shared.release(extracted)
                if generation == loadGeneration, !windowClosed { isLoading = job != nil }
                return
            }
            isLoading = false
            loadFrame(url: extracted, resetTrail: false)
        }
    }

    /// 把内层包解到临时目录，并且**带着占用**返回它的路径。
    ///
    /// 占用必须从「解压写完」一直挂到 `performLoad` 结束——那之前的内层包
    /// 既不在 `active` 里（写入已结束），也不在 `trail` 里（还没进浏览状态），
    /// 中间任何一次自动回收都能把它删掉。释放点在 `performLoad` 的 defer，
    /// 成功、读失败、等密码时取消都会走到。失败路径不留下任何登记。
    func extractNested(_ entry: ArchiveEntry) async -> URL? {
        guard entry.isArchive, let frame = current else { return nil }
        let archive = frame.archive
        let passphrase = passwords[archive.path]
        let engine = frame.engine
        let path = entry.path
        let volume = frame.installation?.volume
        guard volume?.beginReading() != false else { return nil }
        defer { volume?.endReading() }
        let mounted = volume?.mounted
        let dir = payloads.scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        ScratchUsage.shared.beginWork(on: dir.path)
        defer { ScratchUsage.shared.endWork(on: dir.path) }

        do {
            return try await Task.detached { () -> URL in
                let inside = dir.appendingPathComponent(path)
                if let mounted {
                    let source = try DMGSession.entryURL(path, in: mounted)
                    try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: source, to: inside)
                } else {
                    try ArchiveService.extract(archive, entries: [path], to: dir, password: passphrase,
                                               preferredEngine: engine, allowEngineFallback: false,
                                               validateZIPSource: { frame.expectedIdentity?.matches($0) == true })
                }
                guard FileManager.default.fileExists(atPath: inside.path) else {
                    throw ArchiveError.tool("未能展开 \(path)")
                }
                // 交给主线程之后，这个文件还要等异步列表才进 trail：先占住
                ScratchUsage.shared.hold(inside)
                return inside
            }.value
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// 返回上一级（⌘[ / ⌘↑）
    func goBack() {
        guard trail.count > 1 else { return }
        trail.removeLast()
        selection = []
    }

    func popTo(_ index: Int) {
        guard index >= 0, index < trail.count else { return }
        trail = Array(trail.prefix(index + 1))
        selection = []
    }
}
