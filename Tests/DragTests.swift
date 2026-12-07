// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Foundation
import UniformTypeIdentifiers

/// 条目拖出：对外是文件承诺，对内是一次性令牌。
///
/// 访达在**落盘时**才向源应用要文件：`EntryDrag.Promise.fulfill` 就是那个
/// 「访达来了」的时刻，所有交付类测试都从它进入，与真机上
/// `NSFilePromiseReceiver` 的调用是同一个入口。
func runDragTests() {
    testFilePromiseProvider()
    testPromiseItemExposesNoPayload()
    testTokenIdentifiesInternalDrops()
    testExternalFilesStillResolve()
    testStashBarOnlyAcceptsTokenDrops()
    testDirectoryExport()
    testPromiseDeliversIndependentCopy()
    testPromiseWritesDirectoryTree()
    testDragSourceStaysBound()
    testDragSourceRejectsReplacedFile()
    testLockedArchiveDoesNotDeliverHeldCopy()
    testLockedArchiveNeverPublishesDecryptedPayload()
    testLockedArchiveStaysLockedUntilPasswordVerified()
    testCacheClearDuringDeliveryKeepsDeliveredCopy()
    testLockDuringDeliveryWithdrawsCopy()
    testInternalDragAndCancelDoNotExtract()
    testLockRetiresDiscardedPayload()
    testPayloadCacheKeyedBySourceIdentity()
    testInPlaceOverwriteInvalidatesSource()
    testStaleFrameProviderDoesNotDeliverReplacedArchive()
    testInPlaceOverwriteKeepingTimestampsInvalidatesSource()
    testWaiterPathReplacedFailsOnItsOwn()
    testCollidingSourcesStaySeparate()
    testSamePathVersionsDoNotShareWaiters()
    testPayloadOwnersAreBounded()
    testLoadRejectsArchiveReplacedDuringListing()
    testRejectedLoadDoesNotKeepPassword()
    testLockDuringReloadKeepsArchiveLocked()
    testLockBeforeFirstAwaitKeepsArchiveLocked()
    testEndDragDelaysTokenInvalidation()
    testDropStartsProviderLoadsSynchronously()
}

// MARK: - 测试脚手架

/// 像访达落盘时那样向承诺要文件：同步等结果。
/// 访达给的是**最终要写的那个路径**（`fileNameForType` 选好的名字已经拼上，
/// 重名也由访达处理过）；不指定时按访达的做法在临时目录里拼出来。
/// 返回访达给的那个路径与结果盒。
@MainActor
private func fulfill(_ promise: EntryDrag.Promise, to target: URL? = nil) -> (URL, DeliveryBox) {
    let target = target ?? dropDirectory().appendingPathComponent(promisedName(of: promise))
    let box = DeliveryBox()
    Task { @MainActor in
        let error = await promise.fulfill(to: target)
        box.set(error)
    }
    return (target, box)
}

/// 访达选默认名用的就是这个回调
@MainActor
private func promisedName(of promise: EntryDrag.Promise) -> String {
    let provider = NSFilePromiseProvider(fileType: UTType.data.identifier, delegate: promise)
    return promise.filePromiseProvider(provider, fileNameForType: provider.fileType)
}

/// 访达给承诺的目标目录
private func dropDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drop-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 目录下的直接子项名（排序）
private func children(of directory: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

private final class DeliveryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?
    private var finished = false
    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return storedError
    }
    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }
    func set(_ error: Error?) {
        lock.lock(); defer { lock.unlock() }
        storedError = error
        finished = true
    }
}

/// 只带一个令牌数据表示的 provider（drop 侧从暂存板项建出来的那种）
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

/// 只带 `public.file-url` 数据表示的 provider（访达拖文件进来的另一种桥接）
private func fileURLProvider(_ url: URL) -> NSItemProvider {
    let provider = NSItemProvider()
    provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
        completion(url.dataRepresentation, nil)
        return nil
    }
    return provider
}

/// drop 侧识别：同步等结果
@MainActor
private func lookup(_ provider: NSItemProvider) -> EntryDrag.DraggedEntry? {
    var result: EntryDrag.DraggedEntry?
    var done = false
    Task { @MainActor in
        result = await EntryDrag.draggedEntry(for: provider)
        done = true
    }
    _ = waitUntil(5) { done }
    return result
}

/// 外部文件 URL 的解析：同步等结果
@MainActor
private func externalURLs(_ providers: [NSItemProvider]) -> [URL] {
    var result: [URL] = []
    var done = false
    Task { @MainActor in
        result = await EntryDrag.externalFileURLs(from: providers)
        done = true
    }
    _ = waitUntil(5) { done }
    return result
}

/// 把一次拖拽写进一个独立的暂存板：源端写了什么，drop 侧就读到什么
/// （SwiftUI `onDrop` 给的 provider 正是由暂存板项建出来的）。
private func dropSideProvider(for drag: EntryDrag.Drag) -> (NSItemProvider, [String])? {
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("rrzip-test-drag-\(UUID().uuidString)"))
    guard pasteboard.writeObjects([drag.provider]),
          EntryDrag.writeToken(drag.token, to: pasteboard),
          let item = pasteboard.pasteboardItems?.first else { return nil }
    // SwiftUI `onDrop` 给的 provider 由暂存板项建出来。公开 API 没有这条桥，这里按
    // 同样的方式手工桥接：只桥接**立即写入**的类型（承诺那几项是延迟提供的，
    // 直接读会触发兑现流程，和 drop 侧识别无关）
    let provider = NSItemProvider()
    let immediate: Set<String> = [EntryDrag.tokenPasteboardType.rawValue,
                                  "com.apple.pasteboard.promised-file-content-type",
                                  "com.apple.NSFilePromiseItemMetaData"]
    for type in item.types where immediate.contains(type.rawValue) {
        guard let data = item.data(forType: type) else { continue }
        provider.registerDataRepresentation(forTypeIdentifier: type.rawValue, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
    }
    return (provider, item.types.map(\.rawValue))
}

/// 造一个含 `说明.txt`（hello）与目录 `照片/`（a.jpg）的 zip 并打开
@MainActor
private func openHelloZip(label: String) -> (model: ArchiveModel, zip: URL, entry: ArchiveEntry,
                                            photos: ArchiveEntry)? {
    let fm = FileManager.default
    let work = fm.temporaryDirectory
        .appendingPathComponent("rrzip-drag-hello-\(UUID().uuidString)", isDirectory: true)
    let src = work.appendingPathComponent("src", isDirectory: true)
    try? fm.createDirectory(at: src.appendingPathComponent("照片"), withIntermediateDirectories: true)
    try? Data("hello\n".utf8).write(to: src.appendingPathComponent("说明.txt"))
    try? Data("A".utf8).write(to: src.appendingPathComponent("照片/a.jpg"))
    let zip = work.appendingPathComponent("文件.zip")
    guard runTool("/usr/bin/zip", ["-X", "-q", "-r", zip.path, "说明.txt", "照片"], cwd: src) == 0 else {
        expect(false, "\(label) 测试归档生成成功")
        return nil
    }
    let model = ArchiveModel()
    model.open(url: zip)
    guard waitUntil(20, { model.current?.archive == zip }),
          let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }),
          let photos = model.current?.entries.first(where: { $0.name == "照片" && $0.isDirectory }) else {
        expect(false, "\(label) 归档没打开")
        return nil
    }
    return (model, zip, entry, photos)
}

// MARK: - 文件承诺 provider

/// 文件承诺 provider：对外只有一份「将来落盘的文件」的类型信息，没有 URL、没有载荷。
/// 承诺兑现之前一个字节都不解压；兑现发生在拖拽结束之后也照常成立。
private func testFilePromiseProvider() {
    print("拖拽 · 文件承诺 provider")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (model, _, entry, photos) = openHelloZip(label: "承诺会话") else { return }

        // 1. 装配：是文件承诺，类型按扩展名，名字与列表一致
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "条目能装配承诺")
            return
        }
        expect((NSDraggingItem(pasteboardWriter: drag.provider).item as AnyObject) === drag.provider,
               "拖拽项就是文件承诺 provider（NSPasteboardWriting）")
        expect((drag.provider.delegate as? NSObject) === drag.promise, "兑现者是承诺对象")
        expect((drag.provider.userInfo as? NSObject) === drag.promise,
               "兑现者由 provider 持有：delegate 是 weak 的，而兑现发生在拖拽结束之后")
        let fileType = UTType(drag.provider.fileType)
        expect(fileType?.conforms(to: .data) == true, "文件类型 conform 到 public.data（NSFilePromiseProvider 的硬性要求）",
               drag.provider.fileType)
        expect(fileType == UTType.plainText, "文本条目的承诺类型按扩展名识别", drag.provider.fileType)
        expect(drag.promise.filePromiseProvider(drag.provider, fileNameForType: drag.provider.fileType) == "说明.txt",
               "承诺的文件名与列表一致")
        guard let dirDrag = EntryDrag.makeDrag(for: photos, model: model) else {
            expect(false, "目录条目能装配承诺")
            return
        }
        expect(dirDrag.provider.fileType == UTType.folder.identifier, "目录条目的承诺类型是 public.folder",
               dirDrag.provider.fileType)
        let unknown = ArchiveEntry(path: "x.no-such-ext", size: 1, modified: "", mode: "-")
        expect(EntryDrag.promisedFileType(for: unknown).conforms(to: .data), "认不出扩展名的条目也 conform 到 public.data")
        expect(EntryDrag.promisedFileType(for: ArchiveEntry(path: "x.app", size: 0, modified: "", mode: "d")) == .folder,
               "目录的承诺类型是文件夹")

        // 2. 暂存板上没有 URL、没有内部载荷：只有文件承诺那几项
        let types = drag.provider.writableTypes(for: NSPasteboard(name: .drag)).map(\.rawValue)
        expect(types.contains("com.apple.NSFilePromiseItemMetaData"), "写的是文件承诺项", "\(types)")
        expect(!types.contains(UTType.fileURL.identifier), "没有 public.file-url：没有任何公布出去的地址")
        expect(!types.contains(UTType.data.identifier), "没有把任何东西当 public.data 写出去")
        expect(!types.contains("com.rrzip.entry") && !types.contains("com.rrzip.entry-drag"),
               "内部载荷类型不再对外暴露")

        // 3. 承诺兑现之前：不解压、不建目录（以前 provider 一创建就预热解压）
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        expect(model.extractingPayloadCount == 0 && model.cachedPayloadCount == 0
               && model.payloadDirectoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "创建承诺不解压")

        // 4. 兑现：访达落盘时才来要文件，字节逐一致
        let fm = FileManager.default
        let (target, box) = fulfill(drag.promise)
        expect(waitUntil(30) { box.isFinished }, "承诺兑现完成")
        expect(box.error == nil, "兑现没有报错", box.error.map { "\($0)" } ?? "")
        let dest = target.deletingLastPathComponent()
        expect(target.lastPathComponent == "说明.txt", "访达给的路径就是 fileNameForType 的名字")
        expect(fm.contents(atPath: target.path) == Data("hello\n".utf8), "落盘字节与归档一致")
        var isDir: ObjCBool = false
        expect(fm.fileExists(atPath: target.path, isDirectory: &isDir) && !isDir.boolValue,
               "访达给的那个路径就是文件本体，不是目录")
        expect(!fm.fileExists(atPath: target.appendingPathComponent("说明.txt").path),
               "没有多写出一层「说明.txt/说明.txt」")
        expect(children(of: dest) == ["说明.txt"], "目标目录里只有承诺的那一个文件", "\(children(of: dest))")
        expect(model.cachedPayloadCount == 1, "兑现后副本进了缓存索引（下次直接命中）", "\(model.cachedPayloadCount)")

        // 5. 目标路径已被占着（理论上访达已处理重名，这里是兜底）：不覆盖，同目录另存，
        //    并且如实报错——访达只认它给的那个路径，不能报告成功却写到了别处
        try? Data("别人的".utf8).write(to: target)
        let (sameTarget, againBox) = fulfill(drag.promise, to: target)
        expect(waitUntil(30) { againBox.isFinished }, "兜底兑现回调来了")
        expect(againBox.error != nil, "另存时如实报错（不是报告成功）")
        expect(sameTarget == target, "给承诺的仍是原路径")
        expect(fm.contents(atPath: target.path) == Data("别人的".utf8), "不覆盖已有文件")
        expect(fm.contents(atPath: dest.appendingPathComponent("说明 2.txt").path) == Data("hello\n".utf8),
               "按序号另存到同目录", "\(children(of: dest))")
        expect(model.notice?.contains("另存") == true, "应用内提示说明了另存", model.notice ?? "nil")

        // 6. 没有打开的归档：装配不出承诺（这次拖不出去，而不是拖一个交付不了的东西）
        let empty = ArchiveModel()
        expect(EntryDrag.makeDrag(for: entry, model: empty) == nil, "没有打开的归档时不装配承诺")

        // 7. 兑现可能发生在拖拽结束之后：令牌作废不影响兑现
        guard let late = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "再次装配承诺")
            return
        }
        EntryDrag.endDrag(late.token)
        expect(EntryDrag.activeTokenCount == 0, "拖拽结束后令牌作废")
        let (lateDest, lateBox) = fulfill(late.promise)
        expect(waitUntil(30) { lateBox.isFinished } && lateBox.error == nil, "会话结束后承诺仍能兑现",
               lateBox.error.map { "\($0)" } ?? "")
        expect(lateDest.lastPathComponent == "说明.txt" && fm.contents(atPath: lateDest.path) == Data("hello\n".utf8),
               "会话结束后兑现的字节一致")
    }
}

