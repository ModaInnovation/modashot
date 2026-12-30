import AppKit
import ModaDiagnostics
import ScreenCaptureKit
import Testing
@testable import modaShot

@Suite("Overlay launch latency")
struct OverlayLaunchTests {
    @MainActor
    private func settings() -> ScreenshotSettings {
        ScreenshotSettings(defaults: UserDefaults(suiteName: "modaShot.overlay." + UUID().uuidString)!)
    }

    @MainActor
    private func visibleOverlayPanels(for session: SelectionSession) -> [SelectionPanel] {
        NSApp.windows.compactMap { $0 as? SelectionPanel }.filter { panel in
            panel.isVisible && (panel.selectionView?.session === session || session.overlayWindowIDs.contains(CGWindowID(panel.windowNumber)))
        }
    }

    @Test @MainActor func revealShowsDimOverlayBeforeShareableContent() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        var finished = false
        let session = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in
            finished = true
        }
        #expect(!session.hasShareableContent)
        session.reveal()
        #expect(session.visiblePanelCount == NSScreen.screens.count)
        #expect(session.visiblePanelCount > 0)
        #expect(!session.hasShareableContent)
        let panels = visibleOverlayPanels(for: session)
        #expect(panels.count == NSScreen.screens.count)
        #expect(panels.allSatisfy { $0.contentView is LaunchDimView && $0.ignoresMouseEvents })
        session.cancel()
        #expect(finished)
        #expect(session.isClosed)
        #expect(session.visiblePanelCount == 0)
        #expect(visibleOverlayPanels(for: session).isEmpty)
    }

    @Test @MainActor func cancelDuringPlaceholderDoesNotLeavePanels() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let session = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        session.reveal()
        #expect(session.visiblePanelCount > 0)
        session.abandon()
        #expect(session.isClosed)
        #expect(session.visiblePanelCount == 0)
        #expect(!NSApp.windows.contains { ($0 as? SelectionPanel)?.isVisible == true && session.overlayWindowIDs.contains(CGWindowID($0.windowNumber)) })
    }

    @Test @MainActor func attachShareableContentKeepsOverlayAndBindsDisplays() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let session = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        session.reveal()
        let overlayIDs = session.overlayWindowIDs
        #expect(!overlayIDs.isEmpty)
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            // 本机若拒绝完整屏幕捕捉授权，仍用当前进程内容验证 overlay 绑定。
            content = try await SCShareableContent.currentProcess
        }
        session.attach(content)
        #expect(session.hasShareableContent)
        #expect(session.visiblePanelCount > 0)
        let bound = NSApp.windows.compactMap { ($0 as? SelectionPanel)?.selectionView }.filter { $0.session === session }
        #expect(!bound.isEmpty)
        #expect(bound.allSatisfy { view in content.displays.contains { $0.displayID == view.display.displayID } })
        session.cancel()
        #expect(session.visiblePanelCount == 0)
    }

    @Test @MainActor func windowSnapshotCanExcludeOverlayIDs() throws {
        _ = NSApplication.shared
        let session = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        session.reveal()
        defer { session.abandon() }
        let overlayIDs = session.overlayWindowIDs
        #expect(!overlayIDs.isEmpty)
        // 两次读取之间其他进程也能开关窗口。用同一份系统列表核对过滤和相对顺序。
        CATransaction.flush()
        let visible = SelectionSession.visibleWindows()
        let all = DisplayCaptureCache.windowSnapshot(from: visible)
        #expect(!overlayIDs.isDisjoint(with: all.map(\.id)))
        let filtered = DisplayCaptureCache.windowSnapshot(excluding: overlayIDs, from: visible)
        #expect(filtered == all.filter { !overlayIDs.contains($0.id) })
    }

    @Test @MainActor func identifyWarmsOwnAppBeforeCapture() async throws {
        _ = NSApplication.shared
        await DisplayCaptureCache.identify()
        #expect(DisplayCaptureCache.ownApp != nil)
        await DisplayCaptureCache.identify()
        #expect(DisplayCaptureCache.ownApp != nil)
    }

    @Test @MainActor func displayChangeAbandonsPlaceholderSelection() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let suite = "modaShot.overlay.display." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = Studio(defaults: defaults)
        studio.screenLayout = Studio.currentScreenLayout()
        let session = SelectionSession(mode: .shot, scope: .area, content: nil, settings: studio.settings) { picker, outcome in
            studio.finishSelection(picker, outcome) { Issue.record($0) }
        }
        session.reveal()
        studio.setSelectionForTest(session)
        let loading = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        studio.setLoadingForTest(loading)
        #expect(studio.hasActiveSelection && studio.hasActiveLoading)
        studio.handleDisplayChange(activeScreens: [], removedDisplayIDs: Set(NSScreen.screens.compactMap(\.displayID)))
        #expect(!studio.hasActiveSelection)
        #expect(!studio.hasActiveLoading)
        #expect(loading.isCancelled)
        #expect(session.isClosed)
        #expect(session.visiblePanelCount == 0)
    }

    @Test @MainActor func rapidRevealAfterCancelDoesNotReuseClosedSession() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let first = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        first.reveal()
        first.cancel()
        #expect(first.isClosed)
        let second = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        second.reveal()
        #expect(!second.isClosed)
        #expect(second.visiblePanelCount == NSScreen.screens.count)
        #expect(first.visiblePanelCount == 0)
        second.cancel()
        #expect(second.visiblePanelCount == 0)
    }

    @Test("A delayed error during annotation leaves the active overlay interactive")
    @MainActor func errorDuringSelection() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "modaShot.error.\(folder.lastPathComponent)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let diagnostics = DiagnosticCenter(directoryURL: folder, appName: "modaShot")
        let studio = Studio(defaults: defaults, recordings: RecordingStore(root: folder), diagnostics: diagnostics)
        let content = try await SCShareableContent.currentProcess
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: studio.settings) { picker, outcome in
            studio.finishSelection(picker, outcome) { Issue.record($0) }
        }
        defer {
            session.abandon()
            studio.dismissScanNotice()
            studio.discarded.clear()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        studio.setSelectionForTest(session)
        session.show()
        let panels = visibleOverlayPanels(for: session)
        let panel = try #require(panels.first { $0.screen != NSScreen.pointerDisplay } ?? panels.first)
        let view = try #require(panel.selectionView)
        panel.title = "PrivatePanelTitle"
        session.shot.sourceApp = "PrivateSourceApp"
        session.shot.folder = URL(fileURLWithPath: "/Users/Example/PrivateFolder")
        session.activate(view, onClick: true)
        view.selection = CGRect(x: 40, y: 50, width: 400, height: 334)
        session.updateArea(view.selection)
        session.setAnnotating(true, tool: .number)
        let model = try #require(session.inlineEditor)
        model.put(Mark(tool: .text, a: view.selection.center, b: .zero, ink: Ink(.text), text: "PrivateAnnotation"))
        session.startScroll(.down)
        try await Smoke.respondToScrollConfirmation(on: panel, confirm: false)

        // 旧实现会进入隐藏的模态循环，回归时终止该循环并让断言报错。
        let abortIfModal = Timer(timeInterval: 0.3, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.abortModal() }
        }
        RunLoop.main.add(abortIfModal, forMode: .modalPanel)
        studio.error(ShotError("Test background error"))
        abortIfModal.invalidate()
        let notice = try #require(studio.scanNotice)
        #expect(notice.isVisible && notice.ignoresMouseEvents && notice.screen == panel.screen)
        #expect(notice.level.rawValue > panel.level.rawValue)
        #expect(diagnostics.recentErrors().last?.event == "error")
        #expect(session.inlineEditor === model && model.edits.marks.count == 1)
        let esc = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        panel.sendEvent(esc)
        #expect(!studio.hasActiveSelection && session.suspended && session.visiblePanelCount == 0)
        #expect(studio.discarded.available)
        #expect(session.trace == nil)
        let entries = diagnostics.recentEntries(category: "selection")
        let traceID = try #require(entries.first?.fields["traceID"])
        #expect(entries.allSatisfy { $0.fields["traceID"] == traceID && $0.fields["elapsedMs"] != nil })
        #expect(entries.first?.event == "started" && entries.last?.event == "suspended")
        #expect(entries.contains { $0.event == "annotated" && $0.fields["hasMarks"] == "true" })
        #expect(entries.contains { $0.event == "scroll_prompt_shown" && $0.fields["focus"] == "sheet" })
        #expect(entries.contains { $0.event == "scroll_prompt_cancelled" && $0.fields["durationMs"] != nil })
        let error = try #require(entries.first { $0.event == "error_notice" })
        #expect(error.fields["mouseEnabled"] == "true" && error.fields["sameDisplay"] == "true")
        #expect(error.fields["promptLevel"] == String(notice.level.rawValue))
        #expect(error.fields["panelLevel"] == String(panel.level.rawValue))
        #expect(error.fields["displayCount"] == String(NSScreen.screens.count))
        #expect(error.fields["promptDisplay"] == error.fields["panelDisplay"])
        #expect(error.fields["promptMouseEnabled"] == "false")
        #expect(entries.contains { $0.event == "cancel_requested" })

        studio.restoreDiscarded()
        #expect(studio.hasActiveSelection && !session.suspended)
        #expect(session.inlineEditor === model && model.edits.marks.count == 1)
        let resumed = try #require(session.trace)
        #expect(resumed.traceID == traceID)
        #expect(resumed.recentEntries(limit: 3).map(\.event) == ["suspended", "restoring", "restored"])
        session.cancel()
        let finished = diagnostics.recentEntries(category: "runtime").filter { $0.event == "activity_finished" }
        #expect(finished.count == 2 && finished.allSatisfy { $0.fields["traceID"] == traceID })

        let contributor = studio.makeDiagnosticContributor(editor: model)
        let archive = folder.appendingPathComponent("diagnostics.zip")
        try await DiagnosticBundleExporter.exportArchiveAsync(
            center: diagnostics,
            extraSectionsProvider: { contributor.diagnosticSections() },
            extraAttachmentsProvider: { contributor.diagnosticAttachments() },
            to: archive)
        let output = folder.appendingPathComponent("export")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", archive.path, output.path]
        try unzip.run()
        unzip.waitUntilExit()
        try #require(unzip.terminationStatus == 0)
        let files = try FileManager.default.contentsOfDirectory(atPath: output.path)
        #expect(files.sorted() == ["environment.json", "report.md", "runtime.log", "sections.json"])
        for file in files {
            let text = try String(contentsOf: output.appendingPathComponent(file), encoding: .utf8)
            for forbidden in ["PrivatePanelTitle", "PrivateSourceApp", "PrivateFolder", "PrivateAnnotation",
                              "Test background error", "\"typedText\"", "\"characters\"", "\"note\"", "\"keyCode\""] {
                #expect(!text.contains(forbidden))
            }
            if file == "runtime.log" {
                #expect(text.contains(traceID) && text.contains("scroll_prompt_cancelled") && text.contains("restored"))
            }
        }
    }

    @Test("Failure and termination end the active trace even when a picker is retained")
    @MainActor func selectionTraceLifetime() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "modaShot.trace.\(folder.lastPathComponent)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let center = DiagnosticCenter(directoryURL: folder, appName: "modaShot")
        let studio = Studio(defaults: defaults, recordings: RecordingStore(root: folder), diagnostics: center)
        func begin() -> SelectionSession {
            let picker = SelectionSession(mode: .shot, scope: .window, content: nil, settings: studio.settings) { picker, outcome in
                studio.finishSelection(picker, outcome) { _ in }
            }
            studio.setSelectionForTest(picker)
            return picker
        }
        let first = begin()
        let trace = try #require(first.trace)
        first.fail(ShotError("Private failure"))
        #expect(first.trace == nil && !studio.hasActiveSelection)
        let second = begin()
        let next = try #require(second.trace)
        #expect(next.traceID != trace.traceID)
        trace.record("late")
        #expect(trace.recentEntries().map(\.event) == ["started", "failed"])
        studio.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(second.trace == nil)
        next.record("late")
        #expect(next.recentEntries().map(\.event) == ["started"])
        let summaries = center.recentEntries(category: "runtime").filter { $0.event == "activity_finished" }
        #expect(summaries.compactMap { $0.fields["traceID"] } == [trace.traceID, next.traceID])
        await center.flushAsync()
    }

    @Test @MainActor func teardownClearsLatestContentHandler() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let cancelled = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        cancelled.latestContent = { nil }
        cancelled.reveal()
        cancelled.cancel()
        #expect(cancelled.latestContent == nil)

        let abandoned = SelectionSession(mode: .shot, scope: .area, content: nil, settings: settings()) { _, _ in }
        abandoned.latestContent = { nil }
        abandoned.reveal()
        abandoned.abandon()
        #expect(abandoned.latestContent == nil)
    }
}
