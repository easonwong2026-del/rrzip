// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  DropRouter.swift
//  rrzip
//
//  外部文件拖进窗口时落到哪一块、做什么：分区路由、悬停文案与高亮状态，纯逻辑。
//
//  视图（ContentView / EntryList / DropZones）只挂 DropDelegate，把「自己在哪一块」
//  与拖拽的 provider 原样交给这里；结论是可比较的枚举，测试直接构造输入逐条断言：
//  四种内容区形态、顶部区、外围、首页、暂存条、内部令牌、门禁拒绝，都走同一个路由。
//
//  分区职责（PRD v2.17.0 §2.1）：
//  - 已打开归档：内容区（列表 / 图标 / 分栏 / 空目录）= 加入当前压缩包，落点 frame.prefix；
//    顶部控制区（工具栏 + 面包屑）与外围（目录栏 / 详情栏 / 状态栏）= 打开 / 批量；
//  - 首页：快速压缩区交给 HomeView 自己的 onDrop，其余 = 打开 / 批量（维持现有）；
//  - 暂存条只认内部令牌，外部文件透传到外层打开区；
//  - 内部条目拖拽（带令牌）经过内容区 / 顶部区一律忽略：不高亮、不接管，
//    拖出条目经过列表时不会闪一下「松手加入」。
//
//  这里不碰 SwiftUI：delegate 的 validateDrop / dropUpdated / performDrop 只把
//  结论翻译成 DropOperation，判定与状态转移都在这个文件里。
//

import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - 分区

/// 窗口里的投放分区。视图把 delegate 挂在哪一块就报哪一块，不靠指针坐标反推。
enum DropRegion: Equatable {
    /// 首页「快速压缩」虚线卡片（HomeView 自己的 onDrop）
    case quickCompress
    /// 首页其余区域：单文件打开，多文件进批量面板
    case home
    /// 已打开归档的内容区：四种形态统一落点 `frame.prefix`
    case entryContent(DropContentForm)
    /// 已打开归档的顶部控制区（工具栏 + 面包屑）与外围（目录栏 / 详情栏 / 状态栏）
    case chrome
    /// 暂存条
    case stashBar

    /// 这一块由谁高亮：内容区与打开区各记各的；nil = HomeView / 暂存条自己的 onDrop 管
    var highlightZone: DropHighlightZone? {
        switch self {
        case .entryContent: return .content
        case .home, .chrome: return .open
        case .quickCompress, .stashBar: return nil
        }
    }
}

/// 内容区的四种形态。`entryList` 按模型状态挑一种渲染，投放语义完全一样
enum DropContentForm: Equatable, CaseIterable {
    case list, icons, columns, empty
}

/// 高亮归属：内容区与打开区各记各的，两块 delegate 的进 / 出顺序不会互相抹掉
enum DropHighlightZone: Equatable {
    case content, open
}

// MARK: - 路由

/// 松手后做什么
enum DropRoute: Equatable {
    /// 加入当前压缩包（落点 `frame.prefix`）
    case addHere
    /// 打开新归档 / 多文件进批量面板
    case openAsArchive
    /// 首页快速压缩
    case quickCompress
    /// 暂存条收内部条目（不解压）
    case stash
    /// 不接管：内部令牌经过非暂存区、没有文件 URL、或内容区但没有归档
    case ignore
}

/// `dropUpdated` 给系统的结论（视图再映射成 SwiftUI 的 DropOperation）
enum DropVerdict: Equatable {
    /// 接下这次投放（copy）
    case copy
    /// 门禁拒绝：系统显示禁止光标，松手仍把原因落到轻提示
    case forbidden
    /// 不接管（内部令牌 / 没有文件 URL）
    case cancel
}

enum DropRouter {
    /// 拖拽里的 provider 有没有本进程的令牌类型（同步，只看类型声明，不读数据）
    static func hasInternalToken(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { $0.hasItemConformingToTypeIdentifier(EntryDrag.tokenPasteboardType.rawValue) }
    }

    /// 有没有 `public.file-url`（访达拖文件进来的那种）
    static func hasFileURL(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
    }

    /// 路由。内部令牌优先于一切：除暂存条外一律忽略；没有文件 URL 也不接。
    static func route(region: DropRegion, hasArchive: Bool, providers: [NSItemProvider]) -> DropRoute {
        let internalDrag = hasInternalToken(providers)
        let external = hasFileURL(providers)
        switch region {
        case .stashBar:
            // 暂存条只认令牌；外部文件不匹配它的类型，透传到外层打开区
            if internalDrag { return .stash }
            return external ? .openAsArchive : .ignore
        case .quickCompress:
            return internalDrag ? .ignore : (external ? .quickCompress : .ignore)
        case .entryContent:
            guard hasArchive else { return .ignore }
            return internalDrag ? .ignore : (external ? .addHere : .ignore)
        case .home, .chrome:
            return internalDrag ? .ignore : (external ? .openAsArchive : .ignore)
        }
    }