/// 跨线程交接用的小盒子：loadFileRepresentation 的回调不一定在主线程
private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL?
    private var storedContents: Data?
    private var storedError: Error?
    private var finished = false
    var value: URL? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    var contents: Data? {
        lock.lock(); defer { lock.unlock() }
        return storedContents
    }
    var error: Error? {
        lock.lock(); defer { lock.unlock() }
        return storedError
    }
    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }
    func set(_ url: URL?, contents: Data?, error: Error? = nil) {
        lock.lock(); defer { lock.unlock() }
        stored = url
        storedContents = contents
        storedError = error
        finished = true
    }
}


/// 承诺项写进暂存板之后，谁也读不出内部载荷，也没有任何文件 URL。
/// 以前的泄漏路径：`com.rrzip.entry`（conforms to `public.data`）那串
/// 「包\x1F条目\x1F大小」被访达当文件内容落盘成 55 字节。
private func testPromiseItemExposesNoPayload() {
    print("拖拽 · 承诺项上读不出内部载荷")
    MainActor.assumeIsolated {
        guard let (model, _, entry, _) = openHelloZip(label: "暂存板会话"),
              let drag = EntryDrag.makeDrag(for: entry, model: model),
              let (dropSide, types) = dropSideProvider(for: drag) else {
            expect(false, "承诺项写进暂存板")
            return
        }
        expect(types.contains("com.apple.NSFilePromiseItemMetaData"), "暂存板项是文件承诺", "\(types)")
        expect(types.contains(EntryDrag.tokenPasteboardType.rawValue), "令牌追加在同一项上")
        expect(!types.contains(UTType.fileURL.identifier), "没有 public.file-url 数据项",
               "\(types)")
        expect(!types.contains(UTType.data.identifier), "没有 public.data 数据项")
        expect(!types.contains("com.rrzip.entry") && !types.contains("com.rrzip.entry-drag"),
               "内部载荷类型不再对外暴露")
        expect(!dropSide.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               "drop 侧 provider 没有文件 URL")
        expect(!dropSide.hasItemConformingToTypeIdentifier("com.rrzip.entry"),
               "暂存条的内部类型不在 provider 上")
        expect(!dropSide.hasItemConformingToTypeIdentifier("com.rrzip.entry-drag"),
               "来源标记不在 provider 上")

        // 旧的那条泄漏路径：以 public.data 兼容的类型去读——什么都读不到
        let box = ResultBox()
        dropSide.loadDataRepresentation(forTypeIdentifier: UTType.data.identifier) { data, error in
            box.set(nil, contents: data, error: error)
        }
        expect(waitUntil(5) { box.isFinished }, "public.data 请求有结果")

        let text = box.contents.flatMap { String(data: $0, encoding: .utf8) }
        expect(text == nil, "public.data 读不出任何载荷（尤其不是「包\\u{1F}条目\\u{1F}大小」）", text ?? "nil")

        // 兑现之后：缓存里有了副本，但暂存板上仍然没有公布任何地址
        expectFulfillDelivers(drag.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "兑现")
        expect(model.cachedPayloadCount == 1, "副本在缓存里")
    }
}

/// 复审用例 5：内部识别靠一次性令牌。
///
/// - 每次拖拽一个随机令牌，写在拖拽暂存板的第一项上；drop 侧（SwiftUI `onDrop`
///   给的 provider 由暂存板项建出来）读令牌反查登记表。
/// - 外部 provider 伪造同一个 URL、或猜令牌，都不算内部拖拽。
/// - 拖拽结束 / 取消 / 失败令牌立刻作废；结束回调没来也有 TTL 兜底。
/// - 跨窗进共享暂存照常工作。
private func testTokenIdentifiesInternalDrops() {
    print("拖拽 · 一次性令牌识别内部拖拽")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (model, zip, entry, photos) = openHelloZip(label: "令牌会话") else { return }
        let fm = FileManager.default

        // 1. 同一时刻只有一条拖拽会话：新会话开始，旧令牌作废
        guard let first = EntryDrag.makeDrag(for: entry, model: model),
              let drag = EntryDrag.makeDrag(for: photos, model: model) else {
            expect(false, "装配两次承诺")
            return
        }
        expect(EntryDrag.activeTokenCount == 1, "登记表只留最新一条会话", "\(EntryDrag.activeTokenCount)")
        expect(EntryDrag.draggedEntry(forToken: first.token) == nil, "上一条会话的令牌已作废")
        let folderDrag = EntryDrag.DraggedEntry(archive: zip, path: photos.path, size: photos.size, kind: photos.kind)
        expect(EntryDrag.draggedEntry(forToken: drag.token) == folderDrag,
               "令牌反查出登记的条目")

        // 2. drop 侧：从暂存板项建出来的 provider 读令牌反查（目录没有载荷，也只能靠令牌）
        guard let (dropSide, types) = dropSideProvider(for: drag) else {
            expect(false, "承诺项写进暂存板")
            return
        }
        expect(types.contains(EntryDrag.tokenPasteboardType.rawValue), "令牌在暂存板项上")
        expect(dropSide.hasItemConformingToTypeIdentifier(EntryDrag.tokenPasteboardType.rawValue),
               "drop 侧 provider 带着令牌类型")
        expect(!dropSide.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               "drop 侧 provider 上没有文件 URL（识别不走 URL）")
        let found = lookup(dropSide)
        expect(found == folderDrag,
               "drop 侧按令牌识别出内部拖拽", found?.path ?? "nil")

        // 3. 跨窗进共享暂存：另一个窗口的模型按同一条令牌登记，不解压
        guard let fileDrag = EntryDrag.makeDrag(for: entry, model: model),
              let (fileDrop, _) = dropSideProvider(for: fileDrag) else {
            expect(false, "文件条目装配承诺")
            return
        }
        let other = ArchiveModel()
        guard let item = lookup(fileDrop) else {
            expect(false, "另一窗口按令牌识别")
            return
        }
        other.addToStash(item)
        expect(other.stash.count == 1 && other.stash.first?.path == "说明.txt", "跨窗：另一窗口按令牌识别并进暂存")
        expect(other.isStashVisible, "暂存条自动显示")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "进暂存不解压")

        // 4. 外部 provider 伪造：同一个载荷 URL、猜错的令牌、访达的文件——都不算内部拖拽
        var copy: URL?
        model.payloadURL(for: entry) { copy = $0 }
        expect(waitUntil(20) { copy != nil }, "解出一份副本")
        expect(lookup(fileURLProvider(copy!)) == nil, "外部 provider 伪造同一载荷 URL：不算内部拖拽")
        expect(lookup(NSItemProvider(contentsOf: zip)!) == nil, "访达拖进来的文件不算内部拖拽")
        expect(lookup(tokenProvider("00000000-0000-0000-0000-000000000000")) == nil, "猜错的令牌不算内部拖拽")
        expect(lookup(NSItemProvider()) == nil, "什么都没有的 provider 不算内部拖拽")
        expect(lookup(tokenProvider(fileDrag.token))
               == EntryDrag.DraggedEntry(archive: zip, path: entry.path, size: entry.size, kind: entry.kind),
               "拖拽进行中：拿着真令牌来的 provider 算内部拖拽")

        // 5. 拖拽结束（完成 / 取消 / 失败）：令牌立刻作废，拿着同一个令牌再来也不算
        EntryDrag.endDrag(fileDrag.token)
        expect(EntryDrag.activeTokenCount == 0, "拖拽结束后登记表清空")
        expect(lookup(fileDrop) == nil, "拖拽结束后 drop 侧 provider 的令牌失效")
        expect(lookup(tokenProvider(fileDrag.token)) == nil, "拖拽结束后拿着同一个令牌再来不算内部拖拽")

        // 6. TTL 兜底：结束回调没来也会过期
        let oldTTL = EntryDrag.tokenTTL
        EntryDrag.tokenTTL = 0.05
        guard let ttl = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "TTL 会话装配承诺")
            EntryDrag.tokenTTL = oldTTL
            return
        }
        expect(lookup(tokenProvider(ttl.token)) != nil, "TTL 之内令牌有效")
        expect(waitUntil(2) { EntryDrag.activeTokenCount == 0 }, "令牌到期自动作废")
        expect(lookup(tokenProvider(ttl.token)) == nil, "过期令牌不算内部拖拽")
        EntryDrag.tokenTTL = oldTTL
        expect(fm.fileExists(atPath: zip.path), "归档还在")
    }
}

/// 外部文件（访达拖进来的）照常解析成文件 URL，进入既有的打开 / 压缩流程。
/// 内部条目混在里面时按令牌剔除，而且剔除不解压、不兑现承诺。
private func testExternalFilesStillResolve() {
    print("拖拽 · 外部文件照常进入打开 / 压缩流程")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-external-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        guard let (model, zip, entry, _) = openHelloZip(label: "外部文件会话") else { return }
        let plain = work.appendingPathComponent("普通文件.txt")
        try? Data("plain".utf8).write(to: plain)

        // 1. 文件表示的 provider（SwiftUI 为访达拖拽建的那种）与只带 URL 数据的 provider
        let finderZip = NSItemProvider(contentsOf: zip)!
        let plainProvider = NSItemProvider(contentsOf: plain)!
        expect(externalURLs([finderZip]) == [zip], "文件表示的 provider 解析出文件 URL",
               "\(externalURLs([finderZip]).map(\.path))")
        expect(externalURLs([fileURLProvider(plain)]) == [plain], "只有 public.file-url 数据的 provider 也解析")
        expect(externalURLs([finderZip, plainProvider]) == [zip, plain], "多个文件一起解析")

        // 2. 内部条目混在里面：按令牌剔除，只留外部文件
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺")
            return
        }
        expect(externalURLs([tokenProvider(drag.token), finderZip]) == [zip], "内部条目被剔除，外部文件保留")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0,
               "剔除内部条目不解压、不兑现承诺")

        // 3. 没有文件 URL 的 provider 跳过
        let text = NSItemProvider()
        text.registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
            completion(Data("hi".utf8), nil)
            return nil
        }
        expect(externalURLs([text]).isEmpty, "没有文件 URL 的 provider 跳过")

        // 4. 解析出来的 URL 进入既有的打开流程
        let target = ArchiveModel()
        target.open(url: zip)
        expect(waitUntil(20, { target.current?.archive == zip }), "拖进来的压缩包按既有的打开流程打开")

        // 5. 伪造：外部 provider 指着载荷 URL——按外部文件处理，不当内部拖拽
        var copy: URL?
        model.payloadURL(for: entry) { copy = $0 }
        expect(waitUntil(20, { copy != nil }), "解出一份副本")
        let forged = fileURLProvider(copy!)
        expect(lookup(forged) == nil, "外部 provider 伪造同一载荷 URL：不算内部拖拽")
        expect(externalURLs([forged]) == [copy!], "伪造的 URL 按外部文件走既有的打开流程")
        expect(model.cachedPayloadCount == 1, "解析伪造 URL 没有触发任何解压")
    }
}

/// 暂存条的拖入目标只认令牌：外部文件拖到暂存条区域不会被它接住（上一版
/// `onDrop(of: [.fileURL])` 又无条件 `return true`，把拖到暂存条区域的外部文件
/// 静默吞掉了），而是落到窗口整体的拖入处理；即便 SwiftUI 把外部 provider 递过来也不接。
private func testStashBarOnlyAcceptsTokenDrops() {
    print("拖拽 · 暂存条不吞外部文件")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-stash-drop-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        guard let (model, _, entry, _) = openHelloZip(label: "暂存条会话") else { return }
        let plain = work.appendingPathComponent("普通文件.txt")
        try? Data("plain".utf8).write(to: plain)

        // 1. 暂存条声明的拖入类型只有令牌：外部文件（public.file-url）匹配不上
        expect(EntryDrag.stashDropTypes == [EntryDrag.tokenType], "暂存条只声明令牌类型",
               "\(EntryDrag.stashDropTypes.map(\.identifier))")
        expect(!EntryDrag.stashDropTypes.contains(.fileURL) && !EntryDrag.stashDropTypes.contains(.data)
               && !EntryDrag.stashDropTypes.contains(.item),
               "外部文件不会匹配暂存条的拖入目标")

        // 2. 同步判定：外部 provider 不接（不 return true 吞掉），交给窗口整体处理
        let finder = NSItemProvider(contentsOf: plain)!
        expect(!EntryDrag.stashAccepts([finder]), "外部文件：暂存条不接")
        expect(!EntryDrag.stashAccepts([fileURLProvider(plain)]), "只有 public.file-url 数据的 provider 也不接")
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺")
            return
        }
        expect(EntryDrag.stashAccepts([tokenProvider(drag.token)]), "自己的条目：接")
        expect(EntryDrag.stashAccepts([finder, tokenProvider(drag.token)]), "混着外部文件：接（外部那份不进暂存）")

        // 3. 即便外部 provider 被递进来：暂存不变、不解压；只有带令牌的条目进暂存
        var done = false
        Task { @MainActor in
            await EntryDrag.receiveStashDrop([finder], model: model)
            done = true
        }
        expect(waitUntil(5) { done }, "外部文件的那次 drop 处理完")
        expect(model.stash.isEmpty && model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0,
               "外部文件进暂存条：不登记、不解压（由窗口整体的拖入处理）")
        done = false
        Task { @MainActor in
            await EntryDrag.receiveStashDrop([tokenProvider(drag.token), finder], model: model)
            done = true
        }
        expect(waitUntil(5) { done }, "混合 drop 处理完")
        expect(model.stash.count == 1 && model.stash.first?.path == "说明.txt", "只有带令牌的条目进了暂存",
               "\(model.stash.map(\.path))")
        expect(model.isStashVisible, "暂存条自动显示")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0, "进暂存不解压")

        let other = ArchiveModel()
        for kind: EntryKind in [.symlink(target: "说明.txt"), .alias(target: "/Applications")] {
            let link = ArchiveEntry(path: "快捷方式", size: 1, modified: "", mode: "-", kind: kind)
            guard let drag = EntryDrag.makeDrag(for: link, model: model) else {
                return expect(false, "装配 \(link.kindDisplayName) 拖拽")
            }
            defer { EntryDrag.endDrag(drag.token) }
            let provider = tokenProvider(drag.token)
            done = false
            Task {
                await EntryDrag.receiveStashDrop([provider], model: other)
                done = true
            }
            expect(waitUntil(5) { done } && other.stash.isEmpty && !other.isStashVisible,
                   "另一窗口的暂存条不登记\(link.kindDisplayName)")
        }
    }
}

