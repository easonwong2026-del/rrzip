// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  条目拖拽的源端：行上的透明标记 + 本地事件监视器发起的文件承诺会话。
//
//  SwiftUI 的 `.onDrag` 给不了文件承诺：它只收 NSItemProvider，承诺语义
//  （访达落盘时才回来要文件）只有 `NSFilePromiseProvider` 配合
//  `beginDraggingSession` 才有。所以换成「标记行 + 监视器」：标记视图不参与
//  点击命中（hitTest 返回 nil），行上的单击、双击、悬停、右键菜单照旧由
//  SwiftUI 处理；监视器只在「按下这一行、再拖过阈值」时接管那一个拖拽事件，
//  发起带文件承诺的拖拽会话。
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 行上的拖拽源：透明、不吃事件，只说清「这一行在哪、拖的是谁」。
struct EntryDragSource: NSViewRepresentable {
    let entry: ArchiveEntry
    let model: ArchiveModel

    func makeNSView(context: Context) -> RowMarker {
        let view = RowMarker()
        view.entry = entry
        view.model = model
        EntryDragController.shared.register(view)
        return view
    }

    func updateNSView(_ view: RowMarker, context: Context) {
        view.entry = entry
        view.model = model
    }

    static func dismantleNSView(_ view: RowMarker, coordinator: ()) {
        EntryDragController.shared.unregister(view)
    }

    final class RowMarker: NSView {
        var entry: ArchiveEntry?
        weak var model: ArchiveModel?

        /// 点击、悬停、右键菜单全部穿透给 SwiftUI；拖拽由监视器在更高一层识别
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var isOpaque: Bool { false }
    }
}

/// 发起条目拖拽的唯一入口。
///
/// 本地事件监视器先于窗口拿到鼠标事件：
/// - 按下：记下按在哪个标记行上（行可见区域内才算），事件照常交给 SwiftUI；
/// - 拖动：离按下的点超过阈值，且仍是那一行，就发起文件承诺会话，并吞掉
///   这一个事件（之后的事件由拖拽会话接管，SwiftUI 不会再把它当手势）；
/// - 抬起 / 其他：清掉按下记录。
///
/// 令牌在会话开始时写到拖拽暂存板上（`willBeginAt`），会话结束时作废
/// （`endedAt`，完成、取消、失败都算）。兑现（写文件）可能发生在会话结束
/// **之后**，所以承诺的兑现者由 provider 的 `userInfo` 持有，不随会话结束消失。
@MainActor
final class EntryDragController: NSObject, NSDraggingSource {
    static let shared = EntryDragController()

    /// 拖拽识别阈值（pt）：小于它的移动仍算点击，交给 SwiftUI
    static let dragThreshold: CGFloat = 4

    private let markers = NSHashTable<EntryDragSource.RowMarker>.weakObjects()
    private var monitor: Any?
    private var pressed: (marker: EntryDragSource.RowMarker, location: NSPoint)?
    private var token: String?

    private override init() { super.init() }

    func register(_ marker: EntryDragSource.RowMarker) {
        markers.add(marker)
        installMonitorIfNeeded()
    }

