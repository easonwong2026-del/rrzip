// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import AppKit
import Carbon
import Darwin
import Foundation

struct AppBundleCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let displayName: String
    let bundleIdentifier: String?
    let shortVersion: String?
    let bundleVersion: String?
    let sourceURL: URL
    let size: Int64?
}

enum DMGContentPlan: Equatable, Sendable {
    case singleApp(AppBundleCandidate)
    case multipleApps([AppBundleCandidate])
    case installerPackages([URL])
    case plainFiles
}

struct ZipAppCandidate: Equatable, Sendable {
    let name: String
    let entryPrefix: String
    let displayName: String
    let estimatedSize: Int64
}

struct ExistingAppInfo: Equatable, Sendable {
    let url: URL
    let bundleIdentifier: String?
    let shortVersion: String?
    let bundleVersion: String?
}

enum VersionRelation: Equatable, Sendable {
    case freshInstall
    case upgrade(from: String, to: String)
    case downgrade(from: String, to: String)
    case reinstall(version: String)
    case replaceExisting
}

struct InstallOptions: Sendable {
    var destinationDirectory: URL = AppInstaller.defaultDestination
    var allowAdminAuthorization = true
    var trashSourceOnSuccess = false
}

enum InstallError: LocalizedError, Equatable {
    case invalidAppBundle(String)
    case incompatibleZipNames
    case appIsRunning(name: String, bundleID: String?)
    case destinationNotWritable(String)
    case authorizationCancelled
    case copyFailed(String)
    case rejectedByTermination

    var errorDescription: String? {
        switch self {
        case .invalidAppBundle(let path): return "无效的应用程序包：\(path)"
        case .incompatibleZipNames: return "暂不支持直接安装使用兼容文件名的 ZIP，请先解压应用"
        case .appIsRunning(let name, _): return "\(name) 正在运行，请先退出该应用"
        case .destinationNotWritable(let path): return "无法写入应用安装位置：\(path)"
        case .authorizationCancelled: return "已取消管理员授权"
        case .copyFailed(let reason): return "安装应用失败：\(reason)"
        case .rejectedByTermination: return "应用正在退出，无法开始安装"
        }
    }
}

enum AppInstaller {
    typealias Authorize = (String, String) throws -> Void

    static let defaultDestination = URL(fileURLWithPath: "/Applications", isDirectory: true)
    private static let installLock = DispatchSemaphore(value: 1)
    private static var fm: FileManager { .default }
    private static let runningAppExitStatus: Int32 = 42
    private enum AuthorizationError: Error { case targetRunning }

    struct Admission: Sendable {
        private let token: UUID

        init?(label: String) {
            guard let token = FormalWriteLedger.shared.begin(.appInstall, label: label) else { return nil }
            self.token = token
        }

        func finish() { FormalWriteLedger.shared.end(token) }
    }

    static func inspectMountedDMG(at mountPoint: URL, entries: [ArchiveEntry]? = nil) -> DMGContentPlan {
        if let plan = contentPlan(at: mountPoint, entries: entries) { return plan }
        // 部分打包器会在卷根再套一层普通目录。只有恰好一个可见子目录时才向下探测一层，
        // 多个同级目录无法判断哪个是安装载荷，继续按普通文件浏览。
        let visible = visibleChildren(at: mountPoint)
        // 已被内容识别拒收的 `.app`/包目录不再当作包裹层向下穿透。
        let directories = visible.filter { isPlainDirectory($0) && !isPackageDirectory($0) }
        if directories.count == 1, let wrapper = directories.first,
           let plan = contentPlan(at: wrapper, entries: nil) {
            return plan
        }
        return .plainFiles
    }

    /// 多分区映像：首卷没有安装内容时依次检查其余卷。
    /// 返回的挂载对象把选中的卷提到首位，浏览、解压与安装卡片因此共用同一个 `mountPoint`。
    static func inspectMountedDMG(in mounted: MountedDMG,
                                  entries: [ArchiveEntry]? = nil) -> (mounted: MountedDMG, plan: DMGContentPlan) {
        let plan = inspectMountedDMG(at: mounted.mountPoint, entries: entries)
        guard plan == .plainFiles else { return (mounted, plan) }
        for point in mounted.mountPoints.dropFirst() {
            let candidate = inspectMountedDMG(at: point, entries: nil)
            if candidate != .plainFiles { return (mounted.mounting(point), candidate) }
        }
        return (mounted, plan)
    }

