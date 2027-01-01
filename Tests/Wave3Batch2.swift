import AppKit
import Foundation
import ModaAppCore
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import modaShot

@Suite("Wave 3 Batch 2", .serialized)
struct Wave3Batch2Tests {
    @Test("Multiline text measures taller bounds and renders without truncation")
    func multilineTextBoundsAndRender() throws {
        let base = try #require(Artwork.bitmap(400, 300)?.makeImage())
        let ink = Ink(.text)
        let single = Mark(tool: .text, a: CGPoint(x: 200, y: 150), b: .zero, ink: ink, text: "第一行")
        let multi = Mark(tool: .text, a: CGPoint(x: 200, y: 150), b: .zero, ink: ink, text: "第一行\n第二行\n第三行")

        let singleSize = single.textSize(1)
        let multiSize = multi.textSize(1)
        #expect(multiSize.height > singleSize.height * 2.0)
        #expect(multi.bounds(1).height > single.bounds(1).height * 1.8)

        var art = Artwork(base)
        art.edits.marks = [multi]
        let rendered = try art.render()
        #expect(rendered.width == 400 && rendered.height == 300)
    }

    @Test("Inline NSTextView supports multiline newline, commit, cancel, and IME guard")
    @MainActor func inlineTextViewCommandsAndIMEGuard() throws {
        let img = try #require(Artwork.bitmap(400, 300)?.makeImage())
        let model = EditorModel(Artwork(img), name: "text-test") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 300)

