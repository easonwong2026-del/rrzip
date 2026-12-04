# rrzip v2.17.0 产品草案：拖入即加入当前压缩包 & PR #31 工程待办收口

**版本定位**：v2.17.0（基于 v2.16.0 / 测试基线 1602 项断言）  
**状态**：草案（供评审与实现排期）  
**影响目标**：仅主程序 `rrzip` 与测试套件（`Tests/`）；不改动 `ArchivePreview.appex` 与 `ArchiveFinder.appex`  
**交付方式**：独立 Feature Branch → PR → 三条门禁全绿 + 真机手动验收 → 协调者合并

---

## 一、目标与用户故事

### 1.1 现状与痛点

v2.16.0（PR #31）已打通「从列表拖出文件/目录到访达」的可靠文件承诺链路，主程序也已有原地添加能力（`⋯ → 添加文件…` 或右键 `加入文件…` → `ArchiveModel.addFiles()`）。

但反向操作尚未打通：目前 `ContentView.body` 在整个窗口挂了一层 `.onDrop(of: [.fileURL])`，回调 `ContentView.handleDrop(_:)` 永远按「打开新压缩包 / 多文件进批量面板」处理。结果：

- 已经打开 `deliverables.zip` 时，从访达把 `changelog.md` 拖进列表，弹窗报「无法识别这个文件」；
- 一次拖进两个普通文件，会误弹「批量解压 / 校验」面板；
- 想往当前目录里补文件，只能重新走 `⋯ → 添加文件… → 在文件选择面板里再次定位文件 → 确认`，完全脱离 macOS 原生拖拽直觉。

### 1.2 核心目标

1. **已打开可编辑压缩包时，把外部文件/文件夹拖进内容列表区 = 原地加入当前目录**（等价于 `addFiles()`），与 2.16.0 的拖出能力构成双向闭环。
2. **保留「拖入打开新归档」的自然通道**，不牺牲切包与首页快速压缩的既有体验。
3. **安全与可预期优先**：沿用 2.16.0 建立的身份校验、加密锁定、正式写入退出保护等不变量，所有异常场景前置拦截并给出明确中文提示，绝不静默丢文件、混写明文或损坏原包。
4. **顺手收口 PR #31 复审遗留的高优先工程债**，消除拖放异步取 URL 与缓存关闭挂起隐患。

### 1.3 用户故事

| # | 角色与场景 | 动作 | 省去的步骤 |
|---|---|---|---|
| U1 | **补漏交付包**：已打开 `release.zip` 并进入 `docs/` 子目录，发现桌面上漏放了 `README.pdf` 和 `assets/` 文件夹 | 从访达多选直接拖进 `docs/` 列表区 | 省去「点 `⋯` → 点 `添加文件…` → 在 `NSOpenPanel` 里重新找桌面目录 → 再次多选」4 步 |
| U2 | **拖出 → 修改 → 拖回闭环**：从 `config.zip` 拖出 `app.json` 到桌面改了几行，想写回原包 | 把桌面改好的 `app.json` 拖回 rrzip 列表区 → 冲突弹窗点「覆盖」 | 无需重新找菜单添加或重新打包整个目录，形成完整双向编辑体验 |
| U3 | **快速切包不受阻**：正在看 `a.zip`，想直接打开桌面的 `b.zip`（或多个包批量解压） | 拖到窗口顶部的工具栏 / 面包屑区松手 | 维持现有「打开新归档 / 批量面板」路径，避免误把 `b.zip` 塞进 `a.zip` |
| U4 | **只读格式与锁包防误操作**：打开了 `archive.rar` 或已锁定的加密 `secret.7z`，顺手拖文件进来 | 悬停即见不可投放提示，松手不改文件 | 不必等子进程跑完才看到晦涩的英文工具报错 |

---

## 二、交互设计

### 2.1 窗口投放分区规则

遵循 `DESIGN.md` 的区域职责划分与既有 `Hairline` 物理边界，按窗口当前状态分流：

| 窗口状态 | 投放区域 | 外部文件拖入行为 | 内部条目拖拽（带 `EntryDrag.tokenType`） |
|---|---|---|---|
| **首页**（`model.current == nil`） | `HomeView.quickSection` | 维持现有：单压缩包打开，其余快速压缩为 ZIP | 忽略（不触发压缩、不高亮） |
| **首页**（`model.current == nil`） | 其余全窗口区域 | 维持现有：单文件打开，多文件进批量面板 | 忽略 |
| **已打开归档**（`model.current != nil`） | **内容区 `entryList`**（含 `listView`、`iconGrid`、`columnsView`、`emptyFolder`，覆盖简化模式与完整模式） | **加入当前压缩包**，落点为当前浏览目录 `frame.prefix` | **完全忽略**：不高亮、不接管，避免拖出条目经过列表时遮罩闪烁 |
| **已打开归档**（`model.current != nil`） | **顶部控制区**（`toolbar` + `breadcrumbBar`，总高 76pt）及**外围非内容区**（`sidebar`、`detailPane`、`statusBar`） | **维持打开 / 批量处理**（等价于现有 `handleDrop`） | 忽略 |
| **已打开归档**（`model.current != nil`） | **暂存条 `stashBar`** | 维持现有：不匹配 `EntryDrag.stashDropTypes`，透传到外层打开区，绝不吞事件、不误加入当前包 | 维持现有：高亮顶边 2pt 品牌线，松手加入暂存区（不解压） |

