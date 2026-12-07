// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// 暂存区里的一条：记住它来自哪个包，才能跨层、跨包累积
struct StashItem: Identifiable, Hashable {
    let id = UUID()
    let archive: URL
    let path: String
    let size: Int64
    var name: String { (path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent }
    var displaySize: String { ByteFormatter.string(size) }
}

/// 一次暂存导出的结果
struct StashExport {
    let url: URL
    /// 目标已有同名文件，按「不覆盖」跳过了
    let skipped: Bool
}

/// 暂存区导出时的落盘方式：不同包里的同名文件不能互相覆盖
enum StashLayout: String, CaseIterable, Identifiable {
    /// 每个包一个子目录（默认，最不容易撞名）
    case perArchive
    /// 全部平铺，同名自动加序号
    case flat
    /// 保留包内目录结构
    case original

    var id: String { rawValue }

    var title: String {
        switch self {
        case .perArchive: return "每个包一个文件夹"
        case .flat: return "全部平铺（同名自动改名）"
        case .original: return "保留包内目录结构"
        }
    }

    var detail: String {
        switch self {
        case .perArchive: return "目标/A.zip/…、目标/B.zip/…，互不干扰"
        case .flat: return "都放在同一层，重复的自动加「 2」「 3」"
        case .original: return "按包里的路径还原，可能和已有文件重名"
        }
    }
}

/// 嵌套包可能存放在已关闭窗口的缓存里。暂存条目和正在导出的快照各自保留来源。
private final class StashArchiveLease {
    private let archives: Set<URL>

    init(_ items: [StashItem]) {
        archives = Set(items.map(\.archive))
        for archive in archives { ScratchUsage.shared.hold(archive) }
    }

    deinit {
        for archive in archives { ScratchUsage.shared.release(archive) }
    }
}

@MainActor
@Observable
final class StashStore {
    private(set) var items: [StashItem] = []
    var layout = UserDefaults.standard.string(forKey: "rrzip.stashLayout")
        .flatMap(StashLayout.init(rawValue:)) ?? .perArchive {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "rrzip.stashLayout") }
    }
    @ObservationIgnored private var lease = StashArchiveLease([])
    @ObservationIgnored private(set) var passwords: [String: String] = [:]

    func update(_ change: (inout [StashItem]) -> Void) {
        change(&items)
        lease = StashArchiveLease(items)
        let paths = Set(items.map { $0.archive.path })
        passwords = passwords.filter { paths.contains($0.key) }
    }

    func remember(_ password: String?, for archive: URL) {
        if let password, items.contains(where: { $0.archive == archive }) { passwords[archive.path] = password }
    }

    @ObservationIgnored private var lockGenerations: [String: UInt64] = [:]

    func generation(for archive: URL) -> UInt64 { lockGenerations[archive.path, default: 0] }

    func forgetPassword(for archive: URL) {
        passwords[archive.path] = nil
        lockGenerations[archive.path, default: 0] &+= 1
    }
}

enum ArchiveStash {
    /// 「a、b、c 等 N 项」——错误框和浮条共用
    nonisolated static func previewList(_ names: [String], limit: Int = 3) -> String {
        let head = names.prefix(limit).joined(separator: "、")
        return names.count > limit ? "\(head) 等 \(names.count) 项" : head
    }

    /// 把临时解出来的文件放进目标位置。目标已存在时不覆盖，返回 false。
    ///
    /// 用 move 而不是「先查再改名」：move 遇到同名目标自己就失败，
    /// 查完到落位之间被别人建了文件也不会盖掉——这正是「预检查之后才出现」
    /// 那条竞态的兜底，也是能稳定测到的那条路径。
    nonisolated static func installExport(_ produced: URL, to target: URL) throws -> Bool {
        let fm = FileManager.default
        do {
            try fm.moveItem(at: produced, to: target)
            return true
        } catch {
            if fm.fileExists(atPath: target.path) { return false }
            throw error
        }
    }

