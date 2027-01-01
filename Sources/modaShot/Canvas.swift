import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

// 选区和裁剪共用八个调整点。坐标保持在当前显示器或图片的有效范围内。
struct BoxDrag {
    enum Kind {
        case fresh, move
        case resize(Int)
    }
    let start: CGPoint
    let initial: CGRect
    let kind: Kind
    init(_ point: CGPoint, selection: CGRect, radius: CGFloat, forceNew: Bool = false) {
        start = point
        initial = selection
        if !forceNew, !selection.isEmpty,
            let handle = selection.handles.firstIndex(where: { $0.distance(to: point) < radius })
        {
            kind = .resize(handle)
        } else if !forceNew && selection.contains(point) {
            kind = .move
        } else {
            kind = .fresh
        }
    }
    func updated(_ point: CGPoint, in limit: CGRect) -> CGRect {
        let q = point.bounded(limit)
        switch kind {
        case .fresh: return CGRect(start.bounded(limit), q)
        case .move:
            let x = min(limit.maxX - initial.width, max(limit.minX, initial.minX + q.x - start.x))
            let y = min(limit.maxY - initial.height, max(limit.minY, initial.minY + q.y - start.y))
            return CGRect(origin: CGPoint(x: x, y: y), size: initial.size)
        case .resize(let i):
            var a = initial.origin
            var b = CGPoint(x: initial.maxX, y: initial.maxY)
            if [0, 6, 7].contains(i) { a.x = q.x }
            if [2, 3, 4].contains(i) { b.x = q.x }
            if [0, 1, 2].contains(i) { a.y = q.y }
            if [4, 5, 6].contains(i) { b.y = q.y }
            return CGRect(a, b)
        }
    }
}

let selectionDim = NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 0.42)

private struct BaseRasterKey: Equatable {
    var crop: CGRect
    var border: BorderStyle
}

@MainActor
private struct CanvasVisualState: Equatable {
    var edits: Edits
    var tool: DrawingTool
    var selection: Int?
    var cropping: CGRect?
    var zoom: CGFloat
    var fitted: CGFloat
    var liveTextActive: Bool
    init(_ model: EditorModel) {
        edits = model.displayedEdits
        tool = model.tool
        selection = model.selection
        cropping = model.cropping
        zoom = model.zoom
        fitted = model.fitted
        liveTextActive = model.liveTextActive
    }
}

func drawSelection(
    _ box: CGRect, within mask: CGRect? = nil, knob: CGFloat = 7, selected: Bool = false, showHandles: Bool = true
) {
    if let mask {
        let p = NSBezierPath(rect: mask)
        p.appendRect(box)
        p.windingRule = .evenOdd
        selectionDim.setFill()
        p.fill()
    }
    guard box.width > 0 && box.height > 0 else { return }
    // 1px 黑外框 + 1px 白内框，确保纯黑终端和纯白网页上选区边界均一眼清晰。
    let outerBorder = NSBezierPath(rect: box.insetBy(dx: -0.5, dy: -0.5))
    NSColor.black.withAlphaComponent(0.78).setStroke()
    outerBorder.lineWidth = 1
    outerBorder.stroke()
    let innerBorder = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5))
    NSColor.white.withAlphaComponent(0.95).setStroke()
    innerBorder.lineWidth = 1
    innerBorder.stroke()
    guard showHandles, knob > 0 else { return }
    for (i, p) in box.handles.enumerated() where !selected || i % 2 == 0 {
        let r = CGRect(x: p.x - knob / 2, y: p.y - knob / 2, width: knob, height: knob)
        let handle = NSBezierPath(roundedRect: r, xRadius: 2.5, yRadius: 2.5)
        Theme.tint.setFill()
        handle.fill()
        NSColor.white.setStroke()
        handle.lineWidth = 1.25
        handle.stroke()
    }
}

func drawEndpointHandles(_ a: CGPoint, _ b: CGPoint, knob: CGFloat = 10) {
    for p in [a, b] {
        let r = CGRect(x: p.x - knob / 2, y: p.y - knob / 2, width: knob, height: knob)
        let outer = NSBezierPath(ovalIn: r.insetBy(dx: -1, dy: -1))
        NSColor.black.withAlphaComponent(0.35).setFill()
        outer.fill()
        let handle = NSBezierPath(ovalIn: r)
        Theme.tint.setFill()
        handle.fill()
        NSColor.white.setStroke()
        handle.lineWidth = 1.8
        handle.stroke()
    }
}

@MainActor
final class AnnotationTextView: NSTextView {
    var placeholder: String = "" { didSet { needsDisplay = true } }
    var onCommit: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(),
            event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter
        {
            let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if mods == .command {
                onCommit?()
                return
            }
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty, let font else { return }
        let color = (textColor ?? .white).withAlphaComponent(0.55)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        let rect = CGRect(origin: .zero, size: bounds.size)
        let size = (placeholder as NSString).size(withAttributes: attrs)
        let drawRect = CGRect(
            x: rect.minX,
            y: max(0, (rect.height - size.height) / 2),
            width: rect.width,
            height: size.height
        )
        (placeholder as NSString).draw(in: drawRect, withAttributes: attrs)
    }
}

@MainActor
final class AnnotationTextOverlay: NSView {
    let ink: Ink
    var cornerRadius: CGFloat
    var outlineWidth: CGFloat
    let textView: AnnotationTextView

    init(ink: Ink, cornerRadius: CGFloat, outlineWidth: CGFloat, textView: AnnotationTextView) {
        self.ink = ink
        self.cornerRadius = cornerRadius
        self.outlineWidth = outlineWidth
        self.textView = textView
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(textView)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard ink.label, let g = NSGraphicsContext.current?.cgContext else { return }
        let inset = ink.outline ? max(1, outlineWidth) : 0
        let pillRect = bounds.insetBy(dx: inset, dy: inset)
        guard pillRect.width > 1, pillRect.height > 1 else { return }
        let path = CGPath(
            roundedRect: pillRect,
            cornerWidth: min(cornerRadius, pillRect.width / 2),
            cornerHeight: min(cornerRadius, pillRect.height / 2),
            transform: nil
        )
        g.saveGState()
        g.setAlpha(ink.opacity)
        if ink.shadow {
            g.setShadow(
                offset: CGSize(width: 0, height: -1.5),
                blur: 4,
                color: NSColor.black.withAlphaComponent(0.3).cgColor
            )
        }
        g.setFillColor(ink.color.cgColor)
        g.addPath(path)
        g.fillPath()
        g.setShadow(offset: .zero, blur: 0, color: nil)
        if ink.outline {
            g.setStrokeColor(NSColor.white.cgColor)
            g.setLineWidth(outlineWidth)
            g.addPath(path)
            g.strokePath()
        }
        g.restoreGState()
    }
}

