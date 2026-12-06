// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
//  InPlaceAdd.swift
//  rrzip
//
//  原地添加的两道纯逻辑：门禁（这个包现在能不能改）与预检（这批东西能不能加）。
//
//  两道都不碰模型、不起子进程：输入是调用方取好的快照，结论是可比较的枚举，
//  测试直接构造输入逐条断言。菜单、悬停胶囊（拖入投放区）与 ArchiveWriter 的
//  addFiles / performAdd 共用这一套，不再各写半截判断。
//
//  这里只管「要不要拦」；加密参数、同名覆盖这些真正动手的事在 SevenZip.add 与
//  performAdd 里。引擎层（SevenZip.add）自己还会再拦一遍加密与重名，因为 CLI 也直接调它。
//

import Darwin
import Foundation

// MARK: - 门禁

/// 门禁的输入：`ArchiveModel.Frame` 与进程状态在这一刻的快照。
struct InPlaceEditContext: Equatable {
    var archive: URL
    /// 打开时识别出的格式（后缀或魔数）
    var detection: FormatDetection?
    /// 嵌套包：内容来自外层包的临时副本，改了也不会保存
    var isNested: Bool
    /// 列表产生那一刻的磁盘身份。nil = 连「还是同一个文件」都证明不了
    var expectedIdentity: PayloadCache.SourceIdentity?
    /// 点过「锁定并清除密码」
    var isLocked: Bool
    /// 手里有这个包的密码（解锁过）
    var hasPassword: Bool
    /// 包里有加密条目。调用方探测过就传探测结果；没探测传 false——
    /// 真没密码时引擎层 `SevenZip.add` 还会拦，绝不会被静默写进明文
    var containsEncryptedEntries: Bool
    /// 另一次原地写正在进行
    var isEditing: Bool
    /// 退出协调的写入准入
    var writeGate: FormalWriteGate
    /// 7zz 可用
    var engineAvailable: Bool
}

/// 原地编辑的可编辑性判定：格式白名单、嵌套排除、引擎、只读、锁定、身份、并发与
/// 退出门禁，一次说清。返回可比较的结论，被拒的原因带三套文案：悬停胶囊的短句、
/// alert 的完整句、状态栏。
enum InPlaceEditGate {
    enum Decision: Equatable {
        /// 可以改。`sevenZipType` 是 7zz 的类型名（"zip" / "7z"），交给 `SevenZip.add`
        case allowed(sevenZipType: String)
        case rejected(Rejection)
    }

    enum Rejection: Equatable {
        case nested
        /// 7zz 不能原地更新的格式，带面向用户的显示名（RAR / TAR.GZ / 分卷压缩包…）
        case unsupportedFormat(String)
        /// 没有后缀：7zz `a` 对无后缀的已有归档不会原地更新，而是另建一个 `.7z`
        /// （实测 26.05），原包不动却报告成功。带包名。
        case noExtension(String)
        case engineUnavailable
        /// 归档或其所在目录不可写
        case readOnly
        /// 加密包已锁定
        case locked
        /// 包里有加密条目，但没有密码
        case encryptedWithoutPassword
        /// 打开后被外部替换或修改，带包名
        case sourceChanged(String)
        /// 另一次原地写正在进行
        case busy
        /// 退出流程已接管
        case terminating

        /// 悬停胶囊 / 状态栏的短文案
        var reason: String {
            switch self {
            case .nested: return "嵌套包为临时副本，不可原地添加"
            case .unsupportedFormat(let label): return "\(label)\(label.allSatisfy(\.isASCII) ? " " : "")不支持原地添加"
            case .noExtension: return "没有后缀的归档，7-Zip 无法原地添加"
            case .engineUnavailable: return "7-Zip 引擎不可用，无法原地添加"
            case .readOnly: return "当前压缩包为只读，无法添加"
            case .locked: return "加密包已锁定，请先重新解锁"
            case .encryptedWithoutPassword: return "压缩包包含加密文件，请先解锁"
            case .sourceChanged: return "压缩包已被替换，请重新打开"
            case .busy: return "正在修改压缩包，请稍候"
            case .terminating: return "正在退出，不再接受写入"
            }
        }

