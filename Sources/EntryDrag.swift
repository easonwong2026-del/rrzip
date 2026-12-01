// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import UniformTypeIdentifiers

/// 条目拖拽：对外是**文件承诺**，对内是拖拽暂存板上的一次性**令牌**。
///
/// 访达拿到的是 `NSFilePromiseProvider`：它在**落盘那一刻**才回来向源应用要文件
/// （`Promise.write`），交付天然发生在「来源身份校验 + 锁定代次校验」**之后**，
/// 拷贝的是那一刻校验通过的副本。以前的做法是把「预测的落点 URL」在创建
/// provider 时同步交出去，让访达自己去读：那条路把安全不变量打回去了——
/// 锁定后只要预览还攥着一份副本，公布的 URL 就仍能读到明文；合法解锁后
/// 重建出同一条稳定路径，旧 provider 的 URL 还会「复活」。公开地址一旦是预测
/// 而不是最终交付物，锁定就注定跟不上它。现在没有任何「公布出去的地址」：
/// 承诺兑现完就结束，锁定之后任何尚未兑现的承诺一律失败。
///
/// 内部识别不再靠 URL：每次拖拽生成一个一次性令牌（UUID），写在拖拽暂存板的
/// 第一项上。应用内 drop 侧（暂存条、自身窗口、首页）从 provider 读令牌反查
/// 登记表；令牌在拖拽结束 / 取消 / 失败时立刻作废，另有 TTL 兜底。外部 provider
/// 即便带着同一个 URL（或猜中令牌）也过不了：令牌不命中登记表就是外部。
///
/// provider 上**一个字节都不进**内部载荷：`com.rrzip.entry` /
/// `com.rrzip.entry-drag` 不再暴露；令牌类型不声明在任何 Info.plist 里，
/// 不 conform 到任何公开类型，谁也不会把它当文件内容落盘。
enum EntryDrag {
    /// 一条正在拖拽的条目。只存在进程内的登记表里，不进 provider。
    struct DraggedEntry: Equatable {
        let archive: URL
        let path: String
        let size: Int64
    }

    /// 一次拖拽的全部产物：给 `NSDraggingItem` 的 provider、兑现者、令牌。
    struct Drag {
        let provider: NSFilePromiseProvider
        let promise: Promise
        let token: String
    }

    // MARK: - 内部识别（一次性令牌）

    /// 拖拽暂存板上的令牌类型。只承载一个随机 UUID，没有 conformance。
    static let tokenPasteboardType = NSPasteboard.PasteboardType("com.rrzip.drag-token")
    /// 给 SwiftUI `.onDrop(of:)` 用的同一类型（不声明在 Info.plist）。
    static let tokenType = UTType(exportedAs: "com.rrzip.drag-token")

    /// 令牌兜底有效期：拖拽结束会立刻清，这只是防止「结束回调没来」留下死账。
    @MainActor static var tokenTTL: TimeInterval = 10 * 60

    @MainActor private struct Registration {
        let entry: DraggedEntry
        let expires: Date
    }

    /// 进程内登记表：令牌 → 条目。窗口之间共用，跨窗拖进暂存条靠它。
    @MainActor private static var registry: [String: Registration] = [:]
    @MainActor private static var purgeTask: Task<Void, Never>?

    /// 拖拽开始：登记这一条并发出令牌。同一时刻一个进程只有一条拖拽会话，
    /// 新会话开始时旧账整表作废。
    @MainActor static func beginDrag(_ entry: DraggedEntry) -> String {
        let token = UUID().uuidString
        registry = [token: Registration(entry: entry, expires: Date().addingTimeInterval(tokenTTL))]
        schedulePurge()
        return token
    }

    /// 拖拽结束（完成、取消、失败都算）：令牌立刻作废。
    @MainActor static func endDrag(_ token: String) {
        registry[token] = nil
    }

