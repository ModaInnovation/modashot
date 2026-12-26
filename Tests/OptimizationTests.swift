import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import modaShot

@Suite("Optimization regressions")
struct OptimizationTests {
    @Test("ScrollPixels brightness matches the original integer weights")
    func brightnessMatchesReference() throws {
        let image = try patternedImage(width: 37, height: 29)
        let pixels = try #require(ScrollPixels(image))
        let cases: [(Bool, Int?, Int?)] = [
            (false, nil, 8),
            (true, nil, 8),
            (false, 7, nil),
            (true, 7, nil),
            (false, 5, 6),
            (true, 5, 6),
        ]
        for (horizontal, lines, lanes) in cases {
            let actual = pixels.brightness(horizontal: horizontal, lines: lines, lanes: lanes)
            let expected = referenceBrightness(pixels, horizontal: horizontal, lines: lines, lanes: lanes)
            #expect(actual == expected)
        }
    }

    @Test("ScrollPixels detects identical and changed frames")
    func identicalPixelDetection() throws {
        let first = try #require(ScrollPixels(try patternedImage(width: 24, height: 18)))
        let same = try #require(ScrollPixels(try patternedImage(width: 24, height: 18)))
        let changedImage = try patternedImage(width: 24, height: 18, seed: 9)
        let changed = try #require(ScrollPixels(changedImage))
        #expect(first.hasSamePixels(as: same))
        #expect(!first.hasSamePixels(as: changed))
        let otherSize = try #require(ScrollPixels(try patternedImage(width: 20, height: 18)))
        #expect(!first.hasSamePixels(as: otherSize))
    }

    @Test("Repeating an unchanged scroll frame keeps the mosaic aligned")
    func identicalScrollFrameStaysAligned() async throws {
        let page = try patternedImage(width: 180, height: 420)
        let frame = try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 180, height: 160)))
        let mosaic = ScrollMosaic(.down, maxLength: 2000)
        #expect(try await mosaic.track(frame) == .aligned)
        let before = await mosaic.progress
        #expect(try await mosaic.track(frame) == .aligned)
        #expect(try await mosaic.track(frame) == .aligned)
        let after = await mosaic.progress
        #expect(after.length == before.length)
        #expect(after.position == before.position)
        let shifted = try #require(page.cropping(to: CGRect(x: 0, y: 40, width: 180, height: 160)))
        #expect(try await mosaic.track(shifted) == .aligned)
        let moved = await mosaic.progress
        #expect(moved.position != before.position)
        #expect(try await mosaic.track(shifted) == .aligned)
        let settled = await mosaic.progress
        #expect(settled.position == moved.position)
        #expect(settled.committed >= moved.committed)
    }

    @Test("Window shadow trim still crops to the opaque bounds")
    func trimTransparentBounds() throws {
        let canvas = try #require(Artwork.bitmap(60, 50))
        canvas.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.4))
        canvas.fill(CGRect(x: 4, y: 14, width: 32, height: 24))
        canvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        canvas.fill(CGRect(x: 10, y: 20, width: 20, height: 12))
        let trimmed = CaptureSource.trimTransparent(try #require(canvas.makeImage()))
        #expect(trimmed.width == 32 && trimmed.height == 24)
    }

    @Test("Capture names stay stable after reusing the date formatter")
    func captureNameFormatterReuse() {
        let date = Date(timeIntervalSince1970: 1_704_067_200.125)
        let first = CaptureName.render(CaptureName.standard, kind: "截屏", date: date)
        let second = CaptureName.render(CaptureName.standard, kind: "截屏", date: date)
        #expect(first == second)
        #expect(first.contains("截屏"))
        #expect(!first.contains("/"))
    }

    @Test("Multi-area prepare still writes cropped PNG files off the caller")
    func frozenRegionPrepareWritesCrops() async throws {
        let image = try patternedImage(width: 80, height: 60)
        let frame = FrozenFrame(image: image, size: CGSize(width: 80, height: 60))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "modaShot-opt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let regions = [
            FrozenRegion(
                frame: frame, display: 1, box: CGRect(x: 8, y: 6, width: 20, height: 16),
                scale: 1, edits: nil, application: "Test")
        ]
        let items = try await FrozenRegion.prepare(regions, name: "opt", in: folder)
        #expect(items.count == 1)
        #expect(items[0].size == CGSize(width: 20, height: 16))
        let written = folder.appendingPathComponent(items[0].id.uuidString + ".png")
        #expect(FileManager.default.fileExists(atPath: written.path))
    }
}

private func patternedImage(width: Int, height: Int, seed: Int = 3) throws -> CGImage {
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

private func referenceBrightness(
    _ pixels: ScrollPixels, horizontal: Bool, lines: Int?, lanes: Int?
) -> [UInt8] {
    let columns = horizontal ? lines ?? pixels.width : lanes ?? pixels.width
    let rows = horizontal ? lanes ?? pixels.height : lines ?? pixels.height
    func part(_ index: Int, _ count: Int, _ size: Int) -> Range<Int> {
        let low = index * size / count
        return low..<max(low + 1, (index + 1) * size / count)
    }
    var result = [UInt8](repeating: 0, count: columns * rows)
    var sums = [UInt32](repeating: 0, count: pixels.width)
    for row in 0..<rows {
        for x in 0..<pixels.width { sums[x] = 0 }
        let down = part(row, rows, pixels.height)
        for y in down {
            let line = (pixels.base + y * pixels.rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<pixels.width {
                sums[x] &+= UInt32(line[x * 4]) * 29 &+ UInt32(line[x * 4 + 1]) * 150 &+ UInt32(line[x * 4 + 2]) * 77
            }
        }
        for column in 0..<columns {
            let across = part(column, columns, pixels.width)
            var total = 0
            for x in across { total &+= Int(sums[x]) }
            result[horizontal ? column * rows + row : row * columns + column] =
                UInt8(total / (256 * across.count * down.count))
        }
    }
    return result
}
