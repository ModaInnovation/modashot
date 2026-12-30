import AppKit
import Carbon.HIToolbox
import Combine
import ModaDesign
import ModaDiagnostics
import ModaPermissions
import ScreenCaptureKit
import SwiftUI

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    static var pointerDisplay: NSScreen? { screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? main }
}

struct ShotOptions {
    var action: ScreenshotAction
    var includeCursor: Bool
    var hideDesktopIcons: Bool
    var folder: URL?
    var scroll: ScrollAxis?
    var isPrivate = false
    var sourceApp: String?
    var targetPID: pid_t?
    var windowShadow = true
    var windowClear = true
    var annotations: Edits?
    var command: SelectionCommand?
}

final class SelectionPanel: NSPanel {
    weak var selectionView: SelectionView?
    var hostScreen: NSScreen?
    private var frozenImageView: NSView?

    override var canBecomeKey: Bool { true }
    // 后台脚本拉起的应用会抢走键盘，Esc 和标注快捷键随之失效。面板不激活本应用，取回键盘不影响对方运行。
    override func resignKey() {
        super.resignKey()
        selectionView?.session?.reclaimKeyboard()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !(firstResponder is NSTextView), let view = selectionView,
            view.handleCommand(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    func installPreview(_ frame: FrozenFrame?) {
        guard let frozenImageView else { return }
        guard let frame else {
            frozenImageView.layer?.contents = nil
            frozenImageView.isHidden = true
            return
        }
        frozenImageView.layer?.contents = frame.image
        frozenImageView.isHidden = false
    }

    func installContent(selectionView: SelectionView, preview: NSView) {
        self.selectionView = selectionView
        frozenImageView = preview
        let root = NSView(frame: selectionView.bounds)
        root.autoresizingMask = [.width, .height]
        preview.frame = root.bounds
        preview.autoresizingMask = [.width, .height]
        preview.wantsLayer = true
        preview.layer?.contentsGravity = .resize
        preview.layer?.isGeometryFlipped = true
        preview.layer?.contentsScale = selectionView.screen.backingScaleFactor
        preview.isHidden = true
        root.addSubview(preview)
        selectionView.frame = root.bounds
        selectionView.autoresizingMask = [.width, .height]
        root.addSubview(selectionView)
        contentView = root
    }

    func installPlaceholder(on screen: NSScreen) {
        hostScreen = screen
        selectionView = nil
        frozenImageView = nil
        let dim = LaunchDimView(frame: CGRect(origin: .zero, size: screen.frame.size))
        dim.autoresizingMask = [.width, .height]
        contentView = dim
    }
}

// 快捷键按下后立刻铺上的暗色遮罩，不依赖 SCShareableContent 或冻结帧。
final class LaunchDimView: NSView {
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsFormat = .RGBA8Uint
    }
    required init?(coder: NSCoder) { nil }
    override func draw(_ dirtyRect: NSRect) {
        selectionDim.setFill()
        bounds.fill()
    }
}

// 多显示器冻结：指针屏优先，交互与其余屏幕的整屏抓取解耦。
enum DisplayFreezeLifecycle {
    static func orderedDisplayIDs(
        _ displayIDs: [CGDirectDisplayID], pointerDisplayID: CGDirectDisplayID?
    ) -> [CGDirectDisplayID] {
        guard let pointerDisplayID, displayIDs.contains(pointerDisplayID) else { return displayIDs }
        return [pointerDisplayID] + displayIDs.filter { $0 != pointerDisplayID }
    }

    // 指针屏尚未就绪时，未取到帧的面板先不接管鼠标，避免截图前悬停状态变化。
    // 指针屏可交互后，副屏即使还在占位等待，也要接住鼠标，避免点穿到底层应用。
    static func panelIgnoresMouseEvents(freezingPointer: Bool, displayHasFrame: Bool) -> Bool {
        freezingPointer && !displayHasFrame
    }

    static func unusedDisplayIDs(
        stored: Set<CGDirectDisplayID>, keeping: Set<CGDirectDisplayID>
    ) -> Set<CGDirectDisplayID> {
        stored.subtracting(keeping)
    }
}

@MainActor
private final class FreezeReadyGate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func wait() async throws {
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func succeed() { finish(.success(())) }

    func fail(_ error: Error) { finish(.failure(error)) }

    private func finish(_ result: Result<Void, Error>) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(with: result)
        continuation = nil
    }
}

// 按下快捷键时直接用上次的窗口列表，选区显示后再补取最新的。每次仍从屏幕取新帧。
@MainActor
final class DisplayCaptureCache {
    struct Window: Equatable, Sendable {
        let id: CGWindowID
        let owner: pid_t
        let frame: CGRect
        let layer: Int
        var isOnScreen: Bool? = nil

        func matches(_ window: SCWindow) -> Bool {
            id == window.windowID && owner == window.owningApplication?.processID
                && frame == window.frame && layer == window.windowLayer
        }
    }

    // 冻结时按触发范围命中，即使还没有相应的 SCWindow，也不能穿透到下层。
    struct WindowTarget {
        let id: CGWindowID
        let frame: CGRect
        let window: SCWindow?

        init(_ window: SCWindow) {
            id = window.windowID
            frame = window.frame
            self.window = window
        }
        init(_ trigger: Window, cached: SCWindow?) {
            id = trigger.id
            frame = trigger.frame
            window = cached?.owningApplication?.processID == trigger.owner ? cached : nil
        }
    }

    // 触发时在指针外的窗口，也可能在最新列表到达前被移入或通过 Tab 选中。
    struct WindowSnapshot {
        let order: [CGWindowID]
        let targets: [WindowTarget]
        let changes: [CGWindowID: Window]
        var needsRefresh: Bool { targets.contains { changes[$0.id] != nil } }

        @MainActor init(_ cached: SCShareableContent, current: [Window]) {
            order = current.map(\.id)
            let byID = Dictionary(uniqueKeysWithValues: cached.windows.map { ($0.windowID, $0) })
            var changed: [CGWindowID: Window] = [:]
            // 层序、范围和可选性以触发快照为准。旧列表只提供匹配的独窗对象和应用身份。
            targets = current.compactMap { now in
                let old = byID[now.id]
                let app = old?.owningApplication
                let sameOwner = app?.processID == now.owner
                if old.map(now.matches) != true { changed[now.id] = now }
                guard now.isOnScreen ?? (sameOwner ? old?.isOnScreen : nil) ?? true else { return nil }
                var bundle = sameOwner ? app?.bundleIdentifier : nil
                if bundle == nil, now.layer == CGWindowLevelForKey(.dockWindow) {
                    bundle = cached.applications.first { $0.processID == now.owner }?.bundleIdentifier
                        ?? NSRunningApplication(processIdentifier: now.owner)?.bundleIdentifier
                }
                guard SelectionSession.isSelectable(layer: now.layer, bundleID: bundle, frame: now.frame) else { return nil }
                return WindowTarget(now, cached: old)
            }
            changes = changed
        }

        func needsWindowRefresh(at point: CGPoint) -> Bool {
            guard let first = targets.first(where: { $0.frame.contains(point) }) else { return false }
            return changes[first.id] != nil
        }
        @MainActor func needsPointerRefresh(_ cached: SCShareableContent) -> Bool {
            guard let screen = NSScreen.pointerDisplay,
                let display = cached.displays.first(where: { $0.displayID == screen.displayID }) else { return false }
            let coordinates = SelectionCoordinates(screen: screen.frame, display: display.frame)
            return needsWindowRefresh(at: coordinates.capturePoint(NSEvent.mouseLocation))
        }
    }
    // 本进程在系统列表中的身份，用来把选区遮罩排除在截图之外。没有窗口时系统不列出本进程，需要提前取得。
    private(set) static var ownApp: SCRunningApplication?
    // 查询一次权限要十几毫秒。授权后不会在运行中失效，只有截图失败时才需重新确认。
    private static var authorized = false
    static func checkAccess(again: Bool = false) -> Bool {
        if again || !authorized { authorized = ScreenCaptureAccess.preflight() }
        return authorized
    }
    private var cached: SCShareableContent?
    private var windows: [Window] = []
    // 取列表时已存在、但系统没有列出的自有窗口，例如由系统代管的菜单栏图标。
    private var unlisted: Set<CGWindowID> = []
    private var stale = false
    private var preheat: Task<SCShareableContent, Error>?
    private(set) var generation = 0
    private static var identifying: Task<Void, Never>?

    func clear() {
        generation += 1
        preheat?.cancel()
        preheat = nil
        cached = nil
        windows.removeAll()
        unlisted.removeAll()
    }
    func warm(settings: ScreenshotSettings) {
        // 身份识别与冻结开关无关：第一次快捷键前就要能从截图里排除本进程。
        Task { await Self.identify() }
        guard settings.freezeScreen, Self.checkAccess(), cached == nil, preheat == nil else { return }
        let token = generation
        Task {
            await Self.identify()
            guard generation == token else { return }
            guard let content = try? await content(mode: .shot, scope: .area, shortcut: nil, scroll: nil,
                settings: settings, prewarming: true),
                let screen = NSScreen.main, let display = content.displays.first(where: { $0.displayID == screen.displayID })
            else { return }
            // 提前加载工具条用到的界面框架和图标，第一次截图时不再停顿。
            let session = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings) { _, _ in }
            let view = SelectionView(session: session, display: display, screen: screen)
            view.showBar()
            view.bar?.layoutSubtreeIfNeeded()
        }
    }
    static func identify() async {
        if ownApp != nil { return }
        if let identifying {
            await identifying.value
            return
        }
        let task = Task { @MainActor in
            await resolveOwnApp()
        }
        identifying = task
        await task.value
        identifying = nil
    }
    private static func resolveOwnApp() async {
        guard ownApp == nil else { return }
        // 从不显示的窗口也足以让系统列出本进程，取到后即可关闭。失败时再试一次，避免首张截图认不出自己。
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(40)) }
            let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let pid = ProcessInfo.processInfo.processIdentifier
            ownApp = try? await SCShareableContent.currentProcess.applications.first { $0.processID == pid }
            if ownApp != nil { return }
        }
    }
    nonisolated static func windowSnapshot(
        excluding: Set<CGWindowID> = [], from visible: [[String: Any]] = SelectionSession.visibleWindows()
    ) -> [Window] {
        visible.compactMap { info in
            guard let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                let rect = CGRect(dictionaryRepresentation: bounds),
                let layer = info[kCGWindowLayer as String] as? Int,
                !excluding.contains(id) else { return nil }
            return Window(id: id, owner: owner, frame: rect, layer: layer,
                isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool)
        }
    }
    var snapshot: @MainActor (Set<CGWindowID>) async -> [Window] = { excluding in
        await Task.detached(priority: .userInitiated) {
            DisplayCaptureCache.windowSnapshot(excluding: excluding)
        }.value
    }
    var readContent: @MainActor () async throws -> SCShareableContent = {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }
    // 自有的贴图和预览窗要留在截图里，过滤器必须认得它们，否则只能等最新列表。
    private func covers(_ current: [Window], _ content: SCShareableContent) -> Bool {
        let known = Set(content.windows.map(\.windowID)).union(unlisted)
        let pid = ProcessInfo.processInfo.processIdentifier
        return current.allSatisfy { $0.owner != pid || known.contains($0.id) }
    }

    func content(mode: Mode, scope: Scope, shortcut: Shortcut?, scroll: ScrollAxis?,
        settings: ScreenshotSettings, excluding: Set<CGWindowID> = [], prewarming: Bool = false,
        onSnapshot: (WindowSnapshot) -> Void = { _ in }) async throws -> SCShareableContent {
        let plan = settings.plan(shortcut)
        let reusable = mode == .shot && scroll == nil && shortcut != .repeatArea
            && shortcut != .privateShot && (plan?.freeze ?? settings.freezeScreen)
            // 桌面图标是否排除只影响过滤器，不影响 shareable content 本身。
        guard reusable else { return try await readContent() }
        // 启动时没有取到身份的，下次截图就能用上。
        if Self.ownApp == nil { Task { await Self.identify() } }
        try Task.checkCancellation()
        generation += 1
        let token = generation
        let current = await snapshot(excluding)
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
        if let cached, !current.isEmpty, covers(current, cached) {
            let snapshot = WindowSnapshot(cached, current: current)
            if scope != .window || !snapshot.needsPointerRefresh(cached) {
                stale = current != windows || snapshot.needsRefresh
                onSnapshot(snapshot)
                return cached
            }
        }
        // 只共享预热请求。上一次截图的取窗或刷新即使还在执行，也不能作为本次结果。
        if scope == .window {
            preheat?.cancel()
            preheat = nil
        }
        if prewarming { preheat = Task { try await readContent() } }
        let content: SCShareableContent
        if let request = preheat {
            defer { if preheat == request { preheat = nil } }
            content = try await request.value
        } else {
            content = try await readContent()
        }
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        store(content, current: current)
        let trigger = WindowSnapshot(content, current: current)
        stale = trigger.needsRefresh
        onSnapshot(trigger)
        return content
    }
    // 窗口有变化时返回最新列表，没有变化时返回空。
    func latest(excluding: Set<CGWindowID> = [], for token: Int? = nil) async throws -> SCShareableContent? {
        let token = token ?? generation
        try Task.checkCancellation()
        guard generation == token, stale else { return nil }
        let current = await snapshot(excluding)
        try Task.checkCancellation()
        guard generation == token else { return nil }
        let content = try await readContent()
        try Task.checkCancellation()
        guard generation == token else { return nil }
        store(content, current: current)
        return content
    }
    private func store(_ content: SCShareableContent, current: [Window]) {
        guard !current.isEmpty, !content.displays.isEmpty else { return }
        cached = content
        windows = current
        stale = false
        let pid = ProcessInfo.processInfo.processIdentifier
        let listed = Set(content.windows.map(\.windowID))
        unlisted = Set(current.filter { $0.owner == pid && !listed.contains($0.id) }.map(\.id))
    }
}

enum CapturePhase: Equatable {
    case idle
    case picking
    case reviewing
    case scrolling
    case recording

    func canTransition(to next: CapturePhase) -> Bool {
        if self == next { return true }
        switch self {
        case .idle:
            return next == .picking
        case .picking:
            return next == .idle || next == .reviewing || next == .scrolling || next == .recording
        case .reviewing:
            return next == .idle || next == .picking || next == .scrolling || next == .recording
        case .scrolling:
            return next == .idle || next == .picking
        case .recording:
            return next == .idle || next == .picking
        }
    }
}

