// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  缓存：缩略图键的身份信息、清理后能否重试、清理不动正式文件。
//

import CoreGraphics
import Foundation
import ImageIO
import Observation
import os

/// 造一张真 PNG：随机字节的假图渲染必然失败，验不了「重新生成」
private func makePNG(at url: URL, side: Int = 8) -> Bool {
    let space = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let image = context.makeImage(),
       let destination = CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil
       ) else { return false }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination)
}

/// 缓存键必须带上包的身份：同名包被替换后不能命中旧缩略图
func testThumbnailCacheKeyIdentity() {
    print("缩略图缓存 · 键")
    MainActor.assumeIsolated {
        let store = ThumbnailStore()
        let model = ArchiveModel()
        let url = fixtures.appendingPathComponent("basic.zip")
        let identity = PayloadCache.SourceIdentity.capture(url)
        let other = PayloadCache.SourceIdentity.capture(fixtures.appendingPathComponent("bundle.tgz"))
        expect(identity != nil && other != nil && identity != other, "两份真实归档源身份不同")
        let entry = ArchiveEntry(path: "a.jpg", size: 1, modified: "", mode: "-")
        let frame = ArchiveModel.Frame(archive: url, entries: [entry], engine: .libarchive, expectedIdentity: identity)
        model.trail = [frame]
        let base = store.key(for: entry, model: model, maxPixel: 160)
        expect(base != nil && base == store.key(for: entry, model: model, maxPixel: 160), "同一请求复用缓存键")
        expect(base != store.key(for: entry, model: model, maxPixel: 320), "尺寸档位分开")
        model.trail = [.init(archive: url, entries: [entry], engine: .libarchive, expectedIdentity: other)]
        expect(base != store.key(for: entry, model: model, maxPixel: 160), "同路径替换后使用新的源身份")
        let otherURL = url.deletingLastPathComponent().appendingPathComponent("另一个.zip")
        model.trail = [.init(archive: otherURL, entries: [entry], engine: .libarchive, expectedIdentity: identity)]
        expect(base != store.key(for: entry, model: model, maxPixel: 160), "不同包的同名条目不串图")
        model.trail = [.init(archive: url, entries: [entry], engine: .libarchive)]
        let fallback = store.key(for: entry, model: model, maxPixel: 160)
        expect(fallback != nil && fallback == store.key(for: entry, model: model, maxPixel: 160),
               "读不到身份时同一帧仍有稳定的键")
        model.trail = [.init(archive: url, entries: [entry], engine: .libarchive)]
        expect(fallback != store.key(for: entry, model: model, maxPixel: 160), "未知身份的新帧不命中旧缓存")
    }
}

/// 清理之后，之前失败的缩略图必须允许重新生成
func testThumbnailClearAllowsRetry() {
    print("缩略图缓存 · 清理后重试")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("rrzip-thumb-\(UUID().uuidString)", isDirectory: true)

        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let png = folder.appendingPathComponent("pic.png")
            guard makePNG(at: png) else {
                expect(false, "测试图片没造出来")
                return
            }
            let archive = folder.appendingPathComponent("图.zip")
            try Tar.create(at: archive, from: [png], format: "zip")

            let model = ArchiveModel()
            model.open(url: archive)
            guard waitUntil(15, { model.current != nil }),
                  let entry = model.current?.entries.first(where: { $0.path == "pic.png" }) else {
                expect(false, "测试包没打开")
                return
            }

            let store = ThumbnailStore()
            guard let key = store.key(for: entry, model: model, maxPixel: 160) else {
                return expect(false, "图片生成缓存键")
            }
            var finished = false
            var retried = false
            Task {
                _ = await store.load(key) { nil }
                _ = await store.load(key) { retried = true; return nil }
                finished = true
            }
            expect(waitUntil { finished }, "登记一次实际的渲染失败")
            expect(!retried, "失败记录命中时不再重复解压")

            let versionBefore = store.version
            store.clear()
            expect(store.version > versionBefore, "清理后通知界面刷新")
            guard let newKey = store.key(for: entry, model: model, maxPixel: 160) else {
                return expect(false, "清理后生成新缓存键")
            }
            expect(key != newKey, "清理后的请求有新的缓存版本")

            let clearVersion = store.version
            let invalidated = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = store.version
            } onChange: {
                invalidated.withLock { $0 = true }
            }
            var image: CGImage?
            var done = false
            Task {
                image = await store.loadMedia(for: entry, model: model, request: newKey)
                done = true
            }
            expect(waitUntil(20, { done }), "清理后重新发起渲染")
            expect(image != nil, "之前失败的图片可以重新生成")
            expect(store.version == clearVersion, "单张结果不会广播刷新其他单元格")
            expect(!invalidated.withLock { $0 }, "Observation 不会用一张缩略图刷新其他键")
            expect(store.cached(forKey: newKey) === image, "重建的单元格可以从共享缓存取回渲染结果")
            expect(store.cached(forKey: key) == nil, "结果仅写入本条目当前键")

            // 清空之后再清一次：不能因为缓存空就崩或卡住
            store.clear()
            expect(invalidated.withLock { $0 }, "清理会使观察了版本的缩略图失效")
            expect(store.cached(forKey: newKey) == nil, "清理移除已渲染的位图")
        } catch {
            expect(false, "缩略图清理 抛出异常", "\(error)")
        }

        try? fm.removeItem(at: folder)
        ScratchUsage.shared.reset()
    }
}

