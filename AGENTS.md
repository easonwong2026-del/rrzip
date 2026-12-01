# AGENTS.md

面向在本仓库工作的自动化 Agent（Pi / Codex / Antigravity）与人类协作者。
这里只写**能被执行的事实**：命令、约束、检查项。与脚本冲突时以 `main` 上的脚本为准，并顺手改本文件。

## 1. 项目与三目标

rrzip 是 macOS 原生归档工作台：SwiftUI 界面 + 系统 libarchive（`-larchive` / `/usr/bin/tar`）+ 内置 7-Zip 26.05（`Assets/7zz`）。GPL-3.0-or-later。

| 目标 | 编译输入 | 产物 | 职责 |
|---|---|---|---|
| `rrzip` | `Sources/*.swift`（通配，新文件自动编入） | `build/rrzip.app` | 界面、浏览、创建/解压/编辑、CLI、访达任务执行体 |
| `ArchivePreview` | `ARCHIVE_CORE` + `QUICKLOOK_CORE`，`-DARCHIVE_EXTENSION` | `Contents/PlugIns/ArchivePreview.appex` | 快速查看列表，进程内 libarchive |
| `ArchiveFinder` | `ARCHIVE_CORE` + `SHARED_STATE` + `FINDER_CORE` + `FinderSync/FinderSync.swift`，`-DARCHIVE_EXTENSION` | `Contents/PlugIns/ArchiveFinder.appex` | 右键菜单 + 投递任务 + 唤起主程序 |

核心分工：**访达扩展只识别选择项、构建菜单、把请求写进 `FinderTaskQueue`；压缩 / 解压 / 密码 / 进度 / 取消全部由主程序的 `FinderTaskWorker` 执行**（方案与权限收敛见 `Docs/finder-ipc-design.md`）。
跨进程协作集中在 `SHARED_STATE`：`FinderTaskQueue`（文件队列）、`FinderSettings`（设置）、`JobCenter`（任务模型）、`PendingExtraction` / `PendingNotice`（待办与回执提示）、`UniquePath`（重名避让）。

目录约定：

```
Sources/       主程序与共享代码（引擎层、界面、模型）
FinderSync/    访达扩展（入口 + MenuBuilder 菜单判定）
QuickLook/     快速查看扩展入口
Tests/         自建断言框架，入口 Tests/main.swift，断言用 Tests/Support.swift 的 expect
scripts/       构建、门禁、发版、安装脚本（sources.sh 是共享源文件清单）
Docs/ DESIGN.md README.md RELEASE_NOTES.md  PRD-v*.md   文档与历史需求
Entitlements/  扩展签名用；Assets/ 图标与 7zz；vendor/Catalog.json 格式目录数据源
```

## 2. 硬性工程约束（违反即拒收）

| 约束 | 具体要求 |
|---|---|
| 平台 | macOS 14.0+、`-target arm64-apple-macos14.0`，只出 arm64（Apple Silicon）。`MIN_MACOS` 在 `build.sh` |
| 语言 | `-swift-version 5`（Swift 5 语言模式，工具链可以是 swiftc 6.x） |
| 并发 | 三个目标都必须通过 `-strict-concurrency=complete -warnings-as-errors`，零警告 |
| 许可头 | 每个 `.swift` 首行 `// SPDX-License-Identifier: GPL-3.0-or-later`，次行 `// Copyright (C) 2026 rrzip contributors`；Python 用 `#` 形式 |
| 新增文件 | 主程序自动通配；**只有被扩展或测试复用的实现**才需要登记进 `scripts/sources.sh`（三处消费者，见下） |
| 签名 | `strip -x` 在 `codesign` 之前；主 app 用 `codesign --force --sign -`，**不加 `--deep`** |
| 7zz | `Assets/7zz` 是 gitignore 的第三方二进制；**绝不给 7zz 签 `app-sandbox`** |
| 界面 | 不新增魔法数字：颜色/字号/间距取 `Sources/Palette.swift` 的 token，判定标准见 `DESIGN.md` |

登记规则（`scripts/sources.sh`）——它有三个消费者：`build.sh` 的两个扩展、`scripts/check-targets.sh` 的三目标 `-typecheck`、`scripts/test.sh` 的测试可执行文件。

