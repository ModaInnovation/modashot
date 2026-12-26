import AppKit
import Carbon.HIToolbox
import ModaAppCore
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct RecognizedLine {
    let text: String
    let box: CGRect
    private let tokenBoxProvider: ((Range<String.Index>) -> CGRect?)?

    init(text: String, box: CGRect, tokenBox: ((Range<String.Index>) -> CGRect?)? = nil) {
        self.text = text
        self.box = box
        tokenBoxProvider = tokenBox
    }

    var sensitive: Bool {
        let compact = text.filter { !$0.isWhitespace && !"()-（）".contains($0) }
        return compact.range(
            of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|[0-9]{7,}"#, options: .regularExpression) != nil
    }

    func boundingBox(for range: Range<String.Index>) -> CGRect {
        guard range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex,
              range.lowerBound < range.upperBound else { return box }
        if let resolved = tokenBoxProvider?(range), !resolved.isEmpty, resolved.width > 0, resolved.height > 0 {
            return resolved
        }
        return Self.proportionalBox(for: range, in: text, lineBox: box)
    }

    func mapped(scaleX: CGFloat, scaleY: CGFloat) -> RecognizedLine {
        if abs(scaleX - 1) < 0.000_1, abs(scaleY - 1) < 0.000_1 { return self }
        return RecognizedLine(
            text: text,
            box: Self.scale(box, scaleX: scaleX, scaleY: scaleY),
            tokenBox: { range in
                Self.scale(self.boundingBox(for: range), scaleX: scaleX, scaleY: scaleY)
            }
        )
    }

    private static func scale(_ rect: CGRect, scaleX: CGFloat, scaleY: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX * scaleX,
            y: rect.minY * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        )
    }

    private static func proportionalBox(for range: Range<String.Index>, in text: String, lineBox: CGRect) -> CGRect {
        if range == text.startIndex..<text.endIndex { return lineBox }
        let utf16 = text.utf16
        let total = CGFloat(max(1, utf16.count))
        let startFrac = CGFloat(utf16.distance(from: utf16.startIndex, to: range.lowerBound)) / total
        let endFrac = CGFloat(utf16.distance(from: utf16.startIndex, to: range.upperBound)) / total
        return CGRect(
            x: lineBox.minX + lineBox.width * startFrac,
            y: lineBox.minY,
            width: max(1, lineBox.width * (endFrac - startFrac)),
            height: lineBox.height
        )
    }
}

enum TextScan {
    enum Recognition: Equatable, Sendable {
        case accurate
        case fast
    }

    // Retina / 4K / 5K 截图先压到该长边再送 Vision；长图则保住短边，避免把小字缩没。
    static let maxRecognitionEdge = 2560
    static let minReadableShortEdge = 1440
    static let longImageAspect: CGFloat = 2.4
    static let maxLongImageEdge = 8192