        // 1. Line break command inserts newline and keeps editing open.
        canvas.beginText(at: CGPoint(x: 200, y: 150), index: nil)
        let tv = try #require(canvas.editingTextView)
        tv.string = "Hello"
        let handledBreak = canvas.textView(tv, doCommandBy: #selector(NSResponder.insertLineBreak(_:)))
        #expect(handledBreak)
        #expect(canvas.isEditingText)
        #expect(tv.string.contains("\n"))

        // 2. Return commits multiline text.
        tv.string = "Line 1\nLine 2"
        let handledCommit = canvas.textView(tv, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(handledCommit)
        #expect(!canvas.isEditingText)
        #expect(model.edits.marks.count == 1)
        #expect(model.edits.marks[0].text == "Line 1\nLine 2")

        // 3. Escape cancels without adding a mark.
        canvas.beginText(at: CGPoint(x: 200, y: 150), index: nil)
        let tv2 = try #require(canvas.editingTextView)
        tv2.string = "Discard me"
        let handledCancel = canvas.textView(tv2, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(handledCancel)
        #expect(!canvas.isEditingText)
        #expect(model.edits.marks.count == 1)

        // 4. Marked IME composition blocks commit and cancel.
        let imeView = MarkedTextStubView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        #expect(!canvas.textView(imeView, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(!canvas.textView(imeView, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    }

    @Test("Control handles dispatch by mark type and endpoint drag preserves opposite endpoint")
    func controlHandlesAndEndpointDrag() {
        for tool in [DrawingTool.arrow, .line, .measure] {
            let mark = Mark(tool: tool, a: CGPoint(x: 10, y: 20), b: CGPoint(x: 110, y: 120), ink: Ink(tool))
            #expect(mark.handleKind == .endpoints)

            let movedStart = mark.updatingEndpoint(0, to: CGPoint(x: 40, y: 55))
            #expect(movedStart.a == CGPoint(x: 40, y: 55))
            #expect(movedStart.b == CGPoint(x: 110, y: 120))

            let movedEnd = mark.updatingEndpoint(1, to: CGPoint(x: 200, y: 90))
            #expect(movedEnd.a == CGPoint(x: 10, y: 20))
            #expect(movedEnd.b == CGPoint(x: 200, y: 90))
        }

        for tool in [DrawingTool.rect, .oval, .mosaic, .magnify] {
            let mark = Mark(tool: tool, a: .zero, b: CGPoint(x: 50, y: 50), ink: Ink(tool))
            #expect(mark.handleKind == .corners)
        }

        for tool in [DrawingTool.text, .number, .pen, .marker] {
            let mark = Mark(tool: tool, a: .zero, b: CGPoint(x: 50, y: 50), ink: Ink(tool))
            #expect(mark.handleKind == .none)
        }
    }

    @Test("Text and number marks support [ / ] sizing while selected")
    @MainActor func textAndNumberStyleSizing() throws {
        let img = try #require(Artwork.bitmap(200, 200)?.makeImage())
        let model = EditorModel(Artwork(img), name: "size-test") { _ in }
        let textMark = Mark(tool: .text, a: CGPoint(x: 100, y: 100), b: .zero, ink: Ink(.text), text: "Note")
        model.put(textMark)
        model.choose(.select)
        model.selection = 0
        let initialFont = try #require(model.selected?.ink.fontSize)
        #expect(model.adjustStyleSize(by: 1))
        #expect((model.selected?.ink.fontSize ?? 0) > initialFont)
        #expect(model.adjustStyleSize(by: -1))
        #expect(model.selected?.ink.fontSize == initialFont)
    }

    @Test("RecordBar avoids overlapping the recorded region and stays on screen")
    func recordBarSmartAvoidance() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 40, width: 1440, height: 836)
        let barSize = CGSize(width: 554, height: 86)

        // Upper region does not overlap default bottom-center bar.
        let topRegion = CGRect(x: 300, y: 60, width: 600, height: 300) // screen y: 540...840
        let topOrigin = RecordOverlayLayout.barOrigin(
            barSize: barSize, region: topRegion, screenFrame: screen, visibleFrame: visible
        )
        #expect(topOrigin.y == visible.minY + RecordOverlayLayout.defaultBottomInset)

        // Lower region overlaps default bottom-center bar -> moves above region.
        let bottomRegion = CGRect(x: 360, y: 650, width: 700, height: 220) // screen y: 30...250
        let bottomScreen = ScrollOverlayLayout.screenRect(for: bottomRegion, on: screen)
        let movedOrigin = RecordOverlayLayout.barOrigin(
            barSize: barSize, region: bottomRegion, screenFrame: screen, visibleFrame: visible
        )
        let movedRect = CGRect(origin: movedOrigin, size: barSize)
        #expect(!movedRect.intersects(bottomScreen))
        #expect(visible.contains(movedRect))

        // Fullscreen region clamps safely inside visibleFrame.
        let fullOrigin = RecordOverlayLayout.barOrigin(
            barSize: barSize, region: screen, screenFrame: screen, visibleFrame: visible
        )
        #expect(visible.contains(CGRect(origin: fullOrigin, size: barSize)))
    }

    @Test("CapturePhase state machine enforces legal transitions")
    func capturePhaseTransitions() {
        #expect(CapturePhase.idle.canTransition(to: .picking))
        #expect(!CapturePhase.idle.canTransition(to: .reviewing))
        #expect(!CapturePhase.idle.canTransition(to: .scrolling))

        #expect(CapturePhase.picking.canTransition(to: .reviewing))
        #expect(CapturePhase.picking.canTransition(to: .scrolling))
        #expect(CapturePhase.picking.canTransition(to: .recording))
        #expect(CapturePhase.picking.canTransition(to: .idle))

        #expect(CapturePhase.reviewing.canTransition(to: .picking))
        #expect(CapturePhase.reviewing.canTransition(to: .scrolling))
        #expect(CapturePhase.reviewing.canTransition(to: .recording))
        #expect(CapturePhase.reviewing.canTransition(to: .idle))

        #expect(CapturePhase.scrolling.canTransition(to: .idle))
        #expect(CapturePhase.scrolling.canTransition(to: .picking))
        #expect(!CapturePhase.scrolling.canTransition(to: .reviewing))
        #expect(!CapturePhase.scrolling.canTransition(to: .recording))

        #expect(CapturePhase.recording.canTransition(to: .idle))
        #expect(CapturePhase.recording.canTransition(to: .picking))
        #expect(!CapturePhase.recording.canTransition(to: .reviewing))
        #expect(!CapturePhase.recording.canTransition(to: .scrolling))
    }

    @Test("Recording preferences in ScreenshotSettings match legacy UserDefaults keys 100%")
    @MainActor func recordingPreferencesKeyCompatibility() throws {
        let suite = "com.modashot.wave3b2.recprefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(20, forKey: "gifFPS")
        defaults.set(60, forKey: "videoFPS")
        defaults.set(800, forKey: "gifSize")
        defaults.set(1920, forKey: "videoSize")
        defaults.set(true, forKey: "mic")
        defaults.set(true, forKey: "systemAudio")
        defaults.set(true, forKey: "hideCursor")
        defaults.set(true, forKey: "clicks")
        defaults.set(false, forKey: "recordingPreview")
        defaults.set(true, forKey: "autoSaveRecordings")

        let settings = ScreenshotSettings(defaults: defaults)
        #expect(settings.gifFPS == 20)
        #expect(settings.videoFPS == 60)
        #expect(settings.gifSize == 800)
        #expect(settings.videoSize == 1920)
        #expect(settings.recordMic == true)
        #expect(settings.recordSystemAudio == true)
        #expect(settings.recordHideCursor == true)
        #expect(settings.recordClicks == true)
        #expect(settings.recordingPreview == false)
        #expect(settings.autoSaveRecordings == true)

        // Updating via ScreenshotSettings writes back to the exact legacy keys.
        settings.gifFPS = 15
        settings.videoFPS = 24
        settings.recordMic = false
        settings.recordingPreview = true
        settings.autoSaveRecordings = false
        #expect(defaults.integer(forKey: "gifFPS") == 15)
        #expect(defaults.integer(forKey: "videoFPS") == 24)
        #expect(defaults.bool(forKey: "mic") == false)
        #expect(defaults.bool(forKey: "recordingPreview") == true)
        #expect(defaults.bool(forKey: "autoSaveRecordings") == false)

        let videoOpts = RecordingOptions(.video, defaults: defaults)
        #expect(videoOpts.fps == 24)
        #expect(videoOpts.mic == false)
        #expect(videoOpts.systemAudio == true)
        #expect(videoOpts.cursor == false)
    }

    @Test("Quitting with unexported recordings does not block and markConsumed preserves cache files")
    @MainActor func quitDoesNotBlockOnUnsavedRecordings() throws {
        let suite = "com.modashot.wave3b2.quit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("modaShot-quit-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = RecordingStore(root: root)
        let studio = Studio(defaults: defaults, recordings: store)
        let folder = try store.create(name: "quit-test", mode: .video, fps: 30)
        let file = folder.appendingPathComponent("000000.mp4")
        try Data("clip".utf8).write(to: file)
        let clip = Clip(files: [file], mode: .video, fps: 30, name: "quit-test")
        studio.completeRecording(folder: folder, clip: clip, error: nil, cancelled: false, screen: nil)
        #expect(studio.hasUnsavedRecordings)

        let reply = studio.applicationShouldTerminate(NSApplication.shared)
        #expect(reply == .terminateNow)

        studio.markConsumed(clip)
        #expect(!studio.hasUnsavedRecordings)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Editor toolbar centers annotation tools and moves capture actions into left menu")
    @MainActor func editorToolbarLayout() throws {
        let img = try #require(Artwork.bitmap(200, 150)?.makeImage())
        let model = EditorModel(Artwork(img), name: "toolbar-test") { _ in }
        let win = MainWindow(
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.editor = model
        win.configureToolbar()
        let bar = try #require(win.toolbar)
        #expect(bar.centeredItemIdentifiers.contains(.annotationTools))
        let ids = win.toolbarDefaultItemIdentifiers(bar)
        #expect(ids.first == .newCapture)
        #expect(ids.contains(.annotationTools))
        let handle = try #require(bar.items.first { $0.itemIdentifier == .dragImage })
        #expect(handle.view != nil && handle.visibilityPriority == .high)
        let actionIDs: [NSToolbarItem.Identifier] = [.scanText, .liveText, .pinImage, .photoTools, .recent, .saveImage]
        for id in actionIDs {
            let icon = try #require(bar.items.first { $0.itemIdentifier == id }?.image)
            #expect(icon.isTemplate && icon.size == NSSize(width: 20, height: 20))
        }
        let saveIndex = try #require(ids.firstIndex(of: .saveImage))
        let copyIndex = try #require(ids.firstIndex(of: .copyImage))
        #expect(saveIndex < copyIndex)
        let copyItem = try #require(bar.items.first { $0.itemIdentifier == .copyImage } as? NSMenuToolbarItem)
        let saveItem = try #require(bar.items.first { $0.itemIdentifier == .saveImage } as? NSMenuToolbarItem)
        #expect(copyItem.title == tr("复制") && copyItem.image == nil)
        #expect(saveItem.image != nil && saveItem.image?.isTemplate == true)
        #expect(saveItem.menu.identifier?.rawValue == "saveImage")
        if #available(macOS 26.0, *) {
            #expect(copyItem.style == .prominent)
            #expect(saveItem.style != .prominent)
        }
        let newMenu = try #require(bar.items.first { $0.itemIdentifier == .newCapture } as? NSMenuToolbarItem)
        let titles = newMenu.menu.items.map(\.title)
        #expect(titles.contains(tr("录制 GIF")))
        #expect(titles.contains(tr("录视频")))
    }

    @Test("Editor drags hide the window, restore edits on cancellation, and close on acceptance")
    @MainActor func editorDragWindow() throws {
        _ = NSApplication.shared
        let image = try #require(Artwork.bitmap(200, 150)?.makeImage())
        let model = EditorModel(Artwork(image), name: "drag-test") { _ in }
        model.put(Mark(tool: .rect, a: .zero, b: CGPoint(x: 40, y: 50), ink: Ink(.rect)))
        let win = MainWindow(contentRect: CGRect(x: 30, y: 30, width: 200, height: 150),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.editor = model
        let button = ScreenshotDragButton.Button(origin: .editor(model))
        #expect(button.image?.isTemplate == true)
        win.contentView = button
        win.orderFrontRegardless()
        defer { win.orderOut(nil) }
        let original = win.frame
        button.hideEditor()
        #expect(!win.isVisible)
        win.contentView = nil
        button.finishDrag([])
        #expect(win.isVisible && win.frame == original)
        #expect(win.editor === model && model.edits.marks.count == 1 && model.canUndo)
        win.contentView = button
        win.delegate = Studio.shared
        button.hideEditor()
        button.finishDrag(.copy)
        #expect(win.editor == nil && !win.isVisible)
    }

    @Test("Wave 3 Batch 2 localized strings exist in English catalog")
    func localizationCoverage() throws {
        let stringsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let table = try #require(NSDictionary(contentsOf: stringsURL) as? [String: String])

        let requiredKeys = [
            "拖出并复制截图，取消拖放后仍可粘贴",
            "输入标注，↩ 确认，⇧↩ 换行",
            "新建",
            "新建截图 / GIF / 录视频",
            "新建捕捉",
            "标注工具",
            "录制 GIF",
            "点选标注可调整端点或属性",
            "往下滚一点",
            "往上滚一点",
            "往右滚一点",
            "往左滚一点",
            "请滚回刚才的位置",
            "对上后自动继续",
            "接缝微调",
            "清空当前标注并开始滚动长图？",
            "选区上的内联标注在滚动长图中无法保留。",
            "继续滚动",
            "截图后 30 秒内可调整范围",
            "录完自动保存到默认文件夹",
            "历史与存储",
            "管理已编辑草稿、截图历史与录制缓存。",
            "后台安全保留未导出片段，按需清理已导出文件。",
            "简体中文",
            "空格",
            "为常用截图流程设置快捷键和默认行为。",
            "决定截图中包含哪些屏幕内容。",
            "决定松手后的行为和截图完成后的交付方式。",
            "可填写内部域名、客户名或项目名。",
            "在本机保留已编辑截图的原图和标注。",
            "在本机匹配整行文字，分享前请核对遮挡结果。",
            "声音",
            "完成后打开",
            "截图流程",
            "控制最近捕捉中原图的保留时间和数量。",
            "画面",
            "设置格式、保存位置和文件名。",
            "选择 100% 时，浮窗和编辑器均按原始像素打开截图。",
            "捏合或按住 ⌘ 滚动缩放，⌘1 恢复 100%，⌘0 适合窗口",
            "缩放、原始像素与适合窗口",
            "输出分辨率",
            "配置打开编辑器时默认使用的工具和样式。",
            "重置所有标注样式",
            "默认保存位置",
        ]
        for key in requiredKeys {
            let translated = try #require(table[key], "Missing English translation for key: \(key)")
            #expect(!translated.isEmpty)
            #expect(translated != key, "Untranslated English value for key: \(key)")
        }

        let suite = "modaShot.wave3b2.localization.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = AppLocale(defaults: defaults)
        locale.preference = .english
        #expect(locale.string("简体中文") == "Simplified Chinese")
        let pause = try #require(Shortcut.pause.standard)
        #expect(pause.name == "空格")
        #expect(pause.display(in: locale) == "⌃⇧Space")
        locale.preference = .chinese
        #expect(pause.display(in: locale) == "⌃⇧空格")
    }

    @Test("CaptureBar and RecordingPreferences no longer use scattered @AppStorage")
    func noScatteredRecordingAppStorage() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/modaShot")
        for file in ["Selection.swift", "Settings.swift"] {
            let content = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!content.contains("@AppStorage("), "Found remaining @AppStorage in \(file)")
        }
    }

    @Test("Recorder keeps process-level SCContentFilter exclusion")
    @MainActor func recorderUsesProcessLevelExclusion() {
        #expect(Recorder.excludeOwnAppForRecording == true)
        let decision = ScrollCapture.overlayExclusionDecision(
            overlayIDs: [101, 102],
            foundWindowIDs: [],
            hasOwnApp: true,
            excludeOwnApp: Recorder.excludeOwnAppForRecording
        )
        #expect(decision == .excludeApp)
    }

    @Test("Scrolling confirmation stays on the active display and preserves annotations on cancel")
    @MainActor func discardAnnotationsAlertLevel() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let suite = "modaShot.scroll.confirm.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var captures = 0
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) {
            _, outcome in
            if case .capture = outcome { captures += 1 }
        }
        defer { session.abandon() }
        session.show()
        let panels = NSApp.windows.compactMap { $0 as? SelectionPanel }.filter { $0.selectionView?.session === session }
        let panel = try #require(panels.first { $0.screen != NSScreen.screens.first } ?? panels.first)
        let view = try #require(panel.selectionView)
        session.activate(view, onClick: true)
        view.selection = CGRect(x: 40, y: 50, width: 400, height: 334)
        session.updateArea(view.selection)
        session.setAnnotating(true, tool: .number)
        let model = try #require(session.inlineEditor)
        model.put(Mark(tool: .number, a: view.selection.center, b: .zero, ink: Ink(.number), text: "7"))

