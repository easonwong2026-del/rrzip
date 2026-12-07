// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  拖入分区：路由（哪一块 → 做什么）、内部令牌不接管、悬停高亮的点亮与复位、
//  松手后的拒绝 / 确认 / 写入。
//
//  路由与文案是纯逻辑，直接构造输入逐条断言；高亮与松手走真实的
//  ArchiveModel.dropEntered / performDrop → requestInPlaceAdd → 7zz，
//  拿字节、launchLog 与列表结果说话。
//

import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

func runDropRouterTests() {
    testDropRouterRoutes()
    testDropContentForms()
    testDropCapsuleTexts()
    testDropHighlightState()
    MainActor.assumeIsolated {
        testInternalTokenNeverHighlightsOrTakesOver()
        testOpenZoneStillOpensAndBatches()
        testRejectedDropLeavesArchiveUntouched()
        testDroppedFilesJoinCurrentFolder()
        testDroppedSameNameAsksBeforeOverwriting()
        testReleaseClearsBothZones()
    }
}

// MARK: - 脚手架

private var fm: FileManager { FileManager.default }

private func workDir(_ label: String) -> URL {
    let url = fm.temporaryDirectory
        .appendingPathComponent("rrzip-droprouter-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to url: URL) throws {
    try Data(text.utf8).write(to: url)
}

private func bytes(_ url: URL) -> Data {
    (try? Data(contentsOf: url)) ?? Data()
}

/// 只带 `public.file-url` 数据表示的 provider（访达拖文件进来的那种桥接）
private func fileURLProvider(_ url: URL) -> NSItemProvider {
    let provider = NSItemProvider()
    provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
        completion(url.dataRepresentation, nil)
        return nil
    }
    return provider
}

/// 只带令牌数据表示的 provider（本应用拖出条目时 drop 侧拿到的那种）
private func tokenProvider(_ token: String) -> NSItemProvider {
    let provider = NSItemProvider()
    provider.registerDataRepresentation(
        forTypeIdentifier: EntryDrag.tokenPasteboardType.rawValue, visibility: .all
    ) { completion in
        completion(Data(token.utf8), nil)
        return nil
    }
    return provider
}

/// 同一个 provider 既带令牌又带文件 URL（伪造 / 混入）
private func forgedProvider(url: URL, token: String) -> NSItemProvider {
    let provider = NSItemProvider()
    let file = url.dataRepresentation
    provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
        completion(file, nil)
        return nil
    }
    let tokenData = Data(token.utf8)
    provider.registerDataRepresentation(
        forTypeIdentifier: EntryDrag.tokenPasteboardType.rawValue, visibility: .all
    ) { completion in
        completion(tokenData, nil)
        return nil
    }
    return provider
}

/// 既没有令牌也没有文件 URL（比如一段文本）
private func textProvider() -> NSItemProvider {
    let provider = NSItemProvider()
    provider.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
        completion(Data("hi".utf8), nil)
        return nil
    }
    return provider
}

/// 记录 `load*` 发起时刻的 provider：读在什么时候发起、发起了几次（真正的读取交给 super）
private final class RecordingProvider: NSItemProvider {
    private let lock = NSLock()
    private var recorded: [[String]] = []

