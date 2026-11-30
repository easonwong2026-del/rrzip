// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  原地添加：门禁（这个包能不能改）、预检（这批东西能不能加）、引擎的加密参数。
//
//  门禁与预检是纯逻辑，直接构造输入逐条断言；加密参数走真实 7zz，拿字节与列表
//  结果说话。所有拦截都要证明发生在**启动 7zz 之前**（`SevenZip.launchLog`），
//  且原包一个字节都没变。
//

import Darwin
import Foundation

func runInPlaceAddTests() {
    testInPlaceEditGateDecisions()
    guard SevenZip.isAvailable else {
        print("  · 跳过：Assets/7zz 不存在")
        return
    }
    testInPlaceAddPreflight()
    testInPlaceAddRejectionsBeforeSevenZip()
    testInPlaceEditGateEndToEnd()
    testSevenZipAddEncryption()
}

// MARK: - 脚手架

private var fm: FileManager { FileManager.default }

private func workDir(_ label: String) -> URL {
    let url = fm.temporaryDirectory
        .appendingPathComponent("rrzip-inplace-\(label)-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to url: URL) throws {
    try Data(text.utf8).write(to: url)
}

private func bytes(_ url: URL) -> Data {
    (try? Data(contentsOf: url)) ?? Data()
}

private func fileSize(_ url: URL) -> Int64 {
    (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? -1
}

/// 门禁的输入：默认是一个「什么问题都没有」的 zip 快照，再按用例改字段
private func context(_ archive: URL, detection: FormatDetection? = nil,
                     _ edit: (inout InPlaceEditContext) -> Void = { _ in }) -> InPlaceEditContext {
    var value = InPlaceEditContext(
        archive: archive,
        detection: detection ?? FormatDetector.detect(archive),
        isNested: false,
        expectedIdentity: PayloadCache.SourceIdentity.capture(archive),
        isLocked: false,
        hasPassword: false,
        containsEncryptedEntries: false,
        isEditing: false,
        writeGate: .idle,
        engineAvailable: true
    )
    edit(&value)
    return value
}

/// 直接跑 7zz（不走 SevenZip.run），用来造 SevenZip.create 造不出来的样例
@discardableResult
private func raw7zz(_ args: [String], cwd: URL? = nil) -> Int32 {
    guard let binary = SevenZip.binary else { return -1 }
    let process = Process()
    process.executableURL = binary
    process.arguments = args
    process.currentDirectoryURL = cwd
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return -1
    }
    return process.terminationStatus
}

/// `7zz l -slt -ba` 的块：路径 → 字段
private func sltBlocks(_ archive: URL, password: String? = nil) throws -> [String: [String: String]] {
    var args = ["l", "-slt", "-ba"]
    if let password { args.append("-p\(password)") }
    args += ["--", archive.path]
    let raw = try SevenZip.run(args, includeStdoutOnError: true)
    var blocks: [String: [String: String]] = [:]
    var current: [String: String] = [:]
    func flush() {
        if let path = current["Path"] { blocks[path] = current }
        current = [:]
    }
    for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
        guard let range = line.range(of: " = ") else { continue }
        let key = String(line[line.startIndex..<range.lowerBound])
        let value = String(line[range.upperBound...])
        if key == "Path" { flush() }
        current[key] = value
    }
    flush()
    return blocks
}

/// 最近一次 `7zz a` 的参数（没有就 nil）
private func lastAddArguments() -> [String]? {
    SevenZip.launchLog.last { $0.first == "a" }
}

private func hasAddLaunch() -> Bool {
    SevenZip.launchLog.contains { $0.first == "a" }
}

/// 打开一个不需要密码（或中央目录不加密）的包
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

// MARK: - 门禁：纯判定

