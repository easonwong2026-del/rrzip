// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import AppKit
import Observation

extension DMGSession {
    static func entryURL(_ path: String, in mounted: MountedDMG) throws -> URL {
        try ArchivePathGuard.validateRelative(path)
        let root = mounted.mountPoint.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(path).resolvingSymlinksInPath()
        try ArchivePathGuard.validateContained(url, within: root)
        guard url != root else { throw ArchiveError.unsafePath(path) }
        return url
    }

    /// 拖动导出目录前直接枚举卷上的真实内容，检查其中所有软链。
    /// 软链必须收集后统一校验，
    /// 逐条校验看不出 2 跳循环与多跳组合。
    static func validateDirectoryExport(_ directory: String, in mounted: MountedDMG) throws {
        let root = try entryURL(directory, in: mounted)
        let rootPath = root.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let prefixLength = prefix.utf8.count
        var readError: Error?
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                         errorHandler: { _, error in
                                                             readError = error
                                                             return false
                                                         }) else {
            throw ArchiveError.unsafePath(directory)
        }
        var links: [(path: String, target: String)] = []
        for case let file as URL in files {
            if Task.isCancelled { throw ArchiveError.cancelled }
            guard try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true else { continue }
            try ArchivePathGuard.validateContained(file.resolvingSymlinksInPath(), within: root)
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
            let filePath = file.path
            let relative = filePath.utf8.starts(with: prefix.utf8)
                ? String(decoding: filePath.utf8.dropFirst(prefixLength), as: UTF8.self)
                : file.pathComponents.suffix(files.level).joined(separator: "/")
            links.append((relative, target))
        }
        if let readError { throw readError }
        try ArchivePathGuard.validateSymlinks(links)
    }

    private struct SelectionTrieNode {
        var children: [String: Int] = [:]
        var isSelected = false
    }

    /// 用分段前缀树自顶向下筛选匹配所选路径（及其子树）的条目，
    /// 消除逐层 `String(path[..<slash])` 拷贝与前缀全量哈希的 O(N·D²) 开销。
    static func selectEntries(_ entries: [ArchiveEntry], matching paths: [String]) -> [ArchiveEntry] {
        if paths.isEmpty {
            return entries.filter { !isApplicationsShortcut($0) }
        }
        var nodes: [SelectionTrieNode] = [SelectionTrieNode()]
        nodes.reserveCapacity(paths.count * 2 + 1)
        var anyNonEmpty = false
        for raw in paths {
            let utf8 = raw.utf8
            var start = utf8.startIndex
            var end = utf8.endIndex
            while start < end, utf8[start] == 0x2F { start = utf8.index(after: start) }
            while end > start {
                let prev = utf8.index(before: end)
                if utf8[prev] != 0x2F { break }
                end = prev
            }
            guard start < end else { continue }
            anyNonEmpty = true
            var cur = 0
            var segStart = start
            var idx = start
            while true {
                if idx == end || utf8[idx] == 0x2F {
                    let seg = String(raw[segStart..<idx])
                    if let next = nodes[cur].children[seg] {
                        cur = next
                    } else {
                        let next = nodes.count
                        nodes.append(SelectionTrieNode())
                        nodes[cur].children[seg] = next
                        cur = next
                    }
                    if idx == end { break }
                    idx = utf8.index(after: idx)
                    segStart = idx
                } else {
                    idx = utf8.index(after: idx)
                }
            }
            nodes[cur].isSelected = true
        }
        guard anyNonEmpty else { return [] }

        return entries.filter { entry in
            let path = entry.path
            return path.utf8.withContiguousStorageIfAvailable { buf -> Bool in
                var end = buf.count
                if end > 0 && buf[end - 1] == 0x2F { end -= 1 }
                guard end > 0 else { return false }
                var cur = 0
                var segStart = 0
                var i = 0
                while true {
                    if i == end || buf[i] == 0x2F {
                        let seg = String(decoding: buf[segStart..<i], as: UTF8.self)
                        guard let next = nodes[cur].children[seg] else { return false }
                        if nodes[next].isSelected { return true }
                        cur = next
                        if i == end { return false }
                        i += 1
                        segStart = i
                    } else {
                        i += 1
                    }
                }
            } ?? {
                let utf8 = path.utf8
                var end = utf8.endIndex
                if end > utf8.startIndex {
                    let prev = utf8.index(before: end)
                    if utf8[prev] == 0x2F { end = prev }
                }
                guard utf8.startIndex < end else { return false }
                var cur = 0
                var segStart = utf8.startIndex
                var idx = segStart
                while true {
                    if idx == end || utf8[idx] == 0x2F {
                        guard let next = nodes[cur].children[String(path[segStart..<idx])] else {
                            return false
                        }
                        if nodes[next].isSelected { return true }
                        cur = next
                        if idx == end { return false }
                        idx = utf8.index(after: idx)
                        segStart = idx
                    } else {
                        idx = utf8.index(after: idx)
                    }
                }
            }()
        }
    }

    private static func isApplicationsShortcut(_ entry: ArchiveEntry) -> Bool {
        guard let target = entry.linkTarget, target == "/Applications" || target == "/Applications/" else {
            return false
        }
        let path = entry.path.hasSuffix("/") ? entry.path.dropLast() : entry.path[...]
        return !path.isEmpty && !path.contains("/")
    }

    static func copyEntries(_ entries: [ArchiveEntry], selecting paths: [String], in mounted: MountedDMG,
                            to destination: URL, onConflict: ArchiveConflictPolicy = .overwrite,
                            jobID: UUID?, progress: (Double) -> Void) throws {
        try paths.forEach { try ArchivePathGuard.validateRelative($0) }
        let items = selectEntries(entries, matching: paths)
        if !paths.isEmpty, items.isEmpty { throw ArchiveError.tool("镜像中未找到选中的项目") }
        try validateCopyEntries(items, explicitlySelected: !paths.isEmpty)
        try copySelectedEntries(items, in: mounted, to: destination, onConflict: onConflict,
                                jobID: jobID, progress: progress)
    }

    static func validateCopyEntries(_ items: [ArchiveEntry], explicitlySelected: Bool) throws {
        for entry in items {
            try ArchivePathGuard.validateRelative(entry.path)
            guard entry.mode != "?" else { throw ArchiveError.unsafePath(entry.path) }
            if explicitlySelected, entry.isAlias, isApplicationsShortcut(entry) {
                throw ArchiveError.unsafePath(entry.path)
            }
        }
        try ArchivePathGuard.validateSymlinks(items.compactMap { entry in
            entry.symlinkTarget.map { (entry.path, $0) }
        }, entryPaths: items.map(\.path))
    }

    static func copySelectedEntries(_ items: [ArchiveEntry], in mounted: MountedDMG, to destination: URL,
                                    onConflict: ArchiveConflictPolicy, jobID: UUID?,
                                    progress: (Double) -> Void) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let root = destination.resolvingSymlinksInPath().standardizedFileURL
        for (index, entry) in items.enumerated() {
            try TaskRegistry.checkCancellation(jobID)
            defer { progress(Double(index + 1) / Double(items.count)) }
            let source = try entryURL(entry.path, in: mounted)
            let target = root.appendingPathComponent(entry.path).standardizedFileURL
            try ArchivePathGuard.validateContained(target, within: root)
            let parent = target.deletingLastPathComponent()
            guard parent.resolvingSymlinksInPath().path == parent.path else {
                throw ArchiveError.unsafePath(entry.path)
            }
            if entry.isDirectory {
                guard target.resolvingSymlinksInPath().path == target.path else {
                    throw ArchiveError.unsafePath(entry.path)
                }
                try manager.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try manager.createDirectory(at: parent, withIntermediateDirectories: true)
                var info = stat()
                let exists = lstat(target.path, &info) == 0
                if exists, onConflict == .skip { continue }
                if entry.symlinkTarget != nil || onConflict == .skip {
                    let staged = parent.appendingPathComponent(".rrzip-copy-\(UUID().uuidString)")
                    defer { try? manager.removeItem(at: staged) }
                    if let link = entry.symlinkTarget {
                        try manager.createSymbolicLink(atPath: staged.path, withDestinationPath: link)
                    } else {
                        try manager.copyItem(at: source, to: staged)
                    }
                    try TaskRegistry.checkCancellation(jobID)
                    let flags = onConflict == .skip ? UInt32(RENAME_EXCL) : 0
                    if renamex_np(staged.path, target.path, flags) != 0,
                       onConflict != .skip || errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                } else {
                    try SafeSave.commit(source, to: target)
                }
            }
        }
    }
}