    init(fileURL: URL? = nil, token: String? = nil) {
        super.init()
        if let fileURL {
            let data = fileURL.dataRepresentation
            registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
        }
        if let token {
            let data = Data(token.utf8)
            registerDataRepresentation(forTypeIdentifier: EntryDrag.tokenPasteboardType.rawValue, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
        }
    }

    /// 发起过的读取，按顺序：`data:<类型>`
    var loads: [String] {
        lock.lock(); defer { lock.unlock() }
        return recorded.map { $0.first ?? "" }
    }

    override func loadDataRepresentation(forTypeIdentifier dataTypeIdentifier: String,
                                          completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void) -> Progress {
        lock.lock()
        recorded.append(["data:\(dataTypeIdentifier)"])
        lock.unlock()
        return super.loadDataRepresentation(forTypeIdentifier: dataTypeIdentifier, completionHandler: completionHandler)
    }
}

/// 打开一个不需要密码的包
@MainActor
private func openModel(_ archive: URL, label: String) -> ArchiveModel? {
    let model = ArchiveModel()
    model.open(url: archive)
    guard waitUntil(20, { model.current?.archive == archive && !model.isLoading }) else {
        expect(false, "\(label) 归档没打开", model.errorMessage ?? model.status)
        return nil
    }
    return model
}

/// 打开加密样例并输入密码（打开时会弹密码框）
@MainActor
private func openEncryptedModel(_ archive: URL, password: String, label: String) -> ArchiveModel? {
    let model = ArchiveModel()
    model.open(url: archive)
    guard waitUntil(20, { model.passwordRequest != nil }), let request = model.passwordRequest else {
        expect(false, "\(label) 弹出密码提示", model.errorMessage ?? model.status)
        return nil
    }
    model.submitPassword(password, requestID: request.id)
    guard waitUntil(20, { model.current?.archive == archive && !model.isLoading }) else {
        expect(false, "\(label) 输入密码后打开", model.errorMessage ?? model.status)
        return nil
    }
    return model
}

/// 等 performAdd 收尾：账本清空、忙碌结束
@MainActor
private func waitAddFinished(_ model: ArchiveModel) -> Bool {
    waitUntil(120, { FormalWriteLedger.shared.isEmpty && !model.isEditingArchive && !model.isLoading })
}

/// 拖入松手之前：清掉上一轮的完成 / 失败信号
@MainActor
private func clearDropSignals(_ model: ArchiveModel) {
    model.notice = nil
    model.errorMessage = nil
}

/// 拖入松手之后的收尾。文件 URL 是异步读回来的，小文件的写入可能在两次轮询之间就跑完：
/// 直接等「账本为空」会在开始前就返回，直接等「正在写」又会错过。所以等完成信号
///（已加入 / 被拒都写 notice，失败写 errorMessage）出现，再等账本清空、列表重读完成。
@MainActor
private func waitDroppedAddFinished(_ model: ArchiveModel) -> Bool {
    guard waitUntil(20, { model.notice != nil || model.errorMessage != nil }) else { return false }
    return waitAddFinished(model)
}

/// 复制一份样例包到独立目录，测试可以随便改
private func copyFixture(_ name: String, to work: URL, as newName: String) -> URL? {
    let source = fixtures.appendingPathComponent(name)
    guard fm.fileExists(atPath: source.path) else { return nil }
    let target = work.appendingPathComponent(newName)
    try? fm.copyItem(at: source, to: target)
    return target
}

/// 造一个 zip：若干文件 + 一个内嵌 zip（嵌套包用）
private func makeSeedArchive(at url: URL) throws {
    let src = workDir("seed-src")
    try write("seed\n", to: src.appendingPathComponent("seed.txt"))
    try write("inner\n", to: src.appendingPathComponent("inner.txt"))
    let inner = src.appendingPathComponent("inner.zip")
    try SevenZip.create(at: inner, from: [src.appendingPathComponent("inner.txt")], format: "zip",
                        password: nil, volume: nil)
    try SevenZip.create(at: url, from: [src.appendingPathComponent("seed.txt"), inner], format: "zip",
                        password: nil, volume: nil)
    try? fm.removeItem(at: src)
}

// MARK: - 路由：逐块断言

/// 四类内容区形态 + 顶部区 + 外围 + 首页 + 暂存条，外部文件 / 内部令牌 / 伪造 / 非文件逐点断言
private func testDropRouterRoutes() {
    print("拖入分区 · 路由")
    let file = URL(fileURLWithPath: "/tmp/droprouter-a.txt")
    let external = fileURLProvider(file)
    let token = tokenProvider("00000000-0000-0000-0000-000000000001")
    let forged = forgedProvider(url: file, token: "00000000-0000-0000-0000-000000000002")
    let text = textProvider()
    func route(_ region: DropRegion, _ hasArchive: Bool, _ providers: [NSItemProvider]) -> DropRoute {
        DropRouter.route(region: region, hasArchive: hasArchive, providers: providers)
    }

    // 已打开归档：四种内容区形态都是「加入当前压缩包」
    for form in DropContentForm.allCases {
        let region = DropRegion.entryContent(form)
        expect(route(region, true, [external]) == .addHere,
               "内容区（\(form)）+ 外部文件 → 加入当前压缩包")
        expect(route(region, true, [external, fileURLProvider(URL(fileURLWithPath: "/tmp/b"))]) == .addHere,
               "内容区（\(form)）+ 多个外部文件 → 加入当前压缩包（不再误进批量面板）")
        expect(route(region, true, [token]) == .ignore,
               "内容区（\(form)）+ 内部令牌 → 不接管")
        expect(route(region, false, [external]) == .ignore,
               "内容区（\(form)）但没有归档 → 不接管（首页没有内容区）")
    }
    // 顶部控制区 + 外围（目录栏 / 详情栏 / 状态栏）：维持打开 / 批量
    expect(route(.chrome, true, [external]) == .openAsArchive, "顶部区 / 外围 + 外部文件 → 打开 / 批量")
    expect(route(.chrome, true, [token]) == .ignore, "顶部区 / 外围 + 内部令牌 → 不接管")
    expect(route(.chrome, true, []) == .ignore, "顶部区 + 空 provider → 不接管")
    expect(route(.chrome, true, [text]) == .ignore, "顶部区 + 非文件 → 不接")
    // 首页
    expect(route(.home, false, [external]) == .openAsArchive, "首页其余区域 + 外部文件 → 打开 / 批量（维持现有）")
    expect(route(.home, false, [token]) == .ignore, "首页其余区域 + 内部令牌 → 忽略（不触发压缩、不高亮）")
    expect(route(.home, false, []) == .ignore, "首页 + 空 provider → 不接")
    expect(route(.quickCompress, false, [external]) == .quickCompress, "首页快速压缩区 + 外部文件 → 快速压缩")
    expect(route(.quickCompress, false, [token]) == .ignore, "快速压缩区 + 内部令牌 → 忽略")
    expect(route(.quickCompress, false, [text]) == .ignore, "快速压缩区 + 非文件 → 不接")
    // 暂存条：只认令牌；外部文件透传到外层打开区
    expect(route(.stashBar, true, [token]) == .stash, "暂存条 + 内部令牌 → 入暂存")
    expect(route(.stashBar, true, [external]) == .openAsArchive,
           "暂存条 + 外部文件 → 透传到外层打开区（不吞、不误加入当前包）")
    expect(route(.stashBar, false, [external]) == .openAsArchive, "首页暂存条 + 外部文件 → 透传打开区")
    expect(route(.stashBar, true, []) == .ignore, "暂存条 + 空 → 不接")
    // 令牌优先：带令牌的 provider 即便同时声明文件 URL，或与外部文件混在一起，也整次按内部拖拽处理
    expect(route(.entryContent(.list), true, [forged]) == .ignore, "内容区 + 令牌兼 URL → 内部拖拽，不接管")
    expect(route(.chrome, true, [forged]) == .ignore, "顶部区 + 令牌兼 URL → 内部拖拽，不接管")
    expect(route(.entryContent(.list), true, [external, token]) == .ignore,
           "外部文件混着内部条目 → 整次按内部拖拽，不接管")
    expect(route(.entryContent(.list), true, [text]) == .ignore, "内容区 + 非文件 → 不接")
    expect(route(.entryContent(.list), true, []) == .ignore, "内容区 + 空 provider → 不接")
    // 同步判定与路由口径一致
    expect(DropRouter.hasInternalToken([token, forged]) && !DropRouter.hasInternalToken([external, text]),
           "hasInternalToken：只认令牌类型声明")
    expect(DropRouter.hasFileURL([external, forged]) && !DropRouter.hasFileURL([token, text]),
           "hasFileURL：只认 public.file-url")
    // 分区归属：内容区与打开区各管各的，快速压缩区 / 暂存条是它们自己的 onDrop
    expect(DropRegion.entryContent(.icons).highlightZone == .content && DropRegion.chrome.highlightZone == .open
           && DropRegion.home.highlightZone == .open, "内容区归 content，顶部 / 外围 / 首页归 open")
    expect(DropRegion.quickCompress.highlightZone == nil && DropRegion.stashBar.highlightZone == nil,
           "快速压缩区 / 暂存条不归这两块 delegate")
}

/// `entryList` 的四种形态：与视图的分支一致，投放语义相同
private func testDropContentForms() {
    print("拖入分区 · 内容区形态")
    func form(compact: Bool = false, searching: Bool = false, mode: ArchiveViewMode = .list,
              empty: Bool = false) -> DropContentForm {
        DropRouter.contentForm(isCompact: compact, isSearching: searching, viewMode: mode, isEmpty: empty)
    }
    expect(form() == .list, "完整模式列表 → list")
    expect(form(mode: .icons) == .icons, "完整模式图标 → icons")
    expect(form(mode: .columns) == .columns, "完整模式分栏 → columns")
    expect(form(compact: true, mode: .icons) == .list, "简化模式固定列表（图标 / 分栏留给工作台）")
    expect(form(compact: true, mode: .columns) == .list, "简化模式 + 分栏设置 → list")
    expect(form(compact: true, searching: true) == .list, "简化模式搜索 → list")
    expect(form(searching: true, mode: .columns) == .list, "分栏 + 搜索态 → 退回列表")
    expect(form(empty: true) == .empty, "空目录 → empty")
    expect(form(mode: .icons, empty: true) == .empty, "图标视图的空目录 → empty")
    expect(form(mode: .columns, empty: true) == .empty, "分栏视图的空目录 → empty")
    expect(form(searching: true, empty: true) == .empty, "搜索无结果 → empty")
}

/// 悬停胶囊文案：根目录 / 子目录 / 搜索态 / 拒绝 / 打开区；dropUpdated 的结论
private func testDropCapsuleTexts() {
    print("拖入分区 · 悬停文案")
    let root = DropRouter.addCapsule(archive: "demo.zip", prefix: "", isSearching: false)
    expect(root.style == .brand && root.symbol == DropRouter.addSymbol, "可加入态：品牌色 + 加入图标")
    expect(root.title == "松手加入 demo.zip", "根目录：只写包名", root.title)
    expect(root.hint == "拖到顶部工具栏可作为新归档打开", "次级小字提醒切包通道")
    expect(DropRouter.addCapsule(archive: "demo.zip", prefix: "docs/", isSearching: false).title
           == "松手加入 demo.zip → docs/", "子目录：写出落点 docs/")
    expect(DropRouter.addCapsule(archive: "demo.zip", prefix: "docs/图片/", isSearching: false).title
           == "松手加入 demo.zip → docs/图片/", "多级子目录：写出完整落点")
    expect(DropRouter.addCapsule(archive: "demo.zip", prefix: "", isSearching: true).title
           == "松手加入 demo.zip → 根目录", "搜索态根目录：也写出「→ 根目录」（列表是跨层扁平结果）")
    expect(DropRouter.addCapsule(archive: "demo.zip", prefix: "docs/", isSearching: true).title
           == "松手加入 demo.zip → docs/", "搜索态子目录：写出真实落点")

    let rejected = DropHighlight.rejected("RAR 不支持原地添加").capsule
    expect(rejected.style == .neutral && rejected.symbol == DropRouter.rejectedSymbol,
           "不可加入态：中性语义色（不用品牌青绿）")
    expect(rejected.title == "RAR 不支持原地添加" && rejected.hint == nil, "不可加入态：只写原因")
    let rejectedHighlight = DropHighlight.addHere(archive: "a.zip", prefix: "", isSearching: false)
    expect(rejectedHighlight.capsule.title == "松手加入 a.zip", "addHere 高亮 → 胶囊文案")

    expect(DropRouter.openCapsule(hasArchive: true).title == "松开以打开新归档", "已打开归档：打开区说清是「新归档」")
    expect(DropRouter.openCapsule(hasArchive: false).title == "松开即可打开", "首页：维持「松开即可打开」")
    expect(DropRouter.openCapsule(hasArchive: true).style == .brand, "打开区用品牌色")

    expect(DropRouter.verdict(contentHighlight: .addHere(archive: "a", prefix: "", isSearching: false)) == .copy,
           "可加入 → dropUpdated 给 copy")
    expect(DropRouter.verdict(contentHighlight: .rejected("x")) == .forbidden,
           "不可加入 → dropUpdated 给 forbidden（系统禁止光标）")
    expect(DropRouter.verdict(contentHighlight: nil) == .cancel, "没接 → dropUpdated 给 cancel")

    // 门禁结论 → 高亮
    let allowed = DropRouter.contentHighlight(route: .addHere, gate: .allowed(sevenZipType: "zip"),
                                              archive: "a.zip", prefix: "p/", isSearching: false)
    expect(allowed == .addHere(archive: "a.zip", prefix: "p/", isSearching: false), "门禁放行 → addHere")
    let rejectedRoute = DropRouter.contentHighlight(route: .addHere,
                                                    gate: .rejected(.locked), archive: "a.zip", prefix: "", isSearching: false)
    expect(rejectedRoute == .rejected(InPlaceEditGate.Rejection.locked.reason), "门禁拒绝 → rejected（带原因短句）")
    expect(DropRouter.contentHighlight(route: .openAsArchive, gate: .allowed(sevenZipType: "zip"),
                                       archive: "a", prefix: "", isSearching: false) == nil,
           "不是 addHere 的路由不产生内容区高亮")
    expect(DropRouter.contentHighlight(route: .ignore, gate: .rejected(.nested),
                                       archive: "a", prefix: "", isSearching: false) == nil,
           "不接管的路由不产生高亮（内部令牌不会点亮拒绝态）")
}

/// 高亮状态各管各的：退出只清自己那一块，进 / 出顺序不会互相抹掉
private func testDropHighlightState() {
    print("拖入分区 · 高亮状态")
    var state = DropHighlightState()
    expect(state.content == nil && !state.isOpenTargeted, "初始：两块都不高亮")
    state.content = .addHere(archive: "a.zip", prefix: "", isSearching: false)
    state.exit(.open)
    expect(state.content != nil && !state.isOpenTargeted, "打开区退出不抹内容区的高亮")
    state.isOpenTargeted = true
    state.exit(.content)
    expect(state.content == nil && state.isOpenTargeted, "内容区退出不抹打开区的高亮")
    state.content = .rejected("x")
    state.exit(.content)
    expect(state.content == nil, "拒绝态退出后复位")
    state.exit(.open)
    expect(state == DropHighlightState(), "两块都退出 → 回到初始")
}

// MARK: - 内部令牌：不高亮、不接管

/// 真实令牌 + 真实模型：四种内容区形态与顶部区、首页都不点亮；松手返回 false，一个读取都不发起
@MainActor
private func testInternalTokenNeverHighlightsOrTakesOver() {
    print("拖入分区 · 内部令牌不高亮、不接管")
    ScratchUsage.shared.reset()
    guard let (model, _, entry, _) = openHelloZip(label: "内部令牌") else { return }
    guard let source = model.makePayloadSource() else {
        expect(false, "装配拖拽（拿一个活令牌）")
        return
    }
    let token = EntryDrag.beginDrag(
        EntryDrag.DraggedEntry(archive: source.frame.archive, path: entry.path, size: entry.size, kind: entry.kind)
    )
    defer { EntryDrag.endDrag(token) }
    let provider = RecordingProvider(token: token)
    let stale = RecordingProvider(token: "00000000-0000-0000-0000-000000000000")
    SevenZip.clearLaunchLog()

    for form in DropContentForm.allCases {
        model.dropEntered(region: .entryContent(form), providers: [provider])
        expect(model.dropHighlight.content == nil, "内容区（\(form)）+ 内部令牌：不高亮")
        expect(DropRouter.verdict(contentHighlight: model.dropHighlight.content) == .cancel,
               "内容区（\(form)）+ 内部令牌：dropUpdated 给 cancel")
        expect(model.dropHighlight == DropHighlightState(), "内容区（\(form)）+ 内部令牌：打开区也不亮")
    }
    model.dropEntered(region: .chrome, providers: [provider])
    expect(!model.dropHighlight.isOpenTargeted, "顶部区 / 外围 + 内部令牌：不亮打开区")
    expect(!model.performDrop(region: .chrome, providers: [provider]), "顶部区 + 内部令牌松手：不接管（返回 false）")

    model.dropEntered(region: .entryContent(.list), providers: [provider, stale])
    expect(model.dropHighlight.content == nil, "过期令牌混着活令牌：仍按内部拖拽，不高亮")
    expect(!model.performDrop(region: .entryContent(.list), providers: [provider, stale]),
           "内容区 + 内部令牌松手：不接管（返回 false）")
    expect(model.dropHighlight.content == nil, "松手后高亮仍是复位")
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    expect(provider.loads.isEmpty && stale.loads.isEmpty,
           "一个读取都不发起（不兑现承诺、不读 URL）", "\(provider.loads) / \(stale.loads)")
    expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0,
           "不解压")
    expect(SevenZip.launchLog.isEmpty && FormalWriteLedger.shared.isEmpty, "不启动 7zz、不登记")
    expect(model.stash.isEmpty, "没经过暂存条就不会入暂存")

