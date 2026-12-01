// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

enum CreateFormat: String, CaseIterable, Identifiable {
    case zip, sevenZip, tar, tgz
    var id: String { rawValue }

    var title: String {
        switch self {
        case .zip: return "ZIP"
        case .sevenZip: return "7Z（压缩率更高）"
        case .tar: return "TAR（不压缩）"
        case .tgz: return "TAR.GZ"
        }
    }

    var ext: String {
        switch self {
        case .zip: return "zip"
        case .sevenZip: return "7z"
        case .tar: return "tar"
        case .tgz: return "tgz"
        }
    }

    var usesSevenZip: Bool { self == .sevenZip }

    var contentType: UTType? { UTType(filenameExtension: ext) }

    func normalizedOutput(_ picked: URL) -> URL {
        guard picked.pathExtension.lowercased() != ext else { return picked }
        return picked.appendingPathExtension(ext)
    }

    static func needsOverwriteConfirmation(picked: URL, output: URL,
                                           hasVolumes: Bool, outputExists: Bool) -> Bool {
        !hasVolumes && output != picked && outputExists
    }
}

/// 压缩级别。7zz 的 -mx 取值，数字越大越慢越小
enum CompressLevel: String, CaseIterable, Identifiable {
    case store, fast, normal, max
    var id: String { rawValue }

    var title: String {
        switch self {
        case .store: return "存储（不压缩）"
        case .fast: return "快速"
        case .normal: return "标准（推荐）"
        case .max: return "极限"
        }
    }

    var argument: Int {
        switch self {
        case .store: return 0
        case .fast: return 1
        case .normal: return 5
        case .max: return 9
        }
    }
}

enum CreateVolume: String, CaseIterable, Identifiable {
    case none, m100, m700, g1, g4
    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "不分卷"
        case .m100: return "每卷 100 MB"
        case .m700: return "每卷 700 MB"
        case .g1: return "每卷 1 GB"
        case .g4: return "每卷 4 GB"
        }
    }

    var argument: String? {
        switch self {
        case .none: return nil
        case .m100: return "100m"
        case .m700: return "700m"
        case .g1: return "1g"
        case .g4: return "4g"
        }
    }
}

/// 选完文件、等 sheet 确认参数的那一批
struct PendingCreate: Identifiable {
    let id = UUID()
    let items: [URL]
}

struct CreateOptions {
    var format: CreateFormat = .zip
    var password: String = ""
    var volume: CreateVolume = .none
    var level: CompressLevel = .normal
}

enum ArchiveWriter {
    // MARK: - 创建

    enum Publication {
        case replace, exclusive, unique
    }

    /// 先在同目录写隐藏临时文件，全部成功后才提交并返回实际路径。
    @discardableResult
    nonisolated static func writeArchive(
        at output: URL,
        from items: [URL],
        format: CreateFormat,
        password: String,
        volume: String?,
        level: Int = 5,
        jobID: UUID? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        gzipLevel: Int? = nil,
        publication: Publication = .replace
    ) throws -> URL {
        if publication == .unique { try Task.checkCancellation() }
        let fm = FileManager.default
        let folder = output.deletingLastPathComponent()
        let base = output.deletingPathExtension().lastPathComponent
        let staged = folder
            .appendingPathComponent(".\(base)-\(UUID().uuidString.prefix(8))")
            .appendingPathExtension(output.pathExtension)

        func cleanupStaged() {
            try? fm.removeItem(at: staged)
            if let siblings = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                for sibling in siblings where sibling.lastPathComponent.hasPrefix(staged.lastPathComponent + ".") {
                    try? fm.removeItem(at: sibling)
                }
            }
        }

        // 「必须 7zz」和「优先 7zz」要分开：
        // 7z / 加密 / 分卷 没有 7zz 就做不了，必须报错；
        // ZIP 只是想要 -mx —— bsdtar 的 zip 写入只 store，四档级别等于摆设
        // （选「极限」和「存储」压出来一样大），所以 ZIP 也走 7zz，
        // 但没 7zz 时还能退回 ditto，不该直接失败。
        let requiresSevenZip = format.usesSevenZip || !password.isEmpty || volume != nil
        let prefersSevenZip = format == .zip && SevenZip.isAvailable

