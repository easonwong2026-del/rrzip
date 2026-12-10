// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import Foundation

extension ArchiveModel {
    var installation: ArchiveInstallFlow? { current?.installation }
    var showsDMGInstallCard: Bool { installation?.showsCard == true }
    var canTrashInstallSource: Bool { !isNested || installation?.volume != nil }
    var canBrowseArchive: Bool { hasArchiveContents && !showsDMGInstallCard }
    var hasArchiveContents: Bool {
        guard !isSwitchingVolume, let current else { return false }
        guard let installation = current.installation else { return true }
        switch installation.content {
        case .dmg(let volume, _): return volume.isAvailable
        case .license: return false
        case .zip: return installation.result?.sourceTrashed != true
        }
    }

    var isLoadingDMGEntries: Bool { installation?.isLoadingEntries == true }

    var isSwitchingVolume: Bool { switchRequest != nil && switchingFrame == current?.id }

    func switchVolume(to point: URL) {
        guard !windowClosed, !isTerminating, activeInstallation == nil, openingArchive == nil,
              let frame = current, let flow = frame.installation, let old = flow.volume,
              old.isAvailable, old.mounted.mountPoints.contains(point) else { return }
        switchTask?.cancel()
        let request = UUID()
        switchRequest = request
        switchingFrame = frame.id
        flow.cancelEntriesLoad()
        if point == old.mounted.mountPoint {
            switchRequest = nil
            switchTask = nil
            return
        }
        let next = DMGVolume(old.mounted.mounting(point), lease: old.lease)
        let preference = old.lease.cardPreferences[point]
        let list = listDMGEntries
        let generation = loadGeneration
        switchTask = Task {
            defer { if switchRequest == request { switchRequest = nil; switchTask = nil } }
            do {
                let (plan, card, entries) = try await next.readInBackground { mounted in
                    let plan = AppInstaller.inspectMountedDMG(at: mounted.mountPoint)
                    let card = plan != .plainFiles && preference != false
                    return (plan, card, card ? [] : try await list(mounted.mountPoint))
                }
                guard switchRequest == request, current?.id == frame.id, generation == loadGeneration,
                      !windowClosed, activeInstallation == nil, next.isAvailable,
                      let index = trail.firstIndex(where: { $0.installation === flow }) else { return }
                let replacement = ArchiveInstallFlow(source: frame.archive, content: .dmg(next, plan))
                replacement.showsCard = card
                trail.replaceSubrange(index..., with: [Frame(
                    archive: frame.archive, entries: entries, engine: frame.engine, detection: frame.detection,
                    isNested: frame.isNested, archiveSize: frame.archiveSize, archiveModified: frame.archiveModified,
                    expectedIdentity: frame.expectedIdentity, installation: replacement, entriesLoaded: !card)])
                resetVolumeSelection()
                status = card ? "已就绪" : "\(visibleEntries.count) 个项目"
                if card { replacement.calculateAppSizes(using: dmgDirectorySize) }
            } catch {
                if switchRequest == request, current?.id == frame.id, generation == loadGeneration, !windowClosed {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    func browseDiskImage() {
        guard let frame = current, let flow = frame.installation, flow.volume?.isAvailable == true,
              flow.phase == .ready, activeInstallation !== flow else { return }
        if frame.entriesLoaded {
            flow.showsCard = false
            if let volume = flow.volume { volume.lease.cardPreferences[volume.mounted.mountPoint] = false }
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
                if let volume = flow.volume { volume.lease.cardPreferences[volume.mounted.mountPoint] = false }
                status = "\(visibleEntries.count) 个项目 · \(frame.archive.lastPathComponent)"
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    func returnToInstallCard() {
        guard !isSwitchingVolume, activeInstallation == nil, let installation, installation.canReturnToCard else { return }
        selection = []
        searchText = ""
        installation.showsCard = true
        if let volume = installation.volume { volume.lease.cardPreferences[volume.mounted.mountPoint] = true }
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

    nonisolated static func listedCandidate(_ entry: ArchiveEntry, mounted: MountedDMG) -> AppBundleCandidate? {
        guard entry.isAppBundle, (try? ArchivePathGuard.validateRelative(entry.path)) != nil else { return nil }
        let root = mounted.mountPoint.resolvingSymlinksInPath()
        return AppBundleRecognizer.candidate(at: root.appendingPathComponent(entry.path), within: root)
    }

    struct ListedApplication {
        let frameID: UUID
        let entryID: String
        let candidate: AppBundleCandidate?
        let relation: VersionRelation?

        nonisolated init(frameID: UUID, entry: ArchiveEntry, mounted: MountedDMG) {
            self.frameID = frameID
            entryID = entry.id
            candidate = ArchiveModel.listedCandidate(entry, mounted: mounted)
            relation = candidate.map { AppInstaller.compareVersions(installed: AppInstaller.inspectExistingApp(named: $0.name), candidate: $0) }
        }
    }

    func recognizeSelectedApplication() async {
        guard selection.count == 1, let entry = selectedEntry, entry.isAppBundle, let frame = current,
              let volume = frame.installation?.volume else { listedApplication = nil; return }
        let result = try? await volume.readInBackground {
            ListedApplication(frameID: frame.id, entry: entry, mounted: $0)
        }
        if !Task.isCancelled, current?.id == frame.id, selection == [entry.id] { listedApplication = result }
    }

    func installCurrentApp(trashSource: Bool, options: InstallOptions = .init(),
                           hooks: ArchiveInstallFlow.Hooks = .init(),
                           listedApp: AppBundleCandidate? = nil, frameID: UUID? = nil) {
        guard !windowClosed, !isTerminating, activeInstallation == nil,
              !isSwitchingVolume, let frame = current, let owner = frame.installation,
              owner.phase == .ready else { return }
        let installation: ArchiveInstallFlow
        if let listedApp {
            guard frame.id == frameID, selection.count == 1, let entry = selectedEntry, entry.isAppBundle,
                  let volume = owner.volume, let identity = frame.expectedIdentity,
                  identity == PayloadCache.SourceIdentity.capture(frame.archive),
                  let checked = Self.listedCandidate(entry, mounted: volume.mounted), checked == listedApp else { return }
            installation = ArchiveInstallFlow(source: frame.archive, content: .dmg(volume, .singleApp(checked)))
        } else { installation = owner }
        guard let admission = AppInstaller.Admission(label: frame.archive.lastPathComponent) else { return }
        guard installation.volume?.beginReading() != false else { admission.finish(); return }
        let listedEntryID = listedApp == nil ? nil : selectedEntry?.id
        let password = passwords[frame.archive.path]
        let shouldTrashSource = listedApp == nil && trashSource && canTrashInstallSource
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
                                                     hooks: hooks, reservedRead: installation.volume != nil, keepVolume: listedApp != nil)
            if let result = installation.result, result.sourceTrashed {
                recentArchives.removeAll { $0.path == frame.archive.path }
                saveRecentArchives()
                passwords[frame.archive.path] = nil
                stashStore.forgetPassword(for: frame.archive)
                unlocked.remove(frame.archive.path)
            }
            if !windowClosed, self.installation === owner {
                // 同一帧也可能已开始读取别的归档，或由队列任务接管状态栏。
                if let result = installation.result {
                    if let listedEntryID { owner.listedInstallResults[listedEntryID] = result.applications }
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