        /// alert 的完整文案
        var message: String {
            switch self {
            case .nested:
                return "嵌套包里的内容来自外层包的临时副本，改动不会保存。\n请先把内层包导出，再单独打开编辑。"
            case .unsupportedFormat(let label):
                return "仅支持对可写的非分卷 ZIP / 7Z 执行原地添加。\n\(label) 不能原地修改。"
            case .noExtension(let name):
                return "7-Zip 只能原地更新带后缀的归档，\(name) 没有后缀。\n请先改成 .zip 或 .7z 再添加文件。"
            case .engineUnavailable:
                return ArchiveError.engineUnavailable.localizedDescription
            case .readOnly:
                return "当前压缩包或其所在文件夹为只读，无法原地添加文件。"
            case .locked:
                return "该加密压缩包已锁定，请重新打开解锁后再添加文件。"
            case .encryptedWithoutPassword:
                return "该压缩包包含加密文件，当前未解锁。请先解压或通过密码解锁后再编辑。"
            case .sourceChanged(let name):
                return "\(name) 在打开后已被外部修改或替换，请重新打开后再添加文件。"
            case .busy:
                return "正在修改压缩包，请等当前写入完成后再添加文件。"
            case .terminating:
                return "正在退出，不再接受新的写入操作。"
            }
        }

        /// 状态栏文案
        var status: String {
            switch self {
            case .nested: return "嵌套包不可添加"
            case .unsupportedFormat(let label): return "\(label)\(label.allSatisfy(\.isASCII) ? " " : "")不支持原地添加"
            case .noExtension: return "没有后缀，未写入"
            case .engineUnavailable: return "7-Zip 引擎不可用，未写入"
            case .readOnly: return "压缩包为只读，未写入"
            case .locked: return "加密包已锁定，未写入"
            case .encryptedWithoutPassword: return "加密包未解锁，未写入"
            case .sourceChanged: return "来源已变化，未写入"
            case .busy: return "正在修改压缩包，未写入"
            case .terminating: return "正在退出，未执行新的写入"
            }
        }
    }

    /// 后缀白名单只有 zip / 7z。jar / apk / aar 虽然也是 zip，但带签名，改了就废；
    /// tar 系只读（bsdtar 不做原地更新），rar / dmg 7zz 只能解不能改。
    static let editableExtensions: Set<String> = ["zip", "7z"]
    /// 改过名的包按魔数认：只有这两种能原地更新
    static let editableMagicFormats: Set<String> = ["zip", "7zip"]

    /// 有没有后缀。7zz `a` 对**没有后缀**的已有归档不会原地更新：实测（26.05）它会另建
    /// 一个 `.7z`，原包不动。所以没有后缀的包一律不接，哪怕魔数认得出是 zip / 7z。
    static func hasExtension(_ context: InPlaceEditContext) -> Bool {
        !context.archive.pathExtension.isEmpty
    }

    /// 判定。顺序：嵌套 → 格式 → 引擎 → 正在写 → 退出 → 只读 → 锁定 → 加密未解锁 → 身份。
    /// 前面的结论更根本（嵌套包连格式都谈不上）；身份校验要读盘，放最后。
    ///
    /// `verifyIdentity: false` 给拖入悬停用：`dropUpdated` 光标每动一下都会重算，
    /// 而身份复核要采样 128 KiB 做摘要；松手之后的 `performAdd` 仍跑完整门禁。
    static func decide(_ context: InPlaceEditContext, verifyIdentity: Bool = true) -> Decision {
        if context.isNested { return .rejected(.nested) }
        if let rejection = formatRejection(context) { return .rejected(rejection) }
        guard context.engineAvailable else { return .rejected(.engineUnavailable) }
        if context.isEditing { return .rejected(.busy) }
        guard context.writeGate.acceptsWrites else { return .rejected(.terminating) }
        if !isWritable(context.archive) { return .rejected(.readOnly) }
        if context.isLocked { return .rejected(.locked) }
        if context.containsEncryptedEntries, !context.hasPassword { return .rejected(.encryptedWithoutPassword) }
        // 列表是那个文件版本解出来的：身份取不到、或磁盘上已经不是它，就一个字节都不能写
        if verifyIdentity {
            guard let identity = context.expectedIdentity, identity.matches(context.archive) else {
                return .rejected(.sourceChanged(context.archive.lastPathComponent))
            }
        }
        return .allowed(sevenZipType: sevenZipType(context) ?? "zip")
    }

