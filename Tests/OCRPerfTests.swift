import AppKit
import CoreGraphics
import Foundation
import Synchronization
import Testing
import Vision
@testable import modaShot

@Suite("OCR performance and mapping", .serialized)
struct OCRPerfTests {
    @Test("Recognition size caps Retina/4K/5K screenshots and preserves long-image text width")
    func recognitionSizeCapsOversizedCaptures() {
        #expect(TextScan.recognitionSize(width: 1920, height: 1080) == (1920, 1080))
        #expect(TextScan.recognitionSize(width: 2560, height: 1440) == (2560, 1440))

        let retina = TextScan.recognitionSize(width: 3024, height: 1964)
        #expect(max(retina.width, retina.height) <= TextScan.maxRecognitionEdge)
        #expect(min(retina.width, retina.height) >= TextScan.minReadableShortEdge)

        let fourK = TextScan.recognitionSize(width: 3840, height: 2160)
        #expect(max(fourK.width, fourK.height) <= TextScan.maxRecognitionEdge)
        #expect(min(fourK.width, fourK.height) >= TextScan.minReadableShortEdge)

        let fiveK = TextScan.recognitionSize(width: 5120, height: 2880)
        #expect(fiveK == (2560, 1440))

        let longScroll = TextScan.recognitionSize(width: 1440, height: 12000)
        #expect(longScroll.width >= 1440)
        #expect(longScroll.height >= 8000)

        let retinaScroll = TextScan.recognitionSize(width: 2880, height: 16000)
        #expect(retinaScroll.width <= TextScan.maxRecognitionEdge)
        #expect(retinaScroll.width >= TextScan.minReadableShortEdge)
    }

    @Test("Downscaled OCR boxes map back into original image coordinates")
    func downscaledBoxesMapToOriginalCoordinates() async throws {
        let image = try Self.renderTextImage(
            width: 4200, height: 1800,
            text: "MAP-RIGHT-EDGE",
            at: CGPoint(x: 3180, y: 820),
            fontSize: 64
        )
        let prepared = try TextScan.preparedImage(image)
        #expect(prepared.width < image.width)
        #expect(prepared.height < image.height)

        let lines = try await TextScan.read(image, codeMode: true)
        let match = try #require(lines.first { $0.text.replacingOccurrences(of: " ", with: "").contains("MAP") })
        #expect(match.box.midX > 2800)
        #expect(match.box.maxX <= CGFloat(image.width) + 2)
        #expect(match.box.minX >= 0)
        #expect(match.box.maxY <= CGFloat(image.height) + 2)

        let token = match.boundingBox(for: match.text.startIndex..<match.text.endIndex)
        #expect(token.midX > 2800)
        #expect(abs(token.midX - match.box.midX) < match.box.width)

        let wronglyMapped = TextScan.pixelRect(
            for: CGRect(x: match.box.minX / CGFloat(image.width), y: 0.4, width: 0.1, height: 0.05),
            width: prepared.width,
            height: prepared.height
        )
        #expect(match.box.midX > wronglyMapped.midX + 400)
    }

    @Test("History indexing uses fast recognition while copy-text stays accurate")
    func recognitionLevelsMatchUseCase() {
        #expect(TextScan.makeRequest(codeMode: false).recognitionLevel == .accurate)
        #expect(TextScan.makeRequest(codeMode: true, recognition: .accurate).recognitionLevel == .accurate)
        #expect(TextScan.makeRequest(codeMode: false, recognition: .fast).recognitionLevel == .fast)
        #expect(TextScan.makeRequest(codeMode: true).usesLanguageCorrection == false)
    }

    @Test("Vision OCR runs off the main thread and cached repeats skip a second pass")
    @MainActor func ocrRunsOffMainAndCaches() async throws {
        let image = try Self.renderTextImage(
            width: 960, height: 240,
            text: "CACHE-OCR-42",
            at: CGPoint(x: 40, y: 90),
            fontSize: 48
        )
        let callsOnMain = Mutex<[Bool]>([])
        try await TextScan.$debugPerformHook.withValue({ onMain in callsOnMain.withLock { $0.append(onMain) } }) {
            let first = try await TextScan.content(image, qr: false, codeMode: true)
            #expect(first.contains("CACHE"))
            #expect(TextScan.debugHasCachedRows(for: image, codeMode: true))
            let second = try await TextScan.content(image, qr: false, codeMode: true)
            #expect(second == first)
        }
        #expect(callsOnMain.withLock { $0 } == [false])
    }