// 两套全局坐标都以点为单位。只在配对的显示器内翻转纵轴，副屏原点可以为负。
struct SelectionCoordinates {
    let screen: CGRect
    let display: CGRect

    func capturePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: display.minX + (point.x - screen.minX), y: display.minY + (screen.maxY - point.y))
    }

    func cocoaRect(_ rect: CGRect) -> CGRect {
        CGRect(
            x: screen.minX + (rect.minX - display.minX),
            y: screen.maxY - (rect.maxY - display.minY),
            width: rect.width, height: rect.height)
    }
}

@MainActor
final class SelectionSession: ObservableObject {
    let diagnosticID = UUID()
    var trace: DiagnosticSession?

    func recordSelectionEvent(_ event: StaticString, notice: NSWindow? = nil, since start: DispatchTime? = nil) {
        guard let trace else { return }
        var fields = DiagnosticEnvironment.windowFields(for: active?.window, prompt: notice)
        fields["mode"] = mode.diagnosticKey
        fields["scope"] = scope.diagnosticKey
        fields["panels"] = String(visiblePanelCount)
        fields["freezePending"] = String(freezeCapturePending)
        fields["frozenDisplays"] = String(frames.count)
        fields["annotating"] = String(annotating)
        fields["hasMarks"] = String(hasAnnotations)
        trace.record(event, fields: fields, since: start)
    }

    @Published private(set) var phase: CapturePhase = .picking
    private var scrollConfirmation: NSAlert?
    @Published var mode: Mode {
        didSet {
            if mode != oldValue {
                if mode.isMovie { onLiveCapture?() }
                syncPhase()
                refreshFrames()
            }
        }
    }
    @Published var scope: Scope {
        didSet {
            if scope != oldValue {
                pendingAction = nil
                syncPhase()
            }
        }
    }
    @Published var delay = 0 {
        didSet {
            // 倒计时时只使用实时画面，切回冻结仍可消费原来的独窗首帧。
            refreshFrames()
        }
    }
    @Published var shot: ShotOptions {
        didSet {
            pendingAction = nil
            let filterChanged = oldValue.includeCursor != shot.includeCursor || oldValue.hideDesktopIcons != shot.hideDesktopIcons
            let windowCaptureChanged = oldValue.windowShadow != shot.windowShadow || oldValue.windowClear != shot.windowClear
            if oldValue.scroll != shot.scroll { syncPhase() }
            if filterChanged || oldValue.scroll != shot.scroll || windowCaptureChanged {
                if oldValue.scroll == nil && shot.scroll != nil { onLiveCapture?() }
                clearWindowFrames()
                refreshFrames(invalidate: filterChanged)
            }
        }
    }
    let choices: [ScreenshotAction]
    let instantShot: Bool
    let quickCommand: SelectionCommand?
    let allowsRecording: Bool
    @Published private(set) var multiArea: Bool
    @Published private(set) var collected: [FrozenRegion] = []
    var canCollect: Bool { canInspect && quickCommand == nil && collected.count < FrozenRegion.limit }
    var batchCount: Int { collected.count + (hasArea ? 1 : 0) }
    let settings: ScreenshotSettings
    @Published private(set) var inlineEditor: EditorModel? {
        didSet { observeInlineEditor() }
    }
    @Published private(set) var hasArea = false {
        didSet {
            if hasArea != oldValue { syncPhase() }
        }
    }
    @Published private(set) var hasHoveredWindow = false
    enum AnnotationPanel { case hidden, quick, allTools }
    @Published private(set) var annotationPanel: AnnotationPanel = .hidden
    var annotating: Bool { annotationPanel != .hidden }
    fileprivate var quickOptionsBelow: Bool { active?.fitsOptionsBelow == true }
    @Published private(set) var hasAnnotations = false
    private var editorEdits: AnyCancellable?
    private(set) var freezeTaskCount = 0
    var canInspect: Bool { scope == .area && freezes && !shot.isPrivate }
    @Published var inspecting = false {
        didSet {
            guard inspecting != oldValue else { return }
            active?.updateLoupe()
            active?.needsDisplay = true
        }
    }
    var reviewing: Bool { phase == .reviewing }

    @discardableResult
    func transition(to next: CapturePhase) -> Bool {
        guard phase.canTransition(to: next) else { return false }
        if phase != next { phase = next }
        return true
    }

    private func syncPhase() {
        if closed {
            transition(to: .idle)
        } else if hasArea && scope == .area && mode == .shot && shot.scroll == nil {
            transition(to: .reviewing)
        } else if phase == .reviewing || phase == .idle {
            transition(to: .picking)
        }
    }
    var canQuickWindowAction: Bool {
        scope == .window && mode == .shot && shot.scroll == nil && !shot.isPrivate && !multiArea
            && quickCommand == nil && active?.target != nil
    }
    func syncHoveredWindow() {
        let next = active?.target != nil
        if next != hasHoveredWindow { hasHoveredWindow = next }
    }

    func updateArea(_ rect: CGRect) {
        let valid = rect.width >= 4 && rect.height >= 4
        if valid != hasArea { hasArea = valid }
        updateEditor()
    }
    private func updateEditor() {
        guard let active else { return }
        if !reviewing || shot.isPrivate {
            detachEditor()
            return
        }
        if let inlineEditor {
            inlineEditor.canvas?.frame = active.selection
            return
        }
        if let model = active.draftEditor {
            inlineEditor = model
            active.installEditor(model)
            return
        }
        let scale = active.screen.backingScaleFactor
        // 编辑器只持有透明底图，马赛克绘制时从当前冻结帧采样。
        guard let image = Artwork.bitmap(1, 1)?.makeImage() else { return }
        var art = Artwork(image)
        art.edits.annotationUnit = scale
        let model = EditorModel(art, name: "", settings: settings) { _ in }
        model.tool = .select
        model.sourceScale = scale
        active.draftEditor = model
        inlineEditor = model
        active.installEditor(model)
    }
    private func observeInlineEditor() {
        editorEdits = nil
        guard let inlineEditor else {
            if hasAnnotations { hasAnnotations = false }
            return
        }
        hasAnnotations = !inlineEditor.edits.marks.isEmpty
        editorEdits = inlineEditor.$edits
            .sink { [weak self] edits in
                guard let self else { return }
                self.pendingAction = nil
                let hasMarks = !edits.marks.isEmpty
                if self.hasAnnotations != hasMarks {
                    self.hasAnnotations = hasMarks
                    if hasMarks { self.recordSelectionEvent("annotated") }
                }
            }
    }

    func toggleQuickTool(_ tool: DrawingTool) {
        let close = annotationPanel == .quick && inlineEditor?.tool == tool
        setAnnotating(!close, tool: tool)
    }

    func toggleAnnotationTools() {
        setAnnotating(annotationPanel != .allTools)
    }

    func setAnnotating(_ active: Bool, tool: DrawingTool? = nil, pickDefaultTool: Bool = true) {
        if active {
            guard reviewing, !shot.isPrivate else { return }
            let wasAnnotating = annotating
            if let tool, tool != .crop {
                annotationPanel = multiArea ? .allTools : .quick
                if inlineEditor?.tool != tool { inlineEditor?.choose(tool) }
            } else {
                annotationPanel = .allTools
                if !wasAnnotating, pickDefaultTool, let model = inlineEditor, model.tool == .select {
                    let initial = settings.firstTool == .crop || settings.firstTool == .select ? .arrow : settings.firstTool
                    model.choose(initial)
                }
            }
        } else {
            guard annotating else { return }
            inlineEditor?.canvas?.finishEditing()
            if let model = inlineEditor, model.tool != .select || model.selection != nil {
                model.choose(.select)
            }
            annotationPanel = .hidden
        }
    }

    func selectCaptureMode(_ newMode: Mode, scroll: ScrollAxis? = nil) {
        guard allowsRecording || !newMode.isMovie else { return }
        if annotating { setAnnotating(false) }
        if scroll != nil && scope != .area {
            select(.area)
        }
        // 先写目标实时/长图状态再切 mode，避免录制与长图互切时多余创建并取消冻结帧任务。
        if newMode == .shot {
            shot.scroll = scroll
            mode = newMode
        } else {
            mode = newMode
            shot.scroll = nil
        }
    }

    func startScroll(_ axis: ScrollAxis = .down) {
        guard !closed, !suspended, scrollConfirmation == nil, !multiArea, !shot.isPrivate,
            let view = active, scope == .area,
            view.selection.width >= 4, view.selection.height >= 4 else { return }
        guard hasAnnotations else {
            beginScroll(axis, in: view)
            return
        }
        // runModal 会把确认框降到全屏遮罩下方。把它挂在选区所在的面板上，随面板一起显示和关闭。
        guard let panel = view.window else { return }
        pendingAction = nil
        let alert = NSAlert()
        alert.messageText = tr("清空当前标注并开始滚动长图？")
        alert.informativeText = tr("选区上的内联标注在滚动长图中无法保留。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: tr("继续滚动"))
        alert.addButton(withTitle: tr("取消")).keyEquivalent = "\u{1b}"
        scrollConfirmation = alert
        let requested = DispatchTime.now()
        recordSelectionEvent("scroll_prompt_requested")
        alert.beginSheetModal(for: panel) { [weak self, weak alert] response in
            // AppKit 回调时确认框仍挂在父窗口上，等它拆下后再关闭遮罩或取回键盘。
            DispatchQueue.main.async {
                guard let self, let alert, self.scrollConfirmation === alert else { return }
                self.scrollConfirmation = nil
                if response == .alertFirstButtonReturn {
                    self.recordSelectionEvent("scroll_prompt_confirmed", since: requested)
                    self.beginScroll(axis, in: view)
                } else {
                    view.window?.makeKey()
                    self.recordSelectionEvent("scroll_prompt_cancelled", since: requested)
                }
            }
        }
        recordSelectionEvent("scroll_prompt_shown", since: requested)
    }

    private func dismissScrollConfirmation() {
        guard let sheet = scrollConfirmation?.window else { return }
        recordSelectionEvent("scroll_prompt_dismissed")
        scrollConfirmation = nil
        sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
    }

    private func beginScroll(_ axis: ScrollAxis, in view: SelectionView) {
        annotationPanel = .hidden
        inspecting = false
        inlineEditor?.canvas?.finishEditing(cancel: true)
        detachEditor()
        view.draftEditor = nil
        shot.annotations = nil
        shot.command = nil
        onLiveCapture?()
        shot.scroll = axis
        if mode != .shot { mode = .shot }
        transition(to: .scrolling)
        confirm()
    }

    private func detachEditor() {
        if annotating { annotationPanel = .hidden }
        guard let inlineEditor else { return }
        inlineEditor.canvas?.finishEditing()
        active?.installEditor(nil)
        self.inlineEditor = nil
    }
    private let freezeScreen: Bool
    private var frames: [CGDirectDisplayID: FrozenFrame] = [:]
    private var triggerContent: SCShareableContent?
    private var captureContent: SCShareableContent? { freezes ? triggerContent : content }
    private var displays: [SCDisplay] { captureContent?.displays ?? [] }
    private static func layout(_ displays: [SCDisplay]) -> [CGDirectDisplayID: WindowDisplay] {
        Dictionary(uniqueKeysWithValues: displays.map { display in
            let scale = CGFloat(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
            let (width, height) = CaptureSource.pixels(display.frame.size, scale: scale, limit: nil)
            return (display.displayID, WindowDisplay(bounds: display.frame, pixels: CGSize(width: width, height: height)))
        })
    }
    private lazy var windowLayout = Self.layout(triggerContent?.displays ?? [])
    private var windowDisplays: [WindowDisplay] {
        let layout = freezes ? windowLayout : Self.layout(displays)
        return layout.map { id, display in
            var display = display
            display.image = frames[id]?.image
            return display
        }
    }
    // 到帧前最多保留一次明确操作。切换目标、修改选区或挂起后必须重新确认，往返也不能恢复旧操作。
    private enum PendingAction {
        case confirm(ScreenshotAction?, SelectionCommand?, Bool?)
        case collect(finish: Bool)
        case drag((ScreenshotDrag) throws -> Void)
    }
    private var pendingAction: PendingAction?
    private func enqueue(_ action: PendingAction) {
        // 同一选区的隐私核对优先。立即框选的松手和回车则要按顺序收框、完成。
        switch (pendingAction, action) {
        case (.confirm(_, .privacy, _), _): return
        case (.collect, .confirm(nil, nil, _)), (.confirm(nil, nil, _), .collect):
            pendingAction = .collect(finish: true)
        case (.collect, .collect): return
        default: pendingAction = action
        }
    }
    private func consumePendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .collect(let finish):
            collect()
            if finish { finishBatch() }
        case let .confirm(destination, command, shadow):
            confirm(action: destination, command: command, windowShadow: shadow)
        case .drag(let begin):
            dragSelection(begin)
        }
    }
    fileprivate func selectionChanged(in view: SelectionView) {
        if view === active { pendingAction = nil }
    }
    private var pointerFreezeGate: FreezeReadyGate?
    // 窗口模式按窗口 ID 缓存独立窗口帧，保留透明／阴影导出语义。
    // 切换悬停窗口时取消前一个任务，避免确认消费其他窗口或过期帧。
    private var windowFrames: [CGWindowID: FrozenWindow] = [:]
    var captureWindow = SelectionSession.freezeWindow
    private var suppressWindowFrameRefresh = false
    private(set) var refresh: Task<Void, Never>?
    // 遮罩已显示、触发时的画面还没取完。此时不接管鼠标和焦点，以免悬停和选中状态在截图前变化。
    private var freezing = false
    var freezes: Bool { (freezeScreen || shot.isPrivate) && mode == .shot && delay == 0 && shot.scroll == nil }
    private var panels: [SelectionPanel] = []
    private var content: SCShareableContent?
    private var windows: [SCWindow]?
    fileprivate let ownPID: pid_t
    // 按下快捷键时的窗口次序。占位遮罩出现后再取列表时，要排除这些遮罩窗。
    private var order: [CGWindowID]?
    fileprivate typealias WindowTarget = DisplayCaptureCache.WindowTarget
    private var frozenTargets: [WindowTarget]?
    private var unverified: [CGWindowID: DisplayCaptureCache.Window] = [:]
    private var windowRefreshFinished = false
    private var windowRefresh: Task<Void, Never>?
    var overlayWindowIDs: Set<CGWindowID> {
        Set(panels.compactMap { panel in
            let id = CGWindowID(panel.windowNumber)
            return id == 0 ? nil : id
        })
    }
    var isClosed: Bool { closed }
    var activeScreen: NSScreen? { active?.screen }
    var hasShareableContent: Bool { content != nil }
    var visiblePanelCount: Int { panels.filter(\.isVisible).count }
    // 第一帧取到后调用，返回最新的窗口列表。
    var latestContent: (() async throws -> SCShareableContent?)?
    private weak var active: SelectionView?
    var clickedWindow: SCWindow?
    enum Outcome {
        case capture(CaptureSource, NSScreen)
        case dragged(CaptureSource, NSScreen, CGImage)
        case batch([FrozenRegion])
        case dismissed(NSScreen?)
        case failed(Error)
    }