@MainActor
final class EditorModel: ObservableObject {
    let source: CGImage
    let name: String
    let onChange: (Edits) -> Void
    @Published private(set) var edits: Edits
    @Published private(set) var liveInk: Ink?
    @Published private(set) var liveBorder: BorderStyle?
    var savedEdits: Edits
    var displayedEdits: Edits {
        var state = edits
        if let liveBorder { state.border = liveBorder }
        if let liveInk, let selection, state.marks.indices.contains(selection) {
            state.marks[selection].ink = liveInk
        }
        return state
    }
    var displayedBorder: BorderStyle { liveBorder ?? edits.border }
    var isSliding: Bool { sliding }
    var hasPendingEdits: Bool { displayedEdits != savedEdits || canvas?.isEditingText == true }
    @Published var tool: DrawingTool = .arrow
    @Published var selection: Int?
    @Published var cropping: CGRect?
    @Published var rangeAction: RangeAction?
    @Published var reporting = false
    @Published var background = false
    @Published var inspectorVisible = false
    // 倍率以屏幕像素计。0 表示随窗口缩放，画布布局再换算为点。
    @Published private(set) var zoom: CGFloat = 0
    @Published fileprivate(set) var fitted: CGFloat = 1
    fileprivate var initialCenterPixel: CGPoint?
    @Published var message = ""
    @Published var busy = false
    @Published var liveTextActive = false
    @Published var liveTextPhase: LiveTextPhase = .idle
    @Published var format: UTType = .png
    @Published private var presets: [String: Ink] = [:]
    let settings: ScreenshotSettings?
    var pasteboard: NSPasteboard = .general
    var sourceScale: CGFloat = 1
    private var previous: [Edits] = [], next: [Edits] = []
    private var continuous = false
    private var sliding = false
    private var slidingTool: DrawingTool?
    private var messageTask: Task<Void, Never>?
    var scanTask: Task<Void, Never>?
    private var persistedPath: (url: URL, edits: Edits, scale: CGFloat)?
    weak var canvas: DrawingView?
    let liveText = LiveTextController()
    private var liveTextRecognitionCache: (edits: Edits, image: CGImage)?

    init(
        _ art: Artwork, name: String, sample: Bool = false, settings: ScreenshotSettings? = nil,
        onChange: @escaping (Edits) -> Void
    ) {
        source = art.source
        edits = art.edits
        savedEdits = art.edits
        self.name = name
        self.onChange = onChange
        self.settings = settings
        settings?.$inks.assign(to: &$presets)
        liveText.onPhaseChange = { [weak self] phase in
            self?.liveTextPhase = phase
        }
        liveText.onNotice = { [weak self] text in
            self?.notify(text)
        }
        liveText.onEscape = { [weak self] in
            self?.exitLiveText()
        }
        if sample && art.edits == Artwork(art.source, sample: true).edits {
            for i in art.edits.marks.indices {
                var state = art.edits
                state.marks = Array(state.marks.prefix(i))
                previous.append(state)
            }
            selection = art.edits.marks.indices.last
        }
    }
    var artwork: Artwork {
        var a = Artwork(source)
        a.edits = displayedEdits
        return a
    }
    var selected: Mark? { selection.flatMap { displayedEdits.marks.indices.contains($0) ? displayedEdits.marks[$0] : nil } }
    var activeTool: DrawingTool { selected?.tool ?? tool }
    var newInk: Ink { presets[tool.key] ?? Ink(tool) }
    var ink: Ink { liveInk ?? selected?.ink ?? newInk }
    var autoRedactInk: Ink {
        if let saved = presets[DrawingTool.mosaic.key] { return saved }
        var ink = Ink(.mosaic)
        ink.redact = .solid
        return ink
    }
    var canUndo: Bool { !previous.isEmpty }
    var canRedo: Bool { !next.isEmpty }
    var isCropping: Bool { cropping != nil || tool == .crop }
    var zoomFactor: CGFloat { zoom > 0 ? zoom : fitted }
    var scale: CGFloat { canvas?.scale ?? zoomFactor }

    func startScreenshotZoom(from preview: PreviewViewport?) {
        if let preview {
            guard !preview.isFitted else { return }
            zoom = preview.zoom
            initialCenterPixel = preview.centerPixel
        } else if settings?.output.previewSize == OutputPreferences.actualPixels {
            zoom = 1
        }
    }

