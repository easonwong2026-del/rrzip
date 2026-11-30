// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import Foundation
import UniformTypeIdentifiers

/// 拖出到访达的载荷。
///
/// 这里守的是一个很隐蔽的坑：访达向拖拽源要 `public.file-url`，
/// 如果只注册 `public.data`，它连「可以放」都不认，松手什么都不发生——
/// 用户看到的就是「拖出去没反应，也没解压」。
func runDragTests() {
    testDragOutProvider()
    testProviderExposesOnlyFileRepresentations()
    testDragBackIntoOwnWindow()
    testDirectoryExport()
    testFinderURLDataPointsAtExtractedPayload()
    testDirectoryFileRepresentationKeepsDescendants()
    testDragSourceStaysBound()
    testDragSourceRejectsReplacedFile()
    testLockedArchiveDoesNotDeliverCachedPayload()
    testLockedArchiveNeverPublishesDecryptedPayload()
    testLockedArchiveStaysLockedUntilPasswordVerified()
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
}

private func testDragOutProvider() {
    print("拖拽 · 条目拖出到访达")
    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drag-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let source = work.appendingPathComponent("说明.txt")
    try? Data("hello\n".utf8).write(to: source)

    // 1. 知道落点的 provider：两种文件表示都在（访达读 URL 数据，
    //    loadFileRepresentation 的消费方读 public.item 的文件表示）
    let withURL = EntryDrag.makeProvider(name: "说明.txt", payloadURL: source) { done in
        done(source, nil)
    }
    expect(withURL.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           "访达请求的 public.file-url 必须能被满足")
    expect(withURL.hasItemConformingToTypeIdentifier(UTType.item.identifier),
           "loadFileRepresentation 的 public.item 文件表示也在")
    expect(withURL.suggestedName == "说明.txt", "建议名与列表一致",
           "实际 \(withURL.suggestedName ?? "nil")")

    // 2. 没有落点（来源身份缺失）：只剩文件表示，拖到访达那边不会给错误地址
    let noURL = EntryDrag.makeProvider(name: "照片", payloadURL: nil) { done in
        done(nil, ArchiveError.tool("失败"))
    }
    expect(!noURL.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           "取不到预测落点时不注册 URL 数据")
    expect(noURL.hasItemConformingToTypeIdentifier(UTType.item.identifier),
           "文件表示仍然在")

    // 3. 真正走一次加载：能拿到文件，名字取自 suggestedName。
    //    注意：loadFileRepresentation 给的临时副本只在回调期间有效，
    //    出了回调就被系统删掉——内容和名字都必须在闭包里取。
    let box = ResultBox()
    withURL.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, _ in
        box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) })
    }
    expect(waitUntil(5, { box.value != nil }), "拖拽承诺能解析出文件")
    expect(box.value?.lastPathComponent == "说明.txt", "落盘名字用建议名",
           "实际 \(box.value?.lastPathComponent ?? "nil")")
    expect(box.contents == Data("hello\n".utf8), "内容与源文件一致",
           "实际 \(box.contents.map { "\($0.count) 字节" } ?? "nil")")
}

/// provider 里不得有任何内部载荷：以前那份「包\u{1F}条目\u{1F}大小」
/// 以 `com.rrzip.entry`（conforms to `public.data`）挂在 provider 上，
/// 真机上访达把它当成文件内容直接落盘（55 字节的路径串）。
/// 现在断言：注册的类型只有两份文件表示，谁也读不出那串载荷。
private func testProviderExposesOnlyFileRepresentations() {
    print("拖拽 · provider 不再对外暴露内部载荷")
    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drag-types-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let payload = Data("/tmp/某归档.zip\u{1F}说明.txt\u{1F}6".utf8)
    let source = work.appendingPathComponent("说明.txt")
    try? Data("hello\n".utf8).write(to: source)

    let provider = EntryDrag.makeProvider(name: "说明.txt", payloadURL: source) { done in
        done(source, nil)
    }
    expect(provider.registeredTypeIdentifiers == [UTType.fileURL.identifier, UTType.item.identifier],
           "对外注册的类型只有两份文件表示",
           "实际 \(provider.registeredTypeIdentifiers)")
    expect(!provider.hasItemConformingToTypeIdentifier("com.rrzip.entry"),
           "暂存条的内部类型不在 provider 上")
    expect(!provider.hasItemConformingToTypeIdentifier("com.rrzip.entry-drag"),
           "来源标记不在 provider 上")

    // 旧的那条泄漏路径：以 public.data 兼容的类型读——现在读到的只能是 URL，
    // 不可能是内部载荷
    let box = ResultBox()
    provider.loadDataRepresentation(forTypeIdentifier: "public.data") { data, error in
        box.set(nil, contents: data, error: error)
    }
    expect(waitUntil(5, { box.isFinished }), "public.data 请求有结果")
    let text = box.contents.flatMap { String(data: $0, encoding: .utf8) }
    expect(text == nil || text != String(data: payload, encoding: .utf8),
           "public.data 读不出内部载荷", text ?? "nil")
    if let data = box.contents, let url = URL(dataRepresentation: data, relativeTo: nil) {
        expect(url.path == source.path, "能读到的只有载荷的 URL", url.path)
    }
}

