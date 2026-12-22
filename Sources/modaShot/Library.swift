import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PhotoEntry {
    let name: String
    let file: URL
    let isExample: Bool
    let isCapture: Bool
    let date: Date
    let sourceApp: String?
    let storedID: UUID?
    private let storedPreview: URL?
    private var needsPreview: Bool
    let originalSize: CGSize
    private(set) var archived = false
    private static let thumbnails: NSCache<NSUUID, CGImage> = {
        let cache = NSCache<NSUUID, CGImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 48
        return cache
    }()
    private let cache = PhotoEntry.thumbnails
    private let thumbnailKey = NSUUID()
    var edits: Edits {
        didSet { cache.removeObject(forKey: thumbnailKey) }
    }
    deinit { cache.removeObject(forKey: thumbnailKey) }
    private var loaded: CGImage?
    var scale: CGFloat = 1
    init(saved: SavedShot, url: URL, preview: URL? = nil, capture: Bool = false) {
        archived = true
        storedPreview = preview
        needsPreview = saved.previewBytes == nil
        originalSize = saved.size
        name = saved.name
        date = saved.date
        sourceApp = saved.sourceApp
        storedID = capture ? nil : saved.id
        file = url
        isExample = false
        // 跨次运行的历史不参与快捷复制和批量交付。
        isCapture = capture
        scale = saved.scale
        edits = Edits(crop: CGRect(origin: .zero, size: saved.size))
    }
    init(name: String, source: CGImage, example: Bool = false, url: URL, capture: Bool = false, sourceApp: String? = nil) {
        self.sourceApp = sourceApp
        originalSize = CGSize(width: source.width, height: source.height)
        storedPreview = nil
        needsPreview = false
        date = Date()
        storedID = nil
        self.name = name
        isExample = example
        isCapture = capture
        file = url
        loaded = source
        edits = Artwork(source, sample: example).edits
    }
    // 历史仅保留原图文件和矢量标注。写盘完成前仍可直接打开刚截的图片。
    func archive(png: Task<Data, Error>? = nil, completion: @escaping (Bool) -> Void = { _ in }) {
        guard let loaded else { return }
        if isExample {
            self.loaded = nil
            completion(false)
            return
        }
        let file = self.file
        Task { [weak self] in
            let preparePreview = self?.isCapture == true
            let task = Task.detached(priority: .utility) { () throws -> CGImage? in
                if let png {
                    let data = try await png.value
                    try data.write(to: file, options: .atomic)
                } else {
                    try Artwork.write(loaded, to: file)
                }
                guard preparePreview else { return nil }
                return try? Self.scaledPreview(Artwork(loaded), maxEdge: 400)
            }
            do {
                let thumbnail = try await task.value
                if let self, let thumbnail, self.edits == Artwork(loaded).edits {
                    self.storeThumbnail(thumbnail)
                }
                self?.loaded = nil
                self?.archived = true
                completion(true)
            } catch {
                completion(false)
                if self != nil { Studio.shared.error(error) }
            }
        }
    }
    func artwork() async throws -> Artwork {
        let image: CGImage
        if let loaded {
            image = loaded
        } else {
            let file = self.file
            image = try await Task.detached(priority: .userInitiated) { try Artwork.load(file) }.value
        }
        var art = Artwork(image)
        art.edits = edits
        return art
    }

    private nonisolated static func scaledPreview(_ art: Artwork, maxEdge: Int) throws -> CGImage {
        let size = art.edits.output.size
        return try art.render(scale: max(1, max(size.width, size.height) / CGFloat(maxEdge)))
    }

    private func storeThumbnail(_ image: CGImage) {
        cache.setObject(image, forKey: thumbnailKey, cost: image.bytesPerRow * image.height)
    }

    var archivePreview: CGImage? {
        guard edits == Edits(crop: CGRect(origin: .zero, size: originalSize)) else { return nil }
        return cache.object(forKey: thumbnailKey)
    }

    func thumbnail(maxEdge: Int, storage: HistoryStorage? = nil, limits: OutputPreferences? = nil) async throws -> CGImage {
        if maxEdge == 400, let cached = cache.object(forKey: thumbnailKey) { return cached }
        let original = loaded
        let file = file
        let snapshot = edits
        let sidecar = needsPreview ? nil : storedPreview
        let size = originalSize
        let result = try await Task.detached(priority: .utility) {
            if maxEdge == 400, let sidecar, snapshot == Edits(crop: CGRect(origin: .zero, size: size)),
                let image = try? Artwork.load(sidecar), max(image.width, image.height) <= maxEdge {
                return image
            }
            // 只有未编辑的完整截图才能直接从磁盘缩略，裁剪和遮挡必须按成图绘制。
            if original == nil, snapshot.marks.isEmpty, snapshot.border.index == 0,
                let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                let width = info[kCGImagePropertyPixelWidth] as? Int,
                let height = info[kCGImagePropertyPixelHeight] as? Int,
                snapshot.crop == CGRect(x: 0, y: 0, width: width, height: height),
                let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary) {
                return image
            }
            var art = Artwork(try original ?? Artwork.load(file))
            art.edits = snapshot
            return try Self.scaledPreview(art, maxEdge: maxEdge)
        }.value
        try Task.checkCancellation()
        guard snapshot == edits else { throw CancellationError() }
        if maxEdge == 400 { storeThumbnail(result) }
        if maxEdge == 400, needsPreview, let storage, let limits, let storedID,
            snapshot == Edits(crop: CGRect(origin: .zero, size: size)) {
            needsPreview = false
            await storage.addPreview(result, id: storedID, limits: limits)
            guard snapshot == edits else { throw CancellationError() }
        }
        return result
    }
}

