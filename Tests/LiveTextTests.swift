import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import modaShot

@Suite("Live Text selection", .serialized)
struct LiveTextTests {
    private static func makeImage(width: Int = 320, height: Int = 180, text: String = "LIVE TEXT 划词") throws -> CGImage {
        let ctx = try #require(Artwork.bitmap(width, height))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 28, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        (text as NSString).draw(at: CGPoint(x: 24, y: 72), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        return try #require(ctx.makeImage())
    }

    private static func keyEvent(_ code: Int, _ chars: String = "", flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false,
            keyCode: UInt16(code))!
    }

    @Test("Overlay alignment math tracks zoom, pan, crop, border, and pin fit")
    func overlayAlignmentMath() {
        let canvas = CGSize(width: 800, height: 600)
        let fitted = LiveTextLayout.editorArtworkRect(
            outputSize: CGSize(width: 400, height: 200), scale: 1, canvasSize: canvas, pan: .zero)
        #expect(fitted == CGRect(x: 200, y: 200, width: 400, height: 200))

        let zoomed = LiveTextLayout.editorArtworkRect(
            outputSize: CGSize(width: 400, height: 200), scale: 1.5, canvasSize: canvas, pan: CGPoint(x: 12, y: -8))
        #expect(zoomed == CGRect(x: 112, y: 142, width: 600, height: 300))

        let croppedOutput = CGSize(width: 180, height: 90)
        let cropped = LiveTextLayout.editorArtworkRect(
            outputSize: croppedOutput, scale: 2, canvasSize: canvas, pan: .zero)
        #expect(cropped.size == CGSize(width: 360, height: 180))
        #expect(cropped.midX == 400 && cropped.midY == 300)

        let bordered = LiveTextLayout.editorArtworkRect(
            outputSize: CGSize(width: 400 + 48, height: 200 + 48), scale: 1, canvasSize: canvas, pan: .zero)
        #expect(bordered.width == 448 && bordered.height == 248)

        let unflipped = LiveTextLayout.unflippedFrame(for: fitted, in: CGRect(origin: .zero, size: canvas))
        #expect(unflipped == CGRect(x: 200, y: 200, width: 400, height: 200))
        let topRect = CGRect(x: 10, y: 20, width: 100, height: 40)
        #expect(
            LiveTextLayout.unflippedFrame(for: topRect, in: CGRect(x: 0, y: 0, width: 800, height: 600))
                == CGRect(x: 10, y: 540, width: 100, height: 40))
        #expect(LiveTextLayout.hostFrame(for: topRect, in: CGRect(x: 0, y: 0, width: 800, height: 600), superviewIsFlipped: true) == topRect)

        let contents = LiveTextLayout.contentsRect(
            imageRect: CGRect(x: 20, y: 10, width: 160, height: 80),
            overlayBounds: CGRect(x: 0, y: 0, width: 200, height: 100))
        #expect(contents == CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        #expect(LiveTextLayout.contentsRect(imageRect: .zero, overlayBounds: .zero) == CGRect(x: 0, y: 0, width: 1, height: 1))

        let pinFit = LiveTextLayout.pinImageRect(
            imageSize: CGSize(width: 400, height: 200), viewSize: CGSize(width: 200, height: 200))
        #expect(pinFit == CGRect(x: 0, y: 50, width: 200, height: 100))
    }

    @Test("Editor Live Text enters, exits on Esc or tool switch, and stays aligned after zoom")
    @MainActor func editorModeTransitionsAndAlignment() async throws {
        let image = try Self.makeImage()
        let model = EditorModel(Artwork(image), name: "live-text-editor") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        model.setZoom(1)
        canvas.refresh()

        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: false) != .exitedLiveText)
        model.enterLiveText()
        if !LiveTextSupport.isSupported {
            #expect(!model.liveTextActive && model.liveTextPhase == .unsupported)
            #expect(model.message == tr("当前设备不支持划词取字"))
            return
        }

        #expect(model.liveTextActive)
        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: false) == .exitedLiveText)
        canvas.refresh()
        #expect(model.liveText.isOverlayMounted)
        let expected = LiveTextLayout.editorArtworkRect(
            outputSize: model.edits.output.size, scale: canvas.displayedArtworkRect.width / model.edits.output.width,
            canvasSize: canvas.bounds.size, pan: canvas.displayedPan)
        #expect(canvas.displayedArtworkRect == expected)
        if let host = model.liveText.host {
            let hostFrame = LiveTextLayout.hostFrame(
                for: canvas.displayedArtworkRect, in: canvas.bounds, superviewIsFlipped: canvas.isFlipped)
            #expect(host.frame == hostFrame)
            #expect(host.overlay.bounds.size == canvas.displayedArtworkRect.size)
        }

        model.setZoom(1.5)
        canvas.refresh()
        #expect(model.liveTextActive && model.liveText.isOverlayMounted)
        #expect(model.liveText.host?.frame.size == canvas.displayedArtworkRect.size)

        canvas.keyDown(with: Self.keyEvent(kVK_Escape))
        #expect(!model.liveTextActive && !model.liveText.isOverlayMounted && model.liveText.phase == .idle)

        model.enterLiveText()
        #expect(model.liveTextActive)
        model.choose(.pen)
        #expect(!model.liveTextActive && model.tool == .pen && !model.liveText.isOverlayMounted)

        model.choose(.select)
        model.enterLiveText()
        var edited = model.edits
        edited.crop = CGRect(x: 10, y: 10, width: 200, height: 100)
        model.replace(edited)
        #expect(!model.liveTextActive && !model.liveText.isOverlayMounted)
    }

    @Test("Leaving Live Text cancels analysis and releases the overlay")
    @MainActor func cancellationAndCleanup() async throws {
        let image = try Self.makeImage(width: 640, height: 360)
        let model = EditorModel(Artwork(image), name: "live-text-cancel") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 900, height: 640)
        canvas.refresh()

        model.enterLiveText()
        if !LiveTextSupport.isSupported {
            #expect(model.liveTextPhase == .unsupported)
            #expect(!model.liveText.isOverlayMounted)
            return
        }
        #expect(model.liveTextActive)
        let generation = model.liveText.generation
        model.exitLiveText()
        #expect(!model.liveTextActive)
        #expect(model.liveText.generation > generation)
        #expect(!model.liveText.isOverlayMounted)
        #expect(model.liveText.host == nil)
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.liveText.phase == .idle)
        #expect(model.liveText.host == nil)

        model.enterLiveText()
        canvas.viewDidMoveToWindow()
        #expect(model.liveTextActive && model.liveText.host == nil)
        model.exitLiveText()
        #expect(!model.liveTextActive && model.liveText.host == nil)
    }

    @Test("Pinned image Live Text toggles with Esc and keeps copy-all OCR available")
    @MainActor func pinToggleEscapeAndCleanup() async throws {
        let image = try Self.makeImage()
        let pin = PinnedImage(image: image)
        pin.enterLiveText()
        if !LiveTextSupport.isSupported {
            #expect(!pin.liveTextActive && pin.liveTextPhase == .unsupported)
            #expect(pin.notice == tr("当前设备不支持划词取字"))
            return
        }
        #expect(pin.liveTextActive)
        #expect(pin.handleKeyEvent(Self.keyEvent(kVK_Escape)))
        #expect(!pin.liveTextActive && pin.liveText.phase == .idle && pin.liveText.host == nil)

        pin.enterLiveText()
        pin.toggleLiveText()
        #expect(!pin.liveTextActive)

        if let screen = NSScreen.main {
            pin.show(screen)
            pin.enterLiveText()
            for _ in 0..<20 where pin.liveTextActive && !pin.liveText.isOverlayMounted {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(pin.liveTextActive)
            #expect(pin.panel?.isMovableByWindowBackground == false)
            #expect(pin.handleKeyEvent(Self.keyEvent(kVK_Escape)))
            #expect(pin.panel != nil && !pin.liveTextActive)
            #expect(pin.panel?.isMovableByWindowBackground == true)
            pin.close()
            #expect(pin.liveText.host == nil && pin.liveTextHost == nil)
        }
    }

    @Test("Unsupported Live Text never crashes and existing OCR entry points stay intact")
    @MainActor func unsupportedAndExistingOCRSurface() throws {
        _ = LiveTextSupport.isSupported
        let image = try Self.makeImage(width: 80, height: 40, text: "OCR")
        let model = EditorModel(Artwork(image), name: "live-text-ocr") { _ in }
        model.scan(redact: false)
        #expect(model.busy)
        model.busy = false

        let win = MainWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.editor = model
        win.configureToolbar()
        let toolbar = try #require(win.toolbar)
        let scanItem = try #require(toolbar.items.first { $0.itemIdentifier == .scanText })
        let liveItem = try #require(toolbar.items.first { $0.itemIdentifier == .liveText })
        #expect(!(scanItem is NSMenuToolbarItem) && scanItem.action != nil && scanItem.label == tr("识别文字"))
        #expect(liveItem.action != nil && liveItem.label == tr("划词取字"))
        win.editor = nil
        win.contentView = nil
    }
}