/// 目录拖出：必须连后代一起导出。
///
/// 界面里的目录有两种：归档里真有的目录记录（显式），以及按文件路径推导出来的
/// （隐式）。隐式目录在 `entries` 里没有自己那一条，只解 `[entry.path]` 会拿到
/// 0 个文件——访达里就是「拖出去没反应」。
func testDirectoryExport() {
    print("拖拽 · 目录导出")
    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-dir-\(UUID().uuidString)", isDirectory: true)
    let src = work.appendingPathComponent("src", isDirectory: true)
    try? FileManager.default.createDirectory(at: src.appendingPathComponent("photos/nested"),
                                             withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: src.appendingPathComponent("empty"),
                                             withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    try? Data("A".utf8).write(to: src.appendingPathComponent("photos/a.jpg"))
    try? Data("B".utf8).write(to: src.appendingPathComponent("photos/b.jpg"))
    try? Data("C".utf8).write(to: src.appendingPathComponent("photos/nested/c.txt"))

    // 1. 隐式目录的 zip：只有文件记录，没有 photos/ 这一条
    let implicitZip = work.appendingPathComponent("implicit.zip")
    runTool("/usr/bin/zip", ["-X", "-q", implicitZip.path,
                             "photos/a.jpg", "photos/b.jpg", "photos/nested/c.txt"], cwd: src)

    // 2. 显式目录的 zip：带 photos/ 与空目录 empty/
    let explicitZip = work.appendingPathComponent("explicit.zip")
    runTool("/usr/bin/zip", ["-X", "-q", "-r", explicitZip.path, "photos", "empty"], cwd: src)

    expectDirectoryExport(implicitZip, label: "隐式目录 zip", expectsExplicitEntry: false)
    expectDirectoryExport(explicitZip, label: "显式目录 zip", expectsExplicitEntry: true)

    // 3. 显式目录的 7z（引擎不在就跳过，不让它把整套测试带红）
    let sevenZip = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Assets/7zz")
    if FileManager.default.isExecutableFile(atPath: sevenZip.path) {
        let explicit7z = work.appendingPathComponent("explicit.7z")
        runTool(sevenZip.path, ["a", "-t7z", "-y", explicit7z.path, "photos", "empty"], cwd: src)
        expectDirectoryExport(explicit7z, label: "显式目录 7z", expectsExplicitEntry: true)
    } else {
        print("  · 跳过 7z：Assets/7zz 不存在")
    }
}

private func expectDirectoryExport(_ archive: URL, label: String, expectsExplicitEntry: Bool) {
    MainActor.assumeIsolated {
    let model = ArchiveModel()
    model.open(url: archive)
    guard waitUntil(20, { model.current != nil }), let frame = model.current else {
        expect(false, "\(label) 没打开")
        return
    }

    let hasExplicit = frame.entries.contains { $0.path == "photos/" }
    expect(hasExplicit == expectsExplicitEntry, "\(label) 目录记录符合预期",
           "实际 explicit=\(hasExplicit)")

    guard let dir = model.entries(at: "").first(where: { $0.name == "photos" && $0.isDirectory }) else {
        expect(false, "\(label) 列表里没有 photos 目录")
        return
    }
    var result: URL?
    var done = false
    model.payloadURL(for: dir) { url in
        result = url
        done = true
    }
    expect(waitUntil(60, { done }), "\(label) 导出完成")
    guard let exported = result else {
        expect(false, "\(label) 导出失败（返回 nil）")
        return
    }
    let fm = FileManager.default
    expect(fm.fileExists(atPath: exported.appendingPathComponent("a.jpg").path),
           "\(label) 后代文件已导出")
    expect(fm.fileExists(atPath: exported.appendingPathComponent("nested/c.txt").path),
           "\(label) 子目录已重建")
    let text = try? String(contentsOf: exported.appendingPathComponent("nested/c.txt"),
                           encoding: .utf8)
    expect(text == "C", "\(label) 内容正确", "实际 \(text ?? "nil")")

    if expectsExplicitEntry {
        guard let empty = model.entries(at: "").first(where: { $0.name == "empty" && $0.isDirectory }) else {
            expect(false, "\(label) 列表里没有 empty 目录")
            return
        }
        var emptyURL: URL?
        var emptyDone = false
        model.payloadURL(for: empty) { url in
            emptyURL = url
            emptyDone = true
        }
        expect(waitUntil(30, { emptyDone }), "\(label) 空目录导出完成")
        expect(emptyURL != nil, "\(label) 显式空目录也能导出")
    }
    }
}

@discardableResult
private func runTool(_ path: String, _ args: [String], cwd: URL) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.currentDirectoryURL = cwd
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return -1
    }
    return process.terminationStatus
}


// MARK: - 兑现：访达落盘时的交付

/// 访达落盘的是**独立的副本**，不是指向缓存的地址：兑现完再清缓存，
/// 访达那份不受影响；缓存里的副本只是可复用的中间产物。
private func testPromiseDeliversIndependentCopy() {
    print("拖拽 · 交付的是独立副本")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (model, _, entry, _) = openHelloZip(label: "独立副本会话") else { return }
        let fm = FileManager.default
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺")
            return
        }
        guard let delivered = expectFulfillDelivers(drag.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "兑现") else { return }
        expect(model.cachedPayloadCount == 1, "缓存里留了一份可复用的副本", "\(model.cachedPayloadCount)")
        let report = model.clearCaches()
        expect(report.succeeded, "没有占用时清缓存成功", report.text)
        expect(model.cachedPayloadCount == 0, "缓存副本已清")
        expect(fm.contents(atPath: delivered.path) == Data("hello\n".utf8),
               "访达那份不受清缓存影响")
        expectFulfillDelivers(drag.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "清缓存后再次兑现（重新解压）")
    }
}

/// 目录条目的承诺：兑现出来的是**目录**，后代齐全，显式空目录也保留——
/// 这是「目录拖出去什么都没落盘」的直接回归。承诺类型必须是 `public.folder`。
private func testPromiseWritesDirectoryTree() {
    print("拖拽 · 目录条目的承诺")
    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drag-dirrep-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let src = work.appendingPathComponent("src", isDirectory: true)
    try? FileManager.default.createDirectory(at: src.appendingPathComponent("照片/nested"), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try? Data("A".utf8).write(to: src.appendingPathComponent("照片/a.jpg"))
    try? Data("C".utf8).write(to: src.appendingPathComponent("照片/nested/c.txt"))
    let implicitZip = work.appendingPathComponent("implicit.zip")
    let explicitZip = work.appendingPathComponent("explicit.zip")
    guard runTool("/usr/bin/zip", ["-X", "-q", implicitZip.path, "照片/a.jpg", "照片/nested/c.txt"], cwd: src) == 0,
          runTool("/usr/bin/zip", ["-X", "-q", "-r", explicitZip.path, "照片", "empty"], cwd: src) == 0 else {
        expect(false, "目录测试归档生成成功")
        return
    }

    MainActor.assumeIsolated {
        let model = ArchiveModel()
        @MainActor func check(_ entry: ArchiveEntry, label: String, descendants: [String]) {
            guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
                expect(false, "\(label)：装配承诺")
                return
            }
            expect(drag.provider.fileType == UTType.folder.identifier, "\(label)：承诺类型是文件夹", drag.provider.fileType)
            let (delivered, box) = fulfill(drag.promise)
            expect(waitUntil(30) { box.isFinished }, "\(label)：兑现回调来了")
            expect(box.error == nil, "\(label)：兑现成功", box.error.map { "\($0)" } ?? "")
            let dest = delivered.deletingLastPathComponent()
            expect(delivered.lastPathComponent == entry.name, "\(label)：访达给的路径就是目录本身")
            var isDir: ObjCBool = false
            expect(FileManager.default.fileExists(atPath: delivered.path, isDirectory: &isDir) && isDir.boolValue,
                   "\(label)：交付的是目录，不是文件")
            for child in descendants {
                expect(FileManager.default.fileExists(atPath: delivered.appendingPathComponent(child).path),
                       "\(label)：\(child) 在交付的目录里")
            }
            expect(!FileManager.default.fileExists(atPath: delivered.appendingPathComponent(entry.name).path),
                   "\(label)：没有多写出一层「照片/照片」")
            expect(children(of: dest) == [entry.name], "\(label)：目标目录里只有承诺的那一个目录", "\(children(of: dest))")
        }
        for (zip, label, explicit) in [(implicitZip, "隐式目录", false), (explicitZip, "显式目录", true)] {
            model.open(url: zip)
            guard waitUntil(20, { model.current?.archive == zip }),
                  let photos = model.entries(at: "").first(where: { $0.name == "照片" && $0.isDirectory }) else {
                expect(false, "\(label) 归档没打开")
                return
            }
            expect(model.current?.entries.contains { $0.path == "照片/" } == explicit, "\(label) 目录记录符合预期")
            check(photos, label: label, descendants: ["a.jpg", "nested/c.txt"])
            if explicit {
                guard let empty = model.entries(at: "").first(where: { $0.name == "empty" && $0.isDirectory }) else {
                    expect(false, "\(label) 列表里没有 empty 目录")
                    return
                }
                check(empty, label: "显式空目录", descendants: [])
            }
        }
    }
}

// MARK: - 延迟请求的来源绑定

/// 接收端可能在很久之后才来要文件。那会儿窗口里可能已经换了另一个归档，
/// 同名同路径的文件就会变成另一个包里的内容。承诺必须把「创建时那一个归档」
/// 钉死，不能到兑现时再读 model.current；窗口关掉之后也必须明确失败。
private func testDragSourceStaysBound() {
    print("拖拽 · 切包后仍从原始归档导出")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-bound-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "两个测试归档生成成功")
            return
        }

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entryA = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        guard let drag = EntryDrag.makeDrag(for: entryA, model: model),
              let (dropSide, _) = dropSideProvider(for: drag) else {
            expect(false, "A 的条目装配承诺")
            return
        }
        expect(lookup(dropSide)?.archive == twins.a, "承诺登记了来源条目")

        // 切到 B：条目路径与名字都一样，内容不一样
        model.open(url: twins.b)
        guard waitUntil(20, { model.current?.archive == twins.b }),
              let entryB = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 B 没打开")
            return
        }
        expect(entryB.path == entryA.path, "两个包的条目路径相同（同路径不同内容）")
        expectFulfillDelivers(drag.promise, name: "same.txt", bytes: Data("A".utf8), "旧承诺仍交付创建时那个归档的内容")

        // 来源窗口关掉之后再来要：必须明确失败，不能改用当前归档
        guard let stale = EntryDrag.makeDrag(for: entryB, model: model) else {
            expect(false, "切包后装配承诺")
            return
        }
        model.closeWindow()
        expectFulfillFails(stale.promise, "来源窗口关闭后")
    }
}

// MARK: - 同路径换包

