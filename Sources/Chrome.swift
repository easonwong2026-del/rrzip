// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  面包屑、状态条、提示条、拖放遮罩
//  拆自 ContentView.swift，成员全部是 extension，不持有状态。

import SwiftUI

extension ContentView {
    // MARK: 一次性提示

    /// 不与 alert 争焦点的轻提示：贴在状态栏上方，3 秒后自动消失。
    /// 只做「告知」，不带按钮——要用户做决定的场景一律走 alert。
    @ViewBuilder
    var noticeBar: some View {
        if let notice = model.notice {
            Text(notice)
                .font(TypeScale.bodySmall)
                .foregroundStyle(.primary)
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.m)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                // 有选中操作条时一起让开，否则「已保存 xxx」正好盖住删除/暂存
                .padding(.bottom, bottomOverlayInset)
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: 拖入提示

    /// 打开区的悬停遮罩：首页铺满全窗（文案「松开即可打开」），已打开归档时只盖住
    /// 顶部工具栏 + 面包屑那一条（「松开以打开新归档」，见 `shell` 里的 topChrome），
    /// 与内容区的「松手加入」一眼分得开。内部令牌经过时 isOpenTargeted 不会点亮。
    @ViewBuilder
    var openDropOverlay: some View {
        if model.dropHighlight.isOpenTargeted {
            DropOverlayCard(capsule: DropRouter.openCapsule(hasArchive: model.current != nil))
        }
    }

    // MARK: 工具栏

    var breadcrumbBar: some View {
        HStack(spacing: 4) {
            if model.trail.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "shippingbox")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Group {
                        if let opening = model.openingArchive, model.isLoading {
                            Text("正在打开 \(opening.lastPathComponent)…")
                        } else {
                            Text("未打开归档")
                        }
                    }
                    .font(TypeScale.bodySmall)
                    .foregroundStyle(.secondary)
                }
                .padding(.leading, 4)
            } else if model.isSearching {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.brand)
                    Text("搜索「\(model.searchText)」")
                        .font(TypeScale.bodySmall.weight(.medium))
                    Text("· \(model.displayEntries.count) 个结果")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 4)
            } else {
                if model.canGoBack {
                    Button {
                        model.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .background(Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("返回上一级")
                    .help("返回上一级（⌘[）")
                    .padding(.trailing, 2)
                }

                ForEach(Array(model.trail.enumerated()), id: \.element.id) { index, frame in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.quaternary)
                            .accessibilityHidden(true)
                    }
                    crumb(index: index, frame: frame)
                }
            }

            if let volume = model.installation?.volume, volume.mounted.mountPoints.count > 1 {
                Menu(volume.id) {
                    ForEach(volume.mounted.partitionOrder, id: \.self) { point in
                        Button(volume.lease.labels[point] ?? point.lastPathComponent) { model.switchVolume(to: point) }
                    }
                }
                .disabled(model.activeInstallation != nil || !volume.isAvailable)
                .help("切换磁盘映像卷")
            }
            Spacer(minLength: 8)

            if let current = model.current {
                Text(current.archive.deletingLastPathComponent().path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(current.archive.path)
            }
        }
        .padding(.horizontal, Metrics.gutter)
        .frame(height: Metrics.breadcrumbHeight)
        .background(.bar.opacity(0.6))
    }

    func crumb(index: Int, frame: ArchiveModel.Frame) -> some View {
        let isLast = index == model.trail.count - 1
        return Button {
            model.popTo(index)
        } label: {
            HStack(spacing: 5) {
                KindBadge(kind: frame.prefix.isEmpty ? .archive : .folder, side: 15, corner: 4)
                Text(frame.title)
                    .font(TypeScale.bodySmall.weight(isLast ? .semibold : .regular))
                    .foregroundStyle(isLast ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(isLast ? Color.primary.opacity(0.055) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(frame.title)
        .accessibilityAddTraits(isLast ? .isSelected : [])
        .help(frame.title)
    }

    // MARK: 目录树

    var statusBar: some View {
        HStack(spacing: 7) {
            if model.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Palette.brand)
            } else {
                Circle()
                    .fill(Palette.brand)
                    .frame(width: 5, height: 5)
            }

            Text(model.status)
                .font(TypeScale.label)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            if let flow = model.activeInstallation, flow !== model.installation {
                ProgressView().controlSize(.small)
                if let message = flow.installProgressMessage { Text(message).font(TypeScale.label) }
                Button("取消安装") { flow.cancelInstall() }.disabled(!flow.canCancelInstall)
            }
            // 结果数在面包屑、已选数在选中操作条，各自只出现一次；
            // 状态栏只留「这个包有多大」这类没有别处可看的信息
            if !model.archiveSizeText.isEmpty {
                statusItem(model.archiveSizeText, mono: true)
            }
        }
        .padding(.horizontal, Metrics.gutter)
        .frame(height: Metrics.statusHeight)
        .background(Palette.chrome)
    }

    func statusItem(_ text: String, mono: Bool = false) -> some View {
        Text(text)
            .font(mono ? TypeScale.data(10.5) : TypeScale.caption)
            .foregroundStyle(.tertiary)
    }
}
