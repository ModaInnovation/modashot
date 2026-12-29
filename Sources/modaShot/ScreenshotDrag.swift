import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 缩略图和接收方读取的两种表示都来自起拖时的同一份成图。
final class ScreenshotDrag: NSObject, NSPasteboardItemDataProvider {
    let artwork: Artwork
    let name: String
    let scale: CGFloat
    private let directory: URL
    private let file: DragFileCache
    private var imageType: NSPasteboard.PasteboardType { .init(file.type.identifier) }
    private let lock = NSLock()
    private var transferError: Error?
    var error: Error? { lock.withLock { transferError } }

    init(artwork: Artwork, name: String, type: UTType, scale: CGFloat, directory: URL) {
        self.artwork = artwork
        self.name = name
        self.scale = scale
        self.file = DragFileCache(type: type)
        self.directory = directory
    }

    @MainActor convenience init(editor: EditorModel, directory: URL) {
        editor.canvas?.finishEditing()
        let scale = editor.settings?.output.saveAtOne == true ? editor.sourceScale : 1
        self.init(artwork: editor.artwork, name: editor.name, type: editor.format, scale: scale, directory: directory)
    }

    func pasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.fileURL, imageType])
        return item
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .fileURL || type == imageType else { return }
        do {
            let url = try file.resolve(name: name, in: directory, scale: scale) { artwork }
            let data = type == .fileURL ? url.dataRepresentation : try Data(contentsOf: url, options: .mappedIfSafe)
            guard item.setData(data, forType: type) else { throw ShotError(tr("无法编码图片。")) }
        } catch {
            lock.withLock { transferError = error }
        }
    }

    @MainActor func draggingItem(at point: CGPoint) throws -> NSDraggingItem {
        let size = artwork.edits.output.size
        let ratio = max(1, size.width / 160, size.height / 112)
        let thumbnail = try artwork.render(scale: max(1, ratio / 2))
        let width = max(1, size.width / ratio)
        let height = max(1, size.height / ratio)
        let frame = CGRect(x: point.x - min(12, width / 2), y: point.y - min(12, height / 2),
            width: width, height: height)
        let item = NSDraggingItem(pasteboardWriter: pasteboardItem())
        item.setDraggingFrame(frame, contents: NSImage(cgImage: thumbnail, size: frame.size))
        return item
    }
}

struct ScreenshotDragButton: NSViewRepresentable {
    enum Origin {
        case editor(EditorModel)
        case selection(SelectionSession)
    }

    let origin: Origin

    func makeNSView(context: Context) -> Button {
        Button(origin: origin)
    }

    func updateNSView(_ button: Button, context: Context) {
        button.origin = origin
        button.isEnabled = context.environment.isEnabled
        button.refreshThumbnailIfNeeded()
        button.setAccessibilityLabel(tr("拖出图片"))
        switch origin {
        case .editor:
            button.toolTip = tr("拖出图片，或点按复制为文件")
        case .selection:
            button.toolTip = tr("拖出并复制截图，取消拖放后仍可粘贴")
        }
        button.setAccessibilityHelp(button.toolTip)
    }

    final class Button: NSButton, NSDraggingSource {
        var origin: Origin
        private var press: NSEvent?
        private var activeDrag: ScreenshotDrag?
        private weak var hiddenEditor: MainWindow?
        private var trackingAreaRef: NSTrackingArea?
        private var isHovered = false
        private var cachedThumb: (sourceID: ObjectIdentifier, crop: CGRect, image: CGImage)?

        init(origin: Origin) {
            self.origin = origin
            super.init(frame: .zero)
            isBordered = false
            imagePosition = .imageOnly
            switch origin {
            case .editor:
                image = nil
                refreshThumbnailIfNeeded()
            case .selection:
                image = ActionGlyph.dragImage.image(size: 15.5)
                contentTintColor = NSColor.white.withAlphaComponent(0.84)
            }
            target = self
            action = #selector(copyScreenshot)
        }