/// 同一路径换包：旧承诺必须明确失败，不得交付任何字节。
///
/// 这里刻意把两个包做成同大小、同修改时间，只有 inode 不同：只按 size/mtime
/// 判断来源的实现在这个用例上会把 B 的字节当 A 交出去。
private func testDragSourceRejectsReplacedFile() {
    print("拖拽 · 同路径换包后旧承诺失败")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-replace-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "换包用例的归档生成成功")
            return
        }
        let sizeA = (try? twins.a.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let sizeB = (try? twins.b.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        expect(sizeA != nil && sizeA == sizeB, "两个包大小相同（只靠 size 区分不出来）",
               "A \(sizeA ?? -1) / B \(sizeB ?? -1)")

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺")
            return
        }

        // 用 B 覆盖同一路径：新 inode、同大小、同修改时间
        try? fm.removeItem(at: twins.a)
        guard (try? fm.copyItem(at: twins.b, to: twins.a)) != nil else {
            expect(false, "把 B 覆盖到同一路径")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: twins.a.path)
        let replacedSize = (try? twins.a.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let replacedModified = (try? twins.a.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        let sameStamp = replacedModified.map { abs($0.timeIntervalSince(stamp)) < 0.01 } ?? false
        expect(replacedSize == sizeA && sameStamp,
               "替换后同一路径上的文件仍然同大小、同修改时间",
               "size \(replacedSize ?? -1), mtime \(replacedModified.map { "\($0)" } ?? "nil")")

        expectFulfillFails(drag.promise, "换包后的旧承诺")
        expect(model.status.contains("更换"), "应用内状态说明了原因", model.status)

        // 替换后的包本身是好包：新会话能导出 B，说明失败来自来源校验而不是包坏了
        let fresh = ArchiveModel()
        fresh.open(url: twins.a)
        guard waitUntil(20, { fresh.current?.archive == twins.a }),
              let freshEntry = fresh.current?.entries.first(where: { $0.path == "same.txt" }),
              let freshDrag = EntryDrag.makeDrag(for: freshEntry, model: fresh) else {
            expect(false, "替换后的归档打不开")
            return
        }
        expectFulfillDelivers(freshDrag.promise, name: "same.txt", bytes: Data("B".utf8), "替换后的包")
    }
}

// MARK: - 锁定加密包后不得再交付明文

/// 加密样例包（secret.7z，密码 pw123）。缺 7zz 或样例时返回 nil，调用方直接跳过。
private func encryptedFixture() -> URL? {
    let secret = fixtures.appendingPathComponent("secret.7z")
    guard SevenZip.isAvailable, FileManager.default.fileExists(atPath: secret.path) else {
        print("  · 跳过：缺少 secret.7z（需要 Assets/7zz）")
        return nil
    }
    return secret
}

/// 打开加密样例并输入密码。失败时自己记账并返回 nil。
@MainActor
private func openEncryptedFixture(_ archive: URL, label: String) -> ArchiveModel? {
    let model = ArchiveModel()
    model.open(url: archive)
    guard waitUntil(20, { model.passwordRequest != nil }), let request = model.passwordRequest else {
        expect(false, "\(label) 弹出密码提示")
        return nil
    }
    model.submitPassword("pw123", requestID: request.id)
    guard waitUntil(20, { model.current?.archive == archive && !model.isLoading }) else {
        expect(false, "\(label) 输入密码后打开")
        return nil
    }
    return model
}


/// 复审用例 1：加密包解锁 → 预览持有副本 → 锁定 → 新建 provider：
/// 任何路径都不得交付明文。
///
/// 旧的「同步预测 URL」在这里必败：锁定时预览还攥着副本，延迟退休让明文留在
/// 磁盘上，而公布出去的 URL 指的正是那条路径，新 provider 照样读得到。现在没有
/// 公布的地址——承诺兑现先过「锁定代次」这一关，过不去就不写一个字节。
private func testLockedArchiveDoesNotDeliverHeldCopy() {
    print("拖拽 · 锁定时预览持有的副本交不出去")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let model = openEncryptedFixture(secret, label: "预览持有会话") else { return }
        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "加密样例包里找不到 说明.txt")
            return
        }

        // 预览持有一份副本（快速查看正显示着：hold 住，锁定时退休要等它放手）
        var preview: URL?
        model.payloadURL(for: entry) { preview = $0 }
        expect(waitUntil(30) { preview != nil }, "预览副本解出")
        guard let plaintext = preview else { return }
        expect(FileManager.default.contents(atPath: plaintext.path) == Data("hello\n".utf8), "解出来的就是归档里的明文")
        ScratchUsage.shared.hold(plaintext)
        model.lockCurrent()
        expect(!model.isEncrypted, "锁定时密码被清掉")
        expect(model.isPayloadLocked(secret), "锁定状态按来源归档记住")
        expect(model.cachedPayloadCount == 0, "锁定使该归档的缓存整批失效", "\(model.cachedPayloadCount)")
        expect(FileManager.default.fileExists(atPath: plaintext.path),
               "被预览攥着的明文副本仍在磁盘上（延迟退休）")

        // 锁定之后新建的承诺：兑现必须失败，目标里不得出现任何文件
        guard let locked = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "锁定后仍能装配承诺（拒绝发生在兑现时）")
            return
        }
        let lockedTypes = locked.provider.writableTypes(for: NSPasteboard(name: .drag)).map(\.rawValue)
        expect(!lockedTypes.contains(UTType.fileURL.identifier) && !lockedTypes.contains(UTType.data.identifier),
               "承诺项上没有 public.file-url / public.data：没有能读到明文的公布地址", "\(lockedTypes)")
        expectFulfillFails(locked.promise, "锁定后新建的承诺")
        expect(model.status.contains("锁定"), "应用内状态说明了原因", model.status)
        expect(model.notice?.contains("锁定") == true, "应用内提示可见", model.notice ?? "nil")
        expect(model.extractingPayloadCount == 0, "锁定后的兑现没有解压")

        // 重复兑现也一样：不命中缓存、不重新解压
        expectFulfillFails(locked.promise, "锁定后重复兑现")
        expect(model.cachedPayloadCount == 0, "锁定后缓存仍然是空的")

        // 预览放手：明文被退休，缓存目录里一个字节也不剩
        ScratchUsage.shared.release(plaintext)
        expect(waitUntil(5) { !FileManager.default.fileExists(atPath: plaintext.path) },
               "预览放手后锁定的明文副本被退休")
        expect(waitUntil(5) { model.cacheSizeOnDisk() == 0 }, "缓存目录里没有明文",
               "剩余 \(model.cacheSizeOnDisk()) 字节")

        // 重新输入密码后能恢复：锁定不是不可逆的
        model.open(url: secret)
        guard waitUntil(20, { model.passwordRequest != nil }), let request = model.passwordRequest else {
            expect(false, "重新打开加密包弹出了密码提示")
            return
        }
        expect(model.isPayloadLocked(secret), "未输入密码前仍然是锁定状态")
        model.submitPassword("pw123", requestID: request.id)
        expect(waitUntil(20, { model.current?.archive == secret && !model.isLoading }), "重新输入密码后解锁")
        expect(!model.isPayloadLocked(secret), "解锁后按归档解除锁定")
        guard let reopened = model.current?.entries.first(where: { $0.path == "说明.txt" }),
              let fresh = EntryDrag.makeDrag(for: reopened, model: model) else {
            expect(false, "解锁后装配新承诺")
            return
        }
        expectFulfillDelivers(fresh.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "解锁后的新承诺")
    }
}

/// 复审用例 2：锁定后重新解锁，锁前创建的承诺仍必须失败（不得复活）。
/// 输错密码不得解除锁定。
///
/// 旧设计里合法解锁会重建出同一条稳定路径，旧 provider 公布出去的 URL 就
/// 「复活」了；现在锁前创建的承诺绑定的是锁前的代次，解锁后代次对不上，照样失败。
private func testLockedArchiveStaysLockedUntilPasswordVerified() {
    print("拖拽 · 密码验证前不解除锁定，解锁后旧承诺不复活")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-lockpw-\(UUID().uuidString)", isDirectory: true)
        let oldReveal = UserDefaults.standard.object(forKey: "rrzip.revealAfterExtract")
        let oldDestination = UserDefaults.standard.string(forKey: ExtractDestinationSetting.defaultsKey)
        defer {
            if let oldReveal {
                UserDefaults.standard.set(oldReveal, forKey: "rrzip.revealAfterExtract")
            } else {
                UserDefaults.standard.removeObject(forKey: "rrzip.revealAfterExtract")
            }
            if let oldDestination {
                UserDefaults.standard.set(oldDestination,
                                          forKey: ExtractDestinationSetting.defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: ExtractDestinationSetting.defaultsKey)
            }
            try? fm.removeItem(at: work)
        }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        // 测试期间别真的去打开访达，解压目标也固定到临时目录
        UserDefaults.standard.set(false, forKey: "rrzip.revealAfterExtract")
        UserDefaults.standard.set(work.path, forKey: ExtractDestinationSetting.defaultsKey)

        guard let model = openEncryptedFixture(secret, label: "锁定重试会话") else { return }
        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }),
              let before = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "锁定重试会话里没有 说明.txt")
            return
        }
        model.lockCurrent()
        expect(model.isPayloadLocked(secret), "锁定已生效")
        expectFulfillFails(before.promise, "锁定后的旧承诺")

        // 1. 普通解压 + 错误密码：解压失败，锁必须保持
        model.extractAll()
        guard waitUntil(20, { model.passwordRequest != nil }), let wrongPrompt = model.passwordRequest else {
            expect(false, "解压加密包弹出密码提示")
            return
        }
        model.submitPassword("wrong-password", requestID: wrongPrompt.id)
        expect(waitUntil(30, { model.job == nil && model.passwordRequest == nil }),
               "错误密码的解压失败收尾")
        expect(model.isPayloadLocked(secret), "输错密码后锁定状态没有被解除")
        expectFulfillFails(before.promise, "错密码后的旧承诺")

        // 2. 正确密码完成一次解压：锁解除，但锁前创建的承诺已经作废
        model.extractAll()
        guard waitUntil(20, { model.passwordRequest != nil }), let rightPrompt = model.passwordRequest else {
            expect(false, "再次解压弹出密码提示")
            return
        }
        model.submitPassword("pw123", requestID: rightPrompt.id)
        expect(waitUntil(30, { model.job == nil && model.passwordRequest == nil }),
               "正确密码解压完成")
        expect(!model.isPayloadLocked(secret), "密码验证通过后才解除锁定")
        expectFulfillFails(before.promise, "解锁后锁前创建的承诺")

        // 3. 重新建承诺才能导出，而且内容逐字节正确
        guard let current = model.current?.entries.first(where: { $0.path == "说明.txt" }),
              let fresh = EntryDrag.makeDrag(for: current, model: model) else {
            expect(false, "解锁后装配新承诺")
            return
        }
        expectFulfillDelivers(fresh.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "重建的承诺")
    }
}

/// 复审用例 3：兑现期间执行「清理缓存」：正在拷进访达的副本不得被删，
/// 访达拿到的文件必须完整。
///
/// 旧设计里公布出去的 URL 没有生命周期：清理缓存 / 淘汰能把已公布的副本删掉，
/// 访达读到一半就被抽走。现在副本由兑现者持有到拷贝结束，清理只能跳过它。
private func testCacheClearDuringDeliveryKeepsDeliveredCopy() {
    print("拖拽 · 兑现期间清理缓存不删正在交付的副本")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (model, _, entry, _) = openHelloZip(label: "清理会话") else { return }
        let fm = FileManager.default
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺")
            return
        }

        // 1. 兑现过程中清理缓存：副本被持有，清理跳过它，交付照常完成
        var reports: [CacheCleanupReport] = []
        var survived = false
        EntryDrag.Promise.testingCopyStarted = { copy in
            reports.append(model.clearCaches())
            survived = fm.fileExists(atPath: copy.path)
        }
        defer { EntryDrag.Promise.testingCopyStarted = nil }
        guard let delivered = expectFulfillDelivers(drag.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "兑现") else { return }
        expect(reports.count == 1, "兑现期间确实执行了一次清理", "\(reports.count)")
        expect(reports.first?.inUse == 1, "清理缓存跳过了正在交付的副本", reports.first?.text ?? "nil")
        expect(survived, "正在交付的副本没被删")
        expect(model.cachedPayloadCount == 0, "索引已清（副本目录等放手后再收）", "\(model.cachedPayloadCount)")
        expect(children(of: delivered.deletingLastPathComponent()) == ["说明.txt"], "访达拿到的文件完整落在目标里")

        // 2. 拖出去之后、兑现之前清理缓存：副本没了，兑现时重新解压，字节照旧
        let report = model.clearCaches()
        expect(report.succeeded, "没有占用时清理成功", report.text)
        expect(model.cachedPayloadCount == 0, "缓存已清空")
        expectFulfillDelivers(drag.promise, name: "说明.txt", bytes: Data("hello\n".utf8), "清缓存后的旧承诺（重新解压）")

        // 3. 交付出去的文件不属于缓存：再清缓存，访达那份不受影响
        model.clearCaches()
        expect(fm.contents(atPath: delivered.path) == Data("hello\n".utf8),
               "已交付的文件不受清缓存影响")
    }
}

/// 拷贝期间被锁定：刚写出去的字节撤回，兑现失败（fail-closed）。
/// 锁定之后一个字节的明文都不能留在访达，哪怕交付已经在路上。
private func testLockDuringDeliveryWithdrawsCopy() {
    print("拖拽 · 拷贝期间被锁定就撤回")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let model = openEncryptedFixture(secret, label: "拷贝期间锁定会话") else { return }
        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }),
              let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "拷贝期间锁定会话里没有 说明.txt")
            return
        }
        var held: URL?
        EntryDrag.Promise.testingCopyStarted = { copy in
            held = copy
            model.lockCurrent()
        }
        defer { EntryDrag.Promise.testingCopyStarted = nil }
        let (target, box) = fulfill(drag.promise)
        expect(waitUntil(30) { box.isFinished }, "兑现回调来了")
        expect(held != nil, "拷贝确实开始过")
        expect(box.error != nil, "拷贝期间被锁定：兑现失败")
        expect(!FileManager.default.fileExists(atPath: target.path)
               && children(of: target.deletingLastPathComponent()).isEmpty,
               "刚写出去的明文被撤回", "\(children(of: target.deletingLastPathComponent()))")
        expect(model.isPayloadLocked(secret), "锁定已生效")
        expect(model.status.contains("锁定"), "应用内状态说明了原因", model.status)
        expect(waitUntil(5) { model.cacheSizeOnDisk() == 0 }, "锁定的明文副本在放手后被退休",
               "剩余 \(model.cacheSizeOnDisk()) 字节")
    }
}

/// 复审用例 4：纯内部拖拽（拖进自己的窗口 / 暂存条）与取消，不触发解压。
/// 以前 provider 一创建就无条件预热解压，拖一下列表就解一份。
private func testInternalDragAndCancelDoNotExtract() {
    print("拖拽 · 纯内部拖拽与取消不触发解压")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let (model, _, entry, _) = openHelloZip(label: "内部拖拽会话") else { return }

        // 1. 开始拖拽（装配承诺）：不解压
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺")
            return
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        expect(model.cachedPayloadCount == 0 && model.extractingPayloadCount == 0
               && model.payloadDirectoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "开始拖拽不解压")

        // 2. 拖回自己的窗口 / 首页：按令牌识别为内部拖拽并剔除——不打开、不解压
        guard let (dropSide, _) = dropSideProvider(for: drag) else {
            expect(false, "承诺项写进暂存板")
            return
        }
        expect(externalURLs([dropSide]).isEmpty, "主窗口 / 首页的 drop 处理把它当内部拖拽剔除")
        expect(model.errorMessage == nil && model.batchRequest == nil && !model.isLoading,
               "拖回自己窗口：不打开、不排批量任务、不弹错误")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0, "拖回自己窗口不解压")

        // 3. 拖进暂存条：登记成功，仍然不解压（走视图用的同一条路径）
        expect(EntryDrag.stashAccepts([dropSide]), "暂存条接住带令牌的 drop")
        guard let item = lookup(dropSide) else {
            expect(false, "暂存条按令牌识别")
            return
        }
        var received = false
        Task { @MainActor in
            await EntryDrag.receiveStashDrop([dropSide], model: model)
            received = true
        }
        expect(waitUntil(5) { received }, "暂存条处理完 drop")
        expect(item.path == "说明.txt", "按令牌识别出条目")
        expect(model.stash.count == 1 && model.stash.first?.path == "说明.txt", "暂存条登记了这条")
        expect(model.isStashVisible, "暂存条自动显示")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "进暂存不解压")

        // 4. 中途取消（会话结束，没有 drop）：令牌作废，依然没有解压
        EntryDrag.endDrag(drag.token)
        expect(EntryDrag.activeTokenCount == 0, "取消后令牌作废")
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        expect(model.cachedPayloadCount == 0 && model.extractingPayloadCount == 0
               && model.payloadDirectoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "取消拖拽不解压")
        expect(model.cacheSizeOnDisk() == 0, "缓存目录里什么都没有")
    }
}

