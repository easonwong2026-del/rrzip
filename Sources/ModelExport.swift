// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import AppKit
import Foundation

extension ArchiveModel {
    // MARK: - 解压

    /// 设置里的固定目录。`problem` 非空表示用户设过、但现在用不了，
    /// 要明确告诉他而不是静默弹面板——他不知道自己的设置为什么没生效。
    private var fixedExtractDestination: (url: URL?, problem: String?) {
        let raw = UserDefaults.standard.string(forKey: ExtractDestinationSetting.defaultsKey) ?? ""
        let resolution = ExtractDestinationSetting.resolve(raw)
        return (resolution.url, resolution.problem)
    }

    func extractAll() {
        guard hasArchiveContents, let frame = current else { return }
        guard let destination = resolveDestination(message: "选择解压目标文件夹") else { return }
        extract(entries: [], from: frame, to: destination)
    }

    /// 固定目录优先；没设或失效才弹面板。返回 nil = 用户取消，调用方直接返回。
    private func resolveDestination(message: String) -> URL? {
        let fixed = fixedExtractDestination
        if let problem = fixed.problem { notice = problem }
        if let url = fixed.url { return url }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "解压到此处"
        panel.message = message
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
    }

    func extractSelection() {
        guard hasArchiveContents, let frame = current else { return }
        let chosen = selectionOrder.filter { selection.contains($0.id) }
        guard !chosen.isEmpty else { return }
        guard let destination = resolveDestination(message: "解压选中的 \(chosen.count) 个项目") else {
            return
        }
        extract(entries: chosen.map(\.path), from: frame, to: destination)
    }

    func extract(entries paths: [String], from frame: Frame, to destination: URL) {
        submitJob(title: "正在解压", detail: frame.archive.lastPathComponent) { [weak self] jobID in
            guard let self else { return .cancelled }
            let volume = frame.installation?.volume
            guard volume?.beginReading() != false else { return .cancelled }
            defer { volume?.endReading() }
            let mounted = volume?.mounted
            self.status = "正在解压…"
            var passphrase = self.passwords[frame.archive.path]
            // 用户新输入、但还没被引擎验证过的密码。只有解压真的成功才算验证通过，
            // 那时才解除锁定并记住它：否则输错一次密码就能把锁重新打开。
            var unverified: String?

            for attempt in 0..<2 {
                do {
                    let currentPassphrase = passphrase
                    let onProgress: @Sendable (Double) -> Void = { [weak self] value in
                        self?.reportProgress(value, for: jobID)
                    }
                    try await Task.detached {
                        if let mounted {
                            let entries = frame.entriesLoaded ? frame.entries
                                : try DMGSession.listEntries(in: mounted.mountPoint, jobID: jobID)
                            try TaskRegistry.checkCancellation(jobID)
                            try DMGSession.copyEntries(entries, selecting: paths, in: mounted,
                                                       to: destination, jobID: jobID, progress: onProgress)
                        } else {
                            try ArchiveService.extract(frame.archive, entries: paths, to: destination,
                                                       password: currentPassphrase, jobID: jobID,
                                                       preferredEngine: frame.engine, onProgress: onProgress)
                        }
                    }.value
                    if let unverified {
                        self.passwords[frame.archive.path] = unverified
                        self.payloads.unlock(frame.archive)
                    }
                    self.status = "已解压到 \(destination.lastPathComponent)"
                    // 设置里可以关掉「解压后在访达中显示」
                    if UserDefaults.standard.object(forKey: "rrzip.revealAfterExtract") as? Bool ?? true {
                        FinderReveal.reveal(destination)
                    }
                    return .succeeded
                } catch ArchiveError.cancelled {
                    // 用户主动取消不是失败，不弹错误框。
                    // 解压没法像压缩那样回滚：已写出的文件留在目标目录里，
                    // 与其假装干净，不如直接说清楚。
                    self.status = "已取消，目标目录可能留有部分文件"
                    return .cancelled
                } catch ArchiveError.needsPassword {
                    guard attempt == 0,
                          let typed = await self.askPassword(for: frame.archive,
                                                            wrong: passphrase != nil) else {
                        self.errorMessage = "密码错误或已取消"
                        self.status = "解压失败"
                        return .failed("密码错误或已取消")
                    }
                    passphrase = typed
                    unverified = typed
                } catch let ArchiveError.tool(message) where Tar.looksEncrypted(message) {
                    guard attempt == 0,
                          let typed = await self.askPassword(for: frame.archive,
                                                            wrong: passphrase != nil) else {
                        self.errorMessage = "密码错误或已取消"
                        self.status = "解压失败"
                        return .failed("密码错误或已取消")
                    }
                    passphrase = typed
                    unverified = typed
                } catch {
                    self.errorMessage = error.localizedDescription
                    self.status = "解压失败"
                    return .failed(error.localizedDescription)
                }
            }
            return .failed("解压失败")
        }
    }