@MainActor
struct Recent: Identifiable {
    enum Media {
        case image(PhotoEntry)
        case recording(Clip)
    }
    let id: UUID
    let media: Media
    init(id: UUID = UUID(), media: Media) {
        self.id = id
        self.media = media
    }
    var historyPhoto: PhotoEntry? {
        if case .image(let photo) = media, photo.isCapture || photo.storedID != nil { return photo }
        return nil
    }
    var screenshot: PhotoEntry? {
        if case .image(let photo) = media, photo.isCapture { return photo }
        return nil
    }
    var scale: CGFloat {
        if case .image(let photo) = media { return photo.scale }
        return 1
    }
    var name: String {
        switch media {
        case .image(let entry): entry.name
        case .recording(let clip): clip.name
        }
    }
    var symbol: String {
        switch media {
        case .image: "photo"
        case .recording(let clip): clip.mode.symbol
        }
    }
}

@MainActor
enum ImageActions {
    nonisolated static func save(_ art: Artwork, to destination: ExportDestination, type: UTType, scale: CGFloat = 1) async throws {
        try await MediaExport.write(to: destination.url) { temp in
            try ExportSize.writeImage(art, to: temp, type: type, scale: scale, limit: destination.byteLimit)
        }
    }
    static func autoSave(_ image: CGImage, name: String, folder: URL, type: UTType, scale: CGFloat = 1,
        png: Task<Data, Error>? = nil) async throws
    {
        try await Task.detached(priority: .utility) {
            let manager = FileManager.default
            let ext = type.preferredFilenameExtension ?? "png"
            let staging = folder.appendingPathComponent(".modaShot-" + UUID().uuidString).appendingPathExtension(
                ext)
            defer { try? manager.removeItem(at: staging) }
            if let png, type == .png, scale == 1 {
                let data = try await png.value
                try data.write(to: staging)
            } else {
                try Artwork.write(try Artwork(image).render(scale: scale), to: staging, type: type)
            }
            var number = 1
            while true {
                let path = number == 1 ? name : "\(name) (\(number))"
                let file = folder.appendingPathComponent(path).appendingPathExtension(ext)
                // 由文件系统在同一次操作中判重和改名，避免并发保存覆盖同名文件。
                let result = renamex_np(staging.path, file.path, UInt32(RENAME_EXCL))
                if result == 0 { return }
                let code = errno
                guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                number += 1
            }
        }.value
    }
    static func encodePNG(_ art: Artwork, scale: CGFloat = 1) -> Task<Data, Error> {
        Task.detached(priority: .userInitiated) {
            let image = try art.render(scale: scale)
            let data = NSMutableData()
            guard
                let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { throw ShotError(tr("无法编码图片。")) }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw ShotError(tr("无法编码图片。")) }
            return data as Data
        }
    }
    static func copy(_ art: Artwork, to pasteboard: NSPasteboard? = nil, scale: CGFloat = 1,
        request: ClipboardRequest? = nil, png: Task<Data, Error>? = nil) async throws {
        let request = request ?? ClipboardRequest(pasteboard ?? .general)
        let encoding = scale == 1 ? png : nil
        let data = try await (encoding ?? encodePNG(art, scale: scale)).value
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { throw ShotError(tr("无法编码图片。")) }
        try request.write([item])
    }
}