    static func makeRequest(codeMode: Bool = false, recognition: Recognition = .accurate) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = recognition == .fast ? .fast : .accurate
        request.recognitionLanguages = codeMode ? ["en-US", "zh-Hans", "zh-Hant"] : ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = !codeMode
        return request
    }

    static func recognitionSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let w = max(1, width)
        let h = max(1, height)
        let longest = max(w, h)
        let shortest = min(w, h)
        let aspect = CGFloat(longest) / CGFloat(shortest)
        var scale: CGFloat = 1
        if aspect >= longImageAspect {
            if shortest > maxRecognitionEdge {
                scale = CGFloat(shortest) / CGFloat(maxRecognitionEdge)
            }
            let scaledLong = CGFloat(longest) / scale
            if scaledLong > CGFloat(maxLongImageEdge) {
                let longScale = CGFloat(longest) / CGFloat(maxLongImageEdge)
                let scaledShort = CGFloat(shortest) / longScale
                if scaledShort >= CGFloat(minReadableShortEdge) {
                    scale = max(scale, longScale)
                }
            }
        } else if longest > maxRecognitionEdge {
            scale = CGFloat(longest) / CGFloat(maxRecognitionEdge)
            let scaledShort = CGFloat(shortest) / scale
            if scaledShort < CGFloat(minReadableShortEdge), shortest > minReadableShortEdge {
                scale = CGFloat(shortest) / CGFloat(minReadableShortEdge)
            }
        }
        if scale <= 1.001 { return (w, h) }
        return (
            max(1, Int((CGFloat(w) / scale).rounded())),
            max(1, Int((CGFloat(h) / scale).rounded()))
        )
    }

    static func preparedImage(_ image: CGImage) throws -> CGImage {
        let target = recognitionSize(width: image.width, height: image.height)
        if target.width == image.width, target.height == image.height { return image }
        guard let context = Artwork.bitmap(target.width, target.height, colorSpace: image.colorSpace) else {
            throw ShotError(tr("没有足够的内存来处理这张图片。"))
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        guard let scaled = context.makeImage() else { throw ShotError(tr("无法缩放图片。")) }
        return scaled
    }

    static func renderForRecognition(_ art: Artwork) throws -> CGImage {
        let size = art.edits.output.size
        let target = recognitionSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))
        let image: CGImage
        if target.width == Int(size.width.rounded()), target.height == Int(size.height.rounded()) {
            image = try art.render()
        } else {
            let scale = max(size.width / CGFloat(target.width), size.height / CGFloat(target.height))
            image = try art.render(scale: max(1, scale))
        }
        debugLastRecognitionRenderSize = (image.width, image.height)
        return image
    }

    // 测试用来确认带标注识别没有分配 5K 全图。
    nonisolated(unsafe) static var debugLastRecognitionRenderSize: (width: Int, height: Int)?

    static func mapRows(
        _ rows: [[RecognizedLine]], from image: CGImage, to output: CGSize
    ) -> [[RecognizedLine]] {
        let scaleX = output.width / CGFloat(max(1, image.width))
        let scaleY = output.height / CGFloat(max(1, image.height))
        if abs(scaleX - 1) < 0.000_1, abs(scaleY - 1) < 0.000_1 { return rows }
        return rows.map { row in row.map { $0.mapped(scaleX: scaleX, scaleY: scaleY) } }
    }

    static func runOffMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func perform(_ request: VNRequest, on image: CGImage) async throws {
        try Task.checkCancellation()
        let work = VisionWork(image: image, request: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    // Vision 会留下大量 ObjC 临时对象；先排空再 resume，避免调用方已返回时仍拖住 CGImage。
                    let outcome: Result<Void, Error> = autoreleasepool {
                        debugPerformHook?(Thread.isMainThread)
                        defer { work.releaseImage() }
                        do {
                            try work.perform()
                            return .success(())
                        } catch {
                            return .failure(error)
                        }
                    }
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            work.request.cancel()
        }
        try Task.checkCancellation()
    }

    // 测试用来确认 Vision 没有跑回主线程。
    nonisolated(unsafe) static var debugPerformHook: ((Bool) -> Void)?

    static func groupRows(_ lines: [RecognizedLine]) -> [[RecognizedLine]] {
        let sorted = lines.filter { !$0.text.isEmpty }.sorted { lhs, rhs in
            if lhs.box.midY != rhs.box.midY { return lhs.box.midY < rhs.box.midY }
            return lhs.box.minX < rhs.box.minX
        }
        var buckets: [(items: [RecognizedLine], midY: CGFloat, height: CGFloat)] = []
        for line in sorted {
            var bestIndex: Int?
            var bestDiff = CGFloat.greatestFiniteMagnitude
            for index in buckets.indices {
                let bucket = buckets[index]
                let hRef = max(1, min(bucket.height, line.box.height))
                let midDiff = abs(line.box.midY - bucket.midY)
                let rowMinY = bucket.midY - bucket.height / 2
                let rowMaxY = bucket.midY + bucket.height / 2
                let overlap = min(rowMaxY, line.box.maxY) - max(rowMinY, line.box.minY)
                let matches = midDiff <= hRef * 0.5
                    || (overlap >= hRef * 0.5 && midDiff <= max(bucket.height, line.box.height) * 0.6)
                if matches && midDiff < bestDiff {
                    bestDiff = midDiff
                    bestIndex = index
                }
            }
            if let index = bestIndex {
                buckets[index].items.append(line)
                let count = CGFloat(buckets[index].items.count)
                buckets[index].midY = buckets[index].items.reduce(0) { $0 + $1.box.midY } / count
                buckets[index].height = buckets[index].items.reduce(0) { $0 + $1.box.height } / count
            } else {
                buckets.append((items: [line], midY: line.box.midY, height: max(1, line.box.height)))
            }
        }
        return buckets
            .sorted { $0.midY < $1.midY }
            .map { bucket in
                bucket.items.sorted { lhs, rhs in
                    if lhs.box.minX != rhs.box.minX { return lhs.box.minX < rhs.box.minX }
                    return lhs.box.midY < rhs.box.midY
                }
            }
    }

    static func formatRows(_ rows: [[RecognizedLine]]) -> String {
        rows.compactMap { row -> String? in
            guard let first = row.first else { return nil }
            var output = first.text
            var prevMaxX = first.box.maxX
            var prevHeight = first.box.height
            for current in row.dropFirst() {
                let gap = current.box.minX - prevMaxX
                let refHeight = max(1, (prevHeight + current.box.height) / 2)
                output += gap >= max(8, refHeight * 1.2) ? "\t" : " "
                output += current.text
                prevMaxX = max(prevMaxX, current.box.maxX)
                prevHeight = current.box.height
            }
            return output
        }.joined(separator: "\n")
    }

    static func pixelRect(for normalizedRect: CGRect, width: Int, height: Int) -> CGRect {
        let box = VNImageRectForNormalizedRect(normalizedRect, width, height)
        return CGRect(x: box.minX, y: CGFloat(height) - box.maxY, width: box.width, height: box.height)
    }

    static func readRows(
        _ image: CGImage, codeMode: Bool = false, recognition: Recognition = .accurate
    ) async throws -> [[RecognizedLine]] {
        if recognition != .fast,
            let cached = OCRResultCache.shared.rows(for: image, codeMode: codeMode, recognition: recognition)
        {
            return cached
        }
        let prepared = try await runOffMain { try preparedImage(image) }
        let request = makeRequest(codeMode: codeMode, recognition: recognition)
        try await perform(request, on: prepared)
        // Vision 框是归一化坐标。映射回原图像素，而不是缩小后的识别图。
        let width = image.width
        let height = image.height
        let raw = (request.results ?? []).compactMap { observation -> RecognizedLine? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let box = pixelRect(for: observation.boundingBox, width: width, height: height)
            return RecognizedLine(
                text: candidate.string,
                box: box,
                tokenBox: { range in
                    (try? candidate.boundingBox(for: range)).map {
                        pixelRect(for: $0.boundingBox, width: width, height: height)
                    }
                }
            )
        }
        let rows = groupRows(raw)
        if recognition != .fast {
            OCRResultCache.shared.store(rows, for: image, codeMode: codeMode, recognition: recognition)
        }
        return rows
    }

    static func content(
        _ image: CGImage, qr: Bool, codeMode: Bool = false, recognition: Recognition = .accurate
    ) async throws -> String {
        if !qr {
            return try formatRows(await readRows(image, codeMode: codeMode, recognition: recognition))
        }
        let prepared = try await runOffMain { try preparedImage(image) }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try await perform(request, on: prepared)
        return (request.results ?? []).compactMap(\.payloadStringValue).joined(separator: "\n")
    }

    static func read(_ image: CGImage, codeMode: Bool = false, recognition: Recognition = .accurate) async throws
        -> [RecognizedLine]
    {
        try await readRows(image, codeMode: codeMode, recognition: recognition).flatMap { $0 }
    }

    static func debugHasCachedRows(
        for image: CGImage, codeMode: Bool = false, recognition: Recognition = .accurate
    ) -> Bool {
        OCRResultCache.shared.rows(for: image, codeMode: codeMode, recognition: recognition) != nil
    }
}

