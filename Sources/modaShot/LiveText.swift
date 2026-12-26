import AppKit
import VisionKit

enum LiveTextPhase: Equatable {
    case idle
    case analyzing
    case ready
    case unsupported
    case failed
}

enum LiveTextLayout {
    static func editorArtworkRect(
        outputSize: CGSize,
        scale: CGFloat,
        canvasSize: CGSize,
        pan: CGPoint
    ) -> CGRect {
        let width = outputSize.width * scale
        let height = outputSize.height * scale
        return CGRect(
            x: (canvasSize.width - width) / 2 + pan.x,
            y: (canvasSize.height - height) / 2 + pan.y,
            width: width,
            height: height
        )
    }

    // DrawingView 使用左上角原点。未翻转的 AppKit 宿主需要把同一画面矩形换到底边原点。
    static func unflippedFrame(for flippedRect: CGRect, in bounds: CGRect) -> CGRect {
        CGRect(
            x: flippedRect.minX,
            y: bounds.height - flippedRect.maxY,
            width: flippedRect.width,
            height: flippedRect.height
        )
    }

    static func hostFrame(for flippedRect: CGRect, in bounds: CGRect, superviewIsFlipped: Bool) -> CGRect {
        superviewIsFlipped ? flippedRect : unflippedFrame(for: flippedRect, in: bounds)
    }

    static func contentsRect(imageRect: CGRect, overlayBounds: CGRect) -> CGRect {
        guard overlayBounds.width > 0, overlayBounds.height > 0,
              imageRect.width > 0, imageRect.height > 0
        else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CGRect(
            x: (imageRect.minX - overlayBounds.minX) / overlayBounds.width,
            y: (imageRect.minY - overlayBounds.minY) / overlayBounds.height,
            width: imageRect.width / overlayBounds.width,
            height: imageRect.height / overlayBounds.height
        )
    }

    static func pinImageRect(imageSize: CGSize, viewSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (viewSize.width - size.width) / 2,
            y: (viewSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }
}

enum LiveTextSupport {
    static var isSupported: Bool {
        ImageAnalyzer.isSupported
    }
}

enum LiveTextAnalyzer {
    static var configuration: ImageAnalyzer.Configuration {
        var configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
        configuration.locales = ["zh-Hans", "zh-Hant", "en-US"]
        return configuration
    }

    static func preparedImage(_ image: CGImage) throws -> CGImage {
        try TextScan.preparedImage(image)
    }

    static func analyze(_ image: CGImage, analyzer: ImageAnalyzer) async throws -> ImageAnalysis {
        try Task.checkCancellation()
        if let cached = LiveTextAnalysisCache.shared.entry(for: image) {
            debugRecordCacheHit(preparedSize: cached.preparedSize)
            return cached.analysis
        }
        let prepared = try preparedImage(image)
        debugRecordAnalysisInput(prepared)
        try Task.checkCancellation()
        let analysis = try await analyzer.analyze(prepared, orientation: .up, configuration: configuration)
        try Task.checkCancellation()
        LiveTextAnalysisCache.shared.store(
            analysis, preparedSize: (prepared.width, prepared.height), for: image)
        return analysis
    }

    static func debugHasCachedAnalysis(for image: CGImage) -> Bool {
        LiveTextAnalysisCache.shared.entry(for: image) != nil
    }

    static func debugReset() {
        debugLastAnalyzedSize = nil
        debugAnalyzePassCount = 0
        debugCacheHitCount = 0
        debugAnalyzerCreateCount = 0
    }

    // 测试用来确认送入 VisionKit 的图像尺寸、缓存命中和 ImageAnalyzer 复用。
    nonisolated(unsafe) static var debugLastAnalyzedSize: (width: Int, height: Int)?
    nonisolated(unsafe) static var debugAnalyzePassCount = 0
    nonisolated(unsafe) static var debugCacheHitCount = 0
    nonisolated(unsafe) static var debugAnalyzerCreateCount = 0