extension EditorModel {
    func copyImage(as format: CopyFormat = .image, close: Bool = false, pasteboard: NSPasteboard? = nil) {
        guard !busy else { return }
        canvas?.finishEditing()
        busy = true
        let snapshot = artwork
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        let scale = settings?.output.copyAtOne == true ? sourceScale : 1
        Task {
            defer { busy = false }
            do {
                try await ImageActions.deliver(snapshot, name: name, format: format, scale: scale,
                    request: request, directory: Studio.shared.sessionURL)
                if close && edits == snapshot.edits && canvas?.isEditingText != true && rangeAction == nil {
                    canvas?.window?.performClose(nil)
                } else {
                    notify(format == .image ? tr("已复制到剪贴板") : tr("已复制，临时文件保留至退出"))
                }
            } catch is CancellationError {
                return
            } catch { Studio.shared.error(error) }
        }
    }
    func save() {
        guard !busy else { return }
        canvas?.finishEditing()
        guard let destination = ExportDestination.choose(name: name, type: format) else { return }
        let snapshot = artwork
        let type = format
        busy = true
        Task {
            defer { busy = false }
            do {
                try await ImageActions.save(
                    snapshot, to: destination, type: type, scale: settings?.output.saveAtOne == true ? sourceScale : 1)
                savedEdits = snapshot.edits
                notify(tr("已保存 %@", destination.url.lastPathComponent))
            } catch { Studio.shared.error(error) }
        }
    }
}

// 长图整张缩进浮窗只剩一条细线，改为铺满短边，沿长边滚动查看。
enum LongImage {
    static func axis(_ size: CGSize) -> Axis? {
        if size.height > size.width * 2.5 { return .vertical }
        if size.width > size.height * 4 { return .horizontal }
        return nil
    }

    // 分块缩小，避免单张图层超过显卡的尺寸上限。
    static func tiles(_ image: CGImage, axis: Axis, cross: Int) -> [CGImage] {
        let vertical = axis == .vertical
        let length = vertical ? image.height : image.width
        let scale = min(1, CGFloat(cross) / CGFloat(vertical ? image.width : image.height))
        let step = max(1, Int(2048 / scale))
        return stride(from: 0, to: length, by: step).compactMap { start in
            autoreleasepool {
                let count = min(step, length - start)
                let box = vertical ? CGRect(x: 0, y: start, width: image.width, height: count)
                    : CGRect(x: start, y: 0, width: count, height: image.height)
                guard let part = image.cropping(to: box), let g = Artwork.bitmap(
                    max(1, Int((box.width * scale).rounded())), max(1, Int((box.height * scale).rounded()))) else { return nil }
                g.interpolationQuality = .high
                g.draw(part, in: CGRect(x: 0, y: 0, width: g.width, height: g.height))
                return g.makeImage()
            }
        }
    }
}

@MainActor
final class PreviewCard: NSObject, ObservableObject {
    enum Result: String {
        case copied = "已复制"
        case saved = "已保存"
        case empty = "未识别到内容"
    }

