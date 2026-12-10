// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import AppKit
import SwiftUI

struct DMGInstallView: View {
    let model: ArchiveModel
    let flow: ArchiveInstallFlow
    @AppStorage(ArchiveInstallFlow.trashPreference) private var trashSource = false

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: Space.xl) {
                    cardContent
                }
                .padding(Space.xxxl)
                .frame(maxWidth: Metrics.installCardWidth)
                .cardSurface()
                .padding(Space.xxxl)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
    }

    @ViewBuilder private var cardContent: some View {
        switch flow.phase {
        case .finished(let result):
            Image(systemName: "checkmark.circle")
                .font(TypeScale.display)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(result.summary).font(TypeScale.display)
            if result.sourceTrashed { Text("DMG 已移至废纸篓").font(TypeScale.label).foregroundStyle(.secondary) }
            if let notice = result.notice {
                Text(notice).font(TypeScale.label).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            InstalledAppActions(applications: result.applications, prominent: true)
            Button("返回首页") { model.returnHome() }.buttonStyle(.borderless)
        case let .installing(name, completed, total):
            Text("正在安装「\(name)」").font(TypeScale.display).multilineTextAlignment(.center)
            if total > 1 {
                ProgressView(value: Double(completed), total: Double(total))
                    .animation(.easeInOut, value: completed)
                Text("已完成 \(completed) / \(total)").font(TypeScale.label).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            if let message = flow.installProgressMessage {
                Text(message).font(TypeScale.label).foregroundStyle(.secondary)
            }
            Button("取消安装") { flow.cancelInstall() }
                .buttonStyle(.bordered)
                .font(TypeScale.bodySmall)
                .disabled(!flow.canCancelInstall)
        case .ready:
            readyContent
        }
    }

    @ViewBuilder private var readyContent: some View {
        switch flow.content {
        case .license:
            Image(systemName: "doc.text").font(TypeScale.display).accessibilityHidden(true)
            Text("软件许可协议").font(TypeScale.display)
            Text("此磁盘映像包含软件许可协议，需在系统窗口中阅读并同意。")
                .font(TypeScale.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            primaryButton("用系统挂载器打开") { ArchiveInstallFlow.openInDiskImageMounter(flow.source) }
            Button("关闭") { model.returnHome() }.buttonStyle(.borderless)
        case .dmg(_, .singleApp(let app)):
            installFileIcon(app.sourceURL, side: Metrics.installHeroIcon)
            Text(app.displayName).font(TypeScale.display).multilineTextAlignment(.center)
            let relation = versionRelation(app)
            let detail = [versionLabel(app), flow.size(for: app).map(ByteFormatter.string)]
                .compactMap { $0 }.joined(separator: " · ")
            if !detail.isEmpty { Text(detail).font(TypeScale.label).foregroundStyle(.secondary) }
            if let comparison = relation.installDetail {
                Text(comparison).font(TypeScale.bodySmall).foregroundStyle(.secondary)
            }
            installButton(relation.installTitle)
            browseButton
        case .dmg(_, .multipleApps(let apps)):
            Text("选择要安装的应用").font(TypeScale.display)
            ForEach(apps) { app in
                HStack(spacing: Space.m) {
                    installFileIcon(app.sourceURL, side: Metrics.installRowIcon)
                    VStack(alignment: .leading, spacing: Space.xxs) {
                        Text(app.displayName).font(TypeScale.title)
                        Text(rowDetail(app)).font(TypeScale.label).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle(app.displayName, isOn: Binding(
                        get: { flow.selectedApps.contains(app.id) },
                        set: { flow.select(app, $0) }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(flow.isInstalled(app))
                }
            }
            installButton("安装选中的 \(flow.selectedApps.count) 个应用")
            browseButton
        case .dmg(_, .installerPackages(let packages)):
            ForEach(packages, id: \.self) { package in
                HStack(spacing: Space.m) {
                    installFileIcon(package, side: Metrics.installRowIcon)
                    Text(package.lastPathComponent).font(TypeScale.title)
                    Spacer()
                    Button("在访达中显示") { FinderReveal.reveal(package) }
                        .buttonStyle(.borderless)
                    if packages.count == 1 {
                        primaryButton("打开安装程序") { openPackage(package) }
                    } else {
                        Button("打开安装程序") { openPackage(package) }.buttonStyle(.bordered)
                    }
                }
            }
            browseButton
        case .dmg(_, .plainFiles), .zip:
            EmptyView()
        }
    }

    @ViewBuilder private var browseButton: some View {
        if model.isLoadingDMGEntries {
            HStack(spacing: Space.s) {
                ProgressView().controlSize(.small)
                Text("正在读取镜像内容…")
            }
        } else {
            Button("浏览镜像内容") { model.browseDiskImage() }
                .buttonStyle(.borderless)
        }
    }

    private func installButton(_ title: String) -> some View {
        VStack(spacing: Space.m) {
            primaryButton(title) { model.installCurrentApp(trashSource: trashSource) }
                .disabled(flow.selectedApps.isEmpty || model.activeInstallation != nil || model.isTerminating)
            Toggle("安装后将 DMG 移至废纸篓", isOn: $trashSource)
                .toggleStyle(.checkbox)
                .font(TypeScale.bodySmall)
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.borderedProminent)
            .tint(Palette.brand)
            .font(TypeScale.bodySmall.weight(.medium))
    }

    private func openPackage(_ package: URL) {
        guard let volume = flow.volume, volume.isAvailable else { return }
        volume.markExternalInstallerOpened()
        if !NSWorkspace.shared.open(package) { model.notice = "无法打开「\(package.lastPathComponent)」" }
    }

    private func versionRelation(_ app: AppBundleCandidate) -> VersionRelation {
        AppInstaller.compareVersions(installed: AppInstaller.inspectExistingApp(named: app.name), candidate: app)
    }

    private func versionLabel(_ app: AppBundleCandidate) -> String? {
        (app.shortVersion ?? app.bundleVersion).map { "版本 \($0)" }
    }

    private func rowDetail(_ app: AppBundleCandidate) -> String {
        let status = flow.isInstalled(app) ? "已安装" : versionRelation(app).installDetail
        let details = status.map { [$0] } ?? ["未安装", versionLabel(app)].compactMap { $0 }
        return (details + [flow.size(for: app).map(ByteFormatter.string)].compactMap { $0 }).joined(separator: " · ")
    }
}

@MainActor
private func installFileIcon(_ url: URL, side: CGFloat) -> some View {
    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
        .resizable()
        .scaledToFit()
        .frame(width: side, height: side)
        .accessibilityHidden(true)
}

struct InstalledAppActions: View {
    let applications: [URL]
    var prominent = false

    var body: some View {
        HStack(spacing: Space.m) {
            if let application = applications.first, applications.count == 1 {
                if prominent {
                    Button("打开应用") { open(application) }.buttonStyle(.borderedProminent).tint(Palette.brand)
                } else {
                    Button("打开应用") { open(application) }.buttonStyle(.bordered)
                }
            } else if !applications.isEmpty {
                Menu("打开应用") {
                    ForEach(applications, id: \.self) { app in
                        Button(AppInstaller.localizedDisplayName(at: app)) { open(app) }
                    }
                }
                .menuStyle(.button)
                .tint(prominent ? Palette.brand : nil)
            }
            Button("在访达中显示") { FinderReveal.reveal(applications) }
                .buttonStyle(.borderless)
        }
        .font(TypeScale.bodySmall)
        .fixedSize()
    }

    private func open(_ url: URL) {
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }
}

/// SwiftUI 可跨卷复用同路径的行，识别结果必须同时匹配帧和条目。
struct ListedAppActions: View {
    let model: ArchiveModel
    let entry: ArchiveEntry
    var details = false
    var contextMenu = false

    private var recognition: ArchiveModel.ListedApplication? {
        if let cached = model.listedApplication, cached.frameID == model.current?.id,
           cached.entryID == entry.id { return cached }
        guard contextMenu, let frame = model.current, let volume = frame.installation?.volume,
              volume.isAvailable else { return nil }
        return .init(frameID: frame.id, entry: entry, mounted: volume.mounted)
    }

    var body: some View {
        let frame = model.current
        Group {
            if let frame, let item = recognition, item.frameID == frame.id, item.entryID == entry.id {
                if let app = item.candidate, let relation = item.relation {
                    if details {
                        Text(app.displayName).font(TypeScale.title)
                        if let version = app.shortVersion ?? app.bundleVersion { Text(version).font(TypeScale.label) }
                        if let id = app.bundleIdentifier { Text(id).font(TypeScale.label) }
                        if let comparison = relation.installDetail { Text(comparison).font(TypeScale.label) }
                    }
                    if details, let flow = model.activeInstallation,
                       case .dmg(_, .singleApp(let installing)) = flow.content, installing.id == app.id {
                        ProgressView().controlSize(.small)
                        Text(flow.installProgressMessage ?? "正在安装…").font(TypeScale.label)
                        Button("取消安装") { flow.cancelInstall() }.disabled(!flow.canCancelInstall)
                    } else {
                        Button(relation.installTitle) {
                            if contextMenu { model.prepareContextSelection(entry) }
                            model.installCurrentApp(trashSource: false, listedApp: app, frameID: item.frameID)
                        }
                        .disabled(model.activeInstallation != nil || model.isTerminating || model.isSwitchingVolume)
                    }
                    if details, let installed = frame.installation?.listedInstallResults[entry.id] {
                        InstalledAppActions(applications: installed, prominent: false)
                    }
                } else if details {
                    Text("无效的应用程序包").font(TypeScale.label)
                }
            }
        }
    }
}