/// 可编辑性判定逐条：格式白名单（后缀 / 魔数）、嵌套、引擎、只读、锁定、加密未解锁、
/// 被替换（新 inode / 同 inode 覆盖 / 拨回 mtime）、正在写、退出门禁；以及多条同时成立时的先后。
private func testInPlaceEditGateDecisions() {
    print("原地添加 · 门禁判定")
    MainActor.assumeIsolated {
        let work = workDir("gate")
        defer { try? fm.removeItem(at: work) }

        // 可编辑的样例：zip / 7z / 改了名的 zip / 改了名的 7z（靠魔数）
        let src = work.appendingPathComponent("src", isDirectory: true)
        try? fm.createDirectory(at: src, withIntermediateDirectories: true)
        try? write("x\n", to: src.appendingPathComponent("x.txt"))
        let zip = work.appendingPathComponent("a.zip")
        let seven = work.appendingPathComponent("a.7z")
        guard (try? SevenZip.create(at: zip, from: [src.appendingPathComponent("x.txt")], format: "zip",
                                    password: nil, volume: nil)) != nil,
              (try? SevenZip.create(at: seven, from: [src.appendingPathComponent("x.txt")], format: "7z",
                                    password: nil, volume: nil)) != nil else {
            expect(false, "门禁用例的样例包生成成功")
            return
        }
        let renamedZip = work.appendingPathComponent("renamed.bin")
        let renamed7z = work.appendingPathComponent("renamed.data")
        try? fm.copyItem(at: zip, to: renamedZip)
        try? fm.copyItem(at: seven, to: renamed7z)
        expect(InPlaceEditGate.decide(context(zip)) == .allowed(sevenZipType: "zip"), "zip 可原地添加")
        expect(InPlaceEditGate.decide(context(seven)) == .allowed(sevenZipType: "7z"), "7z 可原地添加")
        expect(InPlaceEditGate.decide(context(renamedZip)) == .allowed(sevenZipType: "zip"),
               "改了名的 zip 按魔数认出来，可添加且类型名是 zip",
               "\(InPlaceEditGate.decide(context(renamedZip)))")
        expect(InPlaceEditGate.decide(context(renamed7z)) == .allowed(sevenZipType: "7z"),
               "改了名的 7z 按魔数认出来", "\(InPlaceEditGate.decide(context(renamed7z)))")
        // 没有后缀的包：7zz `a` 不会原地更新，而是另建一个 .7z（实测），哪怕魔数认得出也不接
        let bareZip = work.appendingPathComponent("bare-zip")
        let bare7z = work.appendingPathComponent("bare-7z")
        try? fm.copyItem(at: zip, to: bareZip)
        try? fm.copyItem(at: seven, to: bare7z)
        expect(FormatDetector.detect(bare7z)?.format.id == "7zip", "没后缀的 7z 魔数认得出",
               "\(FormatDetector.detect(bare7z)?.format.id ?? "nil")")
        expect(InPlaceEditGate.decide(context(bareZip)) == .rejected(.noExtension("bare-zip")),
               "没后缀的 zip：拒绝（7zz 会另建 .7z，原包不动却报告成功）",
               "\(InPlaceEditGate.decide(context(bareZip)))")
        expect(InPlaceEditGate.decide(context(bare7z)) == .rejected(.noExtension("bare-7z")),
               "没后缀的 7z：拒绝", "\(InPlaceEditGate.decide(context(bare7z)))")
        expect(InPlaceEditGate.Rejection.noExtension("bare-7z").message
               == "7-Zip 只能原地更新带后缀的归档，bare-7z 没有后缀。\n请先改成 .zip 或 .7z 再添加文件。",
               "没后缀的 alert 文案")
        expect(InPlaceEditGate.decide(context(bareZip) { $0.isNested = true }) == .rejected(.nested),
               "嵌套仍优先于没后缀")

        // 不支持原地更新的格式：后缀认出来的就用后缀说
        for (name, label) in [("b.rar", "RAR"), ("b.tar", "TAR"), ("b.tar.gz", "TAR.GZ"), ("c.tgz", "TGZ"),
                              ("b.dmg", "DMG"), ("b.zipx", "ZIPX"), ("b.zip.001", "分卷压缩包"),
                              ("b.7z.001", "分卷压缩包"), ("b.apk", "APK"), ("b.jar", "JAR"), ("b.aar", "AAR"),
                              ("b.pkg", "PKG"), ("b.iso", "ISO")] {
            let url = work.appendingPathComponent(name)
            try? write("not really\n", to: url)
            let decision = InPlaceEditGate.decide(context(url))
            let expected: InPlaceEditGate.Decision = .rejected(.unsupportedFormat(label))
            expect(decision == expected, "\(name) 不能原地添加（\(label)）", "\(decision)")
        }
        let unknown = work.appendingPathComponent("unknown")
        try? write("\u{0}\u{1}\u{2}\u{3}", to: unknown)
        expect(InPlaceEditGate.decide(context(unknown, detection: nil)) == .rejected(.unsupportedFormat("这个文件")),
               "认不出来的文件不能原地添加")
        let tarMagic = work.appendingPathComponent("renamed-tar-magic.bin")
        var tarData = Data(count: 512)
        tarData.replaceSubrange(257..<(257 + 8), with: Array("ustar\u{0}00".utf8))
        try? tarData.write(to: tarMagic)
        expect(InPlaceEditGate.decide(context(tarMagic)) == .rejected(.unsupportedFormat("Tar Archive")),
               "魔数认出来的 tar 不能原地添加，显示格式名", "\(InPlaceEditGate.decide(context(tarMagic)))")

        // 嵌套包优先于一切
        expect(InPlaceEditGate.decide(context(zip) { $0.isNested = true; $0.engineAvailable = false })
               == .rejected(.nested), "嵌套包：拒绝")
        expect(InPlaceEditGate.decide(context(zip) { $0.engineAvailable = false })
               == .rejected(.engineUnavailable), "7zz 不在：拒绝")
        expect(InPlaceEditGate.decide(context(zip) { $0.isEditing = true }) == .rejected(.busy),
               "正在写：拒绝")
        for gate in [FormalWriteGate.waiting, .cancelling, .terminating] {
            expect(InPlaceEditGate.decide(context(zip) { $0.writeGate = gate }) == .rejected(.terminating),
                   "退出门禁 \(gate.rawValue)：拒绝")
        }
        expect(InPlaceEditGate.decide(context(zip) { $0.isLocked = true }) == .rejected(.locked),
               "锁定：拒绝")
        expect(InPlaceEditGate.decide(context(zip) { $0.containsEncryptedEntries = true })
               == .rejected(.encryptedWithoutPassword), "有加密条目没密码：拒绝")
        expect(InPlaceEditGate.decide(context(zip) { $0.containsEncryptedEntries = true; $0.hasPassword = true })
               == .allowed(sevenZipType: "zip"), "有加密条目且有密码：放行")

        // 只读：文件只读、目录只读都算
        let readOnly = work.appendingPathComponent("ro.zip")
        try? fm.copyItem(at: zip, to: readOnly)
        try? fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnly.path)
        expect(InPlaceEditGate.decide(context(readOnly)) == .rejected(.readOnly), "文件只读：拒绝")
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: readOnly.path)
        expect(InPlaceEditGate.decide(context(readOnly)) == .allowed(sevenZipType: "zip"), "改回可写：放行")
        let roFolder = work.appendingPathComponent("ro-folder", isDirectory: true)
        try? fm.createDirectory(at: roFolder, withIntermediateDirectories: true)
        let inRo = roFolder.appendingPathComponent("in.zip")
        try? fm.copyItem(at: zip, to: inRo)
        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roFolder.path)
        expect(InPlaceEditGate.decide(context(inRo)) == .rejected(.readOnly), "所在目录只读：拒绝")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roFolder.path)
        expect(InPlaceEditGate.decide(context(inRo)) == .allowed(sevenZipType: "zip"), "目录改回可写：放行")

        // 被外部替换：身份取不到、换 inode（同大小同 mtime）、同 inode 覆盖后拨回 mtime
        let stale = context(zip)
        expect(InPlaceEditGate.decide(context(zip) { $0.expectedIdentity = nil })
               == .rejected(.sourceChanged("a.zip")), "身份取不到：拒绝")
        let twin = work.appendingPathComponent("twin.zip")
        try? fm.copyItem(at: seven, to: twin)
        try? fm.removeItem(at: zip)
        try? fm.copyItem(at: renamedZip, to: zip)
        try? fm.setAttributes([.modificationDate: stale.expectedIdentity!.modified], ofItemAtPath: zip.path)
        expect(fileSize(zip) == stale.expectedIdentity!.size, "换包后大小相同（只靠 size 区分不出来）")
        expect(InPlaceEditGate.decide(stale) == .rejected(.sourceChanged("a.zip")),
               "同路径换成另一个文件（新 inode、同大小同 mtime）：拒绝", "\(InPlaceEditGate.decide(stale))")
        let fresh = context(zip)
        guard let handle = try? FileHandle(forWritingTo: zip) else {
            expect(false, "打开 zip 做原地覆盖")
            return
        }
        // 覆盖最后一个字节（不动大小），再把 mtime 拨回去：ctime / 指纹对不上
        _ = try? handle.seek(toOffset: UInt64(fileSize(zip) - 1))
        _ = try? handle.write(contentsOf: Data([0x42]))
        try? handle.close()
        try? fm.setAttributes([.modificationDate: fresh.expectedIdentity!.modified], ofItemAtPath: zip.path)
        expect(fileSize(zip) == fresh.expectedIdentity!.size, "原地覆盖后大小没变")
        expect(InPlaceEditGate.decide(fresh) == .rejected(.sourceChanged("a.zip")),
               "同 inode 原地覆盖并拨回 mtime：仍认出来被改过")

        // 多条同时成立：更根本的先说
        expect(InPlaceEditGate.decide(context(renamedZip) { $0.isNested = true; $0.isEditing = true })
               == .rejected(.nested), "嵌套优先于正在写")
        expect(InPlaceEditGate.decide(context(renamedZip) { $0.isEditing = true; $0.isLocked = true })
               == .rejected(.busy), "正在写优先于锁定")
        expect(InPlaceEditGate.decide(context(renamedZip) { $0.writeGate = .cancelling; $0.isLocked = true })
               == .rejected(.terminating), "退出门禁优先于锁定")
        expect(InPlaceEditGate.decide(context(renamedZip) { $0.isLocked = true; $0.containsEncryptedEntries = true })
               == .rejected(.locked), "锁定优先于加密未解锁")

        // 文案
        expect(InPlaceEditGate.Rejection.nested.message
               == "嵌套包里的内容来自外层包的临时副本，改动不会保存。\n请先把内层包导出，再单独打开编辑。",
               "嵌套包的提示沿用现有文案")
        expect(InPlaceEditGate.Rejection.unsupportedFormat("RAR").reason == "RAR 不支持原地添加", "RAR 的悬停文案")
        expect(InPlaceEditGate.Rejection.unsupportedFormat("分卷压缩包").reason == "分卷压缩包不支持原地添加",
               "分卷的悬停文案")
        expect(InPlaceEditGate.Rejection.unsupportedFormat("RAR").message.contains("仅支持对可写的非分卷 ZIP / 7Z 执行原地添加"),
               "格式不支持：alert 说明白名单")
        expect(InPlaceEditGate.Rejection.locked.message == "该加密压缩包已锁定，请重新打开解锁后再添加文件。", "锁定的 alert 文案")
        expect(InPlaceEditGate.Rejection.locked.reason == "加密包已锁定，请先重新解锁", "锁定的悬停文案")
        expect(InPlaceEditGate.Rejection.encryptedWithoutPassword.message
               == "该压缩包包含加密文件，当前未解锁。请先解压或通过密码解锁后再编辑。", "加密未解锁的 alert 文案")
        expect(InPlaceEditGate.Rejection.sourceChanged("a.zip").message
               == "a.zip 在打开后已被外部修改或替换，请重新打开后再添加文件。", "被替换的 alert 文案")
        expect(InPlaceEditGate.Rejection.sourceChanged("a.zip").status == "来源已变化，未写入", "被替换的状态栏")
        expect(InPlaceEditGate.Rejection.busy.reason == "正在修改压缩包，请稍候", "正在写的悬停文案")
        expect(InPlaceEditGate.Rejection.terminating.status == "正在退出，未执行新的写入", "退出门禁的状态栏与既有一致")
        expect(InPlaceEditGate.Rejection.readOnly.reason == "当前压缩包为只读，无法添加", "只读的悬停文案")
        for rejection in [InPlaceEditGate.Rejection.nested, .unsupportedFormat("RAR"), .noExtension("a"),
                          .engineUnavailable, .readOnly, .locked, .encryptedWithoutPassword,
                          .sourceChanged("a.zip"), .busy, .terminating] {
            expect(!rejection.message.isEmpty && !rejection.reason.isEmpty && !rejection.status.isEmpty,
                   "每种拒绝都有 alert / 悬停 / 状态栏三套文案：\(rejection)")
        }
    }
}

