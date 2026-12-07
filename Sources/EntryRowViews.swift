// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

import AppKit
import SwiftUI

/// 鼠标点中一行之后，把键盘交还列表。
/// 焦点还停在搜索框里时，方向键在挪光标、Return 在提交输入、空格在打字，
/// 看起来像「点了行但键盘不听话」。只在这一步切，边输入边跳结果时不动焦点。
@MainActor
func takeKeyboardFocus(_ model: ArchiveModel) {
    NotificationCenter.default.post(name: .rrzipFocusList, object: model)
}

// MARK: - 列表行

struct EntryRow: View {
    let entry: ArchiveEntry
    var model: ArchiveModel
    var hover: HoverCoordinator
    let selected: Bool
    let showPath: Bool

    @State var hovering = false

    var rowHeight: CGFloat {
        showPath ? Metrics.rowHeightWide : Metrics.rowHeight
    }

    var body: some View {
        HStack(spacing: Space.m) {
            EntryThumbnail(entry: entry, model: model, side: 20, corner: 4)
                .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(TypeScale.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if showPath {
                    Text(entry.path)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if entry.isArchive && !entry.isDirectory && !entry.isSymlink {
                // 只是一条提示：以前用「嵌套」胶囊，34pt 全是从文件名那里借的
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(FileKind.archive.tint.opacity(0.85))
                    .help("嵌套压缩包，双击展开")
            }

            Spacer(minLength: Space.m)

            // 目录和符号链接都没有可比的逻辑大小，显示破折号比 13 B 更诚实。
            Text(entry.isDirectory || entry.isSymlink ? "—" : entry.displaySize)
                .font(TypeScale.data())
                .foregroundStyle(.secondary)
                .frame(width: Metrics.sizeColumn, alignment: .trailing)

            Text(entry.modified)
                .font(TypeScale.data())
                .foregroundStyle(.tertiary)
                .frame(width: Metrics.dateColumn, alignment: .trailing)
        }
        .padding(.horizontal, Space.m)
        .frame(height: rowHeight)
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusRow, style: .continuous)
                .fill(selected
                      ? Palette.selectionFill
                      : (hovering ? Color.primary.opacity(Palette.entryHoverOpacity) : .clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusRow, style: .continuous)
                .strokeBorder(selected ? Palette.selectionStroke : .clear,
                              lineWidth: Metrics.entrySelectionStrokeWidth)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.activate(entry) }
        .onTapGesture {
            model.select(entry, modifiers: SelectionModifiers.tap())
            takeKeyboardFocus(model)
        }
        // 拖出改成文件承诺（EntryDragSource + 监视器）：SwiftUI 的 .onDrag 给不了承诺语义
        .overlay { EntryDragSource(entry: entry, model: model) }
        .onHover { inside in
            hovering = inside
            if inside { hover.begin(entry, model: model) } else { hover.end() }
        }
        .contextMenu {
            // 右键已选中的条目保留整组选择；右键未选中的条目才切单选（跟访达一致）
            let group = model.selection.contains(entry.id) ? model.selection.count : 1

            Button(entry.isDirectory ? "进入文件夹" : (entry.isArchive ? "进入压缩包" : "打开")) {
                model.prepareContextSelection(entry)
                model.activate(entry)
            }
            Button(group > 1 ? "解压 \(group) 项到…" : "解压到…") {
                model.prepareContextSelection(entry)
                model.extractSelection()
            }
            Button("另存为…") {
                model.prepareContextSelection(entry)
                SaveAsFlow.present(entry, model: model)
            }
            .disabled(entry.isDirectory || group > 1)
            Divider()
            Button("加入暂存区") {
                model.prepareContextSelection(entry)
                model.addSelectionToStash()
            }
            .disabled(entry.isDirectory)
            Button("加入文件…") { model.addFiles() }
                .disabled(model.isNested)
            Button(group > 1 ? "删除这 \(group) 项…" : "从压缩包删除…") {
                model.prepareContextSelection(entry)
                model.deleteSelection()
            }
            .foregroundStyle(.red)
            .disabled(model.isNested)
        }
        .archiveEntryAccessibility(entry, selected: selected)
        .accessibilityAction { model.activate(entry) }
        .accessibilityAction(named: Text("选中")) {
            model.select(entry)
            takeKeyboardFocus(model)
        }
        .help(entry.helpText)
    }
}

// MARK: - 分栏行

struct ColumnRow: View {
    let entry: ArchiveEntry
    var model: ArchiveModel
    var hover: HoverCoordinator
    let selected: Bool

    @State var hovering = false

