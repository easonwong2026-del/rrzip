// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  主界面骨架。子视图按功能拆在 MainToolbar / Chrome / EntryList /
//  DetailPane / SidebarPane 里，这里只留状态与布局。

import AppKit

import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    var model: ArchiveModel
    @State var hover = HoverCoordinator()
    @FocusState var listFocused: Bool
    @FocusState var searchFocused: Bool
    @State var stashTargeted = false
    /// 左右两栏的显隐，跟 viewMode 一样记住用户上次的选择
    @AppStorage("rrzip.showSidebar") var showSidebar = true
    @AppStorage("rrzip.showInspector") var showInspector = true
    /// 窗口变窄自动进简化模式。手动切过之后有冷却期，见 ArchiveModel.autoMode
    @AppStorage("rrzip.autoWorkspaceMode") var autoWorkspaceMode = true
    @State var windowWidth: Double = 1180
    /// 宽度变化的防抖任务：拖动过程中只认最后一次
    @State var autoModeTask: Task<Void, Never>?
    /// 启动阶段先按记住的模式摆好窗口，再让宽度自适应接管，
    /// 否则「上次窗口 1180 宽」会在第一帧把简化模式弹成完整模式
    @State var autoModeReady = false
    /// 首次启动 / 大版本升级时的一屏引导
    @AppStorage("rrzip.welcomeSeenVersion") var welcomeSeenVersion = ""
    @State var showWelcome = false
    /// 密码弹窗的输入框
    @State var passwordInput = ""
    /// 「把选中行滚进视口」的信号计数：只由键盘导航 / 切换布局驱动，鼠标选中不动
    @State var entryRevealTick = 0
    /// 「列表回到顶部」的信号计数：改关键词、进目录、换包时自增
    @State var entryScrollTopTick = 0
    /// 图标网格量出来的宽度，决定一行几列
    @State var gridWidth: Double = 0

    var body: some View {
        @Bindable var model = model
        return shell
            .background(Palette.window)
            // 首页：打开区铺满全窗；已打开归档时打开区只是顶部那一条（见 topChrome）
            .overlay { if model.current == nil { openDropOverlay } }
            .overlay(alignment: .bottom) { noticeBar }
            .overlay(alignment: .bottom) { TaskOverlay(model: model, bottomInset: bottomOverlayInset) }
            .animation(.easeOut(duration: 0.18), value: model.notice)
            .onChange(of: model.notice) { _, newValue in scheduleNoticeClear(newValue) }
            .background(widthReader)
            .onChange(of: windowWidth) { _, width in scheduleModeCheck(width) }
            .preferredColorScheme(model.appearance.scheme)
            // 外层打开区：顶部控制区 / 外围 / 首页其余区域。内容区自己另挂一个 delegate，
            // 更深一层，悬停在列表上时归它；判定都在 DropRouter
            .onDrop(of: dropTypes, delegate: OpenDropDelegate(model: model))
            .task { if AppDelegate.takeStartupTasks() { await runStartupTasks() } }
            .onReceive(NotificationCenter.default.publisher(for: .rrzipFocusSearch)) { notification in
                guard notification.object as? ArchiveModel === model else { return }
                searchFocused = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .rrzipFocusList)) { notification in
                guard notification.object as? ArchiveModel === model else { return }
                // 点中列表行 / 搜索框里按 Esc、Return 之后，键盘交还列表
                searchFocused = false
                listFocused = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .rrzipToggleWorkspaceMode)) { notification in
                guard notification.object as? ArchiveModel === model else { return }
                model.toggleWorkspaceMode()
                applyModeWindowSize()
            }
            // 松手兜底：SwiftUI 不保证投放结束后回调 dropExited，高亮在这里统一清
            .onReceive(NotificationCenter.default.publisher(for: .rrzipDragSessionEnded)) { _ in
                model.clearDropHighlight()
            }
            .onReceive(NotificationCenter.default.publisher(for: .rrzipShowWelcome)) { notification in
                guard notification.object as? ArchiveModel === model else { return }
                showWelcome = true
            }
            .onAppear { layoutWindowOnAppear() }
            .sheet(item: $model.pendingCreate) { pending in
                CreateArchiveSheet(itemCount: pending.items.count) { options in
                    model.pendingCreate = nil
                    // 等 sheet 收完再弹保存面板，两个模态同帧会打架
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        model.finishCreate(options, items: pending.items)
                    }
                } onCancel: {
                    model.pendingCreate = nil
                }
                .preferredColorScheme(model.appearance.scheme)
            }
            .sheet(item: $model.batchRequest) { request in
                BatchSheet(urls: request.urls, mode: request.mode)
                    .preferredColorScheme(model.appearance.scheme)
            }
            .sheet(isPresented: $showWelcome) {
                WelcomeView { remember in
                    if remember { welcomeSeenVersion = WelcomeView.minorVersion(WelcomeView.version) }
                    showWelcome = false
                }
                .preferredColorScheme(model.appearance.scheme)
            }
            .alert("出错了", isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .background(passwordPrompt)
            .background(runningAppPrompt)
    }

    // MARK: 拆出来给类型检查减负

    // body 里原先塞着一百多行启动逻辑和一整个 GeometryReader，CI 的编译器会报
    // "unable to type-check this expression in reasonable time"（本地 6.3.3 不报）。
    // 拆成独立成员后每个表达式的深度都降下来了。

    var shell: some View {
        VStack(spacing: 0) {
            topChrome
            archiveInstallAccessory

            if model.isSwitchingVolume {
                ProgressView("正在读取卷…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let flow = model.installation, model.showsDMGInstallCard {
                DMGInstallView(model: model, flow: flow)
            } else if model.current == nil {
                if let opening = model.openingArchive, let message = model.openingArchiveMessage, model.isLoading {
                    openingCard(opening, message: message)
                } else {
                    HomeView(model: model)
                }
            } else if !model.hasArchiveContents {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.isCompactMode {
                compactWorkspace
            } else {
                // HSplitView 里条件显隐子视图后，理想宽度会算不准，
                // 必须显式把可用宽高喂给它，否则最右一栏会被窗口裁掉
                GeometryReader { proxy in
                    HSplitView {
                        if showSidebar {
                            sidebar
                                .frame(minWidth: Metrics.sidebarMin, idealWidth: 198, maxWidth: 280)
                        }
                        // 尺寸仍显式喂给 HSplitView（包一层投放区不影响它的理想宽度）
                        contentDropZone { entryList }
                            .frame(minWidth: Metrics.contentMin)
                        if showInspector {
                            detailPane
                                .frame(minWidth: Metrics.inspectorMin, idealWidth: 288, maxWidth: 340)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                // GeometryReader 的理想宽度接近 0，会让窗口被挤到最小宽度，补回理想尺寸
                .frame(idealWidth: 1120, idealHeight: 660)
            }

            if model.isStashVisible {
                Hairline()
                stashBar
            }

            Hairline()
            statusBar
        }
        .task(id: "\(model.current?.id.uuidString ?? "")|\(model.selection.count == 1 ? model.selection.first ?? "" : "")") {
            await model.recognizeSelectedApplication()
        }
    }

    private func openingCard(_ archive: URL, message: String) -> some View {
        VStack(spacing: Space.xl) {
            ProgressView().controlSize(.small)
            Text(archive.lastPathComponent).font(TypeScale.display).multilineTextAlignment(.center)
            Text(message)
                .font(TypeScale.label).foregroundStyle(.secondary)
        }
        .padding(Space.xxxl)
        .frame(maxWidth: Metrics.installCardWidth)
        .cardSurface()
        .padding(Space.xxxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder var archiveInstallAccessory: some View {
        if let flow = model.installation {
            if case .zip(let candidate) = flow.content, !flow.bannerDismissed {
                ZipInstallBanner(model: model, flow: flow, candidate: candidate)
            } else if flow.canReturnToCard, !model.isSwitchingVolume {
                Button("返回安装卡片") { model.returnToInstallCard() }
                    .buttonStyle(.borderless)
                    .font(TypeScale.bodySmall)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Metrics.gutter)
                    .padding(.vertical, Space.s)
            }
        }
    }

    var runningAppPrompt: some View {
        let flow = model.activeInstallation
        let name = flow?.runningAppName
        return Color.clear.alert("\(name ?? "") 正在运行", isPresented: Binding(
            get: { name != nil && flow?.runningAppName == name },
            set: { if !$0 { flow?.answerRunningApp(false) } }
        ), presenting: name) { _ in
            Button("退出并继续安装") { flow?.answerRunningApp(true) }
            Button("取消", role: .cancel) { flow?.answerRunningApp(false) }
        } message: { name in
            Text("请保存「\(name)」中的工作。rrzip 会请求该应用正常退出。")
        }
    }

    /// 工具栏 + 面包屑。已打开归档时这两条就是「打开区」的锚点：外部文件拖到顶部或
    /// 外围（目录栏 / 详情栏 / 状态栏）都只高亮这一条，不遮内容区
    var topChrome: some View {
        VStack(spacing: 0) {
            toolbar
            Hairline()
            breadcrumbBar
            Hairline()
        }
        .overlay(alignment: .top) {
            if model.current != nil { openDropOverlay }
        }
    }

    /// 底部浮层（一次性提示、任务进度卡）距窗口底部的距离。
    /// 以前两处各写一个 44，结果都正好压住选中操作条；收成一份就不会再飘。
    var bottomOverlayInset: CGFloat {
        Metrics.statusHeight + Space.l + (model.selection.isEmpty ? 0 : Metrics.flowBarHeight)
    }

    /// 量一次窗口宽度：简化 / 完整模式的自动切换只看它，不猜窗口尺寸
    var widthReader: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { windowWidth = proxy.size.width }
                .onChange(of: proxy.size.width) { _, width in windowWidth = width }
        }
    }

    /// 加密包的密码询问。用 SwiftUI alert 而不是 NSAlert.runModal：
    /// 后者在 async 上下文里会跑嵌套 runloop，偶尔根本不显示。
    /// 挂到 background 的隐藏视图上：同一个视图链上两个 .alert 只会生效一个，
    /// 「出错了」那个会把这个吃掉。
    var passwordPrompt: some View {
        let request = model.passwordRequest
        return Color.clear
            .alert(request?.isRetry == true ? "密码不正确" : "该压缩包已加密",
                   isPresented: Binding(
                    get: { request != nil && model.passwordRequest?.id == request?.id },
                    set: { presented in
                        if !presented, let request { model.submitPassword(nil, requestID: request.id) }
                    }
                   ), presenting: request) { item in
                SecureField("密码", text: $passwordInput)
                Button("解锁") {
                    let value = passwordInput
                    passwordInput = ""
                    model.submitPassword(value.isEmpty ? nil : value, requestID: item.id)
                }
                Button("取消", role: .cancel) {
                    passwordInput = ""
                    model.submitPassword(nil, requestID: item.id)
                }
            } message: { item in
                Text("\(item.archive.lastPathComponent)\n输入密码后即可浏览与解压。")
            }
            .id(request?.id)
            .onChange(of: request?.id) { _, _ in passwordInput = "" }
    }

    func scheduleNoticeClear(_ newValue: String?) {
        guard let newValue else { return }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            // 期间又来了新提示就别清，让新提示自己走完
            if model.notice == newValue { model.notice = nil }
        }
    }

    func scheduleModeCheck(_ width: Double) {
        guard autoModeReady, autoWorkspaceMode else { return }
        // 拖动窗口时宽度是连续变化的，合并 100ms 再判定，
        // 否则会在阈值附近反复切模式
        autoModeTask?.cancel()
        autoModeTask = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            guard let next = model.autoMode(forWidth: width) else { return }
            model.setWorkspaceMode(next, manual: false)
        }
    }

    // MARK: 窗口尺寸

    // 拖放：`performDrop` 的执行体已下沉到 `ArchiveModel.handleOpenDrop`（单文件打开、多文件批量）；
    // 这里不再持有拖放状态，分区与高亮见 `DropRouter.swift`。

    func layoutWindowOnAppear() {
        // 首帧按当前模式给窗口尺寸：简化模式退回 720 宽，完整模式补回 1180。
        // 摆好之后再让宽度自适应接管，避免两者抢着改窗口。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            defer {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    autoModeReady = true
                }
            }
            guard let window = AppDelegate.window(for: model), window.frame.width > 400 else { return }
            let compact = model.isCompactMode
            // 最小尺寸与模式解耦：完整模式也允许缩到简化尺寸。
            // 旧版在这里把完整模式锁到 1020 宽，而自动收起判据是 < 760，
            // 窗口根本窄不下去，那条分支一整版都没被触发过。
            window.minSize = NSSize(width: Layout.minWindowWidth,
                                   height: Layout.minWindowHeight)
            var frame = window.frame
            if compact {
                // 上次在完整模式留下的宽窗口，进简化模式后收回来
                guard frame.width > 1100 else { return }
                frame.origin.y += frame.height - 520
                frame.size = NSSize(width: 720, height: 520)
            } else {
                guard frame.width < 1100 else { return }
                frame.origin.y += frame.height - 720
                frame.size = NSSize(width: 1180, height: 720)
            }
            window.setFrame(frame, display: true, animate: false)
        }

        // 首次启动（或版本变了）弹一屏说明；等窗口摆好再出，避免和首帧抢
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
#if DEBUG
            if UserDefaults.standard.bool(forKey: "rrzip.showWelcome") {
                UserDefaults.standard.set(false, forKey: "rrzip.showWelcome")
                showWelcome = true
                return
            }
