// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 rrzip contributors
//
import AppKit
import AVKit
import PDFKit
import SwiftUI

// 后台创建的 PDFDocument 移交给主线程后，只在主线程使用。
private struct LoadedPDF: @unchecked Sendable {
    let document: PDFDocument?
}

struct PreviewPane: View {
    var model: ArchiveModel

    @State private var shownVolume: DMGVolume?
    @State private var payload: URL?
    @State private var image: NSImage?
    @State private var text: String?
    @State private var pdf: PDFDocument?
    @State private var player: AVPlayer?
    @State private var loading = false
    /// 图片缩放：0 = 适应面板；>0 = 实际像素倍数。切换选中时复位
    @State private var zoom: CGFloat = 0
    /// 不能内联时的具体原因（过大 / 引擎不支持）
    @State private var note: String?

    /// 选中项 + 刷新令牌，重复点同一行也会重新加载
    private var previewKey: String {
        "\(model.current?.id.uuidString ?? "")|\(selectedEntry?.id ?? "none")|\(model.previewToken)"
    }

    /// 用模型里的顺序选中项，别直接取 Set.first（多选时顺序是随机的）
    private var selectedEntry: ArchiveEntry? { model.selectedEntry }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            content
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: previewKey) { await load() }
        // 面板收起来（隐藏详情栏 / 关窗）时释放对临时文件的占用
        .onDisappear { reset() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text("预览")
                .font(TypeScale.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 6)
            if let entry = selectedEntry {
                Text(entry.previewSizeText)
                    .font(TypeScale.data(10))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                if entry.isRegularFile {
                    ToolButton(symbol: "arrow.up.right.square",
                               help: "用默认程序打开（临时副本，修改不会写回）",
                               inactive: payload == nil,
                               accessibilityLabel: "用默认程序打开") {
                        if let payload { NSWorkspace.shared.open(payload) }
                    }
                    ToolButton(symbol: "square.and.arrow.down", help: "另存为…") {
                        SaveAsFlow.present(entry, model: model)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(.bar)
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(Palette.brand)
                Text("正在读取…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let entry = selectedEntry {
            VStack(spacing: 0) {
                stage(entry)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Hairline()
                meta(entry)
            }
        } else {
            emptyState
        }
    }

    // MARK: 预览舞台

    @ViewBuilder
    private func stage(_ entry: ArchiveEntry) -> some View {
        if entry.isPackage {
            VStack(spacing: Space.s) {
                EntryThumbnail(entry: entry, model: model, side: Metrics.previewPackageIcon, corner: Metrics.radiusThumb)
                Text(entry.kindDisplayName)
                    .font(TypeScale.bodySmall.weight(.medium))
                    .foregroundStyle(.secondary)
                if entry.isAppBundle, model.installation?.volume != nil, model.selection.count == 1 {
                    ListedAppActions(model: model, entry: entry, details: true).buttonStyle(.bordered)
                    Button("显示包内容") { model.activate(entry) }.buttonStyle(.borderless)
                } else {
                    Text("双击进入")
                        .font(TypeScale.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        } else if !entry.isRegularFile {
            let kind = FileKind(entry)
            placeholder(symbol: kind.symbol, tint: kind.tint, title: entry.kindDisplayName,
                        note: entry.linkTarget.map { "指向 \($0)" } ?? (entry.isDirectory ? "双击进入" : nil))
        } else if let player {
            VideoPlayer(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous))
                .padding(Space.l)
        } else if let image {
            imageStage(image)
                .overlay(alignment: .bottomTrailing) { zoomControls }
        } else if let pdf {
            PDFKitView(document: pdf)
                .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                )
                .padding(Space.l)
        } else if let text {
            ScrollView {
                Text(text)
                    .font(TypeScale.mono)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.l)
            }
            .background(Color.primary.opacity(0.02))
            .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .padding(Space.l)
        } else {
            placeholder(symbol: fallbackIcon(entry),
                        tint: FileKind(entry).tint,
                        title: note ?? "无法内联预览",
                        note: note == nil ? "按空格用快速查看打开" : "按空格用快速查看打开")
        }
    }

    // MARK: 图片缩放

    @ViewBuilder
    private func imageStage(_ image: NSImage) -> some View {
        if zoom == 0 {
            // 用 GeometryReader 拿到面板的真实宽高再 fit：
            // 光靠 maxWidth/maxHeight 的弹性约束，在分栏里会被图片的固有尺寸撑出去
            GeometryReader { proxy in
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: max(0, proxy.size.width - 2 * Space.l),
                           height: max(0, proxy.size.height - 2 * Space.l))
                    .clipShape(RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Metrics.radiusThumb, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { zoom = 1 }
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        } else {
            ScrollView([.horizontal, .vertical]) {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: image.size.width * zoom, height: image.size.height * zoom)
                    .contentShape(Rectangle())
                    .onTapGesture { zoom = 0 }
                    .padding(Space.l)
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 5) {
            Button { zoom = max(0.1, (zoom == 0 ? 1 : zoom) - 0.25) } label: {
                Image(systemName: "minus")
                    .font(.system(size: 8.5, weight: .bold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("缩小预览")

            Button { zoom = 0 } label: {
                Text(zoom == 0 ? "适应" : "\(Int(zoom * 100))%")
                    .font(TypeScale.data(9.5))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("适应面板")
            .accessibilityValue(zoom == 0 ? "适应" : "\(Int(zoom * 100))%")
            .help("回到适应面板")

            Button { zoom = min(4, (zoom == 0 ? 1 : zoom) + 0.25) } label: {
                Image(systemName: "plus")
                    .font(.system(size: 8.5, weight: .bold))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("放大预览")

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 10)

            Button { zoom = zoom == 0 ? 1 : 0 } label: {
                Text(zoom == 0 ? "1:1" : "适应")
                    .font(.system(size: 9.5, weight: .medium))
                    .frame(minWidth: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(zoom == 0 ? "按实际像素查看" : "适应面板大小")
            .help(zoom == 0 ? "按实际像素查看" : "适应面板大小")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
        .padding(16)
        .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
    }

    private func placeholder(symbol: String, tint: Color, title: String, note: String?) -> some View {
        VStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.10))
                    .frame(width: 62, height: 62)
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(tint)
            }
            Text(title)
                .font(TypeScale.bodySmall.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if let note {
                Text(note)
                    .font(TypeScale.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.045))
                    .frame(width: 62, height: 62)
                Image(systemName: "eye")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.tertiary)
            }
            Text("选中一个项目查看预览")
                .font(TypeScale.bodySmall.weight(.medium))
                .foregroundStyle(.secondary)
            Text("空格键快速查看")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 底部信息

    private func meta(_ entry: ArchiveEntry) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(entry.path)
                .font(TypeScale.mono)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)

            HStack(spacing: 5) {
                Text(entry.previewSizeText)
                    .monospacedDigit()
                Text("·")
                    .foregroundStyle(.quaternary)
                Text(entry.modified)
                Spacer(minLength: 0)
            }
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)

        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func reset() {
        zoom = 0
        // 内嵌预览会一直读这个临时文件：音视频由 AVPlayer 边播边读，
        // 而解压 worker 早就结束了——不 hold 的话，清缓存会把正在播的文件删掉。
        // 换条目、取消选中、收起面板都走这里，占用跟着释放。
        player?.pause()
        player = nil
        if let shownVolume { shownVolume.endReading() }
        else if let payload { ScratchUsage.shared.release(payload) }
        shownVolume = nil
        payload = nil; image = nil; text = nil; pdf = nil
        note = nil
    }

    private func load() async {
        // 目录或取消选中：必须把 loading 关掉，否则会一直转菊花
        guard let entry = selectedEntry, entry.isRegularFile else {
            reset()
            loading = false
            return
        }
        let token = previewKey
        reset()

        // 先按声明大小判断，超过内联上限的条目交给系统快速查看。
        if InlinePreviewLimits.skipsExtraction(entry) {
            loading = false
            note = "文件较大（\(entry.displaySize)），按空格快速查看"
            return
        }

        loading = true
        let volume = model.installation?.volume
        guard volume?.beginReading() != false else { loading = false; return }
        defer { volume?.endReading() }
        let url = await model.payloadURL(for: entry)

        // 选中项已经换了就丢弃这次结果，避免显示上一个文件
        guard !Task.isCancelled, previewKey == token else { return }

        if let url {
            let onDisk = diskSize(url)
            if InlinePreviewLimits.exceedsLimit(onDisk, for: entry.ext) {
                model.discardPayload(url)
                loading = false
                note = "文件较大（\(ByteFormatter.string(onDisk))），按空格快速查看"
                return
            }
        }

        loading = false
        guard let url else { return }
        // 登记占用再挂到界面上：此时解压 worker 已结束，
        // 只剩「界面还在用」这一条线索能挡住清缓存
        if let volume {
            guard volume.beginReading() else { return }
            shownVolume = volume
        } else { ScratchUsage.shared.hold(url) }
        payload = url

        let ext = entry.ext
        if InlinePreviewLimits.isMedia(ext) {
            player = AVPlayer(playerItem: AVPlayerItem(url: url))
            return
        }

        if InlinePreviewLimits.imageExts.contains(ext) {
            ScratchUsage.shared.beginWork(on: url.path)
            let decoded = await Task.detached(priority: .userInitiated) {
                defer { ScratchUsage.shared.endWork(on: url.path) }
                return ThumbnailStore.downsample(url: url, maxPixel: InlinePreviewLimits.imageMaxPixel,
                                                 maxSourcePixels: InlinePreviewLimits.imageMaxSourcePixels)
            }.value
            guard !Task.isCancelled, previewKey == token else { return }
            image = decoded.map { NSImage(cgImage: $0, size: .zero) }
            if decoded == nil { note = "无法在面板中预览，按空格快速查看" }
            return
        }

        switch ext {
        case "pdf":
            ScratchUsage.shared.beginWork(on: url.path)
            let document = await Task.detached(priority: .userInitiated) {
                defer { ScratchUsage.shared.endWork(on: url.path) }
                return LoadedPDF(document: PDFDocument(url: url))
            }.value
            guard !Task.isCancelled, previewKey == token else { return }
            pdf = document.document
        case "txt", "md", "json", "swift", "js", "ts", "py", "sh", "html", "css", "xml", "yml", "yaml", "log", "csv":
            let loadedText = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                guard let data = try? handle.read(upToCount: 120_000) else { return nil }
                return String(decoding: data, as: UTF8.self)
            }.value
            guard !Task.isCancelled, previewKey == token else { return }
            text = loadedText
        default:
            note = "这种格式没有内联预览"
        }
    }

    private func diskSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    private func fallbackIcon(_ entry: ArchiveEntry) -> String {
        entry.isArchive ? "shippingbox" : "doc"
    }
}

struct PDFKitView: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
        }
    }
}
