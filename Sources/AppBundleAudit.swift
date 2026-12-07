// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  应用包识别与独立的安全审计。
//
//  识别只回答「这是什么应用」：物理目录、受支持布局、有效可执行文件、
//  容器内直读 plist（no-follow fd + 4 MiB 上限，绝不用 Bundle(url:) 读
//  infoDictionary，避免 CFBundle 的进程级 URL 缓存与隐式跟随软链）。
//
//  审计独立回答「能不能装」：结构级 O(1) 校验在识别后立即运行；全包深度
//  审计在复制/提权之前强制运行，拒绝特殊文件、逃逸/循环软链、大小写或
//  规范化歧义、setuid/setgid 与全局可写文件，枚举失败一律 fail-closed。
//

import Darwin
import Foundation

struct BundleLayoutDescriptor {
    enum Kind: String, Sendable { case standard, wrapped }

    let kind: Kind
    let root: URL
    /// 标准布局是外层 `.app`；WrappedBundle 是内层 `.app`。
    let bundleRoot: URL
    let info: [String: Any]

    var isWrapped: Bool { kind == .wrapped }
}

struct RecognizedAppBundle {
    let candidate: AppBundleCandidate
    let layout: BundleLayoutDescriptor
}

enum AppBundleRecognizer {
    static let maxPlistBytes = 4 * 1024 * 1024
    static let maxWrapperEntries = 256
    static let maxLocalizationEntries = 256

    // MARK: - 识别

    static func recognize(at url: URL, size: Int64? = nil,
                          within trustedRoot: URL? = nil) -> RecognizedAppBundle? {
        let root = url.standardizedFileURL
        guard root.pathExtension.lowercased() == "app",
              isPlainDirectoryWithoutSymlink(root, within: trustedRoot ?? root.deletingLastPathComponent()),
              let layout = bundleLayout(at: root, within: trustedRoot),
              allowsApplicationPackageType(layout.info["CFBundlePackageType"]),
              executableURL(for: layout, within: trustedRoot) != nil else { return nil }
        let name = root.lastPathComponent
        let candidate = AppBundleCandidate(
            id: root.path, name: name,
            displayName: localizedDisplayName(at: root, layout: layout),
            bundleIdentifier: value("CFBundleIdentifier", in: layout.info),
            shortVersion: value("CFBundleShortVersionString", in: layout.info),
            bundleVersion: value("CFBundleVersion", in: layout.info),
            sourceURL: root, size: size)
        return RecognizedAppBundle(candidate: candidate, layout: layout)
    }

    static func candidate(at url: URL, size: Int64? = nil, within trustedRoot: URL? = nil) -> AppBundleCandidate? {
        recognize(at: url, size: size, within: trustedRoot)?.candidate
    }

    static func info(at url: URL, within trustedRoot: URL? = nil) -> [String: Any]? {
        bundleLayout(at: url.standardizedFileURL, within: trustedRoot)?.info
    }

    /// 只接受 macOS 明确当作应用的包类型。第三方打包器会写 `????`，
    /// 而 `BNDL` / `FMWK` / `XPC!` 等是明确不是应用的包，不能放行。
    static func allowsApplicationPackageType(_ value: Any?) -> Bool {
        guard let value else { return true }
        guard let type = value as? String else { return false }
        return type.isEmpty || type == "APPL" || type == "????"
    }

    static func bundleLayout(at root: URL, within trustedRoot: URL?) -> BundleLayoutDescriptor? {
        let root = root.standardizedFileURL
        if let info = readPlist(at: root.appendingPathComponent("Contents/Info.plist"), within: root) {
            return BundleLayoutDescriptor(kind: .standard, root: root, bundleRoot: root, info: info)
        }
        // Apple Silicon 上的 iOS/iPadOS 应用没有 Contents 目录，真正的包在 Wrapper/ 里。
        guard let inner = wrappedBundle(at: root, within: trustedRoot) else { return nil }
        let info = readPlist(at: inner.appendingPathComponent("Contents/Info.plist"), within: root)
            ?? readPlist(at: inner.appendingPathComponent("Info.plist"), within: root)
        guard let info else { return nil }
        return BundleLayoutDescriptor(kind: .wrapped, root: root, bundleRoot: inner, info: info)
    }