#endif
            guard WelcomeView.minorVersion(welcomeSeenVersion)
                    != WelcomeView.minorVersion(WelcomeView.version),
                  AppDelegate.claimStartupWelcome() else { return }
            showWelcome = true
        }
    }

    func runStartupTasks() async {
#if DEBUG
        // 排查用：把启动参数落一份，确认 --settings 这类调试开关有没有进来
        try? CommandLine.arguments.joined(separator: " ")
            .write(toFile: "/tmp/rrzip-argv.txt", atomically: true, encoding: .utf8)
        // 本机冒烟：N 秒后走一次真正的退出流程（NSApp.terminate → delegate），
        // 用来验 applicationShouldTerminate 与「等待任务收尾再退出」的接线。
        // 必须用 Timer 而不是 DispatchQueue.main.asyncAfter：从主队列的 block 里
        // 调 terminate 时，AppKit 会在同一个 block 里等 reply，主队列被自己堵住，
        // 之后的 reply 永远发不出去——表现就是应用卡在退出确认之后不动。
        if let seconds = UserDefaults.standard.object(forKey: "rrzip.smokeQuitAfter") as? Double {
            let deadline = Date().addingTimeInterval(max(0.5, seconds))
            Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
                guard Date() >= deadline else { return }
                timer.invalidate()
                // 必须在 runloop 回调里同步调用（这里就在主线程），
                // 不能包一层 Task 或 dispatch：terminate 会占住主线程等 reply，
                // 从主 actor 任务里发出去，reply 那个任务永远排不上，等于自己锁死。
                MainActor.assumeIsolated { NSApp.terminate(nil) }
            }
        }
        // 本机冒烟：启动即压一个目录，用来验证「等待任务收尾再退出」
        if let path = UserDefaults.standard.string(forKey: "rrzip.smokeCompress"), !path.isEmpty {
            model.quickCompress([URL(fileURLWithPath: path)])
        }
        // 便于截图/调试：--icons 初始图标视图，--search xxx 预填搜索
        if CommandLine.arguments.contains("--icons") { model.viewMode = .icons }
        // 便于截图：--compact / --full 指定起始工作模式
        if CommandLine.arguments.contains("--compact") { model.setWorkspaceMode(.compact, manual: false) }
        if CommandLine.arguments.contains("--full") { model.setWorkspaceMode(.full, manual: false) }
        // 便于截图：--settings 直接打开设置窗口
        // （`open --args` 在本机不传参，所以同时支持 defaults 开关）
        if CommandLine.arguments.contains("--settings")
            || UserDefaults.standard.bool(forKey: "rrzip.openSettings") {
            UserDefaults.standard.set(false, forKey: "rrzip.openSettings")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                NSApp.activate(ignoringOtherApps: true)
                // 先把菜单结构写出来，便于确认「设置…」到底在不在
                let dump = (NSApp.mainMenu?.items ?? []).map { item in
                    "\(item.title) -> " + (item.submenu?.items.map(\.title).joined(separator: " | ") ?? "")
                }.joined(separator: "\n")
                try? dump.write(toFile: "/tmp/rrzip-menu.txt", atomically: true, encoding: .utf8)

                var opened = false
                for menu in NSApp.mainMenu?.items ?? [] {
                    guard let submenu = menu.submenu,
                          let item = submenu.items.first(where: {
                              $0.title.contains("设置") || $0.title.contains("Settings")
                          }),
                          let action = item.action else { continue }
                    NSApp.sendAction(action, to: item.target, from: item)
                    opened = true
                    break
                }
                if !opened {
                    _ = NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            }
        }
        if let i = CommandLine.arguments.firstIndex(of: "--search"), i + 1 < CommandLine.arguments.count {
            model.searchText = CommandLine.arguments[i + 1]
        }
