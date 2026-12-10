// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Observation
import Foundation
import SwiftUI

/// 一次批量处理的请求（拖入多个文件、或菜单里多选）
struct BatchRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
    let mode: BatchRunner.Mode
}

/// 外观：跟随系统 / 强制浅色 / 强制深色
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

enum ArchiveViewMode: String, CaseIterable, Identifiable {
    case list, icons, columns
    var id: String { rawValue }
    var title: String {
        switch self {
        case .list: return "列表"
        case .icons: return "图标"
        case .columns: return "分栏"
        }
    }
    var symbol: String {
        switch self {
        case .list: return "list.bullet"
        case .icons: return "square.grid.2x2"
        case .columns: return "rectangle.split.3x1"
        }
    }
}

/// 主窗口的两种工作模式：简化模式只做「打开 → 看 → 解压」，完整模式是工作台。
/// 两种模式共用同一个 ArchiveModel，切换时目录层级、选中项、预览都不重置。
enum WorkspaceMode: String, CaseIterable, Identifiable {
    case compact, full
    var id: String { rawValue }
    var title: String { self == .compact ? "简化模式" : "完整模式" }
    /// 工具栏按钮的图标：当前在简化模式，就给「展开」
    var toggleSymbol: String {
        self == .compact ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left"
    }
    var toggleHelp: String {
        self == .compact ? "展开为完整模式（⌃⌘M）" : "收起为简化模式（⌃⌘M）"
    }
}

/// 首页「最近打开」的一条。非沙盒应用按路径记就够，失效时置灰提示。
struct RecentArchive: Identifiable, Codable, Hashable {
    var id: String { path }
    let path: String
    let name: String
    let openedAt: Date
    var url: URL { URL(fileURLWithPath: path) }
    var exists: Bool { FileManager.default.fileExists(atPath: path) }
}

@MainActor
@Observable
final class ArchiveModel {

    struct Frame: Identifiable {
        let id = UUID()
        let archive: URL
        let entries: [ArchiveEntry]
        let engine: ArchiveEngine
        /// 打开时识别出的格式（后缀或魔数），用于详情面板与引擎选择
        var detection: FormatDetection?
        /// 是否是从外层包展开出来的临时副本：不能在这里编辑
        var isNested: Bool = false
        /// 打开时记下的大小与修改时间，避免每次渲染都读磁盘
        var archiveSize: Int64?
        var archiveModified: Date?
        /// 列表产生那一刻的文件身份：拖拽来源的「期望版本」。
        /// 这份列表是当时那个文件版本解出来的，交付也只能仍然从它来；
        /// 同路径换成另一个包之后，旧列表创建的 provider 靠它认出「来源已更换」。
        var expectedIdentity: PayloadCache.SourceIdentity?
        var installation: ArchiveInstallFlow?
        var entriesLoaded = true
        /// 当前所在目录在包内的前缀，根目录是空串
        var prefix: String = ""
        /// 面包屑显示的名字：根是包名，进入子目录后是目录名
        var title: String {
            prefix.isEmpty
                ? archive.deletingPathExtension().lastPathComponent
                : (prefix.split(separator: "/").last.map(String.init) ?? prefix)
        }
    }

    var trail: [Frame] = [] {
        didSet {
            if oldValue.last?.id != current?.id {
                oldValue.last?.installation?.cancelEntriesLoad()
                switchTask?.cancel()
                switchTask = nil
                switchRequest = nil
            }
            let retained = Set(trail.compactMap { $0.installation.map(ObjectIdentifier.init) })
            for flow in oldValue.compactMap(\.installation) where !retained.contains(ObjectIdentifier(flow)) {
                let lease = flow.volume?.lease
                flow.retire(releaseLease: !trail.contains { lease != nil && $0.installation?.volume?.lease === lease })
            }
        }
    }
    var selection: Set<ArchiveEntry.ID> = [] {
        didSet { archiveIndex.invalidateSelection() }
    }
    var searchText: String = "" {
        didSet {
            guard searchText != oldValue else { return }
            // 关键词一变，列表内容整批换掉：留着已经看不见的选中项，
            // 预览是空的、底部却写「已选 N 项」，删除还会作用到不可见的条目
            pruneSelectionToDisplayed()
        }
    }
    private var hiddenFilesPreference: Bool?
    var showHiddenFiles: Bool {
        if let hiddenFilesPreference { return hiddenFilesPreference }
        guard let frame = current else { return true }
        if frame.installation?.volume != nil { return false }
        let format = frame.detection?.format.id ?? frame.archive.pathExtension.lowercased()
        return format != "dmg"
    }

