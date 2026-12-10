// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  条目列表、分栏、图标网格、暂存条
//  拆自 ContentView.swift，成员全部是 extension，不持有状态。

import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ContentView {
    /// 图标网格量出来的实际宽度，用来算一行几列（下键按行跳）
    var gridColumns: Int {
        guard !model.isCompactMode, model.viewMode == .icons else { return 1 }
        return IconGridLayout.columns(forWidth: gridWidth)
    }

    /// 布局刚换过：新滚动容器这一帧还没建好，它的首次同步只会记基线。
    /// 连发两次（下一拍 + 80ms 后），第二次一定落在新容器建好之后；
    /// 已经可见时 `EntryScroll.minimalDelta` 返回 nil，多发一次不会多滚。
    func requestLayoutReveal() {
        DispatchQueue.main.async { entryRevealTick &+= 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { entryRevealTick &+= 1 }
    }

    var compactWorkspace: some View {
        GeometryReader { proxy in
            contentDropZone {
                entryList
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .overlay(alignment: .trailing) {
                        // 太窄时浮层会把列表压没，此时只保留空格快速查看
                        if proxy.size.width >= Layout.overlayPreviewMinWidth,
                           let entry = model.selectedEntry, entry.kind != .directory {
                            compactPreview
                                .padding(.trailing, Space.l)
                                .padding(.top, Space.l)
                                // 给底部选中操作条让位，否则浮层压住「解压到文件夹…」
                                .padding(.bottom, Metrics.flowBarHeight + Space.m)
                        }
                    }
            }
        }
        .frame(idealWidth: 720, idealHeight: 460)
    }

    /// 内容区投放区：列表 / 图标 / 分栏 / 空目录（简化模式下连浮层预览一起）都算「加入当前压缩包」。
    /// 比外层打开区更深一层，悬停在这里就归它；内部令牌在 delegate 里同步拒绝、不点亮。
    /// 悬停遮罩只盖内容区，不碰工具栏、面包屑、侧栏、详情栏与状态栏；不吃鼠标事件。
    func contentDropZone<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .overlay {
                if let highlight = model.dropHighlight.content {
                    DropOverlayCard(capsule: highlight.capsule)
                }
            }
            .onDrop(of: dropTypes, delegate: ContentDropDelegate(model: model))
    }

    var compactPreview: some View {
        PreviewPane(model: model)
            .frame(width: Metrics.overlayPreviewWidth)
            .frame(maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusCard, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.radiusCard, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
            .transition(.opacity)
    }

    // MARK: 条目区

    var entryList: some View {
        VStack(spacing: 0) {
            // 简化模式固定列表：图标网格和分栏留到工作台里用，不在这里挤
            if model.isCompactMode || model.viewMode == .list {
                listHeader
            }

            if model.displayEntries.isEmpty {
                emptyFolder
            } else if !model.isCompactMode && model.viewMode == .icons {
                iconGrid
            } else if !model.isCompactMode && model.viewMode == .columns && !model.isSearching {
                columnsView
            } else {
                listView
            }

            if !model.selection.isEmpty {
                flowBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onKeyPress(.upArrow) {
            model.moveSelection(by: -1, columns: gridColumns)
            return .handled
        }
        .onKeyPress(.downArrow) {
            model.moveSelection(by: 1, columns: gridColumns)
            return .handled
        }
        .onKeyPress(.return) {
            model.activateSelected()
            return .handled
        }
        .onKeyPress(.space) {
            QuickLookController.shared.toggle(entry: model.selectedEntry, model: model)
            return .handled
        }
        .onKeyPress(.leftArrow) {
            model.goBack()
            return .handled
        }
        .onKeyPress(KeyEquivalent("a"), phases: .down) { press in
            guard press.modifiers.contains(EventModifiers.command) else { return .ignored }
            model.selectAll()
            return .handled
        }
        .onKeyPress(.escape) {
            if !model.searchText.isEmpty {
                model.searchText = ""
                return .handled
            }
            if !model.selection.isEmpty {
                model.selection = []
                return .handled
            }
            return .ignored
        }
        // 三种视图共用同一个「滚到可见」信号：键盘导航与切换布局时才发，
        // 鼠标选中一律不发，单击就不会带着列表跳
        .onChange(of: model.keyboardScrollTick) { _, _ in entryRevealTick &+= 1 }
        // 换视图 / 换工作模式会重建整个滚动容器：新的 follower 首次同步只记基线，
        // 所以要等这一轮布局落地之后再补发信号，否则「选中项被带过去」这一步落空
        .onChange(of: model.layoutTick) { _, _ in requestLayoutReveal() }
        // 内容整批换掉时回到顶部：改关键词、进/出目录、换包
        .onChange(of: model.searchText) { _, _ in entryScrollTopTick &+= 1 }
        .onChange(of: model.current?.id) { _, _ in entryScrollTopTick &+= 1 }
        .onAppear {
            // 搜索框正在输入时不要抢焦点
            if !searchFocused { listFocused = true }
        }
    }

    var listHeader: some View {
        HStack(spacing: Space.m) {
            headerCell("名称", key: .name, leading: 28, alignLeading: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            headerCell("大小", key: .size, leading: 0, alignLeading: false)
                .frame(width: Metrics.sizeColumn)
            headerCell("修改时间", key: .modified, leading: 0, alignLeading: false)
                .frame(width: Metrics.dateColumn)
        }
        .font(TypeScale.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, Space.m * 2)
        .frame(height: 26)
        .background(Color.primary.opacity(0.025))
        .overlay(alignment: .bottom) { Hairline() }
    }

    /// 表头可点：同一列再点一次换方向，目录永远在前
    func headerCell(_ title: String, key: SortKey,
                            leading: CGFloat, alignLeading: Bool) -> some View {
        Button {
            model.toggleSort(key)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if model.sortKey == key {
                    Image(systemName: model.sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
            }
            .padding(.leading, leading)
            .frame(maxWidth: .infinity, alignment: alignLeading ? .leading : .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("按\(title)排序")
    }

    var emptyFolder: some View {
        VStack(spacing: 8) {
            Image(systemName: model.isSearching ? "magnifyingglass" : "folder")
                .font(.system(size: 24, weight: .thin))
                .foregroundStyle(.quaternary)
            Text(model.isSearching ? "没有匹配的文件" : "这个目录是空的")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            if model.isSearching && !model.searchText.isEmpty {
                Button("清除搜索") { model.searchText = "" }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var listView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(model.displayEntries) { entry in
                    EntryRow(
                        entry: entry,
                        model: model,
                        hover: hover,
                        selected: model.selection.contains(entry.id),
                        showPath: model.isSearching
                    )
                    .id(entry.id)
                }
            }
            .padding(.horizontal, Space.m)
            .padding(.vertical, Space.s)
            .background(EntryScrollTopMarker(tick: entryScrollTopTick))
            .overlay { listRevealMarker }
        }
    }

    /// 列表行高固定（搜索时多一行路径），滚动落点直接按索引算
    var listRowHeight: CGFloat {
        model.isSearching ? Metrics.rowHeightWide : Metrics.rowHeight
    }

    var listRevealMarker: some View {
        let entries = model.displayEntries
        return EntryRevealMarker(
            tick: entryRevealTick,
            count: entries.count,
            index: model.firstSelectedIndex,
            metrics: { index, contentHeight in
                // 从底部反推：不用假设顶部内边距，行高是唯一常量
                let height = listRowHeight
                let y = contentHeight - Space.s - CGFloat(entries.count - index) * height
                return (y: y, height: height)
            }
        )
    }

    /// 分栏视图：每列一层目录，点目录在右侧开新列（类似访达的列视图）
    var columnsView: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Array(model.trail.enumerated()), id: \.element.id) { index, frame in
                        columnView(frame: frame, isLast: index == model.trail.count - 1)
                            .frame(width: 224)
                            .id(index)
                        Hairline(vertical: true)
                    }
                }
            }
            // 窗口不宽时新列会落在可视区外，看起来像「点了没反应」，必须跟到最新一列
            .onChange(of: model.trail.count) { _, count in
                guard count > 0 else { return }
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo(count - 1, anchor: .trailing)
                }
            }
            .onAppear {
                guard model.trail.count > 1 else { return }
                proxy.scrollTo(model.trail.count - 1, anchor: .trailing)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    func columnView(frame: ArchiveModel.Frame, isLast: Bool) -> some View {
        let items = model.entries(at: frame.prefix)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(frame.prefix.isEmpty
                     ? (model.current?.archive.deletingPathExtension().lastPathComponent ?? "根目录")
                     : frame.title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                if items.isEmpty {
                    Text("空目录")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(10)
                }

                ForEach(items) { entry in
                    let selected = model.selection.contains(entry.id)
                    ColumnRow(entry: entry, model: model, hover: hover, selected: selected)
                }
            }
            .padding(.bottom, Space.s)
            .overlay {
                // 只有最后一列会承接键盘导航，其余列不用跟
                if isLast {
                    EntryRevealMarker(
                        tick: entryRevealTick,
                        count: items.count,
                        index: model.firstSelectedIndex,
                        metrics: { index, contentHeight in
                            let height = Metrics.columnRowHeight
                            return (y: contentHeight - Space.s - CGFloat(items.count - index) * height,
                                    height: height)
                        }
                    )
                }
            }
        }
    }

    var iconGrid: some View {
        let entries = model.displayEntries
        let columns = IconGridLayout.columns(forWidth: gridWidth)
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: IconGridLayout.tileMin),
                                         spacing: IconGridLayout.spacing)],
                      spacing: IconGridLayout.spacing) {
                ForEach(entries) { entry in
                    IconTile(
                        entry: entry,
                        model: model,
                        hover: hover,
                        selected: model.selection.contains(entry.id)
                    )
                    .id(entry.id)
                }
            }
            .padding(IconGridLayout.padding)
            .background(EntryScrollTopMarker(tick: entryScrollTopTick))
            .background(
                // 只是量宽度：列数决定下键跳几格、滚动落点落在哪一格
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { gridWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in gridWidth = width }
                }
            )
            .overlay {
                EntryRevealMarker(
                    tick: entryRevealTick,
                    count: entries.count,
                    index: model.firstSelectedIndex,
                    metrics: { index, contentHeight in
                        // 网格的格子高度随字号/行数固定，但不想在这里再写死一份：
                        // 由内容总高反推行距，行距减去间距就是格子高度
                        let rows = max(1, Int(ceil(Double(entries.count) / Double(columns))))
                        let padding = IconGridLayout.padding
                        let spacing = IconGridLayout.spacing
                        let pitch = (contentHeight - padding * 2 + spacing) / CGFloat(rows)
                        let row = index / columns
                        return (y: padding + CGFloat(row) * pitch,
                                height: max(1, pitch - spacing))
                    }
                )
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    /// 选中后浮出的快捷操作条。
    /// 三栏收到最窄（818）时按钮会被挤出可视区、只剩「解压…」三个字，
    /// 所以给它一个更短的版式，由 ViewThatFits 按实际宽度挑。
    var flowBar: some View {
        ViewThatFits(in: .horizontal) {
            flowBarRow(compact: false)
            flowBarRow(compact: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Hairline() }
    }

    func flowBarRow(compact: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Palette.brand)
                Text(compact ? "\(model.selection.count) 项" : "已选 \(model.selection.count) 项")
                    .font(TypeScale.label.weight(.medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Palette.brand.opacity(0.10), in: Capsule())

            Spacer(minLength: 8)

            if let entry = model.selectedEntry, model.selection.count == 1, entry.isAppBundle, model.installation?.volume != nil {
                ListedAppActions(model: model, entry: entry).buttonStyle(.bordered).controlSize(.small)
            }
            Button(compact ? "解压…" : "解压到文件夹…") { model.extractSelection() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("解压选中的 \(model.selection.count) 项到文件夹…")
            if let entry = model.selectedEntry,
               SaveAsFlow.allowsSingleFileExport(selectionCount: model.selection.count,
                                                 entry: entry) {
                Button("另存为…") { exportSelected() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button("暂存") { model.addSelectionToStash() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button("删除…") { model.deleteSelection() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.red)
            ToolButton(symbol: "xmark", help: "取消选择（Esc）") { model.selection = [] }
        }
    }

    func exportSelected() {
        // 多选不静默只存第一个：批量走「解压选中项」或暂存区导出
        guard let entry = model.selectedEntry,
              SaveAsFlow.allowsSingleFileExport(selectionCount: model.selection.count,
                                                entry: entry)
        else { return }
        SaveAsFlow.present(entry, model: model)
    }

    // MARK: 暂存区

    var stashBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "tray.full")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text("暂存区")
                    .font(.system(size: 11, weight: .semibold))
                Text("\(model.stash.count) 项")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)

                Spacer()

                Button("打包成 ZIP") { model.compressStash() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("全部导出…") { model.exportStash() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("清空") { model.clearStash() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button {
                    model.isStashVisible = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("收起暂存区")
            }
            .padding(.horizontal, 14)
            .padding(.top, 7)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if model.stash.isEmpty {
                        Text("把文件拖到这里暂存，最后一起导出")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 2)
                    }
                    ForEach(model.stash) { item in
                        HStack(spacing: 5) {
                            KindBadge(kind: FileKind(ext: (item.path as NSString).pathExtension.lowercased()),
                                      side: 14, corner: 3)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(item.name)
                                    .font(.system(size: 10.5))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(item.displaySize)
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(.tertiary)
                            }
                            Button {
                                model.removeFromStash(item)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 7.5, weight: .bold))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.045),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.055), lineWidth: 0.5)
                        )
                        .help(item.path)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
        }
        .background(.bar)
        .overlay(alignment: .top) {
            if stashTargeted {
                Rectangle()
                    .fill(Palette.brand.opacity(0.55))
                    .frame(height: 2)
            }
        }
        // 暂存条只收自己的条目拖拽：按拖拽暂存板上的一次性令牌识别，
        // 不读文件 URL、不兑现文件承诺——所以进暂存永远不解压。
        // 外部文件（访达拖进来的）不匹配这个类型，落到窗口整体的拖入处理上。
        .onDrop(of: EntryDrag.stashDropTypes, isTargeted: $stashTargeted) { providers in
            // 没有令牌的 provider（外部文件）不接：别像上一版那样 return true 把它吞掉。
            // 令牌读取在返回之前同步发起：闭包返回后会话可能已释放，推迟读会静默落空
            EntryDrag.startStashDrop(providers, model: model)
        }
    }

    // MARK: 状态栏

}