private final class VisionWork: @unchecked Sendable {
    private var handler: VNImageRequestHandler?
    let request: VNRequest
    init(image: CGImage, request: VNRequest) {
        handler = VNImageRequestHandler(cgImage: image, options: [:])
        self.request = request
    }

    func perform() throws {
        guard let handler else { throw CancellationError() }
        try handler.perform([request])
    }

    func releaseImage() {
        handler = nil
    }
}

private final class OCRResultCache: @unchecked Sendable {
    static let shared = OCRResultCache()
    private let lock = NSLock()
    // NSMapTable weak keys do not reliably zero CGImage; keep a Swift weak ref so the
    // cache cannot pin a screenshot after the caller releases it.
    private var buckets: [UInt: Bucket] = [:]

    private final class Bucket {
        weak var image: CGImage?
        var results: [(codeMode: Bool, recognition: TextScan.Recognition, rows: [[RecognizedLine]])] = []
    }

    private func key(for image: CGImage) -> UInt {
        UInt(bitPattern: Unmanaged.passUnretained(image).toOpaque())
    }

    private func compactLocked() {
        buckets = buckets.filter { $0.value.image != nil }
    }

    func rows(for image: CGImage, codeMode: Bool, recognition: TextScan.Recognition) -> [[RecognizedLine]]? {
        lock.lock()
        defer { lock.unlock() }
        compactLocked()
        guard let bucket = buckets[key(for: image)], bucket.image === image else { return nil }
        return bucket.results.first { $0.codeMode == codeMode && $0.recognition == recognition }?.rows
    }

    func store(
        _ rows: [[RecognizedLine]], for image: CGImage, codeMode: Bool, recognition: TextScan.Recognition
    ) {
        lock.lock()
        defer { lock.unlock() }
        compactLocked()
        let slot = key(for: image)
        let bucket: Bucket
        if let existing = buckets[slot], existing.image === image {
            bucket = existing
        } else {
            bucket = Bucket()
            bucket.image = image
            buckets[slot] = bucket
        }
        bucket.results.removeAll { $0.codeMode == codeMode && $0.recognition == recognition }
        bucket.results.append((codeMode: codeMode, recognition: recognition, rows: rows))
    }
}

