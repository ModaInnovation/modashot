import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct RecognizedLine {
    let text: String
    let box: CGRect
    var sensitive: Bool {
        let compact = text.filter { !$0.isWhitespace && !"()-（）".contains($0) }
        return compact.range(
            of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|[0-9]{7,}"#, options: .regularExpression) != nil
    }
}

enum TextScan {
    static func content(_ image: CGImage, qr: Bool) throws -> String {
        if !qr { return try read(image).map(\.text).joined(separator: "\n") }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue).joined(separator: "\n")
    }
    static func read(_ image: CGImage) throws -> [RecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = VNImageRectForNormalizedRect(observation.boundingBox, image.width, image.height)
            return RecognizedLine(
                text: text,
                box: CGRect(x: box.minX, y: CGFloat(image.height) - box.maxY, width: box.width, height: box.height))
        }
    }
}

extension EditorModel {
    func scan(redact: Bool) {
        guard !busy else { return }
        canvas?.finishEditing()
        let snapshot = artwork
        busy = true
        let request = redact ? nil : ClipboardRequest()
        notify(tr("正在识别文字…"))
        Task {
            defer { busy = false }
            do {
                let lines = try await Task.detached(priority: .userInitiated) {
                    try TextScan.read(snapshot.render())
                }.value
                guard snapshot.edits == edits, canvas?.window != nil else {
                    notify(tr("画布已更新，请重新识别"))
                    return
                }
                if redact {
                    applyMasks(lines)
                } else {
                    guard !lines.isEmpty else {
                        notify(tr("未识别到文字"))
                        return
                    }
                    let text = lines.map(\.text).joined(separator: "\n")
                    do { try request?.write([text as NSString]) } catch is CancellationError { return }
                    notify(tr("已复制 %ld 行文字", lines.count))
                }
            } catch { Studio.shared.error(error) }
        }
    }
    func applyMasks(_ lines: [RecognizedLine]) {
        var next = edits
        let offset = edits.displacement
        for line in lines where line.sensitive {
            let margin = max(4, line.box.height * 0.15)
            let box = line.box.offsetBy(dx: -offset.x, dy: -offset.y).insetBy(dx: -margin, dy: -margin)
                .intersection(edits.crop)
            guard !box.isEmpty else { continue }
            var ink = Ink(.mosaic)
            ink.fill = true
            next.marks.append(Mark(tool: .mosaic, a: box.origin, b: CGPoint(x: box.maxX, y: box.maxY), ink: ink))
        }
        let count = next.marks.count - edits.marks.count
        guard count > 0 else {
            notify(tr("未识别到手机号或邮箱"))
            return
        }
        choose(.select)
        replace(next)
        notify(tr("已遮挡 %ld 行，请核对结果", count))
    }
    func pin() {
        guard !busy else { return }
        canvas?.finishEditing()
        busy = true
        let snapshot = artwork
        Task {
            defer { busy = false }
            do {
                let image = try await Task.detached(priority: .userInitiated) { try snapshot.render() }.value
                if let screen = canvas?.window?.screen { PinnedImage(image: image).show(screen) }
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
    override func cancelOperation(_ sender: Any?) { pin?.close() }
}

@MainActor
final class PinnedImage: ObservableObject {
    static let minZoom: CGFloat = 0.25
    static let maxZoom: CGFloat = 4
    let image: CGImage
    private(set) var panel: PinPanel?
    private var base = CGSize.zero
    private var feedbackTask: Task<Void, Never>?
    var pasteboard: NSPasteboard = .general
    var chooseDestination: (String, UTType) -> ExportDestination? = ExportDestination.choose
    @Published private(set) var notice = ""
    @Published private(set) var working = false
    @Published var zoom: CGFloat = 1 {
        didSet {
            guard let panel, base.width > 0, base.height > 0, let bounds = panel.screen?.visibleFrame else { return }
            let factor = min(zoom, bounds.width / base.width, bounds.height / base.height)
            let size = CGSize(width: max(210, base.width * factor), height: max(70, base.height * factor))
            var frame = CGRect(origin: panel.frame.origin, size: size)
            frame.origin.x = max(bounds.minX, min(frame.minX, bounds.maxX - frame.width))
            frame.origin.y = max(bounds.minY, min(frame.minY, bounds.maxY - frame.height))
            panel.setFrame(frame, display: true)
        }
    }
    @Published var opacity: CGFloat = 1 { didSet { panel?.alphaValue = opacity } }
    init(image: CGImage) { self.image = image }
    func setZoom(_ value: CGFloat) { zoom = min(Self.maxZoom, max(Self.minZoom, value)) }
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
    func copyImage(pasteboard: NSPasteboard? = nil) {
        guard !working else { return }
        working = true
        let art = Artwork(image)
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
    func saveImage() {
        guard !working else { return }
        let type = Studio.shared.settings.format.type
        let name = Studio.shared.settings.fileName(tr("置顶图片"))
        guard let destination = chooseDestination(name, type) else { return }
        working = true
        let art = Artwork(image)
        Task {
            defer { working = false }
            do {
                try await ImageActions.save(art, to: destination, type: type, scale: 1)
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
            case kVK_ANSI_C: copyImage()
            case kVK_ANSI_S: saveImage()
            case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: zoomIn()
            case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: zoomOut()
            case kVK_ANSI_0, kVK_ANSI_Keypad0: resetZoom()
            default: return false
            }
            return true
        }
        if mods == [.command, .shift] || mods == .shift {
            guard code == kVK_ANSI_Equal || key == "+" else { return false }
            zoomIn(); return true
        }
        guard mods.isEmpty else { return false }
        if code == kVK_Escape { close(); return true }
        if code == kVK_ANSI_Equal || code == kVK_ANSI_KeypadPlus || key == "+" || key == "=" { zoomIn(); return true }
        if code == kVK_ANSI_Minus || code == kVK_ANSI_KeypadMinus || key == "-" { zoomOut(); return true }
        if code == kVK_ANSI_0 || code == kVK_ANSI_Keypad0 || key == "0" { resetZoom(); return true }
        return false
    }
    func show(_ screen: NSScreen) {
        let frame = screen.visibleFrame
        let scale = min(
            0.5 * frame.width / CGFloat(image.width), 0.5 * frame.height / CGFloat(image.height),
            1 / screen.backingScaleFactor)
        base = CGSize(width: max(210, CGFloat(image.width) * scale), height: max(70, CGFloat(image.height) * scale))
        let origin = CGPoint(x: frame.midX - base.width / 2, y: frame.midY - base.height / 2)
        let panel = PinPanel(
            contentRect: CGRect(origin: origin, size: base), styleMask: [.borderless],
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
        let view = NSHostingView(rootView: PinView(pin: self).appLocale().preferredColorScheme(.light))
        view.sizingOptions = []
        panel.contentView = view
        panel.setFrame(CGRect(origin: origin, size: base), display: true)
        panel.orderFrontRegardless()
        self.panel = panel
    }
    func close() {
        feedbackTask?.cancel()
        panel?.pin = nil
        panel?.contentView = nil
        panel?.close()
        panel = nil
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
            }.help(tr("保存背景预设"))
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
        override func mouseDown(with event: NSEvent) {
            window?.makeKey()
            if event.clickCount == 2 { pin?.resetZoom() }
            else { window?.performDrag(with: event) }
        }
        override func scrollWheel(with event: NSEvent) {
            guard let pin else { return }
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 0.006 : 0.10
            pin.setZoom(pin.zoom * exp(event.scrollingDeltaY * factor))
        }
    }
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.pin = pin }
}

struct PinView: View {
    @ObservedObject var pin: PinnedImage
    @ViewState private var hover = false
    var body: some View {
        Image(decorative: pin.image, scale: 1).resizable().scaledToFit()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white).clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay { PinGestures(pin: pin) }
            .overlay(alignment: .top) {
                if !pin.notice.isEmpty {
                    Label(pin.notice, systemImage: "checkmark.circle.fill").lineLimit(1).font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 7).floatingSurface(Capsule()).padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if hover {
                    HStack(spacing: 5) {
                        ToolButton(symbol: "minus.magnifyingglass", title: tr("缩小")) { pin.zoomOut() }
                        ToolButton(symbol: "plus.magnifyingglass", title: tr("放大")) { pin.zoomIn() }
                        Slider(value: $pin.opacity, in: 0.25...1).frame(width: 60).help(tr("透明度"))
                        ToolButton(symbol: "xmark", title: tr("取消置顶")) { pin.close() }
                    }.padding(4).floatingSurface(Capsule()).padding(6)
                }
            }.onHover { hover = $0 }
    }
}