    // MARK: - 拖出到访达的载荷来源

    /// 一次拖拽的固定来源：创建 `NSItemProvider` 时就把帧、当时可用的密码、
    /// 锁定代次和磁盘文件身份一起绑死。
    ///
    /// 访达要文件是「以后」的事——那会儿窗口里可能已经开了另一个归档、
    /// 同一路径上的文件被换成了另一个包、或者加密归档被锁定过又解锁。
    /// 按当前归档导出会把同名文件换成别的包里的内容，沿用锁前的密码
    /// 就是明文泄漏，所以来源只能绑，不能事后再查。
    struct PayloadSource {
        let frame: Frame
        let password: String?
        /// 创建时的锁定代次：之后锁定过（哪怕又解锁）就不能再用了
        let lockGeneration: UInt64
        /// 期望版本 = **产生列表那一帧**的文件身份（打开时记录），不是创建
        /// provider 时重新 stat 出来的磁盘状态。窗口还显示 A 的列表而同路径
        /// 已经换成 B 时，重新 stat 会把 B 的身份发给 A 的请求，交付的就是
        /// B 的字节；期望版本钉在帧上，交付前对不上就 `.sourceChanged`，
        /// 提示用户重新打开归档。取不到就说明连「还是同一个文件」都没法证明。
        let identity: PayloadCache.SourceIdentity?
    }

    /// 取当前的来源帧、密码、锁定代次与期望版本，给拖拽创建载荷用。
    /// 没有打开的归档返回 nil。
    func makePayloadSource() -> PayloadSource? {
        guard let frame = current else { return nil }
        return PayloadSource(
            frame: frame,
            password: passwords[frame.archive.path],
            lockGeneration: payloads.generation(for: frame.archive),
            // 期望版本取帧上打开时记录的那份：列表是谁解出来的，交付就只能
            // 是谁。在这里重新 stat 的话，「旧列表 + 新文件」会拼出一个身份
            // 合法的来源，换包后的字节就名正言顺地交出去了
            identity: frame.expectedIdentity
        )
    }

    /// 按固定来源导出：切包、同路径换包、锁过又解锁都会明确失败。
    func payloadURL(for entry: ArchiveEntry, source: PayloadSource,
                    completion: @escaping (URL?, PayloadCache.Failure?) -> Void) {
        guard !windowClosed else { return completion(nil, .closed) }
        if let volume = source.frame.installation?.volume {
            if let failure = validatePayloadSource(source) { return completion(nil, failure) }
            let url = mountedPayload(for: entry, in: volume)
            return completion(url, url == nil ? .extractionFailed : nil)
        }
        guard let identity = source.identity else {
            // 身份都取不到的来源没法证明还是同一个文件，不能交付任何字节
            return completion(nil, .sourceChanged)
        }
        payloads.url(for: entry, in: source.frame, password: source.password,
                     identity: identity, lockGeneration: source.lockGeneration,
                     retaining: { self.retainedArchives(plus: source.frame.archive) },
                     completion: completion)
    }