    let entry: Recent
    let image: CGImage
    let size: CGSize
    let alwaysShowTools: Bool
    private let onLeft: Bool
    private let duration: Int
    private let dismissAfterAction: Bool
    let saveType: UTType
    let copyScale: CGFloat
    let saveScale: CGFloat
    var closeAll: (() -> Void)?
    @Published private(set) var hovering = false
    @Published private(set) var working = false
    @Published private(set) var notice: Result?
    let longAxis: Axis?
    @Published private(set) var tiles: [CGImage] = []
    private(set) var panel: NSPanel?
    private var timer: Task<Void, Never>?
    private var feedback: Task<Void, Never>?
    var onClose: (() -> Void)?

    init(_ entry: Recent, image: CGImage, settings: ScreenshotSettings) {
        self.entry = entry
        self.image = image
        onLeft = settings.onLeft
        duration = settings.duration
        alwaysShowTools = settings.alwaysShowTools
        dismissAfterAction = settings.dismissAfterAction
        saveType = settings.format.type
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let factor: CGFloat = settings.output.previewSize == 0 ? 0.75 : settings.output.previewSize == 2 ? 1.3 : 1
        let scale = factor * min(264 / width, 216 / height)
        longAxis = LongImage.axis(CGSize(width: width, height: height))
        copyScale = settings.output.copyAtOne ? entry.scale : 1
        saveScale = settings.output.saveAtOne ? entry.scale : 1
        switch longAxis {
        case .vertical: size = CGSize(width: (200 * factor).rounded(), height: (300 * factor).rounded())
        case .horizontal: size = CGSize(width: (264 * factor).rounded(), height: (110 * factor).rounded())
        default:
            // 极窄的截图也要为操作栏留出一个按钮的宽度。
            let previewWidth = max(86, (width * scale).rounded())
            let minimumHeight: CGFloat = previewWidth < 150 ? 178 : 64
            size = CGSize(width: previewWidth, height: max(minimumHeight, (height * scale).rounded()))
        }
        super.init()
        if let longAxis {
            let cross = Int(longAxis == .vertical ? size.width : size.height) * 2
            Task { [weak self] in
                let tiles = await Task.detached(priority: .userInitiated) {
                    LongImage.tiles(image, axis: longAxis, cross: cross)
                }.value
                self?.tiles = tiles
            }
        }
    }

    func dragProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let image = image
        let scale = saveScale
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let output = try Artwork(image).render(scale: scale)
                    let data = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
                    done(data, data == nil ? ShotError(tr("无法生成拖出的图片。")) : nil)
                } catch { done(nil, error) }
            }
            return nil
        }
        return provider
    }
    func show(_ screen: NSScreen) {
        let r = screen.visibleFrame
        let point = CGPoint(x: onLeft ? r.minX + 20 : r.maxX - size.width - 20, y: r.minY + 20)
        let window = floatingPanel(PreviewView(card: self), size: size, origin: point)
        panel = window
        // 截图后焦点会回到原应用。非激活浮窗也要收到指针进出事件。
        window.contentView?.addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        hovering = window.frame.contains(NSEvent.mouseLocation)
        schedule()
    }

    @objc func mouseEntered(_ event: NSEvent) {
        hovering = true
        schedule()
    }

    @objc func mouseExited(_ event: NSEvent) {
        hovering = false
        schedule()
    }

    func close() {
        timer?.cancel()
        feedback?.cancel()
        panel?.contentView = nil
        panel?.close()
        panel = nil
        onClose?()
        onClose = nil
    }

    private func schedule() {
        timer?.cancel()
        guard panel != nil, !hovering, !working, duration > 0 else { return }
        timer = Task { [weak self, duration] in
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled { self?.close() }
        }
    }

    func confirm(_ result: Result) {
        guard panel != nil else { return }
        feedback?.cancel()
        notice = result
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1250))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func edit() {
        close()
        Studio.shared.reopen(entry)
    }
    func pin() {
        guard let screen = panel?.screen ?? NSScreen.main else { return }
        Studio.shared.showPin(image, on: screen)
        close()
    }
    func scan(qr: Bool, pasteboard: NSPasteboard = .general) {
        guard !working else { return }
        working = true
        notice = nil
        timer?.cancel()
        let request = ClipboardRequest(pasteboard)
        let image = image
        Task {
            defer {
                working = false
                schedule()
            }
            do {
                let text = try await Task.detached(priority: .userInitiated) {
                    try TextScan.content(image, qr: qr)
                }.value
                guard panel != nil else { return }
                guard !text.isEmpty else {
                    confirm(.empty)
                    return
                }
                try request.write([text as NSString])
                if dismissAfterAction { close() } else { confirm(.copied) }
            } catch is CancellationError { return }
            catch { Studio.shared.error(error) }
        }
    }
    func action(copy: Bool, pasteboard: NSPasteboard? = nil, format: CopyFormat = .image) {
        guard !working else { return }
        working = true
        notice = nil
        timer?.cancel()
        let art = Artwork(image)
        let request = copy ? ClipboardRequest(pasteboard ?? .general) : nil
        Task {
            defer {
                working = false
                schedule()
            }
            do {
                if let request {
                    try await ImageActions.deliver(art, name: entry.name, format: format, scale: copyScale,
                        request: request, directory: Studio.shared.sessionURL)
                } else {
                    guard let destination = ExportDestination.choose(name: entry.name, type: saveType) else { return }
                    try await ImageActions.save(art, to: destination, type: saveType, scale: saveScale)
                }
                if dismissAfterAction { close() } else { confirm(copy ? .copied : .saved) }
            } catch is CancellationError {
                return
            } catch { Studio.shared.error(error) }
        }
    }
}