> **说明**：
> - `columnsView`（分栏视图）在 2.17.0 整体归属 `entryList`，统一落点为 `model.current!.prefix`（最右侧活跃目录），不按指针悬停列动态切换落点。
> - 搜索态（`model.isSearching == true`）列表显示的是跨层扁平结果，此时拖入 `entryList` **仍落到当前 `frame.prefix`**（进入搜索前所在目录），并在悬停胶囊中明确写出目标目录路径，消除歧义；写入完成后 `loadFrame` 刷新列表并恢复 `restorePrefix`（同时清空搜索词以显示实际目录内容，见 `Model.swift` 既定语义）。

### 2.2 悬停视觉反馈与文案规范

所有颜色、字号、间距、圆角必须取自 `Sources/Palette.swift`（`Palette` / `TypeScale` / `Space` / `Metrics`），禁止新增魔法数字，并同时验证浅色与深色外观：

1. **内容区可加入态（悬停在 `entryList` 且当前归档可编辑）**：
   - 高亮范围：**仅覆盖 `entryList` 区域**（不覆盖工具栏、面包屑、侧栏、详情栏与状态栏），保留底部 `flowBar` 可见性或统一覆盖在 `entryList` 内层（`padding(Space.m)`、`Metrics.radiusCard`、`allowsHitTesting(false)`）。
   - 样式：浅品牌底 `Palette.brand.opacity(0.05)` + 品牌虚线描边 `Palette.brand.opacity(0.5)`（1.5pt，`dash: [6, 4]`）+ 居中 `.regularMaterial` 胶囊浮标。
   - 文案：
     - 根目录（`prefix.isEmpty`）：图标 `plus.rectangle.on.folder.fill` + 主文案 **`松手加入 <包名>`**
     - 子目录（`!prefix.isEmpty`）：主文案 **`松手加入 <包名> → <目录路径>`**（路径过长时采用中间截断 `truncationMode(.middle)`，优先保住包名与末级目录名）
     - 次级小字（`TypeScale.micro`，`.tertiary`）：**`拖到顶部工具栏可作为新归档打开`**（单行，提醒切包通道，但不增加额外热区）。
2. **内容区不可加入态（不可编辑格式 / 嵌套包 / 已锁定 / 正在写入或退出）**：
   - `DropDelegate.dropUpdated(info:)` 返回 `DropProposal(operation: .forbidden)`（系统光标显示禁止符号）。
   - 覆盖层改用**中性语义色**（`Color.secondary.opacity(0.04)` 底 + `Color.secondary.opacity(0.35)` 虚线描边，**不使用品牌青绿**，符合 `DESIGN.md` 1.2「品牌色只用于主操作/选中/进行中」）。
   - 居中浮标展示简短原因，例如：
     - 格式不支持：`RAR 不支持原地添加` / `TAR.GZ 不支持原地添加` / `分卷压缩包不支持原地添加`
     - 嵌套包：`嵌套包为临时副本，不可原地添加`
     - 加密已锁定：`加密包已锁定，请先重新解锁`
     - 正在写入：`正在修改压缩包，请稍候`
     - 文件/目录只读：`当前压缩包为只读，无法添加`
3. **顶栏 / 外围打开态（悬停在 `toolbar` / `breadcrumbBar` / 外围区，或首页非快速压缩区）**：
   - 沿用 `Chrome.swift` 既有 `dropOverlay` 风格，但只高亮对应打开区（或首页全窗），文案：
     - 已打开归档时：**`松开以打开新归档`**（与「松手加入」清晰区分）
     - 首页无归档时：**`松开即可打开`**（维持不变）

### 2.3 取舍建议：「MacPacker 式双区投放」vs「分区单区 + 高亮」

MacPacker 在归档视图中使用自定义 `DropDelegate`，拖入时在内容区按指针位置动态分流为「打开为新归档」和「加入当前归档」两个可见投放区。针对 rrzip 的架构与设计规范，**明确建议 2.17.0 采用「分区单区 + 高亮」，不做 MacPacker 式常驻双区浮层**。对比如下：

| 维度 | 方案 A：分区单区 + 高亮（推荐） | 方案 B：内容区内双区浮层（MacPacker 式） |
|---|---|---|
| **小窗适配** | rrzip 简化模式最小尺寸 **560×420**（内容区高仅 ~310pt），单区高亮完整清晰、不遮挡顶栏与面包屑 | 310pt 高度再切成上下两个投放区，单区高不足 140pt，拥挤且会遮住列表上下文 |
| **普通文件无噪音** | 拖 `.png`/`.md`/文件夹进列表，唯一合法动作就是「加入」，零多余选项 | 给普通文件也展示「打开为新归档」热区属于无效诱导，用户误落上去只会收到「无法识别」报错 |
| **与现有布局一致性** | 复用 rrzip 既有的 `toolbar + breadcrumbBar`（76pt）作为天然打开区，边界与 `Hairline` 一致，符合 `DESIGN.md` 1.5「可预期 > 聪明」 | 引入额外坐标系分流状态机，在 `HSplitView`、三视图切换、简化模式浮层预览并存时边界易抖动 |
| **实现与维护成本** | 只需两套简洁 `DropDelegate`（`entryList` 与外层打开区），逻辑清晰、易于真机回归 | 需维护 `GeometryReader` + `DropInfo.location` 实时区域判定与双态动画，易出现 `isTargeted` 粘滞 bug |

**对唯一歧义场景（把另一个 `.zip` 拖进当前打开的 `A.zip` 列表区）的务实处理**：

