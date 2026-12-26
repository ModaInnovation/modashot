import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Synchronization
import Testing
import VisionKit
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
        #expect(model.liveText.isOverlayMounted)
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
        let board = NSPasteboard.withUniqueName()
        defer {
            model.cancelScan()
            board.releaseGlobally()
        }
        model.pasteboard = board
        model.scan(redact: false)
        #expect(model.busy)
        model.busy = false

        let win = MainWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        defer { win.close() }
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

    @Test("start() mounts the overlay immediately and a follow-up sync does not restart analysis")
    @MainActor func startMountsOverlayWithoutDuplicateAnalysis() async throws {
        let image = try Self.makeImage()
        let parent = DrawingView(model: EditorModel(Artwork(image), name: "live-text-start") { _ in })
        parent.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let controller = LiveTextController()
        var providerCalls = 0
        let imageRect = CGRect(x: 180, y: 140, width: 420, height: 220)

        controller.start(in: parent, imageRect: imageRect) {
            providerCalls += 1
            return image
        }
        if !LiveTextSupport.isSupported {
            #expect(controller.phase == .unsupported && !controller.isOverlayMounted)
            return
        }

        #expect(controller.isOverlayMounted)
        #expect(controller.host?.superview === parent)
        #expect(controller.phase == .analyzing || controller.phase == .ready)
        let mountedFrame = try #require(controller.host?.frame)
        #expect(mountedFrame == LiveTextLayout.hostFrame(
            for: imageRect, in: parent.bounds, superviewIsFlipped: parent.isFlipped))
        #expect(mountedFrame.origin != .zero)

        let generation = controller.generation
        controller.updateLayout(in: parent, imageRect: imageRect)
        for _ in 0..<40 where providerCalls == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(providerCalls == 1)
        controller.updateLayout(in: parent, imageRect: imageRect)
        try await Task.sleep(for: .milliseconds(80))
        #expect(providerCalls == 1)
        #expect(controller.generation == generation)
        #expect(controller.isOverlayMounted)
        controller.teardown()
        #expect(!controller.isOverlayMounted && controller.host == nil)

        let model = EditorModel(Artwork(image), name: "live-text-sync") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        model.setZoom(1)
        canvas.refresh()
        model.enterLiveText()
        #expect(model.liveText.isOverlayMounted)
        let editorGeneration = model.liveText.generation
        canvas.syncLiveTextOverlay()
        #expect(model.liveText.generation == editorGeneration)
        #expect(model.liveText.isOverlayMounted)
        model.exitLiveText()
    }

    @Test("Overlay hitTest converts superview coordinates when host origin is not zero")
    @MainActor func overlayHitTestUsesLocalCoordinates() throws {
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let host = LiveTextOverlayHost(frame: .zero)
        parent.addSubview(host)
        host.frame = CGRect(x: 200, y: 180, width: 300, height: 140)
        host.layoutSubtreeIfNeeded()
        #expect(host.frame.origin != .zero)
        #expect(host.overlay.frame == host.bounds)

        let marker = NSView(frame: host.overlay.bounds)
        host.overlay.addSubview(marker)

        // 该点落在 host 内，但若误把 superview 坐标直接交给 overlay.hitTest，会落到 overlay.bounds 之外。
        let insideParent = NSPoint(x: host.frame.minX + 24, y: host.frame.minY + 20)
        #expect(host.bounds.contains(host.convert(insideParent, from: parent)))
        #expect(!host.overlay.bounds.contains(insideParent))

        let local = host.convert(insideParent, from: parent)
        let expected = host.overlay.hitTest(local) ?? host.overlay
        let hit = host.hitTest(insideParent)
        #expect(hit === expected)
        #expect(hit === marker || hit === host.overlay || hit?.isDescendant(of: host.overlay) == true)

        #expect(host.hitTest(NSPoint(x: 12, y: 12)) == nil)
        host.teardown()
    }

    private struct AnalysisStats {
        var lastSize: CGSize?
        var passes = 0
        var hits = 0
    }

    @MainActor private func observeAnalysis(_ run: (() -> AnalysisStats) async throws -> Void) async throws {
        let stats = Mutex(AnalysisStats())
        try await LiveTextAnalyzer.$debugAnalysis.withValue({ size, hit in
            stats.withLock {
                $0.lastSize = size
                if hit { $0.hits += 1 } else { $0.passes += 1 }
            }
        }) {
            try await run { stats.withLock { $0 } }
        }
    }

    @Test("并发 Live Text 观测按任务隔离，存活的分析结果不持有原图")
    @MainActor func independentAnalyses() async throws {
        guard LiveTextSupport.isSupported else { return }
        @MainActor @Sendable func check(width: Int) async throws {
            try await observeAnalysis { stats in
                var image: CGImage? = try Self.makeImage(width: width)
                weak let original = image
                let analyzer = ImageAnalyzer()
                let analysis = try await LiveTextAnalyzer.analyze(try #require(image), analyzer: analyzer)
                let cached = try await LiveTextAnalyzer.analyze(try #require(image), analyzer: analyzer)
                #expect(cached === analysis)
                #expect(stats().passes == 1 && stats().hits == 1)
                #expect(stats().lastSize == CGSize(width: width, height: 180))
                image = nil
                withExtendedLifetime(analysis) { #expect(original == nil) }
            }
        }
        async let first: Void = check(width: 640)
        async let second: Void = check(width: 800)
        _ = try await (first, second)
    }

    @Test("5K Live Text analyzes a recognition-size image and keeps the overlay aligned")
    @MainActor func fiveKLiveTextDownsamplesAndStaysAligned() async throws {
        try await observeAnalysis(checkEditorAnalysis)
    }

    @MainActor private func checkEditorAnalysis(_ stats: () -> AnalysisStats) async throws {
        let image = try Self.makeImage(width: 5120, height: 2880, text: "LIVE TEXT 5K")
        var art = Artwork(image)
        art.edits.marks = [
            Mark(tool: .rect, a: CGPoint(x: 80, y: 80), b: CGPoint(x: 420, y: 220), ink: Ink(.rect))
        ]
        let model = EditorModel(art, name: "live-text-5k") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 960, height: 640)
        model.setZoom(1)
        canvas.refresh()
        canvas.drawForTest()

        let prepared = try LiveTextAnalyzer.preparedImage(image)
        #expect(max(prepared.width, prepared.height) <= TextScan.maxRecognitionEdge)
        #expect(prepared.width == 2560 && prepared.height == 1440)

        let recognition = try TextScan.renderForRecognition(model.artwork)
        #expect(max(recognition.width, recognition.height) <= TextScan.maxRecognitionEdge)
        #expect(recognition.width < image.width && recognition.height < image.height)

        model.enterLiveText()
        if !LiveTextSupport.isSupported {
            #expect(model.liveTextPhase == .unsupported)
            return
        }

        for _ in 0..<80 where model.liveText.phase == .analyzing {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.liveText.phase == .ready)
        let analyzed = try #require(stats().lastSize)
        #expect(max(analyzed.width, analyzed.height) <= CGFloat(TextScan.maxRecognitionEdge))
        #expect(stats().passes >= 1)

        canvas.refresh()
        let expected = canvas.displayedArtworkRect
        let hostFrame = try #require(model.liveText.host?.frame)
        let aligned = LiveTextLayout.hostFrame(
            for: expected, in: canvas.bounds, superviewIsFlipped: canvas.isFlipped)
        #expect(abs(hostFrame.minX - aligned.minX) <= 1)
        #expect(abs(hostFrame.minY - aligned.minY) <= 1)
        #expect(abs(hostFrame.width - aligned.width) <= 1)
        #expect(abs(hostFrame.height - aligned.height) <= 1)
        #expect(abs(hostFrame.width - expected.width) <= 1)
        #expect(abs(hostFrame.height - expected.height) <= 1)

        let firstPasses = stats().passes
        let analyzer = model.liveText.analyzerIdentity
        model.exitLiveText()
        model.enterLiveText()
        for _ in 0..<80 where model.liveText.phase == .analyzing {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.liveText.analyzerIdentity == analyzer)
        #expect(stats().passes == firstPasses)
        #expect(stats().hits >= 1)
        if let cached = model.cachedLiveTextRecognitionImage(for: model.artwork.edits) {
            #expect(LiveTextAnalyzer.debugHasCachedAnalysis(for: cached))
        }
        model.exitLiveText()
    }

    @Test("Pinned 5K Live Text downsamples before VisionKit and reuses the analysis cache")
    @MainActor func pinFiveKLiveTextDownsamplesAndCaches() async throws {
        try await observeAnalysis(checkPinAnalysis)
    }

    @MainActor private func checkPinAnalysis(_ stats: () -> AnalysisStats) async throws {
        let image = try Self.makeImage(width: 5120, height: 2880, text: "PIN LIVE TEXT")
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let controller = LiveTextController()
        let imageRect = LiveTextLayout.pinImageRect(
            imageSize: CGSize(width: image.width, height: image.height), viewSize: parent.bounds.size)
        controller.start(in: parent, imageRect: imageRect) { image }
        if !LiveTextSupport.isSupported {
            #expect(controller.phase == .unsupported)
            return
        }
        for _ in 0..<80 where controller.phase == .analyzing {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.phase == .ready)
        let analyzed = try #require(stats().lastSize)
        #expect(max(analyzed.width, analyzed.height) <= CGFloat(TextScan.maxRecognitionEdge))
        #expect(analyzed.width == 2560 && analyzed.height == 1440)
        #expect(LiveTextAnalyzer.debugHasCachedAnalysis(for: image))
        let hostFrame = try #require(controller.host?.frame)
        let aligned = LiveTextLayout.hostFrame(
            for: imageRect, in: parent.bounds, superviewIsFlipped: parent.isFlipped)
        #expect(abs(hostFrame.minX - aligned.minX) <= 1)
        #expect(abs(hostFrame.minY - aligned.minY) <= 1)
        #expect(abs(hostFrame.width - aligned.width) <= 1)
        #expect(abs(hostFrame.height - aligned.height) <= 1)

        let passes = stats().passes
        controller.teardown()
        controller.start(in: parent, imageRect: imageRect) { image }
        for _ in 0..<80 where controller.phase == .analyzing {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.phase == .ready)
        #expect(stats().passes == passes)
        #expect(stats().hits >= 1)
        controller.teardown()
    }

    @Test("Repeat Live Text analysis of the same image hits the cache")
    @MainActor func repeatAnalysisHitsCache() async throws {
        try await observeAnalysis(checkRepeatAnalysis)
    }

    @MainActor private func checkRepeatAnalysis(_ stats: () -> AnalysisStats) async throws {
        let image = try Self.makeImage(width: 640, height: 360)
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let controller = LiveTextController()
        let analyzer = controller.analyzerIdentity
        controller.start(in: parent, imageRect: CGRect(x: 40, y: 40, width: 320, height: 180)) { image }
        if !LiveTextSupport.isSupported {
            #expect(controller.phase == .unsupported)
            return
        }
        for _ in 0..<80 where controller.phase == .analyzing {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.phase == .ready)
        #expect(stats().passes == 1)
        #expect(LiveTextAnalyzer.debugHasCachedAnalysis(for: image))

        controller.teardown()
        controller.start(in: parent, imageRect: CGRect(x: 40, y: 40, width: 320, height: 180)) { image }
        for _ in 0..<80 where controller.phase == .analyzing {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.analyzerIdentity == analyzer)
        #expect(stats().passes == 1)
        #expect(stats().hits >= 1)
        controller.teardown()
    }
}

private extension DrawingView {
    func drawForTest() {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: max(1, Int(bounds.width)), pixelsHigh: max(1, Int(bounds.height)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(bounds)
        NSGraphicsContext.restoreGraphicsState()
    }
}