// MARK: - 预检：lstat 一次性拦截

/// 失效软链、循环软链、FIFO / 设备、当前归档自身（同文件 / 硬链接 / 软链）、祖先目录、
/// 目录里的软链或硬链接指向当前归档、prefix 逃逸、跨目录同名——全部整批拦截；
/// 有效软链（文件 / 目录）照常放行。
private func testInPlaceAddPreflight() {
    print("原地添加 · 预检")
    MainActor.assumeIsolated {
        let work = workDir("preflight")
        defer { try? fm.removeItem(at: work) }
        let plain = work.appendingPathComponent("plain", isDirectory: true)
        try? fm.createDirectory(at: plain, withIntermediateDirectories: true)
        try? write("plain\n", to: plain.appendingPathComponent("p.txt"))
        let archive = work.appendingPathComponent("a.zip")
        guard (try? SevenZip.create(at: archive, from: [plain.appendingPathComponent("p.txt")], format: "zip",
                                    password: nil, volume: nil)) != nil else {
            expect(false, "预检用例的归档生成成功")
            return
        }
        let ok = work.appendingPathComponent("ok.txt")
        try? write("ok\n", to: ok)
        let okDir = work.appendingPathComponent("okdir", isDirectory: true)
        try? fm.createDirectory(at: okDir.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try? write("n\n", to: okDir.appendingPathComponent("nested/n.txt"))

        // 有效软链：指向普通文件、指向目录（7zz 会跟进去，预检也走一遍）
        let goodLink = work.appendingPathComponent("good-link")
        try? fm.createSymbolicLink(at: goodLink, withDestinationURL: ok)
        let goodDirLink = work.appendingPathComponent("good-dirlink")
        try? fm.createSymbolicLink(at: goodDirLink, withDestinationURL: okDir)
        // 相对路径的软链也认（访达拖进来的多半是）
        let relativeLink = plain.appendingPathComponent("relative-link")
        try? fm.createSymbolicLink(atPath: relativeLink.path, withDestinationPath: "../ok.txt")

        func preflight(_ items: [URL], prefix: String = "") -> Error? {
            do {
                try InPlaceAddPreflight.validate(items: items, archive: archive, prefix: prefix)
                return nil
            } catch {
                return error
            }
        }
        func expectFailure(_ items: [URL], _ expected: InPlaceAddPreflight.Failure, _ label: String,
                           prefix: String = "") {
            let error = preflight(items, prefix: prefix)
            expect(error as? InPlaceAddPreflight.Failure == expected, label, "\(String(describing: error))")
        }

        expect(preflight([]) == nil, "空列表通过")
        expect(preflight([ok, okDir, goodLink, goodDirLink, relativeLink]) == nil, "普通文件、目录、有效软链照常通过",
               "\(String(describing: preflight([ok, okDir, goodLink, goodDirLink, relativeLink])))")

        // 失效软链
        let dangling = work.appendingPathComponent("dangling")
        try? fm.createSymbolicLink(at: dangling, withDestinationURL: work.appendingPathComponent("nope"))
        expectFailure([dangling], .danglingSymlink(dangling.path), "失效软链：整批拒绝并指明路径")
        expectFailure([ok, dangling], .danglingSymlink(dangling.path), "混在正常文件里的失效软链也拒绝")
        let danglingDir = work.appendingPathComponent("dangling-dir", isDirectory: true)
        try? fm.createDirectory(at: danglingDir, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: danglingDir.appendingPathComponent("inner-link"),
                                   withDestinationURL: work.appendingPathComponent("nope-2"))
        expectFailure([danglingDir], .danglingSymlink(danglingDir.appendingPathComponent("inner-link").path),
                      "目录树深处的失效软链也拒绝")

        // 循环软链
        let loopA = work.appendingPathComponent("loop-a")
        let loopB = work.appendingPathComponent("loop-b")
        try? fm.createSymbolicLink(at: loopA, withDestinationURL: loopB)
        try? fm.createSymbolicLink(at: loopB, withDestinationURL: loopA)
        expectFailure([loopA], .symlinkLoop(loopA.path), "循环软链：拒绝，不会死循环")
        let selfLoop = work.appendingPathComponent("self-loop")
        try? fm.createSymbolicLink(atPath: selfLoop.path, withDestinationPath: "self-loop")
        expectFailure([selfLoop], .symlinkLoop(selfLoop.path), "指向自己的软链：拒绝")

        // FIFO 与设备
        let fifo = work.appendingPathComponent("pipe")
        expect(mkfifo(fifo.path, 0o600) == 0, "造出 FIFO")
        expectFailure([fifo], .specialFile(fifo.path, kind: "FIFO"), "FIFO：拒绝（7zz 会永久阻塞）")
        let fifoDir = work.appendingPathComponent("fifo-dir", isDirectory: true)
        try? fm.createDirectory(at: fifoDir, withIntermediateDirectories: true)
        expect(mkfifo(fifoDir.appendingPathComponent("pipe").path, 0o600) == 0, "目录里造出 FIFO")
        expectFailure([fifoDir], .specialFile(fifoDir.appendingPathComponent("pipe").path, kind: "FIFO"),
                      "目录树里的 FIFO 也拒绝")
        expectFailure([URL(fileURLWithPath: "/dev/null")], .specialFile("/dev/null", kind: "设备"),
                      "设备节点：拒绝")
        let fifoLink = work.appendingPathComponent("fifo-link")
        try? fm.createSymbolicLink(at: fifoLink, withDestinationURL: fifo)
        expectFailure([fifoLink], .specialFile(fifoLink.path, kind: "FIFO"), "指向 FIFO 的软链：拒绝")

        // 当前归档自身与祖先目录
        expectFailure([archive], .containsArchive(archive.path), "归档本身：拒绝")
        let hard = work.appendingPathComponent("hard.zip")
        expect(link(archive.path, hard.path) == 0, "造出硬链接")
        expectFailure([hard], .containsArchive(hard.path), "指向归档的硬链接（同 inode）：拒绝")
        let soft = work.appendingPathComponent("soft.zip")
        try? fm.createSymbolicLink(at: soft, withDestinationURL: archive)
        expectFailure([soft], .containsArchive(soft.path), "指向归档的软链：拒绝")
        let viaDir = work.appendingPathComponent("via-dir", isDirectory: true)
        try? fm.createDirectory(at: viaDir.appendingPathComponent("deep"), withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: viaDir.appendingPathComponent("deep/link.zip"), withDestinationURL: archive)
        expectFailure([viaDir], .containsArchive(viaDir.appendingPathComponent("deep/link.zip").path),
                      "目录树里指向归档的软链：拒绝")
        let hardDir = work.appendingPathComponent("hard-dir", isDirectory: true)
        try? fm.createDirectory(at: hardDir, withIntermediateDirectories: true)
        expect(link(archive.path, hardDir.appendingPathComponent("h.zip").path) == 0, "目录里造出硬链接")
        expectFailure([hardDir], .containsArchive(hardDir.appendingPathComponent("h.zip").path),
                      "目录树里指向归档的硬链接：拒绝")
        expectFailure([work], .ancestorOfArchive(work.path), "归档所在的目录（祖先）：拒绝")
        let ancestorLink = work.appendingPathComponent("ancestor-link")
        try? fm.createSymbolicLink(at: ancestorLink, withDestinationURL: work)
        expectFailure([ancestorLink], .ancestorOfArchive(ancestorLink.path), "指向祖先目录的软链：拒绝")
        expectFailure([ok, work], .ancestorOfArchive(work.path), "多选里混进祖先目录：整批拒绝")
        expectFailure([okDir, archive], .containsArchive(archive.path), "多选里混进归档自身：整批拒绝")

        // 不存在的项、prefix 逃逸、跨目录同名
        let missing = work.appendingPathComponent("missing")
        expectFailure([missing], .missing(missing.path), "不存在的项：拒绝")
        let escape = preflight([ok], prefix: "../x/")
        expect((escape as? ArchiveError).map { if case .unsafePath = $0 { return true }; return false } ?? false,
               "prefix 逃逸：拒绝", "\(String(describing: escape))")
        let other = work.appendingPathComponent("other", isDirectory: true)
        try? fm.createDirectory(at: other, withIntermediateDirectories: true)
        try? write("other\n", to: other.appendingPathComponent("OK.txt"))    // 大小写不同也算同名
        let duplicate = preflight([ok, other.appendingPathComponent("OK.txt")])
        expect((duplicate as? ArchiveError).map { if case .tool = $0 { return true }; return false } ?? false,
               "跨目录同名（大小写不敏感）：拒绝", "\(String(describing: duplicate))")

        // 归档自己不存在时（新包），自包含判定自然不触发
        expect((try? InPlaceAddPreflight.validate(items: [ok], archive: work.appendingPathComponent("new.zip"),
                                                  prefix: "")) != nil,
               "目标归档还不存在时，普通文件通过")
    }
}

// MARK: - 预检经 performAdd：在启动 7zz 之前被拒

/// 走真实的 performAdd：失效 / 循环软链、FIFO、自包含路径在启动 7zz **之前**被拒，
/// 原包字节不变、账本归零、错误与状态按现有风格可见。
private func testInPlaceAddRejectionsBeforeSevenZip() {
    print("原地添加 · 预检拦截发生在启动 7zz 之前")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        FormalWriteLedger.shared.reset()
        defer { FormalWriteLedger.shared.reset() }
        let work = workDir("before-7zz")
        defer { try? fm.removeItem(at: work) }
        let archive = work.appendingPathComponent("a.zip")
        try? makeSeedArchive(at: archive)
        guard let model = openModel(archive, label: "预检拦截") else { return }
        let before = bytes(archive)

        let fifo = work.appendingPathComponent("pipe")
        expect(mkfifo(fifo.path, 0o600) == 0, "造出 FIFO")
        let dangling = work.appendingPathComponent("dangling")
        try? fm.createSymbolicLink(at: dangling, withDestinationURL: work.appendingPathComponent("nope"))
        let loop = work.appendingPathComponent("loop")
        try? fm.createSymbolicLink(atPath: loop.path, withDestinationPath: "loop")
        let soft = work.appendingPathComponent("soft.zip")
        try? fm.createSymbolicLink(at: soft, withDestinationURL: archive)

        for (item, expected, label) in [
            (fifo, InPlaceAddPreflight.Failure.specialFile(fifo.path, kind: "FIFO"), "FIFO"),
            (dangling, .danglingSymlink(dangling.path), "失效软链"),
            (loop, .symlinkLoop(loop.path), "循环软链"),
            (archive, .containsArchive(archive.path), "归档自身"),
            (soft, .containsArchive(soft.path), "指向归档的软链"),
            (work, .ancestorOfArchive(work.path), "祖先目录")
        ] {
            SevenZip.clearLaunchLog()
            model.errorMessage = nil
            let task = model.performAdd([item], to: archive, prefix: "")
            _ = task
            expect(waitAddFinished(model), "\(label)：被拒后收尾", model.status)
            expect(model.errorMessage == expected.message, "\(label)：错误文案与预检一致",
                   "\(model.errorMessage ?? "nil")")
            expect(model.status == "加入失败", "\(label)：状态栏如实说失败", model.status)
            expect(!hasAddLaunch(), "\(label)：没有启动过 7zz a（拦截在启动 7zz 之前）",
                   "\(SevenZip.launchLog.map { $0.first ?? "" })")
            expect(SevenZip.launchLog.isEmpty, "\(label)：连 7zz l 都没起过", "\(SevenZip.launchLog.count)")
            expect(bytes(archive) == before, "\(label)：原包字节不变")
            expect(FormalWriteLedger.shared.isEmpty, "\(label)：账本归零")
            expect(model.current?.entries.contains { $0.path == "seed.txt" } == true, "\(label)：列表还是原来的")
        }
        expect((try? SevenZip.verify(archive)) != nil, "拦截之后原包仍完整可校验")
    }
}

