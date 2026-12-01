// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//

//  拖放的两块投放区与悬停遮罩。
//  - 内容区（entryList）：外部文件 = 加入当前压缩包；内部令牌不接管、不高亮
//  - 顶部控制区 / 外围 / 首页：打开新归档或批量（维持现有）
//  判定全在 DropRouter 与 ArchiveModel.dropEntered / performDrop 里，这里只转发事件、渲染胶囊。

import SwiftUI
import UniformTypeIdentifiers

/// 两块投放区都认这两类：访达的文件 URL，与本进程拖出条目的令牌（认它是为了明确拒绝）
let dropTypes: [UTType] = [UTType.fileURL, EntryDrag.tokenType]

private func proposal(_ verdict: DropVerdict) -> DropProposal {
    switch verdict {
    case .copy: return DropProposal(operation: .copy)
    case .forbidden: return DropProposal(operation: .forbidden)
    case .cancel: return DropProposal(operation: .cancel)
    }
}

/// 内容区：外部文件 = 加入当前压缩包（落点 frame.prefix）。
/// 内部条目拖拽（带令牌）一律不接：拖出条目经过列表时不会闪「松手加入」。
struct ContentDropDelegate: DropDelegate {
    let model: ArchiveModel

    private var region: DropRegion { .entryContent(model.dropContentForm) }

    /// 内部令牌：不接管（validateDrop 返回 false，系统按「没放下」收场）
    func validateDrop(info: DropInfo) -> Bool {
        !DropRouter.hasInternalToken(info.itemProviders(for: dropTypes))
    }

    func dropEntered(info: DropInfo) {
        model.dropEntered(region: region, providers: info.itemProviders(for: dropTypes))
    }

    /// 光标每动一下都会调：悬停门禁在 dropEntered 算过一次就不再重算（没点亮时才补算）
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if model.dropHighlight.content == nil {
            model.dropEntered(region: region, providers: info.itemProviders(for: dropTypes))
        }
        return proposal(DropRouter.verdict(contentHighlight: model.dropHighlight.content))
    }

    func performDrop(info: DropInfo) -> Bool {
        model.performDrop(region: region, providers: info.itemProviders(for: dropTypes))
    }

    func dropExited(info: DropInfo) {
        model.dropExited(region: region)
    }
}

/// 顶部控制区 / 外围 / 首页：打开新归档或批量（维持现有）；内部令牌不接管。
struct OpenDropDelegate: DropDelegate {
    let model: ArchiveModel

    private var region: DropRegion { model.current == nil ? .home : .chrome }

    func validateDrop(info: DropInfo) -> Bool {
        !DropRouter.hasInternalToken(info.itemProviders(for: dropTypes))
    }

    func dropEntered(info: DropInfo) {
        model.dropEntered(region: region, providers: info.itemProviders(for: dropTypes))
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        model.dropEntered(region: region, providers: info.itemProviders(for: dropTypes))
        return DropProposal(operation: model.dropHighlight.isOpenTargeted ? .copy : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        model.performDrop(region: region, providers: info.itemProviders(for: dropTypes))
    }

    func dropExited(info: DropInfo) {
        model.dropExited(region: region)
    }
}

/// 拖放悬停遮罩：虚线描边 + 居中材质胶囊。
/// 品牌色 = 可加入 / 可打开；中性色 = 不可加入（写出原因）。不吃鼠标事件。
struct DropOverlayCard: View {
    let capsule: DropCapsule

    private var tint: Color {
        capsule.style == .brand ? Palette.brand : Color.secondary
    }
    private var fillOpacity: Double {
        capsule.style == .brand ? Palette.dropFillOpacity : Palette.dropNeutralFillOpacity
    }
    private var strokeOpacity: Double {
        capsule.style == .brand ? Palette.dropStrokeOpacity : Palette.dropNeutralStrokeOpacity
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Metrics.radiusCard, style: .continuous)
                .fill(tint.opacity(fillOpacity))
            RoundedRectangle(cornerRadius: Metrics.radiusCard, style: .continuous)
                .strokeBorder(tint.opacity(strokeOpacity),
                              style: StrokeStyle(lineWidth: Metrics.dropStrokeWidth, dash: Metrics.dropDash))
            VStack(spacing: Space.xxs) {
                HStack(spacing: Space.s) {
                    Image(systemName: capsule.symbol)
                        .font(TypeScale.body.weight(.semibold))
                    Text(capsule.title)
                        .font(TypeScale.bodySmall.weight(.medium))
                        .lineLimit(1)
                        // 路径过长时保住包名与末级目录
                        .truncationMode(.middle)
                }
                .foregroundStyle(tint)
                if let hint = capsule.hint {
                    Text(hint)
                        .font(TypeScale.micro)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.m)
            .background(.regularMaterial,
                        in: RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous))
            // 胶囊不贴到虚线框上
            .padding(.horizontal, Space.xxxl)
        }
        .padding(Space.m)
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}
