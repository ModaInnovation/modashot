import AppKit
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import modaShot

extension SelectionSession.Outcome {
    var source: CaptureSource? {
        if case .capture(let source, _) = self { return source }
        return nil
    }
}

private final class FakeDPIScreen: NSScreen {
    private let fakeScale: CGFloat
    private let fakeFrame: CGRect

    init(scale: CGFloat, frame: CGRect) {
        fakeScale = scale
        fakeFrame = frame
        super.init()
    }

    override var backingScaleFactor: CGFloat { fakeScale }
    override var frame: NSRect { fakeFrame }
    override var visibleFrame: NSRect { fakeFrame }
}

private func makeImage(width: Int, height: Int, rgba: (CGFloat, CGFloat, CGFloat, CGFloat) = (0.2, 0.4, 0.8, 1)) throws -> CGImage {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(try #require(CGColor(colorSpace: space, components: [rgba.0, rgba.1, rgba.2, rgba.3])))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(context.makeImage())
}

private func makeFrame(width: Int, height: Int, size: CGSize) throws -> FrozenFrame {
    FrozenFrame(image: try makeImage(width: width, height: height), size: size)
}

private extension SelectionView {
    func press(_ keys: String) throws {
        let codes: [Character: UInt16] = ["d": 2, "b": 11, "\r": 36, "\t": 48, "\u{f703}": 124]
        for key in keys {
            let code = try #require(codes[key])
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: String(key), charactersIgnoringModifiers: String(key),
                isARepeat: false, keyCode: code))
            keyDown(with: event)
        }
    }

    func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    func dragBox(x: CGFloat) throws {
        let end = CGPoint(x: x + 120, y: 100)
        mouseDown(with: try mouse(.leftMouseDown, CGPoint(x: x, y: 10)))
        mouseDragged(with: try mouse(.leftMouseDragged, end))
        mouseUp(with: try mouse(.leftMouseUp, end))
    }
}

@Suite("P0 Freeze lifecycle", .serialized)
struct P0FreezeLifecycleTests {
    @Test("Pointer display order prefers the cursor screen")
    func pointerDisplayIsCapturedFirst() {
        let ordered = DisplayFreezeLifecycle.orderedDisplayIDs([11, 22, 33], pointerDisplayID: 22)
        #expect(ordered == [22, 11, 33])
        #expect(DisplayFreezeLifecycle.orderedDisplayIDs([11, 22], pointerDisplayID: 99) == [11, 22])
    }

    @Test("Unready secondary panels keep mouse after the pointer display is interactive")
    func secondaryPlaceholderAcceptsMouseAfterPointerReady() {
        #expect(DisplayFreezeLifecycle.panelIgnoresMouseEvents(freezingPointer: true, displayHasFrame: false))
        #expect(!DisplayFreezeLifecycle.panelIgnoresMouseEvents(freezingPointer: true, displayHasFrame: true))
        #expect(!DisplayFreezeLifecycle.panelIgnoresMouseEvents(freezingPointer: false, displayHasFrame: false))
        #expect(DisplayFreezeLifecycle.unusedDisplayIDs(stored: [1, 2, 3], keeping: [1]) == [2, 3])
    }

