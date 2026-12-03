// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Foundation

extension ArchiveModel {
    var installation: ArchiveInstallFlow? { current?.installation }
    var showsDMGInstallCard: Bool { installation?.showsCard == true }
    var canTrashInstallSource: Bool { !isNested || installation?.volume != nil }
    var canBrowseArchive: Bool { hasArchiveContents && !showsDMGInstallCard }
    var hasArchiveContents: Bool {
        guard let current else { return false }
        guard let installation = current.installation else { return true }
        switch installation.content {
        case .dmg(let volume, _): return volume.isAvailable
        case .license: return false
        case .zip: return installation.result?.sourceTrashed != true
        }
    }

    var isLoadingDMGEntries: Bool { installation?.isLoadingEntries == true }

    func browseDiskImage() {
        guard let frame = current, let flow = frame.installation, flow.volume?.isAvailable == true,
              flow.phase == .ready, activeInstallation !== flow else { return }
        if frame.entriesLoaded {
            flow.showsCard = false
            status = "\(visibleEntries.count) 个项目 · \(frame.archive.lastPathComponent)"
            return
        }

        let generation = loadGeneration
        flow.loadEntries(using: listDMGEntries) { [weak self] result in
            guard let self, generation == loadGeneration, current?.id == frame.id, flow.volume?.isAvailable == true,
                  flow.phase == .ready, activeInstallation !== flow else { return }
            switch result {
            case .success(let entries):
                // ArchiveIndex 按帧 ID 缓存。新帧沿用原安装流程，挂载卷仍由它持有。
                trail[trail.count - 1] = Frame(
                    archive: frame.archive, entries: entries, engine: frame.engine,
                    detection: frame.detection, isNested: frame.isNested,
                    archiveSize: frame.archiveSize, archiveModified: frame.archiveModified,
                    expectedIdentity: frame.expectedIdentity, installation: flow, prefix: frame.prefix
                )
                flow.showsCard = false
                status = "\(visibleEntries.count) 个项目 · \(frame.archive.lastPathComponent)"
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    func returnToInstallCard() {
        guard let installation, installation.canReturnToCard else { return }
        selection = []
        searchText = ""
        installation.showsCard = true
        if job == nil { status = "已就绪 · \(installation.source.lastPathComponent)" }
    }

    func dismissZipInstallBanner() {
        guard let installation, activeInstallation !== installation else { return }
        installation.bannerDismissed = true
        if installation.result?.sourceTrashed == true {
            if let index = trail.lastIndex(where: { $0.installation !== installation }) {
                popTo(index)
            } else {
                returnHome()
            }
        }
    }

    func installCurrentApp(trashSource: Bool, options: InstallOptions = .init(),
                           hooks: ArchiveInstallFlow.Hooks = .init()) {
        guard !windowClosed, !isTerminating, activeInstallation == nil,
              let frame = current, let installation = frame.installation,
              installation.phase == .ready else { return }
        guard let admission = AppInstaller.Admission(label: frame.archive.lastPathComponent) else { return }
        let password = passwords[frame.archive.path]
        let shouldTrashSource = trashSource && canTrashInstallSource
        let previousStatus = status
        let installingStatus: String
        switch installation.content {
        case .dmg(_, .singleApp(let app)): installingStatus = "正在安装「\(app.displayName)」…"
        case .zip(let app): installingStatus = "正在安装「\(app.displayName)」…"
        default: installingStatus = "正在安装…"
        }
        activeInstallation = installation
        if job == nil, openingArchive == nil { status = installingStatus }
        Task {
            let message = await installation.install(password: password, expectedIdentity: frame.expectedIdentity,
                                                     options: options, admission: admission, trashSource: shouldTrashSource,
                                                     hooks: hooks)
            if let result = installation.result, result.sourceTrashed {
                recentArchives.removeAll { $0.path == frame.archive.path }
                saveRecentArchives()
                passwords[frame.archive.path] = nil
                stashStore.forgetPassword(for: frame.archive)
                unlocked.remove(frame.archive.path)
            }
            if !windowClosed, self.installation === installation {
                // 同一帧也可能已开始读取别的归档，或由队列任务接管状态栏。
                if let result = installation.result {
                    if status == installingStatus {
                        status = result.sourceTrashed ? "\(result.summary) · 源归档已移至废纸篓" : result.summary
                    }
                    if result.sourceTrashed { selection = []; searchText = "" }
                } else {
                    if status == installingStatus { status = previousStatus }
                    installation.calculateAppSizes(using: dmgDirectorySize)
                }
                if let message { notice = message }
            }
            activeInstallation = nil
            admission.finish()
            notifyWorkDrainedIfNeeded()
            if windowClosed, !hasPendingWindowWork { onClosedJobDrained?() }
        }
    }
}