#endif
#if DEBUG
        // 调试用：defaults write com.rrzip.mac rrzip.batchFiles "a.zip,b.zip"
        if let paths = UserDefaults.standard.string(forKey: "rrzip.batchFiles") {
            let urls = paths.split(separator: ",")
                .map { URL(fileURLWithPath: String($0)) }
                .filter { FileManager.default.fileExists(atPath: $0.path) }
            if !urls.isEmpty {
                let mode: BatchRunner.Mode =
                    UserDefaults.standard.string(forKey: "rrzip.batchMode") == "verify" ? .verify : .extract
                model.batchRequest = BatchRequest(urls: urls, mode: mode)
            }
        }
#endif
        // 支持 `open -a rrzip xxx.zip` 以及命令行直接传路径。
        // 判定走 OpenGate，改过名的包从命令行打开也要能认出来。
        let archives = CommandLine.arguments.dropFirst()
            .filter { !$0.hasPrefix("-") }
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) && ContainerGate.canOpen($0) }
        AppDelegate.open(archives, preferred: model.sessionID)
        // 调试用：跳进某个包内目录（也支持 defaults write com.rrzip.mac rrzip.goto）
#if DEBUG
        let goto = CommandLine.arguments.firstIndex(of: "--goto").flatMap { index in
            index + 1 < CommandLine.arguments.count ? CommandLine.arguments[index + 1] : nil
        } ?? UserDefaults.standard.string(forKey: "rrzip.goto")
        if let goto, !goto.isEmpty {
            var waited = 0
            while model.current == nil && waited < 40 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                waited += 1
            }
            model.jump(to: goto)
        }
