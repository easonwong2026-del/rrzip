#!/bin/bash
# 共享源文件清单。
#
# build.sh（两个扩展）和 scripts/test.sh（测试可执行文件）以前各自列了一遍，
# 新增一个文件要改两处，漏一处就是 CI 红了才发现。这里收成一份。
#
# 主程序不在这里：它用 Sources/*.swift 通配，不需要列。

# 解析、列表、创建的引擎层。三个 target 都要
ARCHIVE_CORE=(
    Sources/ArchiveTypes.swift
    Sources/ArchivePathGuard.swift
    Sources/TaskRegistry.swift
    Sources/TarEngine.swift
    Sources/SevenZipEngine.swift
    Sources/InProcessArchive.swift
    Sources/FormatCatalog.swift
    Sources/FormatDetector.swift
    Sources/FileKind.swift
    Sources/ArchiveService.swift
)

# 扩展与主程序之间的跨进程协作：设置、待解压、待提示、唯一命名
SHARED_STATE=(
    Sources/JobCenter.swift
    Sources/FinderTaskQueue.swift
    Sources/FinderSettings.swift
    Sources/PendingExtraction.swift
    Sources/PendingNotice.swift
    Sources/UniquePath.swift
)

# test.sh 使用的主程序源码，扩展不编入这些文件。
APP_ONLY=(
    Sources/Model.swift
    Sources/ModelLoading.swift
    Sources/ModelInstall.swift
    Sources/ModelExport.swift
    Sources/ModelJobs.swift
    Sources/Palette.swift
    Sources/Batch.swift
    Sources/Thumbnails.swift
    Sources/SaveAs.swift
    Sources/CLI.swift
    Sources/ArchiveWriter.swift
    Sources/ArchiveIndex.swift
    Sources/PayloadCache.swift
    Sources/ArchiveStash.swift
    Sources/ExtractDestination.swift
    Sources/CacheMaintenance.swift
    # 退出状态机：不碰 AppKit，测试直接跑真的状态迁移
    Sources/AppLifecycle.swift
    Sources/WindowSessions.swift
    # 正式写入账本：原地编辑与访达服务靠它被退出协调看见
    Sources/FormalWriteLedger.swift
    Sources/DMGSession.swift
    # 进程级挂载租约池：引用计数、单飞、加密口令摘要、写前票据与崩溃自愈
    Sources/DMGMountCoordinator.swift
    # 主程序统一容器操作层 + 从 ARCHIVE_CORE 迁入的服务解压计划
    Sources/ContainerSession.swift
    Sources/AppInstaller.swift
    # 应用包识别与独立 fail-closed 安全审计（安装前全包深审）
    Sources/AppBundleAudit.swift
    Sources/DMGInstallFlow.swift
    # 访达服务执行体：测试直接调，验证它进账本、走原子写
    Sources/FinderService.swift
    Sources/FinderJobKit.swift
    Sources/FinderJobRunner.swift
    Sources/FinderTaskWorker.swift
    # 键盘导航的滚动决策是纯几何，测试直接验「已可见就不动 / 只补差值」
    Sources/EntryScroll.swift
    # 拖拽载荷：文件承诺 + 一次性令牌——测试直接验承诺兑现与令牌识别
    Sources/EntryDrag.swift
    # 拖拽源端（标记行 + 事件监视器），编译进测试保证与模型对得上
    Sources/EntryDragSource.swift
    # 原地添加的门禁与预检：纯逻辑，测试直接构造输入逐条断言
    Sources/InPlaceAdd.swift
    # 「在访达中显示」的唯一出口：测试要验抑制开关与注入点
    Sources/FinderReveal.swift
    # 拖入分区路由、悬停高亮状态与松手执行：纯逻辑，测试逐块断言
    Sources/DropRouter.swift
)

# 访达扩展的菜单判定
FINDER_CORE=(
    FinderSync/MenuBuilder.swift
)

# 扩展入口也编入测试，用真实控制器验证 Quick Look 完成回调。
QUICKLOOK_CORE=(QuickLook/PreviewProvider.swift)