- 主程序走 `Sources/*.swift` 通配，**纯 app 代码不用登记**。
- `Tests/*.swift` 也由测试脚本通配；`Tests/Support.swift` 是共享脚手架（断言计数、样例包路径、夹具生成），不是测试组。新用例放进已有主题文件即可，只有**新增独立测试组**时才需要在 `Tests/main.swift` 加一行 `runXxxTests()`。
- `ARCHIVE_CORE`：解析 / 列表 / 创建引擎层 → 三目标 + 测试
- `SHARED_STATE`：扩展与主程序之间的跨进程状态（含 `UniquePath.swift`）→ 主程序 + 访达扩展 + 测试
- `APP_ONLY`：主程序与测试共用、**扩展不编入**的模型 / 界面流程 / 写入协调
- `FINDER_CORE`：访达菜单判定（`FinderSync/MenuBuilder.swift`）
- `QUICKLOOK_CORE`：快速查看入口（测试也用真实控制器）
- `scripts/test.sh` 另有一处硬编码清单（`Model` / `Palette` / `Batch` / `Thumbnails` / `SaveAs`），改这几个文件名要同步
- 判断口径：要被扩展编进去 → `ARCHIVE_CORE` / `SHARED_STATE` / `FINDER_CORE` / `QUICKLOOK_CORE`；只被测试调用 → `APP_ONLY`；两者都不是 → 不要动清单。

7-Zip 与沙盒：

- `build.sh` 把 `Assets/7zz` 复制并 `lipo -thin arm64` 到 `Contents/Resources/7zz`；副本本身已是瘦包时 `lipo` 会失败，脚本保留原样继续。
- **给 7zz 签 app-sandbox 会让非沙盒主程序 spawn 它直接 exit 133**（实测），整条解压链路报废。
- `ARCHIVE_EXTENSION` 下 `SevenZip.binary` 返回 `nil`（沙盒进程 spawn 不了包内二进制）。两个扩展的后果不同：
  - `ArchivePreview`（快速查看）只用进程内 libarchive 列表：zip / tar / rar / 非加密 7z 能预览，dmg 与加密头 7z 明确报错。
  - `ArchiveFinder`（访达扩展）**不自己解压**：只投递请求，由主程序 `FinderTaskWorker` → `FinderJobRunner` 经 `ArchiveService` / `ArchiveWriter` 走双引擎，所以右键能出 7Z、能解 DMG 与加密 7z。

多窗口与访达接线（Sprint 8 / #37，改这块先读 `Sources/WindowSessions.swift` 与 `Sources/App.swift`）：

- `WindowGroup` 里的 `ArchiveWindow` 每窗各持独立 `ArchiveModel`（`@State = sessions.makeModel()`），窗口之间不共享模型。
- `WindowSessionRegistry` 负责会话路由，并作为 `TerminationHost` 向 `TerminationCoordinator.shared` 提供 `pendingJobCount` / `formalWrites` / `isWritingScratch`、接收退出状态迁移；**退出状态机在 `TerminationCoordinator`**，AppDelegate 只管弹窗与回答系统。`route(_:preferred:newlyCreated:)` 依次给出 `.focus`（同一个包已打开 → 聚焦复用）、`.reuse`（空闲首页窗 → 接管）、`.newWindow`；registry 同时持有跨窗共享的 `StashStore`。
- 首个原生窗口注册（`register()` 末尾的 `DispatchQueue.main.async`）后**先** `installOpenDocumentHandler()` 接管后续 AppleEvent，**再** `drainPendingOpen()`；后者要求 `hasRegisteredMainWindow` **且** `FormalWriteLedger.shared.currentGate == .idle` 才放行。提前接管会拿不到可用的 `OpenWindowAction`。
- `FinderTaskWorker` 全程序唯一（`AppDelegate` 的 static 实例）：`start()` 先 `acquireWorker()` 拿到 flock 执行者锁，**再** `recover()`；`claimNext()` 在队列锁内用 `renamex_np(..., RENAME_EXCL)` 把 `inbox/<UUID>.json` 原子移入 `claimed/` 才算受理，去重范围是 `claimed/` 里的同 UUID 与仍保留的终态回执；`recover()` **只**给「没有终态回执的遗留 claimed」写 `interrupted` 回执。

## 3. 准备引擎 → 必跑门禁（提交前三条全绿）

`Assets/7zz` 被 gitignore。`build.sh` 只在 `Assets/7zz` 不存在或不可执行时才调 `scripts/fetch-7zz.sh`；已有可执行副本时构建**不会**复查哈希。测试基线含 7zz 用例，缺引擎会直接红。