#endif
        // 调试用：直接弹系统快速查看面板
#if DEBUG
        if UserDefaults.standard.bool(forKey: "rrzip.demoQuickLook") {
            var waited = 0
            while model.displayEntries.isEmpty && waited < 40 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                waited += 1
            }
            if let first = model.displayEntries.first(where: { !$0.isDirectory }) {
                model.selection = [first.id]
                try? await Task.sleep(nanoseconds: 300_000_000)
                QuickLookController.shared.toggle(entry: first, model: model)
            }
        }
#endif
#if DEBUG
        // 调试用：选中指定条目，便于核对右侧预览
        // defaults write com.rrzip.mac rrzip.select "封面.jpg"
        if let wanted = UserDefaults.standard.string(forKey: "rrzip.select"), !wanted.isEmpty {
            var waited = 0
            while model.displayEntries.isEmpty && waited < 40 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                waited += 1
            }
            if let match = model.displayEntries.first(where: { $0.name == wanted })
                ?? model.displayEntries.first(where: { $0.name.contains(wanted) }) {
                model.select(match)
            }
        }
#endif
        // 调试用：把前几个文件放进暂存区，便于截图核对
#if DEBUG
        if UserDefaults.standard.bool(forKey: "rrzip.demoStash") {
            var waited = 0
            while model.displayEntries.isEmpty && waited < 40 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                waited += 1
            }
            let targets = model.displayEntries.filter { !$0.isDirectory }.prefix(3)
            model.selection = Set(targets.map(\.id))
            model.addSelectionToStash()
        }