/// 拖回自己窗口：文件与目录都不能被当成「外部文件」再打开一次。
/// 识别改用进程内登记表：URL 反查——provider 上不再有内部标记。
private func testDragBackIntoOwnWindow() {
    print("拖拽 · 拖回自身窗口不触发打开")

    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drag-self-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let fileURL = work.appendingPathComponent("a.txt")
    try? Data("a".utf8).write(to: fileURL)

    let provider = EntryDrag.makeProvider(name: "a.txt", payloadURL: fileURL) { done in
        done(nil, nil)
    }
    // 模拟 onDrag 侧的登记与 drop 侧的反查
    MainActor.assumeIsolated {
        EntryDrag.beginDrag(EntryDrag.DraggedEntry(archive: URL(fileURLWithPath: "/tmp/a.zip"),
                                                    path: "a.txt", size: 6),
                            payloadURL: fileURL)
    }
    let dropped = dropSideURL(of: provider)
    expect(waitUntil(5, { dropped.isFinished }), "drop 侧能从 provider 读回 URL")
    expect(dropped.value?.path == fileURL.path, "读回的就是载荷 URL",
           dropped.value?.path ?? "nil")
    MainActor.assumeIsolated {
        expect(EntryDrag.draggedEntry(forPayloadAt: dropped.value ?? fileURL)?.path == "a.txt",
               "普通文件被识别为应用内拖拽")
    }

    let folderURL = work.appendingPathComponent("照片", isDirectory: true)
    try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
    let folder = EntryDrag.makeProvider(name: "照片", payloadURL: folderURL) { done in
        done(nil, nil)
    }
    MainActor.assumeIsolated {
        EntryDrag.beginDrag(EntryDrag.DraggedEntry(archive: URL(fileURLWithPath: "/tmp/b.zip"),
                                                    path: "照片/", size: 0),
                            payloadURL: folderURL)
    }
    let droppedFolder = dropSideURL(of: folder)
    expect(waitUntil(5, { droppedFolder.isFinished }), "目录 provider 也能读回 URL")
    MainActor.assumeIsolated {
        expect(EntryDrag.draggedEntry(forPayloadAt: droppedFolder.value ?? folderURL)?.path == "照片/",
               "目录被识别为应用内拖拽（目录没有载荷，也只能靠登记表）")
    }

    // 新一轮拖拽开始：旧账作废（同一时刻只有一条拖拽会话）
    MainActor.assumeIsolated {
        EntryDrag.beginDrag(EntryDrag.DraggedEntry(archive: URL(fileURLWithPath: "/tmp/c.zip"),
                                                    path: "c.txt", size: 1),
                            payloadURL: work.appendingPathComponent("c.txt"))
        expect(EntryDrag.draggedEntry(forPayloadAt: fileURL) == nil,
               "上一轮会话的登记已被新会话清掉")
    }

    // 外部文件（访达拖进来的）不能被误判成内部拖拽
    let external = NSItemProvider(contentsOf: URL(fileURLWithPath: "/tmp")) ?? NSItemProvider()
    let externalURL = dropSideURL(of: external)
    expect(waitUntil(5, { externalURL.isFinished }), "外部 provider 也能读出 URL")
    MainActor.assumeIsolated {
        expect(EntryDrag.draggedEntry(forPayloadAt: externalURL.value ?? URL(fileURLWithPath: "/tmp")) == nil,
               "外部拖入不被误判")
    }
}

