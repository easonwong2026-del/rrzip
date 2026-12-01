// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors

import AppKit
import os

/// 「在访达中显示」的唯一出口。
@MainActor
enum FinderReveal {
    enum ReuseOutcome: Equatable, Sendable {
        case reused, notFound, permissionDenied, failed
    }

    /// 值为 `1` / `true` / `yes`（大小写与首尾空白不敏感）时跳过唤起。
    static let suppressionKey = "RRZIP_SUPPRESS_REVEAL"

    private static let queue = DispatchQueue(label: "com.rrzip.finder-reveal", qos: .userInitiated)
    nonisolated private static let automationDenied = OSAllocatedUnfairLock(initialState: false)

    static var isFinderRunning: @Sendable () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").isEmpty
    }
    static var reuseExistingWindow: @Sendable (_ parent: URL, _ items: [URL]) -> ReuseOutcome = { parent, items in
        runReuseScript(parent: parent, items: items)
    }
    static var fallbackActivate: @MainActor ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }

    static var activate: ([URL]) -> Void = { urls in
        let isFinderRunning = isFinderRunning
        let reuseExistingWindow = reuseExistingWindow
        queue.async {
            if !automationDenied.withLock({ $0 }),
               let parent = commonParentDirectory(of: urls), isFinderRunning() {
                switch reuseExistingWindow(parent, urls) {
                case .reused: return
                case .permissionDenied: automationDenied.withLock { $0 = true }
                case .notFound, .failed: break
                }
            }

            // 等回退动作返回后再处理下一次请求，让后续请求能看到这次打开的窗口。
            DispatchQueue.main.sync { fallbackActivate(urls) }
        }
    }

    static func resetAutomationDeniedForTesting() {
        automationDenied.withLock { $0 = false }
    }

    nonisolated static func normalize(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.compactMap { url in
            guard url.isFileURL else { return nil }
            let canonical = canonicalFileURL(url)
            return seen.insert(canonical.path).inserted ? canonical : nil
        }
    }

    nonisolated static func commonParentDirectory(of urls: [URL]) -> URL? {
        let items = normalize(urls)
        guard let first = items.first else { return nil }
        let parent = canonicalFileURL(first.deletingLastPathComponent())
        return items.dropFirst().allSatisfy {
            canonicalFileURL($0.deletingLastPathComponent()) == parent
        } ? parent : nil
    }

    nonisolated private static func canonicalFileURL(_ url: URL) -> URL {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return URL(fileURLWithPath: path, isDirectory: path == "/")
    }

    /// 纯判定：没有这个变量就照旧唤起。
    static func shouldReveal(in environment: [String: String]) -> Bool {
        guard let raw = environment[suppressionKey] else { return true }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !(value == "1" || value == "true" || value == "yes")
    }

    /// 唯一的唤起入口。抑制时什么都不发生（不记录、不排队、不开窗）。
    static func reveal(_ urls: [URL],
                       in environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard shouldReveal(in: environment) else { return }
        let unique = normalize(urls)
        guard !unique.isEmpty else { return }
        activate(unique)
    }

    static func reveal(_ url: URL,
                       in environment: [String: String] = ProcessInfo.processInfo.environment) {
        reveal([url], in: environment)
    }

    nonisolated static func parseReuseResult(status: Int32, stdout: String, stderr: String) -> ReuseOutcome {
        if status == 0 {
            switch stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "reused": return .reused
            case "not_found": return .notFound
            default: break
            }
        }
        if stderr.contains("(-1743)") || stderr.contains("Not authorized to send Apple events") {
            return .permissionDenied
        }
        return .failed
    }

    nonisolated private static func runReuseScript(parent: URL, items: [URL]) -> ReuseOutcome {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", reuseScript, "--", parent.path] + items.map(\.path)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return .failed
        }

        // stdout 只会写一个短状态，先读 stderr，避免长错误消息堵住子进程。
        let stderr = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return parseReuseResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    nonisolated private static let reuseScript = """
    on run argv
        -- 统一 POSIX alias 的路径拼写，例如 /var 和 /private/var。
        set targetParent to my withoutTrailingSlash(POSIX path of ((POSIX file (item 1 of argv)) as alias))
        set itemFiles to {}
        repeat with itemPath in rest of argv
            set end of itemFiles to (POSIX file (contents of itemPath)) as alias
        end repeat
        tell application id "com.apple.finder"
            repeat with w in (get Finder windows)
                set windowPath to missing value
                try
                    set windowPath to my withoutTrailingSlash(POSIX path of (target of w as alias))
                end try
                considering case
                    if windowPath is targetParent then
                        if collapsed of w then set collapsed of w to false
                        set index of w to 1
                        update (target of w)
                        select itemFiles
                        activate
                        return "reused"
                    end if
                end considering
            end repeat
        end tell
        return "not_found"
    end run

    on withoutTrailingSlash(folderPath)
        if folderPath is not "/" and folderPath ends with "/" then return text 1 thru -2 of folderPath
        return folderPath
    end withoutTrailingSlash
    """
}