    func setZoom(_ factor: CGFloat, at anchor: CGPoint? = nil) {
        let previous = scale
        zoom = factor == 0 ? 0 : min(ImageZoom.maximum, max(ImageZoom.minimum(fit: fitted), factor))
        canvas?.zoomChanged(from: previous, at: anchor)
    }
    func notify(_ text: String) {
        messageTask?.cancel()
        message = text
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.7))
            if !Task.isCancelled { self?.message = "" }
        }
    }
    func choose(_ value: DrawingTool) {
        canvas?.finishEditing()
        discardLivePreview()
        exitLiveText()
        tool = value
        selection = nil
        background = false
        cropping = nil
        canvas?.window?.makeFirstResponder(canvas)
    }
    func replace(_ updated: Edits, coalescing: Bool = false) {
        discardLivePreview()
        guard edits != updated else { return }
        exitLiveText()
        if !continuous || !coalescing {
            previous.append(edits)
            if previous.count > 60 { previous.removeFirst() }
        }
        continuous = coalescing
        next.removeAll()
        edits = updated
        liveTextRecognitionCache = nil
        onChange(edits)
    }
    func sliderEditingChanged(_ editing: Bool) {
        sliding = editing
        guard !editing else { return }
        commitLivePreview()
        continuous = false
        if let key = slidingTool?.key, let ink = presets[key] { settings?.store(ink, for: key) }
        slidingTool = nil
    }
    func undo(_ redo: Bool = false) {
        canvas?.finishEditing()
        discardLivePreview()
        exitLiveText()
        continuous = false
        selection = nil
        cropping = nil
        if redo, let state = next.popLast() {
            previous.append(edits)
            edits = state
        } else if !redo, let state = previous.popLast() {
            next.append(edits)
            edits = state
        }
        liveTextRecognitionCache = nil
        onChange(edits)
    }
    func updateInk(_ value: Ink, slider: Bool = false) {
        if slider && sliding {
            liveInk = value
            slidingTool = activeTool
            presets[activeTool.key] = value
            canvas?.refreshFromModel()
            return
        }
        if let selection, selected != nil {
            var state = edits
            state.marks[selection].ink = value
            replace(state, coalescing: slider)
        }
        let key = activeTool.key
        if let settings, settings.rememberStyles {
            settings.store(value, for: key)
        } else {
            presets[key] = value
        }
    }
    func updateBorder(_ value: BorderStyle, slider: Bool = false) {
        if slider && sliding {
            liveBorder = value
            canvas?.refreshFromModel()
            return
        }
        var state = edits
        state.border = value
        replace(state, coalescing: slider)
    }
    private func commitLivePreview() {
        let pendingInk = liveInk
        let pendingBorder = liveBorder
        liveInk = nil
        liveBorder = nil
        if let pendingBorder {
            var state = edits
            state.border = pendingBorder
            replace(state, coalescing: true)
        }
        if let pendingInk, let selection, edits.marks.indices.contains(selection) {
            var state = edits
            state.marks[selection].ink = pendingInk
            replace(state, coalescing: pendingBorder != nil)
        }
    }
    private func discardLivePreview() {
        liveInk = nil
        liveBorder = nil
    }
    enum EscapeOutcome: Equatable {
        case exitedLiveText
        case exitedTextEdit
        case clearedSelectionOrTool
        case closeWindow
    }

    func resolveEscape(isEditingText: Bool, hasDraftOrDrag: Bool) -> EscapeOutcome {
        if liveTextActive {
            return .exitedLiveText
        }
        if isEditingText || hasDraftOrDrag {
            return .exitedTextEdit
        }
        if selection != nil || tool != .select || cropping != nil {
            return .clearedSelectionOrTool
        }
        return .closeWindow
    }

    func put(_ mark: Mark, at index: Int? = nil) {
        var state = edits
        if let index {
            state.marks[index] = mark
            selection = index
        } else {
            state.marks.append(mark)
            selection = state.marks.count - 1
        }
        replace(state)
    }
    // 选区工具条与编辑器底栏共用一组粗细档位，只高亮最接近当前值的一档。
    func seedPersistedFile(_ saved: (url: URL, scale: CGFloat)?, edits: Edits) {
        guard let saved, saved.url.pathExtension.lowercased() == "png",
              FileManager.default.fileExists(atPath: saved.url.path) else { return }
        persistedPath = (saved.url, edits, saved.scale)
    }
    func existingPersistedFile(for edits: Edits, scale: CGFloat) -> URL? {
        guard let persistedPath, persistedPath.edits == edits, persistedPath.scale == scale,
              FileManager.default.fileExists(atPath: persistedPath.url.path) else { return nil }
        return persistedPath.url
    }
    func recordPersistedFile(_ url: URL, edits: Edits, scale: CGFloat) {
        guard url.pathExtension.lowercased() == "png" else { return }
        persistedPath = (url, edits, scale)
    }
    var sizePresets: [CGFloat] {
        switch activeTool {
        case .mosaic: [6, 12, 20]
        case .text, .number: [16, 24, 36]
        case .marker: [10, 18, 28]
        default: [2, 4, 7]
        }
    }
    var sizeLabel: String {
        switch activeTool {
        case .number: tr("直径")
        case .text: tr("字号")
        case .mosaic: ink.redact == .blur ? tr("模糊强度") : tr("马赛克大小")
        default: tr("粗细")
        }
    }
    private var usesFontSize: Bool { [.text, .number].contains(activeTool) }
    var selectedPreset: CGFloat? {
        let current = usesFontSize ? ink.fontSize : ink.width
        return sizePresets.min { abs($0 - current) < abs($1 - current) }
    }
    func applyPreset(_ value: CGFloat) {
        var updated = ink
        if usesFontSize { updated.fontSize = value } else { updated.width = value }
        updateInk(updated)
    }
    @discardableResult
    func adjustStyleSize(by direction: CGFloat) -> Bool {
        let tool = activeTool
        guard tool != .select, tool != .crop, !(tool == .mosaic && ink.redact == .solid) else { return false }
        let sign: CGFloat = direction < 0 ? -1 : 1
        var updated = ink
        let value: CGFloat
        if [.text, .number].contains(tool) {
            value = min(64, max(10, (updated.fontSize + sign * 2).rounded()))
            updated.fontSize = value
        } else {
            let range: ClosedRange<CGFloat> = tool == .mosaic ? 3...40 : 1...(tool == .marker ? 36 : 14)
            let step: CGFloat = (tool == .mosaic || tool == .marker) ? 2 : 1
            value = min(range.upperBound, max(range.lowerBound, (updated.width + sign * step).rounded()))
            updated.width = value
        }
        if updated != ink { updateInk(updated) }
        notify("\(sizeLabel) \(Int(value)) px")
        return true
    }
    @discardableResult
    func duplicateSelected() -> Bool {
        guard let mark = selected else { return false }
        let step = max(12, (20 * artwork.unit).rounded())
        let bounds = edits.crop
        var copy = mark.moved(step, step)
        let box = copy.bounds(artwork.unit)
        let dx = max(bounds.minX - box.minX, min(0, bounds.maxX - box.maxX))
        let dy = max(bounds.minY - box.minY, min(0, bounds.maxY - box.maxY))
        if dx != 0 || dy != 0 { copy = copy.moved(dx, dy) }
        put(copy)
        return true
    }
    func delete() {
        if let selection, selected != nil {
            var state = edits
            state.marks.remove(at: selection)
            self.selection = nil
            replace(state)
        }
    }
    func applyCrop() {
        guard let box = cropping, box.width >= 2, box.height >= 2 else { return }
        var state = edits
        state.crop = box.integral.intersection(edits.crop)
        replace(state)
        zoom = 0
        choose(.select)
    }

    func toggleLiveText() {
        if liveTextActive { exitLiveText() } else { enterLiveText() }
    }

    func enterLiveText() {
        canvas?.finishEditing()
        discardLivePreview()
        guard LiveTextSupport.isSupported else {
            liveText.teardown(phase: .unsupported)
            liveTextActive = false
            liveTextPhase = .unsupported
            notify(tr("当前设备不支持划词取字"))
            return
        }
        liveTextActive = true
        cropping = nil
        selection = nil
        canvas?.syncLiveTextOverlay()
        canvas?.window?.makeFirstResponder(liveText.host?.overlay ?? canvas)
    }

    func exitLiveText() {
        guard liveTextActive || liveText.isOverlayMounted || liveText.phase != .idle else { return }
        liveText.teardown()
        liveTextActive = false
        liveTextPhase = .idle
        canvas?.window?.makeFirstResponder(canvas)
        canvas?.needsDisplay = true
    }

    func cachedLiveTextRecognitionImage(for edits: Edits) -> CGImage? {
        guard let cache = liveTextRecognitionCache, cache.edits == edits else { return nil }
        return cache.image
    }

    func storeLiveTextRecognitionImage(_ image: CGImage, edits: Edits) {
        liveTextRecognitionCache = (edits, image)
    }

    @discardableResult
    func copyLiveTextSelection(pasteboard: NSPasteboard? = nil) -> Bool {
        guard liveTextActive else { return false }
        let copied = liveText.copySelectedText(to: pasteboard ?? self.pasteboard)
        if copied { notify(tr("已复制所选文字")) }
        return copied
    }
}

