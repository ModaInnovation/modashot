import AppKit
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