/// 同一文档的各卷共享读者计数，最后一个读者离场后方可卸载整盘。
@MainActor
final class DMGDocumentLease {
    var cardPreferences: [URL: Bool] = [:]
    let labels: [URL: String]
    let mounted: MountedDMG
    private(set) var isAvailable = true
    private var readers = 0
    private var readersDrained: CheckedContinuation<Void, Never>?
    private var detachTask: Task<Void, Never>?

    init(_ mounted: MountedDMG) {
        self.mounted = mounted
        let points = mounted.partitionOrder
        let names = points.map { (try? $0.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? $0.lastPathComponent }
        labels = Dictionary(uniqueKeysWithValues: zip(points, ContainerOperations.volumeIDs(names)))
    }

    func markExternalInstallerOpened() {
        guard isAvailable else { return }
        DMGSession.markExternalInstallerOpened(mounted)
    }

    func beginReading() -> Bool {
        guard isAvailable else { return false }
        readers += 1
        return true
    }

    func endReading() {
        readers -= 1
        if readers == 0 {
            readersDrained?.resume()
            readersDrained = nil
        }
    }

    @discardableResult
    func detachWhenIdle() -> Task<Void, Never> {
        if let detachTask { return detachTask }
        isAvailable = false
        let task = Task {
            if readers > 0 {
                await withCheckedContinuation { readersDrained = $0 }
            }
            await Task.detached { [mounted] in DMGSession.detach(mounted) }.value
        }
        detachTask = task
        return task
    }
}

/// 帧及由它创建的异步操作始终持有同一个卷和代次。
@MainActor
final class DMGVolume {
    let mounted: MountedDMG
    let lease: DMGDocumentLease
    let generation = UUID()
    var id: String { lease.labels[mounted.mountPoint] ?? mounted.mountPoint.lastPathComponent }
    var isAvailable: Bool { lease.isAvailable }