/// 缓存未命中时锁定、刚派发就锁定、解压进行中锁定：一个字节的明文都不许发。
private func testLockedArchiveNeverPublishesDecryptedPayload() {
    print("拖拽 · 锁定后不解压、不发布明文")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()

        // 1. 缓存未命中时锁定：连解压都不该发起
        guard let miss = openEncryptedFixture(secret, label: "未命中会话") else { return }
        guard let missEntry = miss.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "未命中会话里没有 说明.txt")
            return
        }
        miss.lockCurrent()
        expect(miss.cachedPayloadCount == 0, "锁定前缓存确实是空的（未命中）")
        var missURL: URL?
        var missDone = false
        miss.payloadURL(for: missEntry) { url in
            missURL = url
            missDone = true
        }
        expect(waitUntil(10, { missDone }), "未命中且锁定：请求立刻有结果")
        expect(missURL == nil, "未命中且锁定：不交付明文")
        expect(miss.extractingPayloadCount == 0, "未命中且锁定：根本没有开始解压")
        expect(!ScratchUsage.shared.isWorking, "未命中且锁定：没有登记解压工作")

        // 2. 刚派发、解压还没开始就锁定：解压任务自己也不许再动
        guard let early = openEncryptedFixture(secret, label: "刚派发会话") else { return }
        guard let earlyEntry = early.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "刚派发会话里没有 说明.txt")
            return
        }
        var earlyURL: URL?
        var earlyDone = false
        early.payloadURL(for: earlyEntry) { url in
            earlyURL = url
            earlyDone = true
        }
        early.lockCurrent()
        expect(waitUntil(10, { earlyDone }), "刚派发就锁定：等待者被放走")
        expect(earlyURL == nil, "刚派发就锁定：不交付明文")
        expect(waitUntil(10, { early.extractingPayloadCount == 0 && !ScratchUsage.shared.isWorking }),
               "刚派发就锁定：没有留下在跑的解压")

        // 3. 解压进行中锁定：同一 key 的两个等待者都必须在锁定瞬间失败，结果不发布
        guard let inflight = openEncryptedFixture(secret, label: "进行中会话") else { return }
        guard let inflightEntry = inflight.current?.entries
            .first(where: { $0.path == "说明.txt" }) else {
            expect(false, "进行中会话里没有 说明.txt")
            return
        }
        var inflightURLs: [URL?] = []
        inflight.payloadURL(for: inflightEntry) { inflightURLs.append($0) }
        inflight.payloadURL(for: inflightEntry) { inflightURLs.append($0) }
        expect(waitUntil(10, interval: 0.001) { inflight.extractingPayloadCount == 1 },
               "解压确实已经开始")
        expect(inflightURLs.isEmpty, "解压没结束前没有任何交付")
        inflight.lockCurrent()
        expect(waitUntil(10, { inflightURLs.count == 2 }), "进行中锁定：两个等待者都被放走",
               "只回来 \(inflightURLs.count) 个")
        expect(inflightURLs.allSatisfy { $0 == nil }, "进行中锁定：同 key 的等待者一并失败")
        expect(waitUntil(10, {
            inflight.extractingPayloadCount == 0 && !ScratchUsage.shared.isWorking
        }), "进行中的解压已收尾")
        expect(inflight.cachedPayloadCount == 0, "作废的结果不进缓存")
        expect(waitUntil(5, { inflight.cacheSizeOnDisk() == 0 }),
               "解出来的明文没有留在缓存目录里", "剩余 \(inflight.cacheSizeOnDisk()) 字节")
        expect(inflight.status.contains("锁定"), "进行中锁定也有应用内提示", inflight.status)
    }
}


/// `discardPayload` 只把副本从索引里摘掉，目录还在磁盘上；锁定必须把它一起退休。
/// 详情栏/悬停预览的解压超限分支走的正是这条路。
private func testLockRetiresDiscardedPayload() {
    print("拖拽 · 锁定会清掉已丢弃索引的明文")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let model = openEncryptedFixture(secret, label: "丢弃副本会话") else { return }
        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "丢弃副本会话里没有 说明.txt")
            return
        }
        var exported: URL?
        model.payloadURL(for: entry) { exported = $0 }
        expect(waitUntil(30, { exported != nil }), "加密条目导出成功")
        guard let plaintext = exported else { return }
        expect(FileManager.default.contents(atPath: plaintext.path) == Data("hello\n".utf8),
               "解出来的明文可读")

        model.discardPayload(plaintext)
        expect(model.cachedPayloadCount == 0, "索引里已经没有这份副本")
        expect(FileManager.default.fileExists(atPath: plaintext.path),
               "目录仍然在磁盘上（只是优先回收）")

        model.lockCurrent()
        expect(waitUntil(5, { !FileManager.default.fileExists(atPath: plaintext.path) }),
               "锁定把已经不在索引里的明文目录也退休了")
        expect(FileManager.default.contents(atPath: plaintext.path) == nil, "明文再也读不出来")
    }
}


// MARK: - 缓存键、来源身份与等待者隔离

/// 临时副本的字节内容
private func dataAt(_ url: URL?) -> Data? {
    guard let url else { return nil }
    return FileManager.default.contents(atPath: url.path)
}

/// 临时副本按 UTF-8 读出来
private func textAt(_ url: URL?) -> String? {
    dataAt(url).flatMap { String(data: $0, encoding: .utf8) }
}

/// 一对同大小、同 mtime 的归档：都含 same.txt，内容分别是 A / B。
private func makeTwinZips(in work: URL, stamp: Date) -> (a: URL, b: URL)? {
    let fm = FileManager.default
    let srcA = work.appendingPathComponent("twin-a", isDirectory: true)
    let srcB = work.appendingPathComponent("twin-b", isDirectory: true)
    try? fm.createDirectory(at: srcA, withIntermediateDirectories: true)
    try? fm.createDirectory(at: srcB, withIntermediateDirectories: true)
    try? Data("A".utf8).write(to: srcA.appendingPathComponent("same.txt"))
    try? Data("B".utf8).write(to: srcB.appendingPathComponent("same.txt"))
    // zip 把源文件 mtime 写进包里：先统一，两个包才可能同大小
    try? fm.setAttributes([.modificationDate: stamp],
                          ofItemAtPath: srcA.appendingPathComponent("same.txt").path)
    try? fm.setAttributes([.modificationDate: stamp],
                          ofItemAtPath: srcB.appendingPathComponent("same.txt").path)
    let a = work.appendingPathComponent("twin-a.zip")
    let b = work.appendingPathComponent("twin-b.zip")
    guard runTool("/usr/bin/zip", ["-X", "-q", a.path, "same.txt"], cwd: srcA) == 0,
          runTool("/usr/bin/zip", ["-X", "-q", b.path, "same.txt"], cwd: srcB) == 0 else {
        return nil
    }
    try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: a.path)
    try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: b.path)
    return (a, b)
}


/// 预热过 A 的缓存之后，用同大小同 mtime 的 B 替换同一路径，
/// 同窗口重开 B 的新承诺必须拿到 B 的字节，不能命中 A 的缓存。
/// 预热由预览路径显式完成——承诺自己不再预热。
private func testPayloadCacheKeyedBySourceIdentity() {
    print("拖拽 · 预热缓存后换包不串字节")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-warm-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "同大小同 mtime 的一对归档生成成功")
            return
        }
        let sizeA = (try? twins.a.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let sizeB = (try? twins.b.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        expect(sizeA != nil && sizeA == sizeB, "两个归档大小相同",
               "A \(sizeA ?? -1) / B \(sizeB ?? -1)")

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entryA = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let dragA = EntryDrag.makeDrag(for: entryA, model: model) else {
            expect(false, "归档 A 没打开")
            return
        }

        // 1. 预热缓存（预览路径）：A 的字节进了「A 身份」的缓存
        var warm: URL?
        model.payloadURL(for: entryA) { warm = $0 }
        expect(waitUntil(20, { warm != nil }), "预热导出成功")
        expect(textAt(warm) == "A", "预热拿到 A 的字节", textAt(warm) ?? "nil")
        expect(model.cachedPayloadCount == 1, "A 的副本进了缓存",
               "实际 \(model.cachedPayloadCount)")

        // 2. 同大小、同 mtime 的 B 覆盖同一路径（新 inode）
        try? fm.removeItem(at: twins.a)
        guard (try? fm.copyItem(at: twins.b, to: twins.a)) != nil else {
            expect(false, "用 B 覆盖同一路径")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: twins.a.path)

        expectFulfillFails(dragA.promise, "换包后的旧承诺")

        // 3. 同一窗口重开 B：新承诺的键跟着身份走，不能命中 A 的缓存
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let entryB = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let dragB = EntryDrag.makeDrag(for: entryB, model: model) else {
            expect(false, "重开后 B 没打开")
            return
        }
        expectFulfillDelivers(dragB.promise, name: "same.txt", bytes: Data("B".utf8), "重开后的新承诺")
        expect(model.cachedPayloadCount == 2, "两个来源各占一份缓存",
               "实际 \(model.cachedPayloadCount)")
    }
}

/// 同 inode 原地覆盖（只改内容与 mtime）：覆盖前创建的承诺必须失败。
private func testInPlaceOverwriteInvalidatesSource() {
    print("拖拽 · 同 inode 原地覆盖让旧承诺失效")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-inplace-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "原地覆盖用例的归档生成成功")
            return
        }
        let before = PayloadCache.SourceIdentity.capture(twins.a)
        expect(before != nil, "取到覆盖前 A 的身份")

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "归档 A 没打开")
            return
        }

        // 原地覆盖：inode 不变、字节数不变，只有 mtime 和内容变了
        guard let replacement = try? Data(contentsOf: twins.b) else {
            expect(false, "读到 B 的字节")
            return
        }
        do {
            let handle = try FileHandle(forWritingTo: twins.a)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: replacement)
            try handle.synchronize()
            try handle.close()
        } catch {
            expect(false, "原地覆盖归档 A", "\(error)")
            return
        }
        let after = PayloadCache.SourceIdentity.capture(twins.a)
        expect(before?.device == after?.device && before?.inode == after?.inode,
               "原地覆盖后设备号与 inode 都没变")
        expect(before?.size == after?.size, "字节数也没变（只能靠 mtime 认出来）")
        expect(before?.modified != after?.modified, "mtime 已经变了")

        expectFulfillFails(drag.promise, "覆盖后的旧承诺")

        // 重开之后新承诺交付的是新内容
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let reopened = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let fresh = EntryDrag.makeDrag(for: reopened, model: model) else {
            expect(false, "重开后归档没打开")
            return
        }
        expectFulfillDelivers(fresh.promise, name: "same.txt", bytes: Data("B".utf8), "重开后的新承诺")
    }
}

/// 打开 A 后在外部把同路径替换成 B，窗口还显示 A 的旧列表：
/// 从旧列表**第一次**创建的承诺不得交付 B 的字节。
///
/// 这是「列表与来源身份错配」的回归：期望版本必须钉在产生列表的那一帧上，
/// 不能在创建承诺时重新 stat——重新 stat 会把 B 的身份发给 A 的请求，
/// 交付就名正言顺地变成 B 的内容。
private func testStaleFrameProviderDoesNotDeliverReplacedArchive() {
    print("拖拽 · 旧列表创建的承诺不交付换包后的字节")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-stale-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "同大小同 mtime 的一对归档生成成功")
            return
        }

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }

        // 外部直接替换同路径归档为 B：新 inode、同大小、同 mtime；窗口不动，
        // 列表仍然是 A 解出来的那份
        try? fm.removeItem(at: twins.a)
        guard (try? fm.copyItem(at: twins.b, to: twins.a)) != nil else {
            expect(false, "把 B 替换到同一路径")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: twins.a.path)

        // 第一次从这份旧列表创建承诺并让访达来要文件：必须明确失败
        guard let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "旧列表装配承诺")
            return
        }
        expectFulfillFails(drag.promise, "换包后旧列表的承诺")
        expect(model.status.contains("更换"), "应用内状态说明了原因", model.status)
        expect(model.notice?.contains("重新打开") == true, "提示给出重新打开的出路",
               model.notice ?? "nil")
    }
}