        do {
            if requiresSevenZip {
                guard SevenZip.isAvailable else { throw ArchiveError.engineUnavailable }
                try SevenZip.create(
                    at: staged, from: items,
                    format: format == .sevenZip ? "7z" : format.ext,
                    password: password.isEmpty ? nil : password,
                    volume: volume,
                    level: level,
                    jobID: jobID,
                    onProgress: onProgress
                )
            } else if prefersSevenZip {
                try SevenZip.create(
                    at: staged, from: items,
                    format: format.ext,
                    password: nil,
                    volume: nil,
                    level: level,
                    jobID: jobID,
                    onProgress: onProgress
                )
            } else if format == .zip {
                // 没有 7zz 时：单源还能用 ditto 撑住（deflate，但选不了级别）；
                // 多源只剩 bsdtar 的 store，四档级别彻底失效。
                // 与其静默给一个「压了等于没压」的包，不如明说引擎缺失。
                guard items.count == 1 else { throw ArchiveError.engineUnavailable }
                try Tar.createZip(at: staged, from: items[0], jobID: jobID)
            } else {
                // TAR / TGZ 走 bsdtar。它也支持取消：
                // 不传 jobID 的话，这两个格式的任务按「取消」不会有任何反应。
                try Tar.create(at: staged, from: items, format: format.ext, gzipLevel: gzipLevel, jobID: jobID)
            }
            // 压完了但取消信号刚好赶到：这时候交出产物等于没取消。
            // 拿掉这一行，用户点了取消却仍然得到一个包（旧的同名包还会被替换）。
            if let jobID, TaskRegistry.wasCancelled(jobID) { throw ArchiveError.cancelled }
            // 从这里开始是不可中断的收尾：要么整组换上去，要么按
            // commitStaged 里的备份 / 回滚收场。分卷是多文件，中途被打断
            // 就会两头空，所以这一段刻意不再看取消信号。
            switch publication {
            case .replace:
                try commitStaged(staged, to: output, hasVolumes: volume != nil)
            case .exclusive:
                guard renamex_np(staged.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            case .unique:
                try Task.checkCancellation()
                return try FinderJobRunner.publish(staged, as: output)
            }
            return output
        } catch {
            cleanupStaged()
            throw error
        }
    }

    /// 把临时产物换成目标名。有分卷时按前缀整组替换。
    nonisolated static func commitStaged(_ staged: URL, to output: URL, hasVolumes: Bool) throws {
        let fm = FileManager.default
        let folder = output.deletingLastPathComponent()

        if hasVolumes {
            // 旧分卷先改名成备份，不能直接删。
            // 分卷是多文件，没有原子替换可用：以前是「先删旧的、再移新的」，
            // 移到一半失败（磁盘满、进程被杀、权限变了）就两头空——
            // 用户原来的包没了，新的也不完整。
            let oldVolumes = volumeFiles(of: output)
            let token = String(UUID().uuidString.prefix(8))
            var backups: [(original: URL, backup: URL)] = []

            for old in oldVolumes {
                let backup = folder.appendingPathComponent(
                    old.lastPathComponent + ".rrzip-old-" + token)
                do {
                    try fm.moveItem(at: old, to: backup)
                    backups.append((old, backup))
                } catch {
                    // 备份都做不成，把已经改名的还回去，原样退出
                    for (original, backup) in backups {
                        try? fm.moveItem(at: backup, to: original)
                    }
                    throw error
                }
            }

            do {
                try moveVolumeFiles(from: staged, to: output)
            } catch {
                // 回滚：清掉刚移进去的新分卷，再把旧分卷改回来
                for new in volumeFiles(of: output) { try? fm.removeItem(at: new) }
                for (original, backup) in backups {
                    try? fm.moveItem(at: backup, to: original)
                }
                throw error
            }

            for (_, backup) in backups { try? fm.removeItem(at: backup) }
        } else if fm.fileExists(atPath: output.path) {
            _ = try fm.replaceItemAt(output, withItemAt: staged)
        } else {
            try fm.moveItem(at: staged, to: output)
        }
    }

