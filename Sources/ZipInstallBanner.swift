// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import SwiftUI

struct ZipInstallBanner: View {
    let model: ArchiveModel
    let flow: ArchiveInstallFlow
    let candidate: ZipAppCandidate
    @AppStorage(ArchiveInstallFlow.trashPreference) private var trashSource = false

    var body: some View {
        HStack(spacing: Space.m) {
            Image(systemName: "app.dashed")
                .font(TypeScale.display)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            description
            Spacer()
            actions
            ToolButton(symbol: "xmark", help: "关闭安装横幅", inactive: model.activeInstallation === flow) {
                model.dismissZipInstallBanner()
            }
        }
        .padding(.horizontal, Space.l)
        .padding(.vertical, Space.s)
        .background(Palette.chrome, in: RoundedRectangle(cornerRadius: Metrics.radiusRow))
        .padding(.horizontal, Metrics.gutter)
        .padding(.vertical, Space.s)
    }

    private var description: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            Text(flow.result?.summary ?? candidate.displayName).font(TypeScale.title).lineLimit(1)
            Text(detail).font(TypeScale.label).foregroundStyle(.secondary)
        }
    }

    private var detail: String {
        if let result = flow.result {
            if result.sourceTrashed { return "ZIP 已移至废纸篓" }
            return result.notice ?? "已安装到应用程序"
        }
        let installed = AppInstaller.inspectExistingApp(named: candidate.name) != nil
        return "约 \(ByteFormatter.string(candidate.estimatedSize)) · \(installed ? "已存在" : "未安装")"
    }

    @ViewBuilder private var actions: some View {
        switch flow.phase {
        case .ready:
            if model.canTrashInstallSource {
                Toggle("安装后将归档移至废纸篓", isOn: $trashSource)
                    .toggleStyle(.checkbox).font(TypeScale.label).fixedSize()
            }
            Button("安装到应用程序") { model.installCurrentApp(trashSource: trashSource) }
                .buttonStyle(.bordered)
                .font(TypeScale.bodySmall.weight(.medium))
                .disabled(model.activeInstallation != nil || model.isTerminating)
        case .installing:
            ProgressView(flow.installProgressMessage ?? "正在安装…").controlSize(.small).font(TypeScale.bodySmall)
            Button("取消安装") { flow.cancelInstall() }
                .buttonStyle(.bordered)
                .font(TypeScale.bodySmall)
                .fixedSize()
                .disabled(!flow.canCancelInstall)
        case .finished(let result):
            InstalledAppActions(applications: result.applications)
        }
    }
}