    // 首页 + 内部令牌：不亮、不接管
    let home = ArchiveModel()
    home.dropEntered(region: .home, providers: [provider])
    expect(!home.dropHighlight.isOpenTargeted, "首页 + 内部令牌：不亮")
    expect(!home.performDrop(region: .home, providers: [provider]), "首页 + 内部令牌松手：不接管")
    expect(home.current == nil && home.batchRequest == nil && home.pendingCreate == nil,
           "首页 + 内部令牌：不打开、不进批量、不压缩")

    // 暂存条仍按令牌收（维持现有）：路由与 EntryDrag.stashAccepts 口径一致
    expect(DropRouter.route(region: .stashBar, hasArchive: true, providers: [provider]) == .stash,
           "暂存条 + 内部令牌 → 入暂存（维持现有）")
    expect(EntryDrag.stashAccepts([provider]), "与 stashAccepts 的同步判定一致")
}

// MARK: - 打开区：维持打开 / 批量

/// 首页拖入 zip → 打开；多文件 → 批量面板；已打开归档时拖到顶部区 → 切到新包，原包不变；
/// 顶部区高亮点亮与复位
@MainActor
private func testOpenZoneStillOpensAndBatches() {
    print("拖入分区 · 顶部区 / 首页维持打开与批量")
    ScratchUsage.shared.reset()
    let work = workDir("open")
    defer { try? fm.removeItem(at: work) }
    guard let a = copyFixture("basic.zip", to: work, as: "a.zip"),
          let b = copyFixture("basic.zip", to: work, as: "b.zip") else {
        expect(false, "样例包复制成功")
        return
    }
    let plain = work.appendingPathComponent("plain.txt")
    try? write("plain\n", to: plain)

    // 首页：单文件打开
    let home = ArchiveModel()
    home.dropEntered(region: .home, providers: [fileURLProvider(b)])
    expect(home.dropHighlight.isOpenTargeted && home.dropHighlight.content == nil, "首页拖入：点亮全窗打开区")
    expect(DropRouter.openCapsule(hasArchive: home.current != nil).title == "松开即可打开", "首页文案")
    expect(home.performDrop(region: .home, providers: [fileURLProvider(b)]), "首页松手：接下")
    expect(!home.dropHighlight.isOpenTargeted, "松手后打开区复位")
    expect(waitUntil(20, { home.current?.archive == b }), "首页拖入 zip → 打开", home.status)
    home.dropExited(region: .home)
    expect(!home.dropHighlight.isOpenTargeted, "dropExited 复位（幂等）")

    // 首页：多文件进批量面板（维持现有；内容区才是「加入」）
    let batch = ArchiveModel()
    expect(batch.performDrop(region: .home, providers: [fileURLProvider(plain), fileURLProvider(b)]), "首页多文件松手：接下")
    expect(waitUntil(10, { batch.batchRequest != nil }), "多文件 → 批量面板")
    expect(batch.batchRequest?.urls == [plain, b] && batch.batchRequest?.mode == .extract,
           "批量面板拿到原顺序的 URL", "\(batch.batchRequest?.urls.map(\.lastPathComponent) ?? [])")
    expect(batch.current == nil, "批量不打开")

    // 已打开 a.zip：拖到顶部区 → 切到 b.zip，a.zip 一个字节不变（M6）
    guard let model = openModel(a, label: "打开区") else { return }
    let before = bytes(a)
    model.dropEntered(region: .chrome, providers: [fileURLProvider(b)])
    expect(model.dropHighlight.isOpenTargeted, "顶部区 / 外围拖入：点亮打开区")
    expect(model.dropHighlight.content == nil, "内容区不亮（不会误报「松手加入」）")
    expect(DropRouter.openCapsule(hasArchive: true).title == "松开以打开新归档", "已打开归档时的打开区文案")
    expect(model.performDrop(region: .chrome, providers: [fileURLProvider(b)]), "顶部区松手：接下")
    expect(!model.dropHighlight.isOpenTargeted, "松手后打开区复位")
    expect(waitUntil(20, { model.current?.archive == b }), "顶部区拖入 b.zip → 切到 b.zip", model.status)
    expect(bytes(a) == before, "a.zip 大小与内容未变")
    expect(model.dropHighlight == DropHighlightState(), "切包后高亮全复位")

    // 外围与顶部同属打开区；内部令牌经过打开区不点亮
    model.dropEntered(region: .chrome, providers: [tokenProvider("00000000-0000-0000-0000-000000000009")])
    expect(!model.dropHighlight.isOpenTargeted, "顶部区 + 内部令牌：不点亮")
    model.dropEntered(region: .chrome, providers: [fileURLProvider(plain)])
    model.dropExited(region: .entryContent(model.dropContentForm))
    expect(model.dropHighlight.isOpenTargeted, "内容区 exited 不抹打开区")
    model.dropExited(region: .chrome)
    expect(!model.dropHighlight.isOpenTargeted, "打开区 exited 复位")
}