        required init?(coder: NSCoder) { nil }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: isEnabled ? .openHand : .arrow)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingAreaRef = area
        }

        override func mouseEntered(with event: NSEvent) {
            isHovered = true
            updateHoverAppearance()
        }

        override func mouseExited(with event: NSEvent) {
            isHovered = false
            updateHoverAppearance()
        }

        override func highlight(_ flag: Bool) {
            super.highlight(flag)
            needsDisplay = true
        }

        private func updateHoverAppearance() {
            if case .selection = origin {
                contentTintColor = NSColor.white.withAlphaComponent(isHovered && isEnabled ? 1.0 : 0.84)
            }
            needsDisplay = true
        }

        func refreshThumbnailIfNeeded() {
            guard case .editor(let editor) = origin else { return }
            let src = editor.source
            let srcBounds = CGRect(x: 0, y: 0, width: src.width, height: src.height)
            let cropRect = editor.edits.crop.integral.intersection(srcBounds)
            let sourceID = ObjectIdentifier(src)
            if let cached = cachedThumb, cached.sourceID == sourceID, cached.crop == cropRect {
                return
            }
            guard src.width >= 2, src.height >= 2,
                cropRect.width >= 2, cropRect.height >= 2,
                let cropped = src.cropping(to: cropRect)
            else {
                cachedThumb = nil
                image = ActionGlyph.dragImage.image(size: 16, strokeWidthRatio: 1.9 / 24.0)
                needsDisplay = true
                return
            }
            let targetW = 48
            let targetH = 36
            if let ctx = Artwork.bitmap(targetW, targetH, colorSpace: src.colorSpace) {
                let scale = max(CGFloat(targetW) / CGFloat(cropped.width), CGFloat(targetH) / CGFloat(cropped.height))
                let drawW = CGFloat(cropped.width) * scale
                let drawH = CGFloat(cropped.height) * scale
                let drawRect = CGRect(
                    x: (CGFloat(targetW) - drawW) / 2,
                    y: (CGFloat(targetH) - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
                ctx.interpolationQuality = .medium
                ctx.draw(cropped, in: drawRect)
                if let thumb = ctx.makeImage() {
                    cachedThumb = (sourceID, cropRect, thumb)
                    image = nil
                    needsDisplay = true
                    return
                }
            }
            cachedThumb = nil
            image = ActionGlyph.dragImage.image(size: 16, strokeWidthRatio: 1.9 / 24.0)
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext else {
                super.draw(dirtyRect)
                return
            }
            switch origin {
            case .selection:
                let alpha: CGFloat = isHighlighted ? 0.16 : (isHovered && isEnabled ? 0.10 : 0)
                if alpha > 0 {
                    let pill = CGRect(x: (bounds.width - 26) / 2, y: (bounds.height - 26) / 2, width: 26, height: 26)
                    ctx.saveGState()
                    ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
                    ctx.addPath(CGPath(ellipseIn: pill, transform: nil))
                    ctx.fillPath()
                    ctx.restoreGState()
                }
                super.draw(dirtyRect)
            case .editor:
                let bgAlpha: CGFloat = isHighlighted ? 0.14 : (isHovered && isEnabled ? 0.08 : 0)
                if bgAlpha > 0 {
                    let bgRect = bounds.insetBy(dx: 1, dy: 1)
                    ctx.saveGState()
                    ctx.setFillColor(NSColor.labelColor.withAlphaComponent(bgAlpha).cgColor)
                    ctx.addPath(CGPath(roundedRect: bgRect, cornerWidth: 7, cornerHeight: 7, transform: nil))
                    ctx.fillPath()
                    ctx.restoreGState()
                }
                if let thumb = cachedThumb?.image {
                    let cardRect = CGRect(
                        x: (bounds.width - 24) / 2,
                        y: (bounds.height - 18) / 2,
                        width: 24,
                        height: 18
                    )
                    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
                    ctx.saveGState()
                    if !isEnabled { ctx.setAlpha(0.4) }
                    ctx.addPath(cardPath)
                    ctx.clip()
                    ctx.draw(thumb, in: cardRect)
                    ctx.restoreGState()

                    ctx.saveGState()
                    if !isEnabled { ctx.setAlpha(0.4) }
                    let strokeRect = cardRect.insetBy(dx: 0.375, dy: 0.375)
                    let strokePath = CGPath(roundedRect: strokeRect, cornerWidth: 3.625, cornerHeight: 3.625, transform: nil)
                    ctx.addPath(strokePath)
                    ctx.setStrokeColor(NSColor.labelColor.withAlphaComponent(0.24).cgColor)
                    ctx.setLineWidth(0.75)
                    ctx.strokePath()
                    ctx.restoreGState()
                } else {
                    super.draw(dirtyRect)
                }
            }
        }

        @objc private func copyScreenshot() {
            switch origin {
            case .editor(let editor): editor.copyImage(as: .file)
            case .selection(let picker): picker.confirm(action: .clipboard)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            press = event
            highlight(true)
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, self.press === event, NSEvent.pressedMouseButtons & 1 != 0 else { return }
                self.startDragging(with: event)
            }
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil; highlight(false) }
            if press != nil, isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) {
                copyScreenshot()
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = press?.locationInWindow else { return }
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
            startDragging(with: event)
        }

        private func startDragging(with event: NSEvent) {
            press = nil
            highlight(false)
            guard isEnabled, window?.isVisible == true else { return }
            switch origin {
            case .editor(let editor):
                guard !editor.busy, editor.cropping == nil else { return }
                do {
                    try begin(ScreenshotDrag(editor: editor, directory: Studio.shared.sessionURL), event: event)
                } catch { Studio.shared.error(error) }
            case .selection(let picker):
                picker.dragSelection { [weak self] drag in
                    // 实时截图可能在松手后才返回。此时仍按复制交付，不能再发起拖动。
                    guard NSEvent.pressedMouseButtons & 1 != 0 else { return }
                    try self?.begin(drag, event: event)
                }
            }
        }

        private func begin(_ drag: ScreenshotDrag, event: NSEvent) throws {
            let item = try drag.draggingItem(at: convert(event.locationInWindow, from: nil))
            activeDrag = drag
            let session = beginDraggingSession(with: [item], event: event, source: self)
            if case .selection = origin { session.animatesToStartingPositionsOnCancelOrFail = false }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }

        func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
            hideEditor()
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            finishDrag(operation)
        }

        func hideEditor() {
            guard case .editor(let editor) = origin, let window = window as? MainWindow, window.editor === editor else { return }
            // 工具栏在窗口隐藏期间可能重新布局，结束时仍要操作原窗口。
            hiddenEditor = window
            window.orderOut(nil)
        }

        func finishDrag(_ operation: NSDragOperation) {
            let error = activeDrag?.error
            activeDrag = nil
            if let window = hiddenEditor, case .editor(let editor) = origin, window.editor === editor {
                hiddenEditor = nil
                if operation.isEmpty || error != nil {
                    Studio.shared.presentWindow(window)
                } else {
                    window.close()
                }
            }
            if let error { Studio.shared.error(error) }
        }
    }
}