extension EditorModel {
    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        if busy { busy = false }
    }
    func scan(redact: Bool, codeMode: Bool? = nil) {
        canvas?.finishEditing()
        let snapshot = artwork
        let useCodeMode = !redact && (codeMode ?? settings?.ocrCodeMode ?? Studio.shared.settings.ocrCodeMode)
        scanTask?.cancel()
        busy = true
        let request = redact ? nil : ClipboardRequest(pasteboard)
        notify(tr("正在识别文字…"))
        scanTask = Task {
            defer {
                if !Task.isCancelled { busy = false }
            }
            do {
                if redact {
                    let image = try await TextScan.runOffMain { try TextScan.renderForRecognition(snapshot) }
                    let rows = TextScan.mapRows(
                        try await TextScan.readRows(image, codeMode: false),
                        from: image, to: snapshot.edits.output.size)
                    let boxes = SecretRedaction.detectBoxes(
                        rows: rows, mode: .contacts, rules: "",
                        bounds: CGRect(origin: .zero, size: snapshot.edits.output.size))
                    try Task.checkCancellation()
                    guard snapshot.edits == edits, canvas?.window != nil else {
                        notify(tr("画布已更新，请重新识别"))
                        return
                    }
                    applyRedactionBoxes(boxes, style: nil, emptyMessage: tr("未识别到手机号或邮箱"))
                    return
                }
                let image = try await TextScan.runOffMain { try TextScan.renderForRecognition(snapshot) }
                let rows = try await TextScan.readRows(image, codeMode: useCodeMode)
                try Task.checkCancellation()
                guard snapshot.edits == edits, canvas?.window != nil else {
                    notify(tr("画布已更新，请重新识别"))
                    return
                }
                guard !rows.isEmpty else {
                    notify(tr("未识别到文字"))
                    return
                }
                let text = TextScan.formatRows(rows)
                do { try request?.write([text as NSString]) } catch is CancellationError { return }
                notify(useCodeMode ? tr("已复制 %ld 行（代码模式）", rows.count) : tr("已复制 %ld 行文字", rows.count))
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                Studio.shared.error(error)
            }
        }
    }
    func scanSecrets(style: RedactStyle? = nil) {
        canvas?.finishEditing()
        let snapshot = artwork
        let rules = (settings ?? Studio.shared.settings).privateKeywords
        scanTask?.cancel()
        busy = true
        notify(tr("正在识别文字…"))
        scanTask = Task {
            defer {
                if !Task.isCancelled { busy = false }
            }
            do {
                let image = try await TextScan.runOffMain { try TextScan.renderForRecognition(snapshot) }
                let rows = TextScan.mapRows(
                    try await TextScan.readRows(image, codeMode: true),
                    from: image, to: snapshot.edits.output.size)
                let boxes = SecretRedaction.detectBoxes(
                    rows: rows, mode: .secrets, rules: rules,
                    bounds: CGRect(origin: .zero, size: snapshot.edits.output.size))
                try Task.checkCancellation()
                guard snapshot.edits == edits, canvas?.window != nil else {
                    notify(tr("画布已更新，请重新识别"))
                    return
                }
                applyRedactionBoxes(boxes, style: style, emptyMessage: tr("未识别到密钥或敏感令牌"))
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                Studio.shared.error(error)
            }
        }
    }
    func applyMasks(_ lines: [RecognizedLine], mode: SecretRedaction.Mode = .contacts, rules: String = "", style: RedactStyle? = nil) {
        let bounds = CGRect(origin: .zero, size: edits.output.size)
        let boxes = SecretRedaction.detectBoxes(rows: lines.map { [$0] }, mode: mode, rules: rules, bounds: bounds)
        let empty = mode == .secrets ? tr("未识别到密钥或敏感令牌") : tr("未识别到手机号或邮箱")
        applyRedactionBoxes(boxes, style: style, emptyMessage: empty)
    }
    func applyRedactionBoxes(_ boxes: [CGRect], style: RedactStyle? = nil, emptyMessage: String) {
        var next = edits
        let offset = edits.displacement
        var ink = autoRedactInk
        if let style { ink.redact = style }
        for rawBox in boxes {
            let box = rawBox.offsetBy(dx: -offset.x, dy: -offset.y).intersection(edits.crop)
            guard !box.isEmpty else { continue }
            next.marks.append(Mark(tool: .mosaic, a: box.origin, b: CGPoint(x: box.maxX, y: box.maxY), ink: ink))
        }
        let count = next.marks.count - edits.marks.count
        guard count > 0 else {
            notify(emptyMessage)
            return
        }
        choose(.select)
        replace(next)
        notify(tr("已遮挡 %ld 处敏感内容，请核对结果", count))
    }
    func pin() {
        guard !busy else { return }
        canvas?.finishEditing()
        busy = true
        let snapshot = artwork
        Task {
            defer { busy = false }
            do {
                let cachedBase = canvas?.exportBaseRaster(for: snapshot)
                let image = try await Task.detached(priority: .userInitiated) {
                    try snapshot.renderForExport(cachedBase: cachedBase)
                }.value
                if let screen = canvas?.window?.screen { Studio.shared.showPin(image, on: screen) }
            } catch { Studio.shared.error(error) }
        }
    }
}

@MainActor
final class PinPanel: NSPanel {
    weak var pin: PinnedImage?
    override var canBecomeKey: Bool { true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let pin, pin.handleKeyEvent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if let pin, pin.handleKeyEvent(event) { return }
        super.keyDown(with: event)
    }
    override func cancelOperation(_ sender: Any?) {
        if pin?.liveTextActive == true {
            pin?.exitLiveText()
            return
        }
        pin?.close()
    }
}