    /// 旧分卷：只认 `foo.zip.001` 这种纯数字后缀。
    /// 以前用 `hasPrefix(outName + ".")`，`foo.zip.bak`、`foo.zip.old` 都会被当成分卷删掉。
    nonisolated static func volumeFiles(of output: URL) -> [URL] {
        let fm = FileManager.default
        let folder = output.deletingLastPathComponent()
        let outName = output.lastPathComponent
        guard let siblings = try? fm.contentsOfDirectory(at: folder,
                                                        includingPropertiesForKeys: nil) else {
            return []
        }
        return siblings.filter { url in
            let name = url.lastPathComponent
            guard name.hasPrefix(outName + ".") else { return false }
            let rest = name.dropFirst(outName.count + 1)
            return !rest.isEmpty && rest.allSatisfy(\.isNumber)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 把 `staged.001 / staged.002…` 依次改名成 `output.001 / output.002…`
    nonisolated static func moveVolumeFiles(from staged: URL, to output: URL) throws {
        let fm = FileManager.default
        let folder = output.deletingLastPathComponent()
        let stagedName = staged.lastPathComponent
        let outName = output.lastPathComponent

        let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(stagedName + ".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !files.isEmpty else {
            // 一个分卷都没生成，说明 7zz 那边出了问题；别把旧的删了当成功
            throw ArchiveError.tool("分卷产物缺失：\(stagedName).001")
        }

        for file in files {
            let suffix = file.lastPathComponent.dropFirst(stagedName.count)
            try fm.moveItem(at: file,
                            to: folder.appendingPathComponent(outName + suffix))
        }
    }

}

extension ArchiveModel {
    nonisolated static func writeArchive(
        at output: URL, from items: [URL], format: CreateFormat,
        password: String, volume: String?, level: Int = 5, jobID: UUID? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws {
        try ArchiveWriter.writeArchive(at: output, from: items, format: format, password: password,
                                       volume: volume, level: level, jobID: jobID, onProgress: onProgress)
    }

    nonisolated static func commitStaged(_ staged: URL, to output: URL, hasVolumes: Bool) throws {
        try ArchiveWriter.commitStaged(staged, to: output, hasVolumes: hasVolumes)
    }

    nonisolated static func volumeFiles(of output: URL) -> [URL] {
        ArchiveWriter.volumeFiles(of: output)
    }

    nonisolated static func moveVolumeFiles(from staged: URL, to output: URL) throws {
        try ArchiveWriter.moveVolumeFiles(from: staged, to: output)
    }

    // MARK: - 快速压缩（首页）

    /// 首页拖入：不弹选项，直接在同目录生成 ZIP。重名自动加序号。
    ///
    /// 走的是和「新建压缩包」同一条队列：前台正在解压时不会插队并行，
    /// 取消也只停自己这一条。`completion` 在任务真正有结局后才回调——
    /// 以前是发起压缩后立刻写「已生成 ZIP」，包还没影子就先报成功了。
    func quickCompress(_ urls: [URL], completion: (@MainActor (JobResult, URL) -> Void)? = nil) {
        guard !urls.isEmpty else { return }
        let folder = urls[0].deletingLastPathComponent()
        let base: String
        if urls.count == 1 {
            let name = urls[0].deletingPathExtension().lastPathComponent
            base = name.isEmpty ? "归档" : name
        } else {
            let name = folder.lastPathComponent
            base = name.isEmpty ? "归档" : name
        }
        let target = folder.appendingPathComponent(base).appendingPathExtension("zip")

        submitJob(title: "正在压缩", detail: target.lastPathComponent) { [weak self] jobID in
            guard let self else { return .cancelled }
            let (result, output) = await self.runArchiveJob(
                target: target, items: urls, format: .zip,
                password: "", volume: nil, level: CompressLevel.normal.argument,
                runningText: "正在压缩 \(urls.count) 项…", doneVerb: "已生成",
                jobID: jobID, publication: .unique
            )
            completion?(result, output)
            return result
        }
    }

    /// 压缩任务的公共执行体：状态、写盘、完成后在访达里选中产物、取消与失败的落账。
    /// 新建面板和首页快速压缩只差几句文案，其余不该各写一遍——
    /// 上一次写两遍的结果就是一边漏传 jobID，取消按下去没反应。
    private func runArchiveJob(
        target: URL, items: [URL], format: CreateFormat,
        password: String, volume: String?, level: Int,
        runningText: String, doneVerb: String,
        jobID: UUID, publication: ArchiveWriter.Publication
    ) async -> (JobResult, URL) {
        // 状态在真正开始执行时才写。入队时就写，会让状态栏提前显示
        // 「正在压缩」，而实际还在等前一个任务。
        status = runningText
        do {
            let onProgress: @Sendable (Double) -> Void = { [weak self] value in
                self?.reportProgress(value, for: jobID)
            }
            let output = try await Task.detached {
                try ArchiveWriter.writeArchive(
                    at: target, from: items, format: format,
                    password: password, volume: volume,
                    level: level, jobID: jobID, onProgress: onProgress, publication: publication
                )
            }.value
            if volume != nil {
                let parts = ArchiveModel.volumeFiles(of: output)
                status = "\(doneVerb) \(output.lastPathComponent).001（分 \(parts.count) 卷）"
                NSWorkspace.shared.activateFileViewerSelecting(Array(parts.prefix(1)))
            } else {
                status = "\(doneVerb) \(output.lastPathComponent)"
                NSWorkspace.shared.activateFileViewerSelecting([output])
            }
            return (.succeeded, output)
        } catch ArchiveError.cancelled {
            status = "已取消"
            // 临时产物由 writeArchive 自己清（staged 与它的分卷）。
            // 这里千万不能碰 output：用户可能选了一个已存在的同名包，
            // 在「取消」这个动作上删掉它，等于把旧文件毁了。
            return (.cancelled, target)
        } catch {
            errorMessage = error.localizedDescription
            status = "压缩失败"
            return (.failed(error.localizedDescription), target)
        }
    }

    /// 目标已存在时找下一个可用名字，绝不覆盖（实现见 UniquePath）
    nonisolated static func uniqueOutput(_ url: URL) -> URL { UniquePath.file(url) }

    /// 目录版：不拼扩展名
    nonisolated static func uniqueDirectory(_ url: URL) -> URL { UniquePath.directory(url) }

    func createArchive() {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = true
        picker.canChooseFiles = true
        picker.message = "选择要打包的文件或文件夹"
        picker.prompt = "下一步"
        guard picker.runModal() == .OK, !picker.urls.isEmpty else { return }
        // 参数交给 SwiftUI sheet；确认后由 finishCreate 选落点并写盘
        pendingCreate = PendingCreate(items: picker.urls)
    }

    /// sheet 确认后：选保存位置并写盘（items 由调用方带过来，此时 sheet 已关）
    func finishCreate(_ options: CreateOptions, items: [URL]) {
        guard !items.isEmpty else { return }
        guard let contentType = options.format.contentType else {
            errorMessage = "无法识别保存格式：\(options.format.ext)"
            return
        }

        let save = NSSavePanel()
        save.message = "保存压缩包"
        save.allowedContentTypes = [contentType]
        save.allowsOtherFileTypes = false
        save.nameFieldStringValue = defaultName(for: items, format: options.format)
        guard save.runModal() == .OK, let picked = save.url else { return }
        let output = options.format.normalizedOutput(picked)

        // tar / tgz 不支持密码与分卷，选项里先关掉了，这里再兜一层
        let plain = options.format == .tar || options.format == .tgz
        let password = plain ? "" : options.password
        let volume = plain ? nil : options.volume.argument
        let outputExists = FileManager.default.fileExists(atPath: output.path)
        let needsConfirmation = CreateFormat.needsOverwriteConfirmation(
            picked: picked, output: output, hasVolumes: volume != nil, outputExists: outputExists
        )

        // 分卷包在保存面板里是「看不见」的：目录里只有 abc.zip.001，
        // 没有 abc.zip 这个实体，所以面板不会提示「已存在」。
        // 但提交时会把整组旧分卷换掉——补一次确认，别让它变成静默覆盖。
        if volume != nil {
            let existing = ArchiveModel.volumeFiles(of: output)
            if !existing.isEmpty {
                let alert = NSAlert()
                alert.messageText = "已存在同名的分卷压缩包"
                alert.informativeText = "\(output.lastPathComponent).001 等 \(existing.count) 个文件会被替换。"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "替换")
                alert.addButton(withTitle: "取消")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
        } else if needsConfirmation {
            let alert = NSAlert()
            alert.messageText = "已存在同名的压缩包"
            alert.informativeText = "\(output.lastPathComponent) 将被替换。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "替换")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        // 保存面板通过时目标尚不存在，压缩途中出现同名文件也不能静默替换。
        let publication: ArchiveWriter.Publication = volume == nil && !outputExists ? .exclusive : .replace
        submitJob(title: "正在压缩", detail: output.lastPathComponent) { [weak self] jobID in
            guard let self else { return .cancelled }
            let (result, _) = await self.runArchiveJob(
                target: output, items: items, format: options.format,
                password: password, volume: volume, level: options.level.argument,
                runningText: "正在压缩…", doneVerb: "已创建",
                jobID: jobID, publication: publication
            )
            return result
        }
    }

    private func defaultName(for items: [URL], format: CreateFormat) -> String {
        let base = items.count == 1
            ? items[0].deletingPathExtension().lastPathComponent
            : "归档"
        return "\(base).\(format.ext)"
    }

    // MARK: - 原地编辑

    /// 门禁被拒时怎么告知用户
    enum InPlaceRejectionPresentation {
        /// 弹 alert（面板 / 菜单路径，与既有一致）
        case alert
        /// 轻提示 + 状态栏（拖入路径：悬停胶囊已经写过原因）
        case notice
    }

    /// 门禁的输入：当前帧 + 此刻的模型与进程状态。帧与归档对不上（已经切包）时
    /// 没有「期望版本」可核，身份留 nil——门禁会据此拒绝，不往一个证明不了的文件里写。
    func inPlaceEditContext(for archive: URL) -> InPlaceEditContext {
        let frame = current.flatMap { $0.archive.path == archive.path ? $0 : nil }
        return InPlaceEditContext(
            archive: archive,
            detection: frame?.detection ?? FormatDetector.detect(archive),
            isNested: frame?.isNested ?? false,
            expectedIdentity: frame?.expectedIdentity,
            isLocked: isPayloadLocked(archive),
            hasPassword: passwords[archive.path] != nil,
            // 包里有没有加密条目在这里不探测（要起 7zz）：真没密码时 SevenZip.add 还会
            // 拒绝，绝不会把明文混进加密包
            containsEncryptedEntries: false,
            isEditing: isEditingArchive,
            writeGate: FormalWriteLedger.shared.currentGate,
            engineAvailable: SevenZip.isAvailable
        )
    }

    /// 跑门禁：嵌套 / 格式 / 引擎 / 正在写 / 退出 / 只读 / 锁定 / 被替换，一次说清。
    /// 通过返回 7zz 的类型名（交给 `SevenZip.add`）；被拒时把原因写进 status，并按
    /// `presentation` 告知：面板 / 菜单沿用 alert，拖入用轻提示（悬停胶囊已经写过原因，
    /// 松手再弹模态框只会挡住列表）。正在写、退出中是瞬态，两条路径都用轻提示。
    /// 返回 nil。
    func admitInPlaceEdit(_ context: InPlaceEditContext,
                          presentation: InPlaceRejectionPresentation = .alert) -> String? {
        switch InPlaceEditGate.decide(context) {
        case .allowed(let sevenZipType):
            return sevenZipType
        case .rejected(let rejection):
            status = rejection.status
            switch rejection {
            case .busy, .terminating:
                notice = rejection.message
            default:
                if presentation == .notice { notice = rejection.message } else { errorMessage = rejection.message }
            }
            return nil
        }
    }

    /// 加入当前压缩包的统一入口：面板（`addFiles`）与内容区拖入（`DropRouter`）共用
    /// 同一套门禁 → 同名确认 → `performAdd`，不再各写半截校验。
    ///
    /// - `archive` / `prefix` 由调用方在动手前取好：拖入的 URL 是异步读回来的，读回来
    ///   那一刻用户可能已经切了包，落点必须是松手时看到的那一层；
    /// - `presentation`：拖入路径用轻提示 + 状态栏告知拒绝，面板路径沿用 alert。
    func requestInPlaceAdd(_ items: [URL], to archive: URL, prefix: String,
                           presentation: InPlaceRejectionPresentation = .alert) {
        guard !items.isEmpty else { return }
        guard admitInPlaceEdit(inPlaceEditContext(for: archive), presentation: presentation) != nil else { return }

        // 同名：落点下的直接子项里与拖入项同名的。同类型问一句「覆盖 / 取消」，文件↔目录直接拒绝
        let existing = Self.children(of: prefix, in: entries(for: archive))
        switch InPlaceAddConflict.classify(items: items, existing: existing) {
        case .typeConflict(let name):
            let message = "压缩包中已存在同名的文件夹/文件「\(name)」，无法直接覆盖，请先删除原条目或改名后再添加。"
            status = "同名类型冲突，未写入"
            if presentation == .notice { notice = message } else { errorMessage = message }
        case .overwritable(let names):
            guard confirmOverwrite(names) else {
                status = "已取消，未写入"
                return
            }
            performAdd(items, to: archive, prefix: prefix, password: passwords[archive.path])
        case .none:
            performAdd(items, to: archive, prefix: prefix, password: passwords[archive.path])
        }
    }

    /// 同名确认（PRD §4 5a）：说清会覆盖几个、是哪些。测试通过 `testingOverwriteConfirmation`
    /// 代替模态框。从访达拖进来松手时本窗口多半不是前台：不置前，弹窗会躲在访达后面，
    /// 用户以为「松手没反应」。
    private func confirmOverwrite(_ names: [String]) -> Bool {
        if let hook = testingOverwriteConfirmation { return hook(names) }
        let alert = NSAlert()
        alert.messageText = "有 \(names.count) 个同名项目"
        alert.informativeText = "继续会覆盖压缩包里的同名项目：\n"
            + names.prefix(5).joined(separator: "、")
        alert.alertStyle = .warning
        alert.addButton(withTitle: "覆盖")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 某个归档（含嵌套的临时副本）此刻在 trail 里的条目；不在浏览中的包就是空
    private func entries(for archive: URL) -> [ArchiveEntry] {
        trail.last(where: { $0.archive.path == archive.path })?.entries ?? []
    }

    /// 往当前归档里加文件（落在当前目录下）
    func addFiles() {
        guard let frame = current else { return }
        // 门禁在弹面板之前：不能改的包别让用户选完文件才知道。requestInPlaceAdd 里还会再跑一次——
        // 面板开着的那段时间文件也可能被换掉
        guard admitInPlaceEdit(inPlaceEditContext(for: frame.archive)) != nil else { return }
        let panel = NSOpenPanel()
        panel.message = "选择要加入 \(frame.archive.lastPathComponent) 的文件"
        panel.prompt = "加入"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        requestInPlaceAdd(panel.urls, to: frame.archive, prefix: frame.prefix)
    }

    /// 原地添加的执行体：面板与同名确认留在 `addFiles` 里，测试直接调这个。
    ///
    /// 顺序：门禁（与菜单 / 悬停同一套判定）→ 登记 → 预检（`lstat` 一次性拦截失效 /
    /// 循环软链、FIFO、自包含路径）→ 引擎（加密参数、重名）。预检与引擎都在同一个
    /// 后台任务里、按先后顺序，拦截发生在启动 7zz **之前**。
    /// 登记（`FormalWriteLedger`）**同步**发生在派发任务之前：这一下之后按 ⌘Q，
    /// 退出协调就能看见「有东西正在改用户的原包」，从而只等不杀。
    @discardableResult
    func performAdd(_ items: [URL], to archive: URL, prefix: String,
                    password: String? = nil) -> Task<Void, Never> {
        guard let formatType = admitInPlaceEdit(inPlaceEditContext(for: archive)) else {
            return Task {}
        }
        guard let token = FormalWriteLedger.shared.begin(
            .inPlaceEdit,
            label: "向 \(archive.lastPathComponent) 添加 \(items.count) 项"
        ) else {
            // 退出流程刚接管（门禁之后、登记之前这一瞬）：新的正式写入一律不接，连 7zz 都不启动
            status = "正在退出，未执行新的写入"
            notice = "正在退出，不再接受新的写入操作"
            return Task {}
        }
        setArchiveEditing(true)
        status = "正在加入 \(items.count) 项…"

        return Task { @MainActor in
            defer {
                FormalWriteLedger.shared.end(token)
                self.endArchiveEditing()
                self.notifyWorkDrainedIfNeeded()
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try InPlaceAddPreflight.validate(items: items, archive: archive, prefix: prefix)
                    try SevenZip.add(archive, items: items, prefix: prefix, password: password,
                                     formatType: formatType)
                }.value
                if self.current?.archive.path == archive.path {
                    self.loadFrame(url: archive, resetTrail: true, restorePrefix: prefix)
                    // loadFrame 会把 status 重写成条目数，完成反馈靠这条轻提示
                    self.notice = "已加入 \(items.count) 项到 \(archive.lastPathComponent)"
                } else {
                    self.setArchiveEditing(false)
                    self.status = "已加入 \(items.count) 项"
                }
            } catch ArchiveError.needsPassword {
                self.setArchiveEditing(false)
                self.status = "密码不正确，未修改压缩包"
                self.errorMessage = "密码不正确，未修改压缩包。"
            } catch {
                self.setArchiveEditing(false)
                self.status = "加入失败"
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 删除选中的条目。门禁与添加同一套：正在添加时也不许删（两个 7zz 并发改一个包会把包写坏）
    func deleteSelection() {
        guard let frame = current else { return }
        guard admitInPlaceEdit(inPlaceEditContext(for: frame.archive)) != nil else { return }
        let targets = selectionOrder.filter { selection.contains($0.id) }
        guard !targets.isEmpty else { return }

        let alert = NSAlert()
        alert.messageText = "从压缩包中删除 \(targets.count) 项？"
        alert.informativeText = "只改动 \(frame.archive.lastPathComponent)，原始文件不受影响。删除后无法撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let paths = targets.map(\.path)
        let archive = frame.archive
        let prefix = frame.prefix
        performDelete(paths, from: archive, prefix: prefix, password: passwords[archive.path])
    }

    /// 原地删除的执行体：二次确认留在 `deleteSelection` 里，测试直接调这个。
    /// 与添加同源：登记成正式写入，退出时等它跑完，绝不 terminate 正在改包的 7zz。
    @discardableResult
    func performDelete(_ paths: [String], from archive: URL, prefix: String,
                       password: String? = nil) -> Task<Void, Never> {
        guard admitInPlaceEdit(inPlaceEditContext(for: archive)) != nil else { return Task {} }
        guard let token = FormalWriteLedger.shared.begin(
            .inPlaceEdit,
            label: "从 \(archive.lastPathComponent) 删除 \(paths.count) 项"
        ) else {
            status = "正在退出，未执行新的写入"
            notice = "正在退出，不再接受新的写入操作"
            return Task {}
        }
        setArchiveEditing(true)
        status = "正在删除 \(paths.count) 项…"

        return Task { @MainActor in
            defer {
                FormalWriteLedger.shared.end(token)
                self.endArchiveEditing()
                self.notifyWorkDrainedIfNeeded()
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try SevenZip.remove(archive, entries: paths, password: password)
                }.value
                if self.current?.archive.path == archive.path {
                    self.loadFrame(url: archive, resetTrail: true, restorePrefix: prefix)
                } else {
                    self.setArchiveEditing(false)
                    self.status = "已删除 \(paths.count) 项"
                }
            } catch {
                self.setArchiveEditing(false)
                self.status = "删除失败"
                self.errorMessage = error.localizedDescription
            }
        }
    }

}