/// 从 provider 读出 URL（drop 侧的识别路径）。回调线程不定，用盒子接。
private func dropSideURL(of provider: NSItemProvider) -> ResultBox {
    let box = ResultBox()
    _ = provider.loadObject(ofClass: URL.self) { value, _ in
        box.set(value, contents: nil)
    }
    return box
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

// MARK: - 访达那套读法（provider 级，不依赖访达）

/// 访达实际读的是 provider 同步交付的 `public.file-url` URL 数据。
/// 这条断言钉住新设计的关键不变式：**访达拿到的 URL 与解压真正落盘的
/// 位置是同一个**——以前 URL 数据根本不存在（只有懒加载的文件表示，
/// 赶不上拖拽会话的解析班车），访达退而读公开载荷才出现 55 字节文件。
private func testFinderURLDataPointsAtExtractedPayload() {
    print("拖拽 · 访达读到的 URL 就是解压落点")
    MainActor.assumeIsolated {
                let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("rrzip-drag-url-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let src = work.appendingPathComponent("src", isDirectory: true)
        try? FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try? Data("hello\n".utf8).write(to: src.appendingPathComponent("说明.txt"))
        let zip = work.appendingPathComponent("文件.zip")
        guard runTool("/usr/bin/zip", ["-X", "-q", zip.path, "说明.txt"], cwd: src) == 0 else {
            expect(false, "测试归档生成成功")
            return
        }

        let model = ArchiveModel()
        model.open(url: zip)
        guard waitUntil(20, { model.current?.archive == zip }),
              let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "归档没打开")
            return
        }

        let provider = EntryDrag.provider(for: entry, model: model)

        // 1. 访达的读法：public.file-url 的 URL 数据（同步交付）
        let box = ResultBox()
        provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
            box.set(nil, contents: data, error: error)
        }
        expect(waitUntil(5, { box.isFinished }), "URL 数据能读出")
        let finderURL = box.contents.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
        expect(finderURL != nil, "URL 数据解析回 URL",
               "实际 \(box.contents.map { "\($0.count)B" } ?? "nil")")
        guard let finderURL else { return }

        // 2. 解压落盘：provider 创建时的预热 + loadFileRepresentation 都会触发，
        //    落点必须与访达拿到的 URL 一致
        let delivery = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            delivery.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) }, error: error)
        }
        expect(waitUntil(20, { delivery.isFinished }), "文件表示能交付")

        expect(waitUntil(20, { FileManager.default.fileExists(atPath: finderURL.path) }),
               "访达拿到的 URL 上确实有解出来的文件", finderURL.path)
        let onDisk = FileManager.default.contents(atPath: finderURL.path)
        expect(onDisk == Data("hello\n".utf8), "那个 URL 的内容就是归档里的字节",
               "实际 \(onDisk.map { "\($0.count) 字节" } ?? "nil")")
        expect(delivery.contents == Data("hello\n".utf8),
               "loadFileRepresentation 交付的内容也是归档字节（不是载荷字符串）",
               "实际 \(delivery.contents.map { "\($0.count) 字节" } ?? "nil")")
        expect(delivery.contents != box.contents, "文件表示交付的不是 URL 数据本身")
    }
}

/// 目录条目的文件表示：loadFileRepresentation 拿回来的是**目录**，
/// 后代齐全，显式空目录也保留——这是「目录拖出去什么都没落盘」的直接回归。
private func testDirectoryFileRepresentationKeepsDescendants() {
    print("拖拽 · 目录条目的文件表示")
        let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drag-dirrep-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let src = work.appendingPathComponent("src", isDirectory: true)
    try? FileManager.default.createDirectory(at: src.appendingPathComponent("photos/nested"), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: src.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try? Data("A".utf8).write(to: src.appendingPathComponent("photos/a.jpg"))
    try? Data("C".utf8).write(to: src.appendingPathComponent("photos/nested/c.txt"))
    // 显式目录记录（photos/ 与 empty/ 都有自己的条目）
    let zip = work.appendingPathComponent("dirs.zip")
    guard runTool("/usr/bin/zip", ["-X", "-q", "-r", zip.path, "photos", "empty"], cwd: src) == 0 else {
        expect(false, "目录测试归档生成成功")
        return
        }

    MainActor.assumeIsolated {
        let model = ArchiveModel()
        model.open(url: zip)
        guard waitUntil(20, { model.current?.archive == zip }) else {
            expect(false, "目录归档没打开")
            return
        }

        @MainActor func check(_ entry: ArchiveEntry, label: String, descendants: [String]) {
            let provider = EntryDrag.provider(for: entry, model: model)
            // 访达读的 URL：也得是目录，后代齐全
            let urlBox = ResultBox()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                urlBox.set(nil, contents: data)
            }
            expect(waitUntil(5, { urlBox.isFinished }), "\(label)：URL 数据能读出")
            let url = urlBox.contents.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            expect(url != nil, "\(label)：URL 数据解析回目录地址")
            if let url {
                expect(waitUntil(20, { FileManager.default.fileExists(atPath: url.path) }),
                       "\(label)：预热解压把目录落到了访达拿到的地址上")
                for child in descendants {
                    expect(FileManager.default.fileExists(atPath: url.appendingPathComponent(child).path),
                           "\(label)：\(child) 在访达会拷到的目录里")
                }
            }

            // loadFileRepresentation 的交付：临时副本在回调里才算数。
            // 内容格式：首行 D（目录）/ F（文件），其后每行一个后代
            let box = ResultBox()
            provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { delivered, _ in
                if let delivered {
                    var isDir: ObjCBool = false
                    let sawDir = FileManager.default.fileExists(atPath: delivered.path, isDirectory: &isDir) && isDir.boolValue
                    var children: [String] = []
                    if let walker = FileManager.default.enumerator(atPath: delivered.path) {
                        while let child = walker.nextObject() as? String { children.append(child) }
                    }
                    let text = (sawDir ? "D" : "F") + "\n" + children.joined(separator: "\n")
                    box.set(delivered, contents: Data(text.utf8))
                } else {
                    box.set(nil, contents: nil)
                }
            }
            expect(waitUntil(20, { box.isFinished }), "\(label)：文件表示能交付")
            let listed = box.contents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            expect(listed.hasPrefix("D\n"), "\(label)：交付的是目录，不是文件", listed)
            for child in descendants {
                expect(listed.contains(child), "\(label)：交付目录里有 \(child)", listed)
            }
        }

        guard let photos = model.entries(at: "").first(where: { $0.name == "photos" && $0.isDirectory }) else {
            expect(false, "列表里没有 photos 目录")
            return
        }
        check(photos, label: "目录", descendants: ["a.jpg", "nested/c.txt"])

        guard let empty = model.entries(at: "").first(where: { $0.name == "empty" && $0.isDirectory }) else {
            expect(false, "列表里没有显式空目录 empty")
            return
        }
        check(empty, label: "显式空目录", descendants: [])
    }
}