    private let completion: (SelectionSession, Outcome) -> Void
    private var suspendedFailure: Error?
    var onLiveCapture: (() -> Void)?
    private var closed = false
    // 用户放弃时若已有标注，只收起遮罩，画面、选区和撤销记录都留着，可以恢复。
    private(set) var suspended = false

    static func shouldPrepareDisplayFrames(scope: Scope, freezes: Bool) -> Bool {
        freezes
    }

    init(
        mode: Mode, scope: Scope, content: SCShareableContent? = nil, settings: ScreenshotSettings,
        quickCommand: SelectionCommand? = nil, multiArea: Bool = false, allowsRecording: Bool = true,
        plan: CapturePlan? = nil, windowOrder: [CGWindowID]? = nil,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        completion: @escaping (SelectionSession, Outcome) -> Void
    ) {
        self.mode = mode
        self.ownPID = ownPID
        self.settings = settings
        self.quickCommand = quickCommand
        self.allowsRecording = allowsRecording
        instantShot = (plan?.instant ?? settings.instantShot) || quickCommand != nil
        self.multiArea = multiArea
        freezeScreen = (plan?.freeze ?? settings.freezeScreen) || multiArea
        choices = settings.choices
        shot = ShotOptions(
            action: settings.action, includeCursor: plan?.cursor ?? settings.includeCursor,
            hideDesktopIcons: plan?.hideIcons ?? settings.hideDesktopIcons,
            scroll: scope == .area ? plan?.scroll : nil,
            windowShadow: settings.windowShadow, windowClear: settings.windowClear)
        self.scope = scope
        self.content = content
        triggerContent = content
        self.completion = completion
        order = windowOrder ?? content.map { _ in Self.visibleWindowIDs() }
        windows = content.flatMap { content in
            (scope == .window || scope == .area) ? Self.orderedWindows(content, order: order) : nil
        }
    }
    func attach(_ latest: SCShareableContent, snapshot: DisplayCaptureCache.WindowSnapshot? = nil) {
        guard !closed else { return }
        content = latest
        triggerContent = latest
        if order == nil, freezes {
            let trigger = snapshot ?? DisplayCaptureCache.WindowSnapshot(latest,
                current: DisplayCaptureCache.windowSnapshot(excluding: overlayWindowIDs))
            order = trigger.order
            unverified = trigger.changes
            frozenTargets = trigger.targets
        } else {
            if order == nil { order = Self.visibleWindowIDs(excluding: overlayWindowIDs) }
            windows = (scope == .window || scope == .area) ? Self.orderedWindows(latest, order: order) : nil
        }
        installSelectionViews()
    }
    static func orderedWindows(_ content: SCShareableContent, order: [CGWindowID]? = nil) -> [SCWindow] {
        let available = content.windows.filter {
            $0.isOnScreen && isSelectable(layer: $0.windowLayer, bundleID: $0.owningApplication?.bundleIdentifier, frame: $0.frame)
        }
        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.windowID, $0) })
        return (order ?? visibleWindowIDs()).compactMap { byID[$0] }
    }
    private func adopt(_ latest: SCShareableContent?) {
        guard !closed else { return }
        if let latest { content = latest }
        replaceWindows(latest.map { Self.orderedWindows($0, order: order) })
    }
    func replaceWindows(_ candidates: [SCWindow]?) {
        guard !closed, !windowRefreshFinished else { return }
        windowRefreshFinished = true
        if let candidates { windows = candidates }
        let target = active?.target.flatMap { unverified[$0.id] }
        let byID = Dictionary(uniqueKeysWithValues: (candidates ?? []).map { ($0.windowID, $0) })
        // 已匹配的首帧仍用触发时的窗口。只补齐原本无法取帧的目标，失配的继续遮挡。
        frozenTargets = frozenTargets?.map { hit in
            guard let trigger = unverified[hit.id], let window = byID[hit.id], trigger.matches(window) else { return hit }
            unverified[hit.id] = nil
            return WindowTarget(window)
        }
        guard let target, let action = pendingAction else {
            active?.updateHover(replacingWindow: !freezes || target != nil)
            return
        }
        guard unverified[target.id] == nil, let window = byID[target.id] else {
            fail(ShotError(tr("无法确认目标窗口，请重新截图。")))
            return
        }
        active?.hovered = window
        prepareWindowFrame(for: window)
        pendingAction = action
        consumePendingAction()
    }
    static func isSelectable(layer: Int, bundleID: String?, frame: CGRect? = nil) -> Bool {
        if let frame, !(frame.width > 12 && frame.height > 12) { return false }
        guard layer >= 0, layer < CGWindowLevelForKey(.screenSaverWindow) else { return false }
        // 程序坞在所在屏幕铺了一层整屏透明窗口，层级高于普通窗口，不排除会挡住其下所有窗口的命中。
        return !(bundleID == "com.apple.dock" && layer == CGWindowLevelForKey(.dockWindow))
    }
    nonisolated static func visibleWindows() -> [[String: Any]] {
        let ordered = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return ordered.filter { ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0 }
    }
    nonisolated static func visibleWindowIDs(excluding: Set<CGWindowID> = []) -> [CGWindowID] {
        visibleWindows().compactMap { info in
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value, !excluding.contains(id) else { return nil }
            return id
        }
    }
    // 用当前屏幕几何立刻铺上暗色遮罩，不等 SCShareableContent。
    func reveal() {
        guard !closed else { return }
        freezing = true
        buildPlaceholderPanels()
        showPlaceholders()
    }
    struct DisplayFreezeJob {
        let id: CGDirectDisplayID
        let size: CGSize
        let capture: @Sendable () async throws -> CGImage
    }

    func present(freezeJobs: [DisplayFreezeJob]? = nil) async throws {
        guard !closed else { return }
        guard content != nil else {
            let error = ShotError(tr("找不到可捕捉的显示器。"))
            fail(error)
            throw error
        }
        installSelectionViews()
        guard Self.shouldPrepareDisplayFrames(scope: scope, freezes: freezes) else {
            if mode.isMovie { NSApp.activate(ignoringOtherApps: true) }
            freezing = false
            show()
            return
        }
        if ownApp == nil { await DisplayCaptureCache.identify() }
        guard !closed, !suspended else { return }
        let gate = FreezeReadyGate()
        pointerFreezeGate = gate
        let task = Task {
            do {
                try await prepareFrames(jobs: freezeJobs) {
                    gate.succeed()
                }
                try Task.checkCancellation()
                refresh = nil
            } catch {
                gate.fail(error)
                guard !Task.isCancelled else { return }
                fail(error)
            }
        }
        refresh = task
        // 过滤器已排除本进程，截图请求发出后立即显示遮罩，不会被拍进去。认不出本进程时先收起占位遮罩，等画面取完再显示。
        if ownApp != nil {
            freezing = true
            await Task.yield()
            show()
        } else {
            freezing = true
            for panel in panels { panel.orderOut(nil) }
        }
        // 只等指针屏冻结完成，副屏继续在后台抓取，避免双屏时被另一块 5K 帧堵住交互。
        do {
            defer {
                freezing = false
                pointerFreezeGate = nil
            }
            try await gate.wait()
        } catch is CancellationError {
            // 切换到实时模式也会取消冻结，仍需让存续的选区接管交互。
        }
        guard !closed, !suspended else { return }
        enableDisplayInteraction()
        show()
        active?.window?.makeKey()
    }

    func prepareWindowFrame(for window: SCWindow) {
        guard freezes, !closed else { return }
        let id = window.windowID
        if let frame = windowFrames[id], frame.owner == window.owningApplication?.processID { return }
        if !windowFrames.isEmpty {
            pendingAction = nil
            clearWindowFrames()
        }
        guard unverified[id] == nil else { return }
        let shot = shot
        let displayID = active?.display.displayID ?? NSScreen.pointerDisplay?.displayID
        windowFrames[id] = captureWindow(window, shot, displayID, windowDisplays)
    }

    private func queueInitialWindowFrame() {
        guard freezes, scope == .window, let window = window(atNSPoint: NSEvent.mouseLocation) else { return }
        prepareWindowFrame(for: window)
    }

    // 系统逐张处理截图请求。先取光标所在的屏幕，其余随后补上。
    private func prepareFrames(jobs: [DisplayFreezeJob]? = nil, onPointerReady: (() -> Void)? = nil) async throws {
        try Task.checkCancellation()
        guard Self.shouldPrepareDisplayFrames(scope: scope, freezes: freezes) else {
            onPointerReady?()
            return
        }
        guard content != nil else {
            onPointerReady?()
            return
        }
        let jobs = jobs ?? displayFreezeJobs()
        guard let first = jobs.first else {
            onPointerReady?()
            refreshWindowList()
            return
        }
        queueInitialWindowFrame()
        // 不透明输出和关闭阴影忽略保留窗口原生阴影、遮挡与背景。
        store(try await first.capture(), for: first.id, size: first.size)
        try Task.checkCancellation()
        onPointerReady?()
        refreshWindowList()
        try await captureRemainingDisplayFrames(Array(jobs.dropFirst()))
    }
    @discardableResult
    func refreshWindowList() -> Task<Void, Never>? {
        guard !closed, !windowRefreshFinished, windowRefresh == nil else { return nil }
        guard let latestContent else {
            replaceWindows(nil)
            return nil
        }
        self.latestContent = nil
        windowRefresh = Task { [weak self] in
            let latest = try? await latestContent()
            guard !Task.isCancelled else { return }
            self?.adopt(latest)
        }
        return windowRefresh
    }
    private func displayFreezeJobs() -> [DisplayFreezeJob] {
        let mouse = NSEvent.mouseLocation
        let cursor = shot.includeCursor
        var jobs: [DisplayFreezeJob] = []
        var pointerDisplayID: CGDirectDisplayID?
        for display in displays where frames[display.displayID] == nil {
            guard let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID }) else { continue }
            let source = CaptureSource(filter: displayFilter(display), region: nil, displayID: display.displayID)
            jobs.append(DisplayFreezeJob(id: display.displayID, size: screen.frame.size) {
                try await source.screenshot(includeCursor: cursor, shadow: true, transparent: false)
            })
            if screen.frame.contains(mouse) { pointerDisplayID = display.displayID }
        }
        let order = DisplayFreezeLifecycle.orderedDisplayIDs(jobs.map(\.id), pointerDisplayID: pointerDisplayID)
        let byID = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        return order.compactMap { byID[$0] }
    }
    private func captureRemainingDisplayFrames(_ jobs: [DisplayFreezeJob]) async throws {
        guard !jobs.isEmpty else { return }
        try await withThrowingTaskGroup(of: (CGDirectDisplayID, CGSize, CGImage).self) { group in
            for job in jobs {
                group.addTask {
                    try Task.checkCancellation()
                    return (job.id, job.size, try await job.capture())
                }
            }
            for try await (id, size, image) in group {
                try Task.checkCancellation()
                store(image, for: id, size: size)
            }
        }
    }
    private func store(_ image: CGImage, for id: CGDirectDisplayID, size: CGSize) {
        guard !closed, !Task.isCancelled else { return }
        setFrame(FrozenFrame(image: image, size: size), for: id)
    }
    func setFrame(_ captured: FrozenFrame, for id: CGDirectDisplayID) {
        guard !closed else { return }
        frames[id] = captured
        // 在跟随当前光标更新悬停之前，按原动作消费仍有效的确认。
        if active?.display.displayID == id {
            consumePendingAction()
            if closed { return }
        }
        guard let panel = panels.first(where: { $0.selectionView?.display.displayID == id }), let view = panel.selectionView else { return }
        panel.installPreview(frame(for: view.display))
        panel.ignoresMouseEvents = DisplayFreezeLifecycle.panelIgnoresMouseEvents(
            freezingPointer: freezing, displayHasFrame: frame(for: view.display) != nil)
        if !freezing { panel.ignoresMouseEvents = false }
        view.needsDisplay = true
        // 画面取完前收不到鼠标移动，光标可能已经换了位置。
        if view === active { view.updateHover(followCursor: true) }
        view.updateLoupe()
        inlineEditor?.canvas?.refreshCapture()
    }
    private func enableDisplayInteraction() {
        for panel in panels { panel.ignoresMouseEvents = false }
    }
    private func cancelRemainingDisplayFreeze() {
        refresh?.cancel()
        refresh = nil
        pointerFreezeGate?.fail(CancellationError())
        pointerFreezeGate = nil
    }
    func releaseUnusedDisplayFrames(keeping displayIDs: Set<CGDirectDisplayID>) {
        let unused = DisplayFreezeLifecycle.unusedDisplayIDs(stored: Set(frames.keys), keeping: displayIDs)
        for id in unused {
            frames.removeValue(forKey: id)
            if let panel = panels.first(where: { $0.selectionView?.display.displayID == id }) {
                panel.installPreview(nil)
                panel.selectionView?.needsDisplay = true
            }
        }
    }
    var frozenDisplayIDs: Set<CGDirectDisplayID> { Set(frames.keys) }
    private var freezeCapturePending: Bool { freezes && (freezing || refresh != nil) }
    func simulatePendingSecondaryFreeze() {
        refresh?.cancel()
        refresh = Task {
            try? await Task.sleep(for: .seconds(120))
        }
    }
    func testingBeginPointerFreeze() {
        freezing = true
        show()
    }
    func testingFinishPointerFreeze() {
        freezing = false
        enableDisplayInteraction()
        show()
        active?.window?.makeKey()
    }
    private func finishDisplayFreeze(keeping displayIDs: Set<CGDirectDisplayID>) {
        cancelRemainingDisplayFreeze()
        releaseUnusedDisplayFrames(keeping: displayIDs)
    }
    static func freezeWindow(_ window: SCWindow, shot: ShotOptions, displayID: CGDirectDisplayID? = nil,
        displays: [WindowDisplay] = []) -> FrozenWindow {
        let source = CaptureSource(filter: SCContentFilter(desktopIndependentWindow: window), region: nil,
            window: window, windowDisplays: displays, displayID: displayID)
        let task = Task<CGImage?, Never> { @MainActor in
            guard !Task.isCancelled else { return nil }
            return try? await source.screenshot(
                includeCursor: shot.includeCursor, shadow: shot.windowShadow, transparent: shot.windowShadow || shot.windowClear)
        }
        return FrozenWindow(id: window.windowID, owner: window.owningApplication?.processID,
            bounds: window.frame, scale: source.screenshotScale, shadow: shot.windowShadow, task: task)
    }
    private func refreshFrames(invalidate: Bool = false) {
        pendingAction = nil
        if !canInspect || invalidate { inspecting = false }
        updateEditor()
        guard !panels.isEmpty, !closed else { return }
        cancelRemainingDisplayFreeze()
        // 临时查看录制或长图选项时保留原帧，实时模式只显示并采集实时画面。
        if invalidate {
            frames.removeAll()
        }
        redraw()
        // 倒计时或录制切换会在实时列表和冻结快照间切换，不能沿用另一幅画面的悬停对象。
        if !suppressWindowFrameRefresh, scope == .window || scope == .area {
            active?.updateHover(replacingWindow: true)
        }
        guard freezes else { return }
        if panels.allSatisfy({ panel in panel.selectionView.map { frames[$0.display.displayID] != nil } ?? true }) { return }
        freezeTaskCount += 1
        refresh = Task {
            do {
                try await prepareFrames()
                try Task.checkCancellation()
                refresh = nil
                redraw()
            } catch {
                guard !Task.isCancelled else { return }
                fail(error)
            }
        }
    }
    private func redraw() {
        for panel in panels {
            guard let view = panel.selectionView else { continue }
            panel.installPreview(frame(for: view.display))
            view.needsDisplay = true
        }
        inlineEditor?.canvas?.refreshCapture()
    }
    func frame(for display: SCDisplay) -> FrozenFrame? {
        freezes ? frames[display.displayID] : nil
    }
    private func makePanel(for screen: NSScreen) -> SelectionPanel {
        let panel = SelectionPanel(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        // 关闭动画会让上一轮遮罩在系统窗口列表中残留，干扰下一次冻结。
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hostScreen = screen
        panel.ignoresMouseEvents = true
        return panel
    }
    private func buildPlaceholderPanels() {
        guard panels.isEmpty, !closed else { return }
        for screen in NSScreen.screens {
            let panel = makePanel(for: screen)
            panel.installPlaceholder(on: screen)
            panel.setFrame(screen.frame, display: true)
            panels.append(panel)
        }
    }
    private func installSelectionViews() {
        guard content != nil, !closed else { return }
        if panels.isEmpty { buildPlaceholderPanels() }
        var kept: [SelectionPanel] = []
        for panel in panels {
            guard let screen = panel.hostScreen ?? panel.selectionView?.screen,
                let display = displays.first(where: { $0.displayID == screen.displayID })
            else {
                panel.orderOut(nil)
                panel.contentView = nil
                panel.close()
                continue
            }
            if panel.selectionView == nil {
                let view = SelectionView(session: self, display: display, screen: screen)
                panel.installContent(selectionView: view, preview: NSView())
            }
            panel.installPreview(panel.selectionView.flatMap { frame(for: $0.display) })
            kept.append(panel)
        }
        panels = kept
    }
    private func buildPanels() {
        guard !closed else { return }
        if panels.isEmpty {
            guard content != nil else {
                buildPlaceholderPanels()
                return
            }
            buildPlaceholderPanels()
        }
        installSelectionViews()
    }
    private func showPlaceholders() {
        guard !closed else { return }
        let mouse = NSEvent.mouseLocation
        let current = panels.first { $0.hostScreen?.frame.contains(mouse) == true }
        for panel in [current].compactMap({ $0 }) + panels.filter({ $0 !== current }) {
            panel.ignoresMouseEvents = true
            panel.orderFrontRegardless()
            if panel === current { CATransaction.flush() }
        }
        if panels.isEmpty {
            fail(ShotError(tr("找不到可捕捉的显示器。")))
        }
    }
    // 等系统把键盘交出去之后再取回，立即取回会被随后的切换覆盖。
    fileprivate func reclaimKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !closed, !suspended, !freezing else { return }
            if active?.window?.isKeyWindow != true { recordSelectionEvent("focus_lost") }
            guard NSApp.keyWindow == nil, NSApp.modalWindow == nil else { return }
            active?.window?.makeKey()
            recordSelectionEvent("focus_reclaim_attempted")
        }
    }
    func show() {
        guard !closed, !suspended else { return }
        buildPanels()
        // 光标所在的屏幕单独先上屏，不等其他屏幕画完。
        let mouse = NSEvent.mouseLocation
        let current = panels.first { ($0.selectionView?.screen ?? $0.hostScreen)?.frame.contains(mouse) == true }
        for panel in [current].compactMap({ $0 }) + panels.filter({ $0 !== current }) {
            if let view = panel.selectionView {
                view.needsDisplay = true
                panel.ignoresMouseEvents = DisplayFreezeLifecycle.panelIgnoresMouseEvents(
                    freezingPointer: freezing, displayHasFrame: frame(for: view.display) != nil)
            } else {
                panel.ignoresMouseEvents = true
            }
            if !panel.isVisible { panel.orderFrontRegardless() }
            guard panel === current, let view = panel.selectionView else { continue }
            activate(view)
            CATransaction.flush()
        }
        if active == nil, let view = panels.first?.selectionView { activate(view) }
        if panels.isEmpty {
            fail(ShotError(tr("找不到可捕捉的显示器。")))
        }
    }
    func activate(_ view: SelectionView, onClick: Bool = false) {
        guard view !== active, !closed else { return }
        // 鼠标经过另一块屏幕时保留当前选区，按下后才开始重新框选。
        guard !reviewing || onClick else { return }
        dismissScrollConfirmation()
        pendingAction = nil
        detachEditor()
        active?.suspendArea()
        active?.hideBar()
        active = view
        if !freezing || onClick { view.window?.makeKeyAndOrderFront(nil) }
        view.window?.makeFirstResponder(view)
        view.reset()
        view.showBar(later: true)
        syncHoveredWindow()
    }
    func select(_ newScope: Scope) {
        guard !multiArea, newScope != scope else { return }
        inspecting = false
        detachEditor()
        active?.suspendArea()
        scope = newScope
        if scope != .area { shot.scroll = nil }
        active?.reset()
    }
    private func target(at point: CGPoint) -> WindowTarget? {
        if freezes, let frozenTargets {
            return frozenTargets.first { $0.frame.contains(point) }
        }
        let hit = liveWindows.first { window in
            let selectable = (mode == .shot && shot.scroll == nil) || (window.windowLayer == 0
                && window.owningApplication?.processID != ownPID)
            return selectable && window.frame.contains(point)
        }
        return hit.map(WindowTarget.init)
    }
    fileprivate func verifiedWindow(_ hit: WindowTarget?) -> SCWindow? {
        guard let hit, !freezes || unverified[hit.id] == nil else { return nil }
        return hit.window
    }
    func window(at point: CGPoint) -> SCWindow? {
        verifiedWindow(target(at: point))
    }
    private var liveWindows: [SCWindow] {
        if windows == nil, let content { windows = Self.orderedWindows(content, order: order) }
        return windows ?? []
    }
    func externalWindow(in box: CGRect, on anchor: SCDisplay, preferring clicked: SCWindow? = nil) -> SCWindow? {
        guard let display = displays.first(where: { $0.displayID == anchor.displayID }) else { return nil }
        let global = box.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
        let candidates: [SCWindow]
        if freezes, let frozenTargets {
            // 区域截图的应用归属和焦点也应来自冻结画面，未验证的遮挡不能穿透。
            if let hit = target(at: global.center), unverified[hit.id] != nil { return nil }
            candidates = frozenTargets.compactMap { verifiedWindow($0) }
        } else {
            candidates = liveWindows
        }
        // 吸附后才刷新或切换模式时，重新绑定同一个文档，避免沿用旧归属或改投下层。
        if let clicked {
            return candidates.first {
                $0.windowID == clicked.windowID && $0.owningApplication?.processID == clicked.owningApplication?.processID
                    && $0.frame.intersects(global)
            }
        }
        let external = candidates.filter {
            $0.windowLayer == 0 && $0.owningApplication?.processID != ownPID
        }
        if let hit = external.first(where: { $0.frame.contains(global.center) }) { return hit }
        return external
            .compactMap { window -> (SCWindow, CGFloat)? in
                let overlap = window.frame.intersection(global)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return nil }
                return (window, overlap.width * overlap.height)
            }
            .max(by: { $0.1 < $1.1 })?.0
    }
    // SCWindow.frame 使用 SCDisplay 的合成坐标，原点在显示器左上角。鼠标事件和
    // NSView 使用 Cocoa 全局坐标，原点在显示器左下角。所有来自 Cocoa 的点必须
    // 先还原到同一 SCDisplay 坐标系，不能把翻转视图局部点当成全局点。
    func window(atNSPoint point: CGPoint) -> SCWindow? {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }),
            let display = displays.first(where: { $0.displayID == screen.displayID })
        else { return nil }
        let coordinates = SelectionCoordinates(screen: screen.frame, display: display.frame)
        return window(at: coordinates.capturePoint(point))
    }
    // 面板只固定显示器 ID。列表刷新可能改变同一块屏的全局原点，命中和反算必须用同一份几何。
    private func captureDisplay(for view: SelectionView) -> SCDisplay? {
        let id = view.display.displayID
        guard view.screen.displayID == id, let display = displays.first(where: { $0.displayID == id }),
            display.frame.size == view.bounds.size, view.screen.frame.size == view.bounds.size else { return nil }
        return display
    }
    fileprivate func hit(at point: CGPoint, in view: SelectionView) -> (target: WindowTarget, rect: CGRect)? {
        guard view.bounds.contains(point), let display = captureDisplay(for: view) else { return nil }
        let coordinates = SelectionCoordinates(screen: view.screen.frame, display: display.frame)
        guard let hit = target(at: coordinates.capturePoint(cocoaPoint(for: point, in: view))) else { return nil }
        let rect = viewRect(for: hit.frame, on: view.screen, display: display, in: view).intersection(view.bounds)
        return (hit, rect)
    }
    func cocoaRect(for screenRect: CGRect, on screen: NSScreen, display: SCDisplay) -> CGRect {
        SelectionCoordinates(screen: screen.frame, display: display.frame).cocoaRect(screenRect)
    }
    // cursorPoint 和选框都在翻转的 SelectionView 局部坐标中。通过 AppKit 的窗口
    // 转换链还原 Cocoa 全局坐标，保证窗口命中和选框绘制使用互逆变换。
    func cocoaPoint(for viewPoint: CGPoint, in view: NSView) -> CGPoint {
        guard let window = view.window else {
            return CGPoint(x: screenOrigin(for: view).x + viewPoint.x,
                y: screenOrigin(for: view).y + view.bounds.height - viewPoint.y)
        }
        return window.convertPoint(toScreen: view.convert(viewPoint, to: nil))
    }
    func viewRect(for screenRect: CGRect, on screen: NSScreen, display: SCDisplay, in view: NSView) -> CGRect {
        let cocoa = cocoaRect(for: screenRect, on: screen, display: display)
        guard let window = view.window else {
            return CGRect(x: cocoa.minX - screen.frame.minX,
                y: screen.frame.maxY - cocoa.maxY, width: cocoa.width, height: cocoa.height)
        }
        return view.convert(window.convertFromScreen(cocoa), from: nil)
    }
    private func screenOrigin(for view: NSView) -> CGPoint {
        guard let selectionView = view as? SelectionView else { return .zero }
        return selectionView.screen.frame.origin
    }
    private func clearWindowFrames() {
        for frame in windowFrames.values { frame.task.cancel() }
        windowFrames.removeAll()
    }
    func cancel() {
        guard !closed, !suspended else { return }
        recordSelectionEvent("cancel_requested")
        dismissScrollConfirmation()
        // 正在输入的文字先落成标注，恢复时才不会少。
        inlineEditor?.canvas?.finishEditing()
        let marked = panels.contains { $0.selectionView?.draftEditor?.edits.marks.isEmpty == false }
        guard marked || hasAnnotations || !collected.isEmpty, !shot.isPrivate else {
            finish(.dismissed(active?.screen))
            return
        }
        suspended = true
        inspecting = false
        pendingAction = nil
        for panel in panels { panel.orderOut(nil) }
        recordSelectionEvent("suspended")
        completion(self, .dismissed(active?.screen))
    }
    func resume() {
        guard suspended, !closed else { return }
        suspended = false
        if let suspendedFailure {
            finish(.failed(suspendedFailure))
            return
        }
        for panel in panels { panel.orderFrontRegardless() }
        active?.window?.makeKey()
        recordSelectionEvent("restored")
    }
    func abandon() {
        guard !closed else { return }
        closed = true
        dismissScrollConfirmation()
        suspendedFailure = nil
        transition(to: .idle)
        annotationPanel = .hidden
        active?.installEditor(nil)
        inlineEditor = nil
        cancelRemainingDisplayFreeze()
        latestContent = nil
        windowRefresh?.cancel()
        windowRefresh = nil
        clearWindowFrames()
        frames.removeAll()
        collected.removeAll()
        pendingAction = nil
        discardPanels()
    }
    private var ownApp: SCRunningApplication? {
        let pid = ProcessInfo.processInfo.processIdentifier
        return captureContent?.applications.first { $0.processID == pid } ?? DisplayCaptureCache.ownApp
    }
    func displayFilter(_ display: SCDisplay) -> SCContentFilter {
        let pid = ProcessInfo.processInfo.processIdentifier
        let own = ownApp.map { [$0] } ?? []
        let overlays = overlayWindowIDs
        // 例外列表对本进程表示包含，对访达表示排除。窗口快照早于选区和倒计时面板。
        let exceptions = (captureContent?.windows ?? []).filter { window in
            guard mode == .shot else { return false }
            if window.owningApplication?.processID == pid {
                return shot.scroll == nil && window.isOnScreen && !overlays.contains(window.windowID)
            }
            return shot.hideDesktopIcons && window.windowLayer == CGWindowLevelForKey(.desktopIconWindow)
                && window.owningApplication?.bundleIdentifier == "com.apple.finder"
        }
        let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: exceptions)
        filter.includeMenuBar = true
        return filter
    }
    // 框选期间只记录位置和矢量标注。确认整组之后再按顺序裁图，取消时不写文件。
    func collect() {
        guard canCollect, !closed, !suspended, let view = active else { return }
        if freezeCapturePending, frame(for: view.display) == nil {
            enqueue(.collect(finish: false))
            return
        }
        guard let frame = frame(for: view.display) else { return }
        if !multiArea {
            multiArea = true
            view.needsDisplay = true
        }
        let box = view.selection.integral.intersection(view.bounds)
        guard box.width >= 4, box.height >= 4 else { return }
        let point = cocoaPoint(for: box.center, in: view)
        inlineEditor?.canvas?.finishEditing()
        let region = FrozenRegion(frame: frame, display: view.display.displayID, box: box,
            scale: view.screen.backingScaleFactor, edits: inlineEditor?.annotations(in: box),
            application: window(atNSPoint: point)?.owningApplication?.applicationName ?? shot.sourceApp)
        collected.append(region)
        detachEditor()
        inspecting = false
        view.clearArea()
        if collected.count == FrozenRegion.limit { finishBatch() }
    }

    private func finishBatch() {
        guard !closed, !collected.isEmpty else { return }
        finishDisplayFreeze(keeping: Set(collected.map(\.display)))
        finish(.batch(collected))
    }

    func removeLastRegion() {
        guard !collected.isEmpty else { return }
        pendingAction = nil
        collected.removeLast()
        redraw()
        active?.needsDisplay = true
    }

    static func resolveWindowFrame(
        cached: FrozenWindow?,
        shadowOverridden: Bool
    ) -> FrozenWindow? {
        if shadowOverridden {
            cached?.task.cancel()
            return nil
        }
        return cached
    }

    func resolveWindowFrameTask(
        for windowID: CGWindowID,
        shadowOverridden: Bool
    ) -> FrozenWindow? {
        Self.resolveWindowFrame(
            cached: windowFrames.removeValue(forKey: windowID),
            shadowOverridden: shadowOverridden
        )
    }

    private func displaySource(for view: SelectionView, display: SCDisplay) -> CaptureSource {
        let filter = displayFilter(display)
        let box = scope == .area ? view.selection.integral.intersection(view.bounds) : nil
        var globalRect: CGRect?
        if let box {
            let point = box.offsetBy(dx: display.frame.minX, dy: display.frame.minY).center
            // 单击选中的窗口可能被其他窗口挡住一部分，不能再按位置猜。
            let target = externalWindow(in: box, on: display, preferring: clickedWindow)
            let owner = clickedWindow != nil || shot.scroll != nil ? target : window(at: point)
            if clickedWindow != nil { clickedWindow = target }
            shot.targetPID = target?.owningApplication?.processID
            shot.sourceApp = (owner ?? target)?.owningApplication?.applicationName
            if let inlineEditor {
                inlineEditor.canvas?.finishEditing()
                shot.annotations = inlineEditor.annotations(in: box)
            }
            if let window = view.window {
                globalRect = window.convertToScreen(view.convert(box, to: nil))
            } else {
                globalRect = CGRect(
                    x: view.screen.frame.minX + box.minX,
                    y: view.screen.frame.maxY - box.maxY,
                    width: box.width,
                    height: box.height
                )
            }
        }
        return CaptureSource(filter: filter, region: box, frozen: frame(for: display),
            screenRect: globalRect, displayID: display.displayID)
    }

    var canDragSelection: Bool {
        reviewing && !multiArea && !shot.isPrivate && quickCommand == nil && !closed && !suspended
    }

    func dragSelection(_ begin: @escaping (ScreenshotDrag) throws -> Void) {
        guard canDragSelection, let view = active, let display = captureDisplay(for: view) else { return }
        if freezeCapturePending && frame(for: display) == nil {
            enqueue(.drag(begin))
            return
        }
        let source = displaySource(for: view, display: display)
        guard let box = source.region, box.width >= 4, box.height >= 4 else { return }
        func deliver(_ image: CGImage) throws {
            guard canDragSelection, view === active, box == view.selection.integral.intersection(view.bounds) else { return }
            var artwork = Artwork(image)
            if let annotations = shot.annotations { artwork.edits = annotations }
            let scale = settings.output.saveAtOne ? source.screenshotScale : 1
            try begin(ScreenshotDrag(artwork: artwork, name: settings.fileName(tr("截屏")),
                type: settings.format.type, scale: scale, directory: Studio.shared.sessionURL))
            // 起拖即按复制交付同一帧。拖放取消也不重新显示选区或触发默认的保存、编辑、浮窗。
            shot.action = .clipboard
            finish(.dragged(source, view.screen, image))
        }
        if let frozen = source.frozen {
            // 在当前鼠标事件内发起拖动，避免快速拖出时错过松手。
            do { try deliver(frozen.cropped(to: box)) } catch { fail(error) }
        } else {
            Task {
                do {
                    try await deliver(source.screenshot(includeCursor: shot.includeCursor))
                } catch { fail(error) }
            }
        }
    }

    func confirm(action: ScreenshotAction? = nil, command: SelectionCommand? = nil, windowShadow: Bool? = nil) {
        let allowsOverride = (reviewing && !shot.isPrivate) || canQuickWindowAction
        guard let view = active, !closed, !suspended,
            (action == nil && command == nil) || allowsOverride else { return }
        guard let display = captureDisplay(for: view) else {
            fail(ShotError(tr("找不到可捕捉的显示器。")))
            return
        }
        let waitingForWindow = freezes && scope == .window && view.target.flatMap { unverified[$0.id] } != nil
        if waitingForWindow && windowRefreshFinished {
            fail(ShotError(tr("无法确认目标窗口，请重新截图。")))
            return
        }
        if waitingForWindow || (freezeCapturePending && frame(for: display) == nil) {
            enqueue(.confirm(action, command, windowShadow))
            return
        }
        let shadowOverridden = windowShadow != nil && windowShadow != shot.windowShadow
        if let windowShadow {
            suppressWindowFrameRefresh = true
            shot.windowShadow = windowShadow
            suppressWindowFrameRefresh = false
        }
        if multiArea {
            guard command == nil, action == nil, canInspect else { return }
            collect()
            finishBatch()
            return
        }
        if scope == .window {
            guard let window = view.hovered else {
                NSSound.beep()
                return
            }
            shot.sourceApp = window.owningApplication?.applicationName
            if let action { shot.action = action }
            if !shot.isPrivate && action == nil && mode == .shot && shot.scroll == nil {
                shot.command = command ?? quickCommand
                if shot.command == .privacy { shot.isPrivate = true }
            } else {
                shot.command = quickCommand
            }
            let frozen = frame(for: display)
            let triggerWindowFrame = freezes
                ? resolveWindowFrameTask(for: window.windowID, shadowOverridden: shadowOverridden) : nil
            let bounds = triggerWindowFrame?.bounds ?? window.frame
            let globalRect = cocoaRect(for: bounds, on: view.screen, display: display)
            let filter = triggerWindowFrame == nil ? SCContentFilter(desktopIndependentWindow: window) : displayFilter(display)
            let source = CaptureSource(
                filter: filter, region: nil, frozen: frozen,
                windowFrame: triggerWindowFrame, window: window, windowDisplays: windowDisplays, screenRect: globalRect,
                displayID: display.displayID)
            finishDisplayFreeze(keeping: [display.displayID])
            finish(.capture(source, view.screen))
        } else {
            if scope == .area && (view.selection.width < 4 || view.selection.height < 4) {
                NSSound.beep()
                return
            }
            let source = displaySource(for: view, display: display)
            if let action { shot.action = action }
            if !shot.isPrivate && action == nil && mode == .shot && shot.scroll == nil {
                shot.command = command ?? quickCommand
                if shot.command == .privacy { shot.isPrivate = true }
            }
            finishDisplayFreeze(keeping: [display.displayID])
            finish(.capture(source, view.screen))
        }
    }
    func fail(_ error: Error) {
        // 撤销后仍保留按键时刻的副屏请求。恢复时再把错误交给原会话。
        guard !closed else { return }
        if suspended {
            suspendedFailure = error
            refresh = nil
            return
        }
        finish(.failed(error))
    }
    func finish(_ outcome: Outcome) {
        guard !closed else { return }
        switch outcome {
        case .capture, .batch, .dragged: recordSelectionEvent("confirmed")
        case .dismissed: recordSelectionEvent("dismissed")
        case .failed: recordSelectionEvent("failed")
        }
        if case .capture = outcome {
            if mode.isMovie {
                transition(to: .recording)
            } else if shot.scroll != nil {
                transition(to: .scrolling)
            }
        }
        abandon()
        completion(self, outcome)
    }
    private func discardPanels() {
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        panels.removeAll()
    }
}