@MainActor
final class PinnedImage: ObservableObject {
    static let minZoom: CGFloat = 0.25
    static let maxZoom: CGFloat = 4
    static let residentLimit = 4
    let pixelSize: CGSize
    private var fullRaster: CGImage?
    private var displayRaster: CGImage
    private var rasterFile: URL?
    private(set) var rasterDegraded = false
    var image: CGImage { fullRaster ?? displayRaster }
    var residentFullPixels: Int {
        guard let fullRaster else { return 0 }
        return fullRaster.width * fullRaster.height
    }
    private(set) var panel: PinPanel?
    private(set) var displayID: CGDirectDisplayID?
    private weak var ownerStudio: Studio?
    private var base = CGSize.zero
    private var feedbackTask: Task<Void, Never>?
    private var ocrTask: Task<Void, Never>?
    var pasteboard: NSPasteboard = .general
    var chooseDestination: (String, UTType) -> ExportDestination? = ExportDestination.choose
    var onClose: (() -> Void)?
    private var persistedFile: URL?
    @Published private(set) var notice = ""
    @Published private(set) var working = false
    @Published var liveTextActive = false
    @Published var liveTextPhase: LiveTextPhase = .idle
    let liveText = LiveTextController()
    @Published var zoom: CGFloat = 1 {
        didSet {
            guard let panel, base.width > 0, base.height > 0, let bounds = panel.screen?.visibleFrame else { return }
            let factor = min(zoom, bounds.width / base.width, bounds.height / base.height)
            let size = CGSize(width: max(24, base.width * factor), height: max(24, base.height * factor))
            var frame = CGRect(origin: panel.frame.origin, size: size)
            frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
            frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
            panel.setFrame(frame, display: true)
            liveTextHost?.needsLayout = true
        }
    }
    @Published var opacity: CGFloat = 1 { didSet { panel?.alphaValue = opacity } }
    init(image: CGImage) {
        fullRaster = image
        displayRaster = image
        pixelSize = CGSize(width: image.width, height: image.height)
        liveText.onPhaseChange = { [weak self] phase in
            self?.liveTextPhase = phase
        }
        liveText.onNotice = { [weak self] text in
            self?.notify(text)
        }
        liveText.onEscape = { [weak self] in
            self?.exitLiveText()
        }
    }

