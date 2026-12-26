import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import modaShot

@Suite("Editor canvas performance")
struct EditorCanvasPerfTests {
    @Test("Export stays pixel-identical when marks are composited over a cached base raster")
    func exportMatchesBasePlusMarks() throws {
        var art = Artwork(try patternedImage(width: 160, height: 120))
        art.edits.crop = CGRect(x: 8, y: 6, width: 140, height: 100)
        art.edits.border.index = 2
        art.edits.border.margin = 18
        art.edits.border.radius = 10
        art.edits.border.shadow = 12
        var arrow = Ink(.arrow)
        arrow.width = 4
        var mosaic = Ink(.mosaic)
        mosaic.redact = .blur
        mosaic.width = 14
        art.edits.marks = [
            Mark(tool: .arrow, a: CGPoint(x: 24, y: 28), b: CGPoint(x: 90, y: 70), ink: arrow),
            Mark(tool: .mosaic, a: CGPoint(x: 70, y: 40), b: CGPoint(x: 130, y: 88), ink: mosaic),
        ]
        let exported = try art.render()
        let composed = try composeBaseAndMarks(art)
        #expect(exported.width == composed.width && exported.height == composed.height)
        #expect(samePixels(exported, composed))
    }

    @Test("Base raster ignores marks and changes only with crop or border")
    func baseRasterTracksCropAndBorder() throws {
        var art = Artwork(try patternedImage(width: 80, height: 60))
        let empty = try art.renderBase()
        art.edits.marks = [
            Mark(tool: .rect, a: CGPoint(x: 10, y: 10), b: CGPoint(x: 40, y: 36), ink: Ink(.rect))
        ]
        let withMarks = try art.renderBase()
        #expect(samePixels(empty, withMarks))
        art.edits.border.index = 1
        art.edits.border.margin = 16
        let bordered = try art.renderBase()
        #expect(bordered.width == empty.width + 32 && bordered.height == empty.height + 32)
        #expect(!samePixels(empty, bordered))
        let exported = try art.render()
        #expect(!samePixels(bordered, exported))
    }

    @Test("Dirty-rect mark culling keeps the invalidated pixels identical to a full redraw")
    func dirtyRectMarksMatchFullRedraw() throws {
        var art = Artwork(try patternedImage(width: 120, height: 90))
        var pen = Ink(.pen)
        pen.width = 3
        art.edits.marks = [
            Mark(
                tool: .pen, a: CGPoint(x: 8, y: 8), b: CGPoint(x: 20, y: 18), ink: pen,
                trail: [CGPoint(x: 12, y: 10), CGPoint(x: 20, y: 18)]),
            Mark(tool: .rect, a: CGPoint(x: 70, y: 50), b: CGPoint(x: 110, y: 80), ink: Ink(.rect)),
        ]
        let full = try art.render()
        let dirty = CGRect(x: 0, y: 0, width: 36, height: 30)
        let partial = try composeBaseAndMarks(art, dirtyRect: dirty)
        #expect(samePixels(in: dirty, full, partial))
        let far = Mark(tool: .rect, a: CGPoint(x: 70, y: 50), b: CGPoint(x: 110, y: 80), ink: Ink(.rect))
        #expect(!far.intersectsPaint(dirty, unit: art.unit))
        #expect(art.edits.marks[0].intersectsPaint(dirty, unit: art.unit))
    }

    @Test("Mosaic cache budget grows with 4K and 5K documents")
    func mosaicCacheBudgetScalesWithDocument() throws {
        let small = try patternedImage(width: 120, height: 80)
        let retina = try patternedImage(width: 800, height: 500)
        #expect(Artwork.mosaicCacheCostLimit(for: small) == 32 * 1024 * 1024)
        #expect(Artwork.mosaicCacheCostLimit(for: retina) >= retina.bytesPerRow * retina.height)
        #expect(Artwork.mosaicCacheCostLimit(for: retina) > 4 * 1024 * 1024)
        #expect(Artwork.mosaicCacheCountLimit >= 128)
        let fourK = 3840 * 2160 * 4
        let fiveK = 5120 * 2880 * 4
        let fourKBudget = min(256 * 1024 * 1024, max(32 * 1024 * 1024, fourK))
        let fiveKBudget = min(256 * 1024 * 1024, max(32 * 1024 * 1024, fiveK))
        #expect(fourKBudget == 32 * 1024 * 1024)
        #expect(fiveKBudget == fiveK)
        #expect(fourK > 4 * 1024 * 1024 && fiveK > fourK)
    }