    var body: some View {
        // 目录只在单击时跳转（等价访达列视图：在右侧开下一列）。
        // 不能再挂双击 activate——单击已经 jump 过一次，双击会再 push 一层，
        // 面包屑出现「照片 › 照片」，看起来就像套了一层。
        if entry.isDirectory {
            row
                .onTapGesture {
                    model.jump(to: entry.path)
                    takeKeyboardFocus(model)
                }
        } else {
            row
                .onTapGesture(count: 2) { model.activate(entry) }
                .onTapGesture {
                    model.select(entry, modifiers: SelectionModifiers.tap())
                    takeKeyboardFocus(model)
                }
        }
    }

    var row: some View {
        HStack(spacing: Space.s) {
            EntryThumbnail(entry: entry, model: model, side: 16, corner: 3)
                .frame(width: 16, height: 16)
            Text(entry.name)
                .font(TypeScale.bodySmall)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Space.xs)
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.horizontal, Space.s)
        .frame(height: Metrics.columnRowHeight)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(selected
                      ? Palette.selectionFill
                      : (hovering ? Color.primary.opacity(Palette.entryHoverOpacity) : .clear))
        )
        .padding(.horizontal, 5)
        .contentShape(Rectangle())
        // 拖出改成文件承诺（EntryDragSource + 监视器）：SwiftUI 的 .onDrag 给不了承诺语义
        .overlay { EntryDragSource(entry: entry, model: model) }
        .onHover { inside in
            hovering = inside
            if inside { hover.begin(entry, model: model) } else { hover.end() }
        }
        .archiveEntryAccessibility(entry, selected: selected)
        .accessibilityAction {
            if entry.isDirectory { model.jump(to: entry.path) } else { model.activate(entry) }
            takeKeyboardFocus(model)
        }
        .accessibilityAction(named: Text("选中")) {
            model.select(entry)
            takeKeyboardFocus(model)
        }
        .help(entry.helpText)
    }
}

// MARK: - 图标网格

struct IconTile: View {
    let entry: ArchiveEntry
    var model: ArchiveModel
    var hover: HoverCoordinator
    let selected: Bool

    @State var hovering = false

    private var iconSubtitle: String {
        if entry.isSymlink { return "链接" }
        if entry.isAppBundle { return "应用" }
        if entry.isDirectory { return "文件夹" }
        return entry.displaySize
    }

    var body: some View {
        VStack(spacing: 5) {
            EntryThumbnail(entry: entry, model: model, side: 64, corner: 10)
                .frame(width: 64, height: 64)

            Text(entry.name)
                .font(.system(size: 11))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
                .frame(height: 27, alignment: .top)

            Text(iconSubtitle)
                .font(.system(size: 9.5).monospacedDigit())
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 9)
        .padding(.horizontal, Space.xs)
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusIconTile, style: .continuous)
                .fill(selected
                      ? Palette.selectionFill
                      : (hovering ? Color.primary.opacity(Palette.entryHoverOpacity) : .clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusIconTile, style: .continuous)
                .strokeBorder(selected ? Palette.selectionStroke : .clear,
                              lineWidth: Metrics.entrySelectionStrokeWidth)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { model.activate(entry) }
        .onTapGesture {
            model.select(entry, modifiers: SelectionModifiers.tap())
            takeKeyboardFocus(model)
        }
        // 拖出改成文件承诺（EntryDragSource + 监视器）：SwiftUI 的 .onDrag 给不了承诺语义
        .overlay { EntryDragSource(entry: entry, model: model) }
        .onHover { inside in
            hovering = inside
            if inside { hover.begin(entry, model: model) } else { hover.end() }
        }
        .archiveEntryAccessibility(entry, selected: selected)
        .accessibilityAction { model.activate(entry) }
        .accessibilityAction(named: Text("选中")) {
            model.select(entry)
            takeKeyboardFocus(model)
        }
        .help(entry.helpText)
    }
}

/// 行点击时的修饰键。
///
/// 直接读 `NSApp.currentEvent?.modifierFlags` 有两个坑：SwiftUI 的 tap 回调里这个
/// 值可能是上一个残留事件；而且它带着 `.capsLock` / `.function` / `.numericPad`
/// 之类的无关位。只保留选中真正用到的 ⌘ 与 ⇧，其余一律忽略——否则一次误触就能
/// 让「点一行」变成「反选一行」，看起来像选中模式坏了。
enum SelectionModifiers {
    @MainActor
    static func tap() -> NSEvent.ModifierFlags {
        (NSApp.currentEvent?.modifierFlags ?? []).intersection([.command, .shift])
    }
}
