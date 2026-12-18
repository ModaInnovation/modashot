import AppKit
import SwiftUI

struct BatchImage: Identifiable {
    let id: UUID
    // 仅展示或拼接时，窗口关闭就可以释放中间文件。拖出或复制的文件保留至退出。
    final class Transfer {
        let url: URL
        var handedOff = false
        init(_ url: URL) { self.url = url }
        deinit {
            if !handedOff { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        }
    }
    let transfer: Transfer
    var url: URL { transfer.url }
    let thumbnail: CGImage
    let size: CGSize
    var selected: Bool

    static func prepare(id: UUID, art: Artwork, name: String, scale: CGFloat, folder: URL, selected: Bool) throws -> Self {
        let file = try ImageActions.transferFile(art, name: name, in: folder, scale: scale)
        let transfer = Transfer(file)
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
            let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 220,
            ] as CFDictionary) else { throw ShotError(tr("无法生成图片。")) }
        let size = art.edits.output.size
        return Self(id: id, transfer: transfer, thumbnail: thumb,
            size: CGSize(width: max(1, (size.width / scale).rounded()), height: max(1, (size.height / scale).rounded())),
            selected: selected)
    }

    static func join(_ images: [Self], horizontal: Bool) throws -> CGImage {
        let width = horizontal ? images.reduce(0) { $0 + $1.size.width } : images.map(\.size.width).max() ?? 0
        let height = horizontal ? images.map(\.size.height).max() ?? 0 : images.reduce(0) { $0 + $1.size.height }
        guard images.count >= 2, max(width, height) <= 60000, width * height <= 64_000_000,
            let g = Artwork.bitmap(Int(width), Int(height)) else { throw ShotError(tr("拼接尺寸过大，请减少图片数量。")) }
        g.setFillColor(NSColor.white.cgColor)
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        g.translateBy(x: 0, y: height)
        g.scaleBy(x: 1, y: -1)
        var origin = CGPoint.zero
        for image in images {
            try Task.checkCancellation()
            try autoreleasepool {
                let part = try Artwork.load(image.url)
                g.drawUpright(part, in: CGRect(origin: origin, size: image.size))
            }
            if horizontal { origin.x += image.size.width } else { origin.y += image.size.height }
        }
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }
}

extension Studio {
    var batchCandidates: [Recent] { Array(history.filter { $0.screenshot != nil }.prefix(6).reversed()) }

    func showBatch() {
        let entries = batchCandidates
        guard entries.count > 1, let latest = entries.last else { return }
        if let batchWindow {
            NSApp.activate(ignoringOtherApps: true)
            batchWindow.makeKeyAndOrderFront(nil)
            return
        }
        finishOpenEdits()
        let selected = Set(previews.map { $0.entry.id }).intersection(entries.map(\.id))
        let view = BatchView(entries: entries, selectedIDs: selected.isEmpty ? [latest.id] : selected,
            oneX: settings.output.saveAtOne, directory: sessionURL)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view.appLocale()))
        window.styleMask = [.titled, .closable]
        window.title = tr("批量处理截图…").replacingOccurrences(of: "…", with: "")
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.appearance = NSAppearance(named: .aqua)
        batchWindow = window
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct BatchView: View {
    let entries: [Recent]
    let selectedIDs: Set<UUID>
    let oneX: Bool
    let directory: URL
    @ViewState private var images: [BatchImage] = []
    @ViewState private var status = ""
    @ViewState private var busy = true
    @ViewState private var joining: Task<Void, Never>?
    private var selected: [BatchImage] { images.filter(\.selected) }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(tr("最近 %ld 张截图", busy ? entries.count : images.count)).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                else if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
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
                            Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button { images.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                                .disabled(index == 0).help(tr("上移"))
                            Button { images.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }
                                .disabled(index == images.count - 1).help(tr("下移"))
                        }.padding(10).background(item.selected ? Theme.accent.opacity(0.08) : Color.white,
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
            HStack(spacing: 12) {
                Text(tr("拖出 %ld 张", selected.count)).foregroundStyle(Theme.accent)
                    .padding(8).overlay(BatchDrag(items: busy ? [] : selected)).opacity(selected.isEmpty ? 0.45 : 1)
                Spacer()
                Button(tr("横向拼接")) { join(horizontal: true) }.disabled(selected.count < 2)
                Button(tr("纵向拼接")) { join(horizontal: false) }.disabled(selected.count < 2)
                Button(tr("复制文件")) {
                    do {
                        try ClipboardRequest().write(selected.map { $0.url as NSURL })
                        for image in selected { image.transfer.handedOff = true }
                        status = tr("已复制，临时文件保留至退出")
                    } catch { status = error.localizedDescription }
                }.disabled(selected.isEmpty).buttonStyle(.borderedProminent)
            }
        }.disabled(busy).padding(18).frame(width: 610, height: min(620, 135 + CGFloat(entries.count) * 80))
            .background(Color(nsColor: Theme.workspace)).tint(Theme.accent).preferredColorScheme(.light)
            .onDisappear { joining?.cancel() }
            .task {
                defer { busy = false }
                do {
                    for (index, entry) in entries.enumerated() {
                        try Task.checkCancellation()
                        guard let photo = entry.screenshot else { continue }
                        let art = try await photo.artwork()
                        let scale = oneX ? entry.scale : 1
                        let name = "\(index + 1) - " + entry.name
                        let id = entry.id
                        let chosen = selectedIDs.contains(id)
                        let folder = directory
                        let item = try await Task.detached {
                            try BatchImage.prepare(id: id, art: art, name: name, scale: scale, folder: folder, selected: chosen)
                        }.value
                        images.append(item)
                    }
                } catch { status = error.localizedDescription }
            }
    }

    private func join(horizontal: Bool) {
        let chosen = selected
        busy = true
        joining = Task {
            defer {
                busy = false
                joining = nil
            }
            do {
                let image = try await Task.detached { try BatchImage.join(chosen, horizontal: horizontal) }.value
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
            let files = items.map { image in
                image.transfer.handedOff = true
                let item = NSDraggingItem(pasteboardWriter: image.url as NSURL)
                item.setDraggingFrame(CGRect(x: location.x - 32, y: location.y - 18, width: 64, height: 36),
                    contents: image.thumbnail)
                return item
            }
            beginDraggingSession(with: files, event: event, source: self).draggingFormation = .pile
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    }
}