// MARK: - 门禁拒绝：悬停写原因，松手不启动 7zz、不改原包

/// tar.gz / 嵌套包 / 已锁定的加密 7z / 正在写：悬停 → rejected（原因短句、中性色、forbidden）；
/// 松手 → 原因落到 notice + status、不弹 alert、launchLog 为空、原包字节不变；高亮复位
@MainActor
private func testRejectedDropLeavesArchiveUntouched() {
    print("拖入分区 · 门禁拒绝：悬停写原因，松手不改文件")
    ScratchUsage.shared.reset()
    FormalWriteLedger.shared.reset()
    defer { FormalWriteLedger.shared.reset() }
    guard SevenZip.isAvailable else {
        print("  · 跳过：Assets/7zz 不存在")
        return
    }
    let work = workDir("rejected")
    defer { try? fm.removeItem(at: work) }
    let file = work.appendingPathComponent("new.txt")
    try? write("new\n", to: file)
    let provider = fileURLProvider(file)

    /// 一次「悬停 → 松手」的完整断言
    @MainActor
    func expectRejected(_ model: ArchiveModel, _ archive: URL, region: DropRegion,
                        _ rejection: InPlaceEditGate.Rejection, _ label: String) {
        let before = bytes(archive)
        SevenZip.clearLaunchLog()
        model.errorMessage = nil
        model.notice = nil
        model.dropEntered(region: region, providers: [provider])
        let highlight = model.dropHighlight.content
        expect(highlight == .rejected(rejection.reason), "\(label)：悬停写出原因", "\(String(describing: highlight))")
        expect(highlight?.capsule.style == .neutral, "\(label)：不可加入态用中性色")
        expect(DropRouter.verdict(contentHighlight: highlight) == .forbidden,
               "\(label)：dropUpdated 给 forbidden（禁止光标）")
        expect(model.performDrop(region: region, providers: [provider]),
               "\(label)：松手仍接下这次投放（要把原因落到轻提示）")
        expect(model.dropHighlight.content == nil, "\(label)：松手后高亮复位")
        expect(waitUntil(5, { model.notice == rejection.message }), "\(label)：拒绝原因落到轻提示",
               model.notice ?? "nil")
        expect(model.errorMessage == nil, "\(label)：拖入被拒不弹模态框", model.errorMessage ?? "nil")
        expect(model.status == rejection.status, "\(label)：状态栏", model.status)
        expect(SevenZip.launchLog.isEmpty, "\(label)：没有启动任何 7zz",
               "\(SevenZip.launchLog.map { $0.first ?? "" })")
        expect(bytes(archive) == before, "\(label)：原包字节不变")
        expect(FormalWriteLedger.shared.isEmpty, "\(label)：不登记（没有启动过 7zz）")
        expect(model.current?.entries.contains { $0.path.hasSuffix("new.txt") } == false,
               "\(label)：列表还是原来的")
    }

    // 1. tar.gz：打得开，改不了
    let tgz = fixtures.appendingPathComponent("bundle.tgz")
    guard let tgzModel = openModel(tgz, label: "tgz") else { return }
    expectRejected(tgzModel, tgz, region: .entryContent(.list), .unsupportedFormat("TGZ"), "tgz")
    expect(!tgzModel.isEditingArchive, "tgz：被拒不标记正在写")
    tgzModel.dropEntered(region: .entryContent(.list), providers: [provider])
    expect(tgzModel.dropHighlight.content != nil, "再次悬停仍点亮拒绝态")
    tgzModel.dropExited(region: .entryContent(.list))
    expect(tgzModel.dropHighlight.content == nil, "dropExited 复位")

    // 2. 嵌套包：沿用的短句
    let seeded = work.appendingPathComponent("seed.zip")
    try? makeSeedArchive(at: seeded)
    guard let nestedModel = openModel(seeded, label: "嵌套包"),
          let inner = nestedModel.current?.entries.first(where: { $0.path == "inner.zip" }) else {
        expect(false, "嵌套包用例的外层归档打开")
        return
    }
    nestedModel.enter(inner)
    guard waitUntil(20, { nestedModel.isNested && !nestedModel.isLoading }) else {
        expect(false, "进入嵌套包", nestedModel.status)
        return
    }
    expectRejected(nestedModel, nestedModel.current!.archive, region: .entryContent(.columns), .nested, "嵌套包")
    expect(!nestedModel.isEditingArchive, "嵌套包：被拒不标记正在写")

    // 3. 已锁定的头加密 7z
    let locked = fixtures.appendingPathComponent("secret.7z")
    guard fm.fileExists(atPath: locked.path) else {
        expect(false, "secret.7z 样例存在")
        return
    }
    guard let lockedModel = openEncryptedModel(locked, password: "pw123", label: "头加密 7z") else { return }
    lockedModel.lockCurrent()
    expectRejected(lockedModel, locked, region: .entryContent(.icons), .locked, "锁定 7z")
    expect(!lockedModel.isEditingArchive, "锁定 7z：被拒不标记正在写")

    // 4. 正在写：瞬态原因走轻提示（与门禁既定口径一致）
    let plain = work.appendingPathComponent("plain.zip")
    try? fm.copyItem(at: fixtures.appendingPathComponent("basic.zip"), to: plain)
    guard let busyModel = openModel(plain, label: "正在写") else { return }
    busyModel.setArchiveEditing(true)
    expectRejected(busyModel, plain, region: .entryContent(.empty), .busy, "正在写")
    busyModel.setArchiveEditing(false)
    busyModel.dropEntered(region: .entryContent(.list), providers: [provider])
    expect(busyModel.dropHighlight.content == .addHere(archive: "plain.zip", prefix: "", isSearching: false),
           "忙完之后再悬停：恢复可加入态", "\(String(describing: busyModel.dropHighlight.content))")
    busyModel.dropExited(region: .entryContent(.list))
}

