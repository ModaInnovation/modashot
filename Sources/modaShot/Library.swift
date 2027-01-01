import AppKit
import Carbon.HIToolbox
import ImageIO
import ModaDesign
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
    var savedFile: (url: URL, scale: CGFloat)?
    func persistedFile(for scale: CGFloat) -> URL? {
        guard let savedFile, savedFile.scale == scale,
              savedFile.url.pathExtension.lowercased() == "png",
              FileManager.default.fileExists(atPath: savedFile.url.path) else { return nil }
        return savedFile.url
    }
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

    func recognitionImage() async throws -> CGImage {
        let original = loaded
        let file = file
        let snapshot = edits
        let size = originalSize
        let target = TextScan.recognitionSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))
        let thumbMax = max(target.width, target.height)
        if original == nil, snapshot.marks.isEmpty, snapshot.border.index == 0,
            snapshot.crop == CGRect(origin: .zero, size: size),
            max(size.width, size.height) > CGFloat(thumbMax)
        {
            let image = try await Task.detached(priority: .userInitiated) {
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                    let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: thumbMax,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                    ] as CFDictionary)
                else { throw ShotError(tr("这张图片无法打开，请选择 PNG、JPEG 或其他系统支持的图片。")) }
                return thumb
            }.value
            try Task.checkCancellation()
            guard snapshot == edits else { throw CancellationError() }
            return image
        }
        let art = try await artwork()
        return try await TextScan.runOffMain { try TextScan.renderForRecognition(art) }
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
    nonisolated static func save(
        _ art: Artwork, to destination: ExportDestination, type: UTType, scale: CGFloat = 1,
        cachedBase: CGImage? = nil
    ) async throws {
        try await MediaExport.write(to: destination.url) { temp in
            try ExportSize.writeImage(
                art, to: temp, type: type, scale: scale, limit: destination.byteLimit, cachedBase: cachedBase)
        }
    }
    @discardableResult
    static func autoSave(_ image: CGImage, name: String, folder: URL, type: UTType, scale: CGFloat = 1,
        png: Task<Data, Error>? = nil) async throws -> URL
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
                if result == 0 { return file }
                let code = errno
                guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                number += 1
            }
        }.value
    }
    static func encodePNG(_ art: Artwork, scale: CGFloat = 1, cachedBase: CGImage? = nil) -> Task<Data, Error> {
        Task.detached(priority: .userInitiated) {
            let image = try art.renderForExport(scale: scale, cachedBase: cachedBase)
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
        request: ClipboardRequest? = nil, png: Task<Data, Error>? = nil, cachedBase: CGImage? = nil) async throws {
        let request = request ?? ClipboardRequest(pasteboard ?? .general)
        let encoding = scale == 1 ? png : nil
        let data = try await (encoding ?? encodePNG(art, scale: scale, cachedBase: cachedBase)).value
        try writePNG(data, request: request)
    }
    static func writePNG(_ data: Data, request: ClipboardRequest) throws {
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { throw ShotError(tr("无法编码图片。")) }
        try request.write([item])
    }
}

// 一次拖动的格式固定，接收方请求图片数据和文件地址时共用同一份成图。
final class DragFileCache: @unchecked Sendable {
    let type: UTType
    private let lock = NSLock()
    private var cached: (directory: URL, url: URL)?

    init(type: UTType) { self.type = type }

    func resolve(name: String, in directory: URL, scale: CGFloat, artwork: () throws -> Artwork) throws -> URL {
        try lock.withLock {
            if let cached, cached.directory == directory, FileManager.default.fileExists(atPath: cached.url.path) {
                return cached.url
            }
            let created = try ImageActions.transferFile(artwork(), name: name, in: directory, type: type, scale: scale)
            cached = (directory, created)
            return created
        }
    }

    func provider(
        name: String, in directory: URL, scale: CGFloat, artwork: @escaping @Sendable () throws -> Artwork
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        let name = CaptureName.sanitized(name, fallback: "modaShot")
        provider.suggestedName = name
        let resolveFile: @Sendable () throws -> URL = {
            try self.resolve(name: name, in: directory, scale: scale, artwork: artwork)
        }
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do { done(try resolveFile(), false, nil) }
                catch { done(nil, false, error) }
            }
            return nil
        }
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do { done(try resolveFile().dataRepresentation, nil) }
                catch { done(nil, error) }
            }
            return nil
        }
        return provider
    }
}