// MARK: - 延迟请求的来源绑定

/// 接收端可能在很久之后才来要文件。那会儿窗口里可能已经换了另一个归档，
/// 同名同路径的文件就会变成另一个包里的内容。载荷必须把「创建 provider 时
/// 那一个归档」钉死，不能到执行时再读 model.current。
private func testDragSourceStaysBound() {
    print("拖拽 · 切包后仍从原始归档导出")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-bound-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }

        let srcA = work.appendingPathComponent("a", isDirectory: true)
        let srcB = work.appendingPathComponent("b", isDirectory: true)
        try? fm.createDirectory(at: srcA, withIntermediateDirectories: true)
        try? fm.createDirectory(at: srcB, withIntermediateDirectories: true)
        try? Data("A".utf8).write(to: srcA.appendingPathComponent("same.txt"))
        try? Data("B".utf8).write(to: srcB.appendingPathComponent("same.txt"))

        let aZip = work.appendingPathComponent("a.zip")
        let bZip = work.appendingPathComponent("b.zip")
        let zipA = runTool("/usr/bin/zip", ["-X", "-q", aZip.path, "same.txt"], cwd: srcA)
        let zipB = runTool("/usr/bin/zip", ["-X", "-q", bZip.path, "same.txt"], cwd: srcB)
        expect(zipA == 0 && zipB == 0, "两个测试归档生成成功", "退出码 \(zipA)/\(zipB)")
        guard zipA == 0, zipB == 0 else { return }

        let model = ArchiveModel()
        model.open(url: aZip)
        guard waitUntil(20, { model.current?.archive == aZip }),
              let entryA = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        let provider = EntryDrag.provider(for: entryA, model: model)
        // 内部拖拽的识别改走登记表：URL 能反查出登记的条目
        let selfURL = dropSideURL(of: provider)
        expect(waitUntil(5, { selfURL.isFinished }), "拖拽 provider 的 URL 能读出")
        MainActor.assumeIsolated {
            expect(EntryDrag.draggedEntry(forPayloadAt: selfURL.value
                        ?? URL(fileURLWithPath: "/nonexistent"))?.archive == aZip,
                   "拖拽 provider 登记了来源条目")
        }
        expect(provider.hasItemConformingToTypeIdentifier(UTType.item.identifier),
               "loadFileRepresentation 消费方要的 public.item 文件表示仍然挂着")

        // 切到 B：条目路径与名字都一样，内容不一样
        model.open(url: bZip)
        guard waitUntil(20, { model.current?.archive == bZip }),
              let entryB = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 B 没打开")
            return
        }
        expect(entryB.path == entryA.path, "两个包的条目路径相同（同路径不同内容）")

        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                    error: error)
        }
        expect(waitUntil(20, { box.isFinished }), "旧 provider 的回调来了")
        expect(box.value != nil, "旧 provider 仍然能交付文件", box.error.map { "\($0)" } ?? "")
        let text = box.contents.flatMap { String(data: $0, encoding: .utf8) }
        expect(text == "A", "交付的是创建 provider 时那个归档的内容", "实际 \(text ?? "nil")")

        // 来源窗口关掉之后再来要：必须明确失败，不能改用当前归档
        let stale = EntryDrag.provider(for: entryB, model: model)
        model.closeWindow()
        let staleBox = ResultBox()
        stale.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            staleBox.set(url, contents: nil, error: error)
        }
        expect(waitUntil(20, { staleBox.isFinished }), "来源失效后回调仍然会来")
        expect(staleBox.value == nil, "来源失效时不交付文件", staleBox.value?.path ?? "nil")
        expect(staleBox.error != nil, "来源失效时明确报错")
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

