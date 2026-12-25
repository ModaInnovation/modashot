import AppKit
import CoreGraphics
import CoreVideo
import ImageIO
import ScreenCaptureKit
import Testing
import UniformTypeIdentifiers
@testable import modaShot

private final class FakeDPIScreen: NSScreen {
    private let fakeScale: CGFloat
    private let fakeFrame: CGRect

    init(scale: CGFloat, frame: CGRect) {
        fakeScale = scale
        fakeFrame = frame
        super.init()
    }

    override var backingScaleFactor: CGFloat { fakeScale }
    override var frame: NSRect { fakeFrame }
    override var visibleFrame: NSRect { fakeFrame }
}

private struct TexturedScrollPage {
    let view: CGSize
    let page: CGImage
    let horizontal: Bool

    init(cross: Int = 300, viewLength: Int = 600, totalLength: Int = 3400, horizontal: Bool = false) {
        self.horizontal = horizontal
        view = horizontal ? CGSize(width: viewLength, height: cross) : CGSize(width: cross, height: viewLength)
        let width = horizontal ? totalLength : cross
        let height = horizontal ? cross : totalLength
        var seed: UInt64 = 42
        func random(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(n))
        }
        let g = Artwork.bitmap(width, height, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))!
        g.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, components: [1, 1, 1, 1])!)
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in stride(from: 8, to: height - 20, by: 20) {
            var x = 16
            while x < width - 20 {
                let w = 8 + random(34)
                let gray = CGFloat(random(55)) / 100
                g.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, components: [gray, gray * 0.6, gray * 0.2, 1])!)
                g.fill(CGRect(x: x, y: row, width: min(w, width - 16 - x), height: 8 + random(4)))
                x += w + 6
            }
        }
        page = g.makeImage()!
    }

    func frame(_ offset: Int) -> CGImage {
        let origin = horizontal ? CGPoint(x: offset, y: 0) : CGPoint(x: 0, y: offset)
        return page.cropping(to: CGRect(origin: origin, size: view))!
    }
}

