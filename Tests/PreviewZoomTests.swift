import AppKit
import Carbon.HIToolbox
import Testing
@testable import modaShot

@Suite("Screenshot preview and editor zoom")
struct PreviewZoomTests {
    private let screenSize = CGSize(width: 1200, height: 900)

    @Test("Screenshot zoom uses the destination display and keeps the preview focus during editing")
    @MainActor func editorHandoff() throws {
        _ = NSApplication.shared
        let image = try #require(Artwork.bitmap(2400, 1600)?.makeImage())
        let suite = "modaShot.editor.zoom.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        let model = EditorModel(Artwork(image), name: "Zoom", settings: settings) { _ in }
        model.startScreenshotZoom(from: nil)
        #expect(model.zoom == 0)
        settings.output.previewSize = OutputPreferences.actualPixels
        model.startScreenshotZoom(from: nil)
        #expect(model.zoomFactor == 1)

        var preview = PreviewViewport(pixels: model.edits.output.size, preference: 1, backingScale: 1, visible: screenSize)
        preview.setZoom(2)
        preview.pan(x: -120, y: 80)
        model.startScreenshotZoom(from: preview)
        let window = MainWindow(contentRect: CGRect(x: 0, y: 0, width: 480, height: 360),
                                styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.editor = model
        let canvas = DrawingView(model: model)
        window.contentView = canvas
        canvas.refresh()
        let frame = canvas.displayedArtworkRect
        let pixel = CGPoint(x: (canvas.bounds.midX - frame.minX) / model.scale,
                            y: (canvas.bounds.midY - frame.minY) / model.scale)
        #expect(pixel.distance(to: preview.centerPixel) < 1)
        #expect(model.zoomFactor == preview.zoom)
        let anchor = CGPoint(x: 134, y: 116)
        let previous = model.scale
        model.setZoom(4, at: anchor)
        let after = canvas.displayedArtworkRect
        #expect(abs((anchor.x - frame.minX) / previous - (anchor.x - after.minX) / model.scale) < 0.01)
        #expect(abs((anchor.y - frame.minY) / previous - (anchor.y - after.minY) / model.scale) < 0.01)

        for (code, character, expected) in [(kVK_ANSI_1, "1", 1), (kVK_ANSI_0, "0", 0)] {
            let key = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: UInt16(code)))
            #expect(window.performKeyEquivalent(with: key))
            #expect(model.zoom == CGFloat(expected))
            if expected == 1 {
                #expect(canvas.displayedArtworkRect.width * window.backingScaleFactor == CGFloat(image.width))
            } else {
                #expect(canvas.bounds.contains(canvas.displayedArtworkRect))
            }
        }
        #expect(!model.hasPendingEdits)
    }

    @Test("Fit shows a whole long screenshot while its initial preview scrolls along the long edge")
    func longImageFit() {
        var view = PreviewViewport(pixels: CGSize(width: 900, height: 12000), preference: 1,
                                   backingScale: 2, visible: screenSize)
        #expect(view.imageRect.height > view.size.height)
        view.fit()
        #expect(view.imageRect.height <= view.size.height)
        view.setBackingScale(1)
        #expect(view.imageRect.height <= view.size.height)
    }

    @Test("Actual size maps one source pixel to one backing pixel and keeps small images centered")
    func actualSize() {
        var view = PreviewViewport(pixels: CGSize(width: 801, height: 459), preference: OutputPreferences.actualPixels,
                                   backingScale: 2, visible: screenSize)
        #expect(view.size == CGSize(width: 401, height: 230))
        #expect(view.imageRect.width * 2 == 801)
        #expect(view.imageRect.height * 2 == 459)
        #expect(view.imageRect.minX * 2 == (view.imageRect.minX * 2).rounded())
        view.setBackingScale(1)
        #expect(view.imageRect.size == view.pixels)
        #expect(view.zoom == 1)
        let tiny = PreviewViewport(pixels: CGSize(width: 36, height: 12), preference: OutputPreferences.actualPixels,
                                   backingScale: 2, visible: screenSize)
        #expect(tiny.imageRect.size == CGSize(width: 18, height: 6))
        #expect(tiny.imageRect.center == CGRect(origin: .zero, size: tiny.size).center)
    }

    @Test("All sizes zoom under the pointer, constrain panning and keep the viewport fixed", arguments: [0, 1, 2, 3])
    func anchoredZoom(_ preference: Int) {
        var view = PreviewViewport(pixels: CGSize(width: 3200, height: 2000), preference: preference,
                                   backingScale: 2, visible: screenSize)
        let frame = view.size
        #expect(frame.width <= screenSize.width && frame.height <= screenSize.height)
        #expect(view.isFitted == (preference != OutputPreferences.actualPixels))
        view.setZoom(1)
        let anchor = CGPoint(x: 80, y: 60)
        let before = view.imageRect
        view.setZoom(2, at: anchor)
        #expect(view.imageRect.minX == anchor.x + (before.minX - anchor.x) * 2)
        #expect(view.imageRect.minY == anchor.y + (before.minY - anchor.y) * 2)
        view.pan(x: -5000, y: -5000)
        #expect(view.imageRect.maxX == frame.width && view.imageRect.maxY == frame.height)
        view.pan(x: 5000, y: 5000)
        #expect(view.imageRect.origin == .zero)
        view.setZoom(10)
        #expect(view.zoom == 8)
        #expect(view.size == frame)
        view.fit()
        #expect(view.isFitted && view.imageRect.width <= frame.width + 0.5)
    }

    @Test("Nearest-neighbor keeps a sharp pixel edge and smooth interpolation blends it")
    func interpolation() throws {
        let source = try #require(Artwork.bitmap(220, 140))
        source.setFillColor(CGColor(gray: 0, alpha: 1))
        source.fill(CGRect(x: 0, y: 0, width: 110, height: 140))
        source.setFillColor(CGColor(gray: 1, alpha: 1))
        source.fill(CGRect(x: 110, y: 0, width: 110, height: 140))
        let image = try #require(source.makeImage())
        var view = PreviewViewport(pixels: CGSize(width: 220, height: 140), preference: OutputPreferences.actualPixels,
                                   backingScale: 1, visible: screenSize)
        view.setZoom(8)
        let detail = PreviewDetail(image).compacted(to: view.visiblePixels)
        #expect(detail.image.width < image.width && detail.image.height < image.height)
        func edge(_ smooth: Bool) throws -> CGFloat {
            let buffer = try #require(Artwork.bitmap(220, 140))
            buffer.translateBy(x: 0, y: 140)
            buffer.scaleBy(x: 1, y: -1)
            detail.draw(in: buffer, viewport: view, smooth: smooth)
            let result = try #require(buffer.makeImage())
            let color = try #require(NSBitmapImageRep(cgImage: result).colorAt(x: 109, y: 70)?.usingColorSpace(.sRGB))
            return color.redComponent
        }
        #expect(try edge(false) < 0.01)
        let blended = try edge(true)
        #expect(blended > 0.1 && blended < 0.9)
    }

    @Test("Preview restores original pixels on demand and discards stale loads after fit or close")
    @MainActor func reload() async throws {
        let suite = "modaShot.preview.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        #expect(settings.output.previewSize == 1)
        settings.output.previewSize = OutputPreferences.actualPixels
        #expect(ScreenshotSettings(defaults: defaults).output.previewSize == OutputPreferences.actualPixels)
        let image = try #require(Artwork.bitmap(1000, 640)?.makeImage())
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Artwork.write(image, to: file)
        let photo = PhotoEntry(name: "Preview", source: image, url: file)
        let card = PreviewCard(Recent(media: .image(photo)), image: image, settings: settings)
        #expect(card.detail?.image.width == image.width)
        card.fitPreview()
        #expect(card.detail == nil && !card.holdsFullRaster)
        card.setZoom(4)
        let reset = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: UInt16(kVK_ANSI_1)))
        #expect(card.handleKeyEvent(reset))
        #expect(card.viewport.zoom == 1)
        for _ in 0..<100 where card.detail == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(card.detail?.area.contains(card.viewport.visiblePixels) == true)
        card.setZoom(8)
        #expect(try card.fullResolutionImage().width == image.width)
        card.fitPreview()
        card.setZoom(2)
        card.close()
        await Task.yield()
        #expect(card.detail == nil)
    }
}