/// 同 inode 原地覆盖且把 mtime 拨回原值：只比设备号 / inode / 大小 / mtime
/// 认不出来，覆盖前创建的承诺不得交付覆盖后的内容；重新打开后的
/// 新承诺必须交付新字节。
private func testInPlaceOverwriteKeepingTimestampsInvalidatesSource() {
    print("拖拽 · 同 inode 覆盖并拨回 mtime 后旧承诺失效")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-keepmtime-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "原地覆盖用例的归档生成成功")
            return
        }

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "归档 A 没打开")
            return
        }
        let before = PayloadCache.SourceIdentity.capture(twins.a)
        expect(before != nil, "取到覆盖前 A 的身份")
        expect(model.makePayloadSource()?.identity == before,
               "承诺的期望版本就是帧上记录的那份（打开时的文件）")

        // 原地覆盖：inode 不变、字节数不变，写完把 mtime 拨回原值
        guard let replacement = try? Data(contentsOf: twins.b) else {
            expect(false, "读到 B 的字节")
            return
        }
        do {
            let handle = try FileHandle(forWritingTo: twins.a)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: replacement)
            try handle.synchronize()
            try handle.close()
        } catch {
            expect(false, "原地覆盖归档 A", "\(error)")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: twins.a.path)

        let after = PayloadCache.SourceIdentity.capture(twins.a)
        expect(before?.device == after?.device && before?.inode == after?.inode,
               "覆盖后设备号与 inode 都没变（同 inode 覆盖）")
        expect(before?.size == after?.size, "覆盖后字节数也没变")
        var sameMtime = false
        if let a = before?.modified, let b = after?.modified {
            sameMtime = abs(b.timeIntervalSince(a)) < 0.01
        }
        expect(sameMtime, "mtime 拨回了原值（旧的比对字段全同）")
        expect(before?.changed != after?.changed, "ctime 已经变了（写入拨不回去）")
        expect(before?.fingerprint != after?.fingerprint, "采样指纹也变了")

        expectFulfillFails(drag.promise, "覆盖后的旧承诺")
        expect(model.status.contains("更换"), "应用内状态说明了原因", model.status)
        expect(model.notice?.contains("重新打开") == true, "提示给出重新打开的出路",
               model.notice ?? "nil")

        // 重新打开后的新承诺交付的是覆盖后的新字节（内容级断言）
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let reopened = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let fresh = EntryDrag.makeDrag(for: reopened, model: model) else {
            expect(false, "重开后归档没打开")
            return
        }
        expectFulfillDelivers(fresh.promise, name: "same.txt", bytes: Data("B".utf8), "重开后新承诺")
    }
}

/// 承诺兑现成功：访达给的那个路径上就是文件本体，字节一致，不多出一层目录。
/// 返回写出的那个路径。
@MainActor
@discardableResult
private func expectFulfillDelivers(_ promise: EntryDrag.Promise, name: String, bytes: Data, _ label: String) -> URL? {
    let (target, box) = fulfill(promise, to: dropDirectory().appendingPathComponent(name))
    guard waitUntil(30, { box.isFinished }) else {
        expect(false, "\(label)：兑现回调来了")
        return nil
    }
    expect(box.error == nil, "\(label)：兑现成功", box.error.map { "\($0)" } ?? "")
    let fm = FileManager.default
    let delivered = fm.contents(atPath: target.path)
    expect(delivered == bytes, "\(label)：交付的字节逐字节正确",
           "实际 \(delivered.map { "\($0.count) 字节" } ?? "nil")")
    var isDir: ObjCBool = false
    expect(fm.fileExists(atPath: target.path, isDirectory: &isDir) && !isDir.boolValue, "\(label)：写出的路径就是文件本体")
    expect(!fm.fileExists(atPath: target.appendingPathComponent(name).path), "\(label)：没有多写出一层同名目录")
    return target
}

/// 承诺兑现失败：明确报错，目标目录里没有写任何文件
@MainActor
@discardableResult
private func expectFulfillFails(_ promise: EntryDrag.Promise, _ label: String) -> URL? {
    let (target, box) = fulfill(promise)
    guard waitUntil(30, { box.isFinished }) else {
        expect(false, "\(label)：兑现回调来了")
        return nil
    }
    expect(box.error != nil, "\(label)：明确报错")
    expect(!FileManager.default.fileExists(atPath: target.path), "\(label)：访达给的路径上没有写出任何东西")
    let written = children(of: target.deletingLastPathComponent())
    expect(written.isEmpty, "\(label)：目标目录里没有写任何文件", "\(written)")
    return target
}

/// 同键合并的等待者：交付前逐个复核各自的路径。
///
/// A 和它符号链接到同一路径的另一个名字是同一份文件身份（stat 跟随链接，
/// 设备号 / inode / ctime / 指纹全同），两个请求排进同一条等待队列；
/// 只把等待方的链接路径换成 B：生产方照常交付 A，失效的等待者以自己的
/// `.sourceChanged` 失败，不拿别人的字节。
///
/// 刻意用符号链接而不是硬链接：硬链接换名要 unlink，会刷共享 inode 的
/// ctime，把生产方一起判失效（见本函数后半段的对照）。符号链接替换
/// 只动链接那一层，才能单独钉住「失效者自己失败、别人照常交付」。
private func testWaiterPathReplacedFailsOnItsOwn() {
    print("拖拽 · 等待者路径换包只让失效者自己失败")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-waiter-path-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "同键等待者用例的归档生成成功")
            return
        }
        let link = work.appendingPathComponent("link.zip")
        guard (try? fm.createSymbolicLink(at: link, withDestinationURL: twins.a)) != nil else {
            expect(false, "建出指向 A 的符号链接")
            return
        }

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entryA = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let sourceA = model.makePayloadSource() else {
            expect(false, "归档 A 没打开")
            return
        }
        model.open(url: link)
        guard waitUntil(20, { model.current?.archive == link }),
              let entryLink = model.current?.entries.first(where: { $0.path == "same.txt" }),
              let sourceLink = model.makePayloadSource() else {
            expect(false, "符号链接归档没打开")
            return
        }
        expect(sourceA.identity == sourceLink.identity,
               "符号链接与原路径是同一份文件身份（同键合并的前提）")

        // 同步把两条请求都排进同一条队列，再替换等待方的路径：
        // 解压任务要到主线程让出后才开跑，替换一定发生在交付之前
        var aURL: URL?
        var aDone = false
        model.payloadURL(for: entryA, source: sourceA) { url, _ in
            aURL = url
            aDone = true
        }
        var linkURL: URL?
        var linkFailure: PayloadCache.Failure?
        var linkDone = false
        model.payloadURL(for: entryLink, source: sourceLink) { url, failure in
            linkURL = url
            linkFailure = failure
            linkDone = true
        }
        // 只换等待方的链接路径（生产方的文件一个字节都没动）
        try? fm.removeItem(at: link)
        guard (try? fm.copyItem(at: twins.b, to: link)) != nil else {
            expect(false, "把等待方的链接路径换成 B")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: link.path)

        expect(waitUntil(30, { aDone && linkDone }), "同键的两个等待者都有结果")
        expect(aURL != nil, "生产方的路径没动，照常交付")
        expect(dataAt(aURL) == Data("A".utf8), "生产方交付的是 A 的字节",
               textAt(aURL) ?? "nil")
        expect(linkURL == nil, "被换掉的等待者路径不交付", linkURL?.path ?? "nil")
        expect(linkFailure == .sourceChanged, "失效等待者以自己的 .sourceChanged 失败",
               "实际 \(linkFailure.map { "\($0)" } ?? "nil")")
        expect(model.cachedPayloadCount == 1, "结果只发布一份缓存",
               "实际 \(model.cachedPayloadCount)")

        // 对照：硬链接版的「只换一边」做不到——unlink 会刷共享 inode 的 ctime，
        // 生产方的身份也一并对不上，整组一起失效。谁的字节都不许出去，
        // 这是比「照常交付」更保守的安全侧。
        let hard = work.appendingPathComponent("hard.zip")
        guard (try? fm.linkItem(at: twins.a, to: hard)) != nil else {
            expect(false, "建出 A 的硬链接")
            return
        }
        let second = ArchiveModel()
        second.open(url: twins.a)
        guard waitUntil(20, { second.current?.archive == twins.a }),
              let entryHardA = second.current?.entries.first(where: { $0.path == "same.txt" }),
              let sourceHardA = second.makePayloadSource() else {
            expect(false, "硬链接对照组的 A 没打开")
            return
        }
        second.open(url: hard)
        guard waitUntil(20, { second.current?.archive == hard }),
              let entryHard = second.current?.entries.first(where: { $0.path == "same.txt" }),
              let sourceHard = second.makePayloadSource() else {
            expect(false, "硬链接对照组的链接归档没打开")
            return
        }
        expect(sourceHardA.identity == sourceHard.identity,
               "硬链接与原路径也是同一份文件身份")
        var hardAURL: URL?
        var hardADone = false
        second.payloadURL(for: entryHardA, source: sourceHardA) { url, _ in
            hardAURL = url
            hardADone = true
        }
        var hardURL: URL?
        var hardFailure: PayloadCache.Failure?
        var hardDone = false
        second.payloadURL(for: entryHard, source: sourceHard) { url, failure in
            hardURL = url
            hardFailure = failure
            hardDone = true
        }
        try? fm.removeItem(at: hard)
        guard (try? fm.copyItem(at: twins.b, to: hard)) != nil else {
            expect(false, "把硬链接路径换成 B")
            return
        }
        expect(waitUntil(30, { hardADone && hardDone }), "硬链接对照的两个等待者都有结果")
        expect(hardAURL == nil && hardURL == nil,
               "硬链接换名刷了共享 inode 的 ctime，整组一起失效（谁都不交付）",
               "A \(hardAURL?.path ?? "nil") / 链接 \(hardURL?.path ?? "nil")")
        expect(hardFailure == .sourceChanged,
               "硬链接对照的失效等待者同样是自己的 .sourceChanged",
               "实际 \(hardFailure.map { "\($0)" } ?? "nil")")
    }
}

/// 不同来源不能共用缓存键或等待队列。
///
/// 这里刻意造一对在旧的「路径|时间|大小|条目」字符串键下**完全碰撞**的归档：
/// A 的路径里塞了 B 的修改时间与大小，B 的条目名里塞了 A 的修改时间与大小。
private func testCollidingSourcesStaySeparate() {
    print("拖拽 · 不同来源不共用缓存与等待者")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-collide-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stampA = Date(timeIntervalSince1970: 1_600_000_000)
        let stampB = Date(timeIntervalSince1970: 1_600_000_100)
        let stampAMs = Int64((stampA.timeIntervalSince1970 * 1000).rounded())
        let stampBMs = Int64((stampB.timeIntervalSince1970 * 1000).rounded())

        // 1. A：x.txt = "A"，先造出来拿到它的大小
        let srcA = work.appendingPathComponent("col-a", isDirectory: true)
        try? fm.createDirectory(at: srcA, withIntermediateDirectories: true)
        try? Data("A".utf8).write(to: srcA.appendingPathComponent("x.txt"))
        let stagedA = work.appendingPathComponent("col-a.zip")
        guard runTool("/usr/bin/zip", ["-X", "-q", stagedA.path, "x.txt"], cwd: srcA) == 0 else {
            expect(false, "碰撞用例的归档 A 生成成功")
            return
        }
        try? fm.setAttributes([.modificationDate: stampA], ofItemAtPath: stagedA.path)
        let sizeA = (try? stagedA.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0

        // 2. B：条目名里塞进 A 的修改时间与大小
        let entryInB = "\(stampAMs)|\(sizeA)|x.txt"
        let srcB = work.appendingPathComponent("col-b", isDirectory: true)
        try? fm.createDirectory(at: srcB, withIntermediateDirectories: true)
        try? Data("B".utf8).write(to: srcB.appendingPathComponent(entryInB))
        let pathB = work.appendingPathComponent("col.zip")
        guard runTool("/usr/bin/zip", ["-X", "-q", pathB.path, entryInB], cwd: srcB) == 0 else {
            expect(false, "碰撞用例的归档 B 生成成功")
            return
        }
        try? fm.setAttributes([.modificationDate: stampB], ofItemAtPath: pathB.path)
        let sizeB = (try? pathB.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0

        // 3. A 落到「路径里带 B 的修改时间与大小」的位置
        let pathA = work.appendingPathComponent("col.zip|\(stampBMs)|\(sizeB)")
        guard (try? fm.moveItem(at: stagedA, to: pathA)) != nil else {
            expect(false, "把 A 放到带分隔符的路径上")
            return
        }
        try? fm.setAttributes([.modificationDate: stampA], ofItemAtPath: pathA.path)

        // 回归用例的前提：这对归档在旧的字符串键下确实撞成同一个键
        let legacyA = "\(pathA.path)|\(stampAMs)|\(sizeA)|x.txt|0"
        let legacyB = "\(pathB.path)|\(stampBMs)|\(sizeB)|\(entryInB)|0"
        expect(legacyA == legacyB, "这对归档在旧的字符串键下确实碰撞（用例前提）")

        // a) 缓存不跨来源命中：先导出 A，再导出 B
        let cached = ArchiveModel()
        cached.open(url: pathA)
        guard waitUntil(20, { cached.current?.archive == pathA }),
              let entryA1 = cached.current?.entries.first(where: { $0.path == "x.txt" }) else {
            expect(false, "碰撞用例的 A 没打开")
            return
        }
        var firstURL: URL?
        cached.payloadURL(for: entryA1) { firstURL = $0 }
        expect(waitUntil(20, { firstURL != nil }), "A 的导出有结果")
        expect(dataAt(firstURL) == Data("A".utf8), "A 拿到自己的字节")

        cached.open(url: pathB)
        guard waitUntil(20, { cached.current?.archive == pathB && !cached.isLoading }),
              let entryB1 = cached.current?.entries.first(where: { $0.path == entryInB }) else {
            expect(false, "碰撞用例的 B 没打开")
            return
        }
        var secondURL: URL?
        cached.payloadURL(for: entryB1) { secondURL = $0 }
        expect(waitUntil(20, { secondURL != nil }), "B 的导出有结果")
        expect(dataAt(secondURL) == Data("B".utf8), "同键下 B 拿到自己的字节，不是缓存里的 A")
        expect(cached.cachedPayloadCount == 2, "两个来源各占一份缓存",
               "实际 \(cached.cachedPayloadCount)")

        // b) 锁定 A 不能连坐未锁的 B 的等待者
        let model = ArchiveModel()
        model.open(url: pathB)
        guard waitUntil(20, { model.current?.archive == pathB }),
              let entryB = model.current?.entries.first(where: { $0.path == entryInB }),
              let sourceB = model.makePayloadSource() else {
            expect(false, "B 打开并取到固定来源")
            return
        }
        model.open(url: pathA)
        guard waitUntil(20, { model.current?.archive == pathA && !model.isLoading }),
              let entryA = model.current?.entries.first(where: { $0.path == "x.txt" }) else {
            expect(false, "A 打开")
            return
        }
        var aURL: URL?
        var aDone = false
        model.payloadURL(for: entryA) { url in
            aURL = url
            aDone = true
        }
        expect(waitUntil(10, interval: 0.001) { model.extractingPayloadCount == 1 },
               "A 的解压已经开始")
        var bURL: URL?
        var bDone = false
        model.payloadURL(for: entryB, source: sourceB) { url, _ in
            bURL = url
            bDone = true
        }
        model.lockCurrent()
        expect(waitUntil(10, { aDone }), "锁 A 后 A 的等待者被放走")
        expect(aURL == nil, "被锁的 A 不交付")
        expect(waitUntil(10, { bDone }), "未锁的 B 的请求照常完成")
        expect(bURL != nil, "未锁的 B 仍然交付", "B 拿到 nil")
        expect(dataAt(bURL) == Data("B".utf8), "B 交付的是自己的字节")
    }
}

/// 同一路径、同一份元数据、不同文件版本：两个请求各自排队，不共用等待者。
///
/// 旧帧上的请求（期望版本 = A）换包后必须失败；换成 B 后重新打开取到新帧，
/// 新请求按 B 的身份另起一条队列，不被前面那个失败连坐。旧的「路径|时间|
/// 大小|条目」字符串键下它们是同一组：先排的 A 失败时会把后来的人一起放走。
private func testSamePathVersionsDoNotShareWaiters() {
    print("拖拽 · 同路径不同版本不共用等待者")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-samepath-waiters-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        guard let twins = makeTwinZips(in: work, stamp: stamp) else {
            expect(false, "同路径双版本用例的归档生成成功")
            return
        }

        let model = ArchiveModel()
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }

        // 1. 冷缓存排 A 的请求，紧接着（同步、还没开跑解压）把同路径换成 B：
        //    请求时的身份是 A 的，交付前对不上就是 A 自己失败
        var aURL: URL?
        var aDone = false
        model.payloadURL(for: entry) { url in
            aURL = url
            aDone = true
        }
        try? fm.removeItem(at: twins.a)
        guard (try? fm.copyItem(at: twins.b, to: twins.a)) != nil else {
            expect(false, "用 B 覆盖同一路径")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: twins.a.path)

        // 2. 旧列表上的新请求（期望版本仍然是帧上的 A）：立即失败，不得交付 B
        guard let stale = model.makePayloadSource() else {
            expect(false, "从旧列表取到固定来源")
            return
        }
        var staleURL: URL?
        var staleFailure: PayloadCache.Failure?
        var staleDone = false
        model.payloadURL(for: entry, source: stale) { url, failure in
            staleURL = url
            staleFailure = failure
            staleDone = true
        }
        expect(staleDone, "旧列表的新请求立即有结果")
        expect(staleURL == nil, "旧列表的新请求不交付")
        expect(staleFailure == .sourceChanged, "旧列表的新请求以 .sourceChanged 失败",
               "实际 \(staleFailure.map { "\($0)" } ?? "nil")")

        // 3. A 的请求也必须失败：换包后不得交付 B 的字节
        expect(waitUntil(20, { aDone }), "A 的请求有结果")
        expect(aURL == nil, "换包后 A 明确失败，不交付 B 的字节")

        // 4. 重新打开取到 B 的帧：新请求按 B 的身份排队，不被 A 的失败连坐
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let entryB = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "重开后 B 没打开")
            return
        }
        var bURL: URL?
        var bDone = false
        model.payloadURL(for: entryB) { url in
            bURL = url
            bDone = true
        }
        expect(waitUntil(20, { bDone }), "重开后 B 的请求照常完成，没有被 A 的失败连坐")
        expect(dataAt(bURL) == Data("B".utf8), "重开后 B 拿到自己的字节",
               textAt(bURL) ?? "nil")
    }
}

