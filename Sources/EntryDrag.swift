// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import UniformTypeIdentifiers

/// 条目拖拽的对外表示与内部识别。
///
/// 对外只给「文件」这一种东西：`public.file-url` 的 URL 数据（访达读的那份，
/// 同步交付）加 `public.item` 的文件表示（懒加载，`loadFileRepresentation` 的
/// 消费方用）。内部来源信息**一个字节都不进 provider**——以前把
/// 「包 + 包内路径」以 `com.rrzip.entry`（声明 conforms to `public.data`）
/// 挂在 provider 上，访达读到那份载荷就直接把它当文件内容落盘（55 字节的
/// `包路径\x1F条目\x1F大小`），目录则什么都没有。可见性（`.ownProcess`）
/// 在拖拽暂存板路径上拦不住跨进程读取，所以唯一的出路是压根不注册。
enum EntryDrag {
    /// 一条正在拖拽的条目。只存在进程内的注册表里，不进 provider。
    struct DraggedEntry {
        let archive: URL
        let path: String
        let size: Int64
    }

    /// 一次拖拽会话的登记表：载荷 URL 路径 → 条目来源。
    ///
    /// 键用「预测的载荷落点」：provider 创建时把同一个 URL 交给了访达，
    /// drop 侧从 provider 读回这个 URL 就能对上号。同一时刻一个进程只有
    /// 一条拖拽会话，所以新一轮 onDrag 开始时旧账整表作废。
    @MainActor private static var dragRegistry: [String: DraggedEntry] = [:]

    /// 拖拽开始：登记这一条（同时宣告上一条会话结束了）
    @MainActor static func beginDrag(_ entry: DraggedEntry, payloadURL: URL) {
        dragRegistry = [payloadURL.path: entry]
    }

    /// drop 侧识别：这个 URL 是不是本进程刚拖出去的载荷位置。
    /// 外部文件（访达拖进来的）不会指向我们的暂存目录，自然对不上。
    @MainActor static func draggedEntry(forPayloadAt url: URL) -> DraggedEntry? {
        dragRegistry[url.path]
    }

    /// 装配 provider。解压由 `loadFile` 注入，便于测试只验类型与交付。
    ///
    /// - `payloadURL`：预测的载荷落点。访达读 `public.file-url` 的 URL 数据，
    ///   而拖拽会话在开始时就把注册的表示解析进暂存板——异步完成的文件
    ///   表示赶不上这班车（真机表现：拖出去没反应）。所以这份 URL 数据必须
    ///   同步交付；解压本身由 `provider(for:)` 的预热和 `loadFile` 按需触发，
    ///   文件在落盘前就位即可。取不到可预测落点（来源身份缺失）时不注册，
    ///   宁可这次拖不出去，也不能给一个错误的地址。
    /// - 文件表示挂在 `public.item` 上：`loadFileRepresentation` 的消费方
    ///   （应用内、测试）拿到解出来的真文件/真目录。它不与
    ///   `public.file-url` 的数据表示抢同一个类型——同一类型注册两份时
    ///   后注册的会把先注册的顶掉（实测），分开挂两边的消费方才都成立。
    static func makeProvider(
        name: String,
        payloadURL: URL?,
        loadFile: @escaping @Sendable (@escaping @Sendable (URL?, Error?) -> Void) -> Void
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        // 访达按这个名字处理重名（「说明 2.txt」），和列表里看到的一致
        provider.suggestedName = name

        if let payloadURL {
            let urlData = payloadURL.dataRepresentation
            provider.registerDataRepresentation(
                forTypeIdentifier: UTType.fileURL.identifier,
                visibility: .all
            ) { completion in
                completion(urlData, nil)
                return nil
            }
        }

        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.item.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            loadFile { url, error in
                if let url {
                    completion(url, false, nil)
                } else {
                    completion(nil, false, error ?? ArchiveError.tool("导出失败"))
                }
            }
            return nil
        }
        return provider
    }

    @MainActor
    static func provider(for entry: ArchiveEntry, model: ArchiveModel) -> NSItemProvider {
        // 来源帧与当时的密码在创建时就绑定。访达来要文件是以后的事：
        // 那会儿可能已经换了另一个归档（同名文件就变成别的包里的内容），
        // 或者加密包已经锁定（拿旧密码导出就是明文泄漏）。
        let source = model.makePayloadSource()

        // 访达的 URL 此刻就得交出去。载荷落点由来源键决定（同一来源同一
        // 条目永远落同一个目录），请求真正发起时用的也是这个名字。
        let payloadURL = source.flatMap { model.predictedPayloadURL(for: entry, source: $0) }

        if let source, let payloadURL {
            beginDrag(DraggedEntry(archive: source.frame.archive, path: entry.path,
                                   size: entry.size),
                      payloadURL: payloadURL)

            // 预热：解压现在就开始。访达只拿 URL 去拷贝，文件不提前备好，
            // 松手那一刻路径上就什么都没有。失败必须说话：访达那边只会
            // 静默——这正是「拖了个寂寞」没有提示的老路。
            model.payloadURL(for: entry, source: source) { url, failure in
                if url == nil, let failure {
                    model.noteExportFailure(failure, entry: entry)
                }
            }
        }

        return makeProvider(name: entry.name, payloadURL: payloadURL) { done in
            Task { @MainActor in
                guard let source else {
                    done(nil, ArchiveError.tool("导出 \(entry.name) 失败：没有打开的归档"))
                    return
                }
                model.payloadURL(for: entry, source: source) { url, failure in
                    if let url {
                        done(url, nil)
                    } else {
                        // 不能在应用里静默失败：访达那边只会看到「拖了个寂寞」
                        if let failure { model.noteExportFailure(failure, entry: entry) }
                        done(nil, ArchiveError.tool("导出 \(entry.name) 失败"))
                    }
                }
            }
        }
    }
}