#endif
        // 调试用：--demo-hover 等条目读完弹一次悬停卡片，便于截图核对
#if DEBUG
        if CommandLine.arguments.contains("--demo-hover") || UserDefaults.standard.bool(forKey: "rrzip.demoHover") {
            var waited = 0
            while model.displayEntries.isEmpty && waited < 40 {
                try? await Task.sleep(nanoseconds: 150_000_000)
                waited += 1
            }
            if let first = model.displayEntries.first(where: { !$0.isDirectory }) {
                try? await Task.sleep(nanoseconds: 400_000_000)
                hover.begin(first, model: model, at: NSPoint(x: 700, y: 620))
            }
        }
#endif
    }

    // MARK: 窗口尺寸

    /// 手动切换模式时同步窗口尺寸：展开给工作台尺寸，收起给小窗尺寸。
    /// 顶边保持不动，避免窗口在屏幕上跳。
    func applyModeWindowSize() {
        guard let window = AppDelegate.window(for: model) else { return }
        let compact = model.isCompactMode
        // 下限恒定，不随模式抬高；抬高就等于禁止用户把完整模式拉窄到自动收起阈值以下
        window.minSize = NSSize(width: Layout.minWindowWidth,
                               height: Layout.minWindowHeight)
        var frame = window.frame
        let target = compact
            ? NSSize(width: 720, height: 520)
            : NSSize(width: max(frame.width, 1180), height: max(frame.height, 720))
        frame.origin.y += frame.height - target.height
        frame.size = target
        window.setFrame(frame, display: true, animate: true)
    }

}