    init(_ mounted: MountedDMG, lease: DMGDocumentLease? = nil) {
        self.mounted = mounted
        self.lease = lease ?? DMGDocumentLease(mounted)
    }

    func beginReading() -> Bool { lease.beginReading() }
    func endReading() { lease.endReading() }
    func markExternalInstallerOpened() { lease.markExternalInstallerOpened() }
    @discardableResult
    func detachWhenIdle() -> Task<Void, Never> { lease.detachWhenIdle() }

    func readInBackground<Value: Sendable>(
        _ read: @escaping @Sendable (MountedDMG) async throws -> Value
    ) async throws -> Value {
        guard !Task.isCancelled, beginReading() else { throw ArchiveError.cancelled }
        defer { endReading() }
        let task = Task.detached(priority: Task.currentPriority) { [mounted] in try await read(mounted) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

}

extension VersionRelation {
    var installTitle: String {
        switch self {
        case .freshInstall: return "安装到应用程序"
        case .upgrade: return "更新到应用程序"
        case .downgrade: return "替换为旧版本"
        case .reinstall: return "重新安装"
        case .replaceExisting: return "替换应用程序"
        }
    }

    var installDetail: String? {
        switch self {
        case .freshInstall: return nil
        case let .upgrade(from, to): return "当前 \(from) → 新版 \(to)"
        case let .downgrade(from, to): return "当前 \(from) → 镜像 \(to)"
        case .reinstall(let version): return "已安装 \(version)"
        case .replaceExisting: return "已存在"
        }
    }
}

@MainActor
@Observable
final class ArchiveInstallFlow {
    static let diskImageMounterURL = URL(fileURLWithPath: "/System/Library/CoreServices/DiskImageMounter.app")
    static let trashPreference = "rrzip.trashSourceAfterInstall"

    enum Content {
        case dmg(DMGVolume, DMGContentPlan)
        case license
        case zip(ZipAppCandidate)
    }

    struct Result: Equatable {
        let applications: [URL]
        let sourceTrashed: Bool
        let notice: String?

        var summary: String {
            applications.count == 1
                ? "已安装「\(AppInstaller.localizedDisplayName(at: applications[0]))」"
                : "已安装 \(applications.count) 个应用"
        }
    }

    enum Phase: Equatable {
        case ready
        case installing(name: String, completed: Int, total: Int)
        case finished(Result)
    }

    enum Input: Sendable {
        case app(AppBundleCandidate)
        case zip(URL, ZipAppCandidate, password: String?)

        var name: String {
            switch self {
            case .app(let candidate): return candidate.name
            case .zip(_, let candidate, _): return candidate.name
            }
        }

        var displayName: String {
            switch self {
            case .app(let candidate): return candidate.displayName
            case .zip(_, let candidate, _): return candidate.displayName
            }
        }
    }

    struct Hooks {
        var confirmExit: (@MainActor (String) async -> Bool)?
        var exitApp: @MainActor (String?, URL) async -> Bool = {
            await ArchiveInstallFlow.requestNormalExit(bundleID: $0, destination: $1)
        }
        var install: @Sendable (Input, InstallOptions, AppInstaller.Admission, UUID, AppInstaller.Authorize,
                               () throws -> Void) throws -> URL = { input, options, admission, jobID, authorize, beforePublish in
            switch input {
            case .app(let candidate):
                return try AppInstaller.installApp(from: candidate.sourceURL, options: options, jobID: jobID,
                                                   admission: admission, authorize: authorize, beforePublish: beforePublish)
            case let .zip(archive, candidate, password):
                return try AppInstaller.installAppFromZip(archive: archive, candidate: candidate,
                                                         password: password, options: options, jobID: jobID,
                                                         admission: admission, authorize: authorize, beforePublish: beforePublish)
            }
        }
        var authorize: @Sendable (String, String) throws -> Void = { try AppInstaller.runAuthorizedScript($0, prompt: $1) }
        var trash: @Sendable (URL) throws -> Void = {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    let source: URL
    let content: Content
    private(set) var phase = Phase.ready
    private(set) var installed: [URL] = []
    private(set) var selectedApps: Set<AppBundleCandidate.ID> = []
    private(set) var appSizes: [AppBundleCandidate.ID: Int64] = [:]
    private(set) var runningAppName: String?
    private var installJobID: UUID?
    private var isCancellingInstall = false
    private var isAwaitingInstallAuthorization = false
    var listedInstallResults: [String: [URL]] = [:]
    var showsCard = false
    var bannerDismissed = false
    @ObservationIgnored private var exitConfirmation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var retired = false
    @ObservationIgnored private var allowsExitConfirmation = true
    @ObservationIgnored private var appSizeTask: Task<Void, Never>?
    private var entriesTask: Task<Void, Never>?

    init(source: URL, content: Content) {
        self.source = source
        self.content = content
        switch content {
        case .dmg(_, .singleApp(let app)):
            selectedApps = [app.id]
            showsCard = true
        case .dmg(_, .multipleApps(let apps)):
            selectedApps = Set(apps.map(\.id))
            showsCard = true
        case .dmg(_, .installerPackages), .license:
            showsCard = true
        case .dmg(_, .plainFiles), .zip:
            break
        }
    }

    var volume: DMGVolume? {
        if case .dmg(let volume, _) = content { return volume }
        return nil
    }

    var canReturnToCard: Bool {
        guard volume?.isAvailable == true, !showsCard else { return false }
        if case .dmg(_, .plainFiles) = content { return false }
        return true
    }

    var isInstalling: Bool {
        if case .installing = phase { return true }
        return false
    }

    var canCancelInstall: Bool { installJobID != nil && !isCancellingInstall && !isAwaitingInstallAuthorization }

    var installProgressMessage: String? {
        if isAwaitingInstallAuthorization { return "正在等待授权，无法取消" }
        if isCancellingInstall { return "正在取消安装…" }
        if installJobID == nil { return "正在完成安装…" }
        return nil
    }

    var result: Result? {
        if case .finished(let result) = phase { return result }
        return nil
    }

    func isInstalled(_ app: AppBundleCandidate) -> Bool {
        installed.contains { $0.lastPathComponent == app.name }
    }

    func size(for app: AppBundleCandidate) -> Int64? { appSizes[app.id] ?? app.size }

    var isLoadingEntries: Bool { entriesTask != nil }

    func loadEntries(using list: @escaping @Sendable (URL) async throws -> [ArchiveEntry],
                     completion: @escaping (Swift.Result<[ArchiveEntry], Error>) -> Void) {
        guard !retired, phase == .ready, entriesTask == nil, let volume, volume.isAvailable else { return }
        entriesTask = Task(priority: .userInitiated) { [weak self] in
            let result: Swift.Result<[ArchiveEntry], Error>
            do {
                result = .success(try await volume.readInBackground { try await list($0.mountPoint) })
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.entriesTask = nil
            completion(result)
        }
    }

    func cancelEntriesLoad() {
        guard let entriesTask else { return }
        entriesTask.cancel()
        self.entriesTask = nil
    }

    func calculateAppSizes(using directorySize: @escaping @Sendable (URL) async throws -> Int64) {
        guard !retired, phase == .ready, appSizeTask == nil, case let .dmg(volume, plan) = content else { return }
        let apps: [AppBundleCandidate]
        switch plan {
        case .singleApp(let app): apps = [app]
        case .multipleApps(let candidates): apps = candidates
        case .installerPackages, .plainFiles: return
        }
        let pending = apps.filter { size(for: $0) == nil }
        guard !pending.isEmpty else { return }
        appSizeTask = Task(priority: .utility) { [weak self] in
            for app in pending {
                guard !Task.isCancelled, volume.isAvailable else { break }
                let size = try? await volume.readInBackground { _ in try await directorySize(app.sourceURL) }
                guard !Task.isCancelled, volume.isAvailable else { break }
                if let size { self?.appSizes[app.id] = size }
            }
            if !Task.isCancelled { self?.appSizeTask = nil }
        }
    }

    private func cancelAppSizeCalculation() {
        appSizeTask?.cancel()
        appSizeTask = nil
    }

    func select(_ app: AppBundleCandidate, _ selected: Bool) {
        guard phase == .ready, !isInstalled(app) else { return }
        if selected { selectedApps.insert(app.id) } else { selectedApps.remove(app.id) }
    }

    func retire(releaseLease: Bool = true) {
        retired = true
        cancelEntriesLoad()
        cancelAppSizeCalculation()
        stopExitConfirmation()
        if releaseLease { volume?.detachWhenIdle() }
    }

    func stopExitConfirmation() {
        allowsExitConfirmation = false
        answerRunningApp(false)
    }

    func answerRunningApp(_ confirmed: Bool) {
        runningAppName = nil
        exitConfirmation?.resume(returning: confirmed)
        exitConfirmation = nil
    }

    func cancelInstall() {
        guard canCancelInstall, let jobID = installJobID else { return }
        isCancellingInstall = true
        TaskRegistry.cancel(jobID)
        answerRunningApp(false)
    }

    @discardableResult
    func install(password: String?, expectedIdentity: PayloadCache.SourceIdentity?,
                 options: InstallOptions, admission: AppInstaller.Admission, trashSource: Bool,
                 hooks: Hooks, reservedRead: Bool = false, keepVolume: Bool = false) async -> String? {
        var ownsRead = reservedRead
        defer { if ownsRead { volume?.endReading() } }
        guard (!retired || reservedRead), phase == .ready else { return nil }
        let inputs: [Input]
        switch content {
        case .dmg(_, .singleApp(let app)):
            inputs = [.app(app)]
        case .dmg(_, .multipleApps(let apps)):
            inputs = apps.filter { selectedApps.contains($0.id) }.map(Input.app)
        case .zip(let candidate):
            inputs = [.zip(source, candidate, password: password)]
        case .license, .dmg(_, .installerPackages), .dmg(_, .plainFiles):
            return nil
        }
        guard !inputs.isEmpty else { return nil }
        let jobID = UUID()
        do { try TaskRegistry.claim(jobID) } catch { return "已取消安装" }
        defer { TaskRegistry.release(jobID) }
        if !reservedRead {
            guard volume?.beginReading() != false else { return nil }
            ownsRead = volume != nil
        }
        cancelEntriesLoad()
        cancelAppSizeCalculation()
        var copyOptions = options
        copyOptions.trashSourceOnSuccess = false
        installJobID = jobID
        let failure = await installInputs(inputs, options: copyOptions, admission: admission, jobID: jobID,
                                          expectedIdentity: expectedIdentity, hooks: hooks)
        installJobID = nil
        let problem = TaskRegistry.wasCancelled(jobID) ? "已取消安装" : failure
        isCancellingInstall = false
        if ownsRead { volume?.endReading(); ownsRead = false }
        guard let problem else {
            // Do not let a reader or a second window lose its backing image when trashing the source.
            if !keepVolume, let volume { await volume.detachWhenIdle().value }
            let cleanup = trashSource ? await trashAfterInstall(expectedIdentity, using: hooks.trash) : (false, nil)
            phase = .finished(Result(applications: installed, sourceTrashed: cleanup.0, notice: cleanup.1))
            return cleanup.1
        }
        phase = .ready
        return installed.isEmpty ? problem : "已安装 \(installed.count) 个应用。\(problem)"
    }

    private func installInputs(_ inputs: [Input], options: InstallOptions, admission: AppInstaller.Admission, jobID: UUID,
                               expectedIdentity: PayloadCache.SourceIdentity?, hooks: Hooks) async -> String? {
        for (index, input) in inputs.enumerated() {
            do {
                // 退出取消可能早于任务启动，或发生在上一项的管理员授权期间。
                guard FormalWriteLedger.shared.currentGate != .cancelling else { throw ArchiveError.cancelled }
                try TaskRegistry.checkCancellation(jobID)
                phase = .installing(name: input.displayName, completed: index, total: inputs.count)
                let url = try await installOne(input, options: options, admission: admission, jobID: jobID,
                                               isLast: index == inputs.count - 1, expectedIdentity: expectedIdentity, hooks: hooks)
                installed.append(url)
                if case .app(let app) = input { selectedApps.remove(app.id) }
            } catch ArchiveError.cancelled, InstallError.authorizationCancelled {
                return "已取消安装"
            } catch {
                return error.localizedDescription
            }
        }
        return nil
    }

    private func installOne(_ input: Input, options: InstallOptions, admission: AppInstaller.Admission, jobID: UUID,
                            isLast: Bool, expectedIdentity: PayloadCache.SourceIdentity?, hooks: Hooks) async throws -> URL {
        let install = hooks.install
        let authorize = hooks.authorize
        let perform: @Sendable () throws -> URL = {
            try TaskRegistry.checkCancellation(jobID)
            if case .zip(let archive, _, _) = input,
               let expectedIdentity, PayloadCache.SourceIdentity.capture(archive) != expectedIdentity {
                throw ArchiveError.tool("归档已更改，请重新打开后再安装")
            }
            return try install(input, options, admission, jobID, { script, prompt in
                // 把最后一次取消检查和进入授权合在同一次主线程操作中。
                try DispatchQueue.main.sync {
                    try TaskRegistry.checkCancellation(jobID)
                    self.isAwaitingInstallAuthorization = true
                }
                defer { DispatchQueue.main.sync { self.isAwaitingInstallAuthorization = false } }
                try authorize(script, prompt)
                if isLast { DispatchQueue.main.sync { self.installJobID = nil } }
            }, {
                // Cancel and final publication compete on the main actor before the installer writes the target.
                try DispatchQueue.main.sync {
                    try TaskRegistry.checkCancellation(jobID)
                    if isLast { self.installJobID = nil }
                }
            })
        }
        do {
            return try await Task.detached(priority: .userInitiated, operation: perform).value
        } catch InstallError.appIsRunning(let name, let bundleID) {
            try TaskRegistry.checkCancellation(jobID)
            guard !retired, allowsExitConfirmation else { throw InstallError.authorizationCancelled }
            let confirmed: Bool
            if let confirm = hooks.confirmExit {
                confirmed = await confirm(name)
            } else {
                confirmed = await withCheckedContinuation {
                    exitConfirmation = $0
                    runningAppName = name
                }
            }
            try TaskRegistry.checkCancellation(jobID)
            guard confirmed, !retired, allowsExitConfirmation else { throw InstallError.authorizationCancelled }
            let destination = options.destinationDirectory.appendingPathComponent(input.name)
            let exited = await hooks.exitApp(bundleID, destination)
            try TaskRegistry.checkCancellation(jobID)
            guard exited else {
                throw ArchiveError.tool("「\(name)」未退出，请手动退出后重试")
            }
            return try await Task.detached(priority: .userInitiated, operation: perform).value
        }
    }

    private func trashAfterInstall(_ identity: PayloadCache.SourceIdentity?,
                                   using trash: @Sendable @escaping (URL) throws -> Void) async -> (Bool, String?) {
        await Task.detached { [source] in
            do {
                let trashed = try DMGMountRegistry.shared.withUnmountedSource(source) {
                    guard let identity, identity.matches(source) else {
                        throw ArchiveError.tool("源归档已更改或移动")
                    }
                    try trash(source)
                }
                guard trashed else { return (false, "应用已安装。无法确认磁盘映像已经推出，原文件已保留。") }
                return (true, nil)
            } catch {
                return (false, "应用已安装。未能将源归档移至废纸篓：\(error.localizedDescription)")
            }
        }.value
    }

    static func openInDiskImageMounter(_ url: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: diskImageMounterURL,
                                configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    private static func requestNormalExit(bundleID: String?, destination: URL) async -> Bool {
        let apps = AppInstaller.runningProcessIDs(bundleIdentifier: bundleID, destinationURL: destination)
            .compactMap(NSRunningApplication.init(processIdentifier:))
        for app in apps where !app.isTerminated { app.terminate() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !apps.allSatisfy(\.isTerminated), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return apps.allSatisfy(\.isTerminated)
    }
}