struct PreviewView: View {
    @ObservedObject var card: PreviewCard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    @ObservedObject private var recall = Studio.shared.recall
    private var vertical: Bool { card.size.width < 150 }
    private var showingTools: Bool { card.alwaysShowTools || card.hovering || voiceOver }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        picture
            .frame(width: card.size.width, height: card.size.height)
            .background(Color(nsColor: Theme.workspace)).clipShape(shape)
            .overlay {
                Group {
                    shape.strokeBorder(.white.opacity(0.88), lineWidth: 2)
                    shape.strokeBorder(.black.opacity(0.12), lineWidth: 0.5)
                }.allowsHitTesting(false)
            }
            .contentShape(shape)
            .overlay(alignment: .top) {
                if card.longAxis != nil {
                    Text(verbatim: "\(card.image.width) × \(card.image.height)")
                        .font(.caption.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                        .padding(.horizontal, 8).frame(height: 22).floatingSurface(Capsule())
                        .padding(.top, 11).padding(.horizontal, 40).allowsHitTesting(false)
                }
            }
            .contextMenu { moreActions }
            .overlay(alignment: .topTrailing) {
                if showingTools {
                    Menu { moreActions } label: {
                        Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                    }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                        .frame(width: 27, height: 27).floatingSurface(Circle()).padding(9)
                        .accessibilityLabel(tr("更多操作")).help(tr("更多操作"))
                }
            }
            .overlay(alignment: .topLeading) {
                if showingTools {
                    Button(action: card.close) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            .frame(width: 27, height: 27).contentShape(Circle())
                    }.buttonStyle(.plain).floatingSurface(Circle()).padding(9)
                        .accessibilityLabel(tr("关闭预览")).help(tr("关闭预览"))
                }
            }
            .overlay(alignment: vertical ? .bottomTrailing : .bottom) {
                if showingTools {
                    actions
                        .transition(reduceMotion ? .opacity : .offset(y: 6).combined(with: .opacity))
                }
            }
            .overlay {
                if let notice = card.notice, !showingTools || notice == .empty {
                    HStack(spacing: 5) {
                        Image(systemName: notice == .empty ? "text.magnifyingglass" : "checkmark.circle.fill").foregroundStyle(.green)
                        if !vertical { Text(tr(notice.rawValue)).font(.callout.weight(.medium)) }
                    }.padding(.horizontal, 10).frame(height: 28).floatingSurface(Capsule())
                        .padding(9).accessibilityLabel(tr(notice.rawValue)).allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: card.hovering)
            .animation(.easeOut(duration: 0.12), value: card.notice)
            .environment(\.appearsActive, true)
    }