```bash
# 有可用副本就直接复制（最快，不用联网；路径自己换，别写死在仓库里）
cp "/已有检出的绝对路径/Assets/7zz" Assets/7zz && chmod +x Assets/7zz && xattr -cr Assets/7zz
shasum -a 256 Assets/7zz   # 期望 8e495531e1b2b8cb169ca583493922d4ab386007756418c15b95f07f642c35fb

# 没有副本时
./scripts/fetch-7zz.sh     # 下载包与解包后的二进制各自按脚本内默认 SHA256 校验，默认禁用镜像
```

门禁：

```bash
./scripts/check-targets.sh                 # 视图接线 + 三目标严格并发零警告
./scripts/check-tests.sh                   # 编译并运行完整测试 + 断言基线
./build.sh && ./scripts/verify-bundle.sh   # 出 app / DMG 并校验产物
```

各自判定：

| 命令 | 绿了意味着 |
|---|---|
| `check-targets.sh` | `CreateArchiveSheet` / `BatchSheet` / `TaskCard` 都有调用点；`rrzip`、`ArchivePreview`、`ArchiveFinder` 三目标 `-typecheck` 零警告 |
| `check-tests.sh` | 输出 `全部通过（N 项）` 且 `N ≥ minimum` |
| `build.sh` | 产出 `build/rrzip.app` 与 `build/rrzip-<版本>.dmg`，两个 appex 已嵌入并单独签名 |
| `verify-bundle.sh` | 可执行文件齐、三个 `Info.plist` 合法、三处版本号一致、`codesign --verify --deep --strict` 通过、按包内版本定位到 `build/rrzip-<版本>.dmg` 且 `hdiutil imageinfo` 通过（**不挂载镜像核对内部 app**）、`release-notes.sh v<包内版本>` 能取到段落、CLI 冒烟（`--help` `--version` `--create` `--verify` `--extract`）通过 |

断言基线规则：

- 以当前 `main` 的 `scripts/check-tests.sh` 里的 `minimum` 为准（#37 之后是 1212；#36 是 1110）。未合并的 PR（例如仍 OPEN 的 #31）里的数字不算生效基线。
- **只增不减**：数真的变多就在同一次提交里上调 `minimum`；数变少说明断言被删或 7zz 用例被跳过，去修根因，不要下调基线。
- 数量变化要同步 `README.md` 里「完整套件运行 **N 项断言**」。
- 加用例：放进对应主题文件的 `runXxxTests()`（`Tests/main.swift` 只做分组入口），断言统一用 `expect(_:_:_:)`。
- 需要图形登录会话的退出流程冒烟（CI 不跑）：`./scripts/smoke-exit.sh`。

## 4. 发版对齐清单（顺序不能乱）

1. `build.sh`：改 `APP_VERSION`（`X.Y.Z`）与 `APP_BUILD`（递增整数）。三个 plist 都由脚本生成，不要手改。
2. `RELEASE_NOTES.md`：顶部加 `### X.Y.Z 主题`（形如 `### 2.15.0 退出前先收尾`：版本号不带 `v`，后接空格与主题）。`scripts/release-notes.sh` 的匹配是 `### ` + 版本号，且版本号之后必须**不是数字、不是点，或已到行尾**（查 `2.15.0` 时，标题 `### 2.150` 不算命中）；入参带不带 `v` 都接受（`KEY=${VERSION#v}`）。`verify-bundle.sh` 会用当前版本实跑一次，缺段落直接红。
3. 需要单版附件时再写 `RELEASE_NOTES-vX.Y.Z.md`（历史惯例，可选）。
4. `README.md`：功能表、命令行、断言数、已知限制与实现对齐。
5. 本机全绿：`check-targets.sh`、`check-tests.sh`、`build.sh && verify-bundle.sh`。
6. 打 tag 前确认 tag 名与 **`v` + 包内 `CFBundleShortVersionString`** 完全一致：`release.yml` 比较 `[ "v${VERSION}" = "${GITHUB_REF_NAME}" ]`，不一致直接失败。
7. `git tag vX.Y.Z` 与推送由维护者执行；`release.yml` 负责 `rrzip-vX.Y.Z.dmg` + `.sha256` + Release 正文（取自 `build/notes.md`）。