- 列表区语义保持绝对统一：**一切外部文件放进列表区 = 加入当前包**（允许用户主动制造嵌套包）；
- 通过悬停浮标的主文案（`松手加入 A.zip`）与次级小字（`拖到顶部工具栏可作为新归档打开`）把两条路径一次说透；
- 若 2.17.0 发布后，真实反馈中「习惯拖新包进窗口中央却误变成嵌套包」成为高频痛点，2.18.0 可平滑演进为**条件双区**（仅当拖入项均为归档后缀时在底部浮出一条窄的「拖至此处打开为新归档」带状区），当前结构完全向后兼容，无返工风险。

### 2.4 内部拖拽隔离、窗口焦点与完成后反馈

1. **内部拖拽零闪烁**：
   - `EntryDragSource.draggingSession(_:willBeginAt:)` 在会话开始时已把 `EntryDrag.tokenPasteboardType` 写入拖拽暂存板；
   - 新增的 `DropDelegate.validateDrop(info:)` 与 `dropEntered` / `dropUpdated` **同步检查** `info.hasItemsConforming(to: [EntryDrag.tokenType])`；命中则直接返回 `false` / `.cancel`，绝不点亮「松手加入」或「打开新归档」遮罩。
2. **跨应用拖拽的窗口激活**：
   - 用户从访达拖文件到未激活的 rrzip 窗口松手时，若触发同名冲突弹窗或错误提示，必须在 `NSAlert.runModal()` 前调用 `NSApp.activate(ignoringOtherApps: true)`（并令当前窗口置前），避免弹窗躲在访达后面导致用户以为「松手没反应」。
3. **进行中与完成反馈**：
   - 写入开始：`isLoading = true`，状态栏显示转圈与 `正在加入 N 项…`。
   - 写入成功：调用 `loadFrame(url: archive, resetTrail: true, restorePrefix: prefix)` 刷新列表、保留当前目录并更新 `expectedIdentity` / 大小 / 修改时间；同时弹出 3 秒轻提示 `model.notice = "已加入 N 项到 \(archive.lastPathComponent)"`（因 `loadFrame` 会把 `status` 重写为条目数，必须靠 `notice` 给出明确完成反馈）。

---

## 三、技术方案与代码落点（面向实现者）

为保证核心边界全部可被 `scripts/test.sh` 自动化断言覆盖（纯 SwiftUI 视图不进入测试构建），必须将**判定与预检逻辑下沉到可测的纯 Swift 模块**，视图层只负责渲染与事件转发：

1. **新增纯逻辑文件（登记进 `scripts/sources.sh` 的 `APP_ONLY`）**：建议命名 `Sources/InPlaceAdd.swift`（或拆分合理命名，保持单职责），包含：
   - `InPlaceEditGate.decide(frame:isLocked:isEditing:isTerminating:)`：统一的可编辑性判定（格式白名单、分卷/复合排除、嵌套排除、7zz 可用性、锁定状态、文件与父目录可写性、并发/退出门禁），返回 `.allowed(sevenZipType: String)` 或具体的 `.rejected(InPlaceEditRejection)`（带面向悬停胶囊的短文案与面向 alert 的完整文案）。
   - `InPlaceAddValidator.validate(items:against:prefix:expectedIdentity:existingEntries:)`：松手后的完整前检，依次检查：
     1. 退出准入与并发互斥；
     2. `expectedIdentity` 磁盘身份复核；
     3. 归档自包含 / 软链 / 硬链接 / 祖先目录检测；
     4. 跨目录源基名冲突检测（复用 `ensureUniqueNames`）；
     5. 源目录树 `lstat` 预检（失效软链、循环软链、FIFO/socket/设备节点、子软链指向当前归档）；
     6. 同名条目冲突分类：无冲突 / 可覆盖冲突（同类型）/ 不可覆盖类型冲突（文件 ↔ 目录）。
   - `DropRoute` 判定辅助函数：区分内部令牌、首页、顶栏打开区、内容区加入态。
2. **统一 `addFiles()` 与拖入管线（`Sources/ArchiveWriter.swift`）**：
   - 抽出 `ArchiveModel.requestInPlaceAdd(_ items: [URL])`，让 `addFiles()`（文件选择面板返回后）与内容区拖入共用同一套 `InPlaceEditGate` + `InPlaceAddValidator` + 同名确认 + `performAdd` 链路，不再维护两套半截校验。
   - `ArchiveModel` 新增进程内（按规范路径 / `(st_dev, st_ino)`）或模型级正在编辑标志（如 `isEditingArchive`），与 `isLoading` 解耦或配合使用，防止并发原地写同一个包。
   - `MainToolbar.swift` / `EntryList.swift` 的 `添加文件…` / `加入文件…` 按钮同步使用 `InPlaceEditGate` 的基础可编辑判断（嵌套包或明显不可编辑格式在菜单中也禁用或给出一致提示）。
3. **补齐 `SevenZip.add`（`Sources/Archive.swift`）**：
   - 接收可选 `formatType: String?`（仅 `"zip"` / `"7z"`），对魔数识别的无后缀/改名归档显式传 `-t\(type)`，防止 7zz 误判格式；
   - 带密码写入时：ZIP 显式附带 `-mem=AES256`，7Z 显式附带 `-mhe=on`（与 `SevenZip.create` 对齐）；
   - 错误捕获接入 `looksEncrypted(message, archive: archive)` → 抛出 `ArchiveError.needsPassword`，不把密码错误当成普通工具错误吐出英文原文；
   - 提升 `ensureUniqueNames` 可见性供 `InPlaceAddValidator` 与 `SevenZip.add` 共用。