// MARK: - 门禁经 performAdd / addFiles：端到端

/// 嵌套包、不支持的格式、被外部替换、正在写、加密未解锁、已锁定、退出门禁：走真实的
/// performAdd 逐条验证——文案与状态按现有风格、不启动 7zz、原包不变；成功后身份刷新，可连续二次添加。
private func testInPlaceEditGateEndToEnd() {
    print("原地添加 · 门禁端到端")
    MainActor.assumeIsolated {
    ScratchUsage.shared.reset()
    FormalWriteLedger.shared.reset()
    defer { FormalWriteLedger.shared.reset() }
    let work = workDir("gate-e2e")
    defer { try? fm.removeItem(at: work) }
    let archive = work.appendingPathComponent("seed.zip")
    try? makeSeedArchive(at: archive)
    let added = work.appendingPathComponent("added.txt")
    try? write("added\n", to: added)

    // 1. 嵌套包：沿用的文案，不启动 7zz
    guard let nestedModel = openModel(archive, label: "嵌套包"),
          let inner = nestedModel.current?.entries.first(where: { $0.path == "inner.zip" }) else {
        expect(false, "嵌套包用例的外层归档打开")
        return
    }
    nestedModel.enter(inner)
    guard waitUntil(20, { nestedModel.isNested && !nestedModel.isLoading }) else {
        expect(false, "进入嵌套包", nestedModel.status)
        return
    }
    SevenZip.clearLaunchLog()
    let nestedBefore = bytes(nestedModel.current!.archive)
    nestedModel.performAdd([added], to: nestedModel.current!.archive, prefix: "")
    expect(nestedModel.errorMessage == InPlaceEditGate.Rejection.nested.message, "嵌套包：alert 沿用现有文案",
           nestedModel.errorMessage ?? "nil")
    expect(nestedModel.status == "嵌套包不可添加", "嵌套包：状态栏", nestedModel.status)
    expect(!hasAddLaunch() && FormalWriteLedger.shared.isEmpty, "嵌套包：不启动 7zz、不登记")
    expect(bytes(nestedModel.current!.archive) == nestedBefore, "嵌套包：临时副本未变")
    nestedModel.goBack()

    // 2. 不支持的格式：tar 打得开，但改不了
    let tarSource = work.appendingPathComponent("tar-src", isDirectory: true)
    try? fm.createDirectory(at: tarSource, withIntermediateDirectories: true)
    try? write("t\n", to: tarSource.appendingPathComponent("t.txt"))
    let tar = work.appendingPathComponent("b.tar")
    try? Tar.create(at: tar, from: [tarSource.appendingPathComponent("t.txt")], format: "tar")
    guard let tarModel = openModel(tar, label: "tar") else { return }
    SevenZip.clearLaunchLog()
    let tarBefore = bytes(tar)
    tarModel.performAdd([added], to: tar, prefix: "")
    expect(tarModel.errorMessage?.contains("仅支持对可写的非分卷 ZIP / 7Z 执行原地添加") == true
           && tarModel.errorMessage?.contains("TAR 不能原地修改") == true,
           "tar：alert 说明白名单与格式", tarModel.errorMessage ?? "nil")
    expect(tarModel.status == "TAR 不支持原地添加", "tar：状态栏", tarModel.status)
    expect(!hasAddLaunch() && FormalWriteLedger.shared.isEmpty, "tar：不启动 7zz、不登记")
    expect(bytes(tar) == tarBefore, "tar：原包不变")

    // 3. 打开后被外部替换（新 inode）：拒绝，磁盘上的新文件原样
    guard let model = openModel(archive, label: "被替换") else { return }
    let other = work.appendingPathComponent("other.zip")
    _ = raw7zz(["a", "-tzip", other.path, added.path])
    try? fm.removeItem(at: archive)
    try? fm.copyItem(at: other, to: archive)
    let replacedBytes = bytes(archive)
    SevenZip.clearLaunchLog()
    model.performAdd([added], to: archive, prefix: "")
    expect(model.errorMessage == InPlaceEditGate.Rejection.sourceChanged("seed.zip").message,
           "被替换：alert 指名道姓", model.errorMessage ?? "nil")
    expect(model.status == "来源已变化，未写入", "被替换：状态栏", model.status)
    expect(!hasAddLaunch() && FormalWriteLedger.shared.isEmpty, "被替换：不启动 7zz、不登记")
    expect(bytes(archive) == replacedBytes, "被替换：磁盘上的新文件一个字节没动")

    // 4. 正在写：第二次添加被拒，第一次照常写完
    guard let busyModel = openModel(other, label: "正在写") else { return }
    let first = work.appendingPathComponent("first.txt")
    try? write("first\n", to: first)
    busyModel.performAdd([first], to: other, prefix: "")
    expect(FormalWriteLedger.shared.count == 1 && busyModel.isEditingArchive, "第一次添加：同步登记、标记正在写")
    let blocked = work.appendingPathComponent("blocked.txt")
    try? write("blocked\n", to: blocked)
    busyModel.errorMessage = nil
    busyModel.performAdd([blocked], to: other, prefix: "")
    expect(busyModel.errorMessage == nil, "正在写：不弹 alert", busyModel.errorMessage ?? "nil")
    expect(busyModel.status == "正在修改压缩包，未写入", "正在写：状态栏", busyModel.status)
    expect(busyModel.notice == InPlaceEditGate.Rejection.busy.message, "正在写：轻提示说明等待",
           busyModel.notice ?? "nil")
    expect(FormalWriteLedger.shared.count == 1, "正在写：第二次不登记（没有第二个 7zz）")
    expect(waitAddFinished(busyModel), "第一次添加写完")
    let afterBusy = (try? SevenZip.list(other)) ?? []
    expect(afterBusy.contains { $0.path == "first.txt" } && !afterBusy.contains { $0.path == "blocked.txt" },
           "正在写：只有第一次的内容进包", "\(afterBusy.map(\.path))")
    expect(busyModel.notice == "已加入 1 项到 other.zip", "写完后的完成反馈靠轻提示", busyModel.notice ?? "nil")
    expect(busyModel.isEditingArchive == false && !busyModel.isLoading, "写完：忙碌标记复位")

    // 5. 加密 ZIP：rrzip 打开时就要密码（libarchive 在首个加密条目上触发），解锁后才能加；
    //    引擎层兜底：不带密码写不进一个字节；带密码写进去的新条目仍是 AES-256
    let encrypted = work.appendingPathComponent("enc.zip")
    try? SevenZip.create(at: encrypted, from: [added], format: "zip", password: "pw123", volume: nil)
    guard let encModel = openEncryptedModel(encrypted, password: "pw123", label: "加密 zip") else { return }
    expect(encModel.passwords[encrypted.path] == "pw123" && encModel.isEncrypted, "加密 zip 解锁后记住了密码")
    let encBefore = bytes(encrypted)
    SevenZip.clearLaunchLog()
    encModel.performAdd([first], to: encrypted, prefix: "", password: nil)
    expect(waitAddFinished(encModel), "加密 zip 不带密码：收尾", encModel.status)
    expect(encModel.errorMessage?.contains("该压缩包包含加密文件，当前未解锁") == true,
           "加密 zip 不带密码：引擎层拦截并说明原因", encModel.errorMessage ?? "nil")
    expect(!hasAddLaunch(), "加密 zip 不带密码：没有启动 7zz a（引擎层用 l 探测后拒绝）",
           "\(SevenZip.launchLog.map { $0.first ?? "" })")
    expect(bytes(encrypted) == encBefore, "加密 zip 不带密码：原包字节不变（没混进明文）")
    expect(FormalWriteLedger.shared.isEmpty, "加密 zip 不带密码：账本归零")
    encModel.errorMessage = nil
    encModel.performAdd([first], to: encrypted, prefix: "", password: "pw123")
    expect(waitAddFinished(encModel), "加密 zip 带密码添加写完", encModel.status)
    expect(encModel.errorMessage == nil, "加密 zip 带密码添加没有报错", encModel.errorMessage ?? "nil")
    let encBlocks = (try? sltBlocks(encrypted, password: "pw123")) ?? [:]
    expect(encBlocks["first.txt"]?["Encrypted"] == "+" && encBlocks["first.txt"]?["Method"]?.hasPrefix("AES-256") == true,
           "加密 zip 新条目用 AES-256 加密", "\(encBlocks["first.txt"] ?? [:])")
    expect((try? SevenZip.verify(encrypted, password: "pw123")) != nil, "加密 zip 原密码完整校验通过")
    let outNoPass = work.appendingPathComponent("out-nopass", isDirectory: true)
    expect(raw7zz(["x", "-y", "-p", "-o\(outNoPass.path)", encrypted.path, "first.txt"]) != 0,
           "不带密码解不出新条目（没有明文混入）")
    expect(bytes(outNoPass.appendingPathComponent("first.txt")).isEmpty,
           "不带密码解压没有落盘任何明文（7zz 只留下 0 字节占位）")

    // 6. 已锁定的头加密 7z：拦截
    let locked7z = work.appendingPathComponent("locked.7z")
    try? SevenZip.create(at: locked7z, from: [added], format: "7z", password: "pw123", volume: nil)
    guard let lockedModel = openEncryptedModel(locked7z, password: "pw123", label: "头加密 7z") else { return }
    lockedModel.lockCurrent()
    let lockedBefore = bytes(locked7z)
    SevenZip.clearLaunchLog()
    lockedModel.performAdd([first], to: locked7z, prefix: "")
    expect(lockedModel.errorMessage == InPlaceEditGate.Rejection.locked.message, "锁定：alert 文案",
           lockedModel.errorMessage ?? "nil")
    expect(lockedModel.status == "加密包已锁定，未写入", "锁定：状态栏", lockedModel.status)
    expect(!hasAddLaunch() && FormalWriteLedger.shared.isEmpty, "锁定：不启动 7zz、不登记")
    expect(bytes(locked7z) == lockedBefore, "锁定：原包不变")

    // 7. 退出门禁已接管：与既有的拒绝口径一致
    guard let exitModel = openModel(archive, label: "退出门禁") else { return }
    FormalWriteLedger.shared.setGate(.waiting)
    exitModel.performAdd([first], to: archive, prefix: "")
    expect(exitModel.status == "正在退出，未执行新的写入", "退出门禁：状态栏与既有一致", exitModel.status)
    expect(exitModel.notice == InPlaceEditGate.Rejection.terminating.message, "退出门禁：轻提示", exitModel.notice ?? "nil")
    expect(!hasAddLaunch() && FormalWriteLedger.shared.isEmpty, "退出门禁：不启动 7zz、不登记")
    FormalWriteLedger.shared.setGate(.idle)

    // 8. 正常路径：写完身份刷新，列表回到原目录，可以连续二次添加
    exitModel.errorMessage = nil
    SevenZip.clearLaunchLog()
    exitModel.performAdd([first], to: archive, prefix: "")
    expect(waitAddFinished(exitModel), "正常添加写完", exitModel.status)
    expect(exitModel.errorMessage == nil, "正常添加没有报错", exitModel.errorMessage ?? "nil")
    expect(exitModel.current?.archive == archive && exitModel.current?.entries.contains { $0.path == "first.txt" } == true,
           "列表刷新后看到新文件", "\(exitModel.current?.entries.map(\.path) ?? [])")
    expect(exitModel.current?.expectedIdentity?.matches(archive) == true, "写完后期望身份刷新成磁盘上的新版本")
    expect(exitModel.notice == "已加入 1 项到 seed.zip", "完成反馈", exitModel.notice ?? "nil")
    let second = work.appendingPathComponent("second.txt")
    try? write("second\n", to: second)
    exitModel.performAdd([second], to: archive, prefix: "")
    expect(waitAddFinished(exitModel), "连续二次添加写完", exitModel.status)
    expect(exitModel.errorMessage == nil, "二次添加没有被「来源已变化」误拦", exitModel.errorMessage ?? "nil")
    let final = (try? SevenZip.list(archive)) ?? []
    expect(final.contains { $0.path == "first.txt" } && final.contains { $0.path == "second.txt" },
           "两次添加的内容都在", "\(final.map(\.path))")
    expect((try? SevenZip.verify(archive)) != nil, "原包完整可校验")

    // 9. 子目录里添加：落点正确，门禁放行；指向目录的有效软链按目标内容写入
    let sub = work.appendingPathComponent("sub", isDirectory: true)
    try? fm.createDirectory(at: sub.appendingPathComponent("inner"), withIntermediateDirectories: true)
    try? write("deep\n", to: sub.appendingPathComponent("inner/deep.txt"))
    let dirLink = work.appendingPathComponent("dir-link")
    try? fm.createSymbolicLink(at: dirLink, withDestinationURL: sub)
    let target = work.appendingPathComponent("target", isDirectory: true)
    try? fm.createDirectory(at: target.appendingPathComponent("docs"), withIntermediateDirectories: true)
    try? write("doc\n", to: target.appendingPathComponent("docs/doc.txt"))
    let folderArchive = work.appendingPathComponent("folder.zip")
    try? SevenZip.create(at: folderArchive, from: [target.appendingPathComponent("docs")], format: "zip",
                         password: nil, volume: nil)
    guard let folderModel = openModel(folderArchive, label: "带目录的包"),
          folderModel.current?.entries.contains(where: { $0.path == "docs/" }) == true else {
        expect(false, "带目录的包打开")
        return
    }
    folderModel.jump(to: "docs")
    folderModel.performAdd([dirLink], to: folderArchive, prefix: "docs/")
    expect(waitAddFinished(folderModel), "子目录添加写完", folderModel.status)
    expect(folderModel.errorMessage == nil, "指向目录的有效软链照常加入", folderModel.errorMessage ?? "nil")
    let listed = (try? SevenZip.list(folderArchive)) ?? []
    expect(listed.contains { $0.path == "docs/dir-link/inner/deep.txt" },
           "软链按目标内容写入（不加 -snl）", "\(listed.map(\.path))")
    expect(folderModel.current?.prefix == "docs/", "写完回到原来那一层", folderModel.current?.prefix ?? "")
    }
}