        session.startScroll(.right)
        let sheet = try #require(panel.attachedSheet)
        #expect(sheet.isVisible && sheet.screen == panel.screen)
        #expect(sheet.level.rawValue >= panel.level.rawValue)
        #expect(sheet.sheetParent === panel)
        session.startScroll(.down)
        #expect(panel.sheets.count == 1)
        try await Smoke.respondToScrollConfirmation(on: panel, confirm: false)
        #expect(panel.attachedSheet == nil && captures == 0)
        #expect(session.annotating && session.inlineEditor === model && model.edits.marks.count == 1)

        session.startScroll(.down)
        #expect(panel.attachedSheet != nil)
        session.cancel()
        #expect(session.suspended && panel.attachedSheet == nil)
        session.resume()
        #expect(session.inlineEditor === model && model.edits.marks.count == 1)

        session.startScroll(.right)
        try await Smoke.respondToScrollConfirmation(on: panel, confirm: true)
        #expect(session.isClosed && captures == 1)
        #expect(session.shot.scroll == .right && session.shot.annotations == nil)
        #expect(session.visiblePanelCount == 0)
    }

    @Test("Long single-line text does not soft-wrap during editing and matches committed height")
    @MainActor func longSingleLineTextWrapParity() throws {
        let img = try #require(Artwork.bitmap(320, 240)?.makeImage())
        let model = EditorModel(Artwork(img), name: "wrap-test") { _ in }
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        model.setZoom(1.0)

        let longText = "这是一段非常非常非常长的单行文字标注用来验证编辑态与提交后不会发生折行跳变"
        canvas.beginText(at: CGPoint(x: 160, y: 120), index: nil)
        let tv = try #require(canvas.editingTextView)
        tv.string = longText
        canvas.layoutTextOverlay()

        #expect(tv.isHorizontallyResizable)
        #expect(tv.textContainer?.widthTracksTextView == false)
        let overlayBeforeCommit = try #require(canvas.editingOverlay)
        let editHeight = overlayBeforeCommit.frame.height
        let editWidth = overlayBeforeCommit.frame.width

        canvas.finishEditing(cancel: false)
        let mark = try #require(model.edits.marks.first)
        let committedBounds = mark.bounds(model.artwork.unit)
        #expect(abs(editWidth - committedBounds.width) < 10)
        #expect(abs(editHeight - committedBounds.height) < 6)
    }

    @Test("Zooming canvas updates active AnnotationTextOverlay font, cornerRadius, and outlineWidth")
    @MainActor func textOverlaySyncsOnZoom() throws {
        let img = try #require(Artwork.bitmap(400, 300)?.makeImage())
        let model = EditorModel(Artwork(img), name: "zoom-text-test") { _ in }
        var ink = Ink(.text)
        ink.outline = true
        model.updateInk(ink)
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 300)

        model.setZoom(1.0)
        canvas.beginText(at: CGPoint(x: 200, y: 150), index: nil)
        let tv = try #require(canvas.editingTextView)
        let overlay = try #require(canvas.editingOverlay)
        tv.string = "Zoom Test"
        canvas.layoutTextOverlay()

        let size1x = try #require(tv.font?.pointSize)
        let radius1x = overlay.cornerRadius
        let outline1x = overlay.outlineWidth

        model.setZoom(2.0)
        canvas.refresh()

        let size2x = try #require(tv.font?.pointSize)
        let storageFont2x = try #require(tv.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(abs(size2x - size1x * 2) < 0.01)
        #expect(abs(storageFont2x.pointSize - size2x) < 0.01)
        #expect(abs(overlay.cornerRadius - radius1x * 2) < 0.01)
        #expect(abs(overlay.outlineWidth - outline1x * 2) < 0.01)
        canvas.finishEditing(cancel: true)
    }
}