4. **Drop 视图层与同步加载修复（`Sources/ContentView.swift`、`Sources/Chrome.swift`、`Sources/EntryList.swift`、`Sources/HomeView.swift`、`Sources/EntryDrag.swift`）**：
   - 用自定义 `DropDelegate` 替换 `ContentView` 原先的单层 `.onDrop`，分别挂在 `entryList`（加入区）与外层打开区；
   - 同步修复 PR #31 遗留的 `onDrop` 延后 `loadObject` 问题（详见第七节 P0）。

---

## 四、边界条件与失败路径（逐条可执行结论）

| # | 边界场景 | 前置判定 / 触发条件 | 确定行为与用户提示 | 不可违反的不变量 |
|---|---|---|---|---|
| **1a** | **加密包已锁定** | `model.isPayloadLocked(frame.archive) == true`（点过「锁定并清除密码」） | 悬停显示禁止态「加密包已锁定，请先重新解锁」；松手/菜单直接拦截，报错：「该加密压缩包已锁定，请重新打开解锁后再添加文件。」 | **绝不允许**在无密码时对已锁定 ZIP/7Z 执行 `7zz a`（否则 ZIP 会静默混入明文条目） |
| **1b** | **打开时未输密码但包内已有加密条目**（典型场景：常规 ZIP 中央目录不加密，列目录无需密码，故 `passwords[path] == nil`） | `passwords[archive.path] == nil` 且原地写入前经快速检测（`7zz l -slt` 存在 `Encrypted = +`）发现包内含加密条目 | 拦截本次无密写入，提示：「该压缩包包含加密文件，当前未解锁。请先解压或通过密码解锁后再编辑。」（若后续支持先弹窗验密再写，须通过 `SevenZip.verify` 验证通过后方可追加） | **绝不允许**产出「部分加密 + 部分明文」或「两套不同密码」的畸形 ZIP |
| **1c** | **密码错误** | 已解锁状态下密码意外不匹配，7zz 返回加密相关错误 | `SevenZip.add` 识别 `looksEncrypted` 并抛出 `ArchiveError.needsPassword`；`performAdd` 捕获后报错「密码不正确，未修改压缩包」，不清空或损坏原包 | 失败后原包保持写入前状态，不解锁也不覆盖缓存密码 |
| **2** | **归档在打开后被外部替换 / 修改** | `frame.expectedIdentity == nil` 或 `!expectedIdentity.matches(frame.archive)`（含换 inode、同 inode 覆盖、覆盖后拨回 mtime、原文件被删/移走） | 在同名冲突弹窗**之前**与调用 `7zz` **之前**复核；不匹配直接拒绝，提示：「`\(name)` 在打开后已被外部修改或替换，请重新打开后再添加文件。」；`status = "来源已变化，未写入"` | 绝不往已经不是当前列表对应版本的磁盘文件写入任何字节 |
| **3** | **嵌套包** | `frame.isNested == true` | 悬停显示禁止态「嵌套包为临时副本，不可原地添加」；松手与 `addFiles()` 一律拦截，沿用现有文案：「嵌套包里的内容来自外层包的临时副本，改动不会保存。\n请先把内层包导出，再单独打开编辑。」 | 绝不修改 `scratch` 下的内层临时副本 |
| **4** | **目标格式 7zz 不能原地更新 / 文件只读** | 不满足白名单：`split == nil && compound == nil && (ext ∈ {"zip", "7z"} \|\| (source == .magic && format.id ∈ {"zip", "7zip"}))`；或 `SevenZip.isAvailable == false`；或目标归档/其所在目录不可写 | 悬停显示禁止态与具体原因（如「`RAR` 不支持原地添加」「分卷压缩包不支持原地添加」「当前压缩包为只读」）；松手/菜单直接拦截并提示「仅支持对可写的非分卷 ZIP / 7Z 执行原地添加」。注：`.apk` / `.jar` / `.aar` 含签名，不列入默认后缀白名单 | 不启动 7zz，不吐出原始英文工具错误；不破坏 `.apk`/`.jar` 签名 |
| **5a** | **同名条目冲突（同类型）** | 目标 `prefix` 下直接子项存在同名文件（拖入文件）或同名目录（拖入目录） | 激活窗口后弹现有风格 `NSAlert`：「有 N 个同名项目」「继续会覆盖压缩包里的同名项目：\n`<前 5 项>`」，按钮「覆盖」/「取消」；点取消零写入，点覆盖继续执行 `performAdd` | 复用现有确认交互，不做静默覆盖 |
| **5b** | **同名类型冲突（文件 ↔ 目录）** | 包内 `prefix` 下已有文件 `foo` 而拖入目录 `foo/`，或包内已有目录 `foo/` 而拖入文件 `foo` | **直接拒绝**，不提供「覆盖」按钮；提示：「压缩包中已存在同名的文件夹/文件『`foo`』，无法直接覆盖，请先删除原条目或改名后再添加。」 | 杜绝 7zz 报错或在同一路径写出文件+目录双条目的损坏归档 |
| **5c** | **单次拖入内跨目录重名** | 拖入列表中不同来源目录出现同名项（大小写不敏感，如 `/a/x.txt` 与 `/b/x.txt`） | 前置拦截（复用 `ensureUniqueNames`），提示两个冲突路径，让用户分批或改名后再拖 | 杜绝 `prefix != ""` 时 staging 软链静默互相覆盖丢文件 |
| **6a** | **目录树展开与隐藏文件** | 拖入普通文件夹（可含多级子目录、空目录、中文名、隐藏文件如 `.env` / `.gitignore`） | 保留被拖目录顶层名称，递归写入全部内容到 `prefix/<目录名>/...`；保留空目录与隐藏文件，与 `SevenZip.create` / `addFiles()` 行为完全一致；目录内若含压缩包按普通文件原样存入 | 不静默丢弃用户文件，不破坏目录结构 |
| **6b** | **软链与特殊文件** | 拖入源自身或目录树内含 POSIX 符号链接、FIFO/socket/设备节点 | 写入前用 `lstat` 递归预检（记录已访问 `(dev, ino)` 防环）：① **失效软链**（目标不存在）→ 整批拒绝并指明路径；② **循环软链** → 整批拒绝防死循环；③ **FIFO / socket / 设备节点** → 整批拒绝防 7zz 永久阻塞；④ **有效软链** → 沿用 `SevenZip.add` 现有语义跟随写入目标实际内容（不加 `-snl`，避免破坏 `prefix` staging 及确保产物通过 `ArchivePathGuard` 解压校验）；⑤ **Finder 替身（Alias）** → 视为普通文件原样存入 | 绝不挂死 7zz，绝不向包内写入会触发 `ArchivePathGuard` 拒解的越界软链 |
| **7** | **拖入当前打开的归档本身（含变体）** | 任一拖入项满足以下之一：① 规范路径或 `(st_dev, st_ino)` 等于当前归档（涵盖同文件、指向当前包的软链、硬链接）；② 是当前归档的祖先目录；③ 目录内软链指向当前归档或其祖先目录 | **整批拒绝**（多选混入时也不悄悄剔除后继续），提示：「不能把当前打开的压缩包『`X.zip`』或其所在文件夹加入它自己。」 | 绝不允许 7zz 边读边写自身导致包损坏或递归膨胀 |
| **8a** | **写入期间退出（⌘Q）** | `performAdd` 正在执行（已在 `FormalWriteLedger` 同步登记 `.inPlaceEdit`） | 沿用既有退出协调「只等不杀」：弹窗告知正在原地修改压缩包，无论选「等待完成后退出」还是「取消任务并退出」，都等 7zz 自然写完并注销账本后再退出；退出等待期间新拖入被 `FormalWriteGate` 直接拒绝 | 绝不 `terminate`/`SIGKILL` 正在原地改包的 7zz |
| **8b** | **写入期间关闭窗口（⌘W）** | `performAdd` 执行中用户关窗 | 后台 `SevenZip.add` 继续完成至安全收尾，完成后因 `windowClosed == true` 跳过 `loadFrame`，`defer` 正常调用 `FormalWriteLedger.shared.end(token)`；关窗期间按 ⌘Q 仍受进程级账本保护 | 关窗不中断原地写、不泄漏账本计数 |
| **8c** | **写入期间取消 / 并发拖入** | 冲突弹窗阶段取消 vs 7zz 已启动后 | 弹窗阶段点「取消」立即中止、零写入；7zz 启动后**不提供**中途强杀取消；写入进行中（`isEditing`）禁止再次拖入或触发 `addFiles()` / `deleteSelection()`（悬停显示「正在修改压缩包，请稍候」，松手提示等待当前写入完成） | 绝不允许两个 7zz 进程并发修改同一个压缩包 |