/// 归属表（副本目录 → 归档）必须有数量上限：零字节副本撑不大字节预算。
private func testPayloadOwnersAreBounded() {
    print("拖拽 · 副本归属表有数量上限")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-owners-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let src = work.appendingPathComponent("empty", isDirectory: true)
        try? fm.createDirectory(at: src, withIntermediateDirectories: true)
        var names: [String] = []
        for index in 0..<36 {
            let name = String(format: "e%02d.txt", index)
            fm.createFile(atPath: src.appendingPathComponent(name).path, contents: Data())
            names.append(name)
        }
        let zip = work.appendingPathComponent("empty.zip")
        guard runTool("/usr/bin/zip", ["-X", "-q", zip.path] + names, cwd: src) == 0 else {
            expect(false, "零字节条目归档生成成功")
            return
        }
        expect(fm.fileExists(atPath: zip.path), "零字节条目归档已落盘")

        let model = ArchiveModel()
        model.open(url: zip)
        guard waitUntil(20, { model.current?.archive == zip }) else {
            expect(false, "零字节条目归档没打开")
            return
        }
        let entries = model.current?.entries.filter { !$0.isDirectory } ?? []
        expect(entries.count == 36, "归档里有 36 个零字节条目", "实际 \(entries.count)")

        var exported: [URL] = []
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            var result: URL?
            var done = false
            model.payloadURL(for: entry) { url in
                result = url
                done = true
            }
            guard waitUntil(20, { done }) else {
                expect(false, "零字节条目 \(entry.path) 的请求有结果")
                return
            }
            if let result { exported.append(result) }
        }
        expect(exported.count == 36, "36 份零字节副本都导出成功", "实际 \(exported.count)")
        expect(model.ownedPayloadDirectoryCount <= PayloadCache.maxOwnedDirectories,
               "归属表不超过数量上限",
               "归属 \(model.ownedPayloadDirectoryCount) / 上限 \(PayloadCache.maxOwnedDirectories)")
        expect(model.payloadDirectoryCountOnDisk <= PayloadCache.maxOwnedDirectories,
               "磁盘上的副本目录不超过数量上限",
               "磁盘 \(model.payloadDirectoryCountOnDisk) / 上限 \(PayloadCache.maxOwnedDirectories)")
        expect(model.cachedPayloadCount <= PayloadCache.maxOwnedDirectories,
               "缓存索引也随退休一起收敛", "实际 \(model.cachedPayloadCount)")
        if let oldest = exported.first, let newest = exported.last {
            expect(!fm.fileExists(atPath: oldest.path), "最久未用的副本被退休（目录一起删）")
            expect(fm.fileExists(atPath: newest.path), "最新一份副本还在")
        }
    }
}

/// 列表已经解出来、还没取期望版本时被换包：不得建立「A 的条目 + B 的身份」的 Frame。
///
/// 这条是复审挖出来的窄窗口：`lists` 完成后才 stat 取身份，中间被替换就会让
/// 同一份 Frame 同时持有 A 的条目和 B 的身份，拖出去交付 B 的字节。
private func testLoadRejectsArchiveReplacedDuringListing() {
    print("拖拽 · 列表期间换包不建立来源")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-listing-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let srcA = work.appendingPathComponent("a", isDirectory: true)
        let srcB = work.appendingPathComponent("b", isDirectory: true)
        try? fm.createDirectory(at: srcA, withIntermediateDirectories: true)
        try? fm.createDirectory(at: srcB, withIntermediateDirectories: true)
        try? Data("A".utf8).write(to: srcA.appendingPathComponent("same.txt"))
        try? Data("B".utf8).write(to: srcB.appendingPathComponent("same.txt"))

        let aZip = work.appendingPathComponent("same.zip")
        let bZip = work.appendingPathComponent("b.zip")
        let zipA = runTool("/usr/bin/zip", ["-X", "-q", aZip.path, "same.txt"], cwd: srcA)
        let zipB = runTool("/usr/bin/zip", ["-X", "-q", bZip.path, "same.txt"], cwd: srcB)
        expect(zipA == 0 && zipB == 0, "竞态用例的归档生成成功", "退出码 \(zipA)/\(zipB)")
        guard zipA == 0, zipB == 0, let bBytes = try? Data(contentsOf: bZip) else { return }

        // 列表刚解完就把同路径原地覆盖成 B（同 inode、内容已变）
        let model = ArchiveModel()
        var replaced = false
        model.testingAfterListing = {
            replaced = (try? bBytes.write(to: aZip)) != nil
        }
        model.open(url: aZip)
        expect(waitUntil(20, { model.current != nil || model.errorMessage != nil }),
               "读取有结论")
        expect(replaced, "注入点确实完成了同路径覆盖")
        expect(model.current == nil, "列表期间换包不得建立 Frame")
        expect(model.errorMessage?.contains("重新打开") == true,
               "提示要求重新打开该压缩包", "实际 \(model.errorMessage ?? "nil")")

        // 不换包时照常打开，且交付的是替换后的真实内容：拒绝来自版本核对，
        // 不是这段逻辑把好包也挡了
        model.testingAfterListing = nil
        model.open(url: aZip)
        guard waitUntil(20, { model.current != nil }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "稳定归档仍可打开")
            return
        }
        expect(true, "稳定归档仍可打开")
        var exported: URL?
        model.payloadURL(for: entry) { exported = $0 }
        expect(waitUntil(20, { exported != nil }), "重开后能导出")
        let text = FileManager.default.contents(atPath: exported?.path ?? "")
            .flatMap { String(data: $0, encoding: .utf8) }
        expect(text == "B", "重开后交付的是替换后的内容", "实际 \(text ?? "nil")")
    }
}

/// 身份核对失败时不得留下密码与解锁状态：那份密码属于列表时的文件版本，
/// 换包之后再去解新文件或者绕过提示都是错的。
private func testRejectedLoadDoesNotKeepPassword() {
    print("拖拽 · 打开失败不留下密码")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-reject-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let copy = work.appendingPathComponent("secret.7z")
        guard (try? fm.copyItem(at: secret, to: copy)) != nil else {
            expect(false, "复制加密样例")
            return
        }
        let srcDir = work.appendingPathComponent("src", isDirectory: true)
        try? fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try? Data("B".utf8).write(to: srcDir.appendingPathComponent("same.txt"))
        let plain = work.appendingPathComponent("plain.zip")
        let zip = runTool("/usr/bin/zip", ["-X", "-q", plain.path, "same.txt"], cwd: srcDir)
        expect(zip == 0, "失败用例的替换包生成成功")
        guard zip == 0, let replacement = try? Data(contentsOf: plain) else { return }

        let model = ArchiveModel()
        var replaced = false
        model.testingAfterListing = {
            replaced = (try? replacement.write(to: copy)) != nil
        }
        model.open(url: copy)
        guard waitUntil(20, { model.passwordRequest != nil }),
              let request = model.passwordRequest else {
            expect(false, "加密包弹出密码提示")
            return
        }
        model.submitPassword("pw123", requestID: request.id)
        expect(waitUntil(20, { model.current != nil || model.errorMessage != nil }), "有结论")
        expect(replaced, "注入点完成了同路径覆盖")
        expect(model.current == nil, "版本对不上时不建立 Frame")
        expect(model.passwords[copy.path] == nil, "失败后不缓存密码",
               "实际 \(model.passwords[copy.path] ?? "nil")")
        expect(!model.unlocked.contains(copy.path), "失败后不标记为已解锁")
    }
}


/// 加载途中按下工具栏锁定（原地添加后的重载最容易撞上）：那份密码属于锁定之前，
/// 不能再写回去，载荷锁也不能被这次加载解开。
private func testLockDuringReloadKeepsArchiveLocked() {
    print("拖拽 · 加载期间锁定不被覆盖")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-lockreload-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let copy = work.appendingPathComponent("secret.7z")
        guard (try? fm.copyItem(at: secret, to: copy)) != nil else {
            expect(false, "复制加密样例")
            return
        }
        guard let model = openEncryptedFixture(copy, label: "加载期间锁定会话") else { return }
        expect(model.passwords[copy.path] != nil, "首次打开缓存了密码")

        // 重载途中锁定：模拟原地添加完成后 ArchiveWriter 触发的 reload 撞上锁定
        var locked = false
        model.testingAfterListing = {
            model.lockCurrent()
            locked = true
        }
        model.loadFrame(url: copy, resetTrail: false)
        expect(waitUntil(20, { locked }), "注入点触发了锁定")
        expect(waitUntil(20, { !model.isLoading }), "重载结束")

        expect(model.passwords[copy.path] == nil, "锁定后不得把密码写回",
               "实际 \(model.passwords[copy.path] ?? "nil")")
        expect(!model.unlocked.contains(copy.path), "锁定后不得标记为已解锁")
        expect(model.status.contains("已锁定"), "状态仍显示已锁定", "实际 \(model.status)")

        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }),
              let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "重载后的 Frame 里找不到 说明.txt")
            return
        }
        expectFulfillFails(drag.promise, "锁定后的承诺")
    }
}

/// 更早的窗口：密码读进来、第一次 await 之前就锁定。快照必须与读密码同段同步，
/// 否则快照到的是锁定之后的代次，正好批准把旧密码写回去。
private func testLockBeforeFirstAwaitKeepsArchiveLocked() {
    print("拖拽 · 首个 await 前锁定不被覆盖")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-earlylock-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let copy = work.appendingPathComponent("secret.7z")
        guard (try? fm.copyItem(at: secret, to: copy)) != nil else {
            expect(false, "复制加密样例")
            return
        }
        guard let model = openEncryptedFixture(copy, label: "早期锁定会话") else { return }
        expect(model.passwords[copy.path] != nil, "首次打开缓存了密码")

        var locked = false
        model.testingBeforeListing = {
            model.lockCurrent()
            locked = true
        }
        model.loadFrame(url: copy, resetTrail: false)
        expect(waitUntil(20, { locked }), "注入点在第一个 await 前触发锁定")
        expect(waitUntil(20, { !model.isLoading }), "重载结束")

        expect(model.passwords[copy.path] == nil, "早期锁定也不得把密码写回",
               "实际 \(model.passwords[copy.path] ?? "nil")")
        expect(!model.unlocked.contains(copy.path), "早期锁定不得标记为已解锁")
        expect(model.status.contains("已锁定"), "状态仍显示已锁定", "实际 \(model.status)")

        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }),
              let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "重载后的 Frame 里找不到 说明.txt")
            return
        }
        expectFulfillFails(drag.promise, "早期锁定后的承诺")
    }
}