struct ImageCanvas: NSViewRepresentable {
    @ObservedObject var model: EditorModel
    var smooth: Bool = true
    func makeNSView(context: Context) -> DrawingView { DrawingView(model: model) }
    func updateNSView(_ view: DrawingView, context: Context) {
        view.smooth = smooth
        view.refreshFromModel()
    }
}

@MainActor
final class DrawingView: NSView, NSTextViewDelegate {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    let model: EditorModel
    private var draft: Mark?
    private var original: Mark?
    private var start: CGPoint = .zero
    private var pan: CGPoint = .zero
    var smooth = true {
        didSet { if smooth != oldValue { needsDisplay = true } }
    }
    private var backingScale: CGFloat { window?.backingScaleFactor ?? 1 }
    private var panOrigin: CGPoint?
    private var spaceDown = false
    private var boxDrag: BoxDrag?
    private var endpointIndex: Int?
    private var originalBox: CGRect?
    static let endpointHitRadius: CGFloat = 14
    var isEditingText: Bool { editing != nil }
    var editingTextView: NSTextView? { editing?.overlay.textView }
    var editingOverlay: AnnotationTextOverlay? { editing?.overlay }
    var isTextInputActive: Bool {
        isEditingText || MainWindow.isTextResponder(window?.firstResponder)
    }
    private var editing: (overlay: AnnotationTextOverlay, point: CGPoint, index: Int?, ink: Ink)?
    private var insertingNewline = false
    private var cachedTool: DrawingTool?
    private let mosaicCache = NSCache<NSString, CGImage>()
    private weak var capture: SelectionView?
    private var lastVisual: CanvasVisualState?
    private var baseRaster: CGImage?
    private var baseRasterKey: BaseRasterKey?
    private var windowObservers: [NSObjectProtocol] = []
    var cachedBaseRaster: CGImage? { baseRaster }
    func exportBaseRaster(for artwork: Artwork) -> CGImage? {
        ensureBaseRaster(for: artwork)
        let key = BaseRasterKey(crop: artwork.edits.crop, border: artwork.edits.border)
        guard baseRasterKey == key else { return nil }
        return baseRaster
    }

