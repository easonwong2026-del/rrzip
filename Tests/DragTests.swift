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
    testDragBackIntoOwnWindow()
    testDirectoryExport()
    testDragSourceStaysBound()
    testDragSourceRejectsReplacedFile()
    testLockedArchiveDoesNotDeliverCachedPayload()
    testLockedArchiveNeverPublishesDecryptedPayload()
    testLockedArchiveStaysLockedUntilPasswordVerified()
    testLockRetiresDiscardedPayload()
}

private func testDragOutProvider() {
    print("拖拽 · 条目拖出到访达")
    let work = FileManager.default.temporaryDirectory
        .appendingPathComponent("rrzip-drag-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    let source = work.appendingPathComponent("说明.txt")
    try? Data("hello\n".utf8).write(to: source)

    // 1. 带内部载荷（普通文件）：两种类型都要在
    let withPayload = EntryDrag.makeProvider(name: "说明.txt",
                                             payload: Data("p".utf8)) { done in
        done(source, nil)
    }
    expect(withPayload.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           "访达请求的 public.file-url 必须能被满足")
    expect(withPayload.hasItemConformingToTypeIdentifier(rrzipEntryType.identifier),
           "暂存条用的内部类型仍在")
    expect(withPayload.suggestedName == "说明.txt", "建议名与列表一致",
           "实际 \(withPayload.suggestedName ?? "nil")")

    // 2. 没有内部载荷（目录）：只留文件表示
    let directory = EntryDrag.makeProvider(name: "照片", payload: nil) { done in
        done(nil, ArchiveError.tool("失败"))
    }
    expect(!directory.hasItemConformingToTypeIdentifier(rrzipEntryType.identifier),
           "目录不该带内部载荷")
    expect(directory.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
           "目录也要能拖出")

    // 3. 真正走一次加载：能拿到文件，名字取自 suggestedName。
    //    注意：loadFileRepresentation 给的临时副本只在回调期间有效，
    //    出了回调就被系统删掉——内容和名字都必须在闭包里取。
    let box = ResultBox()
    withPayload.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, _ in
        box.set(url, contents: url.flatMap { FileManager.default.contents(atPath: $0.path) })
    }
    expect(waitUntil(5, { box.value != nil }), "拖拽承诺能解析出文件")
    expect(box.value?.lastPathComponent == "说明.txt", "落盘名字用建议名",
           "实际 \(box.value?.lastPathComponent ?? "nil")")
    expect(box.contents == Data("hello\n".utf8), "内容与源文件一致",
           "实际 \(box.contents.map { "\($0.count) 字节" } ?? "nil")")
}

/// 拖回自己窗口：文件与目录都不能被当成「外部文件」再打开一次。
///
/// 目录没有暂存载荷，只能靠独立的来源标记识别——只判断 rrzipEntryType 的话，
/// 目录会被漏掉，拖回窗口就开始解压然后报「不支持的格式」。
private func testDragBackIntoOwnWindow() {
    print("拖拽 · 拖回自身窗口不触发打开")

    let file = EntryDrag.makeProvider(name: "a.txt", payload: Data("p".utf8)) { done in
        done(nil, nil)
    }
    expect(EntryDrag.isInternal(file), "普通文件被识别为应用内拖拽")

    let folder = EntryDrag.makeProvider(name: "照片", payload: nil) { done in
        done(nil, nil)
    }
    expect(EntryDrag.isInternal(folder), "目录被识别为应用内拖拽")
    expect(!folder.hasItemConformingToTypeIdentifier(rrzipEntryType.identifier),
           "目录仍然不带暂存载荷")

    // 外部文件（访达拖进来的）不能被误判成内部拖拽
    let external = NSItemProvider(contentsOf: URL(fileURLWithPath: "/tmp")) ?? NSItemProvider()
    expect(!EntryDrag.isInternal(external), "外部拖入不被误判")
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
        expect(EntryDrag.isInternal(provider), "拖拽 provider 带内部标记")
        expect(provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               "访达要的 public.file-url 仍然挂着")

        // 切到 B：条目路径与名字都一样，内容不一样
        model.open(url: bZip)
        guard waitUntil(20, { model.current?.archive == bZip }),
              let entryB = model.current?.entries.first(where: { $0.path == "same.txt" }) else {
            expect(false, "归档 B 没打开")
            return
        }
        expect(entryB.path == entryA.path, "两个包的条目路径相同（同路径不同内容）")

        let box = ResultBox()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
        stale.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
        fresh.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, error in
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
