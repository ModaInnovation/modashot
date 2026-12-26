import AppKit
import CoreGraphics
import CoreVideo
import ScreenCaptureKit
import Testing
@testable import modaShot

private func makeP3BGRAImage(width: Int, height: Int, rowPadding: Int = 16, seed: Int = 3) throws -> CGImage {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let rowBytes = width * 4 + rowPadding
    let ctx = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
        space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
    for y in 0..<height {
        for x in 0..<width {
            let tone = CGFloat((x * 13 + y * 7 + seed * 11) % 251) / 250
            ctx.setFillColor(try #require(CGColor(colorSpace: p3, components: [tone, tone * 0.6, 1 - tone, 1])))
            ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
        }
    }
    return try #require(ctx.makeImage())
}

private func drawnPixels(_ image: CGImage) throws -> ScrollPixels {
    let pixels = try #require(ScrollPixels(
        width: image.width, height: image.height, onDisk: false, colorSpace: Artwork.outputColorSpace(for: image)))
    let context = try #require(pixels.context)
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return pixels
}

private func sampleBGRA(_ pixels: ScrollPixels, x: Int, y: Int) -> (UInt8, UInt8, UInt8, UInt8) {
    let offset = y * pixels.rowBytes + x * 4
    return (
        pixels.base.load(fromByteOffset: offset + 2, as: UInt8.self),
        pixels.base.load(fromByteOffset: offset + 1, as: UInt8.self),
        pixels.base.load(fromByteOffset: offset, as: UInt8.self),
        pixels.base.load(fromByteOffset: offset + 3, as: UInt8.self)
    )
}

private func makeBGRAScreenshot(_ image: CGImage) throws -> CGImage {
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let ctx = try #require(CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4 + 16,
        space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return try #require(ctx.makeImage())
}

private func makeStreamBuffer(_ image: CGImage) throws -> CVPixelBuffer {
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

private struct BridgePage {
    let page: CGImage
    let view: CGSize
    let horizontal: Bool

    init(horizontal: Bool = false) {
        self.horizontal = horizontal
        view = horizontal ? CGSize(width: 600, height: 300) : CGSize(width: 300, height: 600)
        var seed: UInt64 = 11
        func random(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(n))
        }
        let width = horizontal ? 3600 : 300
        let height = horizontal ? 300 : 3600
        let g = Artwork.bitmap(width, height, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))!
        g.setFillColor(CGColor(gray: 1, alpha: 1))
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for row in stride(from: 8, to: height - 20, by: 18) {
            var x = 12
            while x < width - 20 {
                let w = 8 + random(28)
                let gray = CGFloat(random(55)) / 100
                g.setFillColor(CGColor(gray: gray, alpha: 1))
                g.fill(CGRect(x: x, y: row, width: min(w, width - 20 - x), height: 7 + random(4)))
                x += w + 5
            }
        }
        page = g.makeImage()!
    }

    func frame(_ offset: Int) -> CGImage {
        let origin = horizontal ? CGPoint(x: offset, y: 0) : CGPoint(x: 0, y: offset)
        return page.cropping(to: CGRect(origin: origin, size: view))!
    }
}

@Suite("Scroll hot path", .serialized)
struct ScrollHotPathTests {
    @Test("32BGRA Display P3 screenshots wrap without a second full-frame draw")
    func bgraScreenshotWrapsWithoutDraw() throws {
        let image = try makeP3BGRAImage(width: 48, height: 36, rowPadding: 32)
        #expect(ScrollPixels.isDirectBGRA(image))
        #expect(image.colorSpace?.name == CGColorSpace.displayP3)
        #expect(image.bytesPerRow >= image.width * 4)

        let wrapped = try #require(ScrollPixels(image))
        #expect(!wrapped.usedFullFrameDraw)
        #expect(wrapped.rowBytes == image.bytesPerRow)
        #expect(wrapped.colorSpace.name == CGColorSpace.displayP3)
        #expect(wrapped.width == image.width && wrapped.height == image.height)

        let drawn = try drawnPixels(image)
        #expect(drawn.colorSpace.name == CGColorSpace.displayP3)
        for y in [0, 7, 18, 35] {
            for x in [0, 11, 24, 47] {
                #expect(sampleBGRA(wrapped, x: x, y: y) == sampleBGRA(drawn, x: x, y: y))
            }
        }
        var identical = true
        for y in 0..<wrapped.height where identical {
            if memcmp(wrapped.base + y * wrapped.rowBytes, drawn.base + y * drawn.rowBytes, wrapped.width * 4) != 0 {
                identical = false
            }
        }
        #expect(identical)

        let rgba = try #require(Artwork.bitmap(16, 12)?.makeImage())
        let rgbaPixels = try #require(ScrollPixels(rgba))
        #expect(rgbaPixels.usedFullFrameDraw)
    }