    @ViewBuilder private var picture: some View {
        if let axis = card.longAxis {
            let vertical = axis == .vertical
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            ScrollView(vertical ? .vertical : .horizontal) {
                layout {
                    ForEach(card.tiles.indices, id: \.self) { index in
                        Image(decorative: card.tiles[index], scale: 1).resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: vertical ? card.size.width : nil, height: vertical ? nil : card.size.height)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: card.edit)
                .onDrag { card.dragProvider() }
                .accessibilityElement().accessibilityLabel(tr("打开截图并标注")).accessibilityAddTraits(.isButton)
                .accessibilityAction { card.edit() }
            }
        } else {
            Button(action: card.edit) {
                Image(decorative: card.image, scale: 1).resizable().interpolation(.high).scaledToFit()
                    .frame(width: card.size.width, height: card.size.height).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(tr("打开截图并标注"))
                .onDrag { card.dragProvider() }
        }
    }

    @ViewBuilder private var moreActions: some View {
        Group {
            if recall.id == card.entry.id {
                Button(tr("调整截图范围")) { Studio.shared.reopen(card.entry, reframe: true) }
            }
            Button(tr("识别并复制文字")) { card.scan(qr: false) }
            Button(tr("复制二维码内容")) { card.scan(qr: true) }
            Button(tr("置顶图片")) { card.pin() }
            Divider()
            Button(tr("复制为文件")) { card.action(copy: true, format: .file) }
            Button(tr("复制文件路径")) { card.action(copy: true, format: .path) }
            if Studio.shared.batchCandidates.count > 1 {
                Button(tr("批量处理截图…")) { Studio.shared.showBatch() }
            }
        }.disabled(card.working)
        Divider()
        Button(tr("关闭全部浮窗")) { card.closeAll?() }
    }

    // 浮窗可以比完整操作栏窄。先缩小按钮，仍放不下时只留复制、保存和标注，其余在「更多操作」中。
    @ViewBuilder private var actions: some View {
        if vertical {
            strip(35, full: false).padding(10)
        } else {
            ViewThatFits(in: .horizontal) {
                strip(35, full: true)
                strip(30, full: true)
                strip(35, full: false)
            }
            // 矮浮窗的操作栏与角上的关闭、更多按钮同高，两侧要让出它们的位置。
            .padding(.horizontal, card.size.height < 100 ? 37 : 10).padding(.vertical, 10)
        }
    }

    private func strip(_ side: CGFloat, full: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ToolButton(
                symbol: card.notice == .copied ? "checkmark.circle.fill" : "square.on.square",
                title: tr("复制"), active: card.notice == .copied, size: 15, buttonSize: side
            ) {
                card.action(copy: true)
            }.disabled(card.working)
            ToolButton(
                symbol: card.notice == .saved ? "checkmark.circle.fill" : "square.and.arrow.down",
                title: tr("保存…"), active: card.notice == .saved, size: 15, buttonSize: side
            ) {
                card.action(copy: false)
            }.disabled(card.working)
            if full {
                ToolButton(symbol: "text.viewfinder", title: tr("识别并复制文字"), size: 15, buttonSize: side) {
                    card.scan(qr: false)
                }.disabled(card.working)
                ToolButton(symbol: "pin", title: tr("置顶图片"), size: 15, buttonSize: side, perform: card.pin)
                    .disabled(card.working)
            }
            Button(action: card.edit) {
                Image(systemName: "pencil").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white).frame(width: side - 1, height: side - 1)
                    .background(Theme.accentFill, in: Circle()).contentShape(Circle())
            }.buttonStyle(.plain).accessibilityLabel(tr("标注")).help(tr("标注"))
        }.padding(5).floatingSurface(Capsule())
    }
}