private final class MarkedTextStubView: NSTextView {
    override func hasMarkedText() -> Bool { true }

    @Test("Size presets highlight exactly the nearest value")
    @MainActor func sizePresetHighlightsNearest() throws {
        let img = try #require(Artwork.bitmap(20, 20)?.makeImage())
        let model = EditorModel(Artwork(img), name: "preset-test") { _ in }
        model.tool = .arrow
        for (width, expected) in [(CGFloat(1), CGFloat(2)), (4, 4), (5, 4), (6, 7), (14, 7)] {
            var ink = model.ink
            ink.width = width
            model.updateInk(ink)
            #expect(model.selectedPreset == expected)
        }
        model.tool = .text
        model.applyPreset(36)
        #expect(model.ink.fontSize == 36 && model.selectedPreset == 36)
    }

    @Test("Replacing previews without stacking keeps pinned images")
    @MainActor func unstackedCaptureKeepsPins() throws {
        let suite = "com.modashot.wave3b2.pins.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let board = NSPasteboard.withUniqueName()
        defer { defaults.removePersistentDomain(forName: suite); board.releaseGlobally() }
        let img = try #require(Artwork.bitmap(20, 20)?.makeImage())
        let screen = try #require(NSScreen.main)
        let studio = Studio(defaults: defaults)
        studio.settings.output.stack = false
        studio.registerPin(PinnedImage(image: img))
        let photo = PhotoEntry(name: "pin", source: img, url: studio.sessionURL.appendingPathComponent("pin.png"))
        studio.presentScreenshot(
            Recent(media: .image(photo)), image: img, screen: screen, action: .clipboard, pasteboard: board)
        #expect(studio.pins.count == 1)
    }