/// 缓存命中时锁定：必须失败、不得交付明文，也不得把明文留在缓存目录里。
private func testLockedArchiveDoesNotDeliverCachedPayload() {
    print("拖拽 · 锁定后不交付缓存明文")
    guard let secret = encryptedFixture() else { return }
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        guard let model = openEncryptedFixture(secret, label: "缓存命中会话") else { return }
        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "加密样例包里找不到 说明.txt")
            return
        }

        // 1. 先解一次进缓存，再命中一次：锁定前本来是可以交付的
        var warm: URL?
        model.payloadURL(for: entry) { warm = $0 }
        expect(waitUntil(30, { warm != nil }), "第一次导出成功")
        let expectedPlaintext = FileManager.default.contents(atPath: warm?.path ?? "")
        expect(expectedPlaintext == Data("hello\n".utf8), "解出来的就是归档里的明文",
               "实际 \(expectedPlaintext.map { "\($0.count) 字节" } ?? "nil")")
        var hit: URL?
        model.payloadURL(for: entry) { hit = $0 }
        expect(waitUntil(10, { hit != nil }), "缓存命中能直接交付")
        expect(model.cachedPayloadCount == 1, "临时副本进了缓存索引",
               "实际 \(model.cachedPayloadCount)")
        let plaintext = warm?.path ?? ""

        // 拖拽 provider 在锁定前创建：它手里还攥着当时的密码
        let provider = EntryDrag.provider(for: entry, model: model)

        // 2. 锁定：密码没了，该归档的缓存与待交付结果一起失效
        model.lockCurrent()
        expect(!model.isEncrypted, "锁定时密码被清掉")
        expect(model.isPayloadLocked(secret), "锁定状态按来源归档记住")
        expect(model.cachedPayloadCount == 0, "锁定使该归档的缓存整批失效")
        expect(waitUntil(5, { !FileManager.default.fileExists(atPath: plaintext) }),
               "锁定前解出的明文副本被删掉")

        // 3. 旧 provider 再来要：必须失败，不得交付任何明文
        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            box.set(url, contents: nil, error: error)
        }
        expect(waitUntil(20, { box.isFinished }), "锁定后旧 provider 的回调仍然会来")
        expect(box.value == nil, "锁定后不交付文件", box.value?.path ?? "nil")
        expect(box.error != nil, "锁定后明确报错")
        expect(model.status.contains("锁定"), "应用内状态说明了原因", model.status)
        expect(model.notice?.contains("锁定") == true, "应用内提示可见", model.notice ?? "nil")

        // 4. 直接再要一次也一样：命中不了缓存，也不重新解压
        var again: URL?
        var againDone = false
        model.payloadURL(for: entry) { url in
            again = url
            againDone = true
        }
        expect(waitUntil(10, { againDone }), "锁定后的请求有结果")
        expect(again == nil, "锁定后不产生新的临时副本")
        expect(model.cachedPayloadCount == 0, "锁定后缓存仍然是空的")

        // 5. 重新输入密码后能恢复：锁定不是不可逆的
        model.open(url: secret)
        guard waitUntil(20, { model.passwordRequest != nil }), let request = model.passwordRequest else {
            expect(false, "重新打开加密包弹出了密码提示")
            return
        }
        expect(model.isPayloadLocked(secret), "未输入密码前仍然是锁定状态")
        model.submitPassword("pw123", requestID: request.id)
        expect(waitUntil(20, { model.current?.archive == secret && !model.isLoading }),
               "重新输入密码后解锁")
        expect(!model.isPayloadLocked(secret), "解锁后按归档解除锁定")
        guard let reopened = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "重新解锁后列表里没有 说明.txt")
            return
        }
        var recovered: URL?
        model.payloadURL(for: reopened) { recovered = $0 }
        expect(waitUntil(30, { recovered != nil }), "解锁后可以重新导出")
        let recoveredContents = FileManager.default.contents(atPath: recovered?.path ?? "")
        expect(recoveredContents == expectedPlaintext, "恢复导出的内容逐字节相等",
               "实际 \(recoveredContents.map { "\($0.count) 字节" } ?? "nil")")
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