    /// 文件承诺兑现用的版本：与上面同一套校验，但拿到的副本**已经被持有**，
    /// 由调用方在用完后 `ScratchUsage.shared.release`。
    ///
    /// 交接期先兜住：回调返回后解压目录的登记就撤了，而等待者要等到下一轮
    /// MainActor 才继续跑；承诺兑现随后还要把这个副本拷进访达的目录，中间不能
    /// 被清理缓存 / 淘汰 / 锁定退休删掉。
    func heldPayloadURL(for entry: ArchiveEntry, source: PayloadSource) async -> (url: URL?, failure: PayloadCache.Failure?) {
        let volume = source.frame.installation?.volume
        guard volume?.beginReading() != false else { return (nil, .sourceChanged) }
        if let volume, entry.isDirectory {
            do {
                let frame = source.frame
                if frame.entriesLoaded {
                    try DMGSession.validateDirectoryExport(entry.path, entries: frame.entries, in: volume.mounted)
                } else {
                    try await volume.readInBackground { mounted in
                        let entries = try DMGSession.listEntries(in: mounted.mountPoint)
                        try DMGSession.validateDirectoryExport(entry.path, entries: entries, in: mounted)
                    }
                }
            } catch {
                volume.endReading()
                return (nil, .extractionFailed)
            }
        }
        let result: (URL?, PayloadCache.Failure?) = await withCheckedContinuation { continuation in
            payloadURL(for: entry, source: source) { url, failure in
                if volume == nil, let url { ScratchUsage.shared.hold(url) }
                continuation.resume(returning: (url, failure))
            }
        }
        if result.0 == nil { volume?.endReading() }
        return result
    }

    func releaseHeldPayload(_ url: URL, source: PayloadSource) {
        if let volume = source.frame.installation?.volume {
            volume.endReading()
        } else {
            ScratchUsage.shared.release(url)
        }
    }

    /// 来源此刻是否仍然有效：身份、锁定代次、窗口状态再核一遍。
    /// 承诺把文件拷进访达之后用得上——拷贝期间被锁定就得撤回。
    func validatePayloadSource(_ source: PayloadSource) -> PayloadCache.Failure? {
        guard !windowClosed else { return .closed }
        if source.frame.installation?.volume?.isAvailable == false { return .sourceChanged }
        guard let identity = source.identity else { return .sourceChanged }
        return payloads.validate(archive: source.frame.archive.path,
                                 generation: source.lockGeneration,
                                 identity: identity, file: source.frame.archive)
    }

    /// 拖出失败必须在应用内说一声：访达那边只会静默失败，
    /// 用户看到的就是「拖了一半什么都没出来」。
    func noteExportFailure(_ failure: PayloadCache.Failure, entry: ArchiveEntry) {
        switch failure {
        case .locked:
            status = "已锁定 · 未导出 \(entry.name)"
            notice = "「\(entry.name)」所在的加密存档已锁定，重新输入密码后再拖出"
        case .lockChanged:
            status = "已锁定过 · 未导出 \(entry.name)"
            notice = "「\(entry.name)」所在的加密存档在拖出期间被锁定过，请从列表里重新拖出"
        case .sourceChanged:
            status = "来源已更换 · 未导出 \(entry.name)"
            notice = "「\(entry.name)」所在的压缩包已被替换或移动，请重新打开该压缩包后再拖出"
        case .closed:
            status = "窗口已关闭 · 未导出 \(entry.name)"
        case .extractionFailed:
            status = "导出失败 · \(entry.name)"
            notice = "「\(entry.name)」解压失败，未能拖出"
        case .timedOut:
            status = "解压超时 · \(entry.name)"
            notice = "「\(entry.name)」解压超时，子进程已终止，请稍后重试"
        }
    }

    /// 双击 / 回车打开普通文件：先按需解到临时目录，再交给系统默认程序
    func openEntry(_ entry: ArchiveEntry) {
        let fromDMG = current?.installation?.volume != nil
        payloadURL(for: entry) { url in
            guard let url else { return }
            NSWorkspace.shared.open(url)
            // 打开的是按需解出的临时副本，编辑不会写回包里，必须在状态栏说清楚
            self.status = fromDMG ? "已从只读镜像打开 \(entry.name)" :
                "已打开 \(entry.name)：临时副本，修改不会写回压缩包"
        }
    }