// MARK: - 松手加入当前目录

/// 根目录 / 四种形态 / 搜索态子目录 / 空目录：悬停点亮 addHere，松手写进 frame.prefix，
/// 刷新后留在原目录、搜索词清空、完成反馈；高亮在松手与写完后都复位
@MainActor
private func testDroppedFilesJoinCurrentFolder() {
    print("拖入分区 · 松手加入当前目录")
    ScratchUsage.shared.reset()
    FormalWriteLedger.shared.reset()
    defer { FormalWriteLedger.shared.reset() }
    guard SevenZip.isAvailable else {
        print("  · 跳过：Assets/7zz 不存在")
        return
    }
    let work = workDir("add")
    defer { try? fm.removeItem(at: work) }
    guard let zip = copyFixture("basic.zip", to: work, as: "demo.zip") else {
        expect(false, "样例包复制成功")
        return
    }
    guard let model = openModel(zip, label: "加入") else { return }
    let file = work.appendingPathComponent("new.txt")
    try? write("new\n", to: file)

    // 根目录：悬停 → addHere（copy），松手 → 写入、刷新、留在根目录
    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(file)])
    let root = model.dropHighlight.content
    expect(root == .addHere(archive: "demo.zip", prefix: "", isSearching: false), "根目录悬停：松手加入 demo.zip",
           "\(String(describing: root))")
    expect(root?.capsule.title == "松手加入 demo.zip", "胶囊文案", root?.capsule.title ?? "nil")
    expect(DropRouter.verdict(contentHighlight: root) == .copy, "dropUpdated 给 copy")
    expect(!model.dropHighlight.isOpenTargeted, "内容区高亮时打开区不亮")
    clearDropSignals(model)
    expect(model.performDrop(region: .entryContent(.list), providers: [fileURLProvider(file)]), "松手：接下")
    expect(model.dropHighlight.content == nil, "松手即复位高亮（不等写入完成）")
    expect(waitDroppedAddFinished(model), "写入完成", model.status)
    expect(model.errorMessage == nil, "没有报错", model.errorMessage ?? "nil")
    expect(model.current?.entries.contains { $0.path == "new.txt" } == true, "列表刷新后看到新文件",
           "\(model.current?.entries.map(\.path) ?? [])")
    expect(model.current?.prefix == "", "写完留在根目录")
    expect(model.notice == "已加入 1 项到 demo.zip", "完成反馈靠轻提示", model.notice ?? "nil")
    expect(model.status.contains("个项目") == true, "loadFrame 之后状态栏回到条目数", model.status)
    expect((try? SevenZip.verify(zip)) != nil, "原包完整可校验")
    expect(model.dropHighlight == DropHighlightState(), "写完之后高亮仍是复位的（无粘滞）")
    expect(model.current?.expectedIdentity?.matches(zip) == true, "期望身份刷新成磁盘上的新版本")

    // 四种形态下悬停都点亮，落点都是当前 prefix
    model.workspaceMode = .full
    model.viewMode = .icons
    expect(model.dropContentForm == .icons, "模型：完整模式图标视图 → icons")
    model.dropEntered(region: .entryContent(model.dropContentForm), providers: [fileURLProvider(file)])
    expect(model.dropHighlight.content == .addHere(archive: "demo.zip", prefix: "", isSearching: false),
           "图标视图：点亮 addHere")
    model.dropExited(region: .entryContent(.icons))
    model.viewMode = .columns
    expect(model.dropContentForm == .columns, "模型：完整模式分栏视图 → columns")
    model.dropEntered(region: .entryContent(model.dropContentForm), providers: [fileURLProvider(file)])
    expect(model.dropHighlight.content == .addHere(archive: "demo.zip", prefix: "", isSearching: false),
           "分栏视图：点亮 addHere（整体归内容区，不按列切换落点）")
    model.dropExited(region: .entryContent(.columns))
    model.workspaceMode = .compact
    model.viewMode = .icons
    expect(model.dropContentForm == .list, "模型：简化模式 → list")
    model.viewMode = .list

    // 搜索态 + 子目录：胶囊写出真实落点；写完清空搜索词、留在该目录
    model.jump(to: "照片")
    model.searchText = "001"
    expect(model.isSearching && model.dropContentForm == .list, "搜索态退回列表")
    let photo = work.appendingPathComponent("photo.txt")
    try? write("photo\n", to: photo)
    model.dropEntered(region: .entryContent(model.dropContentForm), providers: [fileURLProvider(photo)])
    let searching = model.dropHighlight.content
    expect(searching == .addHere(archive: "demo.zip", prefix: "照片/", isSearching: true),
           "搜索态悬停：带真实落点", "\(String(describing: searching))")
    expect(searching?.capsule.title == "松手加入 demo.zip → 照片/", "搜索态胶囊文案", searching?.capsule.title ?? "nil")
    clearDropSignals(model)
    expect(model.performDrop(region: .entryContent(.list), providers: [fileURLProvider(photo)]), "搜索态松手：接下")
    expect(waitDroppedAddFinished(model), "搜索态写入完成", model.status)
    expect(model.errorMessage == nil, "搜索态加入没有报错", model.errorMessage ?? "nil")
    expect(model.current?.prefix == "照片/", "写完回到原来那一层", model.current?.prefix ?? "")
    expect(model.searchText == "", "搜索词清空（显示实际目录内容）", model.searchText)
    expect(model.current?.entries.contains { $0.path == "照片/photo.txt" } == true, "文件进了 photos/",
           "\(model.current?.entries.map(\.path) ?? [])")
    expect(model.notice == "已加入 1 项到 demo.zip", "完成反馈", model.notice ?? "nil")

    // 空目录：造一个带空目录的包，进去后是 empty 形态，照样加入
    let src = work.appendingPathComponent("empty-src", isDirectory: true)
    try? fm.createDirectory(at: src.appendingPathComponent("空目录"), withIntermediateDirectories: true)
    let withEmpty = work.appendingPathComponent("empty.zip")
    try? SevenZip.create(at: withEmpty, from: [src.appendingPathComponent("空目录")], format: "zip",
                         password: nil, volume: nil)
    guard let emptyModel = openModel(withEmpty, label: "空目录") else { return }
    emptyModel.jump(to: "空目录")
    expect(emptyModel.displayEntries.isEmpty && emptyModel.dropContentForm == .empty, "空目录形态 → empty")
    emptyModel.dropEntered(region: .entryContent(.empty), providers: [fileURLProvider(file)])
    expect(emptyModel.dropHighlight.content == .addHere(archive: "empty.zip", prefix: "空目录/", isSearching: false),
           "空目录：点亮 addHere（落点 空目录/）")
    clearDropSignals(emptyModel)
    expect(emptyModel.performDrop(region: .entryContent(.empty), providers: [fileURLProvider(file)]), "空目录松手：接下")
    expect(waitDroppedAddFinished(emptyModel), "空目录写入完成", emptyModel.status)
    expect(emptyModel.errorMessage == nil, "空目录加入没有报错", emptyModel.errorMessage ?? "nil")
    let listed = (try? SevenZip.list(withEmpty)) ?? []
    expect(listed.contains { $0.path == "空目录/new.txt" }, "文件进了空目录", "\(listed.map(\.path))")
    expect(emptyModel.current?.prefix == "空目录/" && emptyModel.displayEntries.contains { $0.name == "new.txt" },
           "刷新后留在空目录并看到新文件")

    // 目录也照加：顶层目录名保留，子树递归进当前目录
    let folder = work.appendingPathComponent("folder", isDirectory: true)
    try? fm.createDirectory(at: folder.appendingPathComponent("inner"), withIntermediateDirectories: true)
    try? write("deep\n", to: folder.appendingPathComponent("inner/deep.txt"))
    try? write(".env\n", to: folder.appendingPathComponent(".env"))
    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(folder)])
    expect(model.dropHighlight.content == .addHere(archive: "demo.zip", prefix: "照片/", isSearching: false),
           "目录拖入同样点亮（落点仍是 照片/）")
    clearDropSignals(model)
    expect(model.performDrop(region: .entryContent(.list), providers: [fileURLProvider(folder)]), "目录松手：接下")
    expect(waitDroppedAddFinished(model), "目录写入完成", model.status)
    expect(model.errorMessage == nil, "目录加入没有报错", model.errorMessage ?? "nil")
    let afterFolder = (try? SevenZip.list(zip)) ?? []
    expect(afterFolder.contains { $0.path == "照片/folder/inner/deep.txt" }
           && afterFolder.contains { $0.path == "照片/folder/.env" },
           "目录名保留、子树与隐藏文件都在", "\(afterFolder.map(\.path))")
}