    func toggleHiddenFiles() {
        hiddenFilesPreference = !showHiddenFiles
        archiveIndex.invalidateSelection()
        if !showHiddenFiles, let frame = current, ArchiveEntry.isHiddenPath(frame.prefix),
           let ancestor = trail.lastIndex(where: { !ArchiveEntry.isHiddenPath($0.prefix) }) {
            popTo(ancestor)
        }
        pruneSelectionToDisplayed()
    }

    func resetHiddenFilesPreference() {
        hiddenFilesPreference = nil
    }
    /// 键盘导航计数。视图只在它变化时才把选中行滚进视口；
    /// 单击 / ⌘ 多选 / ⇧ 连选 / ⌘A 一律不动滚动位置。
    private(set) var keyboardScrollTick: Int = 0
    /// 布局切换计数（视图形态 / 简化模式）。视图换了主体就重建了，
    /// 新滚动容器的「首次同步」不能当作滚动信号，得等布局落地后再补一次定位。
    private(set) var layoutTick: Int = 0
    var viewMode: ArchiveViewMode = .list {
        didSet {
            UserDefaults.standard.set(viewMode.rawValue, forKey: "rrzip.viewMode")
            if viewMode != oldValue { layoutTick &+= 1 }
        }
    }
    /// 列表排序：点表头切换列，再点一次换方向
    var sortKey: SortKey = .name {
        didSet {
            UserDefaults.standard.set(sortKey.rawValue, forKey: "rrzip.sortKey")
            archiveIndex.invalidateOrder()
        }
    }
    var sortAscending = true {
        didSet {
            UserDefaults.standard.set(sortAscending, forKey: "rrzip.sortAscending")
            archiveIndex.invalidateOrder()
        }
    }
    var appearance: AppearanceMode = .system {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "rrzip.appearance") }
    }
    /// 简化 / 完整模式。放在 model 里而不是视图里，切换模式不会重建状态机
    var workspaceMode: WorkspaceMode = .compact {
        didSet {
            UserDefaults.standard.set(workspaceMode.rawValue, forKey: "rrzip.workspaceMode")
            if workspaceMode != oldValue { layoutTick &+= 1 }
        }
    }
    /// 最近一次「手动」切模式的时刻。自适应布局在这之后 5 分钟内不抢控制权
    private(set) var modePinnedAt: Date = .distantPast
    var isCompactMode: Bool { workspaceMode == .compact }
    /// 每次重新点同一行就自增，强制预览刷新
    private(set) var previewToken: Int = 0
    var isLoading = false
    /// 正在原地改包（7zz 在写）。与 isLoading 配合，但含义独立：isLoading 还包括
    /// 读列表、解压、预览；这个只认「这个包正在被写」，第二次原地写要据此拒绝——
    /// 两个 7zz 并发改同一个包会把包写坏。
    private(set) var isEditingArchive = false
    func setArchiveEditing(_ editing: Bool) {
        isLoading = editing
        isEditingArchive = editing
    }

    /// 原地写结束但列表还在重读：只清「正在改包」，不动 isLoading
    func endArchiveEditing() { isEditingArchive = false }
    var status: String = "拖入一个压缩包，或按 ⌘O 打开"
    var errorMessage: String?

    /// 仅测试注入：列表刚完成、核对期望版本之前调用一次。正式路径上永远是 nil。
    var testingAfterListing: (@MainActor () -> Void)?
    /// 仅测试注入：列表开始之前（第一个 await 之前）调用一次。正式路径上永远是 nil。
    var testingBeforeListing: (@MainActor () -> Void)?
    @ObservationIgnored var mountDMG: @Sendable (URL, String?) throws -> MountedDMG = {
        try DMGSession.mount($0, password: $1)
    }
    @ObservationIgnored var listDMGEntries: @Sendable (URL) async throws -> [ArchiveEntry] = {
        try DMGSession.listEntries(in: $0)
    }
    @ObservationIgnored var dmgDirectorySize: @Sendable (URL) async throws -> Int64 = {
        try DMGSession.directorySize(at: $0)
    }
    @ObservationIgnored var pendingExtractionURL = PendingExtraction.fileURL
    /// 仅测试注入：原地添加遇到同名项时代替「覆盖 / 取消」模态框，返回是否覆盖。
    /// 正式路径上永远是 nil。
    var testingOverwriteConfirmation: (@MainActor ([String]) -> Bool)?
    /// 外部文件拖进窗口时的悬停高亮（分区路由见 `DropRouter.swift`）。
    /// 内容区与打开区各记各的：两块各自的 DropDelegate 只动自己那一块，
    /// AppKit 先回调外层 entered 再回调内层 exited 的顺序也不会互相抹掉。
    var dropHighlight = DropHighlightState()
    /// 一次性浮条提示：不打断操作，3 秒后自动消失。
    /// 用于「另有 N 个压缩包未打开」这类需要告知但不需要弹窗的情况。
    var notice: String?
    var unlocked: Set<String> = []
    /// 非空时弹出批量面板
    var batchRequest: BatchRequest?

    /// 暂存区：跨层、跨包攒起来，最后一次性导出
    let stashStore: StashStore
    var stash: [StashItem] { stashStore.items }
    func updateStash(_ change: (inout [StashItem]) -> Void) { stashStore.update(change) }
    var isStashVisible = false
    /// 暂存导出的落盘方式
    var stashLayout: StashLayout {
        get { stashStore.layout }
        set { stashStore.layout = newValue }
    }

    /// 首页「最近打开」，最多 8 条
    var recentArchives: [RecentArchive] = []

    var current: Frame? { trail.last }

    var listedApplication: ListedApplication?
    @ObservationIgnored var switchTask: Task<Void, Never>?
    var switchRequest: UUID?
    var switchingFrame: UUID?
    func resetVolumeSelection() {
        selection = []
        selectionAnchor = nil
        focusedID = nil
        searchText = ""
        previewToken &+= 1
    }
    var activeInstallation: ArchiveInstallFlow?

    /// 当前层是不是嵌套包里的临时副本
    var isNested: Bool { current?.isNested ?? false }
    var entries: [ArchiveEntry] { current?.entries ?? [] }

    let archiveIndex = ArchiveIndex()

    /// 分栏视图当前是否真的在显示（它会退回列表：简化模式、搜索中都走列表）
    var isShowingColumns: Bool {
        !isCompactMode && viewMode == .columns && !isSearching
    }

    /// 命中顺序：单击 / ⌘ / ⇧ / 方向键都按**屏幕上看到的顺序**算。
    ///
    /// 列表与图标网格都渲染 `displayEntries`（受排序设置影响）；
    /// 分栏视图渲染的是 `entries(at:)`——那条路径恒为「目录在前、名称正序」，
    /// 不跟随排序设置。所以分栏里必须换用它自己那一份，否则按大小或倒序排过
    /// 再切分栏，方向键和 ⇧ 连选会跳到屏幕上不相邻的行。
    var selectionOrder: [ArchiveEntry] {
        if isShowingColumns, let frame = current {
            return entries(at: frame.prefix)
        }
        return displayEntries
    }

    /// 当前选中的条目：优先最近一次点中 / 键盘走到的那条，
    /// 它才是预览、快速查看、右键菜单真正对得上的对象。
    /// 只取 `selection` 里的任意一条时，⌘ 多选后预览会跳到另一行上去。
    var selectedEntry: ArchiveEntry? {
        let list = selectionOrder
        if let focusedID, selection.contains(focusedID),
           let entry = list.first(where: { $0.id == focusedID }) {
            return entry
        }
        return list.first { selection.contains($0.id) }
    }

    /// 上下键移动选中。`columns > 1` 时按「一行 columns 个」跳，图标网格用；
    /// 列表与分栏传默认值 1，三种视图共用同一套命中与锚点逻辑。
    func moveSelection(by delta: Int, columns: Int = 1) {
        let list = selectionOrder
        guard !list.isEmpty else { return }
        let step = max(1, columns)
        // 从锚点接着走：多选状态下不能每次从「第一条选中的」重新起算，
        // 否则 ⌘ 多选后按方向键会跳回列表顶部附近
        let basis = selectionAnchor.flatMap { anchor in list.firstIndex { $0.id == anchor } }
            ?? list.firstIndex { selection.contains($0.id) }
        let nextIndex: Int
        if let basis {
            let raw = basis + delta * step
            if raw < 0, step > 1, basis >= step {
                // 网格里往上越界：回到第一行的同一列，而不是被夹到第 0 格
                nextIndex = basis % step
            } else {
                nextIndex = min(max(raw, 0), list.count - 1)
            }
        } else {
            nextIndex = delta > 0 ? 0 : list.count - 1
        }
        let entry = list[nextIndex]
        selection = [entry.id]
        selectionAnchor = entry.id
        focusedID = entry.id
        keyboardScrollTick &+= 1
    }

    /// 回车：目录进入下一层，嵌套包展开，文件走默认预览
    func activateSelected() {
        guard let entry = selectedEntry else { return }
        activate(entry)
    }

    /// 最近一次单击的锚点，⇧ 连选以它为起点
    private var selectionAnchor: String?
    /// 最近一次真正点中 / 键盘走到的那条，决定预览显示谁
    private var focusedID: String?

    /// 列表内容变了（换关键词）之后，把已经不存在的选中项摘掉
    private func pruneSelectionToDisplayed() {
        guard !selection.isEmpty else { return }
        let displayed = Set(displayEntries.map(\.id))
        let kept = selection.intersection(displayed)
        guard kept != selection else { return }
        selection = kept
        if let focusedID, !kept.contains(focusedID) {
            self.focusedID = kept.first
        }
        if let selectionAnchor, !kept.contains(selectionAnchor) {
            self.selectionAnchor = kept.first
        }
    }

    /// 单击：选中并刷新预览
    func select(_ entry: ArchiveEntry) {
        select(entry, modifiers: [])
    }

    /// 带修饰键的选中：⌘ 反选、⇧ 连选，跟访达的习惯一致
    func select(_ entry: ArchiveEntry, modifiers: NSEvent.ModifierFlags) {
        let list = selectionOrder

        if modifiers.contains(.command) {
            if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
            selectionAnchor = entry.id
            focusedID = entry.id
            previewToken &+= 1
            return
        }

        if modifiers.contains(.shift),
           let anchor = selectionAnchor,
           let from = list.firstIndex(where: { $0.id == anchor }),
           let to = list.firstIndex(where: { $0.id == entry.id }) {
            let range = from <= to ? from...to : to...from
            selection = Set(list[range].map(\.id))
            // 连选的锚点保持不动（再按住 ⇧ 点别处还能继续延伸），
            // 但「当前这一条」是刚点的那行——预览要跟着它
            focusedID = entry.id
            previewToken &+= 1
            return
        }

        if selection == [entry.id] {
            previewToken &+= 1      // 重复点同一条也要重新加载
        } else {
            selection = [entry.id]
        }
        selectionAnchor = entry.id
        focusedID = entry.id
    }

    /// 右键准备：点中已选中的条目时保留整组选择（跟访达一致），点未选中的条目才改成单选
    func prepareContextSelection(_ entry: ArchiveEntry) {
        guard !selection.contains(entry.id) else { return }
        selection = [entry.id]
        selectionAnchor = entry.id
        previewToken &+= 1
    }

    /// 双击：目录进入下一层，嵌套包展开，普通文件交给默认程序打开
    func activate(_ entry: ArchiveEntry) {
        guard !isSwitchingVolume else { return }
        if entry.isDirectory {
            pushFolder(entry)
        } else if entry.isArchive {
            enter(entry)
        } else if entry.isRegularFile {
            openEntry(entry)
        }
    }

    /// ⌘A：把当前这一层全选（搜索状态下选搜索结果）
    func selectAll() {
        let list = selectionOrder
        selection = Set(list.map(\.id))
        selectionAnchor = list.first?.id
        focusedID = list.first?.id
        previewToken &+= 1
    }

    /// 侧栏跳转：从根重建目录栈
    func jump(to path: String) {
        guard let current, let rootIndex = trail.lastIndex(where: { $0.archive == current.archive && $0.prefix.isEmpty }) else { return }
        let root = trail[rootIndex]
        var stack = Array(trail[...rootIndex])
        var accumulated = ""
        for part in path.split(separator: "/").map(String.init) {
            accumulated += part + "/"
            // 归档大小与修改时间要一起带下去：缩略图缓存键靠它们区分同名包，
            // 子目录帧丢了这两个值，换包后缩略图就会串图
            stack.append(Frame(archive: root.archive, entries: root.entries,
                               engine: root.engine, detection: root.detection, isNested: root.isNested,
                               archiveSize: root.archiveSize,
                               archiveModified: root.archiveModified,
                               expectedIdentity: root.expectedIdentity,
                               installation: root.installation,
                               entriesLoaded: root.entriesLoaded,
                               prefix: accumulated))
        }
        trail = stack
        selection = []
    }

    private func pushFolder(_ entry: ArchiveEntry) {
        guard let frame = current else { return }
        let next = Frame(archive: frame.archive, entries: frame.entries, engine: frame.engine,
                         detection: frame.detection,
                         isNested: frame.isNested,
                         archiveSize: frame.archiveSize,
                         archiveModified: frame.archiveModified,
                         expectedIdentity: frame.expectedIdentity,
                         installation: frame.installation,
                         entriesLoaded: frame.entriesLoaded,
                         prefix: entry.path)
        trail.append(next)
        selection = []
        status = "\(visibleEntries.count) 个项目 · \(entry.name)"
    }
    var passwords: [String: String] = [:]

    let sessionID = UUID()
    @ObservationIgnored var routeOpen: (([URL], ArchiveModel) -> Void)?
    @ObservationIgnored var passwordFromOtherWindows: ((URL) -> String?)?
    var windowClosed = false

    let payloads = PayloadCache()
    static let payloadDiskBudget = PayloadCache.diskBudget

    /// 上一帧的窗口宽度，用来判断拖动方向
    private var lastAutoWidth: Double?

    private static let recentKey = "rrzip.recentArchives"

    var loadTask: Task<Void, Never>?
    var loadGeneration: UInt64 = 0
    enum OpeningPhase { case reading, detaching, mounting, waitingPassword }
    var openingPhase: OpeningPhase?
    var openingArchive: URL?

    // MARK: - 密码询问

    /// 密码询问改用 SwiftUI 弹窗，不用 NSAlert.runModal。
    /// runModal 会在主线程跑嵌套 runloop，从 async 上下文调用时偶尔根本不显示——
    /// 表现就是「点了加密包，什么都没发生」。
    struct PasswordRequest: Identifiable {
        let id = UUID()
        let archive: URL
        let isRetry: Bool
    }

    var passwordRequest: PasswordRequest?
    /// 非 nil 时主界面弹「创建压缩包」sheet
    var pendingCreate: PendingCreate?

    /// 当前正在跑的任务
    var job: TaskJob?
    var finderJob: TaskJob?
    @ObservationIgnored var cancelFinderTask: (() -> Void)?
    /// 排在自己后面的任务数
    var queuedCount = 0
    /// 卡片要不要露出来。任务立刻开始，但只有超过 0.8 秒才显示——
    /// 压一个小文件闪一下进度条，比没有进度更烦。
    var jobVisible = false

    /// 退出流程已经接管：等待收尾或正在取消时，不再接受新的后台任务。
    /// 用户选了「继续使用」会复位（见 resumeAfterAbortedTermination）。
    var isTerminating = false
    /// 队列排空时回调一次，退出协调用它决定什么时候真正退出
    var onWorkDrained: (() -> Void)?
    @ObservationIgnored var onClosedJobDrained: (() -> Void)?

    var jobQueue: [PendingJob] = []
    var jobBusy = false
    var jobReveal: Task<Void, Never>?

    struct PendingPasswordPrompt {
        let request: PasswordRequest
        let continuation: CheckedContinuation<String?, Never>
    }

    var activePasswordPrompt: PendingPasswordPrompt?
    var passwordPromptQueue: [PendingPasswordPrompt] = []

    init(stashStore: StashStore? = nil) {
        self.stashStore = stashStore ?? StashStore()
        // 调试用：defaults write com.rrzip.mac rrzip.viewMode -string icons
        if let mode = UserDefaults.standard.string(forKey: "rrzip.viewMode"),
           let parsed = ArchiveViewMode(rawValue: mode) {
            viewMode = parsed
        }
        if let mode = UserDefaults.standard.string(forKey: "rrzip.appearance"),
           let parsed = AppearanceMode(rawValue: mode) {
            appearance = parsed
        }
        if let mode = UserDefaults.standard.string(forKey: "rrzip.workspaceMode"),
           let parsed = WorkspaceMode(rawValue: mode) {
            workspaceMode = parsed
        }
        if let key = UserDefaults.standard.string(forKey: "rrzip.sortKey"),
           let parsed = SortKey(rawValue: key) {
            sortKey = parsed
        }
        if UserDefaults.standard.object(forKey: "rrzip.sortAscending") != nil {
            sortAscending = UserDefaults.standard.bool(forKey: "rrzip.sortAscending")
        }
        // 旧版本在这里恢复上次的关键词，可它从来没被写过；真写进去反而更糟：
        // 启动时先带着一个关键词，第一个包打开就被筛成空列表。顺手清掉遗留键。
        UserDefaults.standard.removeObject(forKey: "rrzip.search")
        loadRecentArchives()
    }

    // MARK: - 工作模式
    /// 用户主动展开 / 收起：记下时刻，冷却期内不再自动切换
    func toggleWorkspaceMode() {
        setWorkspaceMode(workspaceMode == .compact ? .full : .compact, manual: true)
    }

    func setWorkspaceMode(_ mode: WorkspaceMode, manual: Bool) {
        if manual { modePinnedAt = Date() }
        guard workspaceMode != mode else { return }
        workspaceMode = mode
    }

    /// 设置页里选工作模式，等于用户手动切换。
    ///
    /// 设置页曾经直接绑 `$model.workspaceMode`：值改了、界面也切换了，
    /// 但 `modePinnedAt` 没更新，冷却期不生效——用户刚在设置里选完完整模式，
    /// 随便拖一下窗口就被自动模式抢回去，看起来像「设置不管用」。
    func selectWorkspaceModeFromSettings(_ mode: WorkspaceMode) {
        setWorkspaceMode(mode, manual: true)
    }

    /// 窗口宽度变化时该不该跟着换模式；nil = 不动。
    ///
    /// 判据是「方向 + 阈值」，不是滞回：同一个 818，往宽拉就展开、往窄拉就收起。
    /// 以前在收起和展开之间留 80pt 滞回，用户从 720 拉到 850 完全没反应，
    /// 体感就是「自动切换坏了」——这已经是第二次因为阈值被抱怨。
    ///
    /// 阈值来自 Layout（由三栏最小宽度推导），不写死。
    /// 手动切过之后 5 分钟内不抢控制权，避免「刚展开又被弹回去」。
    func autoMode(forWidth width: Double, now: Date = Date()) -> WorkspaceMode? {
        let previous = lastAutoWidth
        lastAutoWidth = width
        // 冷却期也要记宽度，否则 5 分钟后的第一帧方向是错的
        guard now.timeIntervalSince(modePinnedAt) > 300 else { return nil }
        // 第一帧没有方向信息，或宽度没变，不做判断
        guard let previous, previous != width else { return nil }

        let edge = Layout.autoCollapseWidth
        if workspaceMode == .compact, width >= edge, width > previous { return .full }
        if workspaceMode == .full, width < edge { return .compact }
        return nil
    }

    // MARK: - 最近打开（首页）

    private func loadRecentArchives() {
        guard let data = UserDefaults.standard.data(forKey: Self.recentKey),
              let list = try? JSONDecoder().decode([RecentArchive].self, from: data)
        else { return }
        recentArchives = list
    }

    /// 打开成功后记一笔；同一个包只保留最新一条
    func recordRecent(_ url: URL) {
        loadRecentArchives()
        var list = recentArchives.filter { $0.path != url.path }
        list.insert(RecentArchive(path: url.path, name: url.lastPathComponent, openedAt: Date()), at: 0)
        recentArchives = Array(list.prefix(8))
        saveRecentArchives()
    }

    func removeRecent(_ item: RecentArchive) {
        loadRecentArchives()
        recentArchives.removeAll { $0.path == item.path }
        saveRecentArchives()
    }

    func clearRecentArchives() {
        recentArchives = []
        saveRecentArchives()
    }

    func saveRecentArchives() {
        guard let data = try? JSONEncoder().encode(recentArchives) else { return }
        UserDefaults.standard.set(data, forKey: Self.recentKey)
    }
}