    /// 预览/缩略图/另存为用的临时副本。
    func payloadURL(for entry: ArchiveEntry) async -> URL? {
        guard hasArchiveContents, let frame = current else { return nil }
        if let volume = frame.installation?.volume { return mountedPayload(for: entry, in: volume) }
        return await payloads.url(for: entry, in: frame, password: passwords[frame.archive.path],
                                  retaining: { self.retainedArchives() })
    }

    func payloadURL(for entry: ArchiveEntry, completion: @escaping (URL?) -> Void) {
        guard hasArchiveContents, let frame = current else { return completion(nil) }
        if let volume = frame.installation?.volume { return completion(mountedPayload(for: entry, in: volume)) }
        payloads.url(for: entry, in: frame, password: passwords[frame.archive.path],
                     retaining: { self.retainedArchives() }) { url, _ in
            completion(url)
        }
    }

    private func mountedPayload(for entry: ArchiveEntry, in volume: DMGVolume) -> URL? {
        guard volume.isAvailable, !payloads.isLocked(volume.mounted.source),
              let url = try? DMGSession.entryURL(entry.path, in: volume.mounted),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
              entry.isDirectory ? values.isDirectory == true : values.isRegularFile == true else { return nil }
        return url
    }

    /// 回收临时副本时不能删的东西：当前目录栈上的包，加上这次拖拽的来源包
    /// （拖拽请求可能在用户切包之后才到，来源包的内层副本不能被回收）
    private func retainedArchives(plus extra: URL? = nil) -> [URL] {
        var urls = trail.map(\.archive)
        if let extra, !urls.contains(extra) { urls.append(extra) }
        return urls
    }

    func discardPayload(_ url: URL) { payloads.discardPayload(url) }
    var cachedPayloadCount: Int { payloads.cachedPayloadCount }
    /// 正在解压的载荷数（测试与诊断用）
    var extractingPayloadCount: Int { payloads.extractingPayloadCount }
    /// 归属表里的副本目录数（测试与诊断用）
    var ownedPayloadDirectoryCount: Int { payloads.ownedDirectoryCount }
    /// 缓存目录下真实存在的副本目录数（测试与诊断用）
    var payloadDirectoryCountOnDisk: Int { payloads.directoryCountOnDisk }
    /// 这个归档的载荷是不是因为锁定被拦住了（测试与诊断用）
    func isPayloadLocked(_ archive: URL) -> Bool { payloads.isLocked(archive) }

    func revealInFinder() {
        guard let frame = current else { return }
        FinderReveal.reveal(frame.archive)
    }

    var isEncrypted: Bool { current.map { unlocked.contains($0.archive.path) } ?? false }

    func lockCurrent() {
        guard let frame = current else { return }
        passwords[frame.archive.path] = nil
        stashStore.forgetPassword(for: frame.archive)
        unlocked.remove(frame.archive.path)
        // 密钥清掉了，锁定前解出的明文副本与正在飞的拖拽/预览请求都得作废：
        // 不失效的话，缓存命中和解压途中的请求会把明文继续交出去
        payloads.lock(frame.archive)
        if let installation = frame.installation, installation.volume != nil {
            if let index = trail.lastIndex(where: { $0.installation !== installation }) {
                popTo(index)
            } else {
                returnHome()
            }
            status = "已锁定，重新打开磁盘映像可解锁"
            return
        }
        // 只清密码、保留已加载的条目列表，避免立刻又弹出密码框
        status = "已锁定 · \(frame.entries.count) 个项目"
    }

    func cacheSizeOnDisk() -> Int64 { payloads.sizeOnDisk() }

    @discardableResult
    func clearCaches() -> CacheCleanupReport {
        let report = payloads.clear(busy: job != nil || !jobQueue.isEmpty)
        if !report.blocked {
            ThumbnailStore.shared.clear()
            status = report.text
        }
        return report
    }
}
