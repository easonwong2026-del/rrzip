// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

import AppKit
import SwiftUI

// MARK: - 滚到可见

/// 把选中项按**最小位移**滚进视口；已经完整可见就一步都不动。
///
/// 不用 `ScrollViewReader.scrollTo(anchor: .center)`：那个 API 只要选中项变了
/// 就滚，而且一定把目标摆到视口正中——鼠标单击一行整页就跳，⌘A 更是按
/// `Set.first`（无序）随手挑一条居中。这里换成 AppKit 的滚动语义：
/// 只补「超出视口的那点差值」。
///
/// 落点由调用方按索引算好（行高固定，不需要该行真的被渲染出来）：
/// LazyVStack 里视口外的那一行根本不存在，靠「行视图 onAppear」是滚不到它的。
struct EntryScrollFollower: NSViewRepresentable {
    let tick: Int
    /// 只有「当前这一项」才该被滚出来；没选中的标记不动滚动位置
    let active: Bool

    func makeNSView(context: Context) -> FollowerView { FollowerView() }

    func updateNSView(_ view: FollowerView, context: Context) {
        view.sync(tick: tick, active: active)
    }

    final class FollowerView: NSView {
        private var gate = EntryRevealGate()

        /// 纯定位标记，不吃鼠标事件（拖拽、右键、单击都要落到行上）
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override var isFlipped: Bool { true }

        func sync(tick: Int, active: Bool) {
            guard gate.shouldReveal(tick: tick, active: active) else { return }
            attemptReveal(0)
        }

        /// 视图刚换过来的前几帧，标记还没有窗口/尺寸（ScrollView 还在建），
        /// 这时算出来的矩形不可信。等一帧再试，最多重试 8 次（≈0.2s）就放弃。
        private func attemptReveal(_ attempt: Int) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.reveal() { return }              // 布局就绪（滚不滚另说）
                guard attempt < 8 else { return }        // 还没就绪：下一拍再试
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    self?.attemptReveal(attempt + 1)
                }
            }
        }

        /// - Returns: true 表示布局已就绪（滚不滚另说）；false 表示还没就绪，值得重试
        @discardableResult
        private func reveal() -> Bool {
            guard window != nil, bounds.height > 0.5, let clip = enclosingClipView() else { return false }
            let row = convert(bounds, to: clip)
            guard let delta = EntryScroll.minimalDelta(row: row,
                                                       visible: clip.bounds,
                                                       contentHeight: clip.documentRect.height)
            else { return true }
            #if DEBUG
            // 只有真的滚了才记：排查「单击也跳」这类时序问题靠这行
            DebugLog.reveal("scroll delta=\(delta) row=\(row) visible=\(clip.bounds)")
            #endif
            var target = clip.bounds.origin
            target.y += delta
            clip.scroll(to: target)
            clip.enclosingScrollView?.reflectScrolledClipView(clip)
            return true
        }
    }
}

/// 列表内容整批换掉（改关键词、进目录、换包）时回到顶部。
/// 不回到顶部的话，17 条搜索结果会停在上一份内容留下的滚动位置上，
/// 头几条根本看不见，看着像「没搜到」。
struct EntryScrollTopMarker: NSViewRepresentable {
    let tick: Int

    func makeNSView(context: Context) -> TopView { TopView() }

    func updateNSView(_ view: TopView, context: Context) {
        view.sync(tick: tick)
    }

    final class TopView: NSView {
        private var lastTick: Int?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override var isFlipped: Bool { true }

        func sync(tick: Int) {
            defer { lastTick = tick }
            guard let lastTick, lastTick != tick else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let clip = self.enclosingClipView() else { return }
                clip.scroll(to: NSPoint(x: 0, y: 0))
                clip.enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
    }
}

/// 按索引把「选中项应该在的位置」摆成一个隐藏标记，交给 `EntryScrollFollower`。
/// 三种视图共用：各自只需要说清楚「第 index 项在内容里的 y 和高度」，
/// 滚动策略（已可见不动、只走最小位移）只有一份。
struct EntryRevealMarker: View {
    let tick: Int
    let count: Int
    let index: Int?
    /// (第几项, 内容总高) → 该项在内容坐标系里的 y 与高度
    let metrics: (Int, CGFloat) -> (y: CGFloat, height: CGFloat)

    var body: some View {
        GeometryReader { proxy in
            if let index, count > 0 {
                let box = metrics(index, proxy.size.height)
                EntryScrollFollower(tick: tick, active: true)
                    .frame(height: max(1, box.height))
                    .offset(y: box.y)
            }
        }
        .allowsHitTesting(false)
    }
}

extension NSView {
    /// SwiftUI 的 ScrollView 底下就是 NSScrollView；往上找到最近的 clip view
    func enclosingClipView() -> NSClipView? {
        var view = superview
        while let current = view {
            if let clip = current as? NSClipView { return clip }
            view = current.superview
        }
        return nil
    }
}