/// 手动清理缓存：临时副本减少，原始压缩包与正式产物一个字节都不动
func testClearCachesKeepsRealArchives() {
    print("缓存 · 清理不碰正式文件")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("rrzip-clear-\(UUID().uuidString)", isDirectory: true)

        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            // 原始压缩包：复制样例，避免动到 fixtures
            let original = folder.appendingPathComponent("原始.zip")
            try fm.copyItem(at: fixtures.appendingPathComponent("basic.zip"), to: original)

            let model = ArchiveModel()
            model.open(url: original)
            guard waitUntil(15, { model.current != nil }),
                  let frame = model.current,
                  let entry = frame.entries.first(where: { $0.path == "照片/002.jpg" }) else {
                expect(false, "原始包没打开")
                return
            }

            // 预览一次：在 scratch 里留下一份临时副本
            var payload: URL?
            var done = false
            model.payloadURL(for: entry) { url in
                payload = url
                done = true
            }
            expect(waitUntil(20, { done && payload != nil }), "预览解压完成")
            expect(fm.fileExists(atPath: payload?.path ?? ""), "临时副本已落盘")

            // 正式产物：走真实的写盘路径，不手搓文件
            let output = folder.appendingPathComponent("新生成的.zip")
            try ArchiveModel.writeArchive(at: output, from: [original], format: .zip,
                                          password: "", volume: nil)
            expect(fm.fileExists(atPath: output.path), "新压缩包已生成")

            let before = model.cacheSizeOnDisk()
            expect(before > 0, "清理前有临时缓存", "实际 \(before)")
            // 预览解压的登记在回调之后才撤，等它归零再清，否则会被判成「忙」
            expect(waitUntil(5, { !ScratchUsage.shared.isWorking }), "预览写入已收尾")

            let report = model.clearCaches()
            expect(!report.blocked, "没有任务时允许清理")
            expect(report.freedBytes > 0, "确实释放了空间", "实际 \(report.freedBytes)")
            expect(model.cacheSizeOnDisk() < before, "磁盘缓存实际减少")

            expect(fm.fileExists(atPath: original.path), "原始压缩包还在")
            expect(fm.fileExists(atPath: output.path), "正式生成的压缩包还在")
            expect((try? Tar.list(output).count) == 1, "生成的包内容完整")
            expect(!fm.fileExists(atPath: payload?.path ?? "x"), "临时副本已清掉")
        } catch {
            expect(false, "清理缓存 抛出异常", "\(error)")
        }

        try? fm.removeItem(at: folder)
        ScratchUsage.shared.reset()
    }
}