/// 结束回调不能抢在排队的 drop 之前清令牌。
///
/// AppKit 在同一次 mouseUp 里先回调 `onDrop`（只是入队一个 MainActor Task）
/// 再回调 `draggingSession(_:endedAt:)`。以前 endedAt 同步清账，排队的暂存 drop
/// 查表时令牌已经没了，应用内拖进暂存条静默无效（drop 还已经 return true）。
private func testEndDragDelaysTokenInvalidation() {
    print("拖拽 · 结束回调不抢在排队的 drop 之前清令牌")
    MainActor.assumeIsolated {
        guard let (model, _, entry, _) = openHelloZip(label: "延后作废会话"),
              let source = model.makePayloadSource() else {
            expect(false, "延后作废用例的归档打开失败")
            return
        }
        let token = EntryDrag.beginDrag(
            EntryDrag.DraggedEntry(archive: source.frame.archive, path: entry.path, size: entry.size, kind: entry.kind)
        )
        expect(EntryDrag.activeTokenCount == 1, "拖拽开始时登记了令牌")

        // 模拟 AppKit 的时序：onDrop 先入队，endedAt 紧接着同步执行
        EntryDrag.endDrag(token, after: 0.4)
        expect(EntryDrag.activeTokenCount == 1, "结束回调之后令牌仍然有效（留给已排队的 drop）")

        var stashed = false
        Task { @MainActor in
            await EntryDrag.receiveStashDrop([tokenProvider(token)], model: model)
            stashed = model.stash.contains { $0.path == entry.path }
        }
        expect(waitUntil(5, { stashed }), "排队的暂存 drop 仍能按令牌登记")
        expect(waitUntil(5, { EntryDrag.activeTokenCount == 0 }), "延后窗口过去后令牌作废")
    }
}

// MARK: - performDrop 返回前同步发起读取

/// 记录 `load*` 调用时刻的 provider：读在什么时候发起、发起了几次、在哪个线程。
/// 真正的读取仍交给 super（数据来自注册的数据表示），所以结果与真实路径一致。
private final class RecordingProvider: NSItemProvider {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var onMain: [Bool] = []

    /// `fileURL` 非空：像访达那样带 `public.file-url` 数据表示
    /// `token` 非空：像本应用拖出的条目那样带令牌类型
    init(fileURL: URL? = nil, token: String? = nil, text: Bool = false) {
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
        if text {
            registerDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier, visibility: .all) { completion in
                completion(Data("hi".utf8), nil)
                return nil
            }
        }
    }

    /// 发起过的读取，按顺序：`data:<类型>` / `object:<类>`
    var loads: [String] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    /// 每次读取是不是在主线程发起的（`performDrop` 就在主线程调用栈里）
    var loadsOnMainThread: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return onMain
    }

    private func note(_ entry: String) {
        lock.lock()
        recorded.append(entry)
        onMain.append(Thread.isMainThread)
        lock.unlock()
    }

    override func loadObject(ofClass aClass: any NSItemProviderReading.Type,
                             completionHandler: @escaping @Sendable ((any NSItemProviderReading)?, (any Error)?) -> Void) -> Progress {
        note("object:\(NSStringFromClass(aClass))")
        return super.loadObject(ofClass: aClass, completionHandler: completionHandler)
    }

    override func loadDataRepresentation(forTypeIdentifier dataTypeIdentifier: String,
                                          completionHandler: @escaping @Sendable (Data?, (any Error)?) -> Void) -> Progress {
        note("data:\(dataTypeIdentifier)")
        return super.loadDataRepresentation(forTypeIdentifier: dataTypeIdentifier, completionHandler: completionHandler)
    }
}

/// `startExternalFileURLs` 的回调记录：来没来、来了几次、在哪个线程、带了什么
private final class DropCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[URL]] = []
    private var threads: [Bool] = []

    var count: Int { lock.lock(); defer { lock.unlock() }; return stored.count }
    var finished: Bool { count > 0 }
    var urls: [URL] { lock.lock(); defer { lock.unlock() }; return stored.first ?? [] }
    var onMainThread: Bool { lock.lock(); defer { lock.unlock() }; return threads.first ?? false }

    func record(_ urls: [URL]) {
        lock.lock()
        stored.append(urls)
        threads.append(Thread.isMainThread)
        lock.unlock()
    }
}

/// PR #31 复审 P0：`onDrop` 的闭包一返回，AppKit 就可能释放拖拽会话；以前是先
/// `return true`，再在 `Task` 里读 provider，偶发读不到 URL（用户看到「拖进来了
/// 却没反应」）。现在每个 provider 的读取都在 `performDrop` 返回**之前**发起，
/// 回调只负责主线程汇总；全是内部条目时返回 `false`，接受状态与实际行为一致。
private func testDropStartsProviderLoadsSynchronously() {
    print("拖拽 · performDrop 返回前同步发起 provider 读取")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-sync-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let a = work.appendingPathComponent("a.txt")
        let b = work.appendingPathComponent("b.txt")
        try? Data("a".utf8).write(to: a)
        try? Data("b".utf8).write(to: b)
        guard let (model, _, entry, _) = openHelloZip(label: "同步发起会话"),
              let drag = EntryDrag.makeDrag(for: entry, model: model) else {
            expect(false, "装配承诺（拿一个活令牌）")
            return
        }
        let tokenLoads = ["data:\(EntryDrag.tokenPasteboardType.rawValue)"]
        let urlLoads = ["data:\(UTType.fileURL.identifier)"]

        // 1. 两个外部文件：返回 true，而且**返回之前**两个 provider 都已经发起读取、各一次
        let first = RecordingProvider(fileURL: a)
        let second = RecordingProvider(fileURL: b)
        let box = DropCallbackBox()
        let accepted = EntryDrag.startExternalFileURLs(from: [first, second]) { box.record($0) }
        expect(accepted, "有外部文件：performDrop 返回 true（接下这次投放）")
        expect(first.loads == urlLoads && second.loads == urlLoads,
               "返回之前两个 provider 的读取都已同步发起（各一次）", "\(first.loads) / \(second.loads)")
        expect(first.loadsOnMainThread == [true] && second.loadsOnMainThread == [true],
               "读取就在 performDrop 的调用栈里（主线程）发起")
        expect(!box.finished, "回调不同步触发：结果异步汇总后才派发")
        expect(waitUntil(5) { box.finished }, "汇总后回调")
        expect(box.count == 1, "回调只来一次", "\(box.count)")
        expect(box.urls == [a, b], "按 provider 原顺序拿到 URL", "\(box.urls.map(\.path))")
        expect(box.onMainThread, "回调在主线程")
        expect(first.loads == urlLoads && second.loads == urlLoads,
               "数据表示读到了就不退回 loadObject：每个 provider 仍然只读一次",
               "\(first.loads) / \(second.loads)")

        // 2. 全是内部条目：返回 false、一个读取都不发起、不回调、不解压
        let internalProvider = RecordingProvider(token: drag.token)
        let staleProvider = RecordingProvider(token: "00000000-0000-0000-0000-000000000000")
        let never = DropCallbackBox()
        expect(!EntryDrag.startExternalFileURLs(from: [internalProvider, staleProvider]) { never.record($0) },
               "全是内部条目：返回 false（系统按「没放下」收场，不再报告成功）")
        expect(internalProvider.loads.isEmpty && staleProvider.loads.isEmpty,
               "不发起任何读取", "\(internalProvider.loads) / \(staleProvider.loads)")
        expect(!EntryDrag.startExternalFileURLs(from: []) { never.record($0) }, "空 provider 列表：返回 false")
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        expect(!never.finished, "没有回调")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0 && !ScratchUsage.shared.isWorking,
               "不解压、不兑现承诺")

        // 3. 内部条目混着外部文件：接下；令牌与 URL 都在返回前发起，令牌确认后剔除内部那份
        let mixed = RecordingProvider(fileURL: a)
        let mixedBox = DropCallbackBox()
        expect(EntryDrag.startExternalFileURLs(from: [internalProvider, mixed]) { mixedBox.record($0) },
               "混合：接下")
        expect(internalProvider.loads == tokenLoads && mixed.loads == urlLoads,
               "令牌读取与 URL 读取都在返回前同步发起", "\(internalProvider.loads) / \(mixed.loads)")
        expect(waitUntil(5) { mixedBox.finished }, "混合 drop 汇总")
        expect(mixedBox.urls == [a], "只有外部文件的 URL，内部条目被剔除", "\(mixedBox.urls.map(\.path))")
        expect(internalProvider.loads == tokenLoads, "内部条目确认后不再碰 URL（不兑现承诺）",
               "\(internalProvider.loads)")
        expect(model.cachedPayloadCount == 0 && model.payloadDirectoryCountOnDisk == 0, "剔除内部条目不解压")

        // 4. 过期令牌 + 外部文件：令牌读出来不是内部条目，它自己没有 URL 就跳过，不影响外部那份
        let staleMixed = RecordingProvider(fileURL: b)
        let staleBox = DropCallbackBox()
        expect(EntryDrag.startExternalFileURLs(from: [staleProvider, staleMixed]) { staleBox.record($0) },
               "过期令牌混着外部文件：接下")
        expect(staleProvider.loads == tokenLoads && staleMixed.loads == urlLoads,
               "返回前两者都已发起读取", "\(staleProvider.loads) / \(staleMixed.loads)")
        expect(waitUntil(5) { staleBox.finished } && staleBox.urls == [b],
               "过期令牌那份没有 URL 就跳过，外部文件照常", "\(staleBox.urls.map(\.path))")
        expect(staleProvider.loads == tokenLoads, "过期令牌那份没有文件 URL 类型：不为它读 URL",
               "\(staleProvider.loads)")

        // 5. 同一个 provider 既带令牌又带文件 URL（伪造）：先读令牌，确认不是内部条目才读 URL；
        //    令牌有效时到此为止，URL 一个字节都不读
        let forged = RecordingProvider(fileURL: a, token: "00000000-0000-0000-0000-000000000000")
        let forgedBox = DropCallbackBox()
        expect(EntryDrag.startExternalFileURLs(from: [forged]) { forgedBox.record($0) }, "伪造令牌：接下")
        expect(forged.loads == tokenLoads, "返回前只同步发起令牌读取（URL 要等令牌确认）", "\(forged.loads)")
        expect(waitUntil(5) { forgedBox.finished } && forgedBox.urls == [a],
               "令牌不是内部条目：接着读 URL", "\(forgedBox.urls.map(\.path))")
        expect(forged.loads == tokenLoads + urlLoads, "先令牌、后 URL，顺序不能反", "\(forged.loads)")
        let liveForged = RecordingProvider(fileURL: b, token: drag.token)
        let liveBox = DropCallbackBox()
        expect(EntryDrag.startExternalFileURLs(from: [liveForged]) { liveBox.record($0) }, "活令牌 + URL：接下")
        expect(liveForged.loads == tokenLoads, "返回前只发起令牌读取", "\(liveForged.loads)")
        expect(waitUntil(5) { liveBox.finished } && liveBox.urls.isEmpty, "确认是内部条目：URL 不读、不交给回调")
        expect(liveForged.loads == tokenLoads, "内部条目的 URL 一个字节都不读", "\(liveForged.loads)")

        // 6. 既没有令牌也没有文件 URL：返回 false、不读
        let text = RecordingProvider(text: true)
        expect(!EntryDrag.startExternalFileURLs(from: [text]) { never.record($0) }, "纯文本 provider：返回 false")
        expect(text.loads.isEmpty && !never.finished, "不读、不回调", "\(text.loads)")

        // 7. 真实 provider（访达那种，SwiftUI 由暂存板项建出来的）：结果与既有的解析一致
        let plain = NSItemProvider(contentsOf: a)!
        let realBox = DropCallbackBox()
        expect(EntryDrag.startExternalFileURLs(from: [NSItemProvider(contentsOf: work)!, plain]) { realBox.record($0) },
               "真实 provider：接下")
        expect(waitUntil(5) { realBox.finished } && realBox.urls == [work, a],
               "真实 provider 解析出文件 URL，顺序不变", "\(realBox.urls.map(\.path))")
        expect(externalURLs([plain, NSItemProvider(contentsOf: work)!]) == [a, work],
               "与既有的异步解析口径一致")

        // 8. 暂存条：令牌读取在返回前发起，按令牌登记进暂存；外部文件不接、不读
        let other = ArchiveModel()
        let stashProvider = RecordingProvider(token: drag.token)
        expect(EntryDrag.startStashDrop([stashProvider, mixed], model: other), "暂存条接下带令牌的 drop")
        expect(stashProvider.loads == tokenLoads && mixed.loads == urlLoads,
               "返回前只发起了令牌读取，外部那份不读", "\(stashProvider.loads) / \(mixed.loads)")
        expect(waitUntil(5) { other.stash.count == 1 }, "按令牌登记进暂存")
        expect(other.stash.first?.path == entry.path, "登记的就是拖出来的那条", "\(other.stash.map(\.path))")
        expect(EntryDrag.stashAccepts([stashProvider, mixed]), "与同步判定 stashAccepts 的口径一致")
        expect(!EntryDrag.startStashDrop([mixed], model: other), "只有外部文件：暂存条不接")
        expect(mixed.loads == urlLoads && other.stash.count == 1, "不接就不读、不登记", "\(mixed.loads)")
        expect(!EntryDrag.startStashDrop([], model: other), "空列表：不接")
        expect(model.cachedPayloadCount == 0 && other.cachedPayloadCount == 0, "进暂存不解压")
    }
}
