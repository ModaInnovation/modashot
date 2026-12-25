import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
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
        return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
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
        studio.presentScreenshot(
            Recent(media: .image(entry)), image: image, screen: previewScreen, action: .copyPath, pasteboard: board)
        for _ in 0..<80 where board.string(forType: .string) == previewPath1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        let delivered = try #require(board.string(forType: .string))
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: delivered).deletingLastPathComponent()) }
        #expect(FileManager.default.fileExists(atPath: delivered))
    }

    @Test("OCR groups observations into rows/columns and toggles language correction in Code Mode")
    @MainActor func ocrSpatialGroupingAndCodeMode() throws {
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
        let text = try TextScan.content(try #require(ctx.makeImage()), qr: false, codeMode: true)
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
            let image = try Self.makeP3RedBlueImage(width: 32, height: 32)
            let path = try await studio.awaitIntentOutput(expectText: false) {
                Task { @MainActor in
                    try? await studio.completeScreenshot(
                        image,
                        shot: ShotOptions(action: .preview, includeCursor: false, hideDesktopIcons: false),
                        screen: screen,
                        scale: 1
                    )
                }
            }
            #expect(FileManager.default.fileExists(atPath: path))
            #expect(try Artwork.load(URL(fileURLWithPath: path)).width == 32)
            studio.closePreviews()
        }

        let ocrText = try await studio.awaitIntentOutput(expectText: true, codeMode: true) {
            Task { @MainActor in studio.resolvePendingIntent(.success("fn main() {}")) }
        }
        #expect(ocrText == "fn main() {}")

        let cancelledTask = Task { @MainActor in
            try await studio.awaitIntentOutput(expectText: false) {}
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) { _ = try await cancelledTask.value }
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
        for rel in ["Resources/en.lproj/Localizable.strings", "Resources/zh-Hans.lproj/Localizable.strings"] {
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