    /// 单个暂存项的落盘：按布局决定落点。
    /// 先解到目标同卷的隐藏目录，再 move 过去——同卷是改名，不额外拷一份；
    /// 取消或失败时目标目录里一个字节都不会出现，只留下待删的临时目录。
    nonisolated static func exportStashItem(_ item: StashItem, to destination: URL,
                                           layout: StashLayout, password: String?,
                                           jobID: UUID? = nil) throws -> StashExport {
        try ArchivePathGuard.validateRelative(item.path)
        let fm = FileManager.default

        let target: URL
        switch layout {
        case .perArchive:
            target = destination
                .appendingPathComponent(item.archive.deletingPathExtension().lastPathComponent,
                                        isDirectory: true)
                .appendingPathComponent(item.path)
        case .original:
            target = destination.appendingPathComponent(item.path)
        case .flat:
            target = UniquePath.file(destination.appendingPathComponent(
                (item.path as NSString).lastPathComponent))
        }

        // 早跳过：已经存在就别为必被丢弃的文件白解一遍
        if fm.fileExists(atPath: target.path) { return StashExport(url: target, skipped: true) }

        try fm.createDirectory(at: target.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        let staging = target.deletingLastPathComponent()
            .appendingPathComponent(".rrzip-export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        try ContainerOperations.extract(item.archive, entries: [item.path], to: staging,
                                        password: password, jobID: jobID, stashItem: true)
        let produced = staging.appendingPathComponent(item.path)
        // 引擎返回 0 但文件不在（条目名对不上时会这样），不能算导出成功
        guard fm.fileExists(atPath: produced.path) else {
            throw ArchiveError.tool("「\(item.name)」没有解出来")
        }
        guard try installExport(produced, to: target) else {
            return StashExport(url: target, skipped: true)
        }
        return StashExport(url: target, skipped: false)
    }

}

extension ArchiveModel {
    // MARK: - 暂存区

    /// 把当前选中项放进暂存区
    func addSelectionToStash() {
        guard let frame = current else { return }
        let items = selectionOrder.filter { $0.isRegularFile && selection.contains($0.id) }
        guard !items.isEmpty else { return }
        var existingPaths = Set<String>()
        existingPaths.reserveCapacity(stash.count)
        for existing in stash where existing.archive == frame.archive {
            existingPaths.insert(existing.path)
        }
        var added: [StashItem] = []
        added.reserveCapacity(items.count)
        for entry in items {
            if existingPaths.insert(entry.path).inserted {
                added.append(StashItem(archive: frame.archive, path: entry.path, size: entry.size))
            }
        }
        if !added.isEmpty {
            updateStash { $0.append(contentsOf: added) }
        }
        stashStore.remember(passwords[frame.archive.path], for: frame.archive)
        isStashVisible = true
        status = "已加入暂存 · 共 \(stash.count) 项"
        selection = []
    }

    /// 用拖拽源登记的条目类型判断，跨窗口也无需解压或重新列目录。
    func addToStash(_ item: EntryDrag.DraggedEntry) {
        guard item.kind == .regularFile else { return }
        addToStash(archive: item.archive, path: item.path, size: item.size)
    }

    func addToStash(archive: URL, path: String, size: Int64) {
        guard !path.hasSuffix("/") else { return }
        if !stash.contains(where: { $0.archive == archive && $0.path == path }) {
            updateStash { $0.append(StashItem(archive: archive, path: path, size: size)) }
        }
        stashStore.remember(passwords[archive.path] ?? passwordFromOtherWindows?(archive), for: archive)
        isStashVisible = true
        status = "已加入暂存 · 共 \(stash.count) 项"
    }

    func removeFromStash(_ item: StashItem) {
        updateStash { $0.removeAll { $0.id == item.id } }
    }

    func clearStash() {
        updateStash { $0.removeAll() }
        isStashVisible = false
    }

    /// 把暂存项全部解压到用户选的目录。按 stashLayout 分目录，绝不覆盖已有文件
    func exportStash() {
        guard !stash.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.message = "把暂存的 \(stash.count) 个文件导出到"
        panel.prompt = "导出"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        exportStash(to: destination)
    }

    /// 落点已定时的导出入口：面板走上面那个，测试直接调这个。
    /// 和压缩、暂存打包共用同一条队列，取消只停自己。
    func exportStash(to destination: URL) {
        guard !stash.isEmpty else { return }
        let items = stash
        let generations = stashGenerations(items)
        let layout = stashLayout
        let lease = StashArchiveLease(items)
        submitJob(title: "正在导出暂存", detail: "\(items.count) 项") { [weak self] jobID in
            defer { withExtendedLifetime(lease) {} }
            guard let self else { return .cancelled }
            return await self.runStashExportJob(to: destination, items: items,
                                                generations: generations,
                                                layout: layout, jobID: jobID)
        }
    }

