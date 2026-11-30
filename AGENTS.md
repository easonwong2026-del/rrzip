# AGENTS.md

面向在本仓库工作的自动化 Agent（Pi / Codex / Antigravity）与人类协作者。
这里只写**能被执行的事实**：命令、约束、检查项。与脚本冲突时以 `main` 上的脚本为准，并顺手改本文件。

## 1. 项目与三目标

rrzip 是 macOS 原生归档工作台：SwiftUI 界面 + 系统 libarchive（`-larchive` / `/usr/bin/tar`）+ 内置 7-Zip 26.05（`Assets/7zz`）。GPL-3.0-or-later。

| 目标 | 编译输入 | 产物 | 职责 |
|---|---|---|---|
| `rrzip` | `Sources/*.swift`（通配，新增文件自动编入） | `build/rrzip.app` | 界面、浏览、创建/解压/编辑、CLI、访达任务执行体 |
| `ArchivePreview` | `ARCHIVE_CORE` + `QUICKLOOK_CORE`，`-DARCHIVE_EXTENSION` | `Contents/PlugIns/ArchivePreview.appex` | 快速查看列表（只用 libarchive） |
| `ArchiveFinder` | `ARCHIVE_CORE` + `SHARED_STATE` + `FINDER_CORE` + `FinderSync/FinderSync.swift`，`-DARCHIVE_EXTENSION` | `Contents/PlugIns/ArchiveFinder.appex` | 右键菜单、投递任务、唤起主程序 |

核心分工：**访达扩展只识别选择项、构建菜单、投递任务；压缩 / 解压 / 密码 / 进度 / 取消全部在主程序执行**（方案与权限收敛见 `Docs/finder-ipc-design.md`）。
跨进程协作集中在 `SHARED_STATE`：`FinderTaskQueue`（文件队列）、`FinderSettings`（设置）、`JobCenter`（任务模型）、`PendingExtraction` / `PendingNotice`（待办与回执提示）。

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
| 新增文件 | 必须登记进 `scripts/sources.sh`（见下） |
| 签名 | `strip -x` 在 `codesign` 之前；主 app 用 `codesign --force --sign -`，**不加 `--deep`** |
| 7zz | `Assets/7zz` 是 gitignore 的第三方二进制；**绝不给 7zz 签 `app-sandbox`** |
| 界面 | 不新增魔法数字：颜色/字号/间距取 `Sources/Palette.swift` 的 token，判定标准见 `DESIGN.md` |

登记规则（`scripts/sources.sh`）：主程序用通配，**扩展和测试不用**，漏登记不会被发现——扩展要么链接失败，要么测试根本没覆盖到。

- `ARCHIVE_CORE`：解析/列表/创建引擎层，三个目标都要
- `SHARED_STATE`：扩展与主程序之间的跨进程状态，主程序 + 访达扩展
- `APP_ONLY`：主程序与测试共用，扩展不编入
- `FINDER_CORE`：访达菜单判定
- `QUICKLOOK_CORE`：快速查看入口（测试也用真实控制器）
- `scripts/test.sh` 另有一处硬编码清单（`Model` / `Palette` / `Batch` / `Thumbnails` / `SaveAs`），改这几个文件名要同步

7-Zip 与沙盒：

- `build.sh` 把 `Assets/7zz` 复制并 `lipo -thin arm64` 到 `Contents/Resources/7zz`，缺失时自动跑 `scripts/fetch-7zz.sh`（固定 SHA256，默认禁用镜像）。
- **给 7zz 签 app-sandbox 会让非沙盒主程序 spawn 它直接 exit 133**（实测），整条解压链路报废。
- 两个扩展是沙盒进程，用不了这份二进制：`ARCHIVE_EXTENSION` 下 `SevenZip.binary` 返回 `nil`，只走 libarchive（zip / tar / rar / 非加密 7z 可读；dmg、加密 7z 明确报错）。

## 3. 本地必跑门禁（提交前三条全绿）

```bash
./scripts/check-targets.sh                 # 视图接线 + 三目标严格并发零警告
./scripts/check-tests.sh                   # 编译并运行完整测试 + 断言基线
./build.sh && ./scripts/verify-bundle.sh   # 出 app / DMG 并校验产物
```

各自判定：

| 命令 | 绿了意味着 |
|---|---|
| `check-targets.sh` | `CreateArchiveSheet` / `BatchSheet` / `TaskCard` 都有调用点；`rrzip`、`ArchivePreview`、`ArchiveFinder` 三目标 `-typecheck` 零警告 |
| `check-tests.sh` | 输出 `全部通过（N 项）` 且 `N ≥ minimum`（当前 1212） |
| `build.sh` | 产出 `build/rrzip.app` 与 `build/rrzip-<版本>.dmg`，两个 appex 已嵌入并单独签名 |
| `verify-bundle.sh` | 可执行文件齐、三个 `Info.plist` 合法、三处版本号一致、`codesign --verify --deep --strict` 通过、DMG 名称与包内版本一致且镜像有效（`hdiutil imageinfo`）、当前版本发布说明存在、CLI 冒烟（`--help` `--version` `--create` `--verify` `--extract`）通过 |

