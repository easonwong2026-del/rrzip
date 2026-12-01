// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  「在访达中显示」的唯一出口。
//
//  NSWorkspace.activateFileViewerSelecting 每调一次就新开一个访达窗口，不复用已有的：
//  测试套件一轮会在临时目录（含 stash-queue）里唤起好几次，跑几轮累积到几十个窗口后
//  Finder 常驻内存与 CPU 都下不来。所以把唤起收成这一个入口，环境变量
//  RRZIP_SUPPRESS_REVEAL 打开时整体跳过——只有测试入口会设它，真实用户不设，
//  默认行为与以前逐字节一致。
//
//  判定做成纯函数（喂环境字典）而不是直接读 ProcessInfo，测试能验两条分支而不必改
//  进程环境；`activate` 是注入点，测试换成记录闭包后完全不碰 NSWorkspace。

import AppKit

@MainActor
enum FinderReveal {
    /// 测试期止血开关。值为 `1` / `true` / `yes`（大小写与首尾空白不敏感）时跳过唤起。
    static let suppressionKey = "RRZIP_SUPPRESS_REVEAL"

    /// 真正的唤起动作；测试可替换为记录闭包。
    static var activate: ([URL]) -> Void = { urls in
        NSWorkspace.shared.activateFileViewerSelecting(urls)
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
        guard !urls.isEmpty, shouldReveal(in: environment) else { return }
        activate(urls)
    }

    static func reveal(_ url: URL,
                       in environment: [String: String] = ProcessInfo.processInfo.environment) {
        reveal([url], in: environment)
    }
}