    private func runStashExportJob(to destination: URL, items: [StashItem],
                                   generations: [URL: UInt64],
                                   layout: StashLayout, jobID: UUID) async -> JobResult {
        var exported = 0
        /// 目标已存在、按「不覆盖」跳过的
        var skipped: [String] = []
        /// 真的失败了的，连原因一起记
        var failed: [String] = []

        do {
            for (index, item) in items.enumerated() {
                if TaskRegistry.wasCancelled(jobID) { throw ArchiveError.cancelled }
                status = "正在导出 \(index + 1)/\(items.count)…"
                do {
                    let password = try stashPassword(for: item, generations: generations)
                    let outcome = try await Task.detached(priority: .userInitiated) {
                        try Self.exportStashItem(item, to: destination, layout: layout,
                                                 password: password,
                                                 jobID: jobID)
                    }.value
                    if outcome.skipped { skipped.append(item.name) } else { exported += 1 }
                } catch ArchiveError.cancelled {
                    throw ArchiveError.cancelled
                } catch {
                    failed.append("\(item.name)：\(error.localizedDescription)")
                }
            }
        } catch ArchiveError.cancelled {
            // 和导出到一半的目录一样，这里只能如实说，不假装干净
            status = "已取消，目标目录可能留有部分已导出文件"
            return .cancelled
        } catch {
            status = "导出失败"
            return .failed(error.localizedDescription)
        }

        if !skipped.isEmpty {
            // 状态栏放不下长长的名单，浮条里说清楚哪些没导
            notice = "未覆盖已存在的文件：" + Self.previewList(skipped)
        }
        if !failed.isEmpty {
            status = exported > 0 ? "已导出 \(exported) 项 · \(failed.count) 项失败"
                                  : "导出失败"
            return .failed("这些没导出来：\n" + Self.previewList(failed, limit: 5))
        }

        status = skipped.isEmpty ? "已导出 \(exported) 项"
                                 : "已导出 \(exported) 项 · \(skipped.count) 项已存在，未覆盖"
        // 有跳过就留着暂存项：用户可能想换个目录再导一次
        if skipped.isEmpty {
            let exportedIDs = Set(items.map(\.id))
            updateStash { $0.removeAll { exportedIDs.contains($0.id) } }
            if stash.isEmpty { isStashVisible = false }
        }
        return .succeeded
    }

    nonisolated static func previewList(_ names: [String], limit: Int = 3) -> String {
        ArchiveStash.previewList(names, limit: limit)
    }

    nonisolated static func installExport(_ produced: URL, to target: URL) throws -> Bool {
        try ArchiveStash.installExport(produced, to: target)
    }

    nonisolated static func exportStashItem(_ item: StashItem, to destination: URL,
                                            layout: StashLayout, password: String?,
                                            jobID: UUID? = nil) throws -> StashExport {
        try ArchiveStash.exportStashItem(item, to: destination, layout: layout,
                                         password: password, jobID: jobID)
    }

    private func stashGenerations(_ items: [StashItem]) -> [URL: UInt64] {
        Dictionary(uniqueKeysWithValues: Set(items.map(\.archive)).map { ($0, stashStore.generation(for: $0)) })
    }

    private func stashPassword(for item: StashItem, generations: [URL: UInt64]) throws -> String? {
        let archive = item.archive
        let generation = stashStore.generation(for: archive)
        guard generations[archive] == generation else {
            throw ArchiveError.tool("「\(archive.lastPathComponent)」已锁定，请重新解锁后重试")
        }
        return stashStore.passwords[archive.path] ?? (generation == 0 ? passwords[archive.path] : nil)
    }

    /// 把暂存项打包成一个新的 zip
    func compressStash() {
        guard !stash.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "暂存.zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let output = panel.url else { return }
        packStash(to: output)
    }

    /// 落点已定时的打包入口：面板走上面那个，测试直接调这个。
    ///
    /// 「解出暂存项 → 压成一个 ZIP」整段都在队列里，而不是只有最后一步：
    /// 以前它自己起一个 Task，压大目录时点打包会真的并行跑两个进程，
    /// 取消也管不着它。
    func packStash(to output: URL) {
        guard !stash.isEmpty else { return }
        let items = stash
        let generations = stashGenerations(items)
        let lease = StashArchiveLease(items)
        submitJob(title: "正在打包暂存", detail: output.lastPathComponent) { [weak self] jobID in
            defer { withExtendedLifetime(lease) {} }
            guard let self else { return .cancelled }
            return await self.runStashPackJob(output: output, items: items,
                                              generations: generations, jobID: jobID)
        }
    }

