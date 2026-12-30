import AppKit
import Foundation
import ModaAppCore
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import modaShot

@Suite("Wave 3 Batch 1")
struct Wave3Batch1Tests {
    @Test("CaptureBar primary button deduplicates across all screenshot actions")
    func captureBarDeduplication() {
        let clip = CaptureBarTrailing.resolve(for: .clipboard)
        #expect(clip.showSaveIcon)
        #expect(!clip.showCopyIcon)
        #expect(clip.showEditButton)
        #expect(clip.primaryKind == .copy)

        let file = CaptureBarTrailing.resolve(for: .file)
        #expect(!file.showSaveIcon)
        #expect(file.showCopyIcon)
        #expect(file.showEditButton)
        #expect(file.primaryKind == .save)

        let annotate = CaptureBarTrailing.resolve(for: .annotate)
        #expect(annotate.showSaveIcon)
        #expect(annotate.showCopyIcon)
        #expect(!annotate.showEditButton)
        #expect(annotate.primaryKind == .edit)

        let preview = CaptureBarTrailing.resolve(for: .preview)
        #expect(preview.showSaveIcon)
        #expect(preview.showCopyIcon)
        #expect(preview.showEditButton)
        #expect(preview.primaryKind == .done)

        let copyPreview = CaptureBarTrailing.resolve(for: .copyAndPreview)
        #expect(copyPreview.showSaveIcon)
        #expect(!copyPreview.showCopyIcon)
        #expect(copyPreview.showEditButton)
        #expect(copyPreview.primaryKind == .done)

        let customCopyAndSave = CaptureBarTrailing.resolve(for: ScreenshotAction(destination: .stay, copies: true, saves: true))
        #expect(!customCopyAndSave.showSaveIcon)
        #expect(!customCopyAndSave.showCopyIcon)
        #expect(customCopyAndSave.showEditButton)
        #expect(customCopyAndSave.primaryKind == .done)
    }

    @Test("Direct 1-step annotation keys avoid conflicts with reviewing commands")
    @MainActor func directAnnotationKeys() {
        #expect(SelectionView.directAnnotationTool(for: "a") == .arrow)
        #expect(SelectionView.directAnnotationTool(for: "r") == .rect)
        #expect(SelectionView.directAnnotationTool(for: "t") == .text)
        #expect(SelectionView.directAnnotationTool(for: "m") == .mosaic)
        #expect(SelectionView.directAnnotationTool(for: "o") == nil)
        #expect(SelectionView.directAnnotationTool(for: "p") == nil)
        #expect(SelectionView.directAnnotationTool(for: "l") == nil)
        #expect(SelectionView.directAnnotationTool(for: "b") == nil)
        #expect(SelectionView.directAnnotationTool(for: "q") == nil)
        #expect(SelectionView.directAnnotationTool(for: "d") == nil)
    }

    @Test("PinnedImage computes 1:1 in-situ frame without forced shrink or inflation")
    @MainActor func pinnedImageInitialFrame() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        // Small area selection stays exact 1:1 in-situ (NOT inflated to 210x70).
        let selectionRect = CGRect(x: 120, y: 340, width: 80, height: 30)
        let inSitu = PinnedImage.initialFrame(
            imageSize: CGSize(width: 160, height: 60),
            backingScale: 2,
            visibleFrame: visible,
            screenRect: selectionRect
        )
        #expect(inSitu == selectionRect)

        // Large selection exceeding 50% of screen stays 1:1 (NOT shrunk to 0.5x).
        let largeRect = CGRect(x: 40, y: 50, width: 1000, height: 700)
        let largeInSitu = PinnedImage.initialFrame(
            imageSize: CGSize(width: 2000, height: 1400),
            backingScale: 2,
            visibleFrame: visible,
            screenRect: largeRect
        )
        #expect(largeInSitu == largeRect)

        // No screenRect centers at 1:1 logical size.
        let centered = PinnedImage.initialFrame(
            imageSize: CGSize(width: 1200, height: 800),
            backingScale: 2,
            visibleFrame: visible,
            screenRect: nil
        )
        #expect(centered == CGRect(x: 420, y: 250, width: 600, height: 400))