    @Test("Editor OCR completes on its own pasteboard with a mounted canvas")
    @MainActor func editorOCRWritesToInjectedPasteboard() async throws {
        _ = NSApplication.shared
        let image = try Self.renderTextImage(
            width: 720, height: 180, text: "BOARD-42", at: CGPoint(x: 28, y: 64), fontSize: 40)
        let model = EditorModel(Artwork(image), name: "OCR") { _ in }
        let board = NSPasteboard.withUniqueName()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 720, height: 180),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            model.cancelScan()
            window.contentView = nil
            window.close()
            board.releaseGlobally()
        }
        window.contentView = DrawingView(model: model)
        model.pasteboard = board
        model.scan(redact: false, codeMode: true)
        let task = try #require(model.scanTask)
        await task.value
        #expect(!model.busy)
        let copied = try #require(board.string(forType: .string))
        #expect(copied.contains("BOARD"))
    }

    @Test("OCR cache hits for a live image and does not retain it after release")
    func cacheHitsLiveImageWithoutRetainingIt() async throws {
        var image: CGImage? = try Self.renderTextImage(
            width: 720, height: 180,
            text: "WEAK-CACHE-7",
            at: CGPoint(x: 28, y: 64),
            fontSize: 40
        )
        weak let retained = image
        let first = try await TextScan.content(try #require(image), qr: false, codeMode: true)
        #expect(first.contains("WEAK"))

        #expect(TextScan.debugHasCachedRows(for: try #require(image), codeMode: true))
        let second = try await TextScan.content(try #require(image), qr: false, codeMode: true)
        #expect(second == first)
        #expect(retained != nil)

        image = nil
        // Task.yield 不会排空 autoreleasepool；等到弱引用真正归零，超时仍视为泄漏。
        let deadline = ContinuousClock.now + .seconds(2)
        while retained != nil && ContinuousClock.now < deadline {
            autoreleasepool {}
            await Task.yield()
        }
        #expect(retained == nil)

        let historyImage = try Self.renderTextImage(
            width: 640, height: 160,
            text: "FAST-INDEX",
            at: CGPoint(x: 24, y: 56),
            fontSize: 36
        )
        _ = try await TextScan.content(historyImage, qr: false, recognition: .fast)
        #expect(!TextScan.debugHasCachedRows(for: historyImage, recognition: .fast))
        _ = try await TextScan.content(historyImage, qr: false, recognition: .fast)
        #expect(!TextScan.debugHasCachedRows(for: historyImage, recognition: .fast))
    }

    @Test("Cancelling an in-flight OCR task returns promptly")
    func cancellationStopsVisionPromptly() async throws {
        let image = try Self.renderBusyImage(width: 2560, height: 1440)
        let started = ContinuousClock.now
        let task = Task.detached(priority: .userInitiated) {
            try await TextScan.readRows(image, codeMode: false)
        }
        try await Task.sleep(for: .milliseconds(40))
        task.cancel()
        do {
            _ = try await task.value
        } catch is CancellationError {
            // Expected when Vision observes cancellation before finishing.
        } catch {
            // Vision may surface cancel as a request error; the task still has to unwind quickly.
        }
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .seconds(4))
    }

    @Test("Downscaled 5K OCR still reads small UI text and stays within a latency budget")
    func fiveKDownscaleKeepsQualityAndImprovesLatency() async throws {
        let image = try Self.renderTextImage(
            width: 5120, height: 2880,
            text: "Save changes  设置完成  fn main()",
            at: CGPoint(x: 180, y: 1360),
            fontSize: 36
        )
        let prepared = try TextScan.preparedImage(image)
        #expect(prepared.width == 2560)
        #expect(prepared.height == 1440)

        let started = ContinuousClock.now
        let text = try await TextScan.content(image, qr: false, codeMode: true)
        let elapsed = started.duration(to: .now)
        #expect(text.localizedCaseInsensitiveContains("Save"))
        #expect(text.contains("设置") || text.contains("完成") || text.contains("main"))
        #expect(elapsed < .seconds(8))
    }

    private static func renderTextImage(
        width: Int, height: Int, text: String, at point: CGPoint, fontSize: CGFloat
    ) throws -> CGImage {
        let ctx = try #require(Artwork.bitmap(width, height, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        (text as NSString).draw(at: point, withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.black,
        ])
        NSGraphicsContext.restoreGraphicsState()
        return try #require(ctx.makeImage())
    }

    private static func renderBusyImage(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(Artwork.bitmap(width, height))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .regular),
            .foregroundColor: NSColor.black,
        ]
        for row in 0..<28 {
            ("let value_\(row) = \"ocr-cancel-\(row)-abcdefghijklmnopqrstuvwxyz\"" as NSString)
                .draw(at: CGPoint(x: 24, y: CGFloat(20 + row * 48)), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
        return try #require(ctx.makeImage())
    }
}
