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

private func makeBGRAStreamBuffer(_ image: CGImage) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, nil, &made)
    let buffer = try #require(made)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let ctx = try #require(CGContext(
        data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
        space: Artwork.outputColorSpace(for: image),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return buffer
}

private func glimpseDifference(_ glimpse: ScrollMosaic.Glimpse, _ page: CGImage, _ box: CGRect) -> Double {
    let w = glimpse.image.width, h = glimpse.image.height
    func gray(_ image: CGImage) -> [UInt8] {
        let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        g.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Array(UnsafeBufferPointer(start: g.data!.assumingMemoryBound(to: UInt8.self), count: w * h))
    }
    let a = gray(glimpse.image), b = gray(page.cropping(to: box)!)
    return zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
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

        let mosaic2 = ScrollMosaic(.down, maxLength: 900)
        #expect(try await mosaic2.track(page.frame(0)) == .aligned)
        #expect(try await mosaic2.track(page.frame(200)) == .aligned)
        try await session.update(mosaic2)
        #expect(session.status == tr("已停止，请完成"))
        #expect(session.notice == ScrollError.limitReached.localizedDescription)
        _ = try await mosaic2.adjust(1)
        try await session.update(mosaic2)
        #expect(session.status == tr("已停止，请完成"))
        #expect(session.notice == ScrollError.limitReached.localizedDescription)

        session.canAutoScroll = true
        let zoneBefore = session.showAutoScrollZone
        session.toggleAutoScrollZone()
        #expect(session.showAutoScrollZone == zoneBefore)
        session.requestAutoScrollPermission()
        #expect(session.notice == ScrollError.limitReached.localizedDescription)
        #expect(session.paused && !session.hasAutoScrollAccess)
    }

    @Test("glimpse-triggered geometric growth before settle preserves tail across all 4 axes")
    func glimpseGrowthBeforeSettle() async throws {
        let manager = FileManager.default
        let tempDir = manager.temporaryDirectory.appendingPathComponent("modaShot-p0-glimpse-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: tempDir) }

        for axis in [ScrollAxis.down, .up, .right, .left] {
            let page = TexturedScrollPage(cross: 200, viewLength: 600, totalLength: 2600, horizontal: axis.horizontal)
            let mosaic = ScrollMosaic(axis, maxLength: 5000, temporaryDirectory: tempDir)
            let committedOffsets = axis.backward
                ? [2000, 1600, 1200, 800, 400, 200]
                : [0, 400, 800, 1200, 1600, 1800]
            for offset in committedOffsets {
                #expect(try await mosaic.track(page.frame(offset)) == .aligned)
            }
            #expect(await mosaic.allocatedLength == 2400)
            #expect(await mosaic.progress.length == 2400)

            let unsettledOffset = axis.backward ? 120 : 1880
            #expect(try await mosaic.track(page.frame(unsettledOffset)) == .aligned)
            #expect(await mosaic.allocatedLength == 2400)
            #expect(await mosaic.progress.length == 2480)

            let glimpse = try await mosaic.glimpse(ratio: 3)
            #expect(await mosaic.allocatedLength == 4800)
            #expect(glimpse.image.colorSpace?.name == CGColorSpace.displayP3)
            let alphaData = try #require(glimpse.image.dataProvider?.data as Data?)
            let opaque = (0..<glimpse.image.height).allSatisfy { y in
                (0..<glimpse.image.width).allSatisfy { alphaData[y * glimpse.image.bytesPerRow + $0 * 4 + 3] == 255 }
            }
            #expect(opaque, "\(axis) glimpse must remain opaque after unsettled growth")

            let tailBox = axis.horizontal
                ? CGRect(x: unsettledOffset, y: 0, width: 600, height: 200)
                : CGRect(x: 0, y: unsettledOffset, width: 200, height: 600)
            let diff = glimpseDifference(glimpse, page.page, tailBox)
            let shiftBox = tailBox.offsetBy(dx: axis.horizontal ? -12 : 0, dy: axis.horizontal ? 0 : -12)
            let shiftedDiff = glimpseDifference(glimpse, page.page, shiftBox)
            #expect(diff < 8 && diff * 2 < shiftedDiff, "\(axis) diff=\(diff) shiftedDiff=\(shiftedDiff)")
        }
    }

    @Test("open failure during initial direction reversal and perpendicular turn leaves mosaic intact")
    func atomicOpenFailureOnReversalAndTurn() async throws {
        let manager = FileManager.default

        let revDir = manager.temporaryDirectory.appendingPathComponent("modaShot-p0-rev-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: revDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: revDir) }
        let vPage = TexturedScrollPage(cross: 300, viewLength: 600, totalLength: 2000)
        let revMosaic = ScrollMosaic(.down, maxLength: 5000, temporaryDirectory: revDir)
        let startFrame = vPage.frame(1000)
        #expect(try await revMosaic.track(startFrame) == .aligned)
        try manager.removeItem(at: revDir)
        do {
            _ = try await revMosaic.track(vPage.frame(800))
            Issue.record("Expected allocation error during direction reversal")
        } catch is ShotError {}
        #expect(await revMosaic.axis == .down)
        #expect(await revMosaic.progress.length == 600)
        let revExport = try await revMosaic.takeImage()
        #expect(revExport.width == 300 && revExport.height == 600)
        for pt in [(50, 50), (150, 300), (250, 550)] {
            #expect(try sampleRGBA(revExport, x: pt.0, y: pt.1) == sampleRGBA(startFrame, x: pt.0, y: pt.1))
        }

        let turnDir = manager.temporaryDirectory.appendingPathComponent("modaShot-p0-turn-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: turnDir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: turnDir) }
        let hPage = TexturedScrollPage(cross: 300, viewLength: 600, totalLength: 1200, horizontal: true)
        let turnMosaic = ScrollMosaic(.down, maxLength: 5000, temporaryDirectory: turnDir)
        let hStart = hPage.frame(0)
        #expect(try await turnMosaic.track(hStart) == .aligned)
        try manager.removeItem(at: turnDir)
        do {
            _ = try await turnMosaic.track(hPage.frame(180))
            Issue.record("Expected allocation error during perpendicular turn")
        } catch is ShotError {}
        #expect(await turnMosaic.axis == .down)
        #expect(await turnMosaic.progress.length == 300)
        let turnExport = try await turnMosaic.takeImage()
        #expect(turnExport.width == 600 && turnExport.height == 300)
        for pt in [(50, 50), (300, 150), (550, 250)] {
            #expect(try sampleRGBA(turnExport, x: pt.0, y: pt.1) == sampleRGBA(hStart, x: pt.0, y: pt.1))
        }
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

    @Test("ScrollFeed skips static copies and bridges sudden fast scroll from rest")
    func lazyBridgeFrameCopy() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let page = TexturedScrollPage(cross: 300, viewLength: 600, totalLength: 1800)
        let buf0 = try makeBGRAStreamBuffer(page.frame(0))
        let buf300 = try makeBGRAStreamBuffer(page.frame(300))
        let buf340 = try makeBGRAStreamBuffer(page.frame(340))
        let buf600 = try makeBGRAStreamBuffer(page.frame(600))

        let counter = Counter()
        let feed = ScrollFeed { counter.increment() }
        let t0 = DispatchTime.now()

        // Baseline frame wakes once with zero bridge copies.
        feed.ingestFrame(buf0, now: t0)
        #expect(counter.count == 1 && feed.hasChange && feed.bridge.isEmpty && feed.bufferedBytes == 0)
        #expect(try feed.take())

        // Identical static frames do zero copies and zero wakeups.
        for ms in [35, 70, 105] {
            feed.ingestFrame(buf0, now: t0 + .milliseconds(ms))
        }
        #expect(counter.count == 1 && !feed.hasChange && feed.bridge.isEmpty && feed.bufferedBytes == 0)

        // First change copies; sub-30ms burst change skips copy while keeping hasChange set.
        feed.ingestFrame(buf300, now: t0 + .milliseconds(110))
        #expect(feed.bridge.count == 1 && feed.bufferedBytes > 0 && feed.hasChange)
        feed.ingestFrame(buf340, now: t0 + .milliseconds(120))
        #expect(feed.bridge.count == 1 && feed.hasChange)

        // Sudden fast flick from rest recovers through intermediate bridge frames.
        let flickFeed = ScrollFeed {}
        flickFeed.ingestFrame(buf0, now: t0)
        flickFeed.ingestFrame(buf0, now: t0 + .milliseconds(40))
        flickFeed.ingestFrame(buf300, now: t0 + .milliseconds(80))
        flickFeed.ingestFrame(buf600, now: t0 + .milliseconds(120))
        #expect(flickFeed.bridge.count == 2 && flickFeed.bufferedBytes > 0)

        let mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(page.frame(0)) == .aligned)
        #expect(try await mosaic.track(page.frame(900), through: flickFeed.bridge) == .aligned)
        #expect(await mosaic.progress.length == 1500)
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
        #expect(Artwork.outputColorSpace(for: CGColorSpace(name: CGColorSpace.linearSRGB)).name == CGColorSpace.displayP3)
        #expect(Artwork.outputColorSpace(for: CGColorSpace(name: CGColorSpace.linearDisplayP3)).name == CGColorSpace.displayP3)
        #expect(Artwork.outputColorSpace(for: CGColorSpace(name: CGColorSpace.genericRGBLinear)).name == CGColorSpace.displayP3)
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
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) { _, _ in }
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

    private func draggedData(_ provider: NSItemProvider, type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? ShotError("Missing \(type.identifier) data")) }
            }
        }
    }

    private func draggedFileURL(_ provider: NSItemProvider) async throws -> URL {
        let bytes = try await draggedData(provider, type: .fileURL)
        return try #require(URL(dataRepresentation: bytes, relativeTo: nil))
    }

    private func checkImage(_ url: URL, type: UTType, width: Int, height: Int) throws {
        #expect(url.pathExtension == type.preferredFilenameExtension)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == type.identifier)
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == width && decoded.height == height)
    }

    @Test("Editor and preview drags offer the selected file type and matching bytes", arguments: ScreenshotFormat.allCases)
    @MainActor func dragOutputFormat(_ format: ScreenshotFormat) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "modaShot.drag.format.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.format = format
        settings.output.saveAtOne = true
        let image = try makeP3Image(width: 320, height: 200, rgba: (1, 0, 0, 1))
        let type = format.type
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let photo = PhotoEntry(name: "A/B", source: image, url: directory.appendingPathComponent("source.png"), capture: true)
        try Artwork.write(image, to: photo.file)
        photo.scale = 2
        let card = PreviewCard(Recent(media: .image(photo)), image: image, settings: settings)
        #expect(!card.holdsFullRaster)
        card.setZoom(4)
        card.pan(x: -20, y: -40)
        defer { card.close() }
        let provider = card.dragProvider(in: directory)
        let editor = EditorModel(Artwork(image), name: photo.name, settings: settings) { _ in }
        editor.sourceScale = 2
        editor.format = type
        settings.format = format == .png ? .jpeg : .png
        let drag = ScreenshotDrag(editor: editor, directory: directory)
        editor.format = settings.format.type
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let item = drag.pasteboardItem()
        let imageType = NSPasteboard.PasteboardType(type.identifier)
        #expect(item.types.contains(imageType))
        #expect(provider.registeredTypeIdentifiers.contains(type.identifier))
        if type != .png {
            #expect(!item.types.contains(.png))
            #expect(!provider.registeredTypeIdentifiers.contains(UTType.png.identifier))
        }
        try #require(board.writeObjects([item]))
        let imageBytes = try #require(board.data(forType: imageType))
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let editorURL = try #require(files?.first)
        #expect(try Data(contentsOf: editorURL) == imageBytes)
        let previewURL = try await draggedFileURL(provider)
        let data = try await draggedData(provider, type: type)
        #expect(try Data(contentsOf: previewURL) == data)
        let fileBytes: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? ShotError("Missing image file"))
                    return
                }
                continuation.resume(with: Result { try Data(contentsOf: url) })
            }
        }
        #expect(fileBytes == data)
        for url in [editorURL, previewURL] {
            #expect(url.deletingPathExtension().lastPathComponent == "A-B")
            try checkImage(url, type: type, width: 160, height: 100)
        }
    }

    @Test("Batch drag and save use the requested type for archived and scaled captures", arguments: ScreenshotFormat.allCases)
    @MainActor func batchDragFormat(_ format: ScreenshotFormat) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = try makeP3Image(width: 320, height: 200, rgba: (1, 0, 0, 1))
        let png = folder.appendingPathComponent("original.png")
        try Artwork.write(image, to: png)
        let saved = SavedShot(id: UUID(), name: "Batch", date: Date(), size: CGSize(width: 320, height: 200),
            scale: 2, bytes: try ExportSize.bytes(png))
        let entry = Recent(media: .image(PhotoEntry(saved: saved, url: png, capture: true)))
        let full = try await BatchImage.prepare(entry, oneX: false, folder: folder, selected: true, type: format.type)
        let small = try await BatchImage.prepare(entry, oneX: true, folder: folder, selected: true, type: format.type)
        let ordered = try BatchImage.orderedFiles([small, full]) as [URL]
        try #require(ordered.count == 2)
        #expect(ordered.map { $0.deletingPathExtension().lastPathComponent } == ["1 - Batch", "2 - Batch"])
        try checkImage(ordered[0], type: format.type, width: 160, height: 100)
        try checkImage(ordered[1], type: format.type, width: 320, height: 200)
        try checkImage(full.transfer.losslessURL, type: .png, width: 320, height: 200)
        let output = try await BatchImage.save([small, full], to: folder)
        for url in ordered {
            #expect(try Data(contentsOf: output.appendingPathComponent(url.lastPathComponent)) == Data(contentsOf: url))
        }
    }

    @Test("Copy as file respects the editor choice and skips cached PNG bytes for JPEG")
    @MainActor func copyFileOutputFormat() async throws {
        let suite = "modaShot.copy.format.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let studio = Studio(defaults: defaults)
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: studio.sessionURL)
            board.releaseGlobally()
        }
        studio.settings.format = .jpeg
        let image = try makeP3Image(width: 320, height: 200, rgba: (1, 0, 0, 1))
        let photo = PhotoEntry(name: "Copy", source: image, url: studio.sessionURL.appendingPathComponent("source.png"), capture: true)
        let screen = try #require(NSScreen.main)
        let action = ScreenshotAction(destination: .stay, copies: true, copyFormat: .file)
        let delivery = studio.presentScreenshot(Recent(media: .image(photo)), image: image, screen: screen,
            action: action, pasteboard: board, png: ImageActions.encodePNG(Artwork(image)))
        let result = try #require(await delivery?.value)
        try checkImage(result.url, type: .jpeg, width: 320, height: 200)

        let preview = PreviewCard(Recent(media: .image(photo)), image: image, settings: studio.settings)
        preview.transferDirectory = studio.sessionURL
        board.clearContents()
        preview.action(copy: true, pasteboard: board, format: .file)
        for _ in 0..<100 where preview.working { try await Task.sleep(for: .milliseconds(25)) }
        let previewFiles = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        try checkImage(#require(previewFiles?.first), type: .jpeg, width: 320, height: 200)

        let editor = EditorModel(Artwork(image), name: photo.name, settings: studio.settings) { _ in }
        editor.format = .heic
        board.clearContents()
        editor.copyImage(as: .file, pasteboard: board)
        editor.format = .png
        for _ in 0..<100 where editor.busy { try await Task.sleep(for: .milliseconds(25)) }
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let copied = try #require(files?.first)
        defer { try? FileManager.default.removeItem(at: copied.deletingLastPathComponent()) }
        try checkImage(copied, type: .heic, width: 320, height: 200)
    }

    @Test("Editor drags lock the edited PNG and save scale at drag start")
    @MainActor func editorDragSnapshot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "modaShot.editor.drag.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.output.saveAtOne = true
        settings.output.copyAtOne = false
        let image = try makeP3Image(width: 320, height: 200, rgba: (1, 0, 0, 1))
        let editor = EditorModel(Artwork(image), name: "A/B", settings: settings) { _ in }
        editor.sourceScale = 2
        editor.cropping = CGRect(x: 40, y: 20, width: 240, height: 160)
        editor.applyCrop()
        var ink = Ink(.mosaic)
        ink.redact = .solid
        editor.put(Mark(tool: .mosaic, a: CGPoint(x: 100, y: 60), b: CGPoint(x: 220, y: 140), ink: ink))
        let canvas = DrawingView(model: editor)
        canvas.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        editor.choose(.text)
        canvas.beginText(at: CGPoint(x: 64, y: 32), index: nil)
        try #require(canvas.editingTextView).string = "Note"

        let first = ScreenshotDrag(editor: editor, directory: folder)
        #expect(!canvas.isEditingText && editor.edits.marks.last?.text == "Note")
        #expect(editor.hasPendingEdits)
        let dragItem = try first.draggingItem(at: CGPoint(x: 50, y: 50))
        #expect(dragItem.draggingFrame.contains(CGPoint(x: 50, y: 50)))
        #expect(dragItem.draggingFrame.size == CGSize(width: 160, height: 160 * 2.0 / 3.0))
        let preview = try #require(dragItem.imageComponents?.first?.contents as? NSImage)
        let pixels = try #require(preview.cgImage(forProposedRect: nil, context: nil, hints: nil))
        // AppKit 的 Retina 缩略图可能是每像素 64 位的浮点图像。
        let bitmap = NSBitmapImageRep(cgImage: pixels)
        let center = try #require(bitmap.colorAt(x: pixels.width / 2, y: pixels.height / 2)?.usingColorSpace(.sRGB))
        let corner = try #require(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
        #expect(center.redComponent < 0.4 && corner.redComponent > 0.8)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        editor.undo()
        editor.undo()
        settings.output.saveAtOne = false
        let second = ScreenshotDrag(editor: editor, directory: folder)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func read(_ drag: ScreenshotDrag) throws -> URL {
            board.clearContents()
            try #require(board.writeObjects([drag.pasteboardItem()]))
            let bytes = try #require(board.data(forType: .fileURL))
            let url = try #require(URL(dataRepresentation: bytes, relativeTo: nil))
            let png = try #require(board.data(forType: .png))
            #expect(try Data(contentsOf: url) == png)
            return url
        }
        let firstURL = try read(first)
        let secondURL = try read(second)
        #expect(firstURL != secondURL && firstURL.lastPathComponent == "A-B.png")
        let masked = try Artwork.load(firstURL)
        let unmasked = try Artwork.load(secondURL)
        #expect(masked.width == 120 && masked.height == 80)
        #expect(unmasked.width == 240 && unmasked.height == 160)
        #expect(try sampleRGBA(masked, x: 60, y: 40).0 < 100)
        #expect(try sampleRGBA(unmasked, x: 120, y: 80) == (255, 0, 0, 255))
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

        let fileURL = try await draggedFileURL(provider)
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

        let pngData = try await draggedData(provider, type: .png)
        let pngSource = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
        let fromDataRep = try #require(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
        #expect(fromDataRep.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try sampleRGBA(fromDataRep, x: 8, y: 8) == (255, 0, 0, 255))

        let secondProvider = card.dragProvider(in: tempDir)
        let secondURL = try await draggedFileURL(secondProvider)
        #expect(secondURL == fileURL)

        let subdirs = try manager.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.hasDirectoryPath }
        #expect(subdirs.count == 1)
    }
}