extension EditorModel {
    func copyImage(as format: CopyFormat = .image, close: Bool = false, pasteboard: NSPasteboard? = nil) {
        guard !busy else { return }
        canvas?.finishEditing()
        busy = true
        let snapshot = artwork
        let fileType = self.format
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        let scale = settings?.output.copyAtOne == true ? sourceScale : 1
        let cachedBase = scale == 1 ? canvas?.exportBaseRaster(for: snapshot) : nil
        Task {
            defer { busy = false }
            do {
                try await ImageActions.deliver(snapshot, name: name, format: format, scale: scale,
                    request: request, directory: Studio.shared.sessionURL, fileType: fileType, cachedBase: cachedBase)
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
    func copyFilePath(pasteboard: NSPasteboard? = nil, directory: URL? = nil) {
        guard !busy else { return }
        canvas?.finishEditing()
        busy = true
        let snapshot = artwork
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        let scale = settings?.output.copyAtOne == true ? sourceScale : 1
        let existing = existingPersistedFile(for: snapshot.edits, scale: scale)
        let targetDir = directory ?? Studio.shared.sessionURL
        let cachedBase = scale == 1 ? canvas?.exportBaseRaster(for: snapshot) : nil
        Task {
            defer { busy = false }
            do {
                if let file = try await ImageActions.deliver(snapshot, name: name, format: .path, scale: scale,
                    request: request, directory: targetDir, existingFile: existing, cachedBase: cachedBase) {
                    recordPersistedFile(file, edits: snapshot.edits, scale: scale)
                }
                notify(tr("已复制文件路径"))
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
        let saveScale = settings?.output.saveAtOne == true ? sourceScale : 1
        let cachedBase = saveScale == 1 ? canvas?.exportBaseRaster(for: snapshot) : nil
        busy = true
        Task {
            defer { busy = false }
            do {
                try await ImageActions.save(
                    snapshot, to: destination, type: type, scale: saveScale, cachedBase: cachedBase)
                savedEdits = snapshot.edits
                if type == .png && destination.byteLimit == nil {
                    recordPersistedFile(destination.url, edits: snapshot.edits, scale: saveScale)
                }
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
                    max(1, Int((box.width * scale).rounded())), max(1, Int((box.height * scale).rounded())),
                    colorSpace: image.colorSpace) else { return nil }
                g.interpolationQuality = .high
                g.draw(part, in: CGRect(x: 0, y: 0, width: g.width, height: g.height))
                return g.makeImage()
            }
        }
    }
}

@MainActor
final class PreviewPanel: NSPanel {
    weak var card: PreviewCard?
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if let card, event.type == .magnify || event.type == .scrollWheel {
            let location = event.locationInWindow
            let anchor = CGPoint(x: location.x, y: card.size.height - location.y)
            if event.type == .magnify || event.modifierFlags.contains(.command) {
                card.setZoom(card.viewport.zoom * ImageZoom.multiplier(for: event), at: anchor)
            } else {
                let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
                card.pan(x: event.scrollingDeltaX * step, y: event.scrollingDeltaY * step)
            }
            return
        }
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let card, card.handleKeyEvent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if let card, card.handleKeyEvent(event) { return }
        super.keyDown(with: event)
    }
}

// 磁盘 PNG 就绪后释放原图，缩放查看和输出操作按需加载。
final class PreviewRaster: @unchecked Sendable {
    private let lock = NSLock()
    private var full: CGImage?
    let file: URL?
    let edits: Edits
    let sourceWidth: Int
    let sourceHeight: Int

    init(image: CGImage, file: URL?, edits: Edits) {
        full = image
        self.file = file
        self.edits = edits
        sourceWidth = image.width
        sourceHeight = image.height
    }

    var residentFullPixels: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let full else { return 0 }
        return full.width * full.height
    }

    var holdsFullRaster: Bool { residentFullPixels > 0 }

    @discardableResult
    func releaseIfFileReady() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return false }
        full = nil
        return true
    }

    func loadFull() throws -> CGImage {
        lock.lock()
        if let full {
            lock.unlock()
            return full
        }
        lock.unlock()
        guard let file else { throw ShotError(tr("这张图片无法打开，请选择 PNG、JPEG 或其他系统支持的图片。")) }
        var art = Artwork(try Artwork.load(file))
        art.edits = edits
        return try art.render()
    }
}