    private static func wrappedBundle(at root: URL, within trustedRoot: URL?) -> URL? {
        let outer = root.standardizedFileURL
        let wrappedURL = root.appendingPathComponent("WrappedBundle")
        // lstat 语义：断链也算「存在」。只要存在就必须是合法的内层 `.app`，
        // 指向包外或指向自身时整包拒绝，不能静默回退去扫描 Wrapper/。
        if (try? FileManager.default.attributesOfItem(atPath: wrappedURL.path)) != nil {
            return containedDirectory(wrappedURL, within: outer, appOnly: true)
        }
        guard let wrapper = containedDirectory(root.appendingPathComponent("Wrapper"), within: outer) else {
            return nil
        }
        // 有界枚举：包装目录里塞进海量条目时 fail-closed。
        guard let items = try? FileManager.default.contentsOfDirectory(at: wrapper,
                                                                       includingPropertiesForKeys: [.isDirectoryKey],
                                                                       options: [.skipsHiddenFiles]),
              items.count <= maxWrapperEntries else { return nil }
        var apps: [URL] = []
        for item in items {
            // fail-closed：Wrapper 内任何逃逸出外层包或解析回外层包自身的子项，
            // 都让整个包装失去安装资格，不能跳过它继续挑别的。
            let resolved = item.resolvingSymlinksInPath()
            let resolvedPath = resolved.standardizedFileURL.path
            guard resolvedPath != outer.standardizedFileURL.path,
                  (try? ArchivePathGuard.validateContained(resolved, within: outer)) != nil else { return nil }
            guard item.pathExtension.lowercased() == "app" else { continue }
            guard let app = containedDirectory(item, within: outer, appOnly: true) else { return nil }
            apps.append(app)
        }
        apps.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        // 与外层同名的内层包优先，避免包装里同时带辅助应用时挑错。
        let stem = root.deletingPathExtension().lastPathComponent
        return apps.first { $0.deletingPathExtension().lastPathComponent == stem } ?? apps.first
    }

    /// 解析软链后必须仍在外层 `.app` 内部、不是外层包自身，并确实是目录。
    /// `appOnly` 还要求目标是 `.app` 包。
    static func containedDirectory(_ url: URL, within root: URL, appOnly: Bool = false) -> URL? {
        guard let mapped = containedPath(url, within: root) else { return nil }
        guard (try? mapped.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              !appOnly || mapped.pathExtension.lowercased() == "app" else { return nil }
        return mapped
    }

    /// 校验解析后的目标仍在根内，再返回「根 + 相对路径」。
    /// 不直接把 `resolvingSymlinksInPath()` 的结果交给调用方：那会把 `/var`
    /// 换成 `/private/var`，与调用方的根前缀对不上，后续逐段 lstat 全部落空。
    static func containedPath(_ url: URL, within root: URL) -> URL? {
        let base = root.standardizedFileURL
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalBase = base.resolvingSymlinksInPath()
        guard resolved.path != canonicalBase.path,
              resolved.path.hasPrefix(canonicalBase.path.hasSuffix("/") ? canonicalBase.path : canonicalBase.path + "/")
                || resolved.path == canonicalBase.path else { return nil }
        let relative = resolved.path.dropFirst(canonicalBase.path.count)
        return URL(fileURLWithPath: base.path + relative, isDirectory: true)
    }

    static func executableURL(for layout: BundleLayoutDescriptor, within trustedRoot: URL?) -> URL? {
        let names: [String]
        if let raw = layout.info["CFBundleExecutable"] {
            // 声明了就必须合法。非法值直接拒绝，不能靠名字回退绕过校验。
            guard let declared = raw as? String else { return nil }
            if declared.isEmpty {
                names = fallbackExecutableNames(for: layout)
            } else {
                guard isPathComponent(declared) else { return nil }
                names = [declared]
            }
        } else {
            names = fallbackExecutableNames(for: layout)
        }
        guard !names.isEmpty else { return nil }

        let root = layout.root.standardizedFileURL
        // iOS/iPadOS 包的可执行文件直接位于内层 `.app/<name>`。
        let directories: [URL] = layout.isWrapped
            ? [layout.bundleRoot, layout.bundleRoot.appendingPathComponent("Contents/MacOS", isDirectory: true)]
            : [layout.root.appendingPathComponent("Contents/MacOS", isDirectory: true)]
        for name in names {
            for directory in directories {
                let program = directory.appendingPathComponent(name)
                guard isRegularFileWithoutSymlink(program, within: root),
                      FileManager.default.isExecutableFile(atPath: program.path) else { continue }
                return program
            }
        }
        return nil
    }

    /// 缺少 `CFBundleExecutable` 时按 CoreFoundation 约定回退：包名去掉 `.app`，再试 `CFBundleName`。
    static func fallbackExecutableNames(for layout: BundleLayoutDescriptor) -> [String] {
        var names: [String] = []
        let stem = layout.bundleRoot.deletingPathExtension().lastPathComponent
        if isPathComponent(stem) { names.append(stem) }
        if let bundleName = value("CFBundleName", in: layout.info), isPathComponent(bundleName),
           !names.contains(bundleName) {
            names.append(bundleName)
        }
        return names
    }

    // MARK: - 本地化显示名

    static func localizedDisplayName(at root: URL, info: [String: Any]? = nil,
                                     layout: BundleLayoutDescriptor? = nil,
                                     preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        func displayName(_ info: [String: Any]?) -> String? {
            value("CFBundleDisplayName", in: info) ?? value("CFBundleName", in: info)
        }
        let resolvedRoot = root.standardizedFileURL
        let descriptor = layout ?? bundleLayout(at: resolvedRoot, within: nil)
        let bundleRoot = descriptor?.bundleRoot ?? resolvedRoot
        // 标准包：Contents/Resources；WrappedBundle：内层 Contents/Resources 与内层包根
        //（iOS 应用的 InfoPlist.loctable 与 zh-Hans.lproj 直接平铺在内层 .app 下）。
        let resourceRoots: [URL] = descriptor?.isWrapped == true
            ? [bundleRoot.appendingPathComponent("Contents/Resources", isDirectory: true), bundleRoot]
            : [resolvedRoot.appendingPathComponent("Contents/Resources", isDirectory: true)]
        for resources in resourceRoots {
            guard let folder = containedURL(resources, within: resolvedRoot) else { continue }
            let loctable = readPlist(at: folder.appendingPathComponent("InfoPlist.loctable"), within: resolvedRoot)?
                .compactMapValues { $0 as? [String: Any] } ?? [:]
            let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            guard items.count <= maxLocalizationEntries else { continue }
            var folders: [String: URL] = [:]
            for item in items where item.pathExtension == "lproj" {
                guard let localized = containedURL(item, within: resolvedRoot),
                      (try? localized.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                folders[item.deletingPathExtension().lastPathComponent] = localized
            }
            guard !folders.isEmpty || !loctable.isEmpty else { continue }
            // Foundation picks an arbitrary localization on a miss. Use Base to fall back to Info.plist.
            let available = Set(folders.keys).union(loctable.keys).union(["Base"]).sorted()
            let preferred = Bundle.preferredLocalizations(from: available, forPreferences: preferredLanguages + ["Base"])
            for locale in preferred where locale != "Base" {
                if let name = displayName(loctable[locale]) { return name }
                if let localized = folders[locale],
                   let name = displayName(readPlist(at: localized.appendingPathComponent("InfoPlist.strings"),
                                                    within: resolvedRoot)) {
                    return name
                }
            }
        }
        return displayName(info ?? descriptor?.info) ?? resolvedRoot.deletingPathExtension().lastPathComponent
    }

    // MARK: - 安全读取

    /// no-follow 打开，确认常规文件与长度后再限长读取，避免先分配再检查。
    static func readBoundedRegularFile(_ url: URL, maxBytes: Int) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maxBytes else { return nil }
        let size = Int(info.st_size)
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < size {
                let count = Darwin.read(fd, base.advanced(by: offset), size - offset)
                if count <= 0 { return offset }
                offset += count
            }
            return offset
        }
        return read == size ? data : nil
    }