    /// 格式这一关：分卷、复合后缀、白名单之外的后缀与魔数都不行。
    /// 返回 nil 表示格式可编辑。
    static func formatRejection(_ context: InPlaceEditContext) -> Rejection? {
        if context.detection != nil, !hasExtension(context) {
            // 没后缀的归档连 7zz 都不肯原地更新（会另建 .7z），比「格式不支持」更贴切，单独说
            return .noExtension(context.archive.lastPathComponent)
        }
        guard isEditableFormat(context) else {
            return .unsupportedFormat(formatLabel(context))
        }
        return nil
    }

    /// `split == nil && compound == nil && (ext ∈ {zip, 7z} || (source == .magic && format.id ∈ {zip, 7zip}))`
    static func isEditableFormat(_ context: InPlaceEditContext) -> Bool {
        guard hasExtension(context),
              let detection = context.detection, detection.split == nil, detection.compound == nil else {
            return false
        }
        let ext = context.archive.pathExtension.lowercased()
        if editableExtensions.contains(ext) { return true }
        return detection.source == .magic && editableMagicFormats.contains(detection.format.id)
    }

    /// 悬停胶囊里显示的格式名（RAR / TAR.GZ / DMG / 分卷压缩包）：分卷单独说，复合后缀按
    /// 文件自己的后缀拼，后缀认出来的用后缀，只有魔数认出来的才用格式目录的显示名
    static func formatLabel(_ context: InPlaceEditContext) -> String {
        guard let detection = context.detection else { return "这个文件" }
        if detection.split != nil { return "分卷压缩包" }
        let ext = context.archive.pathExtension.uppercased()
        if detection.compound != nil {
            let inner = context.archive.deletingPathExtension().pathExtension.uppercased()
            return inner.isEmpty ? ext : "\(inner).\(ext)"
        }
        if detection.source == .fileExtension, !ext.isEmpty { return ext }
        return detection.displayName
    }

    /// 7zz 原地更新时用的类型名；改过名的包靠魔数也认得出来
    static func sevenZipType(_ context: InPlaceEditContext) -> String? {
        guard let detection = context.detection else { return nil }
        if detection.format.id == "7zip" { return "7z" }
        if detection.format.id == "zip" { return "zip" }
        return nil
    }

    /// 归档本身与所在目录都要能写：7zz 更新是「写临时包再换名」，目录不可写就换不了
    static func isWritable(_ archive: URL) -> Bool {
        guard access(archive.path, W_OK) == 0 else { return false }
        let folder = archive.deletingLastPathComponent().path
        return access(folder, W_OK) == 0
    }
}

// MARK: - 同名冲突

/// 落点 `prefix` 下的直接子项里，与拖入项同名的（PRD §4 5a / 5b）：
/// - 同类型（文件↔文件、目录↔目录）→ 可覆盖，交给既有的「覆盖 / 取消」确认；
/// - 文件↔目录 → 不能覆盖：7zz 会在同一路径写出文件 + 目录两条，或直接报错把包弄坏。
///
/// 只看基名、区分大小写，与 7zz 入包的命名一致。拖入项是不是目录按磁盘上的实际类型算
///（`public.file-url` 的数据表示不保留目录标记）。
enum InPlaceAddConflict: Equatable {
    case none
    /// 可覆盖的同名项基名
    case overwritable([String])
    /// 文件 ↔ 目录，不能覆盖，带基名
    case typeConflict(String)