---

## 五、验收标准

### 5.1 自动化断言（`Tests/`）

- 测试基线规则：当前 `scripts/check-tests.sh` 的 `minimum` 为 **1602**；实现完成后必须**只增不减**并同步上调 `minimum`（发版时再对齐 `README.md`）。
- 建议在 `Tests/DragTests.swift` 或新增独立测试组 `Tests/InPlaceAddTests.swift`（若新增需在 `Tests/main.swift` 注册）中覆盖以下断言，**每项都必须走真实文件系统与真实 `7zz` 校验，不做只测 mock 的空壳**：

| 分组 | 必须覆盖的断言用例 |
|---|---|
| **可编辑性门禁（`InPlaceEditGate`）** | `.zip` / `.7z` / 魔数识别的改名 zip 与 7z 通过；`.rar` / `.dmg` / `.tar` / `.tar.gz` / `.zipx` / `.zip.001` / `.7z.001` / `.apk` / 嵌套包 / 只读文件 / 只读目录 / 锁定态 / 正在编辑态 / 退出中状态 全部精确返回对应拒绝原因 |
| **自包含与祖先拦截** | 拖入自身路径、指向自身的软链、同 inode 硬链接、直接父目录、多级祖先目录、目录内含指向自身的软链、多选混入自身 → 全部整批拦截且原包字节完全未变 |
| **目录树、隐藏文件与软链预检** | 含多级子目录 + 空目录 + 中文名 + `.env` 的目录分别加入根目录与 `prefix: "子目录/"` 后，`SevenZip.list` 验证路径齐全且内容一致；失效软链、循环软链、`mkfifo` 命名管道均前置拦截不挂死；有效软链解引用写入内容且产出包通过 `ArchiveService.validateExtraction`；跨目录同名文件前置拦截 |
| **冲突分类与覆盖** | 无冲突直接通过；文件↔文件与目录↔目录归为可覆盖冲突，覆盖后内容更新为新字节；文件↔目录与目录↔文件归为不可覆盖类型冲突并拒绝 |
| **加密与锁定** | 加密 ZIP（AES-256）与头加密 7Z（`-mhe=on`）已解锁时添加文件 → 刷新后用原密码 `SevenZip.verify` 与解压通过，且无密码时不能明文读出新条目（7Z 仍保持头加密）；`lockCurrent()` 后添加被拦截；打开未输密码但含加密条目的 ZIP 被拦截 |
| **外部替换身份校验** | 打开后替换同路径文件（新 inode），以及同 inode 覆盖并拨回 `mtime` → 添加均被拦截，磁盘新文件字节原样未改；正常添加成功后 `expectedIdentity` 刷新，可连续二次添加与拖出 |
| **并发与退出保护** | 写入进行中二次触发被拒；`FormalWriteLedger` 处于 `.waiting` / `.cancelling` 时添加被拒且不启动 7zz；写入中触发退出协调与关窗后归档仍通过 `SevenZip.verify` 且账本归零 |
| **内部拖拽与 PR #31 收口** | 带 `EntryDrag.tokenType` 的内部拖拽不触发加入/打开；`onDrop` 在回调返回前同步发起 provider 加载；`PayloadCache.close()` 立即释放全部挂起 waiter 并终止在途子进程；临时解压超时自动中止并清理暂存目录 |