    @Test("Wrapped 32BGRA frames keep four-direction stitch pixels identical")
    func wrappedFramesStitchAllAxes() async throws {
        for axis in [ScrollAxis.down, .up, .right, .left] {
            let horizontal = axis.horizontal
            let page = BridgePage(horizontal: horizontal)
            func frame(_ offset: Int) throws -> CGImage {
                try makeBGRAScreenshot(page.frame(offset))
            }
            let offsets = axis.backward ? [3000, 2700, 2400, 2100, 1800, 1500] : [0, 300, 600, 900, 1200, 1500]
            let mosaic = ScrollMosaic(axis, maxLength: 8000)
            for offset in offsets {
                let shot = try frame(offset)
                #expect(ScrollPixels.isDirectBGRA(shot))
                let wrapped = try #require(ScrollPixels(shot))
                #expect(!wrapped.usedFullFrameDraw)
                #expect(wrapped.rowBytes == shot.bytesPerRow)
                #expect(wrapped.colorSpace.name == CGColorSpace.displayP3)
                #expect(try await mosaic.track(shot) == .aligned)
            }
            let stitched = try await mosaic.takeImage()
            #expect(stitched.colorSpace?.name == CGColorSpace.displayP3)
            #expect((horizontal ? stitched.width : stitched.height) == 2100)
            let crop = horizontal
                ? CGRect(x: axis.backward ? 1500 : 0, y: 0, width: 2100, height: 300)
                : CGRect(x: 0, y: axis.backward ? 1500 : 0, width: 300, height: 2100)
            let expected = try drawnPixels(try makeBGRAScreenshot(page.page.cropping(to: crop)!))
            let actual = try drawnPixels(stitched)
            #expect(actual.width == expected.width && actual.height == expected.height)
            var identical = actual.width == expected.width && actual.height == expected.height
            if identical {
                for y in 0..<actual.height where identical {
                    if memcmp(actual.base + y * actual.rowBytes, expected.base + y * expected.rowBytes, actual.width * 4) != 0 {
                        identical = false
                    }
                }
            }
            #expect(identical, "\(axis) wrapped stitch pixels must match the source page")
        }
    }

    @Test("Fingerprint short-circuits identical and changed frames before memcmp")
    func fingerprintShortCircuit() throws {
        let first = try #require(ScrollPixels(try makeP3BGRAImage(width: 32, height: 24, seed: 1)))
        let same = try #require(ScrollPixels(try makeP3BGRAImage(width: 32, height: 24, seed: 1)))
        let changed = try #require(ScrollPixels(try makeP3BGRAImage(width: 32, height: 24, seed: 8)))
        #expect(first.fingerprint == same.fingerprint)
        #expect(first.fingerprint != changed.fingerprint)
        #expect(first.hasSamePixels(as: same))
        #expect(!first.hasSamePixels(as: changed))
        let otherSize = try #require(ScrollPixels(try makeP3BGRAImage(width: 28, height: 24, seed: 1)))
        #expect(!first.hasSamePixels(as: otherSize))
    }

    @Test("Bridge recovery keeps correctness and respects the mismatch time budget")
    func bridgeBudgetAndRecovery() async throws {
        let page = BridgePage()
        let mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(page.frame(0)) == .aligned)
        let recovering = try (1...6).map { try makeStreamBuffer(page.frame($0 * 180)) }
        #expect(try await mosaic.track(page.frame(1260), through: recovering) == .aligned)
        #expect(await mosaic.progress.length == 1860)

        let lost = ScrollMosaic(.down)
        #expect(try await lost.track(page.frame(0)) == .aligned)
        await lost.setBridgeMatchBudget(.milliseconds(40))
        let noise = try (0..<14).map { index -> CVPixelBuffer in
            try makeStreamBuffer(try makeP3BGRAImage(width: 300, height: 600, rowPadding: 0, seed: 40 + index))
        }
        let result = try await lost.track(page.frame(2400), through: noise)
        #expect(result == .lost(nil) || result == .lost(.up) || result == .lost(.down))
        #expect(await lost.progress.length == 600)
        let lostSearch = await lost.lastBridgeSearch
        #expect(lostSearch / .milliseconds(1) <= 220)

        let recovered = ScrollMosaic(.down)
        #expect(try await recovered.track(page.frame(0)) == .aligned)
        #expect(try await recovered.track(page.frame(500)) != .aligned)
        #expect(try await recovered.track(page.frame(500), through: [try makeStreamBuffer(page.frame(250))]) == .aligned)
        #expect(await recovered.progress.length == 1100)
    }

    @Test("Visible overlay windows make startup exclusion fetch shareable content once")
    @MainActor func overlayExclusionFetchesOnceWhenWindowsVisible() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        await DisplayCaptureCache.identify()

        let screen = try #require(NSScreen.main)
        let panel = NSPanel(
            contentRect: CGRect(x: screen.frame.midX, y: screen.frame.midY, width: 160, height: 48),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.backgroundColor = .black
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        defer { panel.close() }

        let overlayIDs = ScrollCapture.validOverlayIDs([panel.windowNumber])
        #expect(!overlayIDs.isEmpty)
        for _ in 0..<25 {
            let visible = Set(DisplayCaptureCache.windowSnapshot().map(\.id))
            if overlayIDs.isSubset(of: visible) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(overlayIDs.isSubset(of: Set(DisplayCaptureCache.windowSnapshot().map(\.id))))

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            content = try await SCShareableContent.currentProcess
        }
        let display = try #require(content.displays.first { $0.displayID == screen.displayID } ?? content.displays.first)
        let source = CaptureSource(
            filter: SCContentFilter(display: display, excludingWindows: []),
            region: CGRect(x: 40, y: 40, width: 200, height: 160),
            displayID: display.displayID)

        ScrollCapture.resetOverlayExclusionProbe()
        _ = await ScrollCapture.excludingOwnOverlays(
            from: source, displayID: display.displayID, overlayIDs: overlayIDs,
            hideDesktopIcons: false, excludeOwnApp: true)
        #expect(ScrollCapture.shareableContentFetchCount == 1)

        ScrollCapture.resetOverlayExclusionProbe()
        _ = await ScrollCapture.excludingOwnOverlays(
            from: source, displayID: display.displayID, overlayIDs: overlayIDs,
            hideDesktopIcons: false, excludeOwnApp: false)
        #expect(ScrollCapture.shareableContentFetchCount == 1)
    }
}