    static func classify(items: [URL], existing: [ArchiveEntry]) -> InPlaceAddConflict {
        var existingByName: [String: ArchiveEntry] = [:]
        existingByName.reserveCapacity(existing.count)
        for entry in existing {
            let name = entry.name
            if existingByName[name] == nil { existingByName[name] = entry }
        }
        var overwritable: [String] = []
        var seenOverwritable = Set<String>()
        for item in items {
            let name = item.lastPathComponent
            guard let entry = existingByName[name] else { continue }
            var isDirectory: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory)
            // 类型对不上直接拒绝，不等其余项看完：这一批无论如何都加不进去
            if entry.isDirectory != isDirectory.boolValue { return .typeConflict(name) }
            if seenOverwritable.insert(name).inserted { overwritable.append(name) }
        }
        return overwritable.isEmpty ? .none : .overwritable(overwritable)
    }
}

// MARK: - 预检

/// 松手 / 面板确认之后的预检：一次性 `lstat` 走完这批东西，拦下会让 7zz 失败、
/// 挂死、递归膨胀或把包写坏的情况。
///
/// 整批拒绝：多选里混进一个就都不加，不悄悄剔除后继续——用户得知道哪一项有问题。
/// 有效软链沿用 `SevenZip.add` 的既有语义（跟随写入目标内容，不加 `-snl`，
/// 否则子目录添加的软链 staging 会被破坏）。
enum InPlaceAddPreflight {
    enum Failure: LocalizedError, Equatable {
        /// 要加的东西在磁盘上已经没有
        case missing(String)
        /// 软链的目标不存在
        case danglingSymlink(String)
        /// 软链成环（a → b → a）
        case symlinkLoop(String)
        /// FIFO / socket / 设备节点：7zz 会永久阻塞或读出垃圾
        case specialFile(String, kind: String)
        /// 当前归档本身（同文件、硬链接、指向它的软链）
        case containsArchive(String)
        /// 当前归档的祖先目录（或指向它的软链）：加进去等于让 7zz 边读边写自己
        case ancestorOfArchive(String)

        var errorDescription: String? { message }

        var message: String {
            switch self {
            case .missing(let path):
                return "找不到要加入的项目：\n\(path)"
            case .danglingSymlink(let path):
                return "有失效的符号链接（目标不存在），无法加入：\n\(path)"
            case .symlinkLoop(let path):
                return "有循环的符号链接，无法加入：\n\(path)"
            case .specialFile(let path, let kind):
                return "包含不能打包的特殊文件（\(kind)），无法加入：\n\(path)"
            case .containsArchive(let path), .ancestorOfArchive(let path):
                return "不能把当前打开的压缩包或其所在文件夹加入它自己：\n\(path)"
            }
        }
    }

    /// 设备号 + inode：同一个文件的唯一标识（硬链接也认得出来）
    private struct FileIdentity: Hashable {
        let device: UInt64
        let inode: UInt64

        init(_ info: stat) {
            device = UInt64(bitPattern: Int64(info.st_dev))
            inode = UInt64(info.st_ino)
        }
    }

    /// 走一遍这批东西。`prefix` 在这里就先验：逃逸的落点连 7zz 都不该见到。
    static func validate(items: [URL], archive: URL, prefix: String) throws {
        try ArchivePathGuard.validateRelative(prefix, allowEmpty: true)
        // 跨目录同名：7zz 按基名入包，根目录下会直接报错，子目录下会在 staging 里
        // 静默互相覆盖丢文件。先拦成人话。
        try SevenZip.ensureUniqueNames(items)
        guard !items.isEmpty else { return }

        var walker = Walker(archive: archive)
        for item in items {
            try walker.walk(item)
        }
    }