### 5.2 真机手动验收清单

必须使用 `./build.sh` 产出的 `build/rrzip.app`，在真实 macOS 桌面与访达之间用真实指针完成以下 12 项拖拽验收：

| # | 前置条件 | 真实拖拽动作 | 期望结果 |
|---|---|---|---|
| M1 | 简化模式（720×520）打开 `demo.zip` 根目录 | 从访达拖入单个 `.txt` 文件悬停在列表区并松手 | 悬停显示品牌虚线框与 `松手加入 demo.zip` + 顶栏提示小字；松手后列表刷新出现该文件、底部出 3 秒轻提示，校验完整性通过 |
| M2 | 进入 `demo.zip` 的 `docs/` 子目录 | 从访达多选 1 个图片 + 1 个含子目录和中文名的文件夹拖入列表区 | 悬停显示 `松手加入 demo.zip → docs/`；松手写入 `docs/<图片>` 与 `docs/<文件夹>/...`，刷新后停留在 `docs/` 不跳回根目录 |
| M3 | 完整模式切换列表 / 图标 / 分栏三种视图及进入一个空目录 | 在每种视图下各拖入 1 个文件 | 四种视图（含空目录态）均正常高亮并加入当前目录 |
| M4 | 打开 `demo.zip`（含 `note.txt`） | ① 从 rrzip 把 `note.txt` 拖到桌面；② 修改桌面 `note.txt` 内容；③ 拖回 rrzip 列表区 | rrzip 自动前置并弹出「有 1 个同名项目」确认窗；点「取消」原包内容不变；重拖点「覆盖」后预览显示新内容 |
| M5 | 打开 `demo.zip`，处于搜索态（搜索词过滤出部分条目） | 拖入外部文件到列表区 | 悬停明确写出实际落点目录，松手写入该目录并刷新可见 |
| M6 | 已打开 `a.zip` | 从访达把 `b.zip` 拖到**顶部工具栏或面包屑区** | 仅顶栏/打开区高亮 `松开以打开新归档`；松手切换到 `b.zip`，`a.zip` 文件大小与修改时间未变 |
| M7 | 已打开 `a.zip` | 从访达把 `b.zip` 拖到**列表区** | 列表区高亮 `松手加入 a.zip`；松手后 `b.zip` 作为内嵌条目加入 `a.zip`，双击可嵌套展开 |
| M8 | 分别打开 `.rar`、`.tar.gz`、嵌套包内层、以及点击「锁定」后的加密 `.7z` | 拖入外部文件悬停在列表区并松手 | 光标显示禁止态、覆盖层呈中性色并写出对应原因；松手不改任何文件 |
| M9 | 打开桌面上的 `demo.zip` | 分别把 `demo.zip` 本身、以及包含它的桌面文件夹拖入列表区 | 明确提示不能把当前包或其所在文件夹加入自身，原包未变动 |
| M10 | 打开 `demo.zip` 并展开暂存条 | 从列表拖出一个条目在列表区内晃动，分别拖到暂存条、列表空白处和访达 | 拖过列表区时**绝不闪烁**「松手加入」遮罩；松到暂存条正常入暂存；松到列表空白处无反应；松到访达正常导出 |
| M11 | 无归档首页状态 | 拖普通文件到快速压缩区、拖 `.zip` 到首页空白区、多选 `.zip` 拖到首页 | 与 v2.16.0 行为完全一致，无回归 |
| M12 | 打开 `demo.zip`，拖入一个约 200 MB 目录触发耗时写入；同时在浅色 / 深色与 560×420 最小窗口下观察 | 写入期间按 ⌘Q 选「等待完成后退出」；并核对最小窗口悬停浮标 | 退出弹窗明确提示原地编辑，等写完后自动退出，重开校验通过；最小窗口浅深色下遮罩与文案无裁切溢出 |

### 5.3 门禁标准

提交与交付前以下三条必须全绿，零警告：
```bash
./scripts/check-targets.sh
./scripts/check-tests.sh
./build.sh && ./scripts/verify-bundle.sh
```

---

## 六、不做的事（明确划界）

为避免 PR 再次膨胀，以下需求明确**不在 v2.17.0 范围内**：