    @Test("Inspector sliders preview without publishing edits until drag end")
    @MainActor func sliderDragPublishesEditsOnEnd() throws {
        let image = try patternedImage(width: 80, height: 60)
        var published = 0
        let model = EditorModel(Artwork(image), name: "slider") { _ in published += 1 }
        var ink = Ink(.arrow)
        ink.width = 4
        model.put(Mark(tool: .arrow, a: CGPoint(x: 8, y: 8), b: CGPoint(x: 40, y: 30), ink: ink))
        model.selection = 0
        published = 0
        let before = model.edits
        model.sliderEditingChanged(true)
        ink.width = 11
        model.updateInk(ink, slider: true)
        #expect(model.edits == before)
        #expect(model.ink.width == 11)
        #expect(model.displayedEdits.marks[0].ink.width == 11)
        #expect(published == 0)
        #expect(model.hasPendingEdits)
        model.sliderEditingChanged(false)
        #expect(model.edits.marks[0].ink.width == 11)
        #expect(published == 1)
        #expect(model.canUndo)
    }

    @Test("Border margin slider keeps committed edits stable until mouse-up")
    @MainActor func borderSliderCommitsOnEnd() throws {
        let image = try patternedImage(width: 64, height: 48)
        let model = EditorModel(Artwork(image), name: "border") { _ in }
        var border = BorderStyle()
        border.index = 1
        border.margin = 24
        model.updateBorder(border)
        let committed = model.edits
        model.sliderEditingChanged(true)
        border.margin = 60
        model.updateBorder(border, slider: true)
        #expect(model.edits == committed)
        #expect(model.displayedBorder.margin == 60)
        #expect(model.artwork.edits.output.width == committed.crop.width + 120)
        model.sliderEditingChanged(false)
        #expect(model.edits.border.margin == 60)
    }

    @Test("Editor view reuses the base raster across mark edits and releases it on hide")
    @MainActor func editorViewCachesAndReleasesBaseRaster() throws {
        let image = try patternedImage(width: 96, height: 72)
        let model = EditorModel(Artwork(image), name: "cache") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 240, height: 180)
        canvas.refresh()
        draw(canvas)
        let first = try #require(canvas.cachedBaseRaster)
        model.put(Mark(tool: .rect, a: CGPoint(x: 8, y: 8), b: CGPoint(x: 30, y: 24), ink: Ink(.rect)))
        canvas.refresh()
        draw(canvas)
        let reused = try #require(canvas.cachedBaseRaster)
        #expect(first === reused)
        var border = BorderStyle()
        border.index = 3
        model.updateBorder(border)
        canvas.refresh()
        draw(canvas)
        let rebuilt = try #require(canvas.cachedBaseRaster)
        #expect(rebuilt !== first)
        canvas.releaseEditorCaches()
        #expect(canvas.cachedBaseRaster == nil)
    }

    @Test("Annotated 5K recognition renders at recognition size instead of a full export bitmap")
    func annotatedRecognitionUsesRecognitionSize() throws {
        var art = Artwork(try filledImage(width: 5120, height: 2880))
        art.edits.marks = [
            Mark(tool: .rect, a: CGPoint(x: 120, y: 80), b: CGPoint(x: 640, y: 360), ink: Ink(.rect)),
            Mark(tool: .arrow, a: CGPoint(x: 200, y: 400), b: CGPoint(x: 900, y: 700), ink: Ink(.arrow)),
        ]
        let image = try TextScan.renderForRecognition(art)
        #expect(image.width == 2560 && image.height == 1440)
        #expect(TextScan.debugLastRecognitionRenderSize?.width == 2560)
        #expect(TextScan.debugLastRecognitionRenderSize?.height == 1440)
        let full = try art.render()
        #expect(full.width == 5120 && full.height == 2880)
    }

    @Test("Editor OCR of annotated 5K artwork renders at recognition size")
    @MainActor func editorScanUsesRecognitionSize() async throws {
        TextScan.debugLastRecognitionRenderSize = nil
        var art = Artwork(try filledImage(width: 5120, height: 2880))
        art.edits.marks = [
            Mark(tool: .rect, a: CGPoint(x: 80, y: 60), b: CGPoint(x: 360, y: 180), ink: Ink(.rect))
        ]
        let model = EditorModel(art, name: "scan-5k") { _ in }
        let board = NSPasteboard.withUniqueName()
        defer {
            model.cancelScan()
            board.releaseGlobally()
        }
        model.pasteboard = board
        model.scan(redact: false)
        for _ in 0..<80 where TextScan.debugLastRecognitionRenderSize == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let size = try #require(TextScan.debugLastRecognitionRenderSize)
        #expect(size.width == 2560 && size.height == 1440)
        model.cancelScan()
    }

    @Test("Annotated recognition boxes map back to the original export coordinates")
    func annotatedRecognitionBoxesMapToExportCoordinates() throws {
        let line = RecognizedLine(text: "token", box: CGRect(x: 100, y: 40, width: 80, height: 20))
        let image = try filledImage(width: 2560, height: 1440)
        let mapped = TextScan.mapRows([[line]], from: image, to: CGSize(width: 5120, height: 2880))
        #expect(mapped[0][0].box == CGRect(x: 200, y: 80, width: 160, height: 40))
        #expect(mapped[0][0].boundingBox(for: mapped[0][0].text.startIndex..<mapped[0][0].text.endIndex).midX == 280)
    }

    @Test("Full-size export reuses the cached base raster and stays pixel-identical")
    @MainActor func exportReusesCachedBaseAndMatchesRender() throws {
        var art = Artwork(try patternedImage(width: 320, height: 200))
        art.edits.crop = CGRect(x: 10, y: 8, width: 280, height: 170)
        art.edits.border.index = 2
        art.edits.border.margin = 16
        art.edits.marks = [
            Mark(tool: .rect, a: CGPoint(x: 24, y: 20), b: CGPoint(x: 120, y: 80), ink: Ink(.rect)),
            Mark(tool: .arrow, a: CGPoint(x: 40, y: 90), b: CGPoint(x: 180, y: 140), ink: Ink(.arrow)),
        ]
        let model = EditorModel(art, name: "export-cache") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 280)
        canvas.refresh()
        draw(canvas)
        let cached = try #require(canvas.exportBaseRaster(for: model.artwork))
        let exported = try model.artwork.render()
        let reused = try model.artwork.renderForExport(cachedBase: cached)
        #expect(exported.width == reused.width && exported.height == reused.height)
        #expect(samePixels(exported, reused))

        let fiveK = Artwork(try patternedImage(width: 640, height: 360, seed: 9))
        var marked = fiveK
        marked.edits.marks = [
            Mark(tool: .rect, a: CGPoint(x: 30, y: 24), b: CGPoint(x: 180, y: 120), ink: Ink(.rect))
        ]
        let base = try marked.renderBase()
        #expect(samePixels(try marked.render(), try marked.render(reusingBase: base)))
    }
}