断言基线规则：

- 基线是 `scripts/check-tests.sh` 里的 `minimum`，**只增不减**。数真的变多就在同一次提交里上调；数变少说明断言被删或 7zz 用例被跳过，去修根因，不要下调基线。
- 基线含 7zz 用例：本机没有 `Assets/7zz` 时断言数会低于基线而红，先把引擎准备好（见 §5）。
- 数量变化要同步 `README.md` 里「完整套件运行 **N 项断言**」。
- 加用例：放进对应主题文件的 `runXxxTests()`（`Tests/main.swift` 只做分组入口），断言统一用 `expect(_:_:_:)`。
- 需要图形登录会话的退出流程冒烟（CI 不跑）：`./scripts/smoke-exit.sh`。

## 4. 发版对齐清单（顺序不能乱）

1. `build.sh`：改 `APP_VERSION`（`X.Y.Z`）与 `APP_BUILD`（递增整数）。三个 plist 都由脚本生成，不要手改。
2. `RELEASE_NOTES.md`：顶部加 `### X.Y.Z 一句话主题`。标题必须是 `### ` + 纯版本号 + 空格，`scripts/release-notes.sh` 靠这个模式取段落；`verify-bundle.sh` 会用当前版本实跑一次，缺段落直接红。
3. 需要单版附件时再写 `RELEASE_NOTES-vX.Y.Z.md`（历史惯例，可选）。
4. `README.md`：功能表、命令行、断言数、已知限制与实现对齐。
5. 本机全绿：`check-targets.sh`、`check-tests.sh`、`build.sh && verify-bundle.sh`。
6. 打 tag 前确认 `CFBundleShortVersionString` 与 `vX.Y.Z` 完全一致：`release.yml` 硬校验 `[ "v${VERSION}" = "${GITHUB_REF_NAME}" ]`，不一致直接失败。
7. `git tag vX.Y.Z` 与推送由维护者执行；`release.yml` 负责 `rrzip-vX.Y.Z.dmg` + `.sha256` + Release 正文（取自 `build/notes.md`）。

CI：`ci.yml`（PR / push `main`）与 `release.yml`（`v*` tag）跑的是同一组脚本，**本地红就是 CI 红**；两者都在 `macos-15` 上先 `./scripts/fetch-7zz.sh` 再依次跑三条门禁。

## 5. Orca Worktree 协作约定

- 一个 Agent 一个 worktree、一条分支。**不直接推 `main`**，不擅自合并 PR、不打 tag、不动 GitHub Issue。
- `Assets/7zz` 被 gitignore，新 worktree 最快的准备方式是**从已有检出复制**，不要重复联网：

```bash
cp /path/to/已有检出/Assets/7zz Assets/7zz
chmod +x Assets/7zz && xattr -cr Assets/7zz
shasum -a 256 Assets/7zz   # 期望 8e495531e1b2b8cb169ca583493922d4ab386007756418c15b95f07f642c35fb
```

- 产物不回提交：`build/`、`Assets/7zz`、`Assets/concepts/` 都在 `.gitignore`。
- 提交信息：`type: 一句话`（`feat:` / `fix:` / `perf:` / `refactor:` / `docs:` / `build:` / `release:`），正文可用中文，一个提交只做一件事。
- 交付前自检：`git status -sb` 干净（除 `build/`），`git log -1 --stat` 只含预期文件。
- 改了 `FinderSync/` 或 `QuickLook/` 的代码，`build.sh` 不够：扩展要被重新注册，跑 `./scripts/install-local.sh`（注册 + 重启访达），否则右键菜单跑的还是上次加载的二进制。

## 6. 常见坑

- 顺序：`strip` → `codesign`。反过来签名当场失效。
- DMG 失败要删半截镜像：`build.sh` 用 `status=$?` 接住 `hdiutil` 退出码，别改回裸调用（`set -e` 会跳过清理）。
- 扩展 entitlements 两套：ad-hoc 用 `Entitlements/ArchiveFinder-adhoc.entitlements`，正式公证由 `scripts/notarize.sh` 切到最小权限版；给扩展加权限前先读 `Docs/finder-ipc-design.md` 的收敛计划。
- 新增格式：先 `Sources/FormatCatalog.swift`（数据源 `vendor/Catalog.json`，由 `scripts/gen-catalog.py` 生成，来源见 `NOTICE`），再 `FormatDetector` 的魔数，最后 `ArchiveService` 的引擎选择。
- 密码不进命令行、不进队列文件与日志：libarchive 走进程内 API；`tar` / `7zz` 的密码参数仍可能出现在进程参数里（已知限制）。

## 参考

`README.md`（用户视角功能与限制）· `DESIGN.md`（界面标准，改界面先改它）· `Docs/finder-ipc-design.md`（访达 IPC 与权限收敛）· `RELEASE_NOTES.md`（逐版变更）· `PRD-v*.md`（历史需求，不作当前实现依据）