1. **不做目录行级投放与侧栏目录树行级投放**：拖到列表里的某一行文件夹或左侧目录树某节点不会定向投进该子目录，也不做弹簧展开（spring-loaded folder）；统一落点为当前层 `frame.prefix`。
2. **不做 MacPacker 式内容区双区遮罩**：不按指针坐标在列表区内分流双热区。
3. **不做原地编辑撤销（⌘Z）与原地编辑中途取消**：不引入「整包复制 → 临时更新 → 原子替换」的整包拷贝架构，维持 7zz 原地写入与退出「只等不杀」。
4. **不做只读/非原地格式的模拟编辑**：不通过「全量解压再重新打包」来支持 `tar` / `tar.gz` / `rar` / `dmg` / 分卷包的拖入添加。
5. **不做包内条目拖拽移动或重命名**：从列表拖出仍只用于导出到访达和进暂存区，拖回本包列表保持忽略。
6. **不做非本地文件拖入**：不处理浏览器链接、邮件附件虚拟承诺或富文本拖入，只接收本地文件 URL（`public.file-url`）。
7. **不做「拖入压缩包时弹窗二选一（打开还是加入）」**：保持流式拖拽不打断，靠区域分工 + 悬停提示区分。
8. **不改动 CLI `--add`、访达右键扩展（`FinderSync`）与 Quick Look（`ArchivePreview`）**。

---

## 七、工程待办（来自 PR #31 复审遗留）

PR #31 复审确认留待后续跟进的 4 项工程债，按风险与 2.17.0 耦合度排定优先级如下：

| 优先级 | 待办项 | 排期结论 | 理由 |
|---|---|---|---|
| **P0** | `ContentView` / `HomeView` 的 `onDrop` 在投放闭包返回后才 `loadObject` | **随 2.17.0 主功能同批修复** | 2.17.0 本身重构 `ContentView` 拖放链路；不修会直接造成新拖入功能在真实 macOS 拖放会话结束后偶发取不到 URL（吞拖放） |
| **P1** | `PayloadCache.close()` 不立即结束在途回调、解压无超时 | **纳入 2.17.0 同期独立提交** | 关窗时 `payloadWaiters` 挂起直到子进程自然退出，大文件或损坏包会导致悬垂 continuation 与僵尸进程；改动集中在 `PayloadCache.swift`，风险可控、可完整单测 |
| **P2** | `.unverified(UUID)` 槽在 `stat` 失败时重复解压与临时占用 | **2.17.0 末尾顺手收口（或 2.17.1）** | 仅在 `stat` 失败的边缘场景触发；但修法小且干净（对 `ENOENT`/`EACCES` 直接 fail-fast，其余仅做在途去重且用完即退休目录） |
| **P2（延后）** | 导出过程不可取消 | **延后至 v2.18.0 单独排期** | 涉及共享 waiter 的取消引用计数、`copyfile(3)` 分块可取消拷贝以及与 `NSFilePromiseProvider` / `TaskCard` 的交互联动，改动面大，硬塞进 2.17.0 会导致 PR 膨胀 |

### 各待办项详细落点与验收要求

#### 7.1 [P0] `onDrop` 返回前同步启动 provider 读取
- **根因**：`ContentView.handleDrop`（`Sources/ContentView.swift:228-241`）与 `HomeView.handleQuickDrop`（`Sources/HomeView.swift:266-304`）均先同步 `return true`，再在 `Task { @MainActor in ... }` 内异步调用 `EntryDrag.externalFileURLs(from:)` → `provider.loadObject` / `loadDataRepresentation`。`performDrop` 返回后系统可能已释放底层拖拽会话上下文。
- **改法**：
  - 在 `EntryDrag` 中新增同步启动接口（例如 `extractExternalFileURLs(from providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) -> Bool`）：
    1. 在 `performDrop` 返回**之前**同步遍历 `providers`：
       - 若 `provider.hasItemConformingToTypeIdentifier(tokenPasteboardType.rawValue)`，同步发起令牌读取以确认内部拖拽（或结合会话活跃标记），绝不提前兑现文件承诺；
       - 其余外部 provider，在返回**之前**同步调用 `loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier)`（或 `loadObject(ofClass: URL.self)`），由回调汇总结果后切回 `@MainActor` 执行回调。
    2. `ContentView`（加入区与打开区）与 `HomeView.quickSection` 统一改调该同步启动接口；无任何有效外部 provider 时直接返回 `false`。
- **验收**：自动化单测验证所有外部 provider 的加载调用均在 `performDrop` 返回之前同步发起，而不是推迟到后续 runloop/Task。

#### 7.2 [P1] `PayloadCache.close()` 立即结束在途回调 + 解压超时
- **根因**：`PayloadCache.close()`（`Sources/PayloadCache.swift:183-188`）仅清除了 `payloadCache` 与 `payloadOwners`，未排空 `payloadWaiters`，且临时解压未向 `TaskRegistry` 登记 `jobID`、无超时限制。
- **改法**：
  1. 每次临时解压分配独立 `jobID = UUID()`，在 `TaskRegistry.claim(jobID)` 后传入 `Tar.extract` / `SevenZip.extract`，并在 `PayloadCache` 内跟踪 `inFlightJobs: [PendingKey: UUID]`，`defer` 中 `TaskRegistry.release(jobID)` 并移除映射；
  2. `PayloadCache.close()` 中：
     - 立即取出全部 `payloadWaiters` 并逐条回调 `waiter.completion(nil, .closed)`；
     - 遍历 `inFlightJobs` 调用 `TaskRegistry.cancel(jobID)` 终止在途解压子进程，并清空映射；
     - 立即退休所有未完成目录。
  3. 增加可配置超时 `extractionTimeout: TimeInterval = 60`（测试可注入短值）：解压启动时挂一个超时任务，超时后调用 `TaskRegistry.cancel(jobID)`、将对应 waiter 以 `.extractionFailed`（或新增 `.timedOut`）放走，并退休临时目录。