    init(model: EditorModel, capture: SelectionView? = nil) {
        self.model = model
        self.capture = capture
        super.init(frame: .zero)
        mosaicCache.totalCostLimit = Artwork.mosaicCacheCostLimit(for: model.source)
        mosaicCache.countLimit = Artwork.mosaicCacheCountLimit
        model.canvas = self
        wantsLayer = true
        if capture == nil { registerForDraggedTypes([.fileURL, .png, .tiff]) }
    }
    required init?(coder: NSCoder) { nil }
    deinit {
        let center = NotificationCenter.default
        for observer in windowObservers { center.removeObserver(observer) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        unobserveWindow()
        guard let window else {
            if model.canvas === self { model.liveText.teardown() }
            releaseEditorCaches()
            return
        }
        window.makeFirstResponder(model.liveTextActive ? (model.liveText.host?.overlay ?? self) : self)
        refresh()
        let center = NotificationCenter.default
        windowObservers.append(
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.releaseEditorCaches() }
            })
        windowObservers.append(
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main)
            { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, !window.occlusionState.contains(.visible) else { return }
                    self.releaseEditorCaches()
                }
            })
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh()
    }
    override func viewDidHide() {
        super.viewDidHide()
        releaseEditorCaches()
    }
    private func unobserveWindow() {
        let center = NotificationCenter.default
        for observer in windowObservers { center.removeObserver(observer) }
        windowObservers.removeAll()
    }
    func releaseEditorCaches() {
        mosaicCache.removeAllObjects()
        baseRaster = nil
        baseRasterKey = nil
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refresh()
    }
    override func setFrameOrigin(_ newOrigin: NSPoint) {
        let moved = frame.origin != newOrigin
        super.setFrameOrigin(newOrigin)
        if moved && capture != nil { needsDisplay = true }
    }
    override func resetCursorRects() {
        let cursor: NSCursor =
            model.liveTextActive ? .iBeam
            : spaceDown ? .openHand : model.tool == .select ? .arrow : model.tool == .text ? .iBeam : .crosshair
        addCursorRect(bounds, cursor: cursor)
    }
    var displayedArtworkRect: CGRect { artworkRect }
    var displayedPan: CGPoint { pan }
    func syncLiveTextOverlay() {
        guard capture == nil else { return }
        guard model.liveTextActive else {
            if model.liveText.isOverlayMounted { model.liveText.teardown() }
            return
        }
        if model.liveText.isOverlayMounted {
            model.liveText.updateLayout(in: self, imageRect: artworkRect)
            return
        }
        let snapshot = model.artwork
        let cached = model.cachedLiveTextRecognitionImage(for: snapshot.edits)
        model.liveText.start(in: self, imageRect: artworkRect) { [weak model] in
            if let cached { return cached }
            let image = try await TextScan.runOffMain { try TextScan.renderForRecognition(snapshot) }
            await MainActor.run {
                model?.storeLiveTextRecognitionImage(image, edits: snapshot.edits)
            }
            return image
        }
    }
    private var fit: CGFloat {
        let size = model.displayedEdits.output.size
        let inset = min(24, max(12, bounds.width * 0.018))
        return max(0.01, min((bounds.width - 2 * inset) / size.width, (bounds.height - 2 * inset) / size.height, 2))
    }
    fileprivate var scale: CGFloat {
        if capture != nil { return 1 / model.sourceScale }
        return model.zoom == 0 ? fit : model.zoom / backingScale
    }
    // 选区只改变可见范围。标注和撤销记录始终使用显示器左上角为原点的像素坐标。
    private var drawingBounds: CGRect {
        if capture != nil { return frame.applying(CGAffineTransform(scaleX: model.sourceScale, y: model.sourceScale)) }
        return model.displayedEdits.crop
    }
    private var artworkRect: CGRect {
        let w = model.displayedEdits.output.width * scale
        let h = model.displayedEdits.output.height * scale
        var point = CGPoint(x: (bounds.width - w) / 2 + pan.x, y: (bounds.height - h) / 2 + pan.y)
        if capture == nil, model.zoom == 1, window != nil {
            let pixel = convertToBacking(point)
            point = convertFromBacking(CGPoint(x: pixel.x.rounded(), y: pixel.y.rounded()))
        }
        return CGRect(origin: point, size: CGSize(width: w, height: h))
    }
    private var imageOffset: CGPoint {
        if capture != nil { return CGPoint(x: -frame.minX, y: -frame.minY) }
        let d = model.displayedEdits.displacement
        return artworkRect.origin.offset(d.x * scale, d.y * scale)
    }
    private func sourceDirtyRect(_ dirtyRect: NSRect) -> CGRect {
        CGRect(
            x: (dirtyRect.minX - imageOffset.x) / scale,
            y: (dirtyRect.minY - imageOffset.y) / scale,
            width: dirtyRect.width / scale,
            height: dirtyRect.height / scale
        ).insetBy(dx: -2, dy: -2)
    }
    private func ensureBaseRaster(for artwork: Artwork) {
        let key = BaseRasterKey(crop: artwork.edits.crop, border: artwork.edits.border)
        if baseRaster != nil, baseRasterKey == key { return }
        baseRaster = try? artwork.renderBase()
        baseRasterKey = key
    }
    private var mosaicPreviewMark: Mark? {
        if let draft, draft.tool == .mosaic { return draft }
        if model.isSliding, let selected = model.selected, selected.tool == .mosaic { return selected }
        return nil
    }
    private func toScreen(_ r: CGRect) -> CGRect {
        CGRect(
            x: imageOffset.x + r.minX * scale, y: imageOffset.y + r.minY * scale, width: r.width * scale,
            height: r.height * scale)
    }
    private func toScreen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: imageOffset.x + p.x * scale, y: imageOffset.y + p.y * scale)
    }
    private func sourcePoint(_ event: NSEvent) -> CGPoint {
        let q = convert(event.locationInWindow, from: nil)
        return CGPoint(x: (q.x - imageOffset.x) / scale, y: (q.y - imageOffset.y) / scale)
    }
    fileprivate func zoomChanged(from previous: CGFloat, at anchor: CGPoint?) {
        guard capture == nil else { return }
        let center = bounds.center
        let anchor = anchor ?? center
        let ratio = scale / previous
        pan.x = pan.x * ratio + (anchor.x - center.x) * (1 - ratio)
        pan.y = pan.y * ratio + (anchor.y - center.y) * (1 - ratio)
        refresh()
    }
    func refresh() {
        refresh(forceDisplay: true)
    }
    // SwiftUI 和状态提示会频繁刷新模型。只有画面相关字段变化时才重绘整张画布。
    func refreshFromModel() {
        refresh(forceDisplay: false)
    }
    private func refresh(forceDisplay: Bool) {
        if cachedTool != model.tool {
            cachedTool = model.tool
            window?.invalidateCursorRects(for: self)
        }
        if capture == nil { updateViewport() }
        if editing != nil { layoutTextOverlay() }
        let visual = CanvasVisualState(model)
        if forceDisplay || lastVisual != visual { needsDisplay = true }
        lastVisual = visual
        syncLiveTextOverlay()
    }
    private func updateViewport() {
        if let focus = model.initialCenterPixel, window != nil, bounds.width > 20, bounds.height > 20 {
            let center = model.displayedEdits.output.center
            pan = CGPoint(x: (center.x - focus.x) * scale, y: (center.y - focus.y) * scale)
            model.initialCenterPixel = nil
        }
        if model.zoom == 0 { pan = .zero }
        let maxX = max(0, (artworkRect.width - bounds.width) / 2 + 12)
        let maxY = max(0, (artworkRect.height - bounds.height) / 2 + 12)
        pan = pan.bounded(CGRect(x: -maxX, y: -maxY, width: 2 * maxX, height: 2 * maxY))
        if model.fitted != fit * backingScale && bounds.width > 20 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.model.canvas === self else { return }
                let fitted = self.fit * self.backingScale
                if self.model.fitted != fitted { self.model.fitted = fitted }
            }
        }
    }
    func refreshCapture() {
        mosaicCache.removeAllObjects()
        baseRaster = nil
        baseRasterKey = nil
        needsDisplay = true
    }
    private func drawWorkspace(_ dirtyRect: NSRect, in g: CGContext) {
        Theme.workspace.setFill()
        dirtyRect.fill()
        let r = artworkRect
        let radius: CGFloat = model.tool == .crop ? 0 : 13
        let shape = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        g.saveGState()
        g.setShadow(
            offset: CGSize(width: 0, height: -5), blur: 16,
            color: NSColor(hex: 0x172135).withAlphaComponent(0.15).cgColor)
        g.setFillColor(NSColor.white.cgColor)
        g.addPath(shape)
        g.fillPath()
        g.restoreGState()
        g.addPath(shape)
        g.clip()
        g.translateBy(x: r.minX, y: r.minY)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let g = NSGraphicsContext.current?.cgContext else { return }
        g.saveGState()
        if capture != nil {
            g.clear(dirtyRect)
            g.translateBy(x: imageOffset.x, y: imageOffset.y)
        } else {
            drawWorkspace(dirtyRect, in: g)
        }
        g.scaleBy(x: scale, y: scale)
        g.interpolationQuality = draft == nil ? .high : .medium
        var artwork = model.artwork
        if let draft {
            if original != nil, let i = model.selection {
                artwork.edits.marks[i] = draft
            } else {
                artwork.edits.marks.append(draft)
            }
        }
        if let editingIndex = editing?.index, artwork.edits.marks.indices.contains(editingIndex) {
            artwork.edits.marks.remove(at: editingIndex)
        }
        let dirty = sourceDirtyRect(dirtyRect)
        let preview = mosaicPreviewMark
        if let capture {
            if let frame = capture.session?.frame(for: capture.display) {
                var frozen = Artwork(frame.image)
                frozen.edits = artwork.edits
                frozen.edits.crop = drawingBounds
                frozen.drawMarks(
                    in: g, mosaicCache: mosaicCache, dirtyRect: dirty, mosaicPreview: preview)
            } else {
                artwork.edits.crop = drawingBounds
                artwork.drawMarks(in: g, mosaicCache: nil, livePreview: true, dirtyRect: dirty)
            }
        } else {
            ensureBaseRaster(for: artwork)
            g.interpolationQuality = ImageZoom.interpolation(zoom: scale * backingScale, smooth: smooth)
            if let baseRaster {
                g.drawUpright(baseRaster, in: CGRect(origin: .zero, size: artwork.edits.output.size))
                g.interpolationQuality = draft == nil ? .high : .medium
                g.saveGState()
                artwork.clipMarks(in: g)
                artwork.drawMarks(
                    in: g, mosaicCache: mosaicCache, dirtyRect: dirty, mosaicPreview: preview)
                g.restoreGState()
            } else {
                artwork.draw(in: g, mosaicCache: mosaicCache)
            }
        }
        g.restoreGState()
        if let box = model.cropping { drawSelection(toScreen(box), within: toScreen(model.displayedEdits.crop)) }
        if editing == nil, model.tool == .select, let mark = draft ?? model.selected {
            switch mark.handleKind {
            case .endpoints:
                drawEndpointHandles(toScreen(mark.a), toScreen(mark.b))
            case .corners:
                drawSelection(toScreen(mark.bounds(artwork.unit)).insetBy(dx: -5, dy: -5), selected: true, showHandles: true)
            case .none:
                drawSelection(toScreen(mark.bounds(artwork.unit)).insetBy(dx: -5, dy: -5), selected: true, showHandles: false)
            }
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point) else { return nil }
        guard target === self, let capture else { return target }
        if capture.selection.handles.contains(where: { $0.distance(to: point) < capture.handleRadius }) { return nil }
        guard model.tool == .select else { return self }
        let pixel = point.applying(CGAffineTransform(scaleX: model.sourceScale, y: model.sourceScale))
        let unit = model.artwork.unit
        if let mark = model.selected {
            switch mark.handleKind {
            case .endpoints:
                let radius = Self.endpointHitRadius / scale
                if mark.a.distance(to: pixel) < radius || mark.b.distance(to: pixel) < radius { return self }
            case .corners:
                if mark.bounds(unit).handles.enumerated().contains(where: {
                    $0.offset % 2 == 0 && $0.element.distance(to: pixel) < 13 / scale
                }) { return self }
            case .none:
                break
            }
        }
        return model.edits.marks.contains { $0.hit(pixel, unit: unit, radius: 5 / scale) } ? self : nil
    }
    override func mouseDown(with event: NSEvent) {
        if model.liveTextActive { return }
        finishEditing()
        window?.makeFirstResponder(self)
        let q = sourcePoint(event)
        if spaceDown {
            panOrigin = event.locationInWindow.offset(-pan.x, pan.y)
            return
        }
        if model.tool == .crop {
            boxDrag = BoxDrag(q, selection: model.cropping ?? .zero, radius: 10 / scale)
            return
        }
        let unit = model.artwork.unit
        start = q
        original = nil
        draft = nil
        endpointIndex = nil
        if model.tool == .select, let mark = model.selected {
            switch mark.handleKind {
            case .endpoints:
                let distA = mark.a.distance(to: q)
                let distB = mark.b.distance(to: q)
                let hitRadius = Self.endpointHitRadius / scale
                if min(distA, distB) < hitRadius {
                    endpointIndex = distA <= distB ? 0 : 1
                    original = mark
                    return
                }
            case .corners:
                let box = mark.bounds(unit)
                if box.handles.enumerated().contains(where: {
                    $0.offset % 2 == 0 && $0.element.distance(to: q) < 13 / scale
                }) {
                    boxDrag = BoxDrag(q, selection: box, radius: 14 / scale)
                    original = mark
                    originalBox = box
                    return
                }
            case .none:
                break
            }
        }
        guard drawingBounds.contains(q) else {
            model.selection = nil
            return
        }
        let hit = model.edits.marks.lastIndex { $0.hit(q, unit: unit, radius: 5 / scale) }
        if let hit, event.clickCount == 2, model.edits.marks[hit].tool == .text {
            beginText(at: model.edits.marks[hit].a, index: hit)
            return
        }
        switch model.tool {
        case .select:
            model.selection = hit
            original = model.selected
            model.background = false
        case .number:
            let next = model.edits.marks.filter { $0.tool == .number }.compactMap { Int($0.text) }.max() ?? 0
            model.put(Mark(tool: .number, a: q, b: q, ink: model.newInk, text: String(next + 1)))
        case .text: beginText(at: q, index: nil)
        default:
            draft = Mark(tool: model.tool, a: q, b: q, ink: model.newInk)
            model.selection = nil
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if let origin = panOrigin {
            pan = CGPoint(x: event.locationInWindow.x - origin.x, y: origin.y - event.locationInWindow.y)
            refresh()
            return
        }
        // 画笔每次追加轨迹点，保留旧草稿会触发整条轨迹的写时复制。
        let previous: Mark?
        switch (draft ?? original)?.tool {
        case .pen, .marker: previous = nil
        default: previous = draft ?? original
        }
        var q = sourcePoint(event).bounded(drawingBounds)
        if let endpointIndex, let original {
            var target = q
            if event.modifierFlags.contains(.shift), [.arrow, .line].contains(original.tool) {
                let anchor = endpointIndex == 0 ? original.b : original.a
                let dx = target.x - anchor.x
                let dy = target.y - anchor.y
                let angle = (atan2(dy, dx) * 4 / .pi).rounded() * .pi / 4
                let d = hypot(dx, dy)
                target = anchor.offset(d * cos(angle), d * sin(angle)).bounded(drawingBounds)
            } else if original.tool == .measure {
                let anchor = endpointIndex == 0 ? original.b : original.a
                let dx = abs(target.x - anchor.x), dy = abs(target.y - anchor.y)
                if event.modifierFlags.contains(.shift) || min(dx, dy) * scale < 4 {
                    if dx >= dy { target.y = anchor.y } else { target.x = anchor.x }
                }
            }
            draft = original.updatingEndpoint(endpointIndex, to: target)
        } else if let boxDrag {
            let r = boxDrag.updated(q, in: drawingBounds)
            if model.tool == .crop {
                model.cropping = r
            } else if var mark = original, let old = originalBox {
                func adjust(_ p: CGPoint) -> CGPoint {
                    CGPoint(
                        x: r.minX + (p.x - old.minX) * r.width / max(old.width, 0.01),
                        y: r.minY + (p.y - old.minY) * r.height / max(old.height, 0.01))
                }
                mark.a = adjust(mark.a)
                mark.b = adjust(mark.b)
                draft = mark
            }
        } else if let original {
            draft = original.moved(q.x - start.x, q.y - start.y)
        } else if draft != nil {
            if event.modifierFlags.contains(.shift) {
                let dx = q.x - start.x
                let dy = q.y - start.y
                if [.rect, .oval].contains(model.tool) {
                    let d = min(abs(dx), abs(dy))
                    q = start.offset(dx < 0 ? -d : d, dy < 0 ? -d : d)
                }
                if [.arrow, .line].contains(model.tool) {
                    let angle = (atan2(dy, dx) * 4 / .pi).rounded() * .pi / 4
                    let d = hypot(dx, dy)
                    q = start.offset(d * cos(angle), d * sin(angle)).bounded(drawingBounds)
                }
            }
            if model.tool == .measure {
                let dx = abs(q.x - start.x), dy = abs(q.y - start.y)
                if event.modifierFlags.contains(.shift) || min(dx, dy) * scale < 4 {
                    if dx >= dy { q.y = start.y } else { q.x = start.x }
                }
            }
            if [.pen, .marker].contains(model.tool) { draft?.trail.append(q) }
            draft?.b = q
        }
        if let draft {
            let unit = model.artwork.unit
            let margin: CGFloat
            switch draft.tool {
            case .measure: margin = 110 * unit
            case .arrow: margin = (draft.ink.width * 6 + 20) * unit
            default: margin = (draft.ink.width + 18) * unit
            }
            if let previous {
                let changed = previous.bounds(unit).union(draft.bounds(unit)).insetBy(dx: -margin, dy: -margin)
                setNeedsDisplay(toScreen(changed).insetBy(dx: -14, dy: -14))
            } else if [.pen, .marker].contains(draft.tool) {
                // 只重绘新增笔段，避免长轨迹每帧复制整条路径并重绘整张图。
                let last = draft.trail.dropLast().last ?? draft.a
                let changed = CGRect(last, draft.b).insetBy(dx: -margin, dy: -margin)
                setNeedsDisplay(toScreen(changed).insetBy(dx: -14, dy: -14))
            } else {
                needsDisplay = true
            }
        } else {
            needsDisplay = true
        }
    }
    override func mouseUp(with event: NSEvent) {
        defer {
            panOrigin = nil
            boxDrag = nil
            endpointIndex = nil
            originalBox = nil
            draft = nil
            original = nil
            needsDisplay = true
        }
        if let draft, original != nil || draft.a.distance(to: draft.b) * scale > 1 || !draft.trail.isEmpty {
            model.put(draft, at: original == nil ? nil : model.selection)
        }
        if let crop = model.cropping, crop.width < 2 || crop.height < 2 { model.cropping = nil }
    }
    func beginText(at point: CGPoint, index: Int?) {
        finishEditing()
        let initialText = index.map { model.edits.marks[$0].text } ?? ""
        let ink = index.map { model.edits.marks[$0].ink } ?? model.newInk
        let fontSize = ink.fontSize * model.artwork.unit * scale
        let font = ink.font.font(size: fontSize, bold: ink.bold)
        let textColor = ink.label ? ink.color.readableText : ink.color
        let style = NSMutableParagraphStyle()
        style.alignment = .center

        let textView = AnnotationTextView(frame: .zero)
        textView.string = initialText
        textView.font = font
        textView.textColor = textColor
        textView.insertionPointColor = textColor
        textView.backgroundColor = .clear
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
        )
        textView.defaultParagraphStyle = style
        textView.alignment = .center
        textView.typingAttributes = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
        textView.placeholder = tr("输入标注，↩ 确认，⇧↩ 换行")
        textView.delegate = self
        textView.onCommit = { [weak self] in
            self?.finishEditing(cancel: false)
        }

        let outlineWidth = ink.outline ? max(1, model.artwork.unit * scale * 2) : 0
        let cornerRadius = fontSize * 0.46
        let overlay = AnnotationTextOverlay(
            ink: ink, cornerRadius: cornerRadius, outlineWidth: outlineWidth, textView: textView
        )
        let host: NSView = capture ?? self
        editing = (overlay, point, index, ink)
        host.addSubview(overlay)
        layoutTextOverlay()
        window?.makeFirstResponder(textView)
        if !initialText.isEmpty {
            textView.selectAll(nil)
        }
        needsDisplay = true
    }

    func layoutTextOverlay() {
        guard let edit = editing else { return }
        let host: NSView = capture ?? self
        let ink = edit.ink
        let fontSize = ink.fontSize * model.artwork.unit * scale
        let font = ink.font.font(size: fontSize, bold: ink.bold)
        let textColor = ink.label ? ink.color.readableText : ink.color
        let tv = edit.overlay.textView
        let style = NSMutableParagraphStyle()
        style.alignment = .center

        if tv.font != font {
            tv.font = font
        }
        tv.typingAttributes = [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: style,
        ]
        if let storage = tv.textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            let currentFont = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            if currentFont != font {
                let selected = tv.selectedRange()
                storage.beginEditing()
                storage.addAttribute(.font, value: font, range: fullRange)
                storage.endEditing()
                tv.setSelectedRange(selected)
            }
        }

        edit.overlay.cornerRadius = fontSize * 0.46
        edit.overlay.outlineWidth = ink.outline ? max(1, model.artwork.unit * scale * 2) : 0

        let padX: CGFloat = ink.label ? fontSize * 0.66 : max(6, fontSize * 0.25)
        let padY: CGFloat = ink.label ? fontSize * 0.28 : max(4, fontSize * 0.16)
        // 与 Mark.textSize / Artwork.draw 保持完全一致：仅在显式换行符处换行，避免长单行提交瞬间跳变。
        let measureText = tv.string.isEmpty ? tv.placeholder : tv.string
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: style]
        let rect = (measureText as NSString).boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let extraTrailingLine: CGFloat = tv.string.hasSuffix("\n") ? lineHeight : 0
        let textW = max(ceil(rect.width) + 6, tv.string.isEmpty ? ceil(rect.width) + 6 : 28)
        let textH = max(lineHeight, ceil(rect.height) + extraTrailingLine)

        let overlayW = textW + padX * 2
        let overlayH = textH + padY * 2
        let center = convert(imageOffset.offset(edit.point.x * scale, edit.point.y * scale), to: host)
        let x = center.x - overlayW / 2
        let y = center.y - overlayH / 2
        let clampedX = overlayW <= host.bounds.width - 8 ? max(4, min(host.bounds.width - overlayW - 4, x)) : x
        let clampedY = overlayH <= host.bounds.height - 8 ? max(4, min(host.bounds.height - overlayH - 4, y)) : y
        edit.overlay.frame = CGRect(x: clampedX, y: clampedY, width: overlayW, height: overlayH)
        tv.frame = CGRect(
            x: (overlayW - textW) / 2,
            y: max(padY, (overlayH - textH) / 2),
            width: textW,
            height: max(lineHeight, overlayH - padY * 2)
        )
        tv.textContainer?.containerSize = CGSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
        )
        edit.overlay.needsDisplay = true
    }

    func finishEditing(cancel: Bool = false) {
        guard let edit = editing else { return }
        editing = nil
        let rawText = edit.overlay.textView.string
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        edit.overlay.textView.delegate = nil
        edit.overlay.textView.onCommit = nil
        edit.overlay.removeFromSuperview()
        window?.makeFirstResponder(self)
        if !cancel && !text.isEmpty {
            var mark =
                edit.index.map { model.edits.marks[$0] }
                ?? Mark(tool: .text, a: edit.point, b: edit.point, ink: edit.ink)
            mark.text = text
            let box = mark.bounds(model.artwork.unit)
            let crop = drawingBounds
            let dx = max(crop.minX - box.minX, min(0, crop.maxX - box.maxX))
            let dy = max(crop.minY - box.minY, min(0, crop.maxY - box.maxY))
            model.put(mark.moved(dx, dy), at: edit.index)
        }
        needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        layoutTextOverlay()
    }

    func textDidEndEditing(_ notification: Notification) {
        guard !insertingNewline,
            let tv = notification.object as? NSTextView,
            tv === editing?.overlay.textView
        else { return }
        if tv.hasMarkedText() { return }
        finishEditing()
    }

    private func insertLiteralNewline(in textView: NSTextView) {
        let range = textView.selectedRange()
        guard textView.shouldChangeText(in: range, replacementString: "\n") else { return }
        insertingNewline = true
        defer { insertingNewline = false }
        textView.textStorage?.replaceCharacters(in: range, with: "\n")
        textView.setSelectedRange(NSRange(location: range.location + 1, length: 0))
        textView.didChangeText()
        layoutTextOverlay()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(cancelOperation(_:)) {
            finishEditing(cancel: true)
            return true
        }
        if commandSelector == #selector(insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                insertLiteralNewline(in: textView)
                return true
            }
            finishEditing(cancel: false)
            return true
        }
        if commandSelector == #selector(insertLineBreak(_:)) {
            insertLiteralNewline(in: textView)
            return true
        }
        return false
    }
    override func magnify(with event: NSEvent) {
        if capture == nil { zoomAroundPointer(event) }
    }
    private func zoomAroundPointer(_ event: NSEvent) {
        let anchor = convert(event.locationInWindow, from: nil)
        model.setZoom(scale * backingScale * ImageZoom.multiplier(for: event), at: anchor)
    }
    override func scrollWheel(with event: NSEvent) {
        guard capture == nil else { return }
        if event.modifierFlags.contains(.command) {
            zoomAroundPointer(event)
        } else {
            let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
            pan = pan.offset(event.scrollingDeltaX * step, event.scrollingDeltaY * step)
            refresh()
        }
    }
    @discardableResult
    func handleEditorKey(_ event: NSEvent) -> Bool {
        guard capture == nil, !isTextInputActive else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(event.keyCode)
        let key = event.charactersIgnoringModifiers?.lowercased()
        let canCopyAndClose = !model.isCropping && !model.reporting && model.rangeAction == nil && window?.attachedSheet == nil
        if mods == .command {
            if code == kVK_ANSI_D || key == "d" { _ = model.duplicateSelected(); return true }
            if (code == kVK_Return || code == kVK_ANSI_KeypadEnter) && !event.isARepeat && canCopyAndClose {
                model.copyImage(close: true); return true
            }
            return false
        }
        guard mods.isEmpty else { return false }
        if code == kVK_ANSI_LeftBracket || key == "[" { _ = model.adjustStyleSize(by: -1); return true }
        if code == kVK_ANSI_RightBracket || key == "]" { _ = model.adjustStyleSize(by: 1); return true }
        if code == kVK_ANSI_I || key == "i" { if !event.isARepeat { model.inspectorVisible.toggle() }; return true }
        if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            guard !event.isARepeat else { return true }
            if model.isCropping { model.applyCrop() } else if canCopyAndClose { model.copyImage(close: true) }
            return true
        }
        return false
    }
    override func keyDown(with event: NSEvent) {
        if let capture {
            if event.keyCode == 53 && (draft != nil || boxDrag != nil || endpointIndex != nil) {
                draft = nil
                original = nil
                boxDrag = nil
                endpointIndex = nil
                needsDisplay = true
                return
            }
            switch event.keyCode {
            case 51, 117: break
            case 123...126 where model.selected != nil && !event.modifierFlags.contains(.option): break
            default: capture.keyDown(with: event); return
            }
        }
        if isTextInputActive {
            super.keyDown(with: event)
            return
        }
        if handleEditorKey(event) { return }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if mods.intersection([.command, .control, .option]).isEmpty {
            switch event.keyCode {
            case 49:
                spaceDown = true
                window?.invalidateCursorRects(for: self)
                return
            case 53:
                let outcome = model.resolveEscape(
                    isEditingText: false,
                    hasDraftOrDrag: draft != nil || boxDrag != nil || endpointIndex != nil
                )
                draft = nil
                original = nil
                boxDrag = nil
                endpointIndex = nil
                switch outcome {
                case .exitedLiveText:
                    model.exitLiveText()
                case .exitedTextEdit:
                    needsDisplay = true
                case .clearedSelectionOrTool:
                    model.choose(.select)
                case .closeWindow:
                    window?.performClose(nil)
                }
                return
            case 51, 117:
                model.delete()
                return
            case 123...126:
                if let mark = model.selected, let index = model.selection {
                    let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
                    model.put(
                        mark.moved(
                            event.keyCode == 123 ? -step : event.keyCode == 124 ? step : 0,
                            event.keyCode == 126 ? -step : event.keyCode == 125 ? step : 0), at: index)
                }
                return
            default: break
            }
            if let tool = DrawingTool.allCases.first(where: { $0.key == key }) {
                model.choose(tool)
                return
            }
        }
        super.keyDown(with: event)
    }
    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spaceDown = false
            window?.invalidateCursorRects(for: self)
        } else {
            super.keyUp(with: event)
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // 从工具栏拖回自己的画布时取消拖放，避免把当前成图再打开一次。
        if let window, (sender.draggingSource as? NSView)?.window === window { return [] }
        return .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        Studio.shared.importPasteboard(sender.draggingPasteboard)
    }
}