@MainActor
final class PreviewCard: NSObject, ObservableObject {
    enum Result: String {
        case copied = "已复制"
        case copiedPath = "已复制文件路径"
        case saved = "已保存"
        case empty = "未识别到内容"
    }

    let entry: Recent
    let image: CGImage
    let sourceWidth: Int
    let sourceHeight: Int
    var size: CGSize { viewport.size }
    @Published private(set) var viewport: PreviewViewport
    @Published private(set) var detail: PreviewDetail?
    private var detailLoad: Task<Void, Never>?
    private var detailTrim: Task<Void, Never>?
    let alwaysShowTools: Bool
    private let onLeft: Bool
    private let duration: Int
    private let dismissAfterAction: Bool
    let saveType: UTType
    let copyScale: CGFloat
    let saveScale: CGFloat
    var closeAll: (() -> Void)?
    var pasteboard: NSPasteboard = .general
    var transferDirectory: URL = Studio.shared.sessionURL
    @Published private(set) var hovering = false
    @Published private(set) var working = false
    @Published private(set) var notice: Result?
    var longAxis: Axis? { viewport.longAxis }
    @Published private(set) var tiles: [CGImage] = []
    private(set) var panel: NSPanel?
    private(set) var persistedFile: URL?
    private var timer: Task<Void, Never>?
    private var feedback: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    private var localKeyMonitor: Any?
    private var hoverHotKeys: [UInt32] = []
    private lazy var dragFileCache = DragFileCache(type: saveType)
    private let raster: PreviewRaster
    private var rasterRelease: Task<Void, Never>?
    var onClose: (() -> Void)?
    var residentFullPixels: Int { raster.residentFullPixels }
    var holdsFullRaster: Bool { raster.holdsFullRaster }

    init(_ entry: Recent, image: CGImage, settings: ScreenshotSettings, screen: NSScreen? = nil) {
        self.entry = entry
        let photo: PhotoEntry? = {
            if case .image(let photo) = entry.media { return photo }
            return nil
        }()
        let raster = PreviewRaster(image: image, file: photo?.file, edits: photo?.edits ?? Artwork(image).edits)
        self.raster = raster
        sourceWidth = image.width
        sourceHeight = image.height
        let display = Self.thumbnail(image, maxEdge: 480)
        self.image = display
        onLeft = settings.onLeft
        duration = settings.duration
        alwaysShowTools = settings.alwaysShowTools
        dismissAfterAction = settings.dismissAfterAction
        saveType = settings.format.type
        let displayScreen = screen ?? NSScreen.main
        let viewport = PreviewViewport(
            pixels: CGSize(width: image.width, height: image.height), preference: settings.output.previewSize,
            backingScale: displayScreen?.backingScaleFactor ?? 1,
            visible: displayScreen?.visibleFrame.size ?? CGSize(width: 1024, height: 768))
        self.viewport = viewport
        if !viewport.isFitted || viewport.zoom >= 1 { detail = PreviewDetail(image) }
        copyScale = settings.output.copyAtOne ? entry.scale : 1
        saveScale = settings.output.saveAtOne ? entry.scale : 1
        persistedFile = entry.screenshot?.persistedFile(for: copyScale)
        super.init()
        raster.releaseIfFileReady()
        scheduleRasterRelease()
        if let longAxis {
            let cross = min(800, Int(longAxis == .vertical ? size.width : size.height) * 2)
            // 分块只短暂读取全图，完成后预览卡只保留缩小后的条带。
            Task { [weak self] in
                let tiles = await Task.detached(priority: .userInitiated) {
                    LongImage.tiles(image, axis: longAxis, cross: cross)
                }.value
                self?.tiles = tiles
            }
        }
    }