    private static func debugRecordCacheHit(preparedSize: (width: Int, height: Int)) {
        debugCacheHitCount += 1
        debugLastAnalyzedSize = preparedSize
    }

    private static func debugRecordAnalysisInput(_ prepared: CGImage) {
        debugAnalyzePassCount += 1
        debugLastAnalyzedSize = (prepared.width, prepared.height)
    }
}

private final class LiveTextAnalysisCache: @unchecked Sendable {
    static let shared = LiveTextAnalysisCache()
    private let lock = NSLock()
    // Weak keys: the cache must not keep a CGImage alive after the caller releases it.
    private let table = NSMapTable<AnyObject, Entry>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: .strongMemory
    )

    final class Entry {
        let analysis: ImageAnalysis
        let preparedSize: (width: Int, height: Int)
        init(analysis: ImageAnalysis, preparedSize: (width: Int, height: Int)) {
            self.analysis = analysis
            self.preparedSize = preparedSize
        }
    }

    func analysis(for image: CGImage) -> ImageAnalysis? {
        entry(for: image)?.analysis
    }

    func entry(for image: CGImage) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        return table.object(forKey: image)
    }

    func store(_ analysis: ImageAnalysis, preparedSize: (width: Int, height: Int), for image: CGImage) {
        lock.lock()
        defer { lock.unlock() }
        table.setObject(Entry(analysis: analysis, preparedSize: preparedSize), forKey: image)
    }
}

@MainActor
final class LiveTextOverlayHost: NSView, ImageAnalysisOverlayViewDelegate {
    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    let overlay = ImageAnalysisOverlayView()
    var onEscape: (() -> Void)?
    var imageRect: CGRect = .zero {
        didSet { overlay.setContentsRectNeedsUpdate() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        overlay.preferredInteractionTypes = .automaticTextOnly
        overlay.delegate = self
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        overlay.frame = bounds
        overlay.setContentsRectNeedsUpdate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, let superview else { return nil }
        // hitTest 的 point 在 superview 坐标系；overlay.hitTest 需要 host 自身坐标系。
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        return overlay.hitTest(local) ?? overlay
    }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        let rect = imageRect.isEmpty ? bounds : imageRect
        return LiveTextLayout.contentsRect(imageRect: rect, overlayBounds: overlayView.bounds)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        if event.keyCode == 53 {
            onEscape?()
            return false
        }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods.isEmpty, let key = event.charactersIgnoringModifiers?.lowercased(),
           DrawingTool.allCases.contains(where: { $0.key == key })
        {
            return false
        }
        return true
    }

    func apply(_ analysis: ImageAnalysis?) {
        overlay.analysis = analysis
        overlay.selectableItemsHighlighted = analysis != nil
        overlay.preferredInteractionTypes = .automaticTextOnly
        overlay.setContentsRectNeedsUpdate()
    }

    func teardown() {
        onEscape = nil
        overlay.resetSelection()
        overlay.analysis = nil
        overlay.delegate = nil
        overlay.removeFromSuperview()
        removeFromSuperview()
    }
}

@MainActor
final class LiveTextController {
    private(set) var phase: LiveTextPhase = .idle
    private(set) var generation: UInt64 = 0
    private(set) var host: LiveTextOverlayHost?
    private var analysisTask: Task<Void, Never>?
    private var imageProvider: (() async throws -> CGImage)?
    private let imageAnalyzer: ImageAnalyzer
    var onPhaseChange: ((LiveTextPhase) -> Void)?
    var onNotice: ((String) -> Void)?
    var onEscape: (() -> Void)?

    var isActive: Bool { phase == .analyzing || phase == .ready }
    var isOverlayMounted: Bool { host?.superview != nil }
    var selectedText: String { host?.overlay.selectedText ?? "" }
    var hasActiveTextSelection: Bool { host?.overlay.hasActiveTextSelection == true }
    var analyzerIdentity: ObjectIdentifier { ObjectIdentifier(imageAnalyzer) }

