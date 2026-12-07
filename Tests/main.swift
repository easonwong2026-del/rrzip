// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  入口：rrzip-tests <夹具目录> [--only group1,group2]。
//  组名按前缀匹配，忽略大小写。默认按表顺序运行全部组。
//  加测试时先找对应分组，不要再往这里堆。

import Foundation

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--tar-locale" {
    let archive = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("basic.zip")
    let entries = try? Tar.list(archive)
    exit(entries?.contains { $0.path == "说明.txt" && $0.modifiedDate != nil } == true ? 0 : 1)
}

let groups: [(name: String, run: () -> Void)] = [
    ("Archive", runArchiveTests),
    ("CLI", runCLITests),
    ("Model", runModelTests),
    ("Navigation", runNavigationTests),
    ("Finder", runFinderTests),
    ("FinderTaskQueue", runFinderTaskQueueTests),
    ("Settings", runSettingsTests),
    ("Compress", runCompressTests),
    ("SaveAs", runSaveAsTests),
    ("SaveAsBackground", runSaveAsBackgroundTests),
    ("Resource", runResourceTests),
    ("InProcessArchive", runInProcessArchiveTests),
    ("Lifecycle", runLifecycleTests),
    ("WindowSession", runWindowSessionTests),
    ("Cache", runCacheTests),
    ("PayloadCache", runPayloadCacheTests),
    ("ExitCoverage", runExitCoverageTests),
    ("Security", runSecurityTests),
    ("Drag", runDragTests),
    ("InPlaceAdd", runInPlaceAddTests),
    ("DropRouter", runDropRouterTests),
    ("DMGInstallFlow", runDMGInstallFlowTests),
    ("DMGInstaller", runDMGInstallerTests),
    ("DMGMountCoordinator", runDMGMountCoordinatorTests),
    ("ContainerSession", runContainerSessionTests),
    ("AppBundleAudit", runAppBundleAuditTests),
]

func usageError(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
}

let options = Array(CommandLine.arguments.dropFirst(2))
var selected = Set<String>()
if !options.isEmpty {
    guard options.count == 2, options[0] == "--only" else {
        usageError("用法：rrzip-tests <夹具目录> [--only group1,group2]")
    }
    for name in options[1].components(separatedBy: ",") {
        let prefix = name.trimmingCharacters(in: .whitespaces).lowercased()
        let matches = groups.filter { $0.name.lowercased().hasPrefix(prefix) }
        guard !prefix.isEmpty, !matches.isEmpty else {
            usageError("未知测试组：\(String(reflecting: name))")
        }
        selected.formUnion(matches.map { $0.name })
    }
}
for group in groups where options.isEmpty || selected.contains(group.name) {
    group.run()
}
finish()
