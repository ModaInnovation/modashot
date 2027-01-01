import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
@testable import modaShot

@Suite("AI Developer Workflow Slice 1", .serialized)
struct AIDevWorkflowSlice1Tests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-slice1-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeP3RedBlueImage(width: Int = 120, height: Int = 120) throws -> CGImage {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(Artwork.bitmap(width, height, colorSpace: p3))
        ctx.setFillColor(try #require(CGColor(colorSpace: p3, components: [1, 0, 0, 1])))
        ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
        ctx.setFillColor(try #require(CGColor(colorSpace: p3, components: [0, 0, 1, 1])))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        return try #require(ctx.makeImage())
    }

    private static func samplePixel(_ image: CGImage, x: Int, y: Int) throws -> (Int, Int, Int, Int) {
        let data = try #require(image.dataProvider?.data as Data?)
        let offset = y * image.bytesPerRow + x * 4
        let isLittle = image.bitmapInfo.contains(.byteOrder32Little)
        switch (isLittle, image.alphaInfo) {
        case (true, .premultipliedFirst), (true, .first), (true, .noneSkipFirst):
            return (Int(data[offset + 2]), Int(data[offset + 1]), Int(data[offset]), Int(data[offset + 3]))
        case (false, .premultipliedFirst), (false, .first), (false, .noneSkipFirst):
            return (Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]), Int(data[offset]))
        default:
            return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
        }
    }

    @Test("CopyFormat.path persists, preserves spaces, and reuses file on Option-Command-C")
    @MainActor func copyFormatPathPersistenceAndReuse() async throws {
        let suite = "com.modashot.slice1.copypath.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = try Self.makeTempDir("copypath")
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
            board.releaseGlobally()
        }

        let settings = ScreenshotSettings(defaults: defaults)
        for action in [
            ScreenshotAction.copyPath,
            .copyPathAndPreview,
            ScreenshotAction(destination: .editor, copies: true, saves: false, copyFormat: .path),
        ] {
            settings.action = action
            #expect(ScreenshotSettings(defaults: defaults).action == action)
        }
        let legacy = try JSONDecoder().decode(ScreenshotAction.self, from: Data(#"{"destination":"stay","copies":true}"#.utf8))
        #expect(legacy == .clipboard && legacy.copyFormat == .image)
        let normalized = ScreenshotAction(destination: .preview, copies: false, saves: false, copyFormat: .path)
        #expect(normalized == .preview && normalized.copyFormat == .image)

        let image = try Self.makeP3RedBlueImage(width: 64, height: 64)
        let art = Artwork(image)
        let first = try #require(await ImageActions.deliver(
            art, name: "My Spaced Shot 01", format: .path, scale: 1,
            request: ClipboardRequest(board), directory: dir))
        let pathStr = try #require(board.string(forType: .string))
        #expect(pathStr == first.path && pathStr.contains("My Spaced Shot 01.png") && !pathStr.contains("%20"))
        #expect(try Artwork.load(URL(fileURLWithPath: pathStr)).width == 64)

        let editor = EditorModel(art, name: "Editor Spaced Shot", settings: settings) { _ in }
        editor.copyFilePath(pasteboard: board, directory: dir)
        for _ in 0..<80 where editor.busy { try await Task.sleep(for: .milliseconds(25)) }
        let editorPath1 = try #require(board.string(forType: .string))
        #expect(editor.message == tr("已复制文件路径"))
        editor.copyFilePath(pasteboard: board, directory: dir)
        for _ in 0..<80 where editor.busy { try await Task.sleep(for: .milliseconds(25)) }
        #expect(board.string(forType: .string) == editorPath1)

        settings.dismissAfterAction = false
        let entry = PhotoEntry(name: "Preview Spaced Shot", source: image, url: dir.appendingPathComponent("src.png"), capture: true)
        let card = PreviewCard(Recent(media: .image(entry)), image: image, settings: settings)
        card.pasteboard = board
        card.transferDirectory = dir
        let previewScreen = try #require(NSScreen.main)
        card.show(previewScreen)
        defer { card.close() }
        let optionCmdC = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option],
            timestamp: 0, windowNumber: 0, context: nil, characters: "c",
            charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        #expect(card.handleKeyEvent(optionCmdC))
        for _ in 0..<80 where card.working { try await Task.sleep(for: .milliseconds(25)) }
        let previewPath1 = try #require(board.string(forType: .string))
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: previewPath1).deletingLastPathComponent()) }
        #expect(previewPath1.contains("Preview Spaced Shot.png") && card.notice == .copiedPath)
        card.copyFilePath(pasteboard: board, directory: dir)
        for _ in 0..<80 where card.working { try await Task.sleep(for: .milliseconds(25)) }
        #expect(board.string(forType: .string) == previewPath1)

        let studio = Studio(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: studio.sessionURL) }
        studio.presentScreenshot(
            Recent(media: .image(entry)), image: image, screen: previewScreen, action: .copyPath, pasteboard: board)
        for _ in 0..<80 where board.string(forType: .string) == previewPath1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let delivered = try #require(board.string(forType: .string))
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: delivered).deletingLastPathComponent()) }
        #expect(FileManager.default.fileExists(atPath: delivered))

        let otherBoard = NSPasteboard.withUniqueName()
        defer { otherBoard.releaseGlobally() }
        let reqA = ClipboardRequest(board)
        let reqB = ClipboardRequest(otherBoard)
        try reqA.write(["board-a" as NSString])
        try reqB.write(["board-b" as NSString])
        #expect(board.string(forType: .string) == "board-a")
        #expect(otherBoard.string(forType: .string) == "board-b")
        let staleA = ClipboardRequest(board)
        let newerA = ClipboardRequest(board)
        #expect(throws: CancellationError.self) { try staleA.write(["stale" as NSString]) }
        try newerA.write(["newer" as NSString])
        #expect(board.string(forType: .string) == "newer")
    }

    @MainActor static func checkOCRSpatialGroupingAndCodeMode() async throws {
        let suite = "com.modashot.slice1.ocr.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(TextScan.makeRequest(codeMode: false).usesLanguageCorrection == true)
        #expect(TextScan.makeRequest(codeMode: true).usesLanguageCorrection == false)
        let settings = ScreenshotSettings(defaults: defaults)
        settings.ocrCodeMode = true
        #expect(ScreenshotSettings(defaults: defaults).ocrCodeMode == true)

        let observations: [RecognizedLine] = [
            RecognizedLine(text: "ok", box: CGRect(x: 260, y: 42, width: 32, height: 18)),
            RecognizedLine(text: "KEY", box: CGRect(x: 10, y: 10, width: 42, height: 20)),
            RecognizedLine(text: "git", box: CGRect(x: 10, y: 74, width: 28, height: 18)),
            RecognizedLine(text: "VALUE", box: CGRect(x: 140, y: 12, width: 58, height: 19)),
            RecognizedLine(text: "STATUS", box: CGRect(x: 260, y: 11, width: 64, height: 19)),
            RecognizedLine(text: "status", box: CGRect(x: 46, y: 75, width: 56, height: 18)),
            RecognizedLine(text: "api_url", box: CGRect(x: 10, y: 40, width: 70, height: 19)),
            RecognizedLine(text: "https://ex.dev", box: CGRect(x: 140, y: 41, width: 96, height: 18)),
            RecognizedLine(text: "clean", box: CGRect(x: 260, y: 74, width: 48, height: 18)),
        ]
        let rows = TextScan.groupRows(observations)
        #expect(rows.count == 3)
        #expect(rows.map { $0.map(\.text) } == [
            ["KEY", "VALUE", "STATUS"],
            ["api_url", "https://ex.dev", "ok"],
            ["git", "status", "clean"],
        ])
        #expect(TextScan.formatRows(rows) == "KEY\tVALUE\tSTATUS\napi_url\thttps://ex.dev\tok\ngit status\tclean")

        let ctx = try #require(Artwork.bitmap(420, 120, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 420, height: 120))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("--strict-mode" as NSString).draw(at: CGPoint(x: 24, y: 46), withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 28, weight: .semibold),
            .foregroundColor: NSColor.black,
        ])
        NSGraphicsContext.restoreGraphicsState()
        let text = try await TextScan.content(try #require(ctx.makeImage()), qr: false, codeMode: true)
        #expect(text.contains("strict"))
    }

    @Test("Redact modes (pixelate, blur, solid) preserve Display P3 and expected output")
    func redactModesPreserveDisplayP3() throws {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let base = try Self.makeP3RedBlueImage(width: 120, height: 120)

        var solidInk = Ink(.mosaic)
        solidInk.redact = .solid
        #expect(solidInk.fill && solidInk.redact == .solid)
        let decodedLegacy = try JSONDecoder().decode(Ink.self, from: JSONEncoder().encode({
            var legacy = Ink(.mosaic)
            legacy.redactStyle = nil
            legacy.fill = true
            return legacy
        }()))
        #expect(decodedLegacy.redact == .solid)

        var solidArt = Artwork(base)
        solidArt.edits.marks = [Mark(tool: .mosaic, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 100, y: 100), ink: solidInk)]
        let solidOut = try solidArt.render()
        #expect(solidOut.colorSpace?.name == CGColorSpace.displayP3)
        let solidPx = try Self.samplePixel(solidOut, x: 60, y: 60)
        #expect(abs(solidPx.0 - 0x25) <= 12 && abs(solidPx.1 - 0x28) <= 12 && abs(solidPx.2 - 0x30) <= 12)

        var blurInk = Ink(.mosaic)
        blurInk.redact = .blur
        blurInk.width = 16
        #expect(!blurInk.fill && blurInk.redact == .blur)
        #expect(try JSONDecoder().decode(Ink.self, from: JSONEncoder().encode(blurInk)).redact == .blur)

        var blurArt = Artwork(base)
        blurArt.edits.marks = [Mark(tool: .mosaic, a: CGPoint(x: 20, y: 20), b: CGPoint(x: 100, y: 100), ink: blurInk)]
        let blurOut = try blurArt.render()
        #expect(blurOut.colorSpace?.name == CGColorSpace.displayP3)
        let topPx = try Self.samplePixel(blurOut, x: 60, y: 25)
        let midPx = try Self.samplePixel(blurOut, x: 60, y: 60)
        let botPx = try Self.samplePixel(blurOut, x: 60, y: 95)
        #expect(topPx.0 > topPx.2 && botPx.2 > botPx.0 && midPx.0 > 60 && midPx.2 > 60)

        let checkerCtx = try #require(Artwork.bitmap(80, 80, colorSpace: p3))
        for y in stride(from: 0, to: 80, by: 4) {
            for x in stride(from: 0, to: 80, by: 4) {
                let even = ((x / 4) + (y / 4)).isMultiple(of: 2)
                checkerCtx.setFillColor(try #require(CGColor(colorSpace: p3, components: even ? [1, 0, 0, 1] : [0, 1, 0, 1])))
                checkerCtx.fill(CGRect(x: x, y: y, width: 4, height: 4))
            }
        }
        var pixelInk = Ink(.mosaic)
        pixelInk.redact = .pixelate
        pixelInk.width = 16
        var pixelArt = Artwork(try #require(checkerCtx.makeImage()))
        pixelArt.edits.marks = [Mark(tool: .mosaic, a: .zero, b: CGPoint(x: 80, y: 80), ink: pixelInk)]
        let pixelOut = try pixelArt.render()
        #expect(pixelOut.colorSpace?.name == CGColorSpace.displayP3)
        #expect(try Self.samplePixel(pixelOut, x: 2, y: 2) == Self.samplePixel(pixelOut, x: 10, y: 10))
    }

    @Test("modashot:// URL routing, Info.plist registration, and strict path validation")
    func urlSchemeAndValidation() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let plistData = try Data(contentsOf: root.appendingPathComponent("Resources/Info.plist"))
        let plist = try #require(PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        let urlTypes = try #require(plist["CFBundleURLTypes"] as? [[String: Any]])
        #expect(urlTypes.contains { ($0["CFBundleURLSchemes"] as? [String])?.contains("modashot") == true })

        #expect(try URLRouter.parse(try #require(URL(string: "modashot://capture"))) == .capture(.screenshot))
        #expect(try URLRouter.parse(try #require(URL(string: "modashot://area"))) == .capture(.screenshot))
        #expect(try URLRouter.parse(try #require(URL(string: "modashot://scroll"))) == .capture(.scroll))
        #expect(try URLRouter.parse(try #require(URL(string: "modashot://ocr"))) == .capture(.captureText))

        let dir = try Self.makeTempDir("url")
        defer { try? FileManager.default.removeItem(at: dir) }
        let validPNG = dir.appendingPathComponent("valid shot.png")
        try Artwork.write(try Self.makeP3RedBlueImage(width: 16, height: 16), to: validPNG)
        let validLink = dir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: validLink, withDestinationURL: validPNG)
        let textFile = dir.appendingPathComponent("note.txt")
        try Data("not an image".utf8).write(to: textFile)
        let fakePNG = dir.appendingPathComponent("fake.png")
        try Data("not an image".utf8).write(to: fakePNG)
        let dirLink = dir.appendingPathComponent("dir-link")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: dir)

        var comps = URLComponents(string: "modashot://annotate")!
        comps.queryItems = [URLQueryItem(name: "path", value: validLink.path)]
        let route = try URLRouter.parse(try #require(comps.url))
        let canonical = validPNG.resolvingSymlinksInPath().standardizedFileURL
        #expect(route == .annotate(canonical))

        func expectError(_ raw: String, _ expected: DeepLinkError) throws {
            let url = try #require(URL(string: raw))
            #expect(throws: expected) { _ = try URLRouter.parse(url) }
        }
        try expectError("https://example.com/capture", .unsupportedScheme)
        try expectError("modashot://unknown", .unknownRoute("unknown"))
        try expectError("modashot://annotate", .missingPath)
        try expectError("modashot://annotate?path=https://example.com/a.png", .remoteURLRejected)
        try expectError("modashot://annotate?path=file://evil.com/a.png", .remoteURLRejected)
        try expectError("modashot://annotate?path=smb://host/a.png", .remoteURLRejected)
        try expectError("modashot://annotate?path=data:image/png;base64,AAAA", .remoteURLRejected)
        try expectError("modashot://annotate?path=/tmp/../etc/passwd", .traversalRejected)
        try expectError("modashot://annotate?path=/tmp/%2e%2e/etc/passwd", .traversalRejected)

        for (badPath, expected) in [
            (dir.appendingPathComponent("missing.png").path, DeepLinkError.notFound),
            (dir.path, DeepLinkError.notRegularFile),
            (dirLink.path, DeepLinkError.notRegularFile),
            (textFile.path, DeepLinkError.unreadableImage),
            (fakePNG.path, DeepLinkError.unreadableImage),
        ] {
            var bad = URLComponents(string: "modashot://annotate")!
            bad.queryItems = [URLQueryItem(name: "path", value: badPath)]
            #expect(throws: expected) { _ = try URLRouter.parse(try #require(bad.url)) }
        }
    }

    @Test("AppIntents awaitIntentOutput returns file path, OCR text, and handles cancellation")
    @MainActor func appIntentsOutputContracts() async throws {
        let suite = "com.modashot.slice1.intents.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(Set(CaptureTask.allCases.map(\.shortcut)).count == CaptureTask.allCases.count)

        let studio = Studio(defaults: defaults)
        if let screen = NSScreen.main {
            let board = NSPasteboard.withUniqueName()
            defer {
                studio.closePreviews()
                board.releaseGlobally()
            }
            studio.settings.duration = 0
            let image = try Self.makeP3RedBlueImage(width: 32, height: 32)
            let path = try await studio.awaitIntentOutput {
                Task { @MainActor in
                    try? await studio.completeScreenshot(
                        image,
                        shot: ShotOptions(action: .preview, includeCursor: false, hideDesktopIcons: false),
                        screen: screen,
                        scale: 1, pasteboard: board
                    )
                }
            }
            #expect(FileManager.default.fileExists(atPath: path))
            #expect(try Artwork.load(URL(fileURLWithPath: path)).width == 32)
            let preview = try #require(studio.preview)
            #expect(preview.pasteboard.name == board.name)
        }

        let ocrText = try await studio.awaitIntentOutput(codeMode: true) {
            Task { @MainActor in studio.resolvePendingIntent(.success("fn main() {}")) }
        }
        #expect(ocrText == "fn main() {}")

        let cancelledTask = Task { @MainActor in
            try await studio.awaitIntentOutput {}
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelledTask.value }
    }

    private static func makeOversizedHeaderPNG(width: UInt32, height: UInt32) -> Data {
        func chunk(_ type: String, _ payload: Data) -> Data {
            var data = Data()
            var length = UInt32(payload.count).bigEndian
            data.append(Data(bytes: &length, count: 4))
            let typeData = Data(type.utf8)
            var crcInput = typeData
            crcInput.append(payload)
            data.append(crcInput)
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in crcInput {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1) }
            }
            var finalCRC = (crc ^ 0xFFFF_FFFF).bigEndian
            data.append(Data(bytes: &finalCRC, count: 4))
            return data
        }
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data()
        var w = width.bigEndian, h = height.bigEndian
        ihdr.append(Data(bytes: &w, count: 4))
        ihdr.append(Data(bytes: &h, count: 4))
        ihdr.append(contentsOf: [8, 2, 0, 0, 0])
        png.append(chunk("IHDR", ihdr))
        png.append(chunk("IEND", Data()))
        return png
    }

    @Test("透明源的每个遮挡像素都不透明，重叠、边缘和禁用区域按原图坐标处理")
    func opaquePrivacyMasks() throws {
        let context = try #require(Artwork.bitmap(120, 80))
        context.clear(CGRect(x: 0, y: 0, width: 120, height: 80))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        for x in [3, 34, 36, 39, 40, 46, 51, 56, 59, 63, 69, 74, 75, 76, 81, 82, 87] {
            context.fill(CGRect(x: x, y: 10, width: 1, height: 60))
        }
        context.fill(CGRect(x: 14, y: 46, width: 19, height: 24))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 14, y: 10, width: 19, height: 24))
        let image = try #require(context.makeImage())
        let masks = [
            PrivacyMask(box: CGRect(x: 10.5, y: 8.5, width: 65, height: 62)),
            PrivacyMask(box: CGRect(x: 46, y: 25, width: 80, height: 55)),
            PrivacyMask(box: CGRect(x: 0, y: 0, width: 8, height: 80), enabled: false),
        ]
        let original = NSBitmapImageRep(cgImage: image)
        let solid = try PrivacyMask.flattened(image, masks: masks)
        for style in RedactStyle.allCases {
            let result = try PrivacyMask.flattened(image, masks: masks, style: style)
            let rep = NSBitmapImageRep(cgImage: result)
            var mismatches = 0
            for y in 0..<80 {
                for x in 0..<120 {
                    let covered = masks.contains { $0.enabled && $0.box.integral.contains(CGPoint(x: x, y: y)) }
                    let pixel = rep.colorAt(x: x, y: y)
                    if covered ? pixel?.alphaComponent != 1 : pixel != original.colorAt(x: x, y: y) {
                        mismatches += 1
                    }
                }
            }
            #expect(mismatches == 0)
            if style != .solid {
                let top = try #require(rep.colorAt(x: 22, y: 20)?.usingColorSpace(.sRGB))
                let bottom = try #require(rep.colorAt(x: 22, y: 60)?.usingColorSpace(.sRGB))
                #expect(top.redComponent > 0.65 && bottom.blueComponent > 0.65)
            }
        }
        let fallback = try PrivacyMask.flattened(image, masks: masks, style: .pixelate, strength: 0)
        #expect(Smoke.samePixels(fallback, solid))
    }

    @Test("隐私核对只交付确认的脱敏图，取消和失败不产生自动输出")
    @MainActor func privacyDelivery() async throws {
        _ = NSApplication.shared
        let suite = "modaShot.private.delivery.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let studio = Studio(defaults: defaults)
        let board = NSPasteboard.withUniqueName()
        let directory = studio.sessionURL
        let manager = FileManager.default
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: directory)
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let screen = try #require(NSScreen.main)
        let image = try Self.makeP3RedBlueImage()
        let bounds = CGRect(x: 10, y: 10, width: 80, height: 80)
        let safe = try PrivacyMask.flattened(image, masks: [PrivacyMask(box: bounds)])
        let expected = try await ImageActions.encodePNG(Artwork(safe), scale: 2).value
        studio.settings.output.copyAtOne = true
        studio.settings.output.saveAtOne = false
        studio.settings.format = .png
        studio.settings.folder = directory
        studio.settings.action = ScreenshotAction(destination: .preview, copies: true, saves: true)
        var writes: [Data?] = []
        try await ClipboardRequest.$didWrite.withValue({ target in
            guard target.name == board.name else {
                Issue.record("交付目标错误")
                return
            }
            writes.append(target.data(forType: .png))
        }) {
            @MainActor func openReview(isPrivate: Bool = true) async throws -> PrivacyReview {
                var shot = ShotOptions(action: studio.settings.action, includeCursor: false, hideDesktopIcons: true)
                shot.isPrivate = isPrivate
                shot.command = isPrivate ? .text : .privacy
                var presented: PrivacyReview?
                try await studio.completeScreenshot(image, shot: shot, screen: screen, scale: 2,
                    pasteboard: board, presentReview: { presented = $0 })
                let review = try #require(presented)
                review.confirm(save: false)
                #expect(review.exportTask == nil)
                review.scanning = false
                review.addMask(bounds)
                return review
            }

            let initial = board.changeCount
            let cancelled = try await openReview(isPrivate: false)
            let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.delegate = studio
            studio.privacyWindow = window
            studio.privacy = cancelled
            window.close()
            #expect(studio.privacyWindow == nil && studio.privacy == nil)
            cancelled.confirm(save: false)
            #expect(cancelled.exportTask == nil)
            let interrupted = try await openReview()
            interrupted.confirm(save: false)
            let pending = try #require(interrupted.exportTask)
            interrupted.cancel()
            await pending.value
            let review = try await openReview()
            #expect(writes.isEmpty && board.changeCount == initial)
            #expect(studio.history.isEmpty && studio.preview == nil && studio.recall.frame == nil)
            #expect(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)

            let displaced = try await openReview()
            var cancellations = 0
            displaced.onComplete = { if case .failure(is CancellationError) = $0 { cancellations += 1 } }
            displaced.confirm(save: false)
            board.clearContents()
            board.setString("更新的复制", forType: .string)
            await displaced.exportTask?.value
            #expect(writes.isEmpty && board.string(forType: .string) == "更新的复制")
            #expect(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
            displaced.cancel()
            displaced.cancel()
            #expect(cancellations == 1)

            review.addMask(CGRect(x: -40, y: -40, width: 10, height: 10))
            var outputs: [String] = []
            review.onComplete = { if let path = try? $0.get() { outputs.append(path) } }
            review.confirm(save: false)
            await review.exportTask?.value
            #expect(!review.message.isEmpty && !review.exporting && writes.isEmpty && outputs.isEmpty)
            #expect(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
            review.undo()
            review.onComplete = nil
            review.confirm(save: false)
            review.confirm(save: false)
            await review.exportTask?.value
            review.confirm(save: false)
            #expect(writes == [expected] && board.data(forType: .png) == expected)
            #expect(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
            let rep = try #require(NSBitmapImageRep(data: expected))
            #expect(rep.pixelsWide == 60 && rep.pixelsHigh == 60)
            let masked = try #require(rep.colorAt(x: 20, y: 20)?.usingColorSpace(.sRGB))
            #expect(masked.redComponent < 0.3 && masked.blueComponent < 0.3)
            #expect(try #require(rep.colorAt(x: 56, y: 8)?.usingColorSpace(.sRGB)).redComponent > 0.9)

            let saving = try await openReview()
            saving.chooseDestination = { _, _ in nil }
            saving.confirm(save: true)
            #expect(!saving.exporting && saving.exportTask == nil)
            let saved = directory.appendingPathComponent("safe.png")
            saving.chooseDestination = { _, _ in ExportDestination(url: saved, byteLimit: nil) }
            saving.confirm(save: true)
            await saving.exportTask?.value
            #expect(Smoke.samePixels(try Artwork.load(saved), safe))
            #expect(writes == [expected])

            let output = try await studio.awaitIntentOutput(timeout: .seconds(5)) {
                Task { @MainActor in
                    do {
                        let intent = try await openReview()
                        intent.confirm(save: false)
                    } catch { studio.resolvePendingIntent(.failure(error)) }
                }
            }
            #expect(try Data(contentsOf: URL(fileURLWithPath: output)) == expected)
            #expect(writes == [expected, expected])

            // 负例：最终板内容同样是脱敏图，但逐次记录能捕捉曾经写入的原图。
            writes.removeAll()
            try await ImageActions.copy(Artwork(image), to: board)
            try await ImageActions.copy(Artwork(safe), to: board, scale: 2)
            #expect(board.data(forType: .png) == expected)
            #expect(writes.count == 2 && writes != [expected])
            let unmasked = try await ImageActions.encodePNG(Artwork(image)).value
            #expect(writes.first == unmasked)
        }
    }

    @Test("Blind review P0/P1/P2 regressions")
    @MainActor func blindReviewRegressions() async throws {
        let suite = "com.modashot.slice1.review.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = try Self.makeTempDir("review")
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
            board.releaseGlobally()
        }

        // P0: pre-cancelled task, timeout recovery, suspended dismiss, recording lock, completeRecording
        let studio = Studio(defaults: defaults)
        var preCancelledStarted = false
        let preCancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await studio.awaitIntentOutput { preCancelledStarted = true }
        }
        await #expect(throws: CancellationError.self) { _ = try await preCancelled.value }
        #expect(!preCancelledStarted)

        await #expect(throws: CancellationError.self) {
            _ = try await studio.awaitIntentOutput(timeout: .milliseconds(60)) {}
        }
        #expect(try await studio.awaitIntentOutput {
            Task { @MainActor in studio.resolvePendingIntent(.success("recovered")) }
        } == "recovered")

        let content = try await SCShareableContent.currentProcess
        let lockedSession = SelectionSession(
            mode: .shot, scope: .area, content: content, settings: studio.settings, allowsRecording: false
        ) { _, _ in }
        lockedSession.selectCaptureMode(.video)
        #expect(lockedSession.mode == .shot)
        lockedSession.selectCaptureMode(.gif)
        #expect(lockedSession.mode == .shot)

        await #expect(throws: CancellationError.self) {
            _ = try await studio.awaitIntentOutput {
                lockedSession.abandon()
                studio.handleSelectionDismissed(picker: lockedSession, screen: nil)
            }
        }
        let recPath = try await studio.awaitIntentOutput {
            let folder = dir.appendingPathComponent("rec", isDirectory: true)
            let clipFile = folder.appendingPathComponent("000000.mp4")
            Task { @MainActor in
                studio.completeRecording(
                    folder: folder,
                    clip: Clip(files: [clipFile], mode: .video, fps: 30, name: "test"),
                    error: nil, cancelled: false, screen: nil)
            }
        }
        #expect(recPath.hasSuffix("000000.mp4"))

        // P1-2 & P2-9(4): byte/local/pixel caps + report..v2.png safety + double-encoded traversal
        let hugeFile = dir.appendingPathComponent("huge.png")
        FileManager.default.createFile(atPath: hugeFile.path, contents: nil)
        let fh = try FileHandle(forWritingTo: hugeFile)
        try fh.truncate(atOffset: UInt64(URLRouter.maxImageFileBytes + 1))
        try fh.close()
        #expect(throws: DeepLinkError.unreadableImage) { _ = try URLRouter.validateLocalImagePath(hugeFile.path) }

        let wideFile = dir.appendingPathComponent("wide.png")
        try Self.makeOversizedHeaderPNG(width: 20_000, height: 1).write(to: wideFile)
        #expect(throws: DeepLinkError.unreadableImage) { _ = try URLRouter.validateLocalImagePath(wideFile.path) }

        let dottedName = dir.appendingPathComponent("report..v2.png")
        try Artwork.write(try Self.makeP3RedBlueImage(width: 16, height: 16), to: dottedName)
        #expect(throws: DeepLinkError.remoteURLRejected) {
            _ = try URLRouter.validateLocalImagePath(dottedName.path, checkLocalVolume: { _ in false })
        }
        var dottedURL = URLComponents(string: "modashot://annotate")!
        dottedURL.queryItems = [URLQueryItem(name: "path", value: dottedName.path)]
        #expect(try URLRouter.parse(try #require(dottedURL.url)) == .annotate(dottedName.resolvingSymlinksInPath().standardizedFileURL))
        let encodedDots = try #require(URL(string: "modashot://annotate?path=\(dir.path)/report%2e%2ev2.png"))
        #expect(try URLRouter.parse(encodedDots) == .annotate(dottedName.resolvingSymlinksInPath().standardizedFileURL))
        let doubleEncoded = try #require(URL(string: "modashot://annotate?path=/tmp/%252e%252e/etc/passwd"))
        #expect(throws: DeepLinkError.traversalRejected) { _ = try URLRouter.parse(doubleEncoded) }

        // P1-3 & P2-9(3): strict transitive comparator & prevMaxX tracking
        let abc = TextScan.groupRows([
            RecognizedLine(text: "A", box: CGRect(x: 100, y: 0, width: 20, height: 20)),
            RecognizedLine(text: "B", box: CGRect(x: 50, y: 0.4, width: 20, height: 20)),
            RecognizedLine(text: "C", box: CGRect(x: 10, y: 0.8, width: 20, height: 20)),
        ])
        #expect(abc.count == 1 && abc[0].map(\.text) == ["C", "B", "A"])
        let overlapping = [
            RecognizedLine(text: "wide", box: CGRect(x: 0, y: 0, width: 200, height: 16)),
            RecognizedLine(text: "in", box: CGRect(x: 40, y: 0, width: 20, height: 16)),
            RecognizedLine(text: "end", box: CGRect(x: 204, y: 0, width: 30, height: 16)),
        ]
        #expect(TextScan.formatRows([overlapping]) == "wide in end")

        // P1-4, P1-5, P2-9(1): PreviewPanel window-level ⌥⌘C, scale match, single write, PinnedImage save
        let screen = try #require(NSScreen.main)
        let img = try Self.makeP3RedBlueImage(width: 64, height: 64)
        let scale1x = dir.appendingPathComponent("scaled-1x.png")
        try Artwork.write(try Self.makeP3RedBlueImage(width: 32, height: 32), to: scale1x)
        let scaledEntry = PhotoEntry(name: "Scaled Shot", source: img, url: dir.appendingPathComponent("s.png"), capture: true)
        scaledEntry.scale = 2
        scaledEntry.savedFile = (scale1x, 2)
        studio.settings.dismissAfterAction = false
        studio.settings.output.copyAtOne = false
        let fullCard = PreviewCard(Recent(media: .image(scaledEntry)), image: img, settings: studio.settings)
        #expect(fullCard.persistedFile == nil)
        studio.settings.output.copyAtOne = true
        let oneXCard = PreviewCard(Recent(media: .image(scaledEntry)), image: img, settings: studio.settings)
        #expect(oneXCard.persistedFile == scale1x)
        studio.settings.output.copyAtOne = false
        let editorModel = EditorModel(Artwork(img), name: "Scale Ed", settings: studio.settings) { _ in }
        let toolbarWin = MainWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        toolbarWin.isReleasedWhenClosed = false
        defer { toolbarWin.close() }
        toolbarWin.editor = editorModel
        toolbarWin.configureToolbar()
        let toolbar = try #require(toolbarWin.toolbar)
        let scanItem = try #require(toolbar.items.first { $0.itemIdentifier == .scanText })
        let moreItem = try #require(toolbar.items.first { $0.itemIdentifier == .photoTools } as? NSMenuToolbarItem)
        #expect(!(scanItem is NSMenuToolbarItem) && scanItem.action != nil && scanItem.label == tr("识别文字"))
        #expect(moreItem.action == nil && moreItem.menu.items.contains { $0.title == tr("OCR 代码模式") })
        editorModel.seedPersistedFile(scaledEntry.savedFile, edits: editorModel.edits)
        #expect(editorModel.existingPersistedFile(for: editorModel.edits, scale: 1) == nil)
        #expect(editorModel.existingPersistedFile(for: editorModel.edits, scale: 2) == scale1x)

        fullCard.pasteboard = board
        fullCard.transferDirectory = dir
        fullCard.show(screen)
        defer { fullCard.close() }
        let panel = try #require(fullCard.panel)
        #expect(panel.canBecomeKey && panel.styleMask.contains(.nonactivatingPanel))
        let optCmdCCedilla = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .option],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "ç",
            charactersIgnoringModifiers: "ç", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        #expect(panel.performKeyEquivalent(with: optCmdCCedilla))
        for _ in 0..<80 where fullCard.working { try await Task.sleep(for: .milliseconds(25)) }
        let panelPath = try #require(board.string(forType: .string))
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: panelPath).deletingLastPathComponent()) }
        #expect(panelPath != scale1x.path && fullCard.notice == .copiedPath)

        let singleSuite = "com.modashot.slice1.singlewrite.\(UUID().uuidString)"
        let singleDefaults = try #require(UserDefaults(suiteName: singleSuite))
        defer { singleDefaults.removePersistentDomain(forName: singleSuite) }
        let singleStudio = Studio(defaults: singleDefaults)
        defer { try? FileManager.default.removeItem(at: singleStudio.sessionURL) }
        singleStudio.settings.action = .copyPath
        let beforeWrite = board.changeCount
        let singlePath = try await singleStudio.awaitIntentOutput {
            Task { @MainActor in
                try? await singleStudio.completeScreenshot(
                    img, shot: ShotOptions(action: .copyPath, includeCursor: false, hideDesktopIcons: false),
                    screen: screen, scale: 1, pasteboard: board)
            }
        }
        let createdDirs = try FileManager.default.contentsOfDirectory(
            at: singleStudio.sessionURL, includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        #expect(createdDirs.count == 1)
        #expect(FileManager.default.fileExists(atPath: singlePath))
        #expect(board.changeCount != beforeWrite)
        #expect(board.string(forType: .string) == singlePath)

        let pin = PinnedImage(image: img)
        pin.pasteboard = board
        let pinSaved = dir.appendingPathComponent("pin-saved.png")
        pin.chooseDestination = { _, _ in ExportDestination(url: pinSaved, byteLimit: nil) }
        pin.saveImage()
        for _ in 0..<80 where pin.working { try await Task.sleep(for: .milliseconds(25)) }
        pin.copyFilePath(pasteboard: board, directory: dir)
        for _ in 0..<80 where pin.working { try await Task.sleep(for: .milliseconds(25)) }
        #expect(board.string(forType: .string) == pinSaved.path)

        // P1-6: PrivacyReview preserves retry callback across transient transferFile failure
        let blockerFile = dir.appendingPathComponent("not-a-dir")
        try Data("block".utf8).write(to: blockerFile)
        let review = PrivacyReview(image: img, scale: 1, settings: studio.settings, pasteboard: board)
        review.scanning = false
        var privacyResult: String?
        review.onComplete = { if case .success(let value) = $0 { privacyResult = value } }
        review.transferDirectory = blockerFile
        let beforeFailure = board.changeCount
        review.confirm(save: false)
        await review.exportTask?.value
        #expect(board.changeCount == beforeFailure)
        #expect(privacyResult == nil && review.onComplete != nil)
        let goodPrivacyDir = dir.appendingPathComponent("privacy-ok", isDirectory: true)
        try FileManager.default.createDirectory(at: goodPrivacyDir, withIntermediateDirectories: true)
        review.transferDirectory = goodPrivacyDir
        review.confirm(save: false)
        await review.exportTask?.value
        #expect(board.changeCount != beforeFailure)
        #expect(privacyResult != nil && FileManager.default.fileExists(atPath: privacyResult!))
        let deliveredCount = board.changeCount
        review.confirm(save: false)
        #expect(review.exportTask == nil && board.changeCount == deliveredCount)

        // P2-7: SelectionView handles kVK_ANSI_C even when Option produces "ç"
        var confirmedActions: [ScreenshotAction] = []
        let inlineSession = SelectionSession(
            mode: .shot, scope: .area, content: content, settings: studio.settings
        ) { picker, outcome in
            if case .capture = outcome { confirmedActions.append(picker.shot.action) }
        }
        let inlineDisplay = try #require(content.displays.first { $0.displayID == screen.displayID })
        let inlineView = SelectionView(session: inlineSession, display: inlineDisplay, screen: screen)
        inlineSession.activate(inlineView)
        inlineView.selection = CGRect(x: 20, y: 20, width: 100, height: 80)
        inlineSession.updateArea(CGRect(x: 20, y: 20, width: 100, height: 80))
        #expect(inlineView.handleCommand(optCmdCCedilla))
        #expect(confirmedActions == [.copyPath])

        do {
            let hoverWin = NSWindow(
                contentRect: CGRect(x: 100, y: 100, width: 120, height: 80),
                styleMask: [.titled], backing: .buffered, defer: false, screen: screen)
            hoverWin.isReleasedWhenClosed = false
            hoverWin.animationBehavior = .none
            hoverWin.ignoresMouseEvents = true
            hoverWin.orderFrontRegardless()
            defer { hoverWin.close() }
            let snapshot = try await WindowFixtureSnapshot([hoverWin])
            let scWin = try #require(snapshot.content.windows.first { $0.windowID == hoverWin.windowNumber })
            let display = try #require(snapshot.content.displays.first { $0.displayID == screen.displayID })
            confirmedActions.removeAll()
            let winSession = SelectionSession(
                mode: .shot, scope: .window, content: snapshot.content, settings: studio.settings, windowOrder: snapshot.order
            ) { picker, outcome in
                if case .capture = outcome { confirmedActions.append(picker.shot.action) }
            }
            defer { winSession.abandon() }
            let winView = SelectionView(session: winSession, display: display, screen: screen)
            winSession.activate(winView)
            winView.hovered = scWin
            #expect(winView.handleCommand(optCmdCCedilla))
            #expect(confirmedActions == [.copyPath])
        }

        // P2-8: multi-area intentPaths renders annotations while keeping raw file unredacted
        let frame = FrozenFrame(image: img, size: CGSize(width: 64, height: 64))
        var solidInk = Ink(.mosaic)
        solidInk.redact = .solid
        let edits = Edits(crop: CGRect(x: 0, y: 0, width: 64, height: 64), marks: [
            Mark(tool: .mosaic, a: .zero, b: CGPoint(x: 64, y: 64), ink: solidInk),
        ])
        let regions = [
            FrozenRegion(frame: frame, display: 1, box: CGRect(x: 0, y: 0, width: 64, height: 64), scale: 1, edits: edits, application: nil),
            FrozenRegion(frame: frame, display: 1, box: CGRect(x: 0, y: 0, width: 64, height: 64), scale: 1, edits: nil, application: nil),
        ]
        let items = try await FrozenRegion.prepare(regions, name: "Multi", in: dir)
        let intentPaths = try await FrozenRegion.intentPaths(for: items, regions: regions, in: dir)
        let rawAnnotated = dir.appendingPathComponent(items[0].id.uuidString + ".png")
        #expect(intentPaths[0] != rawAnnotated.path)
        #expect(intentPaths[1] == dir.appendingPathComponent(items[1].id.uuidString + ".png").path)
        let renderedPx = try Self.samplePixel(try Artwork.load(URL(fileURLWithPath: intentPaths[0])), x: 32, y: 32)
        let rawPx = try Self.samplePixel(try Artwork.load(rawAnnotated), x: 32, y: 32)
        #expect(abs(renderedPx.0 - 0x25) <= 12 && abs(renderedPx.1 - 0x28) <= 12 && abs(renderedPx.2 - 0x30) <= 12,
                "Unexpected renderedPx=\(renderedPx)")
        #expect(rawPx.2 > 200 || rawPx.0 > 200, "Unexpected rawPx=\(rawPx)")
    }

    @Test("EN and ZH catalogs contain all Slice 1 keys without duplicates")
    func slice1LocalizationParity() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let required = [
            "图片", "图片文件", "文件路径", "复制格式", "复制路径",
            "仅复制文件路径", "复制路径并显示浮窗", "已复制文件路径", "复制文件路径　⌥⌘C",
            "高斯模糊", "纯色遮挡", "遮挡方式", "模糊强度",
            "代码模式", "OCR 代码模式", "识别并复制文字（代码模式）", "已复制 %ld 行（代码模式）",
            "Capture Text with modaShot", "Code Mode",
            "不支持的链接协议。", "未知的链接操作。", "缺少文件路径。", "文件路径无效。",
            "拒绝不安全的路径遍历。", "仅支持本机图片文件。", "找不到指定的图片文件。",
            "指定路径不是有效的图片文件。", "无法读取该图片文件。",
        ]
        for rel in [
            "Resources/en.lproj/Localizable.strings",
            "Resources/zh-Hans.lproj/Localizable.strings",
            "Resources/ja.lproj/Localizable.strings",
            "Resources/hu.lproj/Localizable.strings",
        ] {
            let url = root.appendingPathComponent(rel)
            let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
            for key in required {
                let value = try #require(table[key], "Missing \(key) in \(rel)")
                #expect(!value.isEmpty)
            }
            let raw = try String(contentsOf: url, encoding: .utf8)
            var seen = Set<String>()
            var dups: [String] = []
            for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("\""), let sep = trimmed.range(of: "\" = \"") else { continue }
                let k = String(trimmed[trimmed.index(after: trimmed.startIndex)..<sep.lowerBound])
                if !seen.insert(k).inserted { dups.append(k) }
            }
            #expect(dups.isEmpty, "Duplicate keys in \(rel): \(dups)")
        }
    }
}