    /// 拖拽结束后**延后**作废令牌。
    ///
    /// 原因：drop 侧取令牌是异步的（SwiftUI `onDrop` 只是入队一个 MainActor Task），
    /// 而 AppKit 在同一次 mouseUp 里**先**回调 `onDrop`、**后**回调
    /// `draggingSession(_:endedAt:)`。要是这里同步清账，排队的 drop 跑到查表时
    /// 令牌已经没了——应用内拖进暂存条会静默无效（drop 还已经 return true）。
    /// 留一个短窗口给已排队的 drop 读完，之后仍由 TTL 与下一次 beginDrag 兜底。
    @MainActor static func endDrag(_ token: String, after delay: TimeInterval) {
        guard delay > 0 else { return endDrag(token) }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            registry[token] = nil
        }
    }

    /// 登记表里还有几条活令牌（测试与诊断用）。
    @MainActor static var activeTokenCount: Int {
        purgeExpired()
        return registry.count
    }

    @MainActor private static func purgeExpired() {
        let now = Date()
        registry = registry.filter { $0.value.expires > now }
    }

    @MainActor private static func schedulePurge() {
        purgeTask?.cancel()
        let ttl = tokenTTL
        purgeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, ttl) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            purgeExpired()
        }
    }

    /// 按令牌反查。过期、已结束、不认识的令牌一律 nil。
    @MainActor static func draggedEntry(forToken token: String) -> DraggedEntry? {
        purgeExpired()
        return registry[token]?.entry
    }

    /// drop 侧识别：这个 provider 是不是本进程刚拖出来的。
    ///
    /// 只读令牌那一项数据，不解压、不兑现承诺——所以拿它来剔除内部拖拽
    /// 绝不会触发解压。没有令牌类型（外部文件、别的应用的 provider）直接 nil。
    @MainActor static func draggedEntry(for provider: NSItemProvider) async -> DraggedEntry? {
        await withCheckedContinuation { continuation in
            startTokenRead(provider) { continuation.resume(returning: $0) }
        }
    }

    /// `draggedEntry(for:)` 的回调版：令牌读取在调用这一刻**同步发起**。
    ///
    /// `performDrop` 的闭包一返回，AppKit 就可能已经释放拖拽会话，之后再对
    /// provider 调 `load*` 偶发拿不到数据。所以 drop 侧的读取不能推迟到
    /// `Task` 里，必须在这里、调用方返回之前就发起。回调切回主线程：
    /// `NSItemProvider` 的完成回调来自后台队列。
    @MainActor
    static func startTokenRead(_ provider: NSItemProvider,
                               completion: @escaping @MainActor @Sendable (DraggedEntry?) -> Void) {
        let type = tokenPasteboardType.rawValue
        guard provider.hasItemConformingToTypeIdentifier(type) else { return completion(nil) }
        // provider 不是 Sendable，完成块是 @Sendable 的：块里只碰 data 与 completion
        _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            let token = data.flatMap { String(data: $0, encoding: .utf8) }
            Task { @MainActor in completion(token.flatMap(draggedEntry(forToken:))) }
        }
    }

    // MARK: - 暂存条（应用内的拖入目标）

    /// 暂存条的 `onDrop(of:)` 只认令牌类型：外部文件（访达拖进来的）不匹配，
    /// 落到窗口整体的拖入处理上。上一版这里写成 `[.fileURL]` 又无条件 return true，
    /// 把拖到暂存条区域的外部文件静默吞掉了。
    @MainActor static let stashDropTypes: [UTType] = [tokenType]

    /// 同步判定：没有令牌类型的 provider 一律不接——即便 SwiftUI 把它递过来也不吞。
    static func stashAccepts(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { $0.hasItemConformingToTypeIdentifier(tokenPasteboardType.rawValue) }
    }

    /// 暂存条收到 drop：按令牌反查登记进暂存。不解压、不兑现承诺。
    @MainActor static func receiveStashDrop(_ providers: [NSItemProvider], model: ArchiveModel) async {
        for provider in providers {
            guard let item = await draggedEntry(for: provider) else { continue }
            model.addToStash(archive: item.archive, path: item.path, size: item.size)
        }
    }

    /// 暂存条 `performDrop` 闭包里的同步启动：令牌读取在返回**之前**发起
    /// （理由同 `startTokenRead`），回调在主线程登记进暂存。
    ///
    /// 返回值就是 `performDrop` 该返回的值：一个带令牌类型的 provider 都没有
    /// 时返回 `false`，与 `stashAccepts` 的同步判定一致。
    @MainActor
    @discardableResult
    static func startStashDrop(_ providers: [NSItemProvider], model: ArchiveModel) -> Bool {
        let tokenProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(tokenPasteboardType.rawValue) }
        guard !tokenProviders.isEmpty else { return false }
        for provider in tokenProviders {
            startTokenRead(provider) { item in
                guard let item else { return }
                model.addToStash(archive: item.archive, path: item.path, size: item.size)
            }
        }
        return true
    }

    /// 把令牌写到拖拽暂存板的第一项上（`draggingSession(_:willBeginAt:)` 里调用）。
    /// 只追加一个类型，不动文件承诺那些项。
    @discardableResult
    static func writeToken(_ token: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.setData(Data(token.utf8), forType: tokenPasteboardType)
    }

    // MARK: - 外部文件（访达拖进来的）

    /// drop 侧：先按令牌剔除自己拖出来的条目，再把剩下的解析成文件 URL。
    ///
    /// 顺序不能反：先 `loadObject` 会让 SwiftUI 把文件承诺兑现成一个临时副本
    /// （等于解压），再想剔除已经晚了。外部文件（访达拖进来的）没有令牌，
    /// 照常读 `public.file-url`，进入既有的打开 / 压缩流程。
    @MainActor static func externalFileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            if await draggedEntry(for: provider) != nil { continue }
            if let url = await fileURL(from: provider) { urls.append(url) }
        }
        return urls
    }

    /// `performDrop` 闭包里的同步启动：对 `providers` 的读取在**返回之前**发起。
    ///
    /// SwiftUI 的 `onDrop` 闭包一返回，AppKit 就可能已经释放拖拽会话；之后
    /// 再对 provider 调 `loadObject` / `loadDataRepresentation`，偶发拿不到数据——
    /// 用户看到的是「拖进来了却没反应」。以前的做法是先 `return true`，再在
    /// `Task { @MainActor in … }` 里读 provider，正踩在这个窗口上。现在每个
    /// provider 的读取都在这个函数返回前发起，回调只负责在主线程汇总、派发。
    ///
    /// 返回值就是 `performDrop` 该返回的值：
    /// - 有 provider 声明了 `public.file-url` → `true`，读到的 URL 按原顺序交给回调；
    /// - 一个都没有（全是内部条目，或根本不是文件）→ `false`，且不发起任何读取：
    ///   接受状态与实际行为一致，系统按「没放下」收场，而不是报告成功却什么都不做。
    ///
    /// 令牌类型不等于内部拖拽（令牌可能过期、被伪造），所以带令牌的 provider 仍
    /// 同步读令牌去确认；确认是内部条目就到此为止，不碰 URL——顺序同上，不能反。
    @MainActor
    @discardableResult
    static func startExternalFileURLs(
        from providers: [NSItemProvider],
        completion: @escaping @MainActor @Sendable ([URL]) -> Void
    ) -> Bool {
        let fileURLType = UTType.fileURL.identifier
        let tokenType = tokenPasteboardType.rawValue
        // 同步分类：按类型声明挑出要读的 provider。只有声明了文件 URL 的 drop 才算接下
        guard providers.contains(where: { $0.hasItemConformingToTypeIdentifier(fileURLType) }) else {
            return false
        }
        let candidates: [(index: Int, provider: NSItemProvider, hasToken: Bool)] = providers.enumerated()
            .compactMap { index, provider in
                let hasURL = provider.hasItemConformingToTypeIdentifier(fileURLType)
                let hasToken = provider.hasItemConformingToTypeIdentifier(tokenType)
                return hasURL || hasToken ? (index, provider, hasToken) : nil
            }
        let collector = ExternalURLCollector(count: candidates.count, completion: completion)
        for candidate in candidates {
            // 完成块都是 @Sendable 的：块里只带位次、汇总器和装进盒子的 provider
            let index = candidate.index
            let boxed = ProviderBox(candidate.provider)
            guard candidate.hasToken else {
                startFileURLRead(boxed.provider) { collector.resolve(index, with: $0) }
                continue
            }
            startTokenRead(boxed.provider) { entry in
                guard entry == nil else { return collector.resolve(index, with: nil) }
                startFileURLRead(boxed.provider) { collector.resolve(index, with: $0) }
            }
        }
        return true
    }

    /// 外部 provider 的文件 URL：先读 `public.file-url` 的数据表示，读不到再退回
    /// `loadObject`，两种桥接方式都认。
    @MainActor static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            startFileURLRead(provider) { continuation.resume(returning: $0) }
        }
    }

    /// `fileURL(from:)` 的回调版：读取在调用这一刻**同步发起**（理由见
    /// `startTokenRead`），回调来自后台队列。先读 `public.file-url` 的数据表示，
    /// 读不到再退回 `loadObject`——`loadObject` 的完成块是 `@Sendable` 的，
    /// provider 本身不是 Sendable，要带进去得装进盒子。
    nonisolated static func startFileURLRead(_ provider: NSItemProvider,
                                             completion: @escaping @Sendable (URL?) -> Void) {
        let type = UTType.fileURL.identifier
        guard provider.hasItemConformingToTypeIdentifier(type) else { return completion(nil) }
        let boxed = ProviderBox(provider)
        _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
            if let url = data.flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                return completion(url)
            }
            _ = boxed.provider.loadObject(ofClass: URL.self) { value, _ in completion(value) }
        }
    }

    // MARK: - 文件承诺

    /// 承诺的文件类型：访达与接收方据此决定能不能放。文件用扩展名对应的类型
    /// （认不出就是 `public.data`），目录用 `public.folder`。
    /// `NSFilePromiseProvider` 要求类型 conform 到 `public.data` 或
    /// `public.directory`，`public.item` 两边都不沾，直接抛异常。
    @MainActor static func promisedFileType(for entry: ArchiveEntry) -> UTType {
        if entry.isDirectory { return .folder }
        guard let type = UTType(filenameExtension: entry.ext), type.conforms(to: .data) else {
            return .data
        }
        return type
    }

    /// 装配一次拖拽。**不解压**：解压只发生在访达来兑现承诺的时候。
    /// 没有打开的归档、或连来源身份都取不到（没法证明「还是同一个文件」）
    /// 时返回 nil——这次拖不出去，也不能给一个交付不了的东西。
    @MainActor static func makeDrag(for entry: ArchiveEntry, model: ArchiveModel) -> Drag? {
        guard let source = model.makePayloadSource(), source.identity != nil else { return nil }
        let token = beginDrag(DraggedEntry(archive: source.frame.archive, path: entry.path,
                                           size: entry.size))
        let promise = Promise(entry: entry, model: model, source: source)
        let provider = NSFilePromiseProvider(fileType: promisedFileType(for: entry).identifier,
                                             delegate: promise)
        // delegate 是 weak 的；承诺在拖拽结束后才兑现，兑现者必须活到那时
        provider.userInfo = promise
        return Drag(provider: provider, promise: promise, token: token)
    }

    /// 文件承诺的兑现者：访达**落盘时**才调用 `write`，那时才做最终校验、才解压。
    final class Promise: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
        let entry: ArchiveEntry
        weak var model: ArchiveModel?
        /// 创建承诺时绑定的来源帧、密码与锁定代次：访达来要文件是以后的事
        let source: ArchiveModel.PayloadSource
        let fileName: String

        /// 测试钩子：副本已持有、还没开始往目标写的时候调用（「已公布期间」的那个窗口）
        @MainActor static var testingCopyStarted: ((URL) -> Void)?

        /// 兑现请求从这个队列发出来（主线程之外），`writePromiseTo` 里面再回主线程
        @MainActor private static let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.name = "com.rrzip.file-promise"
            queue.maxConcurrentOperationCount = 1
            return queue
        }()

        init(entry: ArchiveEntry, model: ArchiveModel, source: ArchiveModel.PayloadSource) {
            self.entry = entry
            self.model = model
            self.source = source
            self.fileName = entry.name
        }

        @MainActor func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                            fileNameForType fileType: String) -> String {
            fileName
        }

        @MainActor func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
            Self.queue
        }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                 writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            let done = CompletionBox(completionHandler)
            Task { @MainActor in
                done.body(await fulfill(to: url))
            }
        }

        /// 访达给了**最终要写的那个路径**（已含 `fileNameForType` 选好、重名也由
        /// 访达处理过的名字），把承诺的文件/目录写到那个路径上。每一步都是
        /// fail-closed：校验不过不写字节；写了之后被锁定就撤回。
        ///
        /// `url` 不是目标目录：再往里 `appendingPathComponent(fileName)` 会写到
        /// 一个不存在的路径上（`…/dest/说明.txt/说明.txt`），落盘必败。
        @MainActor func fulfill(to destination: URL) async -> Error? {
            guard let model else {
                return ArchiveError.tool("导出 \(entry.name) 失败：窗口已关闭")
            }
            // 1. 最终校验在这里：来源身份 + 锁定代次 + 窗口未关 + 当前未锁定。
            //    通过之后才拿到副本（命中缓存或此刻解压），之前不存在任何交付物
            let outcome = await model.heldPayloadURL(for: entry, source: source)
            guard let payload = outcome.url else {
                if let failure = outcome.failure { model.noteExportFailure(failure, entry: entry) }
                return ArchiveError.tool("导出 \(entry.name) 失败：来源已失效")
            }
            // 2. 载荷持有到拷贝结束，包括可能因切包而要卸载的镜像。
            defer { model.releaseHeldPayload(payload, source: source) }
            Self.testingCopyStarted?(payload)

            // 3. 写到访达给的那个路径（后台）。万一目标已被占着：不覆盖，同目录
            //    另存——但访达只认它给的那个路径，所以另存必须如实报错，不能
            //    「报告成功却写到了别的路径」
            let written = entry.isDirectory ? UniquePath.directory(destination) : UniquePath.file(destination)
            let relocated = written.path != destination.path
            let copy: Result<Void, Error> = await Task.detached {
                do {
                    try FileManager.default.copyItem(at: payload, to: written)
                    return .success(())
                } catch {
                    try? FileManager.default.removeItem(at: written)
                    return .failure(error)
                }
            }.value
            if case .failure(let error) = copy {
                // 不是解压失败：是往访达给的路径写不进去（磁盘满 / 权限），照实说
                model.status = "导出失败 · \(entry.name)"
                model.notice = "「\(entry.name)」写入目标文件夹失败，未能拖出"
                return error
            }
            // 4. 拷贝期间被锁定 / 换包：撤回刚写出的字节，不能让锁后的明文留在访达
            if let failure = model.validatePayloadSource(source) {
                try? FileManager.default.removeItem(at: written)
                model.noteExportFailure(failure, entry: entry)
                return ArchiveError.tool("导出 \(entry.name) 失败：来源在拷贝期间失效")
            }
            if relocated {
                model.status = "已另存 · \(entry.name)"
                model.notice = "目标已有同名文件，「\(entry.name)」已另存为 \(written.lastPathComponent)"
                return ArchiveError.tool("导出 \(entry.name) 失败：目标已被占用，已另存为 \(written.lastPathComponent)")
            }
            return nil
        }
    }
}