@MainActor
final class SelectionView: NSView {
    weak var session: SelectionSession?
    let display: SCDisplay
    let screen: NSScreen
    private(set) var bar: NSView?
    private var barShown = false
    // 每次读取都要询问系统，约 5 毫秒。选区存续期间屏幕布局不变。
    private lazy var visibleFrame = screen.visibleFrame
    var selection: CGRect = .zero {
        didSet { if selection != oldValue { session?.selectionChanged(in: self) } }
    }
    // 每块屏幕独立保存选区和撤销栈，切换时只拆除当前绘图视图。
    fileprivate var draftEditor: EditorModel?
    private var savedArea: CGRect = .zero
    var handleRadius: CGFloat { max(1, min(9, min(selection.width, selection.height) / 5)) }
    fileprivate var target: SelectionSession.WindowTarget? {
        didSet {
            if target?.id != oldValue?.id || target?.window !== oldValue?.window { session?.selectionChanged(in: self) }
            session?.syncHoveredWindow()
        }
    }
    var hovered: SCWindow? {
        get { target?.window }
        set { target = newValue.map(SelectionSession.WindowTarget.init) }
    }
    private(set) var snappedWindow: SCWindow?
    private(set) var snappedRect: CGRect = .zero
    private var drag: BoxDrag?
    private var editorChanges: AnyCancellable?
    private weak var canvas: DrawingView?
    private var loupe: PixelLoupe?
    var colorPasteboard: NSPasteboard = .general
    static func colorCopiedNotice(_ value: String) -> String { tr("已复制 %@", value) }
    private var cursorPoint: CGPoint = .zero
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    init(session: SelectionSession, display: SCDisplay, screen: NSScreen) {
        self.session = session
        self.display = display
        self.screen = screen
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        // 遮罩用不到广色域，默认的 64 位位图会让整屏绘制慢一倍。
        layer?.contentsFormat = .RGBA8Uint
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
    }
    required init?(coder: NSCoder) { nil }
    // 创建工具条较慢，选区先显示出来再补上。
    func showBar(later: Bool = false) {
        barShown = true
        bar?.isHidden = false
        guard bar == nil else { return }
        guard later else { return loadBar() }
        DispatchQueue.main.async { [weak self] in
            // 先把遮罩交给系统显示。
            CATransaction.flush()
            self?.loadBar()
        }
    }
    func hideBar() {
        barShown = false
        bar?.isHidden = true
    }
    private func loadBar() {
        guard bar == nil, barShown, let session else { return }
        let controls = CaptureBar(session: session, availableWidth: screen.frame.width - 24).fixedSize()
            .onGeometryChange(for: CGSize.self) {
                $0.size
            } action: { [weak self] size in
                guard let self, let bar, size.width > 0 else { return }
                bar.setFrameSize(size)
                placeBar()
                window?.invalidateCursorRects(for: self)
            }
        let v = NSHostingView(rootView: controls.appLocale())
        v.appearance = NSAppearance(named: .darkAqua)
        v.sizingOptions = []
        v.setFrameSize(v.fittingSize)
        v.isHidden = !barShown
        addSubview(v)
        bar = v
        placeBar()
        window?.invalidateCursorRects(for: self)
    }
    func installEditor(_ model: EditorModel?) {
        editorChanges = nil
        if let canvas {
            canvas.finishEditing(cancel: true)
            canvas.removeFromSuperview()
            self.canvas = nil
            window?.makeFirstResponder(self)
        }
        guard let model else { return }
        let canvas = DrawingView(model: model, capture: self)
        self.canvas = canvas
        canvas.frame = selection
        addSubview(canvas, positioned: .below, relativeTo: bar)
        editorChanges = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak canvas] in
            canvas?.refreshFromModel()
        }
    }
    override func layout() {
        super.layout()
        placeBar()
    }
    private var barBottomEdge: CGFloat {
        bounds.height - max(26, visibleFrame.minY - screen.frame.minY + 16)
    }
    fileprivate var fitsOptionsBelow: Bool {
        // 两行都能放在选区下方时，向下展开，保持鼠标下的快捷按钮原位。
        selection.maxY + 14 + CaptureBar.expandedHeight <= barBottomEdge
    }
    private func placeBar() {
        guard let bar else { return }
        let bottom = barBottomEdge - bar.frame.height
        let top = max(26, screen.frame.maxY - visibleFrame.maxY + 16)
        var origin = CGPoint(x: bounds.midX - bar.frame.width / 2, y: bottom)
        if session?.reviewing == true {
            let left = selection.midX - bar.frame.width / 2
            origin.x = max(12, min(left, bounds.maxX - bar.frame.width - 12))
            // 下方不足时，给浮在选区上沿的像素尺寸留出空间。
            let above = selection.minY - 46 - bar.frame.height
            if selection.maxY + 14 <= bottom {
                origin.y = selection.maxY + 14
            } else if above >= top {
                origin.y = above
            } else if selection.maxX + 26 + bar.frame.width <= bounds.maxX {
                origin.x = selection.maxX + 14
            } else if selection.minX >= bar.frame.width + 26 {
                origin.x = selection.minX - 14 - bar.frame.width
            } else if selection.midY > bounds.midY {
                origin.y = top
            }
        } else if selection.maxY > bottom && selection.midY > bounds.midY && selection.minY > top + bar.frame.height {
            origin.y = top
        }
        if bar.frame.origin != origin { bar.setFrameOrigin(origin) }
    }
    func clearArea() {
        savedArea = .zero
        draftEditor = nil
        reset()
    }
    func suspendArea() {
        loupe?.isHidden = true
        if session?.scope == .area { savedArea = drag?.initial ?? selection }
        drag = nil
        hovered = nil
        snappedWindow = nil
        snappedRect = .zero
        selection = .zero
        needsDisplay = true
    }
    func reset() {
        selection = session?.scope == .area ? savedArea : .zero
        snappedWindow = nil
        snappedRect = .zero
        session?.updateArea(selection)
        cursorPoint = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        if session?.scope == .display { selection = bounds }
        if session?.scope == .window { highlight() }
        if session?.scope == .area && selection.isEmpty { updateSnappedWindow() }
        placeBar()
        updateLoupe()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }
    // 窗口列表更新后重新判断光标下的窗口。
    func updateHover(followCursor: Bool = false, replacingWindow: Bool = false) {
        guard drag == nil else { return }
        if followCursor, let window { cursorPoint = convert(window.mouseLocationOutsideOfEventStream, from: nil) }
        if session?.scope == .window { highlight(replace: replacingWindow) } else { updateSnappedWindow() }
    }
    private func snapTarget() -> (window: SCWindow, rect: CGRect)? {
        guard let session, session.scope == .area, !session.multiArea, !session.inspecting, !session.shot.isPrivate,
            let hit = session.hit(at: cursorPoint, in: self), let window = session.verifiedWindow(hit.target),
            window.owningApplication?.processID != session.ownPID, !hit.rect.isEmpty else { return nil }
        return (window, hit.rect)
    }
    private func updateSnappedWindow() {
        let next = selection.isEmpty && drag == nil ? snapTarget() : nil
        let rect = next?.rect ?? .zero
        guard next?.window !== snappedWindow || rect != snappedRect else { return }
        snappedWindow = next?.window
        snappedRect = rect
        needsDisplay = true
    }
    private func highlight(replace: Bool = false) {
        let hit = session?.hit(at: cursorPoint, in: self)
        let next = hit?.target
        guard replace || next?.id != target?.id || next?.window !== hovered else { return }
        target = next
        if let window = next?.window { session?.prepareWindowFrame(for: window) }
        selection = hit?.rect ?? .zero
        needsDisplay = true
    }
    override func resetCursorRects() {
        if session?.scope == .area { addCursorRect(bounds, cursor: .crosshair) }
        if let bar { addCursorRect(bar.frame, cursor: .arrow) }
    }
    override func mouseEntered(with event: NSEvent) { session?.activate(self) }
    override func mouseMoved(with event: NSEvent) {
        guard let session else { return }
        session.activate(self)
        guard barShown else { return }
        cursorPoint = convert(event.locationInWindow, from: nil)
        updateLoupe()
        guard bar?.frame.contains(cursorPoint) != true else {
            NSCursor.arrow.set()
            return
        }
        if session.scope == .window {
            highlight()
        } else if session.scope == .area {
            updateSnappedWindow()
            let knob = selection.handles.firstIndex(where: { $0.distance(to: cursorPoint) < handleRadius })
            if knob == 1 || knob == 5 {
                NSCursor.resizeUpDown.set()
            } else if knob == 3 || knob == 7 {
                NSCursor.resizeLeftRight.set()
            } else if selection.contains(cursorPoint) && knob == nil {
                if let canvas = session.inlineEditor?.canvas, canvas.hitTest(cursorPoint) != nil {
                    switch canvas.model.tool {
                    case .select: NSCursor.arrow.set()
                    case .text: NSCursor.iBeam.set()
                    default: NSCursor.crosshair.set()
                    }
                } else { NSCursor.openHand.set() }
            } else {
                NSCursor.crosshair.set()
            }
        }
    }
    func canConfirmDoubleClick(at point: CGPoint) -> Bool {
        guard let session, session.reviewing, !session.annotating, !session.multiArea, !session.shot.isPrivate,
            selection.contains(point) else { return false }
        return !selection.handles.contains { $0.distance(to: point) < handleRadius }
    }

    override func mouseDown(with event: NSEvent) {
        guard let session else { return }
        session.activate(self, onClick: true)
        session.inlineEditor?.canvas?.finishEditing()
        window?.makeFirstResponder(self)
        cursorPoint = convert(event.locationInWindow, from: nil)
        if session.scope == .window {
            highlight()
            session.confirm(windowShadow: event.modifierFlags.contains(.option) ? false : nil)
            return
        }
        if session.scope == .display {
            session.confirm()
            return
        }
        if event.clickCount == 2, !event.modifierFlags.contains(.option), canConfirmDoubleClick(at: cursorPoint) {
            session.confirm()
            return
        }
        session.selectionChanged(in: self)
        drag = BoxDrag(
            cursorPoint, selection: selection, radius: handleRadius, forceNew: event.modifierFlags.contains(.option))
        if case .fresh = drag?.kind { session.clickedWindow = nil }
        if let model = session.inlineEditor { model.selection = nil }
        hideBar()
    }
    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        cursorPoint = convert(event.locationInWindow, from: nil)
        let next = drag.updated(cursorPoint, in: bounds).integral.intersection(bounds)
        guard next != selection else { return }
        let previous = selection
        selection = next
        canvas?.frame = next
        updateLoupe()
        guard !previous.isEmpty, !next.isEmpty, previous.intersects(next) else {
            needsDisplay = true
            return
        }
        // 重叠区域的冻结画面保持不变，只刷新改变遮罩的四条边及尺寸标签。
        let outer = previous.union(next).insetBy(dx: -7, dy: -7)
        let inner = previous.intersection(next).insetBy(dx: 7, dy: 7)
        if inner.isEmpty {
            setNeedsDisplay(outer)
        } else {
            setNeedsDisplay(outer.divided(atDistance: inner.minX - outer.minX, from: .minXEdge).slice)
            setNeedsDisplay(outer.divided(atDistance: outer.maxX - inner.maxX, from: .maxXEdge).slice)
            setNeedsDisplay(outer.divided(atDistance: inner.minY - outer.minY, from: .minYEdge).slice)
            setNeedsDisplay(outer.divided(atDistance: outer.maxY - inner.maxY, from: .maxYEdge).slice)
        }
        for rect in [previous, next] {
            setNeedsDisplay(CGRect(x: rect.midX - 200, y: labelY(rect) - 8, width: 400, height: 40))
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard let drag, let session else { return }
        mouseDragged(with: event)
        self.drag = nil
        let valid = selection.width >= 4 && selection.height >= 4
        if !valid {
            // 拖拽期间不更新悬停。松手时按当前显示器重新验证按下时的窗口。
            if case .fresh = drag.kind, let previous = snappedWindow, let (snapped, rect) = snapTarget(),
                previous.windowID == snapped.windowID,
                previous.owningApplication?.processID == snapped.owningApplication?.processID {
                selection = rect.integral.intersection(bounds)
                session.shot.sourceApp = snapped.owningApplication?.applicationName
                session.shot.targetPID = snapped.owningApplication?.processID
                session.clickedWindow = snapped
                snappedWindow = nil
                snappedRect = .zero
                canvas?.frame = selection
                session.updateArea(selection)
                if session.shot.scroll != nil, !event.modifierFlags.contains(.shift) {
                    session.confirm()
                    return
                }
                placeBar()
                showBar()
                window?.invalidateCursorRects(for: self)
                needsDisplay = true
                return
            }
            selection = drag.initial
            canvas?.frame = selection
            needsDisplay = true
        }
        snappedWindow = nil
        snappedRect = .zero
        // 滚动截图选完立即开始，按住 ⇧ 松手可先调整选区。
        if case .fresh = drag.kind, session.mode == .shot, session.instantShot || session.shot.scroll != nil,
            !event.modifierFlags.contains(.shift), valid,
            session.inlineEditor == nil {
            if session.multiArea {
                showBar()
                session.collect()
            } else { session.confirm() }
            return
        }
        session.updateArea(selection)
        if session.inspecting { session.inspecting = false }
        showBar()
        placeBar()
        window?.invalidateCursorRects(for: self)
    }
    override func rightMouseDown(with event: NSEvent) { session?.cancel() }
    fileprivate func updateLoupe() {
        guard let session, session.inspecting, session.canInspect,
            let frame = session.frame(for: display), !barShown || bar?.frame.contains(cursorPoint) != true else {
            loupe?.isHidden = true
            return
        }
        if loupe == nil {
            let view = PixelLoupe(frame: CGRect(x: 0, y: 0, width: 162, height: 188))
            view.wantsLayer = true
            addSubview(view, positioned: .below, relativeTo: bar)
            loupe = view
        }
        loupe?.show(frame, at: cursorPoint, in: bounds)
    }
    func handleCommand(_ event: NSEvent) -> Bool {
        guard let session, session.inlineEditor?.canvas?.isEditingText != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let code = Int(event.keyCode)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if session.multiArea && !session.hasArea && flags == .command && key == "z" {
            session.removeLastRegion()
            return true
        }
        if session.canQuickWindowAction, !event.isARepeat {
            if flags == .command && (code == kVK_ANSI_C || key == "c") {
                session.confirm(action: .clipboard)
                return true
            }
            if flags == [.command, .option] && code == kVK_ANSI_C {
                session.confirm(action: .copyPath)
                return true
            }
        }
        guard let model = session.inlineEditor else { return false }
        if flags == [.command, .option] && code == kVK_ANSI_C {
            session.confirm(action: .copyPath)
            return true
        }
        switch (flags, key) {
        case (.command, "c"): session.confirm(action: .clipboard)
        case (.command, "s"): session.confirm(action: .file)
        case (.command, "z"): model.undo()
        case ([.command, .shift], "z"): model.undo(true)
        default: return false
        }
        return true
    }
    override func keyDown(with event: NSEvent) {
        guard let session else { return }
        if handleCommand(event) { return }
        if session.inlineEditor?.canvas?.isEditingText == true { return }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if key == "c", session.inspecting, flags.isEmpty || flags == .shift,
            let loupe, !loupe.isHidden, let sample = loupe.sample {
            do {
                let value = flags == .shift ? sample.rgb : sample.hex
                try ClipboardRequest(colorPasteboard).write([value as NSString])
                session.inspecting = false
                if !session.multiArea && !session.hasArea && drag == nil { session.cancel() }
                Studio.shared.showScanNotice(Self.colorCopiedNotice(value), on: screen)
            } catch { NSSound.beep() }
            return
        }
        if session.annotating {
            if let model = session.inlineEditor, drag == nil, !event.isARepeat,
                flags.intersection([.command, .control, .option]).isEmpty {
                if Int(event.keyCode) == kVK_ANSI_LeftBracket || key == "[" {
                    _ = model.adjustStyleSize(by: -1)
                    return
                }
                if Int(event.keyCode) == kVK_ANSI_RightBracket || key == "]" {
                    _ = model.adjustStyleSize(by: 1)
                    return
                }
                if let tool = DrawingTool.allCases.first(where: { $0.key == key }), tool != .crop {
                    model.choose(tool)
                    return
                }
                if key == "e" {
                    session.toggleAnnotationTools()
                    return
                }
            }
        } else {
            if session.canQuickWindowAction, drag == nil, flags.isEmpty, !event.isARepeat {
                if key == "p" {
                    session.confirm(command: .pin)
                    return
                }
                if key == "o" {
                    session.confirm(command: .text)
                    return
                }
            }
            if session.canInspect, flags.isEmpty, key == "z", !event.isARepeat {
                session.inspecting.toggle()
                return
            }
            if key == "b", session.canCollect, drag == nil, flags.isEmpty, !event.isARepeat {
                session.collect()
                return
            }
            if session.reviewing, !session.shot.isPrivate, drag == nil, flags.isEmpty, !event.isARepeat {
                if key == "e" {
                    session.toggleAnnotationTools()
                    return
                }
                // 选区确认后直接按 A / R / T / M 一步进入标注并激活对应工具。
                if let directTool = Self.directAnnotationTool(for: key) {
                    session.setAnnotating(true, tool: directTool)
                    return
                }
                if !session.multiArea {
                    if key == "l" {
                        session.startScroll(.down)
                        return
                    }
                    if let command = SelectionCommand.allCases.first(where: { $0.key == key }) {
                        session.confirm(command: command)
                        return
                    }
                }
            }
        }
        switch event.keyCode {
        case 53:
            if session.inspecting {
                session.inspecting = false
            } else if let drag {
                selection = drag.initial
                self.drag = nil
                canvas?.frame = selection
                showBar()
                needsDisplay = true
            } else {
                session.cancel()
            }
        case 36, 76:
            if drag == nil && !event.isARepeat { session.confirm() }
        case 48, 49:
            if flags.isEmpty && drag == nil && !event.isARepeat {
                session.select(session.scope == .window ? .area : .window)
            }
        case 123...126:
            guard session.scope == .area, !selection.isEmpty, drag == nil, flags.intersection([.command, .control]).isEmpty else { return }
            let resize = flags.contains(.option)
            let d: CGFloat = flags.contains(.shift) && !resize ? 10 : 1
            let dx: CGFloat = event.keyCode == 123 ? -d : event.keyCode == 124 ? d : 0
            let dy: CGFloat = event.keyCode == 126 ? -d : event.keyCode == 125 ? d : 0
            var r = selection.offsetBy(dx: dx, dy: dy)
            if resize {
                // ⌥ 向外扩展对应的边，增加 ⇧ 改为向内收缩。
                let step: CGFloat = flags.contains(.shift) ? -1 : 1
                r = selection
                if dx < 0 { r.origin.x -= step }
                if dy < 0 { r.origin.y -= step }
                r.size.width += abs(dx) * step
                r.size.height += abs(dy) * step
            }
            if r.width >= 4 && r.height >= 4 && bounds.contains(r) {
                selection = r
                canvas?.frame = r
                placeBar()
                needsDisplay = true
            }
        default: break
        }
    }
    static func directAnnotationTool(for key: String?) -> DrawingTool? {
        switch key {
        case "a": return .arrow
        case "r": return .rect
        case "t": return .text
        case "m": return .mosaic
        default: return nil
        }
    }

    private func labelY(_ rect: CGRect) -> CGFloat {
        rect.isEmpty || rect.minY < 65
            ? max(50, screen.frame.maxY - visibleFrame.maxY + 16) : rect.minY - 31
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let session else { return }
        let highlighted = (session.scope == .area && selection.isEmpty && !snappedRect.isEmpty) ? snappedRect : selection
        // 没有冻结画面时留一层几乎透明的底色，否则鼠标事件会穿过去。
        let clear = session.frame(for: display) == nil ? NSColor.white.withAlphaComponent(0.008) : .clear
        let plain = session.collected.isEmpty
        if plain {
            // 直接写入整屏遮罩再挖出选区，比逐像素混合快得多。
            selectionDim.setFill()
            bounds.fill(using: .copy)
            clear.setFill()
            highlighted.intersection(bounds).fill(using: .copy)
        } else if session.frame(for: display) == nil {
            clear.setFill()
            bounds.fill(using: .copy)
        }
        for (index, item) in session.collected.enumerated() where item.display == display.displayID {
            let outline = NSBezierPath(rect: item.box.insetBy(dx: -1, dy: -1))
            Theme.tint.setStroke()
            outline.lineWidth = 2
            outline.stroke()
            let tag = CGRect(x: item.box.minX, y: item.box.minY, width: 22, height: 22)
            ModaTheme.nsAccentFill.setFill()
            NSBezierPath(ovalIn: tag).fill()
            let label = NSAttributedString(string: String(index + 1), attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
            label.draw(at: tag.center.offset(-label.size().width / 2, -label.size().height / 2))
        }
        drawSelection(highlighted, within: plain ? nil : bounds, knob: session.scope == .area && !selection.isEmpty ? 9 : 0)
        var label: String
        if session.scope == .area && selection.isEmpty {
            if session.inspecting {
                label = tr("C 复制 HEX　⇧C 复制 RGB　Esc 退出取色")
            } else if session.multiArea {
                label = session.instantShot ? tr("拖动添加　⇧ 标注　回车完成　Esc 取消全部") : tr("框选后按 B 添加　回车完成　Esc 取消全部")
            } else if let appName = snappedWindow?.owningApplication?.applicationName, !snappedRect.isEmpty {
                label = "\(appName) · \(session.shot.scroll == nil ? tr("单击选窗　拖拽框选") : tr("单击开始长图　拖动框选"))"
            } else if session.shot.scroll != nil {
                label = tr("单击窗口或拖动框选，松手开始　⇧ 先调整　Esc 取消")
            } else if session.mode == .shot {
                label = session.instantShot ? tr("拖动截图　⇧ 保留选区　空格/Tab 切换窗口　Esc 取消") : tr("拖动选区　回车截图　空格/Tab 切换窗口　Esc 取消")
                if session.canInspect && bounds.width >= 720 { label += "　" + tr("Z 取色") }
            } else {
                label = tr("拖动选择录制范围　空格/Tab 切换窗口　Esc 取消")
            }
        } else if session.scope == .window {
            label = hovered?.owningApplication?.applicationName ?? tr("点选一个窗口")
        } else if session.scope == .display {
            label = tr("点按此屏幕或按回车确认")
        } else {
            label =
                "\(Int(selection.width*screen.backingScaleFactor)) × \(Int(selection.height*screen.backingScaleFactor)) px"
        }
        let text = NSAttributedString(
            string: label,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
                .foregroundColor: NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0),
            ])
        let size = text.size()
        var x = (selection.isEmpty ? bounds.midX : selection.midX) - size.width / 2
        x = max(14, min(bounds.maxX - size.width - 14, x))
        let y = labelY(selection)
        let frame = CGRect(x: x - 11, y: y - 5, width: size.width + 22, height: size.height + 10)
        let pill = NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2)
        NSColor(srgbRed: 28.0 / 255.0, green: 30.0 / 255.0, blue: 36.0 / 255.0, alpha: 0.88).setFill()
        pill.fill()
        NSColor.black.withAlphaComponent(0.35).setStroke()
        pill.lineWidth = 1
        pill.stroke()
        let innerPill = NSBezierPath(
            roundedRect: frame.insetBy(dx: 1, dy: 1),
            xRadius: max(1, frame.height / 2 - 1),
            yRadius: max(1, frame.height / 2 - 1)
        )
        NSColor.white.withAlphaComponent(0.14).setStroke()
        innerPill.lineWidth = 1
        innerPill.stroke()
        text.draw(at: CGPoint(x: x, y: y))
    }
}