    static func readPlist(at url: URL, within root: URL, maxBytes: Int = maxPlistBytes) -> [String: Any]? {
        let target = url.standardizedFileURL
        guard isRegularFileWithoutSymlink(target, within: root),
              let data = readBoundedRegularFile(target, maxBytes: maxBytes) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    static func containedURL(_ url: URL, within root: URL) -> URL? {
        containedPath(url, within: root)
    }

    static func isPlainDirectoryWithoutSymlink(_ url: URL, within root: URL) -> Bool {
        guard noSymlinkAncestors(url, within: root) else { return false }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    static func isRegularFileWithoutSymlink(_ url: URL, within root: URL) -> Bool {
        guard noSymlinkAncestors(url, within: root) else { return false }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFREG
    }

    /// 从受信根到目标逐段 lstat，任何一段是软链都拒绝。
    /// 绝不先调用会跟随末端软链的 `resolvingSymlinksInPath()` 再判断。
    static func noSymlinkAncestors(_ url: URL, within root: URL) -> Bool {
        let base = root.standardizedFileURL
        let target = url.standardizedFileURL
        let basePath = base.path
        let targetPath = target.path
        guard targetPath == basePath || targetPath.hasPrefix(basePath.hasSuffix("/") ? basePath : basePath + "/") else {
            return false
        }
        var current = basePath
        let relative = targetPath == basePath ? "" : String(targetPath.dropFirst(basePath.count))
        for component in relative.split(separator: "/", omittingEmptySubsequences: true) {
            current += "/" + component
            var info = stat()
            guard lstat(current, &info) == 0 else { return false }
            if info.st_mode & S_IFMT == S_IFLNK { return false }
        }
        return true
    }

    static func value(_ key: String, in info: [String: Any]?) -> String? {
        guard let value = info?[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    static func isPathComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }
}

enum AppBundleSecurityAuditor {
    /// 结构级校验：识别之后立即运行，成本与包体积无关。
    static func auditStructural(_ bundle: RecognizedAppBundle) throws {
        let layout = bundle.layout
        let root = layout.root
        guard AppBundleRecognizer.isPlainDirectoryWithoutSymlink(root, within: root.deletingLastPathComponent()) else {
            throw InstallError.invalidAppBundle(root.path)
        }
        let bundleRoot = layout.bundleRoot
        guard bundleRoot.standardizedFileURL.path != root.standardizedFileURL.path || !layout.isWrapped,
              (try? ArchivePathGuard.validateContained(bundleRoot.standardizedFileURL, within: root)) != nil,
              (try? bundleRoot.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw ArchiveError.unsafePath(bundleRoot.path)
        }
        let plistCandidates = layout.isWrapped
            ? [bundleRoot.appendingPathComponent("Contents/Info.plist"), bundleRoot.appendingPathComponent("Info.plist")]
            : [root.appendingPathComponent("Contents/Info.plist")]
        guard plistCandidates.contains(where: { AppBundleRecognizer.readPlist(at: $0, within: root) != nil }) else {
            throw InstallError.invalidAppBundle(root.path)
        }
        guard let executable = AppBundleRecognizer.executableURL(for: layout, within: nil),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw InstallError.invalidAppBundle(root.path)
        }
        // WrappedBundle 若存在，必须是包内合法链接。
        let wrapped = root.appendingPathComponent("WrappedBundle")
        if (try? FileManager.default.attributesOfItem(atPath: wrapped.path)) != nil {
            var info = stat()
            guard lstat(wrapped.path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK,
                  let resolved = AppBundleRecognizer.containedDirectory(wrapped, within: root, appOnly: true) else {
                throw ArchiveError.unsafePath(wrapped.path)
            }
            _ = resolved
        }
    }

    /// 全包单遍深度审计：安装复制与提权之前强制运行。
    @discardableResult
    static func auditDeep(at url: URL, jobID: UUID? = nil,
                          within trustedRoot: URL? = nil) throws -> RecognizedAppBundle {
        guard let bundle = AppBundleRecognizer.recognize(at: url, within: trustedRoot) else {
            throw InstallError.invalidAppBundle(url.path)
        }
        try auditStructural(bundle)
        let root = bundle.layout.root
        let rootPath = root.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let prefixLength = prefix.utf8.count

        var readError: Error?
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                         errorHandler: { _, error in
                                                             readError = error
                                                             return false
                                                         }) else {
            throw InstallError.invalidAppBundle(root.path)
        }
        var links: [(path: String, target: String)] = []
        var paths: [String] = []
        var folded: Set<String> = []
        for case let file as URL in files {
            try TaskRegistry.checkCancellation(jobID)
            var info = stat()
            guard lstat(file.path, &info) == 0 else { throw InstallError.invalidAppBundle(file.path) }
            let type = info.st_mode & S_IFMT
            guard type == S_IFREG || type == S_IFDIR || type == S_IFLNK else {
                throw ArchiveError.unsafePath(file.path)
            }
            // setuid/setgid 与全局可写文件在 root 复制后会保留，必须在复制前拒绝。
            guard info.st_mode & (S_ISUID | S_ISGID) == 0 else { throw ArchiveError.unsafePath(file.path) }
            if type == S_IFREG, info.st_mode & S_IWOTH != 0 { throw ArchiveError.unsafePath(file.path) }

            let filePath = file.path
            let relative = filePath.utf8.starts(with: prefix.utf8)
                ? String(decoding: filePath.utf8.dropFirst(prefixLength), as: UTF8.self)
                : file.pathComponents.suffix(files.level).joined(separator: "/")
            paths.append(relative)
            // 大小写 / Unicode 规范化折叠后必须唯一，避免在大小写不敏感卷上互相覆盖。
            let key = relative.precomposedStringWithCanonicalMapping.lowercased()
            guard folded.insert(key).inserted else { throw ArchiveError.unsafePath(relative) }

            if type == S_IFLNK {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: filePath)
                let resolved = file.resolvingSymlinksInPath().standardizedFileURL
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
                try ArchivePathGuard.validateContained(resolved, within: canonicalRoot)
                guard resolved.path != canonicalRoot.path else { throw ArchiveError.unsafePath(relative) }
                links.append((relative, target))
            }
        }
        if let readError { throw readError }
        try ArchivePathGuard.validateSymlinks(links, entryPaths: paths)
        return bundle
    }
}