// MARK: - 引擎：SevenZip.add 的加密参数

/// 加密 ZIP 无密码时拒绝且原包字节不变；带密码写入显式 -mem=AES256；密码错验一次再写；
/// 头加密 7z 添加后仍需密码列目录且新条目可解出（-mhe=on 未被丢掉）；明文头的 7z 不被升级；
/// formatType 给改过名的包；跨目录同名前置拦截。
private func testSevenZipAddEncryption() {
    print("原地添加 · 7zz 加密参数")
    MainActor.assumeIsolated {
        let work = workDir("engine")
        defer { try? fm.removeItem(at: work) }
        let one = work.appendingPathComponent("one.txt")
        let two = work.appendingPathComponent("two.txt")
        let three = work.appendingPathComponent("three.txt")
        try? write("one\n", to: one)
        try? write("two\n", to: two)
        try? write("three\n", to: three)

        // 1. 加密 ZIP：没密码 → 拒绝，原包字节不变，只有一次 l 探测、没有 a
        let enc = work.appendingPathComponent("enc.zip")
        try? SevenZip.create(at: enc, from: [one], format: "zip", password: "pw123", volume: nil)
        let encBefore = bytes(enc)
        SevenZip.clearLaunchLog()
        var rejected = false
        do {
            try SevenZip.add(enc, items: [two])
        } catch let ArchiveError.tool(message) {
            rejected = message.contains("该压缩包包含加密文件，当前未解锁")
            expect(rejected, "加密 ZIP 无密码：拒绝并说明原因", message)
        } catch {
            expect(false, "加密 ZIP 无密码：应抛 tool 错误", "\(error)")
        }
        expect(rejected && bytes(enc) == encBefore, "加密 ZIP 无密码：原包字节不变（没混进明文）")
        expect(!hasAddLaunch(), "加密 ZIP 无密码：没有启动 7zz a", "\(SevenZip.launchLog.map { $0.first ?? "" })")
        expect(SevenZip.launchLog.count == 1 && SevenZip.launchLog[0].first == "l",
               "只起了一次 l 探测", "\(SevenZip.launchLog.map { $0.first ?? "" })")
        var plainRead: Error?
        do {
            _ = try SevenZip.list(enc)
        } catch {
            plainRead = error
        }
        expect(plainRead == nil, "加密 ZIP 列目录本来就不需要密码（所以必须靠探测拦）")

        // 2. 带密码写入：-mem=AES256，新条目加密，原密码可校验，无密码解不出新条目
        SevenZip.clearLaunchLog()
        do {
            try SevenZip.add(enc, items: [two], password: "pw123")
        } catch {
            expect(false, "加密 ZIP 带密码添加", "\(error)")
        }
        let addArgs = lastAddArguments() ?? []
        expect(addArgs.contains("-ppw123") && addArgs.contains("-mem=AES256"),
               "加密 ZIP 添加显式带 -mem=AES256", "\(addArgs)")
        expect(!addArgs.contains("-mhe=on"), "ZIP 不带 7z 的 -mhe=on")
        do {
            let blocks = try sltBlocks(enc, password: "pw123")
            expect(blocks["two.txt"]?["Encrypted"] == "+", "新条目是加密的", "\(blocks["two.txt"] ?? [:])")
            expect(blocks["two.txt"]?["Method"]?.hasPrefix("AES-256") == true, "新条目用 AES-256",
                   "\(blocks["two.txt"]?["Method"] ?? "nil")")
            expect(blocks["one.txt"]?["Encrypted"] == "+", "旧条目仍然加密")
        } catch {
            expect(false, "列出加密 ZIP", "\(error)")
        }
        expect((try? SevenZip.verify(enc, password: "pw123")) != nil, "原密码完整校验通过")
        // 不带密码（-p 空密码，不交互）解不出新条目：没有明文混进去
        let outPlain = work.appendingPathComponent("out-plain", isDirectory: true)
        expect(raw7zz(["x", "-y", "-p", "-o\(outPlain.path)", enc.path, "two.txt"]) != 0,
               "不带密码解压新条目失败")
        expect(bytes(outPlain.appendingPathComponent("two.txt")).isEmpty,
               "不带密码解压没有落盘任何明文（7zz 只留下 0 字节占位）")
        let outKeyed = work.appendingPathComponent("out-keyed", isDirectory: true)
        try? SevenZip.extract(enc, entries: ["two.txt"], to: outKeyed, password: "pw123")
        expect(bytes(outKeyed.appendingPathComponent("two.txt")) == Data("two\n".utf8), "原密码解出新条目")

        // 3. 密码错误：先验一次，拒绝写；原包字节不变（7zz 本身会 exit 0 写出两套密码的畸形包）
        let wrongBefore = bytes(enc)
        var wrongRejected = false
        do {
            try SevenZip.add(enc, items: [three], password: "WRONG")
        } catch ArchiveError.needsPassword {
            wrongRejected = true
        } catch {
            expect(false, "密码错误应报 needsPassword", "\(error)")
        }
        expect(wrongRejected, "密码错误：报 needsPassword")
        expect(bytes(enc) == wrongBefore, "密码错误：原包字节不变（没有写出两套密码的包）",
               "size \(wrongBefore.count) → \(bytes(enc).count)")
        expect(!((try? SevenZip.list(enc))?.contains { $0.path == "three.txt" } ?? false),
               "密码错误：新条目没有进包")

        // 4. 头加密 7z：添加后仍要密码才能列目录；新条目用原密码解出；-mhe=on 在参数里
        let header7z = work.appendingPathComponent("header.7z")
        try? SevenZip.create(at: header7z, from: [one], format: "7z", password: "pw123", volume: nil)
        var headerNeedsPassword = false
        do {
            _ = try SevenZip.list(header7z)
        } catch ArchiveError.needsPassword {
            headerNeedsPassword = true
        } catch {
            expect(false, "添加前：头加密 7z 列目录应报 needsPassword", "\(error)")
        }
        expect(headerNeedsPassword, "添加前：头加密 7z 列目录就要密码")
        SevenZip.clearLaunchLog()
        try? SevenZip.add(header7z, items: [two], password: "pw123")
        let headerArgs = lastAddArguments() ?? []
        expect(headerArgs.contains("-ppw123") && headerArgs.contains("-mhe=on"),
               "头加密 7z 添加显式带 -mhe=on（不降级成明文头）", "\(headerArgs)")
        expect(!headerArgs.contains("-mem=AES256"), "7z 不带 ZIP 的 -mem")
        var stillNeedsPassword = false
        do {
            _ = try SevenZip.list(header7z)
        } catch ArchiveError.needsPassword {
            stillNeedsPassword = true
        } catch {
            expect(false, "添加后：头加密 7z 列目录应报 needsPassword", "\(error)")
        }
        expect(stillNeedsPassword, "添加后：无密码仍列不出目录（头没有被降级成明文）")
        let headerEntries = (try? SevenZip.list(header7z, password: "pw123")) ?? []
        expect(headerEntries.contains { $0.path == "two.txt" }, "原密码列目录看得到新条目",
               "\(headerEntries.map(\.path))")
        let headerOut = work.appendingPathComponent("out-header", isDirectory: true)
        try? SevenZip.extract(header7z, entries: ["two.txt"], to: headerOut, password: "pw123")
        expect(bytes(headerOut.appendingPathComponent("two.txt")) == Data("two\n".utf8), "新条目可解出")
        expect((try? SevenZip.verify(header7z, password: "pw123")) != nil, "头加密 7z 完整校验通过")
        // 密码错误同样在写之前拦下
        let headerBefore = bytes(header7z)
        var headerWrong = false
        do {
            try SevenZip.add(header7z, items: [three], password: "WRONG")
        } catch ArchiveError.needsPassword {
            headerWrong = true
        } catch {
            expect(false, "头加密 7z 密码错误应报 needsPassword", "\(error)")
        }
        expect(headerWrong && bytes(header7z) == headerBefore, "头加密 7z 密码错误：拒绝、原包不变")

        // 5. 明文头 + 加密内容的 7z（-p 不带 -mhe）：带密码添加不把头升级；无密码照旧拒绝
        let plainHeader = work.appendingPathComponent("plain-header.7z")
        expect(raw7zz(["a", "-t7z", "-y", "-ppw123", plainHeader.path, one.path]) == 0, "造出明文头的加密 7z")
        expect(((try? SevenZip.list(plainHeader)) ?? []).contains { $0.path == "one.txt" },
               "添加前：明文头 7z 无密码能列目录")
        SevenZip.clearLaunchLog()
        try? SevenZip.add(plainHeader, items: [two], password: "pw123")
        let plainHeaderArgs = lastAddArguments() ?? []
        expect(!plainHeaderArgs.contains("-mhe=on"), "原本就是明文头的 7z 不加 -mhe=on（不替用户改包的属性）",
               "\(plainHeaderArgs)")
        let plainHeaderListed = (try? SevenZip.list(plainHeader)) ?? []
        expect(plainHeaderListed.contains { $0.path == "two.txt" }, "添加后：无密码仍能列目录（头没被升级）")
        if let blocks = try? sltBlocks(plainHeader) {
            expect(blocks["two.txt"]?["Encrypted"] == "+", "新条目是加密的", "\(blocks["two.txt"] ?? [:])")
        }
        let plainHeaderBefore = bytes(plainHeader)
        var plainHeaderRejected = false
        do {
            try SevenZip.add(plainHeader, items: [three])
        } catch let ArchiveError.tool(message) where message.contains("包含加密文件") {
            plainHeaderRejected = true
        } catch {
            expect(false, "明文头加密 7z 无密码应拒绝", "\(error)")
        }
        expect(plainHeaderRejected && bytes(plainHeader) == plainHeaderBefore,
               "明文头加密 7z 无密码：拒绝、原包不变（否则会混进明文）")

        // 6. 明文 ZIP 带密码添加（CLI --add --pass 的用法）：新条目 AES-256，旧条目不动
        let plain = work.appendingPathComponent("plain.zip")
        try? SevenZip.create(at: plain, from: [one], format: "zip", password: nil, volume: nil)
        try? SevenZip.add(plain, items: [two], password: "pw123")
        let plainBlocks = (try? sltBlocks(plain, password: "pw123")) ?? [:]
        expect(plainBlocks["two.txt"]?["Encrypted"] == "+" && plainBlocks["two.txt"]?["Method"]?.hasPrefix("AES-256") == true,
               "明文 ZIP 里带密码加入的新条目是 AES-256", "\(plainBlocks["two.txt"] ?? [:])")
        expect(plainBlocks["one.txt"]?["Encrypted"] == "-", "旧条目不动")

        // 7. formatType：改过名的包（有后缀但不是 .zip）显式指定类型；不认识的类型拒绝
        let renamed = work.appendingPathComponent("renamed.bin")
        try? fm.copyItem(at: plain, to: renamed)
        SevenZip.clearLaunchLog()
        try? SevenZip.add(renamed, items: [three], password: "pw123", formatType: "zip")
        expect(lastAddArguments()?.contains("-tzip") == true, "formatType 传成 -tzip", "\(lastAddArguments() ?? [])")
        expect(((try? SevenZip.list(renamed, password: "pw123")) ?? []).contains { $0.path == "three.txt" },
               "改名 zip 带类型添加成功（原包被原地更新，没有另建 .zip）",
               "\((try? SevenZip.list(renamed, password: "pw123"))?.map(\.path) ?? [])")
        expect(!fm.fileExists(atPath: work.appendingPathComponent("renamed.zip").path), "没有另建 renamed.zip")
        var badType = false
        do {
            try SevenZip.add(renamed, items: [three], formatType: "rar")
        } catch ArchiveError.unsupported {
            badType = true
        } catch {
            expect(false, "不认识的 formatType 应报 unsupported", "\(error)")
        }
        expect(badType, "formatType 只认 zip / 7z")

        // 7b. 没后缀的已有归档：引擎层也拦（7zz 会另建 .7z 而不是原地更新），不启动 7zz
        let bare = work.appendingPathComponent("bare")
        try? fm.copyItem(at: plain, to: bare)
        SevenZip.clearLaunchLog()
        var bareRejected = false
        do {
            try SevenZip.add(bare, items: [three])
        } catch let ArchiveError.tool(message) where message.contains("没有后缀") {
            bareRejected = true
        } catch {
            expect(false, "没后缀的归档应被引擎层拒绝", "\(error)")
        }
        expect(bareRejected && SevenZip.launchLog.isEmpty, "没后缀：拒绝且不启动 7zz（否则会另建 bare.7z）",
               "\(SevenZip.launchLog.count)")
        expect(!fm.fileExists(atPath: work.appendingPathComponent("bare.7z").path), "没有另建 bare.7z")
        expect(bytes(bare) == bytes(plain), "原包不变")

        // 8. 跨目录同名：引擎层也拦，不启动 7zz
        let other = work.appendingPathComponent("other", isDirectory: true)
        try? fm.createDirectory(at: other, withIntermediateDirectories: true)
        try? write("two\n", to: other.appendingPathComponent("two.txt"))
        SevenZip.clearLaunchLog()
        var duplicateRejected = false
        do {
            try SevenZip.add(plain, items: [two, other.appendingPathComponent("two.txt")])
        } catch let ArchiveError.tool(message) where message.contains("有两个") {
            duplicateRejected = true
        } catch {
            expect(false, "跨目录同名应报 tool 错误", "\(error)")
        }
        expect(duplicateRejected && SevenZip.launchLog.isEmpty, "跨目录同名：拒绝且不启动 7zz",
               "\(SevenZip.launchLog.count)")
    }
}