    /// 暂存打包的执行体。每一步都可能失败，失败了就停：
    /// 以前解压用 `try?` 吞掉错误，照样把「预期路径」塞进打包清单，
    /// 最后得到一个缺文件的包，用户还以为是成功的。
    private func runStashPackJob(output: URL, items: [StashItem],
                                 generations: [URL: UInt64],
                                 jobID: UUID) async -> JobResult {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("rrzip-stash-\(UUID().uuidString)", isDirectory: true)
        // 成功、失败、取消都从这里收尾：临时解出来的东西一个不留
        defer { try? FileManager.default.removeItem(at: staging) }

        func checkCancelled() throws {
            if TaskRegistry.wasCancelled(jobID) { throw ArchiveError.cancelled }
        }

        do {
            let packedFiles = staging.appendingPathComponent("files", isDirectory: true)
            try FileManager.default.createDirectory(at: packedFiles, withIntermediateDirectories: true)

            var files: [URL] = []
            var fileNames: Set<String> = []
            var nextIndexByName: [String: Int] = [:]
            for (index, item) in items.enumerated() {
                try checkCancelled()
                status = "正在解压暂存项 \(index + 1)/\(items.count)…"

                let folder = staging.appendingPathComponent(item.id.uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

                do {
                    let password = try stashPassword(for: item, generations: generations)
                    try await Task.detached(priority: .userInitiated) {
                        try ContainerOperations.extract(item.archive, entries: [item.path],
                                                   to: folder,
                                                   password: password,
                                                   jobID: jobID, stashItem: true)
                    }.value
                } catch ArchiveError.cancelled {
                    throw ArchiveError.cancelled
                } catch {
                    // 是哪个文件、为什么，一样都不能省：打包结果得对得上用户的预期
                    throw ArchiveError.tool("「\(item.name)」解压失败：\(error.localizedDescription)")
                }

                let file = folder.appendingPathComponent(item.path)
                // 引擎没报错但文件不在，同样算失败——继续压只会漏文件
                guard FileManager.default.fileExists(atPath: file.path) else {
                    throw ArchiveError.tool("「\(item.name)」没有解出来，已停止打包")
                }
                // 同名时加包名前缀：7-Zip 不接受两个不同目录下的同名文件
                let ext = file.pathExtension
                let base = file.deletingPathExtension().lastPathComponent
                let requested = packedFiles
                    .appendingPathComponent("\(base)-\(item.archive.deletingPathExtension().lastPathComponent)")
                let candidate = ext.isEmpty ? requested : requested.appendingPathExtension(ext)
                let key = candidate.lastPathComponent.lowercased()
                var cursor = nextIndexByName[key] ?? 1
                let renamed = UniquePath.file(candidate, avoidingFilenames: fileNames, nextIndex: &cursor)
                nextIndexByName[key] = cursor
                try FileManager.default.moveItem(at: file, to: renamed)
                fileNames.insert(renamed.lastPathComponent.lowercased())
                files.append(renamed)
            }

            // 解压阶段耗掉的时间里用户可能已经点了取消，别再往下压了
            try checkCancelled()
            status = "正在打包 \(files.count) 项…"
            for item in items { _ = try stashPassword(for: item, generations: generations) }
            let filesToArchive = files
            let onProgress: @Sendable (Double) -> Void = { [weak self] value in
                self?.reportProgress(value, for: jobID)
            }
            try await Task.detached(priority: .userInitiated) {
                try Self.writeArchive(at: output, from: filesToArchive,
                                      format: .zip, password: "", volume: nil,
                                      level: CompressLevel.normal.argument,
                                      jobID: jobID, onProgress: onProgress)
            }.value

            status = "已打包 \(files.count) 项 · \(output.lastPathComponent)"
            FinderReveal.reveal(output)
            return .succeeded
        } catch ArchiveError.cancelled {
            status = "已取消"
            return .cancelled
        } catch {
            status = "打包失败"
            errorMessage = error.localizedDescription
            return .failed(error.localizedDescription)
        }
    }

}