/// AppKit 回调块不是 `@Sendable`，跨到主线程要用盒子装一下。
private final class CompletionBox: @unchecked Sendable {
    let body: (Error?) -> Void
    init(_ body: @escaping (Error?) -> Void) { self.body = body }
}

/// `NSItemProvider` 不是 `Sendable`，而 `load*` 的完成块都是 `@Sendable` 的：
/// 要在完成块里再用同一个 provider（退回另一条桥接、或令牌确认后再读 URL），
/// 得先装进盒子。盒子里就是调用方手里那一个，只是把它原样带过一道编译器检查。
private final class ProviderBox: @unchecked Sendable {
    let provider: NSItemProvider
    init(_ provider: NSItemProvider) { self.provider = provider }
}

/// `startExternalFileURLs` 的汇总器。`NSItemProvider` 的完成回调来自后台队列，
/// 所以按位次记结果、加锁合并；最后一个回来才切回主线程派发。
private final class ExternalURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var slots: [Int: URL] = [:]
    private var pending: Int
    private let completion: @MainActor @Sendable ([URL]) -> Void

    init(count: Int, completion: @escaping @MainActor @Sendable ([URL]) -> Void) {
        pending = count
        self.completion = completion
    }

    /// 第 `index` 个 provider 的结果（nil = 没有文件 URL，跳过它）
    func resolve(_ index: Int, with url: URL?) {
        let finished: Bool = lock.withLock {
            if let url { slots[index] = url }
            pending -= 1
            return pending == 0
        }
        guard finished else { return }
        let urls = lock.withLock { slots.keys.sorted().compactMap { slots[$0] } }
        Task { @MainActor in completion(urls) }
    }
}