- **验收**：单测构造阻塞中的临时解压，分别验证 ① 调用 `close()` 后 waiter 在毫秒级内立刻收到 `.closed` 且子进程被终止；② 超时触发后 waiter 立即返回失败、子进程终止且 `scratch` 不残留临时目录。

#### 7.3 [P2] `.unverified(UUID)` 退化槽去重与 fail-fast
- **根因**：`PayloadCache.swift:336-344` 中 `SourceIdentity.capture(frame.archive)` 返回 `nil` 时，每次请求都走新的 `.unverified(UUID())`，并发请求无法合并且会创建多份无用 `freshScratch()` 目录。
- **改法**：
  1. 区分 `stat` 失败原因：文件不存在（`ENOENT`）或无权限（`EACCES`）时直接回调 `(nil, .sourceChanged)`，不创建临时目录、不启动解压；
  2. 若确有特殊文件系统导致 `stat` 不可用但需兜底，将退化槽键收口为 `.unverified(archivePath: String, entry: String, isDirectory: Bool)`，仅用于合并**同一时刻的在途 waiter**，结果**绝不写入 `payloadCache`**，且交付完当批 waiter 后立即 `retireDirectory(destination)`，不留存盘占用。
- **验收**：单测模拟已删除文件或无权限路径连续并发请求，确认零次解压启动、零新增 `scratch` 目录，全部立即收到失败回调。

#### 7.4 [延后至 v2.18.0] 导出过程可取消
- 暂不在 2.17.0 实施；7.2 为 `PayloadCache` 接入 `TaskRegistry` 的 `jobID` 后，已为 2.18.0 做好底层铺垫。2.18.0 届时需补齐：共享 waiter 的取消计数（全部 waiter 取消才杀底层解压进程）、`EntryDrag.Promise` 的可取消拷贝（替换 `FileManager.copyItem`）以及长时导出进度反馈。

---

## 八、实施拆分建议与风险评估

### 8.1 建议提交拆分（约 2.5–3.5 人日，4–5 个小提交）

| 顺序 | 提交建议 | 主要变更 | 预估工作量 |
|---|---|---|---|
| 1 | `fix(drop): performDrop 返回前同步发起 provider URL 加载` | `EntryDrag.swift`、`ContentView.swift`、`HomeView.swift` + 单测（PR #31 P0） | 0.3 人日 |
| 2 | `feat(edit): 抽出原地添加门禁、预检逻辑并补齐 7zz 加密/格式参数` | `Sources/InPlaceAdd.swift`（登记 `APP_ONLY`）、`Archive.swift`、`ArchiveWriter.swift` + 完整单测 | 1.0 人日 |
| 3 | `feat(ui): 内容区拖入加入当前压缩包与分区悬停高亮` | `ContentView.swift`、`Chrome.swift`、`EntryList.swift`、`MainToolbar.swift` | 0.8 人日 |
| 4 | `fix(cache): PayloadCache 关闭立即释放 waiter、接入取消与超时` | `PayloadCache.swift`（含可选 `.unverified` 收口）+ 单测（PR #31 P1/P2） | 0.6 人日 |
| 5 | 真机 12 项拖拽手动验收、基线上调与发版收尾 | `scripts/check-tests.sh`（及发版阶段对齐 `build.sh` / `RELEASE_NOTES.md` / `README.md`） | 0.5 人日 |

### 8.2 最大风险点与缓解措施

1. **加密 ZIP / 7Z 原地写入的密码一致性（最高风险）**：
   - *风险*：常规 ZIP 打开列目录不需要密码，`passwords[path]` 为 `nil`；直接调 `7zz a` 会把新文件以明文写进加密 ZIP，或因漏传 `-mem=AES256` / `-mhe=on` 导致加密强度降级、7Z 破坏加密头。
   - *缓解*：同时拦截 `isPayloadLocked` 与「无密码但包内含加密条目」，并在 `SevenZip.add` 补齐加密参数；自动化测试必须验证「加入后无密码无法读出新条目、原密码可完整校验」。
2. **SwiftUI 多层嵌套 `DropDelegate` 交互与内部拖拽冲突（高体验风险）**：
   - *风险*：`HSplitView`、三视图（尤其 `columnsView` 与 `emptyFolder`）、`stashBar`、`HomeView.quickSection` 嵌套时，容易出现 `isTargeted` 粘滞不消、内部拖出触发「松手加入」遮罩闪烁、或外层拦截内层 drop。
   - *缓解*：所有 `DropDelegate` 统一同步拦截 `EntryDrag.tokenType`；在 `dropExited` 与 `performDrop` 两端都显式复位高亮状态；必须完成 5.2 全部 12 项真机指针拖拽验收。
3. **`SevenZip.add` 软链 staging 机制与异常文件系统条目冲突（中工程风险）**：
   - *风险*：`prefix != ""` 时 `SevenZip.add` 靠临时目录软链工作，盲目加 `-snl` 会直接破坏子目录添加；反之拖入失效软链、循环软链、FIFO 或当前归档自身/祖先目录会导致 7zz 失败、挂死或损坏原包。
   - *缓解*：写入前通过 `InPlaceAddValidator` 走 `lstat` 一次性预检，拦截所有高危文件系统对象与自包含路径，绝不改坏 `prefix` staging 机制。