/// 同一路径换包：旧 provider 必须明确失败，不得交付任何字节。
///
/// 这里刻意把两个包做成同大小、同修改时间，只有 inode 不同：只按 size/mtime
/// 判断来源的实现在这个用例上会把 B 的字节当 A 交出去。
private func testDragSourceRejectsReplacedFile() {
    print("拖拽 · 同路径换包后旧 provider 失败")
    MainActor.assumeIsolated {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("rrzip-drag-replace-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }

        let srcA = work.appendingPathComponent("a", isDirectory: true)
        let srcB = work.appendingPathComponent("b", isDirectory: true)
        try? fm.createDirectory(at: srcA, withIntermediateDirectories: true)
        try? fm.createDirectory(at: srcB, withIntermediateDirectories: true)
        try? Data("A".utf8).write(to: srcA.appendingPathComponent("same.txt"))
        try? Data("B".utf8).write(to: srcB.appendingPathComponent("same.txt"))

        // zip 会把源文件的修改时间写进包里，先统一成一个固定值
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try? fm.setAttributes([.modificationDate: stamp],
                              ofItemAtPath: srcA.appendingPathComponent("same.txt").path)
        try? fm.setAttributes([.modificationDate: stamp],
                              ofItemAtPath: srcB.appendingPathComponent("same.txt").path)

        let aZip = work.appendingPathComponent("same.zip")
        let bZip = work.appendingPathComponent("b.zip")
        let zipA = runTool("/usr/bin/zip", ["-X", "-q", aZip.path, "same.txt"], cwd: srcA)
        let zipB = runTool("/usr/bin/zip", ["-X", "-q", bZip.path, "same.txt"], cwd: srcB)
        expect(zipA == 0 && zipB == 0, "换包用例的归档生成成功", "退出码 \(zipA)/\(zipB)")
        guard zipA == 0, zipB == 0 else { return }

        let sizeA = (try? aZip.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let sizeB = (try? bZip.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        expect(sizeA != nil && sizeA == sizeB, "两个包大小相同（只靠 size 区分不出来）",
               "A \(sizeA ?? -1) / B \(sizeB ?? -1)")
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: aZip.path)

        let model = ArchiveModel()
        model.open(url: aZip)
        guard waitUntil(20, { model.current?.archive == aZip }),
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        let provider = EntryDrag.provider(for: entry, model: model)

        // 用 B 覆盖同一路径：新 inode、同大小、同修改时间
        try? fm.removeItem(at: aZip)
        guard (try? fm.copyItem(at: bZip, to: aZip)) != nil else {
            expect(false, "把 B 覆盖到同一路径")
            return
        }
        try? fm.setAttributes([.modificationDate: stamp], ofItemAtPath: aZip.path)
        let replacedSize = (try? aZip.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        let replacedModified = (try? aZip.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        let sameStamp = replacedModified.map { abs($0.timeIntervalSince(stamp)) < 0.01 } ?? false
        expect(replacedSize == sizeA && sameStamp,
               "替换后同一路径上的文件仍然同大小、同修改时间",
               "size \(replacedSize ?? -1), mtime \(replacedModified.map { "\($0)" } ?? "nil")")

        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                    error: error)
        }
        expect(waitUntil(20, { box.isFinished }), "换包后旧 provider 的回调来了")
        expect(box.value == nil, "换包后不交付文件", box.value?.path ?? "nil")
        expect(box.contents == nil, "换包后不写任何字节")
        expect(box.error != nil, "换包后明确报错")
        expect(model.status.contains("更换"), "应用内状态说明了原因", model.status)

        // 替换后的包本身是好包：新会话能导出 B，说明失败来自来源校验而不是包坏了
        let fresh = ArchiveModel()
        fresh.open(url: aZip)
        guard waitUntil(20, { fresh.current?.archive == aZip }),
              let freshEntry = fresh.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "替换后的归档打不开")
            return
        }
        var freshURL: URL?
        fresh.payloadURL(for: freshEntry) { freshURL = $0 }
        expect(waitUntil(20, { freshURL != nil }), "替换后的包能正常导出")
        let freshText = FileManager.default.contents(atPath: freshURL?.path ?? "")
            .flatMap { String(data: $0, encoding: .utf8) }
        expect(freshText == "B", "替换后的包导出的是 B 的内容", "实际 \(freshText ?? "nil")")
    }
}

