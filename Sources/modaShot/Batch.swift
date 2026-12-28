import AppKit
import ModaDesign
import SwiftUI
import UniformTypeIdentifiers

struct FrozenRegion {
    static let limit = 6
    let frame: FrozenFrame
    let display: CGDirectDisplayID
    let box: CGRect
    let scale: CGFloat
    let edits: Edits?
    let application: String?

    static func prepare(_ regions: [Self], name: String, in directory: URL) async throws -> [SavedShot] {
        // 多区域裁切和 PNG 编码离开主线程，确认后界面不会被最多六张图卡住。
        let work = Task.detached(priority: .userInitiated) {
            try prepareFiles(regions, name: name, in: directory)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static func prepareFiles(_ regions: [Self], name: String, in directory: URL) throws -> [SavedShot] {
        var files: [URL] = []
        do {
            return try regions.map { region in
                try Task.checkCancellation()
                let id = UUID()
                let url = directory.appendingPathComponent(id.uuidString + ".png")
                files.append(url)
                return try autoreleasepool {
                    let image = try region.frame.cropped(to: region.box)
                    try Artwork.write(image, to: url)
                    return SavedShot(id: id, name: name, date: Date(), size: CGSize(width: image.width, height: image.height),
                        scale: region.scale, bytes: try ExportSize.bytes(url), sourceApp: region.application)
                }
            }
        } catch {
            for url in files { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    static func intentPaths(for items: [SavedShot], regions: [FrozenRegion], in directory: URL) async throws -> [String] {
        var paths: [String] = []
        paths.reserveCapacity(items.count)
        for (item, region) in zip(items, regions) {
            let rawFile = directory.appendingPathComponent(item.id.uuidString + ".png")
            if let edits = region.edits, !edits.marks.isEmpty {
                let rendered = try await Task.detached(priority: .userInitiated) {
                    var art = Artwork(try Artwork.load(rawFile))
                    art.edits = edits
                    return try ImageActions.transferFile(art, name: item.name, in: directory, type: .png, scale: 1)
                }.value
                paths.append(rendered.path)
            } else {
                paths.append(rawFile.path)
            }
        }
        return paths
    }
}

enum JoinLayout: String, CaseIterable {
    case vertical = "纵向拼接"
    case horizontal = "横向拼接"
    case grid = "网格拼接"
}

struct JoinOptions {
    var layout: JoinLayout = .vertical
    var spacing = 0
    var numbered = false

    // 每列取最大宽度，每行取最大高度。编号在独立的上边距中，避免遮住截图。
    func frames(for images: [BatchImage]) -> [CGRect] {
        guard !images.isEmpty else { return [] }
        let columns: Int
        switch layout {
        case .horizontal: columns = images.count
        case .vertical: columns = 1
        case .grid: columns = Int(ceil(sqrt(Double(images.count))))
        }
        let gap = CGFloat(spacing)
        let header: CGFloat = numbered ? 34 : 0
        var widths = [CGFloat](repeating: 0, count: columns)
        var heights = [CGFloat](repeating: 0, count: (images.count + columns - 1) / columns)
        for (index, image) in images.enumerated() {
            let column = index % columns, row = index / columns
            widths[column] = max(widths[column], image.size.width, numbered ? 34 : 0)
            heights[row] = max(heights[row], image.size.height + header)
        }
        return images.enumerated().map { index, image in
            let column = index % columns, row = index / columns
            let x = widths.prefix(column).reduce(0, +) + CGFloat(column) * gap
            let y = heights.prefix(row).reduce(0, +) + CGFloat(row) * gap + header
            return CGRect(origin: CGPoint(x: x, y: y), size: image.size)
        }
    }
}

struct BatchImage: Identifiable {
    let id: UUID
    // 仅展示或拼接时，窗口关闭就可以释放中间文件。拖出或复制的文件保留至退出。
    final class Transfer {
        let losslessURL: URL
        let url: URL
        var handedOff = false
        init(_ png: URL, type: UTType = .png) {
            losslessURL = png
            url = type == .png ? png : png.deletingPathExtension().appendingPathExtension(for: type)
        }
        deinit {
            if !handedOff {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            } else if losslessURL != url {
                try? FileManager.default.removeItem(at: losslessURL)
            }
        }
    }
    let transfer: Transfer
    var url: URL { transfer.url }
    let thumbnail: CGImage
    let size: CGSize
    var selected: Bool

    static func prepare(id: UUID, art: Artwork, name: String, scale: CGFloat, folder: URL, selected: Bool,
        type: UTType = .png) throws -> Self {
        let file = try ImageActions.transferFile(art, name: name, in: folder, type: .png, scale: scale)
        let size = art.edits.output.size
        return try prepare(id: id, file: file, size: CGSize(width: max(1, (size.width / scale).rounded()),
            height: max(1, (size.height / scale).rounded())), selected: selected, type: type)
    }

    @MainActor static func prepare(_ entry: Recent, oneX: Bool, folder: URL, selected: Bool,
        type: UTType = .png) async throws -> Self {
        guard let photo = entry.screenshot else { throw ShotError(tr("没有可用的截图。")) }
        let scale = oneX ? entry.scale : 1
        let id = entry.id, name = entry.name
        let size = photo.originalSize
        if scale == 1 && photo.archived && photo.edits == Edits(crop: CGRect(origin: .zero, size: size)) {
            // 复用归档的无损成图，交付副本与原图隔离。
            let source = photo.file
            return try await Task.detached {
                let file = try ImageActions.transferFile(name: name, in: folder, type: .png) { url in
                    try FileManager.default.copyItem(at: source, to: url)
                }
                return try prepare(id: id, file: file, size: size, selected: selected, type: type)
            }.value
        }
        let art = try await photo.artwork()
        return try await Task.detached {
            try prepare(id: id, art: art, name: name, scale: scale, folder: folder, selected: selected, type: type)
        }.value
    }

    private static func prepare(id: UUID, file: URL, size: CGSize, selected: Bool, type: UTType) throws -> Self {
        let transfer = Transfer(file, type: type)
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
            let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 220,
            ] as CFDictionary) else { throw ShotError(tr("无法生成图片。")) }
        // 拖出、复制与保存共用预先编码的文件，拼接和对比继续读取无损成图。
        if type != .png {
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ShotError(tr("无法生成图片。")) }
            try Artwork.write(image, to: transfer.url, type: type)
        }
        return Self(id: id, transfer: transfer, thumbnail: thumb, size: size, selected: selected)
    }

    func filename(at position: Int) -> String { "\(position + 1) - " + url.lastPathComponent }

    // 交付时按当前排序生成文件名。重新排序不会改写已经放到剪贴板上的路径。
    static func orderedFiles(_ images: [Self]) throws -> [NSURL] {
        let files = try images.enumerated().map { position, image in
            let target = image.url.deletingLastPathComponent().appendingPathComponent(image.filename(at: position))
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.linkItem(at: image.url, to: target)
            }
            return target as NSURL
        }
        for image in images { image.transfer.handedOff = true }
        return files
    }

    static func save(_ images: [Self], to folder: URL) async throws -> URL {
        try ExportFolder.write(in: folder, name: "modaShot") { staging in
            for (index, image) in images.enumerated() {
                try Task.checkCancellation()
                try FileManager.default.copyItem(at: image.url, to: staging.appendingPathComponent(image.filename(at: index)))
            }
        }
    }
}

enum ExportFolder {
    static func write(in folder: URL, name: String, body: (URL) throws -> Void) throws -> URL {
        let manager = FileManager.default
        let staging = folder.appendingPathComponent(".modaShot-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        try body(staging)
        try Task.checkCancellation()
        var number = 1
        while true {
            let candidate = number == 1 ? name : "\(name) (\(number))"
            let destination = folder.appendingPathComponent(candidate, isDirectory: true)
            if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            let code = errno
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            number += 1
        }
    }

}

extension BatchImage {
    static func join(_ images: [Self], options: JoinOptions) throws -> CGImage {
        let frames = options.frames(for: images)
        let width = frames.map { max($0.maxX, $0.minX + (options.numbered ? 34 : 0)) }.max() ?? 0
        let height = frames.map(\.maxY).max() ?? 0
        let colorSpace = images.lazy.compactMap { $0.thumbnail.colorSpace }.first(where: \.isWideGamutRGB)
            ?? images.first?.thumbnail.colorSpace
        guard images.count >= 2, max(width, height) <= 60000, width * height <= 64_000_000,
            let g = Artwork.bitmap(Int(width), Int(height), colorSpace: colorSpace) else { throw ShotError(tr("拼接尺寸过大，请减少图片数量。")) }
        g.setFillColor(NSColor.white.cgColor)
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        g.translateBy(x: 0, y: height)
        g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        for (index, image) in images.enumerated() {
            try Task.checkCancellation()
            let frame = frames[index]
            try autoreleasepool {
                let part = try Artwork.load(image.transfer.losslessURL)
                g.drawUpright(part, in: frame)
            }
            if options.numbered {
                let badge = CGRect(x: frame.minX + 4, y: frame.minY - 30, width: 26, height: 26)
                g.setFillColor(NSColor(hex: 0x363b54).cgColor)
                g.fillEllipse(in: badge)
                let text = NSAttributedString(string: String(index + 1), attributes: [
                    .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white])
                text.draw(at: badge.center.offset(-text.size().width / 2, -text.size().height / 2))
            }
        }
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }
}

extension Studio {
    var batchCandidates: [Recent] { Array(history.filter { $0.screenshot != nil }.prefix(FrozenRegion.limit).reversed()) }