    static func thumbnail(_ image: CGImage, maxEdge: Int) -> CGImage {
        let edge = max(image.width, image.height)
        guard edge > maxEdge, maxEdge > 0 else { return image }
        let scale = CGFloat(maxEdge) / CGFloat(edge)
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = Artwork.bitmap(width, height, colorSpace: image.colorSpace) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    func fullResolutionImage() throws -> CGImage {
        try raster.loadFull()
    }

    func setZoom(_ value: CGFloat, at anchor: CGPoint? = nil) {
        if value == 0 {
            fitPreview()
            return
        }
        viewport.setZoom(value, at: anchor)
        updateDetail()
    }

    func pan(x: CGFloat, y: CGFloat) {
        viewport.pan(x: x, y: y)
        updateDetail()
    }

    func backingScaleChanged(_ scale: CGFloat) {
        viewport.setBackingScale(scale)
        updateDetail()
    }

    func fitPreview() {
        viewport.fit()
        clearDetail()
        updateDetail()
    }

    private func clearDetail() {
        detailLoad?.cancel()
        detailLoad = nil
        detailTrim?.cancel()
        detailTrim = nil
        detail = nil
    }

    private func updateDetail() {
        detailTrim?.cancel()
        // 缩回浮窗后仍达到原始尺寸时，也要使用原图。
        guard !viewport.isFitted || viewport.zoom >= 1, detailLoad == nil else { return }
        if let detail, detail.area.contains(viewport.visiblePixels) {
            compactIdlePreview()
            return
        }
        if image.width == sourceWidth && image.height == sourceHeight {
            detail = PreviewDetail(image)
            return
        }
        detailLoad = Task { [weak self, raster] in
            defer { if !Task.isCancelled { self?.detailLoad = nil } }
            do {
                let image = try await Task.detached(priority: .userInitiated) { try raster.loadFull() }.value
                guard let self, !Task.isCancelled else { return }
                self.detail = PreviewDetail(image)
                self.compactIdlePreview()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.viewport.fit()
                self.clearDetail()
                Studio.shared.error(error)
            }
        }
    }

    private func compactIdlePreview() {
        guard !hovering, let detail else { return }
        let visible = viewport.visiblePixels
        guard detail.area.contains(visible), detail.area != visible else { return }
        detailTrim?.cancel()
        detailTrim = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let cropped = await Task.detached(priority: .utility) { detail.compacted(to: visible) }.value
            guard !Task.isCancelled else { return }
            self?.detail = cropped
        }
    }

    @discardableResult
    func releaseResidentRaster() -> Bool {
        raster.releaseIfFileReady()
    }