struct BarPillButton: View {
    let symbol: String
    let glyph: ActionGlyph?
    let label: String?
    let title: String
    var active = false
    var badge = false
    let trailingPadding: CGFloat?
    let perform: () -> Void
    @ViewState private var hover = false

    init(
        symbol: String,
        label: String?,
        title: String,
        active: Bool = false,
        badge: Bool = false,
        trailingPadding: CGFloat? = nil,
        perform: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.glyph = nil
        self.label = label
        self.title = title
        self.active = active
        self.badge = badge
        self.trailingPadding = trailingPadding
        self.perform = perform
    }

    init(
        glyph: ActionGlyph,
        label: String?,
        title: String,
        active: Bool = false,
        badge: Bool = false,
        trailingPadding: CGFloat? = nil,
        perform: @escaping () -> Void
    ) {
        self.symbol = ""
        self.glyph = glyph
        self.label = label
        self.title = title
        self.active = active
        self.badge = badge
        self.trailingPadding = trailingPadding
        self.perform = perform
    }

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 4) {
                if let glyph {
                    ActionGlyphView(glyph: glyph, size: 15.5, strokeWidthRatio: 1.9 / 24.0)
                } else {
                    Image(systemName: symbol).font(.system(size: 13, weight: .regular))
                }
                if let label {
                    Text(label).font(.system(size: 12, weight: active ? .semibold : .medium)).lineLimit(1).fixedSize()
                }
            }
            .padding(.leading, label == nil ? 0 : 8)
            .padding(.trailing, trailingPadding ?? (label == nil ? 0 : 8))
            .frame(minWidth: 26, minHeight: 26)
            .foregroundStyle(active ? Theme.accent : Color.white.opacity(hover ? 1.0 : 0.84))
            .background(
                active ? Theme.accent.opacity(0.22) : Color.white.opacity(hover ? 0.10 : 0),
                in: Capsule(style: .circular))
            .overlay(
                Capsule(style: .circular).strokeBorder(active ? Theme.accent.opacity(0.45) : .clear, lineWidth: 0.5))
            .overlay(alignment: .topTrailing) {
                if badge {
                    Circle().fill(Theme.accent).frame(width: 4.5, height: 4.5).offset(x: -3, y: 3)
                }
            }
            .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { hover = $0 }
    }
}