    private struct Walker {
        /// 归档的真实身份与规范路径；归档自己不存在时都是 nil（那就没什么可「自包含」）
        let archiveIdentity: FileIdentity?
        let archivePath: String?
        /// 走过的目录（按身份）：软链绕回来的目录不走第二遍，也不会成环
        var visited: Set<FileIdentity> = []

        init(archive: URL) {
            var info = stat()
            if stat(archive.path, &info) == 0 {
                archiveIdentity = FileIdentity(info)
            } else {
                archiveIdentity = nil
            }
            archivePath = Self.canonical(archive.path)
        }

        mutating func walk(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw Failure.missing(url.path) }
            let kind = info.st_mode & mode_t(S_IFMT)
            switch kind {
            case mode_t(S_IFREG):
                if let archiveIdentity, FileIdentity(info) == archiveIdentity {
                    throw Failure.containsArchive(url.path)
                }
            case mode_t(S_IFDIR):
                try checkAncestry(url.path, canonical: Self.canonical(url.path))
                let identity = FileIdentity(info)
                guard !visited.contains(identity) else { return }
                visited.insert(identity)
                for child in Self.children(of: url) {
                    try walk(child)
                }
            case mode_t(S_IFLNK):
                // stat 跟完整条链：成环报 ELOOP，目标不在报 ENOENT
                var target = stat()
                guard stat(url.path, &target) == 0 else {
                    let code = errno
                    if code == ELOOP { throw Failure.symlinkLoop(url.path) }
                    throw Failure.danglingSymlink(url.path)
                }
                if let archiveIdentity, FileIdentity(target) == archiveIdentity {
                    throw Failure.containsArchive(url.path)
                }
                let targetKind = target.st_mode & mode_t(S_IFMT)
                if targetKind == mode_t(S_IFDIR) {
                    // 指向目录：7zz 会跟进去递归，所以祖先判定与遍历都按目标算
                    guard let canonical = Self.canonical(url.path) else { throw Failure.missing(url.path) }
                    try checkAncestry(url.path, canonical: canonical)
                    let identity = FileIdentity(target)
                    guard !visited.contains(identity) else { return }
                    visited.insert(identity)
                    for child in Self.children(of: URL(fileURLWithPath: canonical, isDirectory: true)) {
                        try walk(child)
                    }
                } else if let kind = specialKind(targetKind) {
                    throw Failure.specialFile(url.path, kind: kind)
                }
            default:
                if let kind = specialKind(kind) {
                    throw Failure.specialFile(url.path, kind: kind)
                }
                throw Failure.specialFile(url.path, kind: "未知文件类型")
            }
        }

        /// 归档是不是就在这个目录里（它是归档的祖先）。软链指向祖先目录也算。
        private func checkAncestry(_ path: String, canonical: String?) throws {
            guard let archivePath, let canonical else { return }
            if canonical == archivePath {
                throw Failure.containsArchive(path)
            }
            if archivePath.hasPrefix(canonical + "/") {
                throw Failure.ancestorOfArchive(path)
            }
        }

        /// 目录的直接子项。按名字拼回父路径，不用 `contentsOfDirectory(at:)` 给的 URL：
        /// 它会把 /var 解成 /private/var，报错时用户看到的路径就对不上他拖进来的那个
        private static func children(of directory: URL) -> [URL] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.sorted() ?? []
            return names.map { directory.appendingPathComponent($0) }
        }

        /// `realpath(3)`：整条软链链都解掉后的规范路径；解不了（失效 / 成环）为 nil
        private static func canonical(_ path: String) -> String? {
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            guard realpath(path, &buffer) != nil else { return nil }
            return String(cString: buffer)
        }

        private func specialKind(_ kind: mode_t) -> String? {
            switch kind {
            case mode_t(S_IFIFO): return "FIFO"
            case mode_t(S_IFSOCK): return "socket"
            case mode_t(S_IFCHR), mode_t(S_IFBLK): return "设备"
            default: return nil
            }
        }
    }
}