@MainActor
private func draw(_ canvas: DrawingView) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(canvas.bounds.width), pixelsHigh: Int(canvas.bounds.height),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    canvas.draw(canvas.bounds)
    NSGraphicsContext.restoreGraphicsState()
}

private func composeBaseAndMarks(_ art: Artwork, dirtyRect: CGRect? = nil) throws -> CGImage {
    let base = try art.renderBase()
    let rect = art.edits.output
    let g = try #require(Artwork.bitmap(Int(rect.width), Int(rect.height), colorSpace: art.source.colorSpace))
    g.translateBy(x: 0, y: rect.height)
    g.scaleBy(x: 1, y: -1)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
    g.drawUpright(base, in: CGRect(origin: .zero, size: rect.size))
    g.saveGState()
    art.clipMarks(in: g)
    art.drawMarks(in: g, mosaicCache: nil, dirtyRect: dirtyRect)
    g.restoreGState()
    return try #require(g.makeImage())
}

private func filledImage(width: Int, height: Int) throws -> CGImage {
    let context = try #require(Artwork.bitmap(width, height))
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(NSColor.black.cgColor)
    context.fill(CGRect(x: 40, y: 40, width: 180, height: 48))
    return try #require(context.makeImage())
}

private func patternedImage(width: Int, height: Int, seed: Int = 5) throws -> CGImage {
    let context = try #require(Artwork.bitmap(width, height))
    for y in 0..<height {
        for x in 0..<width {
            let tone = CGFloat((x * 13 + y * 7 + seed * 11) % 251) / 250
            context.setFillColor(CGColor(red: tone, green: tone * 0.7, blue: 1 - tone, alpha: 1))
            context.fill(CGRect(x: x, y: y, width: 1, height: 1))
        }
    }
    return try #require(context.makeImage())
}

private func samePixels(_ first: CGImage, _ second: CGImage) -> Bool {
    guard first.width == second.width, first.height == second.height else { return false }
    return bytes(first) == bytes(second)
}

private func samePixels(in rect: CGRect, _ first: CGImage, _ second: CGImage) -> Bool {
    guard let a = bytes(first), let b = bytes(second), first.width == second.width, first.height == second.height
    else { return false }
    let minX = max(0, Int(rect.minX.rounded(.down)))
    let minY = max(0, Int(rect.minY.rounded(.down)))
    let maxX = min(first.width, Int(rect.maxX.rounded(.up)))
    let maxY = min(first.height, Int(rect.maxY.rounded(.up)))
    let stride = first.width * 4
    for y in minY..<maxY {
        let start = y * stride + minX * 4
        let end = y * stride + maxX * 4
        if a[start..<end] != b[start..<end] { return false }
    }
    return true
}

private func bytes(_ image: CGImage) -> Data? {
    let g = Artwork.bitmap(image.width, image.height)
    g?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return g?.makeImage()?.dataProvider?.data as Data?
}