struct CaptureBarTrailing: Equatable {
    enum PrimaryKind: Equatable {
        case copy, save, edit, done

        var symbol: String {
            switch self {
            case .copy: "square.on.square"
            case .save: "square.and.arrow.down"
            case .edit: "square.and.pencil"
            case .done: "checkmark"
            }
        }

        var glyph: ActionGlyph {
            switch self {
            case .copy: .copy
            case .save: .save
            case .edit: .edit
            case .done: .check
            }
        }
    }
    let showSaveIcon: Bool
    let showCopyIcon: Bool
    let showEditButton: Bool
    let primaryKind: PrimaryKind
    let primaryTitle: String

    static func resolve(for action: ScreenshotAction, compact: Bool = false) -> Self {
        switch action {
        case .clipboard:
            return Self(showSaveIcon: true, showCopyIcon: false, showEditButton: true,
                        primaryKind: .copy, primaryTitle: tr("复制"))
        case .file:
            return Self(showSaveIcon: false, showCopyIcon: true, showEditButton: true,
                        primaryKind: .save, primaryTitle: tr("保存"))
        case .copyPath:
            return Self(showSaveIcon: true, showCopyIcon: false, showEditButton: true,
                        primaryKind: .copy, primaryTitle: tr("复制路径"))
        case .copyPathAndPreview:
            return Self(showSaveIcon: true, showCopyIcon: false, showEditButton: true,
                        primaryKind: .done, primaryTitle: tr("完成"))
        case .annotate:
            return Self(showSaveIcon: true, showCopyIcon: true, showEditButton: false,
                        primaryKind: .edit, primaryTitle: tr("编辑"))
        case .preview:
            return Self(showSaveIcon: true, showCopyIcon: true, showEditButton: true,
                        primaryKind: .done, primaryTitle: tr("完成"))
        case .copyAndPreview:
            return Self(showSaveIcon: true, showCopyIcon: false, showEditButton: true,
                        primaryKind: .done, primaryTitle: tr("完成"))
        default:
            let editPrimary = action.destination == .editor
            let onlyCopy = action.destination == .stay && action.copies && !action.saves
            let onlySave = action.destination == .stay && action.saves && !action.copies
            let kind: PrimaryKind = editPrimary ? .edit : (onlySave ? .save : (onlyCopy ? .copy : .done))
            let title: String
            switch kind {
            case .edit: title = tr("编辑")
            case .save: title = tr("保存")
            case .copy: title = action.copyFormat == .path ? tr("复制路径") : tr("复制")
            case .done: title = compact ? tr("完成") : action.title
            }
            return Self(
                showSaveIcon: !action.saves,
                showCopyIcon: !action.copies,
                showEditButton: !editPrimary,
                primaryKind: kind,
                primaryTitle: title
            )
        }
    }
}