    static func initialFrame(
        imageSize: CGSize,
        backingScale: CGFloat,
        visibleFrame: CGRect,
        screenRect: CGRect? = nil
    ) -> CGRect {
        let scale = max(1, backingScale)
        let logical = CGSize(
            width: max(1, imageSize.width / scale),
            height: max(1, imageSize.height / scale)
        )
        let targetSize: CGSize
        var origin: CGPoint
        if let screenRect, screenRect.width >= 1, screenRect.height >= 1 {
            // 带阴影窗口图的 logical 尺寸通常大于窗口 frame（含透明阴影边距），超出容差时按 logical 居中定位避免缩小留白。
            let sizeDiff = max(abs(logical.width - screenRect.width), abs(logical.height - screenRect.height))
            let preferredSize = sizeDiff > 2 ? logical : screenRect.size
            let fit = min(1, visibleFrame.width / preferredSize.width, visibleFrame.height / preferredSize.height)
            targetSize = CGSize(width: preferredSize.width * fit, height: preferredSize.height * fit)
            if sizeDiff > 2 {
                origin = CGPoint(x: screenRect.midX - targetSize.width / 2, y: screenRect.midY - targetSize.height / 2)
            } else {
                origin = screenRect.origin
            }
        } else {
            // 无选区来源时以 1:1 逻辑尺寸居中展示，仅在超过可用屏幕时等比缩小。
            let fit = min(1, visibleFrame.width / logical.width, visibleFrame.height / logical.height)
            targetSize = CGSize(width: logical.width * fit, height: logical.height * fit)
            origin = CGPoint(x: visibleFrame.midX - targetSize.width / 2, y: visibleFrame.midY - targetSize.height / 2)
        }
        origin.x = max(visibleFrame.minX, min(origin.x, visibleFrame.maxX - targetSize.width))
        origin.y = max(visibleFrame.minY, min(origin.y, visibleFrame.maxY - targetSize.height))
        return CGRect(origin: origin, size: targetSize)
    }
    func setZoom(_ value: CGFloat) {
        if rasterDegraded { _ = try? fullResolutionImage() }
        zoom = min(Self.maxZoom, max(Self.minZoom, value))
    }
    func zoomIn() { setZoom(zoom * 1.2) }
    func zoomOut() { setZoom(zoom / 1.2) }
    func resetZoom() { setZoom(1) }
    func notify(_ text: String) {
        feedbackTask?.cancel()
        notice = text
        feedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1250))
            if !Task.isCancelled { self?.notice = "" }
        }
    }
    func fullResolutionImage() throws -> CGImage {
        if let fullRaster { return fullRaster }
        if let rasterFile, FileManager.default.fileExists(atPath: rasterFile.path) {
            let loaded = try Artwork.load(rasterFile)
            fullRaster = loaded
            displayRaster = loaded
            rasterDegraded = false
            objectWillChange.send()
            return loaded
        }
        return displayRaster
    }

    func degradeRaster(directory: URL) {
        guard !rasterDegraded, let source = fullRaster ?? Optional(displayRaster) else { return }
        let file = directory.appendingPathComponent("pin-" + UUID().uuidString + ".png")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Artwork.write(source, to: file)
            rasterFile = file
            displayRaster = PreviewCard.thumbnail(
                source, maxEdge: max(640, Int(max(pixelSize.width, pixelSize.height) / 4)))
            fullRaster = nil
            rasterDegraded = true
            objectWillChange.send()
        } catch {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func copyImage(pasteboard: NSPasteboard? = nil) {
        guard !working else { return }
        working = true
        let art: Artwork
        do { art = Artwork(try fullResolutionImage()) }
        catch {
            working = false
            Studio.shared.error(error)
            return
        }
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        Task {
            defer { working = false }
            do {
                try await ImageActions.deliver(art, name: tr("置顶图片"), format: .image, scale: 1,
                    request: request, directory: Studio.shared.sessionURL)
                notify(tr("已复制到剪贴板"))
            } catch is CancellationError { return }
            catch { Studio.shared.error(error) }
        }
    }
    func copyFilePath(pasteboard: NSPasteboard? = nil, directory: URL? = nil) {
        guard !working else { return }
        working = true
        let art: Artwork
        do { art = Artwork(try fullResolutionImage()) }
        catch {
            working = false
            Studio.shared.error(error)
            return
        }
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        let existing = persistedFile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let targetDir = directory ?? Studio.shared.sessionURL
        Task {
            defer { working = false }
            do {
                if let file = try await ImageActions.deliver(art, name: tr("置顶图片"), format: .path, scale: 1,
                    request: request, directory: targetDir, existingFile: existing) {
                    persistedFile = file
                }
                notify(tr("已复制文件路径"))
            } catch is CancellationError { return }
            catch { Studio.shared.error(error) }
        }
    }
    func saveImage() {
        guard !working else { return }
        let type = Studio.shared.settings.format.type
        let name = Studio.shared.settings.fileName(tr("置顶图片"))
        guard let destination = chooseDestination(name, type) else { return }
        working = true
        let art: Artwork
        do { art = Artwork(try fullResolutionImage()) }
        catch {
            working = false
            Studio.shared.error(error)
            return
        }
        Task {
            defer { working = false }
            do {
                try await ImageActions.save(art, to: destination, type: type, scale: 1)
                if type == .png && destination.byteLimit == nil {
                    persistedFile = destination.url
                }
                notify(tr("已保存 %@", destination.url.lastPathComponent))
            } catch { Studio.shared.error(error) }
        }
    }
    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(event.keyCode)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mods == .command {
            switch code {
            case kVK_ANSI_W: close()
            case kVK_ANSI_C:
                if copyLiveTextSelection() { return true }
                copyImage()
            case kVK_ANSI_S: saveImage()
            case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: zoomIn()
            case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: zoomOut()
            case kVK_ANSI_0, kVK_ANSI_Keypad0: resetZoom()
            default: return false
            }
            return true
        }
        if mods == [.command, .option], code == kVK_ANSI_C {
            copyFilePath()
            return true
        }
        if mods == [.command, .shift] || mods == .shift {
            guard code == kVK_ANSI_Equal || key == "+" else { return false }
            zoomIn(); return true
        }
        guard mods.isEmpty else { return false }
        if code == kVK_Escape {
            if liveTextActive { exitLiveText(); return true }
            close()
            return true
        }
        if code == kVK_ANSI_Equal || code == kVK_ANSI_KeypadPlus || key == "+" || key == "=" { zoomIn(); return true }
        if code == kVK_ANSI_Minus || code == kVK_ANSI_KeypadMinus || key == "-" { zoomOut(); return true }
        if code == kVK_ANSI_0 || code == kVK_ANSI_Keypad0 || key == "0" { resetZoom(); return true }
        return false
    }
    func ocrText(codeMode: Bool? = nil, pasteboard: NSPasteboard? = nil) {
        ocrTask?.cancel()
        working = true
        let image: CGImage
        do { image = try fullResolutionImage() }
        catch {
            working = false
            Studio.shared.error(error)
            return
        }
        let useCodeMode = codeMode ?? Studio.shared.settings.ocrCodeMode
        let request = ClipboardRequest(pasteboard ?? self.pasteboard)
        ocrTask = Task {
            defer { if !Task.isCancelled { working = false } }
            do {
                let text = try await TextScan.content(image, qr: false, codeMode: useCodeMode)
                try Task.checkCancellation()
                guard !text.isEmpty else {
                    notify(tr("未识别到内容"))
                    return
                }
                try request.write([text as NSString])
                notify(tr("已复制到剪贴板"))
            } catch is CancellationError { return }
            catch {
                if Task.isCancelled { return }
                Studio.shared.error(error)
            }
        }
    }
    weak var liveTextHost: NSView?
    func toggleLiveText() {
        if liveTextActive { exitLiveText() } else { enterLiveText() }
    }
    func enterLiveText() {
        guard LiveTextSupport.isSupported else {
            liveText.teardown(phase: .unsupported)
            liveTextActive = false
            liveTextPhase = .unsupported
            notify(tr("当前设备不支持划词取字"))
            return
        }
        liveTextActive = true
        panel?.isMovableByWindowBackground = false
        attachLiveTextIfPossible()
    }
    func exitLiveText() {
        guard liveTextActive || liveText.isOverlayMounted || liveText.phase != .idle else { return }
        liveText.teardown()
        liveTextActive = false
        liveTextPhase = .idle
        panel?.isMovableByWindowBackground = true
    }
    func attachLiveTextIfPossible() {
        guard liveTextActive, let host = liveTextHost else { return }
        let imageRect = LiveTextLayout.pinImageRect(
            imageSize: pixelSize,
            viewSize: host.bounds.size
        )
        if liveText.isOverlayMounted {
            liveText.updateLayout(in: host, imageRect: imageRect)
            return
        }
        let image = (try? fullResolutionImage()) ?? image
        liveText.start(in: host, imageRect: imageRect) { image }
    }
    @discardableResult
    func copyLiveTextSelection(pasteboard: NSPasteboard? = nil) -> Bool {
        guard liveTextActive else { return false }
        let copied = liveText.copySelectedText(to: pasteboard ?? self.pasteboard)
        if copied { notify(tr("已复制所选文字")) }
        return copied
    }
    func editInEditor() {
        let scale = panel?.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        do {
            Studio.shared.addImage(try fullResolutionImage(), name: Studio.shared.settings.fileName(tr("置顶图片")), scale: scale)
            close()
        } catch { Studio.shared.error(error) }
    }
    func updateDisplayID(_ id: CGDirectDisplayID?) { displayID = id }
    func show(_ screen: NSScreen, screenRect: CGRect? = nil, studio: Studio? = nil) {
        displayID = screen.displayID
        ownerStudio = studio ?? .shared
        let targetFrame = Self.initialFrame(
            imageSize: pixelSize,
            backingScale: screen.backingScaleFactor,
            visibleFrame: screen.visibleFrame,
            screenRect: screenRect
        )
        base = targetFrame.size
        let panel = PinPanel(
            contentRect: targetFrame, styleMask: [.borderless],
            backing: .buffered, defer: false)
        panel.pin = self
        panel.title = tr("置顶图片")
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSHostingView(rootView: PinView(pin: self).appLocale())
        view.sizingOptions = []
        panel.contentView = view
        panel.setFrame(targetFrame, display: true)
        panel.orderFrontRegardless()
        self.panel = panel
        ownerStudio?.registerPin(self)
    }
    func close() {
        guard panel != nil || onClose != nil else { return }
        exitLiveText()
        liveTextHost = nil
        ocrTask?.cancel()
        ocrTask = nil
        working = false
        feedbackTask?.cancel()
        panel?.pin = nil
        panel?.contentView = nil
        panel?.close()
        panel = nil
        let callback = onClose
        onClose = nil
        callback?()
        if let rasterFile { try? FileManager.default.removeItem(at: rasterFile) }
        rasterFile = nil
        fullRaster = nil
        (ownerStudio ?? .shared).unregisterPin(self)
    }
}