    private func scheduleRasterRelease() {
        rasterRelease?.cancel()
        rasterRelease = Task { [weak self] in
            for _ in 0..<80 {
                guard let self, !Task.isCancelled else { return }
                if self.raster.releaseIfFileReady() { return }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func dragProvider(in directory: URL? = nil) -> NSItemProvider {
        dragFileCache.provider(name: entry.name, in: directory ?? transferDirectory, scale: saveScale) { [raster] in
            Artwork(try raster.loadFull())
        }
    }

    func setPersistedFile(_ url: URL, scale: CGFloat) {
        guard scale == copyScale, url.pathExtension.lowercased() == "png" else { return }
        persistedFile = url
    }
    private func syncHoverHotKey() {
        let shouldRegister = panel != nil && hovering
        if shouldRegister && hoverHotKeys.isEmpty {
            let zoomKeys = ImageZoom.keys.map { key in
                GlobalKeys.TemporaryHotKey(code: UInt32(key), modifiers: UInt32(cmdKey)) { [weak self] in
                    guard let self, let value = ImageZoom.target(key: key, current: self.viewport.zoom) else { return }
                    self.setZoom(value)
                }
            }
            hoverHotKeys = Studio.shared.keys.registerTemporary(zoomKeys + [
                .init(code: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | optionKey)) { [weak self] in
                    self?.copyFilePath()
                },
            ])
        } else if !shouldRegister && !hoverHotKeys.isEmpty {
            Studio.shared.keys.unregisterTemporary(hoverHotKeys)
            hoverHotKeys = []
        }
    }
    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == .command, let value = ImageZoom.target(key: Int(event.keyCode), current: viewport.zoom) {
            setZoom(value)
            return true
        }
        guard mods == [.command, .option], Int(event.keyCode) == kVK_ANSI_C else { return false }
        copyFilePath()
        return true
    }
    func copyFilePath(pasteboard: NSPasteboard? = nil, directory: URL? = nil) {
        guard !working else { return }
        working = true
        notice = nil
        timer?.cancel()
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        let existing = persistedFile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let targetDir = directory ?? transferDirectory
        Task {
            defer {
                working = false
                schedule()
            }
            do {
                let art = Artwork(try fullResolutionImage())
                if let file = try await ImageActions.deliver(art, name: entry.name, format: .path, scale: copyScale,
                    request: request, directory: targetDir, existingFile: existing) {
                    persistedFile = file
                    if entry.screenshot?.persistedFile(for: copyScale) == nil {
                        entry.screenshot?.savedFile = (file, copyScale)
                    }
                }
                if dismissAfterAction {
                    let screen = panel?.screen ?? NSScreen.main
                    close()
                    if let screen { Studio.shared.showScanNotice(tr("已复制文件路径"), on: screen) }
                } else {
                    confirm(.copiedPath)
                }
            } catch is CancellationError {
                return
            } catch { Studio.shared.error(error) }
        }
    }
    func show(_ screen: NSScreen) {
        let r = screen.visibleFrame
        let point = CGPoint(x: onLeft ? r.minX + 20 : r.maxX - size.width - 20, y: r.minY + 20)
        let window = PreviewPanel(
            contentRect: CGRect(origin: point, size: size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.card = self
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.hasShadow = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSHostingView(rootView: PreviewView(card: self).appLocale())
        view.sizingOptions = []
        window.contentView = view
        window.setFrame(CGRect(origin: point, size: size), display: true)
        window.orderFrontRegardless()
        panel = window
        // 截图后焦点会回到原应用。非激活浮窗也要收到指针进出事件。
        window.contentView?.addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, window.isVisible, (window.isKeyWindow || self.hovering) else { return event }
            return self.handleKeyEvent(event) ? nil : event
        }
        hovering = window.frame.contains(NSEvent.mouseLocation)
        compactIdlePreview()
        syncHoverHotKey()
        schedule()
    }

    @objc func mouseEntered(_ event: NSEvent) {
        hovering = true
        detailTrim?.cancel()
        syncHoverHotKey()
        schedule()
    }

    @objc func mouseExited(_ event: NSEvent) {
        hovering = false
        compactIdlePreview()
        syncHoverHotKey()
        schedule()
    }

    func close() {
        clearDetail()
        rasterRelease?.cancel()
        rasterRelease = nil
        scanTask?.cancel()
        scanTask = nil
        working = false
        timer?.cancel()
        feedback?.cancel()
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        hovering = false
        syncHoverHotKey()
        (panel as? PreviewPanel)?.card = nil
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
        Studio.shared.reopen(entry, preview: viewport)
    }
    func pin() {
        guard let screen = panel?.screen ?? NSScreen.main else { return }
        do {
            Studio.shared.showPin(try fullResolutionImage(), on: screen)
            close()
        } catch { Studio.shared.error(error) }
    }
    func scan(qr: Bool, codeMode: Bool? = nil, pasteboard: NSPasteboard? = nil) {
        scanTask?.cancel()
        working = true
        notice = nil
        timer?.cancel()
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        let useCodeMode = codeMode ?? Studio.shared.settings.ocrCodeMode
        scanTask = Task {
            defer {
                if !Task.isCancelled {
                    working = false
                    schedule()
                }
            }
            do {
                let image = try fullResolutionImage()
                let text = try await TextScan.content(image, qr: qr, codeMode: useCodeMode)
                try Task.checkCancellation()
                guard panel != nil else { return }
                guard !text.isEmpty else {
                    confirm(.empty)
                    return
                }
                try request.write([text as NSString])
                if dismissAfterAction { close() } else { confirm(.copied) }
            } catch is CancellationError { return }
            catch {
                if Task.isCancelled { return }
                Studio.shared.error(error)
            }
        }
    }
    func action(copy: Bool, pasteboard: NSPasteboard? = nil, format: CopyFormat = .image) {
        guard !working else { return }
        working = true
        notice = nil
        timer?.cancel()
        let request = copy ? ClipboardRequest(pasteboard ?? self.pasteboard) : nil
        Task {
            defer {
                working = false
                schedule()
            }
            do {
                let art = Artwork(try fullResolutionImage())
                if let request {
                    try await ImageActions.deliver(art, name: entry.name, format: format, scale: copyScale,
                        request: request, directory: transferDirectory, fileType: saveType)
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
    @Environment(\.displayScale) private var displayScale
    @AppStorage(ImageZoom.smoothKey) private var smooth = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.colorScheme) private var colorScheme

    @ObservedObject private var recall = Studio.shared.recall
    @ObservedObject private var settings = Studio.shared.settings
    private var vertical: Bool { card.size.width < 150 }
    private var showingTools: Bool { card.alwaysShowTools || card.hovering || voiceOver }

    static func showsCopyLabel(for cardWidth: CGFloat) -> Bool {
        cardWidth >= 210
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let isDark = colorScheme == .dark
        picture
            .pointerStyle(.grabIdle)
            .help(tr("点按标注，拖出图片"))
            .accessibilityHint(tr("点按标注，拖出图片"))
            .frame(width: card.size.width, height: card.size.height)
            .onChange(of: displayScale) { _, scale in card.backingScaleChanged(scale) }
            .background(Color(nsColor: Theme.workspace))
            .overlay(alignment: .top) {
                if showingTools {
                    zoomBar.padding(.top, vertical && card.size.width < 124 ? 37 : 8)
                } else if card.longAxis != nil {
                    Text(verbatim: "\(card.sourceWidth) × \(card.sourceHeight)")
                        .font(.caption.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 8).frame(height: 22)
                        .previewGlassSurface(Capsule(style: .circular), shadow: false)
                        .padding(.top, 8).padding(.horizontal, 36).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showingTools {
                    PreviewMoreButton { moreActions }
                        .padding(8)
                }
            }
            .overlay(alignment: .topLeading) {
                if showingTools {
                    PreviewCornerCloseButton(action: card.close)
                        .padding(8)
                }
            }
            .overlay(alignment: vertical ? .bottomTrailing : .bottom) {
                if showingTools {
                    actions
                        .transition(reduceMotion ? .opacity : .offset(y: 6).combined(with: .opacity))
                }
            }
            .overlay {
                if let notice = card.notice, !showingTools || notice == .empty || notice == .copiedPath {
                    let green = previewConfirmedGreen(isDark: isDark)
                    HStack(spacing: 5) {
                        Image(systemName: notice == .empty ? "text.magnifyingglass" : "checkmark.circle.fill")
                            .foregroundStyle(notice == .empty ? Theme.ink.opacity(0.76) : green)
                        if !vertical { Text(tr(notice.rawValue)).font(.system(size: 12, weight: .medium)) }
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .previewGlassSurface(Capsule(style: .circular))
                    .padding(8)
                    .accessibilityLabel(tr(notice.rawValue))
                    .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
            }
            .contentShape(shape)
            .contextMenu { moreActions }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: card.hovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: card.notice)
            .environment(\.appearsActive, true)
    }

    private var picture: some View {
        Button(action: card.edit) {
            PreviewPicture(viewport: card.viewport, thumbnail: card.image, tiles: card.tiles,
                           detail: card.detail, smooth: smooth)
                .frame(width: card.size.width, height: card.size.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(tr("打开截图并标注"))
        .onDrag { card.dragProvider() }
    }

    private var zoomOptions: some View {
        ImageZoomOptions { card.setZoom($0) }
    }

    private var zoomBar: some View {
        let zoom = card.viewport.zoom
        let expanded = card.size.width >= 174
        return HStack(spacing: 0) {
            if expanded {
                Button { card.setZoom(zoom / ImageZoom.step) } label: {
                    Image(systemName: "minus").frame(width: 22, height: 22)
                }
                .disabled(zoom <= card.viewport.minimum)
                .accessibilityLabel(tr("缩小"))
            }
            Menu {
                zoomOptions
                Divider()
                Toggle(tr("平滑插值"), isOn: $smooth)
            } label: {
                Text(verbatim: ImageZoom.label(zoom))
                    .monospacedDigit().frame(width: 44, height: 22)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: 44, height: 22)
            .accessibilityLabel(tr("预览缩放"))
            if expanded {
                Button { card.setZoom(zoom * ImageZoom.step) } label: {
                    Image(systemName: "plus").frame(width: 22, height: 22)
                }
                .disabled(zoom >= ImageZoom.maximum)
                .accessibilityLabel(tr("放大"))
            }
        }
        .buttonStyle(.plain).font(.system(size: 11, weight: .medium))
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 3)
        .previewGlassSurface(Capsule())
        .help(tr("捏合或按住 ⌘ 滚动缩放，⌘1 恢复 100%，⌘0 适合窗口"))
    }

    @ViewBuilder private var moreActions: some View {
        Menu(tr("预览缩放")) { zoomOptions }
        Toggle(tr("平滑插值"), isOn: $smooth)
        Divider()
        Group {
            if recall.id == card.entry.id {
                Button(tr("调整截图范围")) { Studio.shared.reopen(card.entry, reframe: true) }
            }
            Button(tr("识别并复制文字")) { card.scan(qr: false) }
            Toggle(tr("代码模式"), isOn: $settings.ocrCodeMode)
            Button(tr("复制二维码内容")) { card.scan(qr: true) }
            Button(tr("置顶图片")) { card.pin() }
            Divider()
            Button(tr("复制为文件")) { card.action(copy: true, format: .file) }
            Button(tr("复制文件路径　⌥⌘C")) { card.copyFilePath() }
            if Studio.shared.batchCandidates.count > 1 {
                Button(tr("批量处理截图…")) { Studio.shared.showBatch() }
            }
        }.disabled(card.working)
        Divider()
        Button(tr("关闭全部浮窗")) { card.closeAll?() }
    }

    // 浮窗可以比完整操作栏窄。优先展示带文字的「复制」，放不下时依次收起次要图标与文字，始终保留复制、保存和标注。
    @ViewBuilder private var actions: some View {
        if vertical {
            strip(labeledCopy: false, full: false).padding(8)
        } else {
            Group {
                if Self.showsCopyLabel(for: card.size.width) {
                    ViewThatFits(in: .horizontal) {
                        strip(labeledCopy: true, full: true)
                        strip(labeledCopy: true, full: false)
                        strip(labeledCopy: false, full: true)
                        strip(labeledCopy: false, full: false)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        strip(labeledCopy: false, full: true)
                        strip(labeledCopy: false, full: false)
                    }
                }
            }
            // 矮浮窗的操作栏与角上的关闭、更多按钮同高，两侧要让出它们的位置。
            .padding(.horizontal, card.size.height < 100 ? 34 : 8).padding(.vertical, 8)
        }
    }

    private func strip(labeledCopy: Bool, full: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        return layout {
            PreviewCopyButton(
                copied: card.notice == .copied,
                showsLabel: labeledCopy
            ) {
                card.action(copy: true)
            }
            .disabled(card.working)
            if vertical {
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 12, height: 0.5)
                    .padding(.vertical, 2)
            } else {
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 0.5, height: 12)
                    .padding(.horizontal, 3)
            }
            PreviewDockIconButton(
                glyph: card.notice == .saved ? .check : .save,
                title: card.notice == .saved ? tr("已保存") : tr("保存…"),
                confirmed: card.notice == .saved
            ) {
                card.action(copy: false)
            }
            .disabled(card.working)
            if full {
                PreviewDockIconButton(glyph: .ocr, title: tr("识别并复制文字")) {
                    card.scan(qr: false)
                }
                .disabled(card.working)
                PreviewDockIconButton(glyph: .pin, title: tr("置顶图片"), action: card.pin)
                    .disabled(card.working)
            }
            PreviewDockIconButton(glyph: .edit, title: tr("标注"), action: card.edit)
        }
        .padding(.horizontal, vertical ? 3 : 4)
        .padding(.vertical, vertical ? 4 : 3)
        .previewGlassSurface(Capsule(style: .circular))
    }
}

private func previewConfirmedGreen(isDark: Bool) -> Color {
    isDark
        ? Color(.sRGB, red: 74.0 / 255.0, green: 222.0 / 255.0, blue: 128.0 / 255.0, opacity: 1)
        : Color(.sRGB, red: 21.0 / 255.0, green: 128.0 / 255.0, blue: 61.0 / 255.0, opacity: 1)
}

private struct PreviewGlassModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let shadow: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let isDark = colorScheme == .dark
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(
                        isDark
                            ? Color(.sRGB, red: 28.0 / 255.0, green: 30.0 / 255.0, blue: 38.0 / 255.0, opacity: 0.78)
                            : Color.white.opacity(0.76)
                    )
                }
            }
            .overlay(
                shape.strokeBorder(
                    isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(shadow ? (isDark ? 0.30 : 0.12) : 0), radius: 6, y: 2)
    }
}

private extension View {
    func previewGlassSurface<S: InsettableShape>(_ shape: S, shadow: Bool = true) -> some View {
        modifier(PreviewGlassModifier(shape: shape, shadow: shadow))
    }
}

private struct PreviewAccentPillStyle: ButtonStyle {
    let confirmed: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule(style: .circular)
        let isDark = colorScheme == .dark
        configuration.label
            .background {
                if confirmed {
                    shape.fill(Color.green.opacity(isDark ? 0.20 : 0.14))
                } else {
                    ZStack {
                        shape.fill(Theme.accentFill)
                        shape.fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.10), .clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
            }
            .overlay {
                if !confirmed {
                    shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                }
            }
            .overlay {
                if !confirmed {
                    shape.fill(
                        configuration.isPressed
                            ? Color.black.opacity(0.14)
                            : (hovered && enabled ? Color.white.opacity(0.10) : .clear)
                    )
                } else {
                    shape.fill(
                        configuration.isPressed
                            ? Color.green.opacity(0.10)
                            : (hovered && enabled ? Color.green.opacity(0.06) : .clear)
                    )
                }
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
            .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: hovered)
            .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: configuration.isPressed)
    }
}

private struct PreviewGhostCircleStyle: ButtonStyle {
    let confirmed: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let isDark = colorScheme == .dark
        let fill: Color = if confirmed {
            Color.green.opacity(isDark ? 0.20 : 0.14)
        } else if configuration.isPressed {
            Color.primary.opacity(0.12)
        } else if hovered && enabled {
            Color.primary.opacity(0.08)
        } else {
            .clear
        }
        configuration.label
            .background(fill, in: Circle())
            .contentShape(Circle())
            .opacity(enabled ? 1 : 0.35)
            .onHover { hovered = $0 }
            .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: hovered)
            .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: configuration.isPressed)
    }
}