// MARK: - 同名：先确认再覆盖；文件 ↔ 目录直接拒绝

@MainActor
private func testDroppedSameNameAsksBeforeOverwriting() {
    print("拖入分区 · 同名先确认，说清会覆盖几个")
    ScratchUsage.shared.reset()
    FormalWriteLedger.shared.reset()
    defer { FormalWriteLedger.shared.reset() }
    guard SevenZip.isAvailable else {
        print("  · 跳过：Assets/7zz 不存在")
        return
    }
    let work = workDir("same-name")
    defer { try? fm.removeItem(at: work) }
    guard let zip = copyFixture("basic.zip", to: work, as: "demo.zip") else {
        expect(false, "样例包复制成功")
        return
    }
    guard let model = openModel(zip, label: "同名") else { return }
    let before = bytes(zip)
    let sameName = work.appendingPathComponent("说明.txt")
    try? write("changed\n", to: sameName)

    // 纯分类：无冲突 / 同类型可覆盖 / 文件↔目录拒绝
    let existing = ArchiveModel.children(of: "", in: model.current!.entries)
    expect(InPlaceAddConflict.classify(items: [work.appendingPathComponent("other.txt")], existing: existing) == .none,
           "分类：不同名 → none")
    expect(InPlaceAddConflict.classify(items: [sameName], existing: existing) == .overwritable(["说明.txt"]),
           "分类：文件↔文件 → 可覆盖")
    let dirSameName = work.appendingPathComponent("dir-same/说明.txt", isDirectory: true)
    try? fm.createDirectory(at: dirSameName, withIntermediateDirectories: true)
    expect(InPlaceAddConflict.classify(items: [dirSameName], existing: existing)
           == .typeConflict("说明.txt"), "分类：拖入目录、包内同名文件 → 类型冲突")
    let photosDir = work.appendingPathComponent("照片", isDirectory: true)
    try? fm.createDirectory(at: photosDir, withIntermediateDirectories: true)
    expect(InPlaceAddConflict.classify(items: [photosDir], existing: existing) == .overwritable(["照片"]),
           "分类：目录↔目录 → 可覆盖（合并进同名目录）")
    let photosFile = work.appendingPathComponent("file-photos/照片")
    try? fm.createDirectory(at: photosFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? write("x\n", to: photosFile)
    expect(InPlaceAddConflict.classify(items: [photosFile], existing: existing) == .typeConflict("照片"),
           "分类：拖入文件、包内同名目录 → 类型冲突")
    expect(InPlaceAddConflict.classify(items: [work.appendingPathComponent("other.txt"), sameName],
                                       existing: existing) == .overwritable(["说明.txt"]),
           "分类：多个里只有一个同名 → 只报那一个")

    // 取消：零写入
    var asked: [String]?
    model.testingOverwriteConfirmation = { names in
        asked = names
        return false
    }
    SevenZip.clearLaunchLog()
    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(sameName)])
    expect(model.dropHighlight.content == .addHere(archive: "demo.zip", prefix: "", isSearching: false),
           "同名项悬停仍是可加入态（冲突在松手后问）")
    expect(model.performDrop(region: .entryContent(.list), providers: [fileURLProvider(sameName)]), "松手：接下")
    expect(waitUntil(5, { asked != nil }), "弹出同名确认（测试钩子）")
    expect(asked == ["说明.txt"], "说清会覆盖几个、是哪些", "\(asked ?? [])")
    expect(waitUntil(5, { model.status == "已取消，未写入" }), "取消：状态栏如实说", model.status)
    expect(bytes(zip) == before && SevenZip.launchLog.isEmpty && FormalWriteLedger.shared.isEmpty,
           "取消：零写入、不启动 7zz、不登记")
    expect(model.dropHighlight.content == nil, "取消后高亮复位")

    // 覆盖：内容更新
    asked = nil
    model.testingOverwriteConfirmation = { names in
        asked = names
        return true
    }
    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(sameName)])
    clearDropSignals(model)
    expect(model.performDrop(region: .entryContent(.list), providers: [fileURLProvider(sameName)]), "再拖松手：接下")
    expect(waitDroppedAddFinished(model), "覆盖写完", model.status)
    expect(waitUntil(5, { asked == ["说明.txt"] }), "覆盖前问过一次", "\(asked ?? [])")
    expect(asked == ["说明.txt"], "覆盖前再问一次", "\(asked ?? [])")
    expect(model.errorMessage == nil && model.notice == "已加入 1 项到 demo.zip",
           "覆盖完成反馈", "\(model.errorMessage ?? model.notice ?? "nil")")
    let out = work.appendingPathComponent("out", isDirectory: true)
    try? fm.createDirectory(at: out, withIntermediateDirectories: true)
    expect((try? SevenZip.extract(zip, entries: ["说明.txt"], to: out)) != nil, "解出新内容")
    expect(bytes(out.appendingPathComponent("说明.txt")) == Data("changed\n".utf8), "覆盖后内容是新字节")

    // 文件 ↔ 目录：直接拒绝，不问、不写
    asked = nil
    SevenZip.clearLaunchLog()
    let beforeConflict = bytes(zip)
    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(dirSameName)])
    expect(model.dropHighlight.content == .addHere(archive: "demo.zip", prefix: "", isSearching: false),
           "类型冲突在松手后才判定（悬停不解包）")
    expect(model.performDrop(region: .entryContent(.list), providers: [fileURLProvider(dirSameName)]), "松手：接下")
    let conflictMessage = "压缩包中已存在同名的文件夹/文件「说明.txt」，无法直接覆盖，请先删除原条目或改名后再添加。"
    expect(waitUntil(5, { model.notice == conflictMessage }), "类型冲突：轻提示说明",
           model.notice ?? model.errorMessage ?? "nil")
    expect(asked == nil, "类型冲突不弹覆盖确认")
    expect(model.status == "同名类型冲突，未写入", "类型冲突：状态栏", model.status)
    expect(model.errorMessage == nil, "类型冲突走轻提示，不弹模态框")
    expect(bytes(zip) == beforeConflict && SevenZip.launchLog.isEmpty && FormalWriteLedger.shared.isEmpty,
           "类型冲突：原包不变、不启动 7zz、不登记")
    expect(model.dropHighlight.content == nil, "拒绝后高亮复位")
    model.testingOverwriteConfirmation = nil
}