/// 有任务在跑时手动清理必须整体拒绝——排队中的也算「有任务」
func testClearCachesBlockedWhileBusy() {
    print("缓存 · 忙碌时拒绝清理")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let model = ArchiveModel()
        var release: (() -> Void)?
        model.submitJob(title: "正在压缩", detail: "busy.zip") { _ in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                release = { continuation.resume() }
            }
            return .succeeded
        }
        expect(waitUntil(5, { release != nil }), "任务已开始")

        let report = model.clearCaches()
        expect(report.blocked, "任务在跑时清理被拒绝")
        expect(report.freedBytes == 0, "一个字节都没删")
        expect(report.text.contains("任务"), "如实说明原因", report.text)

        release?()
        expect(waitUntil(5, { model.pendingJobCount == 0 }), "任务结束")
        let after = model.clearCaches()
        expect(!after.blocked, "任务结束后可以清理")
    }
}

/// 真实文件流程：打开包 → 预览图片 → 生成新包 → 关窗 → 重启 → 清理缓存。
/// 每一步都断言「两个正式压缩包还在、内容完整」，这是本次最不能破的红线。
func testRealFileFlowAcrossRelaunch() {
    print("文件保留 · 真实流程")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
            .appendingPathComponent("rrzip-flow-\(UUID().uuidString)", isDirectory: true)

        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let original = folder.appendingPathComponent("原始.zip")
            try fm.copyItem(at: fixtures.appendingPathComponent("basic.zip"), to: original)

            // 1. 打开原始 ZIP，预览其中一张图片
            let first = ArchiveModel()
            first.open(url: original)
            guard waitUntil(15, { first.current != nil }),
                  let image = first.current?.entries.first(where: { $0.path == "照片/002.jpg" }) else {
                expect(false, "原始包没打开")
                return
            }
            var preview: URL?
            var previewDone = false
            first.payloadURL(for: image) { url in
                preview = url
                previewDone = true
            }
            expect(waitUntil(20, { previewDone && preview != nil }), "预览临时副本已生成")
            expect(fm.fileExists(atPath: preview?.path ?? ""), "预览文件可读")

            // 2. 生成一个新的 ZIP（正式产物，落在用户目录而不是缓存目录）
            let produced = folder.appendingPathComponent("新生成.zip")
            try ArchiveModel.writeArchive(at: produced, from: [original], format: .zip,
                                          password: "", volume: nil)

            // 3. 关闭窗口只清理该窗口的临时副本，正式文件不动
            first.closeWindow()
            expect(fm.fileExists(atPath: original.path), "关窗后原始 ZIP 还在")
            expect(fm.fileExists(atPath: produced.path), "关窗后新生成 ZIP 还在")

            // 4. 建立新会话，验证已关闭窗口的副本仍已释放
            let second = ArchiveModel()
            _ = second.cacheSizeOnDisk()
            expect(!fm.fileExists(atPath: preview?.path ?? "x"), "关闭窗口后旧会话的预览缓存被清掉")
            expect(fm.fileExists(atPath: original.path), "重启后原始 ZIP 还在")
            expect(fm.fileExists(atPath: produced.path), "重启后新生成 ZIP 还在")

            // 5. 重启后再打开新包，预览可以重新生成
            second.open(url: produced)
            guard waitUntil(15, { second.current != nil }),
                  let inner = second.current?.entries.first(where: { $0.path == "原始.zip" }) else {
                expect(false, "新生成的包打不开")
                return
            }
            var again: URL?
            var againDone = false
            second.payloadURL(for: inner) { url in
                again = url
                againDone = true
            }
            expect(waitUntil(20, { againDone && again != nil }), "重启后预览可以重新生成")
            if let again {
                let innerCount = (try? Tar.list(again))?.count
                let originalCount = (try? Tar.list(original))?.count
                expect(innerCount != nil && innerCount == originalCount,
                       "重新解出来的副本与原始包条目一致",
                       "临时 \(innerCount.map(String.init) ?? "—") / 原始 \(originalCount.map(String.init) ?? "—")")
            }
            expect(waitUntil(5, { !ScratchUsage.shared.isWorking }), "预览写入已收尾")

            // 6. 手动清理缓存：临时副本没了，两个正式包还在
            let report = second.clearCaches()
            expect(!report.blocked, "没有任务时可以清理")
            expect(!fm.fileExists(atPath: again?.path ?? "x"), "清理后临时副本被删")
            expect(fm.fileExists(atPath: original.path), "清理后原始 ZIP 还在")
            expect(fm.fileExists(atPath: produced.path), "清理后新生成 ZIP 还在")
            expect((try? Tar.list(produced))?.count == 1, "新生成 ZIP 内容完整")
        } catch {
            expect(false, "真实文件流程 抛出异常", "\(error)")
        }

        try? fm.removeItem(at: folder)
        ScratchUsage.shared.reset()
    }
}