    func unregister(_ marker: EntryDragSource.RowMarker) {
        markers.remove(marker)
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            // 监视器在主线程回调，但 NSEvent 不是 Sendable，不能直接带进 MainActor 闭包
            let boxed = EventBox(event: event)
            let swallow: Bool = MainActor.assumeIsolated { EntryDragController.shared.handle(boxed.event) }
            return swallow ? nil : event
        }
    }

    /// 返回 true 表示这个事件由拖拽会话接管，不再交给窗口
    private func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            pressed = marker(for: event).map { ($0, event.locationInWindow) }
        case .leftMouseDragged:
            guard let (marker, origin) = pressed, marker.window === event.window else { return false }
            let dx = event.locationInWindow.x - origin.x
            let dy = event.locationInWindow.y - origin.y
            guard (dx * dx + dy * dy).squareRoot() >= Self.dragThreshold else { return false }
            pressed = nil
            return beginDrag(from: marker, event: event)
        case .leftMouseUp:
            pressed = nil
            NotificationCenter.default.post(name: .rrzipDragSessionEnded, object: nil)
        default:
            break
        }
        return false
    }

    /// 这个事件落在哪个标记行的可见区域里。行之间不重叠，取面积最小的那一个。
    private func marker(for event: NSEvent) -> EntryDragSource.RowMarker? {
        guard let window = event.window else { return nil }
        var best: (EntryDragSource.RowMarker, area: CGFloat)?
        for marker in markers.allObjects {
            guard marker.window === window, marker.entry != nil, marker.model != nil else { continue }
            // visibleRect 只按祖先裁剪，不含自身边界；两者都要算
            let visible = marker.convert(marker.bounds.intersection(marker.visibleRect), to: nil)
            guard visible.contains(event.locationInWindow) else { continue }
            let area = visible.width * visible.height
            if best == nil || area < best!.area { best = (marker, area) }
        }
        return best?.0
    }

    /// 装配承诺并发起会话。来源身份都取不到时发起不了：这次拖不出去。
    private func beginDrag(from marker: EntryDragSource.RowMarker, event: NSEvent) -> Bool {
        guard let entry = marker.entry, let model = marker.model,
              let drag = EntryDrag.makeDrag(for: entry, model: model) else { return false }
        token = drag.token
        let item = NSDraggingItem(pasteboardWriter: drag.provider)
        item.setDraggingFrame(marker.bounds, contents: dragImage(for: marker, entry: entry))
        let session = marker.beginDraggingSession(with: [item], event: event, source: self)
        session.draggingFormation = .none
        return true
    }

    // MARK: NSDraggingSource

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    /// 会话刚开始：把令牌追加到拖拽暂存板的第一项上，应用内的 drop 侧靠它识别。
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        guard let token else { return }
        EntryDrag.writeToken(token, to: session.draggingPasteboard)
    }

    /// 会话结束（完成、取消、失败）：令牌延后作废。
    ///
    /// 不能同步清：AppKit 在同一次 mouseUp 里先回调 `onDrop`（它只是入队一个
    /// MainActor Task）再回调这里，同步清账会让应用内的 drop 查表时刚好落空。
    /// 留 2 秒给已排队的 drop 读完，仍然由 TTL 与下一次 beginDrag 整表重置兜底。
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        if let token { EntryDrag.endDrag(token, after: 2) }
        token = nil
    }

    // MARK: 拖拽图像

    /// 拖出去的那张图：按行在窗口里的样子截屏，和以前 `.onDrag` 的预览一致。
    private func dragImage(for marker: EntryDragSource.RowMarker, entry: ArchiveEntry) -> NSImage {
        if let content = marker.window?.contentView {
            let rect = marker.convert(marker.bounds, to: content)
            if !rect.isEmpty, let rep = content.bitmapImageRepForCachingDisplay(in: rect) {
                content.cacheDisplay(in: rect, to: rep)
                let image = NSImage(size: rect.size)
                image.addRepresentation(rep)
                return image
            }
        }
        return fallbackImage(for: entry)
    }

    /// 截不到屏时的兜底：文件图标 + 名字。
    private func fallbackImage(for entry: ArchiveEntry) -> NSImage {
        let type: UTType = entry.isDirectory ? .folder : (UTType(filenameExtension: entry.ext) ?? .data)
        let icon = NSWorkspace.shared.icon(for: type)
        let name = entry.name as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)]
        let textSize = name.size(withAttributes: attributes)
        let width = ceil(48 + 6 + textSize.width)
        let image = NSImage(size: NSSize(width: width, height: 52), flipped: false) { rect in
            icon.draw(in: NSRect(x: 0, y: 2, width: 48, height: 48),
                      from: .zero, operation: .sourceOver, fraction: 1)
            name.draw(at: NSPoint(x: 54, y: (rect.height - textSize.height) / 2), withAttributes: attributes)
            return true
        }
        return image
    }
}

/// NSEvent 不是 Sendable，从监视器回调（非隔离）带进主线程要装进盒子。
private struct EventBox: @unchecked Sendable {
    let event: NSEvent
}