CI：`ci.yml`（PR / push `main`）与 `release.yml`（`v*` tag）都支持 `workflow_dispatch`，步骤顺序相同：`fetch-7zz.sh` → `check-tests.sh` → `check-targets.sh` → `build.sh` → `verify-bundle.sh`，均在 `macos-15` runner 上执行。交付前本地必须按 §3 准备好 7zz 并把这组门禁跑到全绿。

## 5. Orca Worktree 协作约定

- 一个 Agent 一个 worktree、一条分支。**不直接推 `main`**，不擅自合并 PR、不打 tag、不动 GitHub Issue。
- 新 worktree 先把 `Assets/7zz` 准备好（复制或 fetch，命令见 §3 开头），再跑门禁；不要提交它。
- 产物不回提交：`build/`、`Assets/7zz`、`Assets/concepts/` 都在 `.gitignore`。
- 提交信息：`type: 一句话`（`feat:` / `fix:` / `perf:` / `refactor:` / `docs:` / `build:` / `release:`），正文可用中文，一个提交只做一件事。
- 交付前自检：`git status -sb` 干净（除 `build/`），`git log -1 --stat` 只含预期文件。
- 改了 `FinderSync/`、`QuickLook/`，或它们的任何共享源码（`ARCHIVE_CORE` / `SHARED_STATE` / `FINDER_CORE` / `QUICKLOOK_CORE`）时，只跑 `build.sh` 不够：扩展仍是上次加载的二进制。跑 `./scripts/install-local.sh`，它会**退出正在运行的 rrzip、清理失效的 LaunchServices 注册、注册两个 appex 并 `pluginkit -e use` 启用、`killall Finder`（`--no-finder` 可跳过）、最后打开新构建**，属于本机 GUI 副作用，不要在自动化里静默调用。

## 6. 常见坑

- 顺序：`strip` → `codesign`。反过来签名当场失效。
- 「在访达中显示」只有一个出口：`FinderReveal.reveal(...)`（`Sources/FinderReveal.swift`）。`NSWorkspace.activateFileViewerSelecting` 每调一次就新开一个访达窗口、不复用，测试套件一轮会在临时目录里开好几个；`scripts/test.sh` 已 `export RRZIP_SUPPRESS_REVEAL=1` 关掉测试期的唤起，新增唤起点不要再直接调 NSWorkspace。
- DMG 失败要删半截镜像：`build.sh` 用 `status=$?` 接住 `hdiutil` 退出码，别改回裸调用（`set -e` 会跳过清理）。
- 扩展 entitlements 两套：ad-hoc 用 `Entitlements/ArchiveFinder-adhoc.entitlements`，正式公证由 `scripts/notarize.sh` 切到最小权限版；给扩展加权限前先读 `Docs/finder-ipc-design.md` 的收敛计划。
- 新增或调整格式：改数据源 `vendor/Catalog.json`（或把新版 Catalog 路径传给脚本）后跑 `./scripts/gen-catalog.py` **重新生成** `Sources/FormatCatalog.swift`——直接手改生成物会在下次生成时被覆盖；随后按需调 `FormatDetector` 的后缀 / 魔数与 `ArchiveService` 的引擎选择。目录数据来自 MacPacker，许可见 `NOTICE`。
- 密码：**Finder 任务需要密码时由主程序交互获取**，`FinderTaskQueue` 的请求 / 回执与 `finder-jobs.log` 一律不写密码；公开 CLI 的 `--pass` 是既有用法（`--list` / `--verify` / `--extract` / `--create` / `--add` / `--remove` / `--thumb`）。使用 libarchive 列目录时密码经 `InProcessArchive` 在进程内传递；系统 libarchive 不支持 7z 头加密，**已提供密码且 7zz 可用时**，`ArchiveService` 在 libarchive 返回 `needsPassword` 后改用 `7zz l -p<password>` 列目录。解压同理按引擎调用 `bsdtar --passphrase` 或 `7zz -p`，调用外部引擎时密码可能出现在进程参数中（已知限制，见 README）。

## 参考

`README.md`（用户视角功能与限制）· `DESIGN.md`（界面标准，改界面先改它）· `Docs/finder-ipc-design.md`（访达 IPC 与权限收敛）· `RELEASE_NOTES.md`（逐版变更）· `PRD-v*.md`（历史需求，不作当前实现依据）
