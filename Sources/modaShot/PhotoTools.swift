import AppKit
import SwiftUI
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
final class PinnedImage: ObservableObject {
    let image: CGImage
    private var panel: NSPanel?
    private var base = CGSize.zero
    @Published var zoom: CGFloat = 1 {
        didSet {
            guard let panel, let bounds = panel.screen?.visibleFrame else { return }
            let factor = min(zoom, bounds.width / base.width, bounds.height / base.height)
            let size = CGSize(width: max(210, base.width * factor), height: max(70, base.height * factor))
            var frame = CGRect(origin: panel.frame.origin, size: size)
            frame.origin.x = min(frame.minX, bounds.maxX - frame.width)
            frame.origin.y = min(frame.minY, bounds.maxY - frame.height)
            panel.setFrame(frame, display: true)
        }
    }
    @Published var opacity: CGFloat = 1 { didSet { panel?.alphaValue = opacity } }
    init(image: CGImage) { self.image = image }
    func show(_ screen: NSScreen) {
        let frame = screen.visibleFrame
        let scale = min(
            0.5 * frame.width / CGFloat(image.width), 0.5 * frame.height / CGFloat(image.height),
            1 / screen.backingScaleFactor)
        base = CGSize(width: max(210, CGFloat(image.width) * scale), height: max(70, CGFloat(image.height) * scale))
        let origin = CGPoint(x: frame.midX - base.width / 2, y: frame.midY - base.height / 2)
        panel = floatingPanel(PinView(pin: self), size: base, origin: origin)
        panel?.title = tr("置顶图片")
    }
    func close() {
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
            if event.clickCount == 2 { pin?.zoom = 1 }
            else { window?.performDrag(with: event) }
        }
        override func scrollWheel(with event: NSEvent) {
            guard let pin else { return }
            let factor: CGFloat = event.hasPreciseScrollingDeltas ? 0.006 : 0.10
            pin.zoom = min(4, max(0.25, pin.zoom * exp(event.scrollingDeltaY * factor)))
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
            .overlay(alignment: .bottom) {
                if hover {
                    HStack(spacing: 5) {
                        ToolButton(symbol: "minus.magnifyingglass", title: tr("缩小")) {
                            pin.zoom = max(0.25, pin.zoom / 1.2)
                        }
                        ToolButton(symbol: "plus.magnifyingglass", title: tr("放大")) {
                            pin.zoom = min(4, pin.zoom * 1.2)
                        }
                        Slider(value: $pin.opacity, in: 0.25...1).frame(width: 60).help(tr("透明度"))
                        ToolButton(symbol: "xmark", title: tr("取消置顶")) { pin.close() }
                    }.padding(4).floatingSurface(Capsule()).padding(6)
                }
            }.onHover { hover = $0 }
    }
}