    func showBatch(group: [Recent]? = nil) {
        let entries = group ?? batchCandidates
        guard let latest = entries.last else { return }
        if group != nil { batchWindow?.close() }
        if let batchWindow {
            presentWindow(batchWindow)
            return
        }
        finishOpenEdits()
        let selected = group != nil ? Set(entries.map(\.id)) : Set(previews.map { $0.entry.id }).intersection(entries.map(\.id))
        let view = BatchView(entries: entries, selectedIDs: selected.isEmpty ? [latest.id] : selected,
            type: settings.format.type, oneX: settings.output.saveAtOne, directory: sessionURL)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view.appLocale()))
        window.styleMask = [.titled, .closable]
        window.title = tr("批量处理截图…").replacingOccurrences(of: "…", with: "")
        window.isReleasedWhenClosed = false
        window.delegate = self
        batchWindow = window
        window.center()
        presentWindow(window)
    }
}

private struct BatchView: View {
    let entries: [Recent]
    let selectedIDs: Set<UUID>
    let type: UTType
    let oneX: Bool
    let directory: URL
    @ViewState private var images: [BatchImage] = []
    @ViewState private var status = ""
    @ViewState private var options = JoinOptions()
    @ViewState private var busy = true
    @ViewState private var operation: Task<Void, Never>?
    private var selected: [BatchImage] { images.filter(\.selected) }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(tr("最近 %ld 张截图", busy ? entries.count : images.count)).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                else if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                if selected.count == 2 {
                    Button(tr("双图对比"), systemImage: "rectangle.split.2x1") {
                        Studio.shared.compare(selected.map(\.transfer.losslessURL), retaining: selected)
                    }
                }
                Button(tr("全选")) { for i in images.indices { images[i].selected = true } }
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { index, item in
                        HStack(spacing: 12) {
                            Toggle(item.url.lastPathComponent, isOn: Binding(
                                get: { item.selected }, set: { images[index].selected = $0; status = "" }
                            )).labelsHidden().toggleStyle(.checkbox)
                            Image(decorative: item.thumbnail, scale: 1).resizable().scaledToFit().frame(width: 96, height: 54)
                            Text(item.filename(at: index)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button { images.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                                .disabled(index == 0).help(tr("上移")).accessibilityLabel(tr("上移"))
                            Button { images.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }
                                .disabled(index == images.count - 1).help(tr("下移")).accessibilityLabel(tr("下移"))
                        }.padding(10).background(item.selected ? Theme.accent.opacity(0.08) : Theme.card,
                            in: RoundedRectangle(cornerRadius: 12))
                            .contextMenu {
                                Button(tr("从本次批量处理中移除")) {
                                    images.removeAll { $0.id == item.id }
                                    status = ""
                                }.disabled(images.count <= 1)
                            }
                    }
                }
            }
            if images.count > 1 {
                HStack(spacing: 12) {
                    ModaMenuPicker(tr("布局"), selection: $options.layout, options: JoinLayout.allCases) { tr($0.rawValue) }
                    Text(tr("间距"))
                    ModaMenuPicker(tr("间距"), selection: $options.spacing, options: [0, 4, 8, 16, 24, 32, 48, 64]) { "\($0) px" }
                    Toggle(tr("自动编号"), isOn: $options.numbered)
                    Spacer()
                    Button(tr("拼接并编辑")) { join() }
                }.disabled(selected.count < 2)
                Divider()
            }
            HStack(spacing: 12) {
                Text(tr("拖出 %ld 张", selected.count)).foregroundStyle(Theme.accent)
                    .padding(8).overlay(BatchDrag(items: busy ? [] : selected)).opacity(selected.isEmpty ? 0.45 : 1)
                Spacer()
                Button(tr("保存到文件夹…")) { save() }.disabled(selected.isEmpty)
                Button(tr("复制文件")) {
                    do {
                        try ClipboardRequest().write(BatchImage.orderedFiles(selected))
                        status = tr("已复制，临时文件保留至退出")
                    } catch { status = error.localizedDescription }
                }.disabled(selected.isEmpty).buttonStyle(.borderedProminent).tint(Theme.accentFill)
            }
        }.disabled(busy).padding(18).frame(width: 630, height: min(620, 182 + CGFloat(entries.count) * 80))
            .background(Color(nsColor: Theme.workspace)).tint(Theme.accent)
            .onDisappear { operation?.cancel() }
            .task {
                defer { busy = false }
                do {
                    for entry in entries {
                        try Task.checkCancellation()
                        let item = try await BatchImage.prepare(entry, oneX: oneX, folder: directory,
                            selected: selectedIDs.contains(entry.id), type: type)
                        try Task.checkCancellation()
                        images.append(item)
                    }
                } catch { status = error.localizedDescription }
            }
    }

    private func save() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let chosen = selected
        busy = true
        Studio.shared.batchSaves += 1
        operation = Task {
            defer {
                Studio.shared.batchSaves -= 1
                busy = false
                operation = nil
            }
            do {
                let destination = try await BatchImage.save(chosen, to: folder)
                status = tr("已保存 %@", destination.lastPathComponent)
            } catch { status = error.localizedDescription }
        }
    }

    private func join() {
        let options = options
        let chosen = selected
        busy = true
        operation = Task {
            defer {
                busy = false
                operation = nil
            }
            do {
                let task = Task.detached { try BatchImage.join(chosen, options: options) }
                let image = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                try Task.checkCancellation()
                Studio.shared.batchWindow?.close()
                Studio.shared.openResult(Artwork(image), scale: 1)
            } catch is CancellationError { return }
            catch { status = error.localizedDescription }
        }
    }
}

private struct BatchDrag: NSViewRepresentable {
    let items: [BatchImage]
    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ view: Source, context: Context) { view.items = items }

    final class Source: NSView, NSDraggingSource {
        var items: [BatchImage] = []
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            guard !items.isEmpty else { return }
            let location = convert(event.locationInWindow, from: nil)
            let urls: [NSURL]
            do { urls = try BatchImage.orderedFiles(items) }
            catch {
                Studio.shared.error(error)
                return
            }
            let files = zip(items, urls).map { image, url in
                let item = NSDraggingItem(pasteboardWriter: url)
                item.setDraggingFrame(CGRect(x: location.x - 32, y: location.y - 18, width: 64, height: 36),
                    contents: image.thumbnail)
                return item
            }
            beginDraggingSession(with: files, event: event, source: self).draggingFormation = .pile
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    }
}