    @Test("Onboarding marks the preset that matches the current shortcuts")
    @MainActor func onboardingPresetMatchesBindings() {
        var bindings = GlobalKeys.standard
        #expect(ShortcutPreset.matching(bindings) == .modaDefault)
        bindings[.window] = nil
        #expect(ShortcutPreset.matching(bindings) == nil)
    }

    @Test("Recording quality contributes two usable submenus to the capture bar menu")
    @MainActor func recordingQualityMenu() {
        let menu = NSHostingMenu(rootView: RecordingQuality(
            gif: false, fps: .constant(30), size: .constant(2560), inMenu: true))
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        #expect(menu.items.count == 2 && menu.items.allSatisfy { $0.isEnabled && $0.submenu != nil })
    }

    @Test("Every literal SF Symbol used in views exists")
    func symbolNamesResolve() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/modaShot")
        let pattern = #/(?:systemName: |systemImage: |symbol: |ModaSettingRow\(tr\("[^"]*"\), )"([a-z0-9.]+)"/#
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            where file.pathExtension == "swift" {
            for match in try String(contentsOf: file, encoding: .utf8).matches(of: pattern) {
                #expect(NSImage(systemSymbolName: String(match.1), accessibilityDescription: nil) != nil, "\(match.1)")
            }
        }
    }
}