    /// `entryList` 此刻渲染的是哪一种形态（与 `ContentView.entryList` 的分支一致）
    static func contentForm(isCompact: Bool, isSearching: Bool, viewMode: ArchiveViewMode,
                            isEmpty: Bool) -> DropContentForm {
        if isEmpty { return .empty }
        if !isCompact && viewMode == .icons { return .icons }
        if !isCompact && viewMode == .columns && !isSearching { return .columns }
        return .list
    }

    /// 悬停时内容区的高亮：门禁放行 = 「松手加入」，否则写出拒绝原因。
    /// 被拒时仍然接管这次投放（松手要把原因落到轻提示），所以不是 nil。
    static func contentHighlight(route: DropRoute, gate: InPlaceEditGate.Decision,
                                 archive: String, prefix: String, isSearching: Bool) -> DropHighlight? {
        guard route == .addHere else { return nil }
        switch gate {
        case .allowed:
            return .addHere(archive: archive, prefix: prefix, isSearching: isSearching)
        case .rejected(let rejection):
            return .rejected(rejection.reason)
        }
    }

    /// 内容区的 `dropUpdated`：可加入 copy、不可加入 forbidden、没接 cancel
    static func verdict(contentHighlight: DropHighlight?) -> DropVerdict {
        switch contentHighlight {
        case .addHere: return .copy
        case .rejected: return .forbidden
        case nil: return .cancel
        }
    }
}

// MARK: - 悬停文案

/// 画在内容区上的高亮：可加入（品牌色）或不可加入的原因（中性色）
enum DropHighlight: Equatable {
    /// 可加入：胶囊「松手加入 <包名> → <目录>」
    case addHere(archive: String, prefix: String, isSearching: Bool)
    /// 不可加入：门禁拒绝的短句
    case rejected(String)

    var capsule: DropCapsule {
        switch self {
        case .addHere(let archive, let prefix, let isSearching):
            return DropRouter.addCapsule(archive: archive, prefix: prefix, isSearching: isSearching)
        case .rejected(let reason):
            return DropCapsule(style: .neutral, symbol: DropRouter.rejectedSymbol, title: reason, hint: nil)
        }
    }
}

/// 悬停胶囊的内容：配色语义、符号、主文案、次级小字
struct DropCapsule: Equatable {
    enum Style: Equatable {
        /// 品牌色：可加入 / 可打开（主操作）
        case brand
        /// 中性语义色：不可加入，只说明原因（品牌色只留给主操作 / 选中 / 进行中）
        case neutral
    }
    let style: Style
    let symbol: String
    let title: String
    let hint: String?
}

extension DropRouter {
    static let addSymbol = "plus.rectangle.on.folder.fill"
    static let openSymbol = "arrow.down.doc.fill"
    static let rejectedSymbol = "nosign"
    /// 次级小字：提醒切包通道，但不增加额外热区
    static let toolbarHint = "拖到顶部工具栏可作为新归档打开"

    /// 「松手加入」主文案。根目录只写包名；搜索态下列表是跨层扁平结果，根目录也写出
    /// 「→ 根目录」，子目录写出真实落点 `→ <prefix>`，不让用户猜会进哪一层。
    static func addCapsule(archive: String, prefix: String, isSearching: Bool) -> DropCapsule {
        let target: String
        if prefix.isEmpty {
            target = isSearching ? " → 根目录" : ""
        } else {
            target = " → \(prefix)"
        }
        return DropCapsule(style: .brand, symbol: addSymbol,
                           title: "松手加入 \(archive)\(target)", hint: toolbarHint)
    }

    /// 打开区（顶部 / 外围 / 首页）的文案：已打开归档时说清是「新归档」，与「松手加入」区分
    static func openCapsule(hasArchive: Bool) -> DropCapsule {
        DropCapsule(style: .brand, symbol: openSymbol,
                    title: hasArchive ? "松开以打开新归档" : "松开即可打开", hint: nil)
    }
}

// MARK: - 高亮状态

/// 悬停高亮状态：内容区与打开区各记各的。谁进谁出只动自己那一块，
/// AppKit 先回调外层 entered 再回调内层 exited 的顺序下也不会把对方抹掉。
struct DropHighlightState: Equatable {
    /// 内容区：可加入 / 不可加入的原因；nil = 不高亮（内部令牌、没接、已退出）
    var content: DropHighlight?
    /// 顶部控制区 / 外围 / 首页的打开区正被悬停
    var isOpenTargeted = false