    private static func contentPlan(at directory: URL, entries: [ArchiveEntry]?) -> DMGContentPlan? {
        let visible = visibleChildren(at: directory)
        let packages = visible.filter { ["pkg", "mpkg"].contains($0.pathExtension.lowercased()) }
        if !packages.isEmpty { return .installerPackages(packages) }

        var sizes: [Substring: Int64] = [:]
        for entry in entries ?? [] where !entry.isDirectory && !entry.isSymlink {
            guard let name = entry.path.split(separator: "/", maxSplits: 1).first else { continue }
            let prior = sizes[name, default: 0]
            sizes[name] = prior + min(max(0, entry.size), Int64.max - prior)
        }
        let apps = visible.compactMap { item -> AppBundleCandidate? in
            guard isPlainDirectory(item) else { return nil }
            return appBundle(at: item, size: sizes[Substring(item.lastPathComponent)])
        }
        let mainApps = apps.filter { app in
            !["uninstall", "helper", "updater"].contains { app.name.localizedCaseInsensitiveContains($0) }
        }
        let candidates = mainApps.isEmpty ? apps : mainApps
        if let first = candidates.first {
            return candidates.count == 1 ? .singleApp(first) : .multipleApps(candidates)
        }
        return nil
    }

    private static func visibleChildren(at directory: URL) -> [URL] {
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func isPlainDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    /// `.app` 或系统认定的 package 目录不能当作单层包裹继续向下探测。
    static func isPackageDirectory(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "app" { return true }
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    static func inspectZipEntries(_ entries: [ArchiveEntry]) -> ZipAppCandidate? {
        var appName: String?
        var hasPlist = false
        var hasExecutable = false
        var size: Int64 = 0
        for entry in entries {
            guard (try? ArchivePathGuard.validateRelative(entry.path)) != nil else { return nil }
            let parts = entry.path.split(separator: "/").drop(while: { $0 == "." })
            guard let first = parts.first else { continue }
            if first == "__MACOSX", parts.count > 1 || entry.isDirectory { continue }
            if parts.count == 1, first == ".DS_Store" || first.hasPrefix("._") { continue }
            guard (String(first) as NSString).pathExtension.lowercased() == "app",
                  appName == nil || appName == String(first),
                  parts.count > 1 || (entry.isDirectory && !entry.isSymlink) else { return nil }
            appName = String(first)
            guard !entry.isDirectory, !entry.isSymlink else { continue }
            let inner = parts.dropFirst()
            if inner.elementsEqual(["Contents", "Info.plist"]) { hasPlist = true }
            if inner.count > 2, inner.prefix(2).elementsEqual(["Contents", "MacOS"]) { hasExecutable = true }
            size += min(max(0, entry.size), Int64.max - size)
        }
        guard let appName, hasPlist, hasExecutable else { return nil }
        return ZipAppCandidate(name: appName, entryPrefix: appName + "/",
                               displayName: (appName as NSString).deletingPathExtension, estimatedSize: size)
    }

    static func inspectExistingApp(named appName: String,
                                   in destinationDirectory: URL = defaultDestination) -> ExistingAppInfo? {
        guard AppBundleRecognizer.isPathComponent(appName) else { return nil }
        let url = destinationDirectory.appendingPathComponent(appName, isDirectory: true)
        guard let attributes = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        let info = attributes[.type] as? FileAttributeType == .typeDirectory ? AppBundleRecognizer.info(at: url) : nil
        return ExistingAppInfo(url: url, bundleIdentifier: AppBundleRecognizer.value("CFBundleIdentifier", in: info),
                               shortVersion: AppBundleRecognizer.value("CFBundleShortVersionString", in: info),
                               bundleVersion: AppBundleRecognizer.value("CFBundleVersion", in: info))
    }

    static func compareVersions(installed: ExistingAppInfo?, candidate: AppBundleCandidate) -> VersionRelation {
        guard let installed else { return .freshInstall }
        let locale = Locale(identifier: "en_US_POSIX")
        var equalShortVersion: String?
        if let from = installed.shortVersion, let to = candidate.shortVersion, !from.isEmpty, !to.isEmpty {
            switch from.compare(to, options: .numeric, locale: locale) {
            case .orderedAscending: return .upgrade(from: from, to: to)
            case .orderedDescending: return .downgrade(from: from, to: to)
            case .orderedSame: equalShortVersion = to
            }
        }
        if let from = installed.bundleVersion, let to = candidate.bundleVersion, !from.isEmpty, !to.isEmpty {
            switch from.compare(to, options: .numeric, locale: locale) {
            case .orderedAscending: return .upgrade(from: from, to: to)
            case .orderedDescending: return .downgrade(from: from, to: to)
            case .orderedSame: return .reinstall(version: equalShortVersion ?? to)
            }
        }
        return equalShortVersion.map { .reinstall(version: $0) } ?? .replaceExisting
    }

    static func runningProcessIDs(bundleIdentifier: String?, destinationURL: URL) -> [pid_t] {
        let destination = destinationURL.resolvingSymlinksInPath().standardizedFileURL.path
        let byIdentifier = bundleIdentifier.map(NSRunningApplication.runningApplications(withBundleIdentifier:)) ?? []
        let byPath = NSWorkspace.shared.runningApplications.filter {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == destination
        }
        return Set((byIdentifier + byPath).filter { !$0.isTerminated }.map(\.processIdentifier)).sorted()
    }

    @discardableResult
    static func installApp(from sourceApp: URL, sourceArchiveForTrash: URL? = nil,
                           options: InstallOptions = .init(), jobID: UUID? = nil,
                           admission: Admission? = nil,
                           beforeTrashingSource: (() -> Void)? = nil,
                           authorize: Authorize = { try runAuthorizedScript($0, prompt: $1) },
                           beforePublish: () throws -> Void = {},
                           onLockWait: ((URL) -> Void)? = nil,
                           checkRunning: (String?, URL) -> [pid_t] = runningProcessIDs) throws -> URL {
        guard let admitted = admission ?? Admission(label: sourceApp.lastPathComponent) else {
            throw InstallError.rejectedByTermination
        }
        defer { if admission == nil { admitted.finish() } }

        let destination = try withInstallLock(jobID: jobID, onWait: { onLockWait?(sourceApp) }) {
            let mountRoot = DMGMountRegistry.shared.readOnlyMountRoot(containing: sourceApp)
            let original = try AppBundleSecurityAuditor.auditDeep(at: sourceApp, jobID: jobID).candidate
            let snapshotRoot = try mountRoot == nil
                ? makePrivateDirectory(in: fm.temporaryDirectory, prefix: "rrzip-install-source-") : nil
            defer { if let snapshotRoot { try? fm.removeItem(at: snapshotRoot) } }
            let app: AppBundleCandidate
            if let snapshotRoot {
                let snapshot = snapshotRoot.appendingPathComponent(original.name, isDirectory: true)
                try ditto(["--", sourceApp.path, snapshot.path], jobID: jobID)
                app = try AppBundleSecurityAuditor.auditDeep(at: snapshot, jobID: jobID).candidate
            } else {
                app = original
            }
            let directory = options.destinationDirectory.resolvingSymlinksInPath().standardizedFileURL
            let target = directory.appendingPathComponent(app.name, isDirectory: true)
            let existing = inspectExistingApp(named: app.name, in: directory)
            let bundleID = existing?.bundleIdentifier ?? app.bundleIdentifier
            let runningError = InstallError.appIsRunning(name: app.displayName, bundleID: bundleID)
            func checkTargetIsIdle() throws {
                guard checkRunning(bundleID, target).isEmpty else { throw runningError }
            }
            try checkTargetIsIdle()
            let targetType = (try? fm.attributesOfItem(atPath: target.path)[.type]) as? FileAttributeType
            guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  targetType != .typeSymbolicLink else {
                throw InstallError.destinationNotWritable(target.path)
            }
            if fm.isWritableFile(atPath: directory.path),
               targetType == nil || fm.isWritableFile(atPath: target.path) {
                try installDirectly(from: app.sourceURL, to: target, jobID: jobID,
                                    beforeCommit: {
                    try checkTargetIsIdle()
                    try TaskRegistry.checkCancellation(jobID)
                    try beforePublish()
                })
            } else {
                guard options.allowAdminAuthorization else { throw InstallError.destinationNotWritable(target.path) }
                try TaskRegistry.checkCancellation(jobID)
                let action = targetType == nil ? "安装" : "更新"
                let prompt = "rrzip 需要管理员权限以\(action)「\(app.displayName)」到应用程序。"
                do {
                    try authorize(authorizationScript(source: app.sourceURL, destination: target), prompt)
                } catch AuthorizationError.targetRunning {
                    throw runningError
                }
            }
            return target
        }
        if options.trashSourceOnSuccess, let sourceArchiveForTrash {
            beforeTrashingSource?()
            // 已安装的应用保持成功，废纸篓失败时源归档仍在原处。
            _ = DMGMountRegistry.shared.withUnmountedSource(sourceArchiveForTrash) {
                try? fm.trashItem(at: sourceArchiveForTrash, resultingItemURL: nil)
            }
        }
        return destination
    }

    private static func withInstallLock<T>(jobID: UUID?, onWait: () -> Void, _ work: () throws -> T) throws -> T {
        try TaskRegistry.checkCancellation(jobID)
        while installLock.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            onWait()
            try TaskRegistry.checkCancellation(jobID)
        }
        defer { installLock.signal() }
        try TaskRegistry.checkCancellation(jobID)
        return try work()
    }

    static func installAppFromZip(archive: URL, candidate: ZipAppCandidate, password: String? = nil,
                                  options: InstallOptions = .init(), jobID: UUID? = nil,
                                  admission: Admission? = nil,
                                  authorize: Authorize = { try runAuthorizedScript($0, prompt: $1) },
                                  beforePublish: () throws -> Void = {},
                                  onLockWait: ((URL) -> Void)? = nil) throws -> URL {
        try TaskRegistry.checkCancellation(jobID)
        let staging = try makePrivateDirectory(in: fm.temporaryDirectory, prefix: "rrzip-zip-install-")
        defer { try? fm.removeItem(at: staging) }

        // 固定归档内容，使预检和解压使用同一个私有副本。
        let source = archive.resolvingSymlinksInPath()
        guard (try? fm.attributesOfItem(atPath: source.path)[.type]) as? FileAttributeType == .typeRegular else {
            throw InstallError.invalidAppBundle(archive.path)
        }
        let snapshot = staging.appendingPathComponent("source.zip")
        if clonefile(source.path, snapshot.path, UInt32(CLONE_NOFOLLOW)) != 0 {
            try fm.copyItem(at: source, to: snapshot)
        }
        guard (try? fm.attributesOfItem(atPath: snapshot.path)[.type]) as? FileAttributeType == .typeRegular else {
            throw InstallError.invalidAppBundle(archive.path)
        }
        let (entries, engine) = try ArchiveService.listWithEngine(snapshot, password: password, jobID: jobID)
        guard engine != .indexedZIP else { throw InstallError.incompatibleZipNames }
        let compressedSize = (try? snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        try ArchiveService.validateExtraction(entries: entries, compressedSize: compressedSize)
        guard let inspected = inspectZipEntries(entries), inspected.name == candidate.name,
              inspected.entryPrefix == candidate.entryPrefix else { throw InstallError.invalidAppBundle(archive.path) }

        let extracted = staging.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extracted, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        if password?.isEmpty != false, archive.pathExtension.lowercased() == "zip" {
            try ditto(["-xk", "--", snapshot.path, extracted.path], jobID: jobID)
        } else {
            try ArchiveService.extract(snapshot, entries: [], to: extracted, password: password, jobID: jobID)
        }
        let app = extracted.appendingPathComponent(inspected.name, isDirectory: true)
        try ArchivePathGuard.validateContained(app.resolvingSymlinksInPath(), within: extracted.resolvingSymlinksInPath())
        guard appBundle(at: app) != nil else { throw InstallError.invalidAppBundle(inspected.name) }
        return try installApp(from: app, sourceArchiveForTrash: archive, options: options, jobID: jobID,
                              admission: admission, authorize: authorize, beforePublish: beforePublish,
                              onLockWait: onLockWait)
    }

    private static func appBundle(at url: URL, size: Int64? = nil) -> AppBundleCandidate? {
        AppBundleRecognizer.candidate(at: url, size: size)
    }

    static func localizedDisplayName(at root: URL, info: [String: Any]? = nil,
                                     preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        AppBundleRecognizer.localizedDisplayName(at: root, info: info, preferredLanguages: preferredLanguages)
    }

    private static func installDirectly(from source: URL, to destination: URL,
                                        jobID: UUID?, beforeCommit: () throws -> Void) throws {
        do {
            let directory = destination.deletingLastPathComponent()
            let lock = directory.appendingPathComponent(".rrzip-install.lock")
            let deadline = DispatchTime.now() + .seconds(30)
            while mkdir(lock.path, 0o700) != 0 {
                guard errno == EEXIST, DispatchTime.now() < deadline else {
                    throw InstallError.copyFailed("无法锁定安装目录，请稍后重试")
                }
                try TaskRegistry.checkCancellation(jobID)
                Thread.sleep(forTimeInterval: 0.05)
            }
            defer { _ = rmdir(lock.path) }
            let staging = try makePrivateDirectory(in: directory,
                                                   prefix: ".rrzip-install-")
            defer { try? fm.removeItem(at: staging) }
            let stagedApp = staging.appendingPathComponent(source.lastPathComponent, isDirectory: true)
            try ditto(["--", source.path, stagedApp.path], jobID: jobID)
            try beforeCommit()
            var current = stat()
            if lstat(destination.path, &current) == 0 {
                guard current.st_mode & S_IFMT != S_IFLNK else { throw InstallError.destinationNotWritable(destination.path) }
                _ = try fm.replaceItemAt(destination, withItemAt: stagedApp, options: .usingNewMetadataOnly)
            } else {
                guard errno == ENOENT else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                guard renamex_np(stagedApp.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
        } catch let error as InstallError {
            throw error
        } catch ArchiveError.cancelled {
            throw ArchiveError.cancelled
        } catch {
            throw InstallError.copyFailed(error.localizedDescription)
        }
    }

    private static func makePrivateDirectory(in directory: URL, prefix: String) throws -> URL {
        let url = directory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private static func ditto(_ arguments: [String], jobID: UUID? = nil) throws {
        let result = try InstallerProcess.run("/usr/bin/ditto", ["--rsrc", "--extattr", "--qtn", "--acl"] + arguments,
                                              jobID: jobID)
        if result.status != 0 { throw InstallError.copyFailed(result.message) }
    }

    static func shellQuote(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw InstallError.copyFailed("无效的安装路径") }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func authorizationScript(source: URL, destination: URL) throws -> String {
        let sourcePath = try shellQuote(source.path)
        let destinationPath = try shellQuote(destination.path)
        let directoryPath = try shellQuote(destination.deletingLastPathComponent().path)
        return """
        set -eu
        unset DITTONORSRC
        umask 077
        src=\(sourcePath)
        dst=\(destinationPath)
        dir=\(directoryPath)
        name=${dst##*/}
        lock="$dir/.rrzip-install.lock"
        tries=0
        while ! /bin/mkdir -- "$lock" 2>/dev/null; do
            tries=$((tries + 1))
            if [ "$tries" -ge 600 ]; then
                echo "无法锁定安装目录，请稍后重试" >&2
                exit 1
            fi
            /bin/sleep 0.05
        done
        work=""
        old=""
        preserve_work=0
        committed=0
        cleanup() {
            if [ -n "$work" ]; then
                if [ "$committed" = 0 ] && { [ -e "$old" ] || [ -L "$old" ]; }; then
                    if [ -e "$dst" ] || [ -L "$dst" ] || ! /bin/mv -fhn -- "$old" "$dir/" || [ -e "$old" ]; then
                        preserve_work=1
                        echo "无法恢复旧版，备份保留在 $old" >&2
                    fi
                fi
                if [ "$preserve_work" = 0 ]; then /bin/rm -rf -- "$work" || true; fi
            fi
            /bin/rmdir -- "$lock" 2>/dev/null || true
        }
        trap cleanup EXIT
        trap 'exit 1' HUP INT TERM
        work=$(/usr/bin/mktemp -d "$dir/.rrzip-install-XXXXXXXX")
        new="$work/$name"
        old="$work/backup/$name"
        /bin/mkdir -- "$work/backup"
        /usr/bin/ditto --rsrc --extattr --qtn --acl -- "$src" "$new"
        [ ! -L "$dst" ]
        if [ -e "$dst" ]; then
            macos="$dst/Contents/MacOS"
            if [ -d "$macos" ]; then
                # 按文件身份匹配已加载的程序代码，避开进程列表对路径的转义。
                if /usr/sbin/lsof -n -P -F f +d "$macos" 2>/dev/null | /usr/bin/grep -q '^ftxt$'; then
                    exit \(runningAppExitStatus)
                fi
                physical=$(cd -P -- "$macos" && /bin/pwd -P)
                # 只比较可执行路径，排除参数里碰巧引用目标应用的进程。
                executables=$(LC_ALL=en_US.UTF-8 /bin/ps -axww -o comm=)
                running=$(printf '%s\\n' "$executables" | RRZIP_MACOS="$macos/" RRZIP_PHYSICAL="$physical/" /usr/bin/awk '
                    index($0, ENVIRON["RRZIP_MACOS"]) == 1 || index($0, ENVIRON["RRZIP_PHYSICAL"]) == 1 {
                        print 1
                        exit
                    }
                ')
                [ -z "$running" ] || exit \(runningAppExitStatus)
            fi
            [ ! -L "$dst" ]
            /bin/mv -fh -- "$dst" "$work/backup/"
        fi
        # BSD mv -n may return success when the destination appeared concurrently.
        /bin/mv -fhn -- "$new" "$dir/"
        [ ! -e "$new" ]
        committed=1
        """
    }

    enum AuthorizedExecutionResult: Equatable {
        case success(String?)
        case failure(number: Int?, message: String?)
    }

    static func executeAppleScript(source: String, arguments: [String]) -> AuthorizedExecutionResult {
        guard let appleScript = NSAppleScript(source: source) else { return .failure(number: nil, message: nil) }
        let parameters = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() {
            parameters.insert(NSAppleEventDescriptor(string: argument), at: index + 1)
        }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(parameters, forKeyword: AEKeyword(keyDirectObject))
        var errorInfo: NSDictionary?
        let reply: NSAppleEventDescriptor? = appleScript.executeAppleEvent(event, error: &errorInfo)
        guard errorInfo == nil, let reply else {
            let info = errorInfo as? [String: Any]
            return .failure(number: info?[NSAppleScript.errorNumber] as? Int,
                            message: AppBundleRecognizer.value(NSAppleScript.errorMessage, in: info)
                                ?? AppBundleRecognizer.value(NSAppleScript.errorBriefMessage, in: info))
        }
        return .success(reply.stringValue)
    }

    static func runAuthorizedScript(
        _ script: String, prompt: String,
        run: (String, [String]) -> AuthorizedExecutionResult = executeAppleScript
    ) throws {
        let result = run("""
        on run argv
            do shell script (item 1 of argv) with prompt (item 2 of argv) with administrator privileges
        end run
        """, [script, prompt])
        guard case let .failure(number, detail) = result else { return }
        if number == Int(runningAppExitStatus) { throw AuthorizationError.targetRunning }
        if number == userCanceledErr { throw InstallError.authorizationCancelled }
        let message = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if message.hasSuffix("(\(runningAppExitStatus))") { throw AuthorizationError.targetRunning }
        if message.contains("(-128)") || message.localizedCaseInsensitiveContains("user canceled")
            || message.localizedCaseInsensitiveContains("user cancelled") {
            throw InstallError.authorizationCancelled
        }
        throw InstallError.copyFailed(message.isEmpty ? "执行管理员授权脚本失败" : message)
    }
}