private struct PreviewCopyButton: View {
    let copied: Bool
    let showsLabel: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let confirmedInk = previewConfirmedGreen(isDark: colorScheme == .dark)
        Button(action: action) {
            HStack(spacing: 4) {
                ActionGlyphView(
                    glyph: copied ? .check : .copy,
                    size: 14,
                    strokeWidthRatio: copied ? 2.25 / 24.0 : 2.0 / 24.0
                )
                if showsLabel {
                    Text(copied ? tr("已复制") : tr("复制"))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(copied ? confirmedInk : .white)
            .padding(.horizontal, showsLabel ? 9 : 0)
            .frame(minWidth: 24, minHeight: 24, maxHeight: 24)
        }
        .buttonStyle(PreviewAccentPillStyle(confirmed: copied))
        .accessibilityLabel(copied ? tr("已复制") : tr("复制"))
        .help(tr("复制"))
    }
}

private struct PreviewDockIconButton: View {
    let glyph: ActionGlyph
    let title: String
    var confirmed = false
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var hovered = false

    var body: some View {
        let confirmedInk = previewConfirmedGreen(isDark: colorScheme == .dark)
        Button(action: action) {
            ActionGlyphView(
                glyph: glyph,
                size: 15.5,
                strokeWidthRatio: confirmed ? 2.2 / 24.0 : 1.9 / 24.0
            )
            .foregroundStyle(confirmed ? confirmedInk : Theme.ink.opacity(hovered ? 1.0 : 0.76))
            .frame(width: 24, height: 24)
        }
        .buttonStyle(PreviewGhostCircleStyle(confirmed: confirmed))
        .onHover { hovered = $0 }
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct PreviewCornerCloseButton: View {
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Theme.ink.opacity(hovered ? 1.0 : 0.78))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(PreviewGhostCircleStyle(confirmed: false))
        .previewGlassSurface(Circle())
        .onHover { hovered = $0 }
        .accessibilityLabel(tr("关闭预览"))
        .help(tr("关闭预览"))
    }
}

private struct PreviewMoreButton<MenuContent: View>: View {
    @ViewBuilder let menuContent: () -> MenuContent
    @ViewState private var hovered = false

    var body: some View {
        Menu(content: menuContent) {
            Image(systemName: "ellipsis")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.ink.opacity(hovered ? 1.0 : 0.78))
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(hovered ? 0.08 : 0), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 22, height: 22)
        .previewGlassSurface(Circle())
        .onHover { hovered = $0 }
        .accessibilityLabel(tr("更多操作"))
        .help(tr("更多操作"))
    }
}