    init() {
        imageAnalyzer = ImageAnalyzer()
        LiveTextAnalyzer.debugAnalyzerCreateCount += 1
    }

    func start(
        in parent: NSView,
        imageRect: CGRect,
        imageProvider: @escaping () async throws -> CGImage
    ) {
        guard LiveTextSupport.isSupported else {
            teardown(phase: .unsupported)
            onNotice?(tr("当前设备不支持划词取字"))
            return
        }
        self.imageProvider = imageProvider
        // 先进入 analyzing，mountHost / updateLayout 才能立刻把 overlay 挂上父视图。
        setPhase(.analyzing)
        mountHost(in: parent, imageRect: imageRect)
        analyzeCurrentImage()
    }

    func updateLayout(in parent: NSView, imageRect: CGRect) {
        guard isActive, let host else { return }
        if host.superview !== parent {
            parent.addSubview(host)
        }
        host.frame = LiveTextLayout.hostFrame(
            for: imageRect, in: parent.bounds, superviewIsFlipped: parent.isFlipped)
        host.imageRect = host.bounds
        host.layoutSubtreeIfNeeded()
    }

    func refreshImage() {
        guard isActive else { return }
        analyzeCurrentImage()
    }

    func cancelAnalysis() {
        analysisTask?.cancel()
        analysisTask = nil
        generation += 1
    }

    func copySelectedText(to pasteboard: NSPasteboard) -> Bool {
        guard hasActiveTextSelection else { return false }
        let text = selectedText
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return true
    }

    func teardown(phase: LiveTextPhase = .idle) {
        cancelAnalysis()
        imageProvider = nil
        host?.teardown()
        host = nil
        setPhase(phase)
    }

    private func mountHost(in parent: NSView, imageRect: CGRect) {
        if host == nil {
            let host = LiveTextOverlayHost(frame: .zero)
            host.onEscape = { [weak self] in self?.onEscape?() }
            self.host = host
        }
        updateLayout(in: parent, imageRect: imageRect)
        parent.window?.makeFirstResponder(host?.overlay)
    }

    private func analyzeCurrentImage() {
        guard let imageProvider else { return }
        cancelAnalysis()
        let token = generation
        setPhase(.analyzing)
        onNotice?(tr("正在识别可选取文字…"))
        analysisTask = Task { [weak self] in
            do {
                let image = try await imageProvider()
                try Task.checkCancellation()
                guard let self else { return }
                let analysis = try await self.analyzePrepared(image)
                try Task.checkCancellation()
                self.finish(analysis, token: token)
            } catch is CancellationError {
                return
            } catch {
                self?.fail(error, token: token)
            }
        }
    }

    private func analyzePrepared(_ image: CGImage) async throws -> ImageAnalysis {
        try await LiveTextAnalyzer.analyze(image, analyzer: imageAnalyzer)
    }

    private func finish(_ analysis: ImageAnalysis, token: UInt64) {
        guard token == generation, isActive || phase == .analyzing else { return }
        host?.apply(analysis)
        setPhase(.ready)
        if analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !analysis.hasResults(for: .machineReadableCode)
        {
            onNotice?(tr("未识别到可选取文字"))
        } else {
            onNotice?(tr("拖动即可划词取字，Esc 退出"))
        }
        if let overlay = host?.overlay {
            overlay.window?.makeFirstResponder(overlay)
        }
    }

    private func fail(_ error: Error, token: UInt64) {
        guard token == generation else { return }
        host?.apply(nil)
        setPhase(.failed)
        onNotice?(tr("划词取字失败"))
        _ = error
    }

    private func setPhase(_ phase: LiveTextPhase) {
        guard self.phase != phase else { return }
        self.phase = phase
        onPhaseChange?(phase)
    }
}