struct BackgroundPresets: View {
    @ObservedObject var model: EditorModel
    @AppStorage("backgroundPresets") private var data = Data()
    @ViewState private var naming = false
    @ViewState private var name = ""
    var presets: [String: BorderStyle] {
        let all = (try? JSONDecoder().decode([String: BorderStyle].self, from: data)) ?? [:]
        return all.filter { BorderStyle.themes.indices.contains($0.value.index) }
    }
    func update(_ name: String, style: BorderStyle?) {
        var updated = presets
        updated[name] = style
        if let value = try? JSONEncoder().encode(updated) { data = value }
    }
    var body: some View {
        HStack {
            Menu(tr("我的预设")) {
                ForEach(presets.keys.sorted(), id: \.self) { key in
                    Button(key) { if let style = presets[key] { model.updateBorder(style) } }
                }
                if !presets.isEmpty {
                    Divider()
                    Menu(tr("删除预设")) {
                        ForEach(presets.keys.sorted(), id: \.self) { key in Button(key) { update(key, style: nil) }
                        }
                    }
                }
            }.disabled(presets.isEmpty)
            Button {
                name = ""
                naming = true
            } label: {
                Image(systemName: "plus")
            }.help(tr("保存背景预设")).accessibilityLabel(tr("保存背景预设"))
                .alert(tr("保存背景预设"), isPresented: $naming) {
                    TextField(tr("名称"), text: $name)
                    Button(tr("取消"), role: .cancel) {}
                    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button(presets[title] == nil ? tr("保存") : tr("替换")) { update(title, style: model.edits.border) }
                        .disabled(title.isEmpty)
                }
        }
    }
}

private struct PinGestures: NSViewRepresentable {
    let pin: PinnedImage

    final class Surface: NSView {
        weak var pin: PinnedImage?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            pin?.liveTextActive == true ? nil : super.hitTest(point)
        }
        override func mouseDown(with event: NSEvent) {
            window?.makeKey()
            if event.clickCount == 2 { pin?.resetZoom() }
            else {
                window?.performDrag(with: event)
                pin?.updateDisplayID(window?.screen?.displayID)
            }
        }
        override func scrollWheel(with event: NSEvent) {
            guard let pin else { return }
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 0.006 : 0.10
            if pin.rasterDegraded { _ = try? pin.fullResolutionImage() }
            pin.setZoom(pin.zoom * exp(event.scrollingDeltaY * factor))
        }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.pin = pin }
}