        // Oversized image clamps proportionally to visibleFrame.
        let clamped = PinnedImage.initialFrame(
            imageSize: CGSize(width: 5760, height: 1800),
            backingScale: 2,
            visibleFrame: visible,
            screenRect: nil
        )
        #expect(clamped.width <= visible.width)
        #expect(clamped.height <= visible.height)
        #expect(abs(clamped.width - 1440) < 0.01)
        #expect(abs(clamped.height - 450) < 0.01)

        // Shadowed window capture: logical larger than screenRect centers on screenRect without shrinking.
        let windowRect = CGRect(x: 200, y: 150, width: 500, height: 400)
        let shadowed = PinnedImage.initialFrame(
            imageSize: CGSize(width: 1120, height: 920), // 560x460 logical @2x (+60pt shadow margin)
            backingScale: 2,
            visibleFrame: visible,
            screenRect: windowRect
        )
        #expect(shadowed.size == CGSize(width: 560, height: 460))
        #expect(shadowed.midX == windowRect.midX)
        #expect(shadowed.midY == windowRect.midY)
    }

    @Test("Legacy user config migrates hasCompletedOnboarding to true")
    @MainActor func legacyOnboardingMigration() throws {
        // 1. defaultsSchemaVersion > 0
        let suite1 = "com.modashot.wave3.legacy1.\(UUID().uuidString)"
        let d1 = try #require(UserDefaults(suiteName: suite1))
        defer { d1.removePersistentDomain(forName: suite1) }
        d1.set(1, forKey: ScreenshotSettings.defaultsSchemaVersionKey)
        #expect(ScreenshotSettings(defaults: d1).hasCompletedOnboarding == true)

        // 2. screenshotWorkflow present
        let suite2 = "com.modashot.wave3.legacy2.\(UUID().uuidString)"
        let d2 = try #require(UserDefaults(suiteName: suite2))
        defer { d2.removePersistentDomain(forName: suite2) }
        d2.set(try JSONEncoder().encode(ScreenshotAction.clipboard), forKey: "screenshotWorkflow")
        #expect(ScreenshotSettings(defaults: d2).hasCompletedOnboarding == true)

        // 3. globalShortcuts present
        let suite3 = "com.modashot.wave3.legacy3.\(UUID().uuidString)"
        let d3 = try #require(UserDefaults(suiteName: suite3))
        defer { d3.removePersistentDomain(forName: suite3) }
        d3.set(try JSONEncoder().encode(GlobalKeys.standard), forKey: GlobalKeys.storageKey)
        #expect(ScreenshotSettings(defaults: d3).hasCompletedOnboarding == true)

        // 4. Explicit false is preserved
        let suite4 = "com.modashot.wave3.legacy4.\(UUID().uuidString)"
        let d4 = try #require(UserDefaults(suiteName: suite4))
        defer { d4.removePersistentDomain(forName: suite4) }
        d4.set(2, forKey: ScreenshotSettings.defaultsSchemaVersionKey)
        d4.set(false, forKey: "hasCompletedOnboarding")
        #expect(ScreenshotSettings(defaults: d4).hasCompletedOnboarding == false)
    }

    @Test("Window shadow override skips and cancels cached windowFrame")
    @MainActor func windowShadowOverrideSkipsCache() {
        let cachedTask = Task<CGImage?, Never> {
            try? await Task.sleep(for: .seconds(10))
            return nil
        }
        let frame = FrozenWindow(id: 1, bounds: .zero, scale: 2, shadow: true, task: cachedTask)
        let overridden = SelectionSession.resolveWindowFrame(cached: frame, shadowOverridden: true)
        #expect(overridden == nil)
        #expect(cachedTask.isCancelled)

        let keptTask = Task<CGImage?, Never> { nil }
        let other = FrozenWindow(id: 2, bounds: .zero, scale: 2, shadow: false, task: keptTask)
        let kept = SelectionSession.resolveWindowFrame(cached: other, shadowOverridden: false)
        #expect(kept != nil)
        #expect(!keptTask.isCancelled)
    }

    @Test("English localization contains Application entry")
    func applicationEnglishLocalization() throws {
        let suite = "modaShot.wave3b1.localization.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = AppLocale(defaults: defaults)
        locale.preference = .english
        #expect(locale.string("应用") == "Application")
    }

    @Test("Studio tracks and clears pinned images")
    @MainActor func studioPinManagement() throws {
        guard let img = Artwork.bitmap(40, 40)?.makeImage() else {
            Issue.record("Failed to create test bitmap")
            return
        }
        let studio = Studio.shared
        studio.closePins()
        #expect(studio.pins.isEmpty)

        let p1 = PinnedImage(image: img)
        let p2 = PinnedImage(image: img)
        studio.registerPin(p1)
        studio.registerPin(p2)
        studio.registerPin(p1)
        #expect(studio.pins.count == 2)

        studio.unregisterPin(p1)
        #expect(studio.pins.count == 1)

        studio.closePreviews()
        #expect(studio.pins.isEmpty)
    }

    @Test("Updated Wave 3 defaults: windowShadow, Desktop folder, dismissAfterAction")
    @MainActor func updatedDefaults() throws {
        let suite = "com.modashot.wave3.defaults.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ScreenshotSettings(defaults: defaults)
        #expect(settings.windowShadow == true)
        #expect(settings.folder == URL.desktopDirectory)
        #expect(settings.dismissAfterAction == true)
        #expect(settings.hasCompletedOnboarding == false)
    }

    @Test("Editor Esc 3-stage close state machine")
    @MainActor func editorEscapeStateMachine() throws {
        guard let img = Artwork.bitmap(100, 100)?.makeImage() else {
            Issue.record("Failed to create test bitmap")
            return
        }
        let model = EditorModel(Artwork(img), name: "esc-test") { _ in }

        // Stage 1: active text edit / draft exits edit first.
        model.tool = .arrow
        #expect(model.resolveEscape(isEditingText: true, hasDraftOrDrag: false) == .exitedTextEdit)
        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: true) == .exitedTextEdit)

        // Stage 2: non-select tool / selected mark / crop resets to select.
        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: false) == .clearedSelectionOrTool)
        model.tool = .select
        model.cropping = CGRect(x: 10, y: 10, width: 20, height: 20)
        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: false) == .clearedSelectionOrTool)
        model.cropping = nil
        model.selection = 0
        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: false) == .clearedSelectionOrTool)

        // Stage 3: clean select state closes the editor window.
        model.selection = nil
        #expect(model.resolveEscape(isEditingText: false, hasDraftOrDrag: false) == .closeWindow)
    }

    @Test("Menu bar preserves Quick Launcher and exposes Markdown report under Help")
    @MainActor func menuBarEntries() throws {
        let menu = NSMenu()
        Studio.shared.menuNeedsUpdate(menu)
        #expect(menu.item(withTitle: tr("快速启动器")) != nil)
        let helpMenu = try #require(menu.item(withTitle: tr("帮助"))?.submenu)
        #expect(helpMenu.item(withTitle: tr("生成 Markdown 问题报告…")) != nil)
        #expect(helpMenu.item(withTitle: tr("新手引导…")) != nil)
    }

    @Test("No hardcoded light-mode locks remain in Sources/modaShot")
    func noHardcodedLightLocks() throws {
        let sourcesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/modaShot")
        let files = try FileManager.default.contentsOfDirectory(
            at: sourcesURL,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            #expect(!content.contains(".preferredColorScheme(.light)"), "Found .preferredColorScheme(.light) in \(file.lastPathComponent)")
            #expect(!content.contains("NSAppearance(named: .aqua)"), "Found NSAppearance(named: .aqua) in \(file.lastPathComponent)")
        }
    }

    @Test("CaptureBar shows direct tools in default order, supports custom order, keeps expand toggle on compact widths, and disambiguates symbols")
    @MainActor func captureBarDirectPenAndCompactExpand() {
        #expect(CaptureBar.directAnnotationTools(compact: false) == [.arrow, .rect, .mosaic, .text, .pen])
        #expect(CaptureBar.directAnnotationTools(compact: true) == [.arrow, .rect, .mosaic])
        let customOrder: [DrawingTool] = [.mosaic, .pen, .number, .arrow]
        #expect(CaptureBar.directAnnotationTools(compact: false, configured: customOrder) == customOrder)
        #expect(CaptureBar.directAnnotationTools(compact: true, configured: customOrder) == [.mosaic, .pen, .number])
        #expect(CaptureBar.directToolTooltip(for: .pen, annotating: false) == tr("画笔（标注中 P）"))
        #expect(CaptureBar.directToolTooltip(for: .pen, annotating: true) == tr("画笔") + "　P")
        #expect(CaptureBar.directToolTooltip(for: .arrow, annotating: false) == tr("箭头") + "　A")
        #expect(CaptureBar.annotateToggleGlyph(expanded: false) == .chevronUp)
        #expect(CaptureBar.annotateToggleGlyph(expanded: true) == .chevronDown)
        #expect(CaptureBar.directToolGlyph(for: .pen) == .pen)
        #expect(CaptureBar.directToolGlyph(for: .marker) == .marker)
        #expect(CaptureBar.directToolGlyph(for: .arrow) == .arrow)
        #expect(CaptureBar.directToolGlyph(for: .rect) == .rect)
        #expect(CaptureBar.directToolGlyph(for: .text) == .text)
        #expect(CaptureBar.directToolGlyph(for: .mosaic) == .mosaic)
        #expect(CaptureBar.directToolGlyph(for: .select) == nil)
    }

    @Test("Quick annotations show the chosen tool’s options until explicitly expanded or dismissed")
    @MainActor func quickAnnotationOptions() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.quickOptions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings) { _, _ in }
        defer { session.abandon() }
        let view = SelectionView(session: session, display: display, screen: screen)
        session.activate(view)
        view.selection = CGRect(x: 60, y: 60, width: 320, height: 180)
        session.updateArea(view.selection)
        let model = try #require(session.inlineEditor)
        #expect(session.annotationPanel == .hidden)
        for tool in ScreenshotSettings.customizableTools {
            session.toggleQuickTool(tool)
            #expect(session.annotationPanel == .quick)
            #expect(model.activeTool == tool)
            let compact = NSHostingView(rootView: CaptureBar(session: session, availableWidth: 616).fixedSize())
            #expect(compact.fittingSize.width <= 616, "Quick options overflow for \(tool)")
            session.toggleQuickTool(tool)
            #expect(session.annotationPanel == .hidden)
        }
        let resting = NSHostingView(rootView: CaptureBar(session: session, availableWidth: 1120).fixedSize()).fittingSize
        session.toggleQuickTool(.arrow)
        let quick = NSHostingView(rootView: CaptureBar(session: session, availableWidth: 1120).fixedSize()).fittingSize
        #expect(quick.width == resting.width && quick.height == CaptureBar.expandedHeight)
        var ink = model.ink
        for index in Ink.palette.indices {
            ink.color = Ink.palette[index]
            #expect(ink.paletteIndex == index)
        }
        ink.color = Ink.palette[5]
        ink.arrow = .twoWay
        model.updateInk(ink)
        model.put(Mark(tool: .arrow, a: .zero, b: CGPoint(x: 100, y: 40), ink: model.newInk))
        session.toggleAnnotationTools()
        #expect(session.annotationPanel == .allTools)
        #expect(model.selected?.ink.arrow == .twoWay && model.selected?.ink.paletteIndex == 5)
        for width: CGFloat in [616, 960] {
            let bar = NSHostingView(rootView: CaptureBar(session: session, availableWidth: width).fixedSize())
            #expect(bar.fittingSize.width <= width)
        }
        session.toggleQuickTool(.arrow)
        #expect(session.annotationPanel == .quick && model.selected?.ink.arrow == .twoWay)
        session.toggleQuickTool(.arrow)
        #expect(!session.annotating && model.tool == .select && model.edits.marks.count == 1)
    }

    @Test("All drawing tools default shadow off while rememberStyles persists explicit shadow on")
    @MainActor func shadowDefaultsOffAndPersistsWhenEnabled() throws {
        for tool in DrawingTool.allCases {
            #expect(Ink(tool).shadow == false, "Expected shadow off by default for \(tool)")
        }
        let suite = "modaShot.shadow.persist.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        var lineInk = Ink(.line)
        lineInk.shadow = true
        settings.store(lineInk, for: DrawingTool.line.key)
        let reloaded = ScreenshotSettings(defaults: defaults)
        #expect(reloaded.inks[DrawingTool.line.key]?.shadow == true)
    }

    @Test("Quick tools and editor hidden tools normalize, reorder, persist, and reset")
    @MainActor func toolCustomizationPersistenceAndNormalization() throws {
        let suite = "modaShot.tools.custom.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        #expect(settings.quickTools == ScreenshotSettings.defaultQuickTools)
        #expect(settings.editorHiddenTools.isEmpty)

        // Normalization removes select/crop, dedupes, caps at 6, and falls back when empty.
        let messy: [DrawingTool] = [.select, .mosaic, .mosaic, .crop, .arrow, .pen, .rect, .text, .line, .oval]
        #expect(ScreenshotSettings.normalizedQuickTools(messy) == [.mosaic, .arrow, .pen, .rect, .text, .line])
        #expect(ScreenshotSettings.normalizedQuickTools([]) == ScreenshotSettings.defaultQuickTools)
        #expect(ScreenshotSettings.normalizedQuickTools([.select, .crop]) == ScreenshotSettings.defaultQuickTools)

        // Toggle respects maxQuickTools = 6 and minimum 1.
        settings.toggleQuickTool(.line)
        #expect(settings.quickTools.count == 6)
        settings.toggleQuickTool(.oval)
        #expect(settings.quickTools.count == 6)
        settings.moveQuickTool(.mosaic, offset: -1)
        #expect(settings.quickTools[1] == .mosaic)

        // Editor hidden tools exclude select/crop and persist across reloads.
        settings.toggleEditorTool(.select)
        settings.toggleEditorTool(.crop)
        #expect(settings.editorHiddenTools.isEmpty)
        settings.toggleEditorTool(.measure)
        settings.toggleEditorTool(.magnify)
        #expect(!settings.visibleEditorTools.contains(.measure))
        #expect(!settings.visibleEditorTools.contains(.magnify))

        let reloaded = ScreenshotSettings(defaults: defaults)
        #expect(reloaded.quickTools == settings.quickTools)
        #expect(reloaded.editorHiddenTools == settings.editorHiddenTools)

        reloaded.resetQuickTools()
        reloaded.resetEditorTools()
        #expect(reloaded.quickTools == ScreenshotSettings.defaultQuickTools)
        #expect(reloaded.editorHiddenTools.isEmpty)
    }

    @Test("CaptureBar primary symbols and PreviewView Copy label collapse behave as specified")
    @MainActor func captureBarPrimarySymbolsAndPreviewCopyCollapse() {
        #expect(CaptureBarTrailing.PrimaryKind.copy.symbol == "square.on.square")
        #expect(CaptureBarTrailing.PrimaryKind.save.symbol == "square.and.arrow.down")
        #expect(CaptureBarTrailing.PrimaryKind.edit.symbol == "square.and.pencil")
        #expect(CaptureBarTrailing.PrimaryKind.done.symbol == "checkmark")
        #expect(CaptureBarTrailing.PrimaryKind.copy.glyph == .copy)
        #expect(CaptureBarTrailing.PrimaryKind.save.glyph == .save)
        #expect(CaptureBarTrailing.PrimaryKind.edit.glyph == .edit)
        #expect(CaptureBarTrailing.PrimaryKind.done.glyph == .check)
        #expect(PreviewView.showsCopyLabel(for: 264) == true)
        #expect(PreviewView.showsCopyLabel(for: 210) == true)
        #expect(PreviewView.showsCopyLabel(for: 209) == false)
        #expect(PreviewView.showsCopyLabel(for: 200) == false)
        #expect(PreviewView.showsCopyLabel(for: 120) == false)
    }

    @Test("ActionGlyph vector paths share the normalized 4...20 optical grid")
    func actionGlyphsShareNormalizedOpticalGrid() {
        let invalidRects: [CGRect] = [
            .zero,
            CGRect(x: 0, y: 0, width: -10, height: 24),
            CGRect(x: 0, y: 0, width: 24, height: 0),
            CGRect(x: CGFloat.nan, y: 0, width: 24, height: 24),
            CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 24),
        ]
        for glyph in ActionGlyph.allCases {
            for rect in invalidRects {
                #expect(glyph.path(in: rect).isEmpty, "Expected empty path for \(glyph) in \(rect)")
                #expect(glyph.fillPath(in: rect).isEmpty, "Expected empty fillPath for \(glyph) in \(rect)")
            }
        }

        let grid = CGRect(x: 0, y: 0, width: 24, height: 24)
        for glyph in [ActionGlyph.ocr, .liveText, .pin, .moreCircle, .recent, .save] {
            #expect(glyph.path(in: grid).boundingRect == CGRect(x: 4, y: 4, width: 16, height: 16))
        }
        for glyph in [ActionGlyph.copy, .save, .dragImage, .ocr, .pin, .edit, .pen, .marker, .rect, .mosaic, .scrollCapture] {
            let path = glyph.path(in: grid)
            let fill = glyph.fillPath(in: grid)
            let bounds = fill.isEmpty ? path.boundingRect : path.boundingRect.union(fill.boundingRect)
            #expect(!bounds.isEmpty, "Empty path for \(glyph)")
            #expect(bounds.minX >= 3.8 && bounds.maxX <= 20.2, "X out of bounds for \(glyph): \(bounds)")
            #expect(bounds.minY >= 3.8 && bounds.maxY <= 20.2, "Y out of bounds for \(glyph): \(bounds)")
            #expect(bounds.width >= 14.5 && bounds.width <= 16.2, "Width drift for \(glyph): \(bounds.width)")
            #expect(bounds.height >= 14.5 && bounds.height <= 16.2, "Height drift for \(glyph): \(bounds.height)")
            #expect(abs(bounds.midX - 12.0) <= 0.5, "midX drift for \(glyph): \(bounds.midX)")
            #expect(abs(bounds.midY - 12.0) <= 0.5, "midY drift for \(glyph): \(bounds.midY)")
        }
        for glyph in [ActionGlyph.arrow, .text, .close, .more, .chevronUp, .chevronDown, .check] {
            let bounds = glyph.path(in: grid).boundingRect
            #expect(!bounds.isEmpty, "Empty path for \(glyph)")
            #expect(bounds.minX >= 4.0 && bounds.maxX <= 20.0, "X out of bounds for \(glyph): \(bounds)")
            #expect(bounds.minY >= 4.0 && bounds.maxY <= 20.0, "Y out of bounds for \(glyph): \(bounds)")
            #expect(abs(bounds.midX - 12.0) <= 0.5, "midX drift for \(glyph): \(bounds.midX)")
            #expect(abs(bounds.midY - 12.0) <= 0.5, "midY drift for \(glyph): \(bounds.midY)")
        }

        let mosaicFill = ActionGlyph.mosaic.fillPath(in: grid)
        #expect(!mosaicFill.isEmpty, "Expected non-empty fillPath for .mosaic")
        let fillBounds = mosaicFill.boundingRect
        #expect(fillBounds.minX >= 4.5 && fillBounds.maxX <= 19.5, "Mosaic fill X out of bounds: \(fillBounds)")
        #expect(fillBounds.minY >= 4.5 && fillBounds.maxY <= 19.5, "Mosaic fill Y out of bounds: \(fillBounds)")
        #expect(abs(fillBounds.midX - 12.0) <= 0.5, "Mosaic fill midX drift: \(fillBounds.midX)")
        #expect(abs(fillBounds.midY - 12.0) <= 0.5, "Mosaic fill midY drift: \(fillBounds.midY)")

        let filledPoints = [
            CGPoint(x: 6.6, y: 6.6),
            CGPoint(x: 13.8, y: 6.6),
            CGPoint(x: 10.2, y: 10.2),
            CGPoint(x: 17.4, y: 17.4),
        ]
        for pt in filledPoints {
            #expect(mosaicFill.contains(pt), "Expected filled checkerboard cell at \(pt)")
        }
        let emptyPoints = [
            CGPoint(x: 10.2, y: 6.6),
            CGPoint(x: 17.4, y: 6.6),
            CGPoint(x: 6.6, y: 10.2),
            CGPoint(x: 6.6, y: 17.4),
        ]
        for pt in emptyPoints {
            #expect(!mosaicFill.contains(pt), "Expected empty checkerboard cell at \(pt)")
        }
        for glyph in ActionGlyph.allCases {
            let filled = [ActionGlyph.mosaic, .shadow, .pen, .marker, .dragImage, .moreCircle].contains(glyph)
            #expect(glyph.fillPath(in: grid).isEmpty == !filled, "Unexpected fill for \(glyph)")
        }

        let shadowFill = ActionGlyph.shadow.fillPath(in: grid)
        #expect(!shadowFill.isEmpty, "Expected non-empty fillPath for .shadow")
        let shadowFillBounds = shadowFill.boundingRect
        #expect(shadowFillBounds.minX >= 7.8 && shadowFillBounds.maxX <= 20.2, "Shadow fill X out of bounds: \(shadowFillBounds)")
        #expect(shadowFillBounds.minY >= 7.8 && shadowFillBounds.maxY <= 20.2, "Shadow fill Y out of bounds: \(shadowFillBounds)")
        let shadowUnion = ActionGlyph.shadow.path(in: grid).boundingRect.union(shadowFillBounds)
        #expect(shadowUnion.minX >= 3.8 && shadowUnion.maxX <= 20.2, "Shadow union X out of bounds: \(shadowUnion)")
        #expect(shadowUnion.minY >= 3.8 && shadowUnion.maxY <= 20.2, "Shadow union Y out of bounds: \(shadowUnion)")
        #expect(shadowUnion.width >= 14.5 && shadowUnion.width <= 16.2, "Shadow width drift: \(shadowUnion.width)")
        #expect(shadowUnion.height >= 14.5 && shadowUnion.height <= 16.2, "Shadow height drift: \(shadowUnion.height)")
        #expect(abs(shadowUnion.midX - 12.0) <= 0.5, "Shadow midX drift: \(shadowUnion.midX)")
        #expect(abs(shadowUnion.midY - 12.0) <= 0.5, "Shadow midY drift: \(shadowUnion.midY)")

        let moreImage = ActionGlyph.more.image(size: 15.5, strokeWidthRatio: 2.0 / 24.0)
        #expect(moreImage.isTemplate)
        #expect(moreImage.size == NSSize(width: 15.5, height: 15.5))
        let chevronImage = ActionGlyph.chevronDown.image(size: 10, strokeWidthRatio: 2.2 / 24.0, color: .white)
        #expect(!chevronImage.isTemplate)
        #expect(chevronImage.size == NSSize(width: 10, height: 10))

        let mosaicTemplate = ActionGlyph.mosaic.image(size: 15.5, strokeWidthRatio: 1.9 / 24.0)
        #expect(mosaicTemplate.isTemplate)
        #expect(mosaicTemplate.size == NSSize(width: 15.5, height: 15.5))
        var proposed = CGRect(x: 0, y: 0, width: 15.5, height: 15.5)
        let cgImage = mosaicTemplate.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
        #expect(cgImage != nil)
        if let cgImage {
            let width = cgImage.width
            let height = cgImage.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let space = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            ctx?.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            let nonZeroAlpha = stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 0 }
            #expect(nonZeroAlpha, "Expected rendered mosaic template image to contain non-zero alpha pixels")
        }

        let mosaicLight = ActionGlyph.mosaic.image(
            size: 15.5,
            strokeWidthRatio: 1.9 / 24.0,
            color: NSColor.white.withAlphaComponent(0.92)
        )
        #expect(!mosaicLight.isTemplate)
        #expect(mosaicLight.size == NSSize(width: 15.5, height: 15.5))
    }

    @Test("Batch 1 localization strings exist and catalogs contain no duplicate keys")
    @MainActor func batch1LocalizationAndNoDuplicateKeys() throws {
        let suite = "modaShot.batch1.localization.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = AppLocale(defaults: defaults)
        locale.preference = .english
        #expect(locale.string("画笔（标注中 P）") == "Pen (P while annotating)")
        #expect(locale.string("已复制") == "Copied")
        try Smoke.checkLanguage()

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for rel in ["Resources/en.lproj/Localizable.strings", "Resources/zh-Hans.lproj/Localizable.strings"] {
            let text = try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
            var seen = Set<String>()
            var duplicates: [String] = []
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("\""), let range = line.range(of: "\" = \"") else { continue }
                let key = String(line[line.index(after: line.startIndex)..<range.lowerBound])
                if !seen.insert(key).inserted { duplicates.append(key) }
            }
            #expect(duplicates.isEmpty, "Duplicate keys in \(rel): \(duplicates)")
        }
    }
}