    /// 某一块退出了：只清它自己那一块
    mutating func exit(_ zone: DropHighlightZone) {
        switch zone {
        case .content: content = nil
        case .open: isOpenTargeted = false
        }
    }
}

// MARK: - 模型侧：悬停与松手

extension ArchiveModel {
    /// 内容区此刻的形态（与 `entryList` 的分支一致），delegate 报分区时用
    var dropContentForm: DropContentForm {
        DropRouter.contentForm(isCompact: isCompactMode, isSearching: isSearching, viewMode: viewMode,
                               isEmpty: displayEntries.isEmpty)
    }

    /// `dropEntered`：按分区路由点亮高亮。内部令牌、没接的分区 → 不高亮。
    func dropEntered(region: DropRegion, providers: [NSItemProvider]) {
        guard let zone = region.highlightZone else { return }
        let route = DropRouter.route(region: region, hasArchive: current != nil, providers: providers)
        switch zone {
        case .open:
            dropHighlight.isOpenTargeted = route == .openAsArchive
        case .content:
            dropHighlight.content = contentHighlight(route: route)
        }
    }

    /// `dropExited`：只清这一块自己的高亮
    func dropExited(region: DropRegion) {
        guard let zone = region.highlightZone else { return }
        dropHighlight.exit(zone)
    }

    /// 整块清场：松手、鼠标抬起、窗口失焦时兜底用。
    ///
    /// SwiftUI 不保证投放结束后一定回调 `dropExited`（尤其投放成功后视图会因
    /// `loadFrame` 重建），只靠它清会出现「松手了遮罩还亮着」。
    func clearDropHighlight() {
        guard dropHighlight != DropHighlightState() else { return }
        dropHighlight = DropHighlightState()
    }

    /// 悬停门禁：与菜单 / performAdd 同一套判定，只是不复核身份——`dropUpdated` 光标
    /// 每动一下都会重算，身份复核要采样 128 KiB 做摘要，留给松手之后的完整门禁。
    private func contentHighlight(route: DropRoute) -> DropHighlight? {
        guard route == .addHere, let frame = current else { return nil }
        let gate = InPlaceEditGate.decide(inPlaceEditContext(for: frame.archive), verifyIdentity: false)
        return DropRouter.contentHighlight(route: route, gate: gate,
                                           archive: frame.archive.lastPathComponent,
                                           prefix: frame.prefix, isSearching: isSearching)
    }

    /// `performDrop`：按路由执行，无论成败都复位这一块的高亮。
    /// 返回值就是 delegate 该返回的：没接（内部令牌 / 没有文件 URL）为 `false`。
    @discardableResult
    func performDrop(region: DropRegion, providers: [NSItemProvider]) -> Bool {
        // 松手就整块清场：两块投放区可能同时亮过（外层 entered 先于内层 exited），
        // 只清自己那一块会留下另一块的残留。
        defer { clearDropHighlight() }
        let route = DropRouter.route(region: region, hasArchive: current != nil, providers: providers)
        switch route {
        case .addHere:
            guard let frame = current else { return false }
            let archive = frame.archive
            let prefix = frame.prefix
            // URL 读取在返回之前发起（理由见 `EntryDrag.startExternalFileURLs`）；
            // 落点按松手这一刻的帧定，读回来之前切了包也不会写错地方
            return EntryDrag.startExternalFileURLs(from: providers) { urls in
                guard !urls.isEmpty else { return }
                self.requestInPlaceAdd(urls, to: archive, prefix: prefix,
                                       presentation: .notice)
            }
        case .openAsArchive:
            return handleOpenDrop(providers)
        case .quickCompress, .stash, .ignore:
            return false
        }
    }

    /// 打开区（首页其余区域 / 顶部 / 外围）松手：单文件打开，多文件进批量面板（维持现有）
    @discardableResult
    func handleOpenDrop(_ providers: [NSItemProvider]) -> Bool {
        EntryDrag.startExternalFileURLs(from: providers) { urls in
            if urls.count > 1 {
                self.batchRequest = BatchRequest(urls: urls, mode: .extract)
            } else if let first = urls.first {
                self.open(url: first)
            }
        }
    }
}

extension Notification.Name {
    /// 鼠标松开：拖拽一定在抬起时结束。SwiftUI 不保证投放结束后回调 `dropExited`，
    /// 悬停高亮靠它兜底清场（否则松手后遮罩会一直亮着）。定义在这里而不是
    /// `App.swift`，测试目标也编这个文件。
    static let rrzipDragSessionEnded = Notification.Name("rrzipDragSessionEnded")
}