/// 进子目录后仍要带着归档身份：否则缩略图缓存键会退回「只有路径」，换包就串图
func testSubdirectoryFramesKeepArchiveIdentity() {
    print("缩略图缓存 · 子目录帧")
    MainActor.assumeIsolated {
        ScratchUsage.shared.reset()
        let model = ArchiveModel()
        model.open(url: fixtures.appendingPathComponent("basic.zip"))
        guard waitUntil(15, { model.current != nil }), let root = model.current else {
            expect(false, "样例包没打开")
            return
        }
        expect(root.archiveSize != nil, "根帧记下了归档大小")
        expect(root.archiveModified != nil, "根帧记下了归档修改时间")

        model.jump(to: "照片/")
        expect(model.current?.prefix == "照片/", "已跳到子目录")
        expect(model.current?.archiveSize == root.archiveSize,
               "跳目录后仍带着归档大小（缓存键的一部分）")
        expect(model.current?.archiveModified == root.archiveModified,
               "跳目录后仍带着归档修改时间")

        // 点进目录（pushFolder 走的是另一条构造路径）
        if let city = model.visibleEntries.first(where: { $0.name == "城市" }) {
            model.activate(city)
            expect(model.current?.prefix == "照片/城市/", "已进入下一层")
            expect(model.current?.archiveSize == root.archiveSize, "逐层进入也保留归档大小")
            expect(model.current?.archiveModified == root.archiveModified, "逐层进入也保留修改时间")
        }
    }
}

func runCacheTests() {
    testThumbnailCacheKeyIdentity()
    testThumbnailClearAllowsRetry()
    testClearCachesKeepsRealArchives()
    testClearCachesBlockedWhileBusy()
    testRealFileFlowAcrossRelaunch()
    testSubdirectoryFramesKeepArchiveIdentity()
    testScratchUsagePrefixRefCountEdgeCases()
}

private func testScratchUsagePrefixRefCountEdgeCases() {
    print("临时占用 · 祖先前缀引用计数边界")
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("rrzip-usage-\(UUID().uuidString)", isDirectory: true)
    let foo = root.appendingPathComponent("foo", isDirectory: true)
    let foobar = root.appendingPathComponent("foobar", isDirectory: true)
    defer {
        ScratchUsage.shared.reset()
        try? fm.removeItem(at: root)
    }
    do {
        try fm.createDirectory(at: foo.appendingPathComponent("sub", isDirectory: true),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: foobar, withIntermediateDirectories: true)
        let f1 = foo.appendingPathComponent("sub/a.bin").path
        let f2 = foo.appendingPathComponent("sub/b.bin").path
        let sibling = foobar.appendingPathComponent("c.bin").path

        let usage = ScratchUsage.shared
        usage.reset()
        // 兄弟前缀隔离：hold foobar/c.bin 不能把 foo 判为已占用
        usage.hold(sibling)
        expect(!usage.isHeld(foo.path), "兄弟前缀 foobar 不影响 foo 的占用判定")
        expect(usage.isHeld(foobar.path), "foobar 自身被占用")
        usage.release(sibling)

        // 重入 hold + 并存 active：全部归零后退休目录才删除
        usage.hold(f1)
        usage.hold(f1)
        usage.beginWork(on: f2)
        usage.retire(foo)
        expect(fm.fileExists(atPath: foo.path), "仍被 hold+active 占用时退休目录保留")
        usage.release(f1)
        expect(fm.fileExists(atPath: foo.path), "重入 hold 只释放一次时目录保留")
        usage.release(f1)
        expect(fm.fileExists(atPath: foo.path), "hold 清零但 active 仍在时目录保留")
        usage.endWork(on: f2)
        expect(!fm.fileExists(atPath: foo.path), "hold 与 active 全部清零后退休目录自动删除")
    } catch {
        expect(false, "ScratchUsage 边界测试", "\(error)")
    }
}