// MARK: - 样例包

/// 造一个含 `说明.txt`（hello）与目录 `照片/`（a.jpg）的 zip 并打开（内部令牌用例用）
@MainActor
private func openHelloZip(label: String) -> (model: ArchiveModel, zip: URL, entry: ArchiveEntry,
                                            photos: ArchiveEntry)? {
    let work = fm.temporaryDirectory
        .appendingPathComponent("rrzip-droprouter-hello-\(UUID().uuidString)", isDirectory: true)
    let src = work.appendingPathComponent("src", isDirectory: true)
    try? fm.createDirectory(at: src.appendingPathComponent("照片"), withIntermediateDirectories: true)
    try? Data("hello\n".utf8).write(to: src.appendingPathComponent("说明.txt"))
    try? Data("A".utf8).write(to: src.appendingPathComponent("照片/a.jpg"))
    let zip = work.appendingPathComponent("文件.zip")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
    process.arguments = ["-X", "-q", "-r", zip.path, "说明.txt", "照片"]
    process.currentDirectoryURL = src
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        expect(false, "\(label) 测试归档生成成功")
        return nil
    }
    guard process.terminationStatus == 0 else {
        expect(false, "\(label) 测试归档生成成功")
        return nil
    }
    guard let model = openModel(zip, label: label),
          let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }),
          let photos = model.current?.entries.first(where: { $0.name == "照片" && $0.isDirectory }) else {
        expect(false, "\(label) 归档没打开")
        return nil
    }
    return (model, zip, entry, photos)
}