private struct PinLiveTextHost: NSViewRepresentable {
    @ObservedObject var pin: PinnedImage

    final class Surface: NSView {
        weak var pin: PinnedImage?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            pin?.liveTextActive == true ? super.hitTest(point) : nil
        }
        override func layout() {
            super.layout()
            pin?.liveTextHost = self
            pin?.attachLiveTextIfPossible()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                if pin?.liveTextHost === self { pin?.liveTextHost = nil }
            } else {
                pin?.liveTextHost = self
                pin?.attachLiveTextIfPossible()
            }
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.pin = pin
        pin.liveTextHost = view
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.pin = pin
        pin.liveTextHost = view
        pin.attachLiveTextIfPossible()
    }
}

struct PinView: View {
    @ObservedObject var pin: PinnedImage
    @ObservedObject private var settings = Studio.shared.settings
    @ViewState private var hover = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Image(decorative: pin.image, scale: 1).resizable().scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(hover ? Theme.accent : Color.black.opacity(0.28), lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .overlay(
                shape.inset(by: 1).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
            .overlay { PinGestures(pin: pin) }
            .overlay { PinLiveTextHost(pin: pin) }
            .contextMenu { pinMenu }
            .overlay(alignment: .top) {
                if !pin.notice.isEmpty {
                    Label(pin.notice, systemImage: "checkmark.circle.fill").lineLimit(1).font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .darkHUDSurface(Capsule(style: .circular))
                        .foregroundStyle(Color.white.opacity(0.95))
                        .environment(\.colorScheme, .dark)
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if hover {
                    PinBar(pin: pin).padding(6)
                }
            }.onHover { hover = $0 }
    }

    @ViewBuilder private var pinMenu: some View {
        Button(tr("复制　⌘C")) { pin.copyImage() }
        Button(tr("复制文件路径　⌥⌘C")) { pin.copyFilePath() }
        Button(tr("保存　⌘S")) { pin.saveImage() }
        Button(tr("OCR 识别文字")) { pin.ocrText() }
        Button(pin.liveTextActive ? tr("退出划词取字") : tr("划词取字")) { pin.toggleLiveText() }
        Toggle(tr("代码模式"), isOn: $settings.ocrCodeMode)
        Button(tr("在编辑器中标注")) { pin.editInEditor() }
        Divider()
        Button(tr("恢复 100% 尺寸")) { pin.resetZoom() }
        Divider()
        Button(tr("关闭贴图")) { pin.close() }
        Button(tr("关闭全部贴图")) { Studio.shared.closePins() }
    }
}

// 贴图可以比完整工具条窄。放不下时依次收起缩放与透明度，再收起其余操作，始终保留关闭按钮。
struct PinBar: View {
    @ObservedObject var pin: PinnedImage

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar { actions; zoom; close }
            bar { actions; close }
            bar { close }
        }
        .foregroundStyle(Color.white.opacity(0.95))
        .environment(\.colorScheme, .dark)
    }

    private func bar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 3, content: content)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .darkHUDSurface(Capsule(style: .circular))
    }
    @ViewBuilder private var actions: some View {
        button(.copy, tr("复制　⌘C")) { pin.copyImage() }
        button(.save, tr("保存　⌘S")) { pin.saveImage() }
        button(.ocr, tr("OCR 识别文字")) { pin.ocrText() }
        button("character.cursor.ibeam", pin.liveTextActive ? tr("退出划词取字") : tr("划词取字")) { pin.toggleLiveText() }
        button(.edit, tr("在编辑器中标注")) { pin.editInEditor() }
    }
    @ViewBuilder private var zoom: some View {
        Divider().frame(height: 14).opacity(0.35)
        button("minus.magnifyingglass", tr("缩小")) { pin.zoomOut() }
        button("plus.magnifyingglass", tr("放大")) { pin.zoomIn() }
        button("1.magnifyingglass", tr("恢复 100% 尺寸")) { pin.resetZoom() }
        Slider(value: $pin.opacity, in: 0.25...1).frame(width: 48)
            .help(tr("不透明度")).accessibilityLabel(tr("不透明度"))
    }
    private var close: some View { button("xmark", tr("取消置顶")) { pin.close() } }

    private func button(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        PinBarButton(symbol: symbol, title: title, action: action)
    }

    private func button(_ glyph: ActionGlyph, _ title: String, action: @escaping () -> Void) -> some View {
        PinBarButton(symbol: "", glyph: glyph, title: title, action: action)
    }
}

private struct PinBarButton: View {
    let symbol: String
    var glyph: ActionGlyph? = nil
    let title: String
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if let glyph {
                    ActionGlyphView(glyph: glyph, size: 14.5, strokeWidthRatio: 1.9 / 24.0)
                } else {
                    Image(systemName: symbol).font(.system(size: 12, weight: .regular))
                }
            }
            .foregroundStyle(Color.white.opacity(hovered ? 1.0 : 0.80))
            .frame(width: 24, height: 24)
            .background(Color.white.opacity(hovered ? 0.10 : 0), in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .onHover { hovered = $0 }
    }
}