    @Test("Pointer display stays interactive while a secondary freeze is still pending")
    @MainActor func pointerDisplayInteractiveBeforeSecondaryFrame() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.p0.freeze.pointer.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var delivered: CaptureSource?
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) {
            _, outcome in delivered = outcome.source
        }
        defer { session.abandon() }

        session.testingBeginPointerFreeze()
        let panel = try #require(NSApp.windows.compactMap { $0 as? SelectionPanel }.first {
            $0.selectionView?.session === session && $0.selectionView?.display.displayID == display.displayID
        })
        #expect(panel.ignoresMouseEvents)

        let pointerFrame = try makeFrame(width: 80, height: 50, size: screen.frame.size)
        session.setFrame(pointerFrame, for: display.displayID)
        #expect(!panel.ignoresMouseEvents)
        #expect(session.frame(for: display)?.image === pointerFrame.image)

        session.testingFinishPointerFreeze()
        session.simulatePendingSecondaryFreeze()
        let secondaryID = display.displayID &+ 10_000
        #expect(!session.frozenDisplayIDs.contains(secondaryID))
        #expect(!panel.ignoresMouseEvents)

        let view = try #require(panel.selectionView)
        session.activate(view, onClick: true)
        view.selection = CGRect(x: 12, y: 10, width: 40, height: 24)
        session.updateArea(view.selection)
        session.confirm()
        #expect(delivered?.frozen?.image === pointerFrame.image)
        #expect(session.frozenDisplayIDs.isEmpty)
    }

    @Test("Confirm without an in-flight freeze still delivers when no display frame was prepared")
    @MainActor func confirmWithoutPreparedFrameStillCompletes() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.p0.freeze.nofreeze.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var delivered = false
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) {
            _, outcome in delivered = outcome.source != nil
        }
        defer { session.abandon() }
        let view = SelectionView(session: session, display: display, screen: screen)
        session.activate(view)
        view.selection = CGRect(x: 20, y: 20, width: 100, height: 80)
        session.updateArea(view.selection)
        session.confirm(action: .copyPath)
        #expect(delivered)
    }

    @Test("Dragging from a selection copies the same annotated frame and exits before the drop", arguments: [false, true])
    @MainActor func selectionDrag(waitForFrame: Bool) async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.selection.drag.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        settings.action = .annotate
        settings.output.saveAtOne = true
        settings.format = waitForFrame ? .heic : .jpeg
        var deliveries = 0
        var drag: ScreenshotDrag?
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings) { picker, result in
            deliveries += 1
            guard case .dragged(let source, _, let image) = result else {
                Issue.record("拖出时应直接交付起拖画面")
                return
            }
            #expect(picker.isClosed && !picker.suspended)
            #expect(picker.shot.action == .clipboard)
            #expect(image === drag?.artwork.source)
            #expect(picker.shot.annotations == drag?.artwork.edits)
            #expect(drag?.scale == source.screenshotScale)
        }
        defer { session.abandon() }
        let view = SelectionView(session: session, display: display, screen: screen)
        session.activate(view)
        #expect(!session.canDragSelection)
        view.selection = CGRect(x: 10, y: 10, width: 120, height: 80)
        session.updateArea(view.selection)
        session.shot.isPrivate = true
        #expect(!session.canDragSelection)
        session.shot.isPrivate = false
        let editor = try #require(session.inlineEditor)
        let scale = screen.backingScaleFactor
        editor.put(Mark(tool: .rect, a: CGPoint(x: 20 * scale, y: 20 * scale),
            b: CGPoint(x: 50 * scale, y: 60 * scale), ink: Ink(.rect)))
        #expect(session.canDragSelection)
        let bar = NSHostingView(rootView: CaptureBar(session: session, availableWidth: 616).fixedSize())
        #expect(bar.fittingSize.width <= 616)
        let frame = try makeFrame(width: Int(160 * scale), height: Int(100 * scale), size: CGSize(width: 160, height: 100))
        if waitForFrame {
            session.simulatePendingSecondaryFreeze()
        } else {
            session.setFrame(frame, for: display.displayID)
        }
        session.dragSelection { drag = $0 }
        if waitForFrame {
            #expect(drag == nil && deliveries == 0)
            session.setFrame(frame, for: display.displayID)
        }
        let snapshot = try #require(drag)
        #expect(snapshot.pasteboardItem().types.contains(NSPasteboard.PasteboardType(settings.format.type.identifier)))
        #expect(snapshot.artwork.source.width == Int(120 * scale))
        #expect(snapshot.artwork.edits.marks.first?.a == CGPoint(x: 10 * scale, y: 10 * scale))
        #expect(session.frozenDisplayIDs.isEmpty && !session.canDragSelection)
        session.cancel()
        session.confirm()
        #expect(deliveries == 1)
    }

    @Test("Confirming a selection immediately releases unused display freeze frames")
    @MainActor func confirmReleasesUnusedDisplayFrames() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.p0.freeze.release.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var delivered: CaptureSource?
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) {
            _, outcome in delivered = outcome.source
        }
        defer { session.abandon() }

        session.show()
        let pointerFrame = try makeFrame(width: 64, height: 40, size: screen.frame.size)
        let secondaryFrame = try makeFrame(width: 48, height: 32, size: CGSize(width: 48, height: 32))
        let secondaryID = display.displayID &+ 20_000
        session.setFrame(pointerFrame, for: display.displayID)
        session.setFrame(secondaryFrame, for: secondaryID)
        #expect(session.frozenDisplayIDs == [display.displayID, secondaryID])

        session.releaseUnusedDisplayFrames(keeping: [display.displayID])
        #expect(session.frozenDisplayIDs == [display.displayID])
        #expect(session.frame(for: display)?.image === pointerFrame.image)

        session.setFrame(secondaryFrame, for: secondaryID)
        let panel = try #require(NSApp.windows.compactMap { $0 as? SelectionPanel }.first {
            $0.selectionView?.session === session && $0.selectionView?.display.displayID == display.displayID
        })
        let view = try #require(panel.selectionView)
        session.activate(view, onClick: true)
        view.selection = CGRect(x: 8, y: 8, width: 30, height: 20)
        session.updateArea(view.selection)
        session.simulatePendingSecondaryFreeze()
        session.confirm()
        #expect(delivered?.frozen?.image === pointerFrame.image)
        #expect(session.frozenDisplayIDs.isEmpty)
    }

    @Test("Cancel immediately releases every display freeze frame")
    @MainActor func cancelReleasesAllDisplayFrames() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.p0.freeze.cancel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) {
            _, _ in
        }
        session.show()
        session.setFrame(try makeFrame(width: 32, height: 20, size: screen.frame.size), for: display.displayID)
        session.setFrame(try makeFrame(width: 16, height: 10, size: CGSize(width: 16, height: 10)), for: display.displayID &+ 30_000)
        #expect(session.frozenDisplayIDs.count == 2)
        session.cancel()
        #expect(session.frozenDisplayIDs.isEmpty)
    }

    @Test("FrozenFrame scale follows the frame pixels instead of the main display")
    @MainActor func mixedDPIFrozenFrameScale() async throws {
        let oneX = try makeFrame(width: 100, height: 80, size: CGSize(width: 100, height: 80))
        let twoX = try makeFrame(width: 200, height: 160, size: CGSize(width: 100, height: 80))
        #expect(oneX.pixelScale == CGSize(width: 1, height: 1))
        #expect(twoX.pixelScale == CGSize(width: 2, height: 2))
        #expect(twoX.pixelRect(CGRect(x: 10, y: 8, width: 20, height: 12)) == CGRect(x: 20, y: 16, width: 40, height: 24))
        let crop = try twoX.cropped(to: CGRect(x: 10, y: 8, width: 20, height: 12))
        #expect(crop.width == 40 && crop.height == 24)

        let content = try await SCShareableContent.currentProcess
        let display = try #require(content.displays.first)
        let suite = "modaShot.p0.freeze.dpi.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)) {
            _, _ in
        }
        defer { session.abandon() }
        let mainScale = NSScreen.main?.backingScaleFactor ?? 2
        let fakeScale: CGFloat = mainScale == 1 ? 2 : 1
        let fakeScreen = FakeDPIScreen(scale: fakeScale, frame: CGRect(x: 0, y: 0, width: 1200, height: 800))
        let view = SelectionView(session: session, display: display, screen: fakeScreen)
        let panel = SelectionPanel(
            contentRect: fakeScreen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let preview = NSView()
        panel.installContent(selectionView: view, preview: preview)
        #expect(preview.layer?.contentsScale == fakeScale)
        panel.contentView = nil
        panel.close()
    }

    @Test("首屏与副屏异常只结束所属会话，后到的回调不能撤销新选区")
    @MainActor func freezeFailureAndReentry() async throws {
        _ = NSApplication.shared
        let suite = "modaShot.start.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = Studio(defaults: defaults)
        studio.settings.freezeScreen = true
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.pointerDisplay)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let image = try makeImage(width: 80, height: 50)
        typealias Job = SelectionSession.DisplayFreezeJob
        let first = Job(id: display.displayID, size: screen.frame.size) { image }
        struct BrokenDisplay: Error {}
        var completions = 0
        var failures = 0
        func start() -> SelectionSession {
            let picker = SelectionSession(mode: .shot, scope: .area, content: content, settings: studio.settings) { picker, outcome in
                completions += 1
                studio.finishSelection(picker, outcome) { error in
                    #expect(error is BrokenDisplay)
                    failures += 1
                }
            }
            studio.setSelectionForTest(picker)
            return picker
        }

        let early = start()
        await #expect(throws: BrokenDisplay.self) {
            try await early.present(freezeJobs: [Job(id: first.id, size: first.size) { throw BrokenDisplay() }])
        }
        #expect(early.isClosed && !studio.hasActiveSelection && !studio.hasActiveLoading)
        #expect(completions == 1 && failures == 1)

        let picker = start()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let late = Job(id: first.id &+ 10_000, size: first.size) {
            for await _ in gate { break }
            throw BrokenDisplay()
        }
        try await picker.present(freezeJobs: [first, late])
        let refresh = try #require(picker.refresh)
        #expect(studio.hasActiveSelection && picker.frame(for: display)?.image === image)
        #expect(picker.visiblePanelCount > 0)
        release.finish()
        await refresh.value
        #expect(picker.isClosed && !studio.hasActiveSelection && !studio.hasActiveLoading)
        #expect(picker.frozenDisplayIDs.isEmpty && picker.visiblePanelCount == 0)
        #expect(completions == 2 && failures == 2)

        let (waiting, finish) = AsyncStream<Void>.makeStream()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let cancelled = start()
        let presenting = Task {
            try await cancelled.present(freezeJobs: [Job(id: first.id, size: first.size) {
                signal.finish()
                for await _ in waiting { break }
                throw BrokenDisplay()
            }])
        }
        for await _ in started { break }
        let oldTask = try #require(cancelled.refresh)
        cancelled.cancel()
        let next = start()
        defer { next.abandon() }
        finish.finish()
        try await presenting.value
        await oldTask.value
        picker.cancel()
        studio.finishSelection(cancelled, .failed(BrokenDisplay())) { _ in Issue.record("迟到的回调清除了新会话") }
        #expect(studio.hasActiveSelection && !next.isClosed)
        #expect(cancelled.isClosed && cancelled.visiblePanelCount == 0)
        #expect(completions == 3 && failures == 2)
        next.cancel()
        #expect(!studio.hasActiveSelection && completions == 4)
    }

    @Test("冻结期间保留焦点优先级，已撤销的选区在恢复后才能交付")
    @MainActor func suspendedSelectionAndFocus() async throws {
        #expect(Studio.activationTargetPID(targetPID: 20, previousPID: 10, ownPID: 30, preferTarget: false) == 10)
        #expect(Studio.activationTargetPID(targetPID: 20, previousPID: 10, ownPID: 30, preferTarget: true) == 20)
        #expect(Studio.activationTargetPID(targetPID: 30, previousPID: 10, ownPID: 30, preferTarget: true) == nil)
        let suite = "modaShot.suspend.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let frame = try makeFrame(width: 64, height: 64, size: screen.frame.size)
        var dismissals = 0
        var failures = 0
        var delivered: [FrozenRegion] = []
        func collectRegion() -> (SelectionSession, SelectionView) {
            let picker = SelectionSession(mode: .shot, scope: .area, content: content,
                settings: ScreenshotSettings(defaults: defaults), multiArea: true) { _, outcome in
                switch outcome {
                case .dismissed: dismissals += 1
                case .batch(let regions): delivered.append(contentsOf: regions)
                case .failed: failures += 1
                default: Issue.record("连续截图交付类型错误")
                }
            }
            let view = SelectionView(session: picker, display: display, screen: screen)
            picker.setFrame(frame, for: display.displayID)
            picker.activate(view)
            view.selection = CGRect(x: 0, y: 0, width: 240, height: 120)
            picker.updateArea(view.selection)
            picker.collect()
            return (picker, view)
        }
        let (picker, view) = collectRegion()
        picker.cancel()
        picker.cancel()
        picker.confirm()
        #expect(dismissals == 1 && picker.suspended && !picker.isClosed && delivered.isEmpty)
        withExtendedLifetime(view) {
            picker.resume()
            picker.confirm()
            picker.confirm()
        }
        #expect(delivered.count == 1 && delivered.first?.frame.image === frame.image)
        #expect(picker.isClosed && picker.frozenDisplayIDs.isEmpty && picker.collected.isEmpty)

        let (paused, _) = collectRegion()
        paused.cancel()
        paused.fail(ShotError("副屏冻结失败"))
        #expect(paused.suspended && failures == 0 && dismissals == 2)
        paused.resume()
        paused.resume()
        #expect(paused.isClosed && failures == 1 && delivered.count == 1)
        #expect(paused.frozenDisplayIDs.isEmpty && paused.collected.isEmpty)
    }

    @Test("等帧时切换或往返窗口必须重新确认，同一窗口的预热几何变化要在取帧前识别")
    @MainActor func pendingWindowTarget() async throws {
        _ = NSApplication.shared
        let panels = [0, 1].map { index in
            let panel = NSPanel(contentRect: CGRect(x: 80 + index * 300, y: 100, width: 240, height: 140),
                styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.alphaValue = 0
            return panel
        }
        defer { panels.forEach { $0.close() } }
        let ids = panels.map { CGWindowID($0.windowNumber) }
        let content = try await registeredWindows(panels)
        let windows = try ids.map { id in
            try #require(content.windows.first { $0.windowID == id })
        }
        let a = windows[0], b = windows[1]
        let owner = try #require(a.owningApplication?.processID)
        func needsRefresh(_ bounds: CGRect, pid: pid_t) -> Bool {
            let current = DisplayCaptureCache.Window(id: a.windowID, owner: pid, frame: bounds, layer: a.windowLayer, isOnScreen: true)
            let snapshot = DisplayCaptureCache.WindowSnapshot(content, current: [current])
            return snapshot.needsWindowRefresh(at: a.frame.center)
        }
        #expect(!needsRefresh(a.frame, pid: owner))
        #expect(needsRefresh(a.frame.insetBy(dx: 60, dy: 40), pid: owner))
        #expect(needsRefresh(a.frame, pid: owner + 1))
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let frame = try makeFrame(width: 64, height: 64, size: screen.frame.size)
        let suite = "modaShot.pending.window.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        enum Change: CaseIterable { case unchanged, switched, returned }
        for change in Change.allCases {
            var delivered: [CaptureSource] = []
            let picker = SelectionSession(mode: .shot, scope: .window, content: content, settings: settings,
                windowOrder: []) { picker, outcome in
                guard let source = outcome.source else { Issue.record("窗口交付类型错误"); return }
                #expect(picker.shot.action == (change == .unchanged ? .clipboard : .file))
                delivered.append(source)
            }
            let view = SelectionView(session: picker, display: display, screen: screen)
            defer { withExtendedLifetime(view) { picker.abandon() } }
            picker.activate(view)
            picker.simulatePendingSecondaryFreeze()
            view.hovered = a
            picker.confirm(action: .clipboard)
            if change != .unchanged { view.hovered = b }
            if change == .returned { view.hovered = a }
            picker.setFrame(frame, for: display.displayID)
            if change != .unchanged {
                #expect(delivered.isEmpty && !picker.isClosed)
                picker.confirm(action: .file)
            }
            picker.setFrame(frame, for: display.displayID)
            #expect(delivered.count == 1 && picker.frozenDisplayIDs.isEmpty)
            #expect(delivered.first?.window === (change == .switched ? b : a))
            #expect(delivered.first?.frozen?.image === frame.image)
        }
        let wrongOwner = FrozenWindow(id: a.windowID, owner: owner + 1, bounds: a.frame, scale: 1,
            shadow: false, task: Task { try? makeImage(width: Int(a.frame.width), height: Int(a.frame.height)) })
        let source = CaptureSource(filter: SCContentFilter(desktopIndependentWindow: a), region: nil,
            windowFrame: wrongOwner, window: a)
        await #expect(throws: ShotError.self) { _ = try await source.screenshot() }
    }

    // 隐藏窗口改尺寸后，SC 的登记可能晚于 AppKit。只同步输入夹具，随后用固定列表驱动会话。
    @MainActor private func registeredWindows(_ panels: [NSPanel]) async throws -> SCShareableContent {
        let sizes = panels.map { (CGWindowID($0.windowNumber), $0.frame.size) }
        CATransaction.flush()
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            try Task.checkCancellation()
            let content = try await SCShareableContent.currentProcess
            if sizes.allSatisfy({ id, size in content.windows.contains { $0.windowID == id && $0.frame.size == size } }) {
                return content
            }
            if ContinuousClock.now >= deadline { throw ShotError("隐藏测试窗口的尺寸尚未登记。") }
            await Task.yield()
        }
    }

    @Test("预热后缩窗，移入和 Tab 都按触发几何等待匹配的独窗，触发后缩窗保留首帧")
    @MainActor func pendingWindowRefresh() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let panel = NSPanel(contentRect: CGRect(x: screen.frame.minX + 80, y: screen.frame.minY + 100,
            width: 360, height: 200), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        defer { panel.close() }
        let id = CGWindowID(panel.windowNumber)
        let content = try await registeredWindows([panel])
        let cached = try #require(content.windows.first { $0.windowID == id })
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        panel.setContentSize(CGSize(width: 180, height: 100))
        let latest = try await registeredWindows([panel])
        let small = try #require(latest.windows.first { $0.windowID == id })
        try #require(cached.frame.width == 360 && small.frame.width == 180 && !panel.isVisible)
        let owner = try #require(small.owningApplication?.processID)
        let suite = "modaShot.pending.refresh.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        settings.windowShadow = true
        let first = try makeFrame(width: 64, height: 64, size: screen.frame.size)
        enum Scenario: CaseIterable { case moveIn, tab, early, displayLast, stale, disappeared, reusedID, afterTrigger }
        for scenario in Scenario.allCases {
            let expected = scenario == .afterTrigger ? cached : small
            let current = DisplayCaptureCache.Window(id: id, owner: scenario == .reusedID ? owner + 1 : owner,
                frame: expected.frame, layer: expected.windowLayer, isOnScreen: true)
            let snapshot = DisplayCaptureCache.WindowSnapshot(content, current: [current])
            #expect(!snapshot.needsWindowRefresh(at: CGPoint(x: cached.frame.minX - 10, y: cached.frame.minY)))
            let scale = CGFloat(SCContentFilter(desktopIndependentWindow: expected).pointPixelScale)
            let image = try makeImage(width: Int(expected.frame.width * scale) + 16, height: Int(expected.frame.height * scale) + 16)
            var requests: [CGRect] = []
            var results: [SelectionSession.Outcome] = []
            let picker = SelectionSession(mode: .shot, scope: scenario == .tab ? .area : .window,
                settings: settings) { _, outcome in results.append(outcome) }
            picker.captureWindow = { window, shot, _, _ in
                requests.append(window.frame)
                let filter = SCContentFilter(desktopIndependentWindow: window)
                return FrozenWindow(id: window.windowID, owner: window.owningApplication?.processID,
                    bounds: window.frame, scale: CGFloat(filter.pointPixelScale), shadow: shot.windowShadow, task: Task { image })
            }
            let view = SelectionView(session: picker, display: display, screen: screen)
            defer { withExtendedLifetime(view) { picker.abandon() } }
            picker.attach(content, snapshot: snapshot)
            picker.activate(view)
            if scenario == .reusedID {
                #expect(picker.window(at: small.frame.center) == nil && requests.isEmpty)
                continue
            }
            if scenario == .displayLast { picker.simulatePendingSecondaryFreeze() }
            else { picker.setFrame(first, for: display.displayID) }
            if scenario == .tab { try view.press("\t") }
            let point = picker.viewRect(for: small.frame, on: screen, display: display, in: view).center
            view.mouseMoved(with: try view.mouse(.mouseMoved, point))
            #expect(view.selection.size == expected.frame.size && view.hovered?.windowID == id)
            #expect(requests == (scenario == .afterTrigger ? [cached.frame] : []))
            let early = [.early, .displayLast, .stale, .disappeared].contains(scenario)
            if early { try view.press("\r\r") }
            #expect(results.isEmpty)
            picker.replaceWindows(scenario == .disappeared ? [] : [scenario == .stale ? cached : small])
            if scenario == .stale || scenario == .disappeared {
                guard case .failed = results.first else { Issue.record("应阻断不匹配的窗口交付"); continue }
                #expect(requests.isEmpty && results.count == 1)
                continue
            }
            if scenario == .displayLast {
                #expect(results.isEmpty)
                picker.setFrame(first, for: display.displayID)
            }
            if !early { try view.press("\r") }
            let source = try #require(results.first?.source)
            #expect(results.count == 1 && requests == [expected.frame])
            try #require(source.window === expected && source.windowFrame?.scale == scale && source.windowFrame?.shadow == true)
            #expect(try await source.screenshot(shadow: true) === image)
        }
        // 同一 ID 的新旧范围都覆盖光标，倒计时使用实时列表，切回冻结应回到首帧。
        let overlap = cached.frame.intersection(small.frame)
        try #require(!overlap.isEmpty)
        let trigger = DisplayCaptureCache.WindowSnapshot(content, current: [
            .init(id: id, owner: owner, frame: cached.frame, layer: cached.windowLayer, isOnScreen: true)
        ])
        let pixels = try makeImage(width: 376, height: 216)
        for scope in [Scope.window, .area] {
            for returnToFreeze in [false, true] {
                var completed = [SelectionSession.Outcome]()
                // 隐藏夹具模拟外部文档，允许区域模式吸附。
                let picker = SelectionSession(mode: .shot, scope: scope, settings: settings, ownPID: -1) {
                    _, result in completed.append(result)
                }
                var requests = [CGRect]()
                picker.captureWindow = { window, shot, _, _ in
                    requests.append(window.frame)
                    return FrozenWindow(id: id, owner: owner, bounds: window.frame, scale: 1,
                        shadow: shot.windowShadow, task: Task { pixels })
                }
                picker.attach(content, snapshot: trigger)
                defer { picker.abandon() }
                for item in content.displays { picker.setFrame(first, for: item.displayID) }
                let view = SelectionView(session: picker, display: display, screen: screen)
                picker.activate(view)
                func local(_ bounds: CGRect) -> CGRect {
                    picker.viewRect(for: bounds, on: screen, display: display, in: view)
                }
                let point = local(overlap).center
                view.mouseMoved(with: try view.mouse(.mouseMoved, point))
                picker.replaceWindows([small])
                func check(_ expected: SCWindow) {
                    #expect((scope == .window ? view.hovered : view.snappedWindow) === expected)
                    #expect((scope == .window ? view.selection : view.snappedRect) == local(expected.frame))
                    #expect(picker.externalWindow(in: local(overlap), on: display) === expected)
                }
                check(cached)
                picker.delay = 1
                check(small)
                if returnToFreeze {
                    picker.delay = 0
                    check(cached)
                }
                view.mouseDown(with: try view.mouse(.leftMouseDown, point))
                if scope == .area {
                    view.mouseUp(with: try view.mouse(.leftMouseUp, point))
                    picker.confirm()
                }
                let source = try #require(completed.first?.source)
                let expected = returnToFreeze ? cached : small
                #expect(completed.count == 1 && source.displayID == display.displayID)
                #expect(source.frozen?.image === (returnToFreeze ? first.image : nil))
                if scope == .window {
                    #expect(source.window === expected && requests == [cached.frame])
                    if returnToFreeze { #expect(try await source.screenshot(shadow: true) === pixels) }
                    else { #expect(source.windowFrame == nil) }
                } else {
                    #expect(picker.clickedWindow === expected && source.region == local(expected.frame).integral)
                    #expect(requests.isEmpty && picker.shot.targetPID == owner)
                }
            }
        }
    }

    @Test("显示器原点变化后，长图、倒计时和录制使用实时屏内坐标，切回冻结仍用触发帧")
    @MainActor func refreshedDisplayCoordinates() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let box = CGRect(x: 90, y: 100, width: 320, height: 160)
        let panel = NSPanel(contentRect: CGRect(x: 90, y: screen.frame.height - box.maxY, width: 320, height: 160),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false, screen: screen)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let first = try await registeredWindows([panel])
        let latest = try await registeredWindows([panel])
        let display = try #require(first.displays.first { $0.displayID == screen.displayID })
        let moved = try #require(latest.displays.first { $0.displayID == display.displayID })
        let initial = try #require(first.windows.first { $0.windowID == panel.windowNumber })
        let document = try #require(latest.windows.first { $0.windowID == initial.windowID })
        let owner = try #require(initial.owningApplication?.processID)
        let snapshot = DisplayCaptureCache.WindowSnapshot(first, current: [
            .init(id: initial.windowID, owner: owner, frame: initial.frame, layer: initial.windowLayer, isOnScreen: true)
        ])
        // 只覆盖本次刷新返回的实例。外部文档和显示器同步平移，屏内位置保持不变。
        final class MovedDisplay: SCDisplay {
            override var frame: CGRect { super.frame.offsetBy(dx: 400, dy: -40) }
        }
        final class MovedWindow: SCWindow {
            override var frame: CGRect { super.frame.offsetBy(dx: 400, dy: -40) }
            override var isOnScreen: Bool { true }
        }
        final class MissingDisplay: SCShareableContent {
            override var displays: [SCDisplay] { [] }
        }
        try #require(initial !== document && moved !== display && !panel.isVisible)
        let missing = try await SCShareableContent.currentProcess
        try #require(missing !== latest && missing !== first)
        try #require(type(of: missing) == SCShareableContent.self && type(of: moved) == SCDisplay.self
            && type(of: document) == SCWindow.self)
        try #require(class_getInstanceSize(MovedDisplay.self) == class_getInstanceSize(SCDisplay.self)
            && class_getInstanceSize(MovedWindow.self) == class_getInstanceSize(SCWindow.self)
            && class_getInstanceSize(MissingDisplay.self) == class_getInstanceSize(SCShareableContent.self))
        object_setClass(missing, MissingDisplay.self)
        object_setClass(moved, MovedDisplay.self)
        object_setClass(document, MovedWindow.self)
        defer {
            object_setClass(missing, SCShareableContent.self)
            object_setClass(moved, SCDisplay.self)
            object_setClass(document, SCWindow.self)
        }
        let suite = "modaShot.display.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        let bitmap = try #require(Artwork.bitmap(900, 340, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)))
        bitmap.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: 0, y: 0, width: 900, height: 340))
        bitmap.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: box.minX, y: 0, width: box.width, height: 340))
        let pixels = try #require(bitmap.makeImage())
        let frame = FrozenFrame(image: pixels, size: screen.frame.size)
        let point = CGPoint(x: 185, y: 160)
        enum Scenario: CaseIterable { case scroll, delay, record, pressed, selected, back, missing, resized }
        for scenario in Scenario.allCases {
            var results = [SelectionSession.Outcome]()
            let picker = SelectionSession(mode: .shot, scope: .area, settings: settings, ownPID: -1) {
                _, outcome in results.append(outcome)
            }
            defer { picker.abandon() }
            picker.attach(first, snapshot: snapshot)
            for item in first.displays { picker.setFrame(frame, for: item.displayID) }
            let view = SelectionView(session: picker, display: display, screen: screen)
            picker.activate(view)
            view.mouseMoved(with: try view.mouse(.mouseMoved, point))
            try #require(view.snappedWindow === initial && view.snappedRect == box)
            if scenario == .scroll { picker.selectCaptureMode(.shot, scroll: .down) }
            if scenario == .record { picker.selectCaptureMode(.video) }
            if scenario == .pressed || scenario == .selected {
                view.mouseDown(with: try view.mouse(.leftMouseDown, point))
                if scenario == .selected { view.mouseUp(with: try view.mouse(.leftMouseUp, point)) }
            }
            if scenario == .resized { view.setFrameSize(CGSize(width: view.bounds.width - 1, height: view.bounds.height)) }
            picker.latestContent = { scenario == .missing ? missing : latest }
            let refresh = try #require(picker.refreshWindowList())
            await refresh.value
            if scenario != .scroll && scenario != .record { picker.delay = 2 }
            if scenario == .missing || scenario == .resized {
                #expect(view.snappedWindow == nil && view.snappedRect.isEmpty)
                try view.dragBox(x: 90)
                picker.confirm()
                guard results.count == 1, case .failed = results.first else {
                    Issue.record("显示器丢失或尺寸不符时仍能采集。")
                    continue
                }
                continue
            }
            if scenario == .back { picker.delay = 0 }
            let expected = scenario == .back ? initial : document
            #expect(picker.externalWindow(in: box, on: display) === expected)
            if scenario != .pressed && scenario != .selected {
                #expect(view.snappedWindow === expected && view.snappedRect == box)
                view.mouseDown(with: try view.mouse(.leftMouseDown, point))
            }
            if scenario != .selected { view.mouseUp(with: try view.mouse(.leftMouseUp, point)) }
            if scenario != .scroll { picker.confirm() }
            let source = try #require(results.first?.source)
            #expect(results.count == 1 && source.displayID == display.displayID)
            #expect(picker.clickedWindow === expected && picker.shot.targetPID == owner)
            #expect(picker.shot.sourceApp == expected.owningApplication?.applicationName)
            #expect(source.frozen?.image === (scenario == .back ? pixels : nil))
            let rect = source.configuration().sourceRect
            #expect(rect == box && rect.contains(point))
            let crop = try #require(pixels.cropping(to: rect))
            let color = try #require(NSBitmapImageRep(cgImage: crop).colorAt(x: 160, y: 80)?.usingColorSpace(.sRGB))
            #expect(color.greenComponent > 0.9 && color.redComponent < 0.1)
        }
    }

    @Test("冻结时按触发范围遮挡下层，覆盖预热漏窗、放大和缩小", arguments: [nil, 10, 12, 13, 360] as [Int?])
    @MainActor func overlappingWindowRefresh(oldWidth: Int?) async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        final class PointerPanel: NSPanel {
            var pointer = CGPoint.zero
            override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
        }
        let host = PointerPanel(contentRect: screen.frame, styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
        let size = CGSize(width: 180, height: 100)
        let rect = CGRect(origin: CGPoint(x: screen.frame.minX + 80, y: screen.frame.minY + 100), size: size)
        let lower = NSPanel(contentRect: rect.offsetBy(dx: 80, dy: 0),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        lower.isReleasedWhenClosed = false
        defer { lower.close() }
        let justBack = try await registeredWindows([lower])
        let front = NSPanel(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        for panel in [front, host] {
            panel.isReleasedWhenClosed = false
            panel.alphaValue = 0
        }
        defer { front.close(); host.close() }
        let content: SCShareableContent
        if let oldWidth {
            front.setContentSize(CGSize(width: oldWidth, height: oldWidth == 10 ? 10 : 100))
            content = try await registeredWindows([front, lower])
        } else {
            content = justBack
        }
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let frontID = CGWindowID(front.windowNumber)
        let cached = content.windows.first { $0.windowID == frontID }
        try #require(cached.map { Int($0.frame.width) } == oldWidth)
        let back = try #require(content.windows.first { $0.windowID == CGWindowID(lower.windowNumber) })
        front.setContentSize(size)
        let latest = try await registeredWindows([front])
        let small = try #require(latest.windows.first { $0.windowID == frontID })
        let owner = try #require(small.owningApplication?.processID)
        let overlap = small.frame.intersection(back.frame)
        let exposed = CGPoint(x: back.frame.maxX - 10, y: back.frame.midY)
        try #require(!overlap.isEmpty && !small.frame.contains(exposed))
        if oldWidth == 360 { try #require(cached?.frame.contains(exposed) == true) }
        let suite = "modaShot.pending.overlap.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        settings.windowShadow = true
        let frame = try makeFrame(width: 64, height: 64, size: screen.frame.size)
        let frontImage = try makeImage(width: 196, height: 116)
        let backImage = try makeImage(width: 196, height: 116, rgba: (0.8, 0.2, 0.4, 1))
        let cache = DisplayCaptureCache()
        cache.readContent = { content }
        enum Timing: CaseIterable { case beforeHover, beforeClick, afterClick }
        func check(_ scope: Scope, _ timing: Timing, refreshed: [SCWindow], expected: SCWindow?,
            at point: CGPoint, backFirst: Bool = false, tiny: Bool = false, toggleDelay: Bool = false) async throws {
            var current = (backFirst ? [back, small] : [small, back]).map {
                DisplayCaptureCache.Window(id: $0.windowID, owner: owner, frame: $0.frame, layer: $0.windowLayer, isOnScreen: true)
            }
            if tiny {
                current[0] = .init(id: frontID, owner: owner, frame: CGRect(x: point.x - 5, y: point.y - 5,
                    width: 10, height: 10), layer: small.windowLayer, isOnScreen: true)
            }
            cache.snapshot = { _ in current }
            var trigger: DisplayCaptureCache.WindowSnapshot?
            let reused = try await cache.content(mode: .shot, scope: .area, shortcut: nil, scroll: nil,
                settings: settings) { trigger = $0 }
            let snapshot = try #require(trigger)
            #expect(reused === content && snapshot.order == current.map(\.id))
            var requests: [CGWindowID] = []
            var results: [SelectionSession.Outcome] = []
            let picker = SelectionSession(mode: .shot, scope: scope, settings: settings, ownPID: -1) {
                _, outcome in results.append(outcome)
            }
            picker.captureWindow = { window, shot, _, _ in
                requests.append(window.windowID)
                let image = window.windowID == back.windowID ? backImage : frontImage
                return FrozenWindow(id: window.windowID, owner: owner, bounds: window.frame, scale: 1,
                    shadow: shot.windowShadow, task: Task { image })
            }
            picker.attach(reused, snapshot: snapshot)
            for item in reused.displays { picker.setFrame(frame, for: item.displayID) }
            let view = SelectionView(session: picker, display: display, screen: screen)
            picker.activate(view)
            host.contentView = view
            defer { host.contentView = nil; picker.abandon() }
            let local = picker.viewRect(for: CGRect(origin: point, size: .zero), on: screen, display: display, in: view).origin
            host.pointer = view.convert(local, to: nil)
            if timing == .beforeHover { picker.replaceWindows(refreshed) }
            if scope == .area { try view.press("\t") }
            else { view.mouseMoved(with: try view.mouse(.mouseMoved, local)) }
            if timing == .beforeClick { picker.replaceWindows(refreshed) }
            if cached != nil || expected === back || (expected === small && timing != .afterClick) {
                #expect(view.hovered?.windowID == (expected ?? small).windowID)
            } else {
                #expect(view.hovered == nil && requests.isEmpty)
            }
            #expect(view.selection.size == size && picker.window(at: exposed) === back)
            let box = CGRect(x: local.x - 2, y: local.y - 2, width: 4, height: 4)
            let focus = timing == .afterClick ? nil : expected
            #expect(picker.externalWindow(in: box, on: display) === focus)
            if toggleDelay {
                picker.delay = 1
                view.mouseMoved(with: try view.mouse(.mouseMoved, local))
                #expect(view.hovered === back)
                picker.delay = 0
                try view.press("\r")
            } else {
                view.mouseDown(with: try view.mouse(.leftMouseDown, local))
            }
            if timing == .afterClick {
                #expect(results.isEmpty && requests.isEmpty)
                picker.replaceWindows(refreshed)
            }
            picker.confirm()
            #expect(results.count == 1 && picker.isClosed && picker.frozenDisplayIDs.isEmpty)
            if let expected {
                let source = try #require(results.first?.source)
                try #require(source.window === expected && source.windowFrame?.shadow == true)
                #expect(requests == [expected.windowID])
                #expect(try await source.screenshot(shadow: true) === (expected === back ? backImage : frontImage))
            } else {
                guard case .failed = results.first else { Issue.record("窗口失配时应拒绝交付"); return }
                #expect(requests.isEmpty)
            }
        }
        for scope in [Scope.window, .area] {
            for timing in Timing.allCases {
                try await check(scope, timing, refreshed: [small, back], expected: small, at: overlap.center)
                if let cached { try await check(scope, timing, refreshed: [cached, back], expected: nil, at: overlap.center) }
                try await check(scope, timing, refreshed: [back], expected: nil, at: overlap.center)
            }
            try await check(scope, .beforeHover, refreshed: [back], expected: back, at: exposed)
            try await check(scope, .beforeHover, refreshed: [back], expected: back, at: overlap.center, backFirst: true)
            try await check(scope, .beforeHover, refreshed: [back], expected: back, at: overlap.center, tiny: true)
            try await check(scope, .beforeClick, refreshed: [back], expected: nil, at: overlap.center, toggleDelay: true)
        }
        #expect(!front.isVisible && !lower.isVisible && !host.isVisible)
    }

    @Test("取消或替换后才返回的窗口列表不能覆盖下一轮缓存")
    @MainActor func windowCacheLateRefresh() async throws {
        _ = NSApplication.shared
        let missing = try await SCShareableContent.currentProcess
        let panel = NSPanel(contentRect: CGRect(x: 80, y: 100, width: 12, height: 100),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let old = try await registeredWindows([panel])
        panel.setContentSize(CGSize(width: 180, height: 100))
        let fresh = try await registeredWindows([panel])
        let id = CGWindowID(panel.windowNumber)
        let window = try #require(fresh.windows.first { $0.windowID == id })
        let owner = try #require(window.owningApplication?.processID)
        let current = DisplayCaptureCache.Window(id: id, owner: owner, frame: window.frame,
            layer: window.windowLayer, isOnScreen: true)
        let suite = "modaShot.late.window.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        enum Timing: CaseIterable { case beforeRetry, afterRetry, replaced }
        for timing in Timing.allCases {
            let cache = DisplayCaptureCache()
            cache.snapshot = { _ in [current] }
            cache.readContent = { old }
            var trigger: DisplayCaptureCache.WindowSnapshot?
            func start() async throws -> SCShareableContent {
                try await cache.content(mode: .shot, scope: .area, shortcut: nil, scroll: nil,
                    settings: settings) { trigger = $0 }
            }
            let first = try await start()
            let generation = cache.generation
            var ends = 0
            let prior = SelectionSession(mode: .shot, scope: .window, settings: settings) { _, outcome in
                guard case .dismissed = outcome else { Issue.record("旧会话误交付"); return }
                ends += 1
            }
            try #require(trigger?.needsRefresh == true)
            prior.attach(first, snapshot: trigger)
            // 模拟系统已在处理且不会跟随 Swift 任务取消的请求。
            let (started, signal) = AsyncStream<Void>.makeStream()
            var finish: CheckedContinuation<SCShareableContent, Never>?
            cache.readContent = {
                await withCheckedContinuation { finish = $0; signal.finish() }
            }
            prior.latestContent = {
                defer { signal.finish() }
                return try await cache.latest(for: generation)
            }
            let late = try #require(prior.refreshWindowList())
            for await _ in started { break }
            let release = try #require(finish)
            if timing != .replaced { prior.cancel() }
            if timing == .beforeRetry {
                release.resume(returning: missing)
                await late.value
            }
            var retryReads = 0
            cache.readContent = {
                retryReads += 1
                return fresh
            }
            #expect(try await start() === old)
            #expect(try await cache.latest() === fresh)
            if timing != .beforeRetry {
                release.resume(returning: missing)
                await late.value
            }
            prior.cancel()
            #expect(ends == 1 && prior.isClosed && !panel.isVisible)
            #expect(try await start() === fresh)
            #expect(trigger?.needsRefresh == false)
            #expect(try await cache.latest() == nil)
            #expect(retryReads == 1)
        }
    }

    @Test("等待副屏时，核对遮挡优先于普通确认和收集，编辑后须重新确认")
    @MainActor func pendingPrivacyKeys() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let frame = try makeFrame(width: 640, height: 400, size: CGSize(width: 640, height: 400))
        let suite = "modaShot.pending.privacy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let studio = Studio(defaults: defaults)
        let board = NSPasteboard.withUniqueName()
        let directory = studio.sessionURL
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let settings = studio.settings
        settings.folder = directory
        settings.action = ScreenshotAction(destination: .stay, copies: true, saves: true)
        settings.format = .png
        settings.output.days = 0
        settings.drafts.days = 0
        settings.instantShot = false
        settings.freezeScreen = true
        for keys in ["d\r", "\rd", "dd\r\rb", "bd\r", "db\r", "d\r\u{f703}"] {
            var captures: [(ShotOptions, CaptureSource)] = []
            let picker = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings,
                windowOrder: []) { session, outcome in
                guard let source = outcome.source else { Issue.record("隐私截图交付类型错误"); return }
                captures.append((session.shot, source))
            }
            let view = SelectionView(session: picker, display: display, screen: screen)
            defer { withExtendedLifetime(view) { picker.abandon() } }
            view.colorPasteboard = board
            picker.activate(view)
            picker.simulatePendingSecondaryFreeze()
            try view.dragBox(x: 10)
            try view.press(keys)
            #expect(captures.isEmpty)
            await Task { @MainActor in picker.setFrame(frame, for: display.displayID) }.value
            picker.setFrame(frame, for: display.displayID)
            if keys.hasSuffix("\u{f703}") {
                #expect(captures.isEmpty && !picker.isClosed)
                continue
            }
            let (shot, source) = try #require(captures.first)
            #expect(captures.count == 1 && shot.isPrivate && shot.command == .privacy)
            try #require(source.frozen?.image === frame.image)
            let image = try await source.screenshot()
            let raw = try await ImageActions.encodePNG(Artwork(image)).value
            let initial = board.changeCount
            var writes: [Data?] = []
            try await ClipboardRequest.$didWrite.withValue({ target in
                guard target.name == board.name else { Issue.record("写入目标错误"); return }
                writes.append(target.data(forType: .png))
            }) {
                var presented: PrivacyReview?
                try await studio.completeScreenshot(image, shot: shot, screen: screen, scale: 1, source: source,
                    pasteboard: board, presentReview: { presented = $0 })
                #expect(writes.isEmpty && board.changeCount == initial && studio.history.isEmpty)
                #expect(studio.recall.frame == nil && studio.preview == nil)
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
                let review = try #require(presented)
                let box = CGRect(x: 10, y: 10, width: 60, height: 60)
                review.scanning = false
                review.addMask(box)
                let safe = try PrivacyMask.flattened(image, masks: [PrivacyMask(box: box)])
                let expected = try await ImageActions.encodePNG(Artwork(safe)).value
                review.confirm(save: false)
                review.confirm(save: false)
                await review.exportTask?.value
                #expect(raw != expected && writes == [expected] && board.data(forType: .png) == expected)
                #expect(studio.history.isEmpty && studio.recall.frame == nil)
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            }
        }
    }

    @Test("立即框选在副屏到帧前后按回车均收齐末框，达到上限自动完成一次")
    @MainActor func pendingInstantBatch() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.pending.instant.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.instantShot = true
        let frame = try makeFrame(width: 640, height: 400, size: CGSize(width: 640, height: 400))
        enum Timing: CaseIterable { case early, late, limit, limitEarly, cancelled }
        for timing in Timing.allCases {
            var batches: [[FrozenRegion]] = []
            let picker = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings,
                multiArea: true, windowOrder: []) { _, outcome in
                if case .batch(let regions) = outcome { batches.append(regions) }
            }
            let first = SelectionView(session: picker, display: display, screen: screen)
            let second = SelectionView(session: picker, display: display, screen: screen)
            defer { withExtendedLifetime([first, second]) { picker.abandon() } }
            picker.activate(first)
            picker.setFrame(frame, for: display.displayID)
            let count = timing == .limit || timing == .limitEarly ? FrozenRegion.limit - 1 : 1
            let starts = (0..<count).map { CGFloat(10 + $0 * 20) }
            for x in starts { try first.dragBox(x: x) }
            #expect(picker.collected.map(\.box.minX) == starts)
            picker.activate(second, onClick: true)
            picker.releaseUnusedDisplayFrames(keeping: [])
            picker.simulatePendingSecondaryFreeze()
            try second.dragBox(x: 300)
            if timing != .late && timing != .limit { try second.press("\r\r") }
            #expect(batches.isEmpty)
            if timing == .cancelled {
                picker.cancel()
                picker.resume()
            }
            picker.setFrame(frame, for: display.displayID)
            if timing == .cancelled {
                #expect(batches.isEmpty && picker.collected.map(\.box.minX) == starts)
            }
            if timing == .late || timing == .cancelled { try second.press("\r") }
            picker.setFrame(frame, for: display.displayID)
            #expect(batches.map { $0.map(\.box.minX) } == [starts + [300]])
            #expect(picker.isClosed && picker.frozenDisplayIDs.isEmpty)
        }
    }

    @Test("待确认的区域不能随改框、跨视图往返、撤销恢复或迟到帧交付")
    @MainActor func pendingAreaAndBatch() async throws {
        _ = NSApplication.shared
        let content = try await SCShareableContent.currentProcess
        let screen = try #require(NSScreen.main)
        let display = try #require(content.displays.first { $0.displayID == screen.displayID })
        let suite = "modaShot.pending.area.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        let first = CGRect(x: 10, y: 10, width: 120, height: 90)
        let second = first.offsetBy(dx: 290, dy: 0)
        let canvas = try #require(Artwork.bitmap(640, 400))
        canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 240, height: 400))
        canvas.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        canvas.fill(CGRect(x: 240, y: 0, width: 400, height: 400))
        let frame = FrozenFrame(image: try #require(canvas.makeImage()), size: CGSize(width: 640, height: 400))
        var captures: [CaptureSource] = []
        var batches: [[FrozenRegion]] = []
        var dismissals = 0
        func start(batch: Bool) -> (SelectionSession, SelectionView) {
            let picker = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings,
                multiArea: batch, windowOrder: []) { _, outcome in
                switch outcome {
                case .capture(let source, _): captures.append(source)
                case .dragged: Issue.record("普通确认不应发起拖放")
                case .batch(let regions): batches.append(regions)
                case .dismissed: dismissals += 1
                case .failed: Issue.record("选区交付失败")
                }
            }
            let view = SelectionView(session: picker, display: display, screen: screen)
            picker.activate(view)
            picker.simulatePendingSecondaryFreeze()
            view.selection = first
            picker.updateArea(first)
            return (picker, view)
        }
        let (cancelled, oldView) = start(batch: false)
        cancelled.confirm()
        cancelled.cancel()
        let (area, view) = start(batch: false)
        defer { withExtendedLifetime([oldView, view]) { area.abandon() } }
        area.confirm(action: .clipboard)
        view.selection = second
        area.setFrame(frame, for: display.displayID)
        cancelled.setFrame(frame, for: display.displayID)
        #expect(captures.isEmpty && cancelled.frozenDisplayIDs.isEmpty && dismissals == 1)
        area.confirm(action: .file)
        let result = try #require(captures.first)
        #expect(captures.count == 1 && result.region == second && result.frozen?.image === frame.image)
        let cropped = try await result.screenshot()
        #expect(Smoke.samePixels(cropped, try frame.cropped(to: second)))
        #expect(!Smoke.samePixels(cropped, try frame.cropped(to: first)))

        let (picker, batchView) = start(batch: true)
        defer { withExtendedLifetime(batchView) { picker.abandon() } }
        picker.collect()
        let other = SelectionView(session: picker, display: display, screen: screen)
        picker.activate(other, onClick: true)
        picker.activate(batchView, onClick: true)
        picker.setFrame(frame, for: display.displayID)
        #expect(picker.collected.isEmpty && batchView.selection == first)
        picker.releaseUnusedDisplayFrames(keeping: [])
        picker.collect()
        batchView.selection = second
        picker.setFrame(frame, for: display.displayID)
        #expect(picker.collected.isEmpty)
        picker.releaseUnusedDisplayFrames(keeping: [])
        batchView.selection = first
        picker.collect()
        picker.setFrame(frame, for: display.displayID)
        #expect(picker.collected.map(\.box) == [first])
        picker.releaseUnusedDisplayFrames(keeping: [])
        batchView.selection = second
        picker.updateArea(second)
        picker.confirm()
        picker.cancel()
        picker.resume()
        picker.setFrame(frame, for: display.displayID)
        #expect(batches.isEmpty && picker.collected.count == 1 && dismissals == 2)
        picker.confirm()
        let delivered = try #require(batches.first)
        #expect(batches.count == 1 && delivered.map(\.box) == [first, second])
        #expect(delivered.allSatisfy { $0.frame.image === frame.image })
    }

    @Test("跨屏独窗识别所有显示器的整图，保留对齐的全屏窗口和真实阴影")
    @MainActor func windowDisplayGeometry() async throws {
        let content = try await SCShareableContent.currentProcess
        let display = try #require(content.displays.first)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let first = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let second = CGRect(x: -960, y: -10, width: 960, height: 540)
        let window = CGRect(x: -840, y: 10, width: 900, height: 480)
        #expect(first.intersection(window).width == 60)
        let desktop = try makeFrame(width: 1280, height: 800, size: first.size)
        let other = try makeImage(width: 1920, height: 1080)
        let layout = [WindowDisplay(bounds: first, pixels: first.size, image: desktop.image),
            WindowDisplay(bounds: second, pixels: CGSize(width: 1920, height: 1080), image: other)]
        func source(_ image: CGImage, _ bounds: CGRect) -> CaptureSource {
            let frame = FrozenWindow(id: 1, bounds: bounds, scale: 2, shadow: true, task: Task { image })
            return CaptureSource(filter: filter, region: nil, frozen: desktop, windowFrame: frame, windowDisplays: layout)
        }
        let independent = try makeImage(width: 1920, height: 1080)
        let shadow = try makeImage(width: 1892, height: 1052)
        #expect(try await source(shadow, window).screenshot(shadow: true) === shadow)
        #expect(try await source(independent, second).screenshot(shadow: true) === independent)
        let clear = try makeImage(width: 1892, height: 1052, rgba: (1, 0, 0, 0))
        let opaque = try await source(clear, window).screenshot(shadow: true, transparent: false)
        #expect(NSBitmapImageRep(cgImage: opaque).colorAt(x: 0, y: 0)?.alphaComponent == 1)
        for bad in [source(independent, window), source(independent, second.offsetBy(dx: 1, dy: 0)), source(other, second)] {
            await #expect(throws: ShotError.self) { _ = try await bad.screenshot(shadow: true) }
            await #expect(throws: ShotError.self) { _ = try await bad.screenshot(shadow: true, transparent: false) }
        }
    }

    @Test("跨屏确认按完整窗口和触发倍率取图，拒绝整屏、错误窗口和失败的冻结任务")
    @MainActor func spanningWindowRetainsTriggerFrame() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let panel = NSPanel(contentRect: CGRect(x: 96, y: 92, width: 240, height: 140),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false, screen: screen)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.orderFrontRegardless()
        defer { panel.close() }
        let snapshot = try await WindowFixtureSnapshot([panel])
        let window = try #require(snapshot.content.windows.first { $0.windowID == panel.windowNumber })
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let bounds = CGRect(x: -180, y: 20, width: 240, height: 140)
        let display = try makeFrame(width: 640, height: 400, size: CGSize(width: 640, height: 400))
        let visible = bounds.intersection(CGRect(origin: .zero, size: display.size))
        #expect(visible.width == 60)
        let plain = try makeImage(width: 480, height: 280)
        let padded = try makeImage(width: 572, height: 372)
        let actual = try #require(snapshot.content.displays.first { $0.displayID == screen.displayID })
        var recording: CaptureSource?
        let suite = "modaShot.span.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = true
        let picker = SelectionSession(mode: .shot, scope: .window, content: snapshot.content,
            settings: settings, windowOrder: snapshot.order) { _, outcome in recording = outcome.source }
        let view = SelectionView(session: picker, display: actual, screen: screen)
        picker.activate(view)
        view.hovered = window
        picker.prepareWindowFrame(for: window)
        picker.selectCaptureMode(.video)
        picker.confirm()
        #expect(recording?.filter.style == .window && recording?.windowFrame == nil)

        func source(_ image: CGImage?, shadow: Bool, id: CGWindowID? = nil) -> CaptureSource {
            let frame = FrozenWindow(id: id ?? window.windowID, bounds: bounds, scale: 2, shadow: shadow,
                task: Task { image })
            return CaptureSource(filter: filter, region: nil, frozen: display, windowFrame: frame,
                windowBounds: visible, window: window)
        }
        let original = source(plain, shadow: false)
        let withShadow = source(padded, shadow: true)
        panel.setContentSize(CGSize(width: 180, height: 90))
        panel.backgroundColor = .blue
        #expect(original.screenshotScale == 2 && display.pixelScale.width == 1)
        #expect(try await original.screenshot() === plain)
        panel.orderOut(nil)
        #expect(try await original.screenshot() === plain)
        #expect(try await withShadow.screenshot(shadow: true) === padded)
        let desktop = try makeImage(width: 640, height: 400)
        await #expect(throws: ShotError.self) { _ = try await source(desktop, shadow: true).screenshot(shadow: true) }
        await #expect(throws: ShotError.self) { _ = try await source(display.image, shadow: true).screenshot(shadow: true) }
        await #expect(throws: ShotError.self) { _ = try await source(padded, shadow: false).screenshot() }
        await #expect(throws: ShotError.self) { _ = try await source(plain, shadow: false, id: 0).screenshot() }
        await #expect(throws: ShotError.self) { _ = try await source(nil, shadow: false).screenshot() }
        var missing = original
        missing.window = nil
        await #expect(throws: ShotError.self) { _ = try await missing.screenshot(shadow: true) }
        let small = FrozenWindow(id: 1, bounds: CGRect(x: -30, y: -80, width: 32, height: 32), scale: 1,
            shadow: true, task: Task { nil })
        #expect(small.accepts(try makeImage(width: 78, height: 78), display: display))
        #expect(!small.accepts(plain, display: display))
    }

    @Test("Cross-screen window hit testing still uses display coordinates")
    @MainActor func crossScreenWindowHitTesting() async throws {
        _ = NSApplication.shared
        let screens = NSScreen.screens
        try #require(!screens.isEmpty)
        let suite = "modaShot.p0.freeze.hit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)

        for screen in screens {
            let frame = screen.frame
            let window = NSWindow(
                contentRect: CGRect(x: 60, y: 80, width: 220, height: 140),
                styleMask: [.titled, .closable], backing: .buffered, defer: false, screen: screen)
            let popup = NSPanel(
                contentRect: CGRect(x: 210, y: 100, width: 60, height: 80),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false, screen: screen)
            popup.level = .popUpMenu
            // 与另一个套件的悬停窗口一样，覆盖测试窗中心。即使它在最前面，也不能混进场景快照。
            let other = NSWindow(
                contentRect: CGRect(x: 100, y: 100, width: 120, height: 80),
                styleMask: [.titled], backing: .buffered, defer: false, screen: screen)
            other.level = .floating
            let fixtures = [window, popup, other]
            for fixture in fixtures {
                fixture.isReleasedWhenClosed = false
                fixture.animationBehavior = .none
                fixture.ignoresMouseEvents = true
                fixture.orderFrontRegardless()
            }
            defer { for fixture in fixtures { fixture.close() } }

            let snapshot = try await WindowFixtureSnapshot(fixtures)
            let display = try #require(snapshot.content.displays.first { $0.displayID == screen.displayID })
            let center = window.frame.center
            try #require(frame.contains(center))
            let otherID = CGWindowID(other.windowNumber)
            let all = SelectionSession(mode: .shot, scope: .window, content: snapshot.content,
                settings: settings, windowOrder: snapshot.order) { _, _ in }
            defer { all.abandon() }
            #expect(all.window(atNSPoint: center)?.windowID == otherID)

            let scoped = try await WindowFixtureSnapshot([window, popup])
            #expect(scoped.order == [CGWindowID(popup.windowNumber), CGWindowID(window.windowNumber)])
            let session = SelectionSession(mode: .shot, scope: .window, content: scoped.content,
                settings: settings, windowOrder: scoped.order) { _, _ in }
            defer { session.abandon() }
            let hit = try #require(session.window(atNSPoint: center))
            #expect(hit.windowID == CGWindowID(window.windowNumber))
            #expect(session.cocoaRect(for: hit.frame, on: screen, display: display) == window.frame)
            #expect(window.frame.contains(popup.frame.center))
            #expect(session.window(atNSPoint: popup.frame.center)?.windowID == CGWindowID(popup.windowNumber))
            #expect(session.window(atNSPoint: CGPoint(x: frame.minX + 12, y: frame.minY + 12)) == nil)
            #expect(session.externalWindow(in: CGRect(origin: .zero, size: frame.size), on: display) == nil)

            session.mode = .video
            #expect(session.window(atNSPoint: center) == nil)
            #expect(session.window(atNSPoint: popup.frame.center) == nil)
            session.mode = .shot
            session.shot.scroll = .down
            #expect(session.window(atNSPoint: center) == nil)
            #expect(session.window(atNSPoint: popup.frame.center) == nil)
        }
    }

    @Test("Display coordinates round-trip across the left and upper seams without pixel scaling")
    func displayCoordinatesAtSeams() {
        let left = SelectionCoordinates(
            screen: CGRect(x: -1280, y: -160, width: 1280, height: 1024),
            display: CGRect(x: -1280, y: 216, width: 1280, height: 1024))
        let above = SelectionCoordinates(
            screen: CGRect(x: 320, y: 1080, width: 1440, height: 900),
            display: CGRect(x: 320, y: -900, width: 1440, height: 900))
        let primary = SelectionCoordinates(
            screen: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            display: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let spanning = CGRect(x: -50, y: 300, width: 80, height: 50)
        #expect(left.cocoaRect(spanning) == CGRect(x: -50, y: 730, width: 80, height: 50))
        #expect(left.cocoaRect(spanning) == primary.cocoaRect(spanning))
        #expect(left.capturePoint(CGPoint(x: -0.5, y: 750)) == CGPoint(x: -0.5, y: 330))
        #expect(primary.capturePoint(CGPoint(x: 0, y: 750)) == CGPoint(x: 0, y: 330))

        let upper = CGRect(x: 330, y: -894, width: 40, height: 24)
        let cocoa = above.cocoaRect(upper)
        #expect(cocoa == CGRect(x: 330, y: 1950, width: 40, height: 24))
        #expect(above.capturePoint(cocoa.center) == upper.center)
        #expect(above.capturePoint(CGPoint(x: 330, y: 1080.5)) == CGPoint(x: 330, y: -0.5))
        #expect(primary.capturePoint(CGPoint(x: 330, y: 1079.5)) == CGPoint(x: 330, y: 0.5))
    }

    @Test("CaptureRecall keeps one display frame and releases it on timeout, clear, or replacement")
    @MainActor func captureRecallReleasesSingleDisplayFrame() async throws {
        let suite = "modaShot.p0.freeze.recall.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = ScreenshotSettings(defaults: defaults)
        let recall = CaptureRecall(settings: prefs)
        let first = try makeFrame(width: 120, height: 80, size: CGSize(width: 60, height: 40))
        let second = try makeFrame(width: 90, height: 60, size: CGSize(width: 90, height: 60))
        let region = CGRect(x: 10, y: 6, width: 20, height: 12)
        let firstID = UUID()
        recall.keep(first, region: region, for: firstID)
        #expect(recall.frame?.image === first.image)
        #expect(recall.id == firstID)
        #expect(recall.origin == CGPoint(x: 20, y: 12))

        let secondID = UUID()
        recall.keep(second, region: CGRect(x: 4, y: 5, width: 10, height: 8), for: secondID)
        #expect(recall.frame?.image === second.image)
        #expect(recall.frame?.image !== first.image)
        #expect(recall.id == secondID)

        recall.keep(first, region: region, for: firstID, lifetime: .milliseconds(20))
        for _ in 0..<40 where recall.frame != nil || recall.id != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(recall.frame == nil && recall.id == nil && recall.origin == .zero)

        recall.keep(second, region: region, for: secondID)
        recall.clear()
        #expect(recall.frame == nil && recall.id == nil && recall.origin == .zero)
    }
}