struct CaptureBar: View {
    static let expandedHeight: CGFloat = 34 + 6 + 40
    @ObservedObject var session: SelectionSession
    @ObservedObject var settings: ScreenshotSettings
    let availableWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(session: SelectionSession, availableWidth: CGFloat) {
        self.session = session
        self.settings = session.settings
        self.availableWidth = availableWidth
    }

    private var compactBar: Bool { availableWidth < 860 }
    private var trailing: CaptureBarTrailing { CaptureBarTrailing.resolve(for: session.shot.action, compact: compactBar) }

    var body: some View {
        let below = session.annotationPanel == .quick && session.quickOptionsBelow
        VStack(spacing: 6) {
            if !below { annotationRow }
            actionRow
                .padding(.horizontal, 6).padding(.vertical, 4)
                .darkHUDSurface(Capsule(style: .circular))
            if below { annotationRow }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: session.annotationPanel)
        .foregroundStyle(Color.white.opacity(0.95))
        .environment(\.appearsActive, true)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private var annotationRow: some View {
        if session.reviewing, session.annotating, let model = session.inlineEditor {
            let expanded = session.annotationPanel == .allTools
            SelectionTools(model: model, compact: availableWidth < 960, showsAllTools: expanded)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .darkHUDSurface(Capsule(style: .circular))
                .padding(.leading, expanded || compactBar ? 0 : 34)
                .frame(maxWidth: .infinity, alignment: expanded || compactBar ? .center : .leading)
                .transition(.opacity)
        }
    }

    @ViewBuilder private var actionRow: some View {
        HStack(spacing: session.reviewing ? 3 : 5) {
            CaptureBarIconButton(glyph: .close, title: tr("取消　Esc")) { session.cancel() }
            if session.multiArea {
                CaptureBarDivider()
                if session.reviewing {
                    annotateToggle
                    CaptureBarIconButton(symbol: "rectangle.stack.badge.plus", title: tr("添加并继续框选　B")) { session.collect() }
                } else {
                    Label(Shortcut.multiArea.title, systemImage: "rectangle.stack.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                    CaptureBarIconButton(symbol: "arrow.uturn.backward", title: tr("撤销上个选区　⌘Z")) { session.removeLastRegion() }
                        .disabled(session.collected.isEmpty)
                }
            } else if session.shot.isPrivate {
                Label(tr("隐私截图"), systemImage: "lock.shield")
                    .font(.system(size: 12, weight: .medium))
                scopes
            } else if session.reviewing {
                CaptureBarDivider()
                directAnnotationStrip
                CaptureBarDivider()
                postScrollControl
                BarPillButton(
                    glyph: .ocr,
                    label: compactBar ? nil : tr("OCR"),
                    title: SelectionCommand.text.title + "　" + SelectionCommand.text.key.uppercased(),
                    badge: settings.ocrCodeMode
                ) { session.confirm(command: .text) }
                .contextMenu {
                    Toggle(tr("代码模式"), isOn: $settings.ocrCodeMode)
                }
                BarPillButton(
                    glyph: .pin,
                    label: compactBar ? nil : tr("贴图"),
                    title: SelectionCommand.pin.title + "　" + SelectionCommand.pin.key.uppercased()
                ) { session.confirm(command: .pin) }
                overflowMenu
                CaptureBarDivider()
                if session.canDragSelection {
                    ScreenshotDragButton(origin: .selection(session))
                        .frame(width: 26, height: 26)
                }
                if trailing.showSaveIcon {
                    CaptureBarIconButton(symbol: "", glyph: .save, title: tr("保存图片　⌘S")) {
                        session.confirm(action: .file)
                    }
                }
                if trailing.showCopyIcon {
                    CaptureBarIconButton(symbol: "", glyph: .copy, title: tr("复制图片　⌘C")) {
                        session.confirm(action: .clipboard)
                    }
                }
                if trailing.showEditButton {
                    BarPillButton(
                        glyph: .edit,
                        label: compactBar ? nil : tr("编辑"),
                        title: tr("在编辑器中打开")
                    ) { session.confirm(action: .annotate) }
                }
            } else if let quick = session.quickCommand {
                Image(systemName: quick.symbol).font(.system(size: 13, weight: .regular))
            } else {
                modeSwitcher
                CaptureBarDivider()
                scopes
                CaptureBarDivider()
                if session.mode == .video {
                    CaptureBarIconButton(symbol: settings.recordMic ? "mic.fill" : "mic.slash", title: tr("麦克风"), active: settings.recordMic) {
                        settings.recordMic.toggle()
                    }
                    CaptureBarIconButton(
                        symbol: settings.recordSystemAudio ? "speaker.wave.2.fill" : "speaker.slash", title: tr("系统声音"),
                        active: settings.recordSystemAudio
                    ) { settings.recordSystemAudio.toggle() }
                }
                overflowMenu
            }
            Button { session.confirm() } label: {
                HStack(spacing: 4.5) {
                    if let glyph = confirmGlyph {
                        ActionGlyphView(glyph: glyph, size: 14, strokeWidthRatio: 2.1 / 24.0)
                    }
                    Text(confirmTitle).lineLimit(1)
                }
                .frame(minWidth: 42, maxWidth: max(56, min(136, availableWidth - 460)))
            }.primaryAction(session.mode.isMovie ? .red : Theme.accentFill, height: 26)
                .help(confirmHelp)
                .disabled(session.scope == .area && !session.hasArea && session.collected.isEmpty)
        }
    }

    static func directAnnotationTools(compact: Bool, configured: [DrawingTool] = ScreenshotSettings.defaultQuickTools) -> [DrawingTool] {
        compact ? Array(configured.prefix(3)) : configured
    }

    static func directToolTooltip(for tool: DrawingTool, annotating: Bool) -> String {
        if !annotating, SelectionView.directAnnotationTool(for: tool.key) != tool {
            return tool == .pen ? tr("画笔（标注中 P）") : tr(tool.rawValue)
        }
        return tr(tool.rawValue) + "　" + tool.key.uppercased()
    }

    static func directToolGlyph(for tool: DrawingTool) -> ActionGlyph? {
        switch tool {
        case .arrow: .arrow
        case .rect: .rect
        case .text: .text
        default: tool.toolbarGlyph
        }
    }

    static func annotateToggleGlyph(expanded: Bool) -> ActionGlyph {
        expanded ? .chevronDown : .chevronUp
    }

    @ViewBuilder private var directAnnotationStrip: some View {
        HStack(spacing: 1) {
            if let model = session.inlineEditor {
                ForEach(Self.directAnnotationTools(compact: compactBar, configured: settings.quickTools), id: \.self) { tool in
                    DirectToolButton(
                        model: model, tool: tool, annotating: session.annotating,
                        title: Self.directToolTooltip(for: tool, annotating: session.annotating)
                    ) {
                        session.toggleQuickTool(tool)
                    }
                }
            }
            annotateToggle
        }
    }

    var shortcutHint: String {
        if session.hasHoveredWindow && session.canQuickWindowAction {
            return compactBar
                ? tr("⌘C 复制　O 文字　P 贴图　↩ 截图")
                : tr("单击/↩ 截图　⌘C 复制　O 文字　P 贴图　空格 区域　Esc 取消")
        }
        if session.annotationPanel == .quick {
            return tr("[ / ] 粗细　⌘Z 撤销　E 展开全部工具　↩ 完成　Esc 取消")
        }
        if session.annotating {
            return compactBar
                ? tr("V/A/R/O/T 切换工具　E 收起工具　Esc 取消")
                : tr("V/A/R/O/T/M 切换工具　[ / ] 粗细　⌘Z 撤销　E 收起工具　↩ 完成　Esc 取消")
        }
        return compactBar
            ? tr("A/R/T/M 标注　L 长图　O 文字　P 贴图　↩ 完成")
            : tr("A/R/T/M 标注　E 展开全部工具　L 长图　O 文字　P 贴图　↩ 完成　Esc 取消")
    }

    private var annotateToggle: some View {
        let expanded = session.annotationPanel == .allTools
        return CaptureBarExpandButton(
            glyph: Self.annotateToggleGlyph(expanded: expanded),
            title: expanded ? tr("收起标注工具　E") : tr("展开标注工具　E"),
            active: expanded,
            badge: !session.annotating && session.hasAnnotations
        ) {
            session.toggleAnnotationTools()
        }
    }

    private static var darkAccentNSColor: NSColor {
        guard let dark = NSAppearance(named: .darkAqua) else { return Theme.tint }
        var resolved = Theme.tint
        dark.performAsCurrentDrawingAppearance {
            resolved = NSColor(cgColor: Theme.tint.cgColor) ?? Theme.tint
        }
        return resolved
    }

    private var modeSwitcher: some View {
        HStack(spacing: 2) {
            modeSegment(
                title: tr("截图"), symbol: Mode.shot.symbol,
                active: session.mode == .shot && session.shot.scroll == nil
            ) {
                session.selectCaptureMode(.shot, scroll: nil)
            }
            HStack(spacing: 0) {
                modeSegment(
                    title: tr("长图"), symbol: session.shot.scroll?.symbol ?? ScrollAxis.down.symbol,
                    glyph: .scrollCapture,
                    active: session.mode == .shot && session.shot.scroll != nil
                ) {
                    session.selectCaptureMode(.shot, scroll: session.shot.scroll ?? .down)
                }
                .contextMenu {
                    ForEach(ScrollAxis.allCases, id: \.self) { axis in
                        Button {
                            session.selectCaptureMode(.shot, scroll: axis)
                        } label: {
                            Label(tr(axis.rawValue), systemImage: axis.symbol)
                        }
                    }
                }
                if session.mode == .shot && session.shot.scroll != nil {
                    Menu {
                        ForEach(ScrollAxis.allCases, id: \.self) { axis in
                            Button {
                                session.selectCaptureMode(.shot, scroll: axis)
                            } label: {
                                Label(tr(axis.rawValue), systemImage: axis.symbol)
                            }
                        }
                    } label: {
                        Image(nsImage: ActionGlyph.chevronDown.image(size: 10, strokeWidthRatio: 2.2 / 24.0, color: Self.darkAccentNSColor))
                            .renderingMode(.original)
                            .frame(width: 18, height: 22)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(tr("选择滚动方向")).accessibilityLabel(tr("选择滚动方向"))
                }
            }
            if session.allowsRecording {
                modeSegment(title: tr("GIF"), symbol: Mode.gif.symbol, active: session.mode == .gif) {
                    session.selectCaptureMode(.gif)
                }
                modeSegment(title: tr("视频"), symbol: Mode.video.symbol, active: session.mode == .video) {
                    session.selectCaptureMode(.video)
                }
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.08), in: Capsule(style: .circular))
    }

    private func modeSegment(title: String, symbol: String, glyph: ActionGlyph? = nil, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if !compactBar {
                    if let glyph {
                        ActionGlyphView(glyph: glyph, size: 13.5, strokeWidthRatio: 2.0 / 24.0)
                    } else {
                        Image(systemName: symbol).font(.system(size: 11.5, weight: .medium))
                    }
                }
                Text(title).font(.system(size: 12.5, weight: active ? .semibold : .medium)).lineLimit(1).fixedSize()
            }
            .padding(.horizontal, compactBar ? 7 : 8)
            .frame(height: 22)
            .foregroundStyle(active ? Theme.accent : Color.white.opacity(0.86))
            .background(active ? Theme.accent.opacity(0.22) : .clear, in: Capsule(style: .circular))
            .overlay(Capsule(style: .circular).strokeBorder(active ? Theme.accent.opacity(0.45) : .clear, lineWidth: 0.5))
            .contentShape(Capsule(style: .circular))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var postScrollControl: some View {
        HStack(spacing: 0) {
            BarPillButton(
                glyph: .scrollCapture,
                label: compactBar ? nil : tr("滚动长图"),
                title: tr("滚动截图（向下）　L"),
                trailingPadding: compactBar ? 0 : 3
            ) {
                session.startScroll(.down)
            }
            .contextMenu { scrollDirectionItems }
            Menu {
                scrollDirectionItems
            } label: {
                Image(nsImage: ActionGlyph.chevronDown.image(size: 10, strokeWidthRatio: 2.2 / 24.0, color: NSColor.white.withAlphaComponent(0.62)))
                    .renderingMode(.original)
                    .frame(width: compactBar ? 14 : 16, height: 26, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(tr("选择滚动方向")).accessibilityLabel(tr("选择滚动方向"))
        }
    }

    @ViewBuilder private var scrollDirectionItems: some View {
        ForEach(ScrollAxis.allCases, id: \.self) { axis in
            Button { session.startScroll(axis) } label: {
                Label(tr(axis.rawValue), systemImage: axis.symbol)
            }
        }
    }

    private var overflowMenu: some View {
        Menu {
            if session.canCollect {
                Button { session.collect() } label: {
                    Label(session.reviewing ? tr("添加并继续框选　B") : tr("连续框选　B"), systemImage: "rectangle.stack.badge.plus")
                }
            }
            if session.reviewing {
                Toggle(tr("OCR 代码模式"), isOn: $settings.ocrCodeMode)
                ForEach([SelectionCommand.qr, .privacy], id: \.self) { command in
                    Button { session.confirm(command: command) } label: {
                        Label(command.title + "　" + command.key.uppercased(), systemImage: command.symbol)
                    }
                }
                Divider()
            }
            if session.canInspect {
                Toggle(tr("放大镜与取色　Z"), isOn: $session.inspecting)
            }
            if session.quickCommand == nil {
                captureOptions
            }
        } label: {
            if session.reviewing {
                CaptureBarMoreLabel(delay: session.delay)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .regular))
                    if session.mode.isMovie {
                        Text("\(session.mode == .gif ? settings.gifFPS : settings.videoFPS) fps")
                            .font(.system(size: 12, weight: .medium))
                    } else if availableWidth >= 780 {
                        Text(session.shot.action.title)
                            .font(.system(size: 12, weight: .medium))
                    }
                    if session.delay > 0 { Text(tr("%ld 秒", session.delay)).font(.system(size: 12, weight: .medium)) }
                }
                .frame(minHeight: 26)
                .contentShape(Rectangle())
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(session.reviewing ? .hidden : .visible)
        .fixedSize()
        .tint(Color.white.opacity(0.84))
        .accessibilityLabel(optionsTitle).help(optionsTitle)
    }

    private var optionsTitle: String { session.reviewing ? tr("更多操作") : tr("捕捉选项与倒计时") }

    @ViewBuilder private var captureOptions: some View {
        if session.reviewing {
            if session.allowsRecording {
                Menu(tr("选择捕捉方式")) { modes }
            }
            scopes
            Divider()
        }
        Picker(tr("倒计时"), selection: $session.delay) {
            Text(tr("立即")).tag(0)
            Text(tr("3 秒")).tag(3)
            Text(tr("5 秒")).tag(5)
        }
        if session.mode.isMovie {
            let gif = session.mode == .gif
            RecordingQuality(
                gif: gif,
                fps: gif ? $settings.gifFPS : $settings.videoFPS,
                size: gif ? $settings.gifSize : $settings.videoSize,
                inMenu: true
            )
            Divider()
            Toggle(tr("显示指针"), isOn: Binding(get: { !settings.recordHideCursor }, set: { settings.recordHideCursor = !$0 }))
            Toggle(tr("突出显示点击"), isOn: $settings.recordClicks).disabled(settings.recordHideCursor)
        } else {
            Divider()
            Picker(tr("仅本次截图"), selection: $session.shot.action) {
                ForEach(session.choices, id: \.self) { action in Text(action.title).tag(action) }
            }.pickerStyle(.inline)
            if session.scope == .window {
                Toggle(tr("窗口阴影"), isOn: $session.shot.windowShadow)
                Toggle(tr("透明背景"), isOn: $session.shot.windowClear)
            }
            Toggle(tr("包含鼠标指针"), isOn: $session.shot.includeCursor).disabled(session.shot.scroll != nil)
            if session.scope != .window {
                Toggle(tr("隐藏桌面图标"), isOn: $session.shot.hideDesktopIcons)
            }
        }
    }

    private var modes: some View {
        ForEach(Mode.allCases.filter { session.allowsRecording || !$0.isMovie }, id: \.self) { mode in
            Button {
                session.selectCaptureMode(mode, scroll: nil)
            } label: {
                Label(tr(mode.rawValue), systemImage: mode.symbol)
            }
        }
    }

    private var scopes: some View {
        ModaSegmentedPicker(tr("捕捉范围"), selection: Binding(get: { session.scope }, set: session.select),
                            options: Scope.allCases, capsule: true) { tr($0.rawValue) }
            .controlSize(.large)
    }

    private var confirmGlyph: ActionGlyph? {
        guard session.reviewing, !session.multiArea, session.quickCommand == nil, !session.shot.isPrivate else {
            return nil
        }
        return trailing.primaryKind.glyph
    }

    private var confirmTitle: String {
        if session.multiArea { return tr("完成（%ld）", session.batchCount) }
        if let quick = session.quickCommand { return quick.title }
        if session.shot.isPrivate { return tr("核对遮挡") }
        if session.mode.isMovie { return tr("开始录制") }
        if session.shot.scroll != nil { return tr("开始拼接") }
        guard session.reviewing else { return tr("截图") }
        return trailing.primaryTitle
    }

    private var confirmHelp: String {
        guard session.reviewing, session.quickCommand == nil, !session.multiArea, !session.shot.isPrivate else {
            return confirmTitle
        }
        return session.shot.action.title + "　↩"
    }
}

private struct CaptureBarDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.14))
            .frame(width: 0.5, height: 13)
            .padding(.horizontal, 3)
    }
}