/// 锁定后输错密码不得解除锁定；锁前创建的 provider 在重新解锁后也必须失效。
private func testLockedArchiveStaysLockedUntilPasswordVerified() {
    print("拖拽 · 密码验证前不解除锁定")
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
        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "锁定重试会话里没有 说明.txt")
            return
        }
        let provider = EntryDrag.provider(for: entry, model: model)
        model.lockCurrent()
        expect(model.isPayloadLocked(secret), "锁定已生效")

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

        let lockedBox = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            lockedBox.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                          error: error)
        }
        expect(waitUntil(20, { lockedBox.isFinished }), "错密码后旧 provider 的回调来了")
        expect(lockedBox.value == nil, "错密码后旧 provider 不交付文件",
               lockedBox.value?.path ?? "nil")
        expect(lockedBox.contents == nil, "错密码后旧 provider 不写字节")
        expect(lockedBox.error != nil, "错密码后旧 provider 明确报错")

        // 2. 正确密码完成一次解压：锁解除，但锁前创建的 provider 已经作废
        model.extractAll()
        guard waitUntil(20, { model.passwordRequest != nil }), let rightPrompt = model.passwordRequest else {
            expect(false, "再次解压弹出密码提示")
            return
        }
        model.submitPassword("pw123", requestID: rightPrompt.id)
        expect(waitUntil(30, { model.job == nil && model.passwordRequest == nil }),
               "正确密码解压完成")
        expect(!model.isPayloadLocked(secret), "密码验证通过后才解除锁定")

        let staleBox = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            staleBox.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                         error: error)
        }
        expect(waitUntil(20, { staleBox.isFinished }), "解锁后旧 provider 的回调来了")
        expect(staleBox.value == nil, "解锁后锁前创建的 provider 仍然不交付",
               staleBox.value?.path ?? "nil")
        expect(staleBox.error != nil, "解锁后旧 provider 明确报错")

        // 3. 重新建 provider 才能导出，而且内容逐字节正确
        guard let current = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "解锁后列表里没有 说明.txt")
            return
        }
        let fresh = EntryDrag.provider(for: current, model: model)
        let freshBox = ResultBox()
        fresh.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            freshBox.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                         error: error)
        }
        expect(waitUntil(30, { freshBox.isFinished }), "重建的 provider 回调来了")
        expect(freshBox.value != nil, "重建的 provider 能交付文件",
               freshBox.error.map { "\($0)" } ?? "")
        expect(freshBox.contents == Data("hello\n".utf8), "交付内容逐字节正确",
               "实际 \(freshBox.contents.map { "\($0.count) 字节" } ?? "nil")")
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
/// 同窗口重开 B 的新 provider 必须拿到 B 的字节，不能命中 A 的缓存。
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
              let entryA = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        let providerA = EntryDrag.provider(for: entryA, model: model)

        // 1. 预热缓存：A 的字节进了「A 身份」的缓存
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

        let staleBox = ResultBox()
        providerA.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            staleBox.set(url, contents: nil, error: error)
        }
        expect(waitUntil(20, { staleBox.isFinished }), "旧 provider 的回调来了")
        expect(staleBox.value == nil && staleBox.error != nil, "旧 provider 明确失败")

        // 3. 同一窗口重开 B：新 provider 的键跟着身份走，不能命中 A 的缓存
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let entryB = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "重开后 B 没打开")
            return
        }
        var fresh: URL?
        model.payloadURL(for: entryB) { fresh = $0 }
        expect(waitUntil(20, { fresh != nil }), "重开后的请求有结果")
        expect(textAt(fresh) == "B", "拿到的是 B 的字节，不是缓存里的 A",
               textAt(fresh) ?? "nil")
        expect(model.cachedPayloadCount == 2, "两个来源各占一份缓存",
               "实际 \(model.cachedPayloadCount)")
    }
}

/// 同 inode 原地覆盖（只改内容与 mtime）：覆盖前创建的 provider 必须失败。
private func testInPlaceOverwriteInvalidatesSource() {
    print("拖拽 · 同 inode 原地覆盖让旧 provider 失效")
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
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        let provider = EntryDrag.provider(for: entry, model: model)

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

        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                    error: error)
        }
        expect(waitUntil(20, { box.isFinished }), "覆盖后旧 provider 的回调来了")
        expect(box.value == nil, "覆盖后旧 provider 不交付文件", box.value?.path ?? "nil")
        expect(box.contents == nil, "覆盖后旧 provider 不写字节")
        expect(box.error != nil, "覆盖后旧 provider 明确报错")

        // 重开之后新 provider 交付的是新内容
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let reopened = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "重开后归档没打开")
            return
        }
        var fresh: URL?
        model.payloadURL(for: reopened) { fresh = $0 }
        expect(waitUntil(20, { fresh != nil }), "重开后的请求有结果")
        expect(textAt(fresh) == "B", "重开后拿到的是新内容", textAt(fresh) ?? "nil")
    }
}