private func makeP3Image(width: Int, height: Int, rgba: (CGFloat, CGFloat, CGFloat, CGFloat)) throws -> CGImage {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let ctx = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(try #require(CGColor(colorSpace: p3, components: [rgba.0, rgba.1, rgba.2, rgba.3])))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

private func sampleRGBA(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8, UInt8) {
    let data = try #require(image.dataProvider?.data as Data?)
    let offset = y * image.bytesPerRow + x * 4
    let isLittle = image.bitmapInfo.contains(.byteOrder32Little)
    switch (isLittle, image.alphaInfo) {
    case (true, .premultipliedFirst), (true, .first), (true, .noneSkipFirst):
        return (data[offset + 2], data[offset + 1], data[offset], data[offset + 3])
    case (false, .premultipliedFirst), (false, .first), (false, .noneSkipFirst):
        return (data[offset + 1], data[offset + 2], data[offset + 3], data[offset])
    default:
        return (data[offset], data[offset + 1], data[offset + 2], data[offset + 3])
    }
}

@Suite("P0 Scroll, Color, DPI, Drag")
struct P0ScrollColorDPITests {
    @Test("Scroll limit surfaces real error message and locks Continue until undone")
    @MainActor func scrollLimitErrorAndLockedContinue() async throws {
        let page = TexturedScrollPage(cross: 300, viewLength: 600, totalLength: 1400)
        let mosaic = ScrollMosaic(.down, maxLength: 900)
        #expect(try await mosaic.track(page.frame(0)) == .aligned)
        #expect(try await mosaic.track(page.frame(200)) == .aligned)
        do {
            _ = try await mosaic.track(page.frame(400))
            Issue.record("Expected ScrollError.limitReached")
        } catch let error as ScrollError {
            #expect(error == .limitReached)
        }
        let partial = try await mosaic.takeImage()
        #expect(partial.height == 800)

        let session = ScrollCapture(.down)
        #expect(!session.handleRuntimeError(ScrollError.limitReached))

        session.ready = true
        let runtimeError = ShotError("Disk quota exceeded")
        #expect(session.handleRuntimeError(runtimeError))
        #expect(session.paused && !session.limitReached && session.canTogglePause)
        #expect(session.status == tr("已暂停，可继续或完成"))
        #expect(session.notice == "Disk quota exceeded")
        session.togglePause()
        #expect(!session.paused && session.notice == nil)

        #expect(session.handleRuntimeError(ScrollError.limitReached))
        #expect(session.limitReached && session.paused && !session.canTogglePause)
        #expect(session.status == tr("已停止，请完成"))
        #expect(session.notice == ScrollError.limitReached.localizedDescription)
        session.togglePause()
        session.paused = false
        #expect(session.paused && session.limitReached)
    }

    @Test("ScrollPixels rejects failed disk mmap without MAP_ANON fallback and grows geometrically")
    func geometricGrowthWithoutAnonFallback() async throws {
        let manager = FileManager.default
        let tempDir = manager.temporaryDirectory.appendingPathComponent("modaShot-p0-scroll-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: tempDir) }

        let missingDir = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)
        #expect(ScrollPixels(width: 600, height: 2400, onDisk: true, temporaryDirectory: missingDir) == nil)
        let backed = try #require(ScrollPixels(width: 600, height: 600, onDisk: true, temporaryDirectory: tempDir))
        #expect(backed.isFileBacked)

        #expect(ScrollMosaic.initialCapacity(viewport: 600, limit: 60000) == 2400)
        #expect(ScrollMosaic.nextCapacity(current: 2400, required: 2500, limit: 60000) == 4800)
        #expect(ScrollMosaic.nextCapacity(current: 4800, required: 9000, limit: 60000) == 9600)
        #expect(ScrollMosaic.nextCapacity(current: 4800, required: 7000, limit: 6000) == 6000)

        for axis in [ScrollAxis.down, .up, .right, .left] {
            let page = TexturedScrollPage(cross: 200, viewLength: 600, totalLength: 3200, horizontal: axis.horizontal)
            let mosaic = ScrollMosaic(axis, maxLength: 5000, temporaryDirectory: tempDir)
            let offsets = axis.backward ? [2600, 2200, 1800, 1400, 1000, 600, 200, 0] : [0, 400, 800, 1200, 1600, 2000, 2400, 2600]
            #expect(try await mosaic.track(page.frame(offsets[0])) == .aligned)
            #expect(await mosaic.allocatedLength == 2400)
            for offset in offsets.dropFirst() {
                #expect(try await mosaic.track(page.frame(offset)) == .aligned)
            }
            #expect(await mosaic.allocatedLength == 4800)
            let glimpse = try await mosaic.glimpse(ratio: 3)
            #expect(glimpse.image.colorSpace?.name == CGColorSpace.displayP3)
            let alphaData = try #require(glimpse.image.dataProvider?.data as Data?)
            let opaque = (0..<glimpse.image.height).allSatisfy { y in
                (0..<glimpse.image.width).allSatisfy { alphaData[y * glimpse.image.bytesPerRow + $0 * 4 + 3] == 255 }
            }
            #expect(opaque, "\(axis) glimpse must stay opaque after geometric growth")
            let stitched = try await mosaic.takeImage()
            #expect(stitched.colorSpace?.name == CGColorSpace.displayP3)
            #expect((axis.horizontal ? stitched.width : stitched.height) == 3200)
            let expected = ScrollPixels(page.page)!
            let actual = ScrollPixels(stitched)!
            #expect(actual.width == expected.width && actual.height == expected.height)
            let midX = actual.width / 2
            let midY = actual.height / 2
            #expect(try sampleRGBA(stitched, x: midX, y: midY) == sampleRGBA(page.page, x: midX, y: midY))
        }
    }

    @Test("ScrollFeed skips frame copies while aligned and buffers only when bridge is enabled")
    @MainActor func lazyBridgeFrameCopy() throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let counter = Counter()
        let feed = ScrollFeed { counter.increment() }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try #require(made)

        #expect(!feed.isBridgeEnabled)
        feed.ingestFrame(buffer)
        #expect(counter.count == 1 && feed.hasChange && feed.bridge.isEmpty && feed.bufferedBytes == 0)
        #expect(try feed.take())

        feed.setBridgeEnabled(true)
        feed.ingestFrame(buffer)
        #expect(feed.bridge.count == 1 && feed.bufferedBytes > 0)

        feed.setBridgeEnabled(false)
        #expect(!feed.isBridgeEnabled && feed.bridge.isEmpty && feed.bufferedBytes == 0)

        #expect(!ScrollCapture.shouldBufferBridge(tracking: .aligned, speed: 300, extent: 600))
        #expect(ScrollCapture.shouldBufferBridge(tracking: .aligned, speed: 1200, extent: 600))
        #expect(ScrollCapture.shouldBufferBridge(tracking: .hold, speed: 0, extent: 600))
        #expect(ScrollCapture.shouldBufferBridge(tracking: .lost(.up), speed: 0, extent: 600))
    }

    @Test("Display P3 color space and pixel fidelity survive capture, edit, scroll, loupe, and batch pipelines")
    func displayP3Preservation() async throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let extP3 = try #require(CGColorSpace(name: CGColorSpace.extendedDisplayP3))
        let manager = FileManager.default
        let tempDir = manager.temporaryDirectory.appendingPathComponent("modaShot-p0-p3-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: tempDir) }

        #expect(CaptureSource.colorSpaceName(for: 999_999) == CGColorSpace.displayP3)
        #expect(Artwork.outputColorSpace(for: extP3).name == CGColorSpace.displayP3)
        #expect(Artwork.bitmap(8, 8, colorSpace: extP3)?.colorSpace?.name == CGColorSpace.displayP3)

        let redP3 = try makeP3Image(width: 24, height: 24, rgba: (1, 0, 0, 1))
        #expect(try sampleRGBA(redP3, x: 12, y: 12) == (255, 0, 0, 255))

        var art = Artwork(redP3)
        art.edits.marks = [Mark(tool: .line, a: CGPoint(x: 0, y: 0), b: CGPoint(x: 4, y: 0), ink: Ink(.line))]
        let rendered = try art.render()
        #expect(rendered.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(rendered, x: 20, y: 20) == (255, 0, 0, 255))

        let scaled = try art.render(scale: 2)
        #expect(scaled.colorSpace?.name == CGColorSpace.displayP3 && scaled.width == 12)
        #expect(try sampleRGBA(scaled, x: 10, y: 10) == (255, 0, 0, 255))

        let pngURL = tempDir.appendingPathComponent("p3.png")
        try Artwork.write(rendered, to: pngURL)
        let loaded = try Artwork.load(pngURL)
        #expect(loaded.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(loaded, x: 20, y: 20) == (255, 0, 0, 255))

        let copied = try FrozenFrame(image: redP3, size: CGSize(width: 12, height: 12)).cropped(to: CGRect(x: 0, y: 0, width: 6, height: 6))
        #expect(copied.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(copied, x: 4, y: 4) == (255, 0, 0, 255))

        let paddedCtx = try #require(Artwork.bitmap(32, 32, colorSpace: p3))
        paddedCtx.setFillColor(try #require(CGColor(colorSpace: p3, components: [1, 0, 0, 1])))
        paddedCtx.fill(CGRect(x: 4, y: 4, width: 24, height: 24))
        let trimmed = CaptureSource.trimTransparent(try #require(paddedCtx.makeImage()))
        #expect(trimmed.colorSpace?.name == CGColorSpace.displayP3 && trimmed.width == 24 && trimmed.height == 24)
        let flattened = CaptureSource.flattenOpaque(trimmed)
        #expect(flattened.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(flattened, x: 12, y: 12) == (255, 0, 0, 255))

        let scrollPixels = try #require(ScrollPixels(redP3))
        let scrollImg = try #require(scrollPixels.image())
        #expect(scrollImg.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(scrollImg, x: 12, y: 12) == (255, 0, 0, 255))

        let p3EncodedSRGBRed = try makeP3Image(width: 8, height: 8, rgba: (234.0 / 255, 51.0 / 255, 35.0 / 255, 1))
        let loupeSample = try #require(PixelSample(FrozenFrame(image: p3EncodedSRGBRed, size: CGSize(width: 8, height: 8)), at: CGPoint(x: 4, y: 4)))
        #expect(loupeSample.image.colorSpace?.name == CGColorSpace.displayP3)
        #expect(loupeSample.hex == "#FF0000" && loupeSample.rgb == "rgb(255, 0, 0)")

        let masked = try PrivacyMask.flattened(redP3, masks: [])
        #expect(masked.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(masked, x: 12, y: 12) == (255, 0, 0, 255))

        let omitted = try ImageRange.omitting(redP3, band: CGRect(x: 0, y: 8, width: 24, height: 8), columns: false)
        #expect(omitted.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(omitted, x: 12, y: 2) == (255, 0, 0, 255))

        let tiles = LongImage.tiles(redP3, axis: .vertical, cross: 24)
        #expect(tiles.first?.colorSpace?.name == CGColorSpace.displayP3)
        if let tile = tiles.first { #expect(try sampleRGBA(tile, x: 12, y: 12) == (255, 0, 0, 255)) }

        let batchA = tempDir.appendingPathComponent("a")
        let batchB = tempDir.appendingPathComponent("b")
        try manager.createDirectory(at: batchA, withIntermediateDirectories: true)
        try manager.createDirectory(at: batchB, withIntermediateDirectories: true)
        let fileA = batchA.appendingPathComponent("a.png")
        let fileB = batchB.appendingPathComponent("b.png")
        try Artwork.write(redP3, to: fileA)
        try Artwork.write(redP3, to: fileB)
        let joined = try BatchImage.join([
            BatchImage(id: UUID(), transfer: .init(fileA), thumbnail: redP3, size: CGSize(width: 24, height: 24), selected: true),
            BatchImage(id: UUID(), transfer: .init(fileB), thumbnail: redP3, size: CGSize(width: 24, height: 24), selected: true),
        ], options: JoinOptions())
        #expect(joined.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(joined, x: 12, y: 12) == (255, 0, 0, 255))
    }

    @Test("SelectionPanel uses selectionView.screen.backingScaleFactor instead of NSScreen.main")
    @MainActor func mixedDPISelectionPanelScale() async throws {
        let content = try await SCShareableContent.currentProcess
        let display = try #require(content.displays.first)
        let suite = "modaShot.p0.dpi.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) { _, _, _, _, _ in }
        defer { session.abandon() }

        let mainScale = NSScreen.main?.backingScaleFactor ?? 2
        let scales: [CGFloat] = mainScale == 1 ? [2, 3] : [1, 3]
        for scale in scales {
            let fakeScreen = FakeDPIScreen(scale: scale, frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
            let view = SelectionView(session: session, display: display, screen: fakeScreen)
            let panel = SelectionPanel(
                contentRect: fakeScreen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let preview = NSView()
            panel.installContent(selectionView: view, preview: preview)
            #expect(preview.layer?.contentsScale == scale)
            panel.contentView = nil
            panel.close()
        }
    }

    @Test("PreviewCard.dragProvider exposes memoized Display P3 PNG file and fileURL representations")
    @MainActor func previewCardDragFileRepresentation() async throws {
        let manager = FileManager.default
        let tempDir = manager.temporaryDirectory.appendingPathComponent("modaShot-p0-drag-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: tempDir) }
        let suite = "modaShot.p0.drag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let p3Red = try makeP3Image(width: 16, height: 16, rgba: (1, 0, 0, 1))
        let entry = PhotoEntry(name: "P3 Drag Test", source: p3Red, url: tempDir.appendingPathComponent("source.png"))
        let card = PreviewCard(Recent(media: .image(entry)), image: p3Red, settings: ScreenshotSettings(defaults: defaults))
        let provider = card.dragProvider(in: tempDir)

        #expect(provider.hasItemConformingToTypeIdentifier(UTType.png.identifier))
        #expect(provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))

        let fileURL: URL = try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: ShotError("Missing fileURL data"))
                }
            }
        }
        #expect(fileURL.pathExtension == "png")
        #expect(fileURL.path.hasPrefix(tempDir.path))
        #expect(manager.fileExists(atPath: fileURL.path))
        let fromURL = try Artwork.load(fileURL)
        #expect(fromURL.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(fromURL, x: 8, y: 8) == (255, 0, 0, 255))

        let fromFileRep: CGImage = try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.png.identifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let url {
                    do {
                        continuation.resume(returning: try Artwork.load(url))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(throwing: ShotError("Missing PNG file representation"))
                }
            }
        }
        #expect(fromFileRep.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(fromFileRep, x: 8, y: 8) == (255, 0, 0, 255))

        let subdirs = try manager.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.hasDirectoryPath }
        #expect(subdirs.count == 1)
    }
}