private struct CaptureBarMoreLabel: View {
    let delay: Int
    @ViewState private var hovered = false

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: ActionGlyph.more.image(size: 15.5, strokeWidthRatio: 2.0 / 24.0, color: NSColor.white.withAlphaComponent(hovered ? 1.0 : 0.84)))
                .renderingMode(.original)
            if delay > 0 {
                Text(tr("%ld 秒", delay)).font(.system(size: 12, weight: .medium))
            }
        }
        .padding(.horizontal, delay > 0 ? 6 : 0)
        .frame(minWidth: 26, minHeight: 26)
        .foregroundStyle(Color.white.opacity(hovered ? 1.0 : 0.84))
        .background(Color.white.opacity(hovered ? 0.10 : 0), in: Capsule(style: .circular))
        .contentShape(Capsule(style: .circular))
        .onHover { hovered = $0 }
    }
}

private struct CaptureBarIconButton: View {
    var symbol: String = ""
    var glyph: ActionGlyph? = nil
    let title: String
    var active = false
    var size: CGFloat = 13
    var weight: Font.Weight = .regular
    let perform: () -> Void
    @ViewState private var hovered = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: perform) {
            Group {
                if let glyph {
                    ActionGlyphView(glyph: glyph, size: 15.5, strokeWidthRatio: 1.9 / 24.0)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: size, weight: weight))
                }
            }
            .frame(width: 26, height: 26)
                .foregroundStyle(active ? Color.white : Color.white.opacity(hovered && enabled ? 1.0 : 0.84))
                .background(
                    active ? Theme.accentFill : Color.white.opacity(hovered && enabled ? 0.10 : 0),
                    in: Circle()
                )
                .contentShape(Circle())
                .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { hovered = $0 }
    }
}

private struct CaptureBarExpandButton: View {
    let glyph: ActionGlyph
    let title: String
    let active: Bool
    let badge: Bool
    let perform: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: perform) {
            ActionGlyphView(glyph: glyph, size: 13.5, strokeWidthRatio: 2.1 / 24.0)
                .frame(width: 22, height: 22)
                .foregroundStyle(active ? Theme.accent : Color.white.opacity(hovered ? 1.0 : 0.86))
                .background(
                    active ? Theme.accent.opacity(0.22) : Color.white.opacity(hovered ? 0.15 : 0.08),
                    in: Circle()
                )
                .overlay(alignment: .topTrailing) {
                    if badge {
                        Circle().fill(Theme.accent).frame(width: 4.5, height: 4.5).offset(x: 0, y: 0)
                    }
                }
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .onHover { hovered = $0 }
    }
}

struct DirectToolButton: View {
    @ObservedObject var model: EditorModel
    let tool: DrawingTool
    let annotating: Bool
    private var isActive: Bool { annotating && model.tool == tool }
    let title: String
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if let glyph = CaptureBar.directToolGlyph(for: tool) {
                    ActionGlyphView(glyph: glyph, size: 15.5, strokeWidthRatio: 1.9 / 24.0)
                } else if let symbol = tool.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .regular))
                } else {
                    ActionGlyphView(glyph: .mosaic, size: 15.5, strokeWidthRatio: 1.9 / 24.0)
                }
            }
            .frame(width: 26, height: 26)
            .foregroundStyle(isActive ? Color.white : Color.white.opacity(hovered ? 1.0 : 0.84))
            .background(
                isActive ? Theme.accentFill : Color.white.opacity(hovered ? 0.10 : 0),
                in: Circle()
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .onHover { hovered = $0 }
    }
}