/// 打开 A 后在外部把同路径替换成 B，窗口还显示 A 的旧列表：
/// 从旧列表**第一次**创建的 provider 不得交付 B 的字节。
///
/// 这是「列表与来源身份错配」的回归：期望版本必须钉在产生列表的那一帧上，
/// 不能在创建 provider 时重新 stat——重新 stat 会把 B 的身份发给 A 的请求，
/// 交付就名正言顺地变成 B 的内容。
private func testStaleFrameProviderDoesNotDeliverReplacedArchive() {
    print("拖拽 · 旧列表创建的 provider 不交付换包后的字节")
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

        // 第一次从这份旧列表创建 provider 并让访达来要文件：必须明确失败
        let provider = EntryDrag.provider(for: entry, model: model)
        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                    error: error)
        }
        expect(waitUntil(20, { box.isFinished }), "换包后旧列表 provider 的回调来了")
        expect(box.value == nil, "旧列表的 provider 不交付文件", box.value?.path ?? "nil")
        expect(box.contents == nil, "旧列表的 provider 不写任何字节（尤其不是 B 的）")
        expect(box.error != nil, "旧列表的 provider 明确报错")
        expect(model.status.contains("更换"), "应用内状态说明了原因", model.status)
        expect(model.notice?.contains("重新打开") == true, "提示给出重新打开的出路",
               model.notice ?? "nil")
    }
}

/// 同 inode 原地覆盖且把 mtime 拨回原值：只比设备号 / inode / 大小 / mtime
/// 认不出来，覆盖前创建的 provider 不得交付覆盖后的内容；重新打开后的
/// 新 provider 必须交付新字节。
private func testInPlaceOverwriteKeepingTimestampsInvalidatesSource() {
    print("拖拽 · 同 inode 覆盖并拨回 mtime 后旧 provider 失效")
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
              let entry = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 A 没打开")
            return
        }
        let before = PayloadCache.SourceIdentity.capture(twins.a)
        expect(before != nil, "取到覆盖前 A 的身份")
        expect(model.makePayloadSource()?.identity == before,
               "provider 的期望版本就是帧上记录的那份（打开时的文件）")
        let provider = EntryDrag.provider(for: entry, model: model)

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

        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                    error: error)
        }
        expect(waitUntil(20, { box.isFinished }), "覆盖后旧 provider 的回调来了")
        expect(box.value == nil, "覆盖后旧 provider 不交付文件", box.value?.path ?? "nil")
        expect(box.contents == nil, "覆盖后旧 provider 不写任何字节")
        expect(box.error != nil, "覆盖后旧 provider 明确报错")
        expect(model.status.contains("更换"), "应用内状态说明了原因", model.status)
        expect(model.notice?.contains("重新打开") == true, "提示给出重新打开的出路",
               model.notice ?? "nil")

        // 重新打开后的新 provider 交付的是覆盖后的新字节（内容级断言）
        model.open(url: twins.a)
        guard waitUntil(20, { model.current?.archive == twins.a && !model.isLoading }),
              let reopened = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "重开后归档没打开")
            return
        }
        let fresh = EntryDrag.provider(for: reopened, model: model)
        let freshBox = ResultBox()
        fresh.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
            freshBox.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                         error: error)
        }
        expect(waitUntil(30, { freshBox.isFinished }), "重开后新 provider 的回调来了")
        expect(freshBox.value != nil, "重开后新 provider 能交付文件",
               freshBox.error.map { "\($0)" } ?? "")
        expect(freshBox.contents == Data("B".utf8), "重开后交付的是覆盖后的新内容",
               freshBox.contents.map { "\($0.count) 字节" } ?? "nil")
    }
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
        let legacyA = ThumbnailStore.cacheKey(archivePath: pathA.path, size: Int64(sizeA),
                                             modified: stampA, entry: "x.txt", maxPixel: 0)
        let legacyB = ThumbnailStore.cacheKey(archivePath: pathB.path, size: Int64(sizeB),
                                             modified: stampB, entry: entryInB, maxPixel: 0)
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

        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "重载后的 Frame 里找不到 说明.txt")
            return
        }
        let box = ResultBox()
        EntryDrag.provider(for: entry, model: model)
            .loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
                box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                        error: error)
            }
        expect(waitUntil(20, { box.isFinished }), "锁定后的拖拽回调来了")
        expect(box.contents == nil, "锁定后不交付明文")
        expect(box.error != nil, "锁定后明确报错")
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

        guard let entry = model.current?.entries.first(where: { $0.path == "说明.txt" }) else {
            expect(false, "重载后的 Frame 里找不到 说明.txt")
            return
        }
        let box = ResultBox()
        EntryDrag.provider(for: entry, model: model)
            .loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, error in
                box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) },
                        error: error)
            }
        expect(waitUntil(20, { box.isFinished }), "早期锁定后的拖拽回调来了")
        expect(box.contents == nil, "早期锁定后不交付明文")
        expect(box.error != nil, "早期锁定后明确报错")
    }
}