// MARK: - 松手清场

/// 松手必须把**两块**高亮一起清掉。
///
/// 真实故障：投放成功后视图会因 `loadFrame` 重建，SwiftUI 不保证再回调
/// `dropExited`，只清自己那一块会留下「松手了遮罩还亮着」。这里让两块同时点亮，
/// 再走一次 `performDrop`（令牌 provider → 路由 `.ignore`，不产生任何写入），
/// 断言整块回到初始状态；鼠标抬起还有一个通知兜底，单测覆盖它的清场入口。
@MainActor
private func testReleaseClearsBothZones() {
    print("拖入分区 · 松手清场")
    guard let (model, _, _, _) = openHelloZip(label: "松手清场会话") else { return }
    let file = model.current?.archive ?? URL(fileURLWithPath: "/tmp/x")
    let token = tokenProvider("00000000-0000-0000-0000-000000000010")

    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(file)])
    model.dropEntered(region: .chrome, providers: [fileURLProvider(file)])
    expect(model.dropHighlight.content != nil, "内容区点亮")
    expect(model.dropHighlight.isOpenTargeted, "打开区同时点亮（外层 entered 先到）")

    // 松手：令牌 provider → .ignore，返回 false，但清场必须发生
    expect(!model.performDrop(region: .entryContent(.list), providers: [token]),
           "松手（无外部文件）不接管")
    expect(model.dropHighlight == DropHighlightState(), "松手后两块高亮一起清掉")

    // 鼠标抬起兜底：即使没人调用 performDrop，也要能清
    model.dropEntered(region: .entryContent(.list), providers: [fileURLProvider(file)])
    expect(model.dropHighlight.content != nil, "再次点亮")
    NotificationCenter.default.post(name: .rrzipDragSessionEnded, object: nil)
    model.clearDropHighlight()
    expect(model.dropHighlight == DropHighlightState(), "抬起兜底也能清场")
}
