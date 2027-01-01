import AVFoundation
import AppKit
import Carbon.HIToolbox
import Combine
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaPermissions
import ModaUpdate
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

final class MainWindow: NSWindow {
    var editor: EditorModel?
    var clip: ClipModel?
    var recentID: UUID?
    var toolbarUpdates = Set<AnyCancellable>()
    static func isTextResponder(_ responder: NSResponder?) -> Bool {
        responder is NSText || responder is NSTextView || responder is NSTextField
    }
    var isTextInputActive: Bool {
        editor?.canvas?.isEditingText == true || Self.isTextResponder(firstResponder)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == .command, event.keyCode == kVK_ANSI_Comma {
            Studio.shared.showSettings()
            return true
        }
        if isTextInputActive { return super.performKeyEquivalent(with: event) }
        if mods == [.command, .shift], event.keyCode == kVK_ANSI_C, let editor {
            editor.copyImage(close: true)
            return true
        }
        if mods == [.command, .option], event.keyCode == kVK_ANSI_C, let editor {
            editor.copyFilePath()
            return true
        }
        if mods == [.command, .shift], event.keyCode == kVK_ANSI_Z, let editor {
            editor.undo(true)
            return true
        }
        guard mods == .command else { return super.performKeyEquivalent(with: event) }
        if let editor, let zoom = ImageZoom.target(key: Int(event.keyCode), current: editor.zoomFactor) {
            editor.setZoom(zoom)
            return true
        }
        switch Int(event.keyCode) {
        case kVK_ANSI_C:
            if editor?.copyLiveTextSelection() == true { return true }
            editor?.copyImage()
            clip?.export(copy: true)
        case kVK_ANSI_S:
            editor?.save()
            clip?.export()
        case kVK_ANSI_D:
            guard let editor else { return super.performKeyEquivalent(with: event) }
            _ = editor.duplicateSelected()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard !event.isARepeat, let editor, !editor.isCropping, !editor.reporting, editor.rangeAction == nil,
                attachedSheet == nil
            else { return super.performKeyEquivalent(with: event) }
            editor.copyImage(close: true)
        case kVK_ANSI_V: Studio.shared.paste()
        case kVK_ANSI_O: Studio.shared.openFile()
        case kVK_ANSI_Z: editor?.undo()
        case kVK_ANSI_W: performClose(nil)
        case kVK_ANSI_Q: NSApp.terminate(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, let clip {
            clip.play()
        } else if event.keyCode == 53, editor?.liveTextActive == true {
            editor?.exitLiveText()
        } else if let canvas = editor?.canvas, !isTextInputActive, canvas.handleEditorKey(event) {
            return
        } else {
            super.keyDown(with: event)
        }
    }
}

final class MenuAction: NSMenuItem {
    let block: () -> Void
    init(_ text: String, _ symbol: String? = nil, action: @escaping () -> Void) {
        block = action
        super.init(title: text, action: #selector(run), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: text) }
    }
    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { block() }
}

private func studioDisplayReconfigurationCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard Studio.isRelevantDisplayReconfiguration(flags), let userInfo else { return }
    let studio = Unmanaged<Studio>.fromOpaque(userInfo).takeUnretainedValue()
    Task { @MainActor [weak studio] in
        studio?.handleDisplayReconfiguration(displayID: display, flags: flags)
    }
}

@MainActor
final class Studio: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    struct ScreenSnapshot: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
        var layoutKey: String { "\(displayID) \(frame) \(scale)" }
    }
    static let shared = Studio()
    let settings: ScreenshotSettings
    let recall: CaptureRecall
    private var startWindow: StartWindow?
    private var onboardingWindow: OnboardingWindow?
    let permissionMonitor = PermissionMonitor(kinds: [.screenCapture], screenCaptureRequiresRelaunch: true)
    var privacy: PrivacyReview?
    var privacyWindow: NSWindow?
    var libraryWindow: NSWindow?
    var batchWindow: NSWindow?
    var comparisonWindow: NSWindow?
    var comparisonLoad: Task<Void, Never>?
    var batchSaves = 0
    var conversion: Task<Void, Never>?
    let loginItem = LoginItemController(
        isAvailable: Bundle.main.bundleIdentifier == "com.modashot.capture"
            && Bundle.main.bundleURL.lastPathComponent == "modaShot.app"
    )
    private var settingsWindow: ModaSettingsWindow?
    private(set) var shortcutGuideWindow: ShortcutGuideWindow?
    private(set) var feedbackWindow: FeedbackWindow?
    private var restoreSettings = false
    let diagnostics: DiagnosticCenter
    private var diagnosticRun: DiagnosticRun?
    let keys: GlobalKeys
    private var status: NSStatusItem?
    private var selection: SelectionSession? {
        didSet {
            guard oldValue !== selection else { return }
            oldValue?.trace?.stop()
            oldValue?.trace = nil
            if let selection {
                selection.trace = DiagnosticSession(center: diagnostics, category: "selection", id: selection.diagnosticID)
                selection.recordSelectionEvent(selection.suspended ? "restoring" : "started")
            }
        }
    }
    let discarded = DiscardedCapture()
    private let displayCache = DisplayCaptureCache()
    var screenLayout = Studio.currentScreenLayout()
    private var loading: Task<Void, Never>?
    private var countdown: NSPanel?
    private var countdownID: UUID?
    private(set) var scanNotice: NSPanel?
    private(set) var scanNoticeText: String?
    private var cancelKeys: [UInt32] = []
    private var overlayCancelKeys: [UInt32] = []
    private var recorder: Recorder?
    let recordings: RecordingStore
    let drafts: DraftLibrary
    private(set) var previews: [PreviewCard] = []
    private(set) var pins: [PinnedImage] = []
    private(set) var clipPreview: RecordingPreview?
    private var activeScroll: (session: ScrollCapture, displayID: CGDirectDisplayID?)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var displayCallbackRegistered = false
    var transferring: [UUID: URL] = [:]
    var preview: PreviewCard? { previews.last }
    private var lastRegion: (CGDirectDisplayID, CGRect)?
    private var outputChanges: AnyCancellable?
    private static let historyDirectory = URL.applicationSupportDirectory.appendingPathComponent("modaShot/History")
    let store = HistoryStorage(directory: Studio.historyDirectory)
    private var historyWrite: Task<Void, Never>?
    private var windows: [MainWindow] = []
    private var hiddenWindows: [MainWindow] = []
    @Published private(set) var history: [Recent] = []
    let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent(
        "modaShot-" + UUID().uuidString, isDirectory: true)
    private var didOpen = false
    private var didFinishLaunching = false
    private var pendingOpenURLs: [URL] = []
    private struct PendingIntent {
        let id: UUID
        let codeMode: Bool?
        let timeoutTask: Task<Void, Never>
        let continuation: CheckedContinuation<String, Error>
    }
    private var pendingIntent: PendingIntent?
    private var previousApp: NSRunningApplication?
    @Published private var unsaved = Set<URL>()
    var hasUnsavedRecordings: Bool { !unsaved.isEmpty }
    var unexportedRecordings: [Recent] {
        history.filter { entry in
            guard case .recording(let clip) = entry.media else { return false }
            return clip.files.contains(where: unsaved.contains)
        }
    }
    func setRecorderForTest(_ value: Recorder?) {
        recorder = value
    }
    func setWindowsForTest(_ testWindows: [MainWindow]) {
        windows = testWindows
    }
    var hasActiveSelection: Bool { selection != nil }
    var hasActiveScroll: Bool { activeScroll != nil }
    var hasActiveLoading: Bool { loading != nil }
    func setSelectionForTest(_ value: SelectionSession?) {
        selection = value
    }
    func setLoadingForTest(_ task: Task<Void, Never>?) {
        loading = task
    }
    func setActiveScrollForTest(_ session: ScrollCapture?, displayID: CGDirectDisplayID? = nil) {
        activeScroll = session.map { ($0, displayID) }
    }
    private var savingScreenshots = 0
    private var openRequests = Set<UUID>()
    private var icon: NSImage?

    init(
        defaults: UserDefaults = .standard,
        drafts: DraftLibrary? = nil,
        recordings: RecordingStore? = nil,
        diagnostics: DiagnosticCenter = ModaShotDiagnostics.center
    ) {
        self.drafts = drafts ?? DraftLibrary()
        self.recordings = recordings ?? RecordingStore()
        self.diagnostics = diagnostics
        settings = ScreenshotSettings(defaults: defaults)
        recall = CaptureRecall(settings: settings)
        keys = GlobalKeys(defaults: defaults, diagnostics: diagnostics)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launch = AppLaunch.current()
        guard launch.claimInstance(onReopenFailure: { [weak self] error in
            self?.diagnostics.recordError(error, category: "launch", event: "reopen_failed")
        }) else { exit(0) }
        diagnosticRun = DiagnosticRun(center: diagnostics)
        diagnostics.info(
            category: "app",
            event: "launched",
            fields: ["mode": launch == .background ? "background" : "interactive"]
        )
        do {
            try FileManager.default.createDirectory(
                at: sessionURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            self.error(error)
            NSApp.terminate(nil)
            return
        }
        drafts.start(settings)
        let limits = settings.output
        savingScreenshots += 1
        historyWrite = Task {
            defer { savingScreenshots -= 1 }
            do {
                let restored = try await store.restore(limits: limits, session: sessionURL)
                let room = max(0, settings.output.count - history.count)
                let visible = settings.output.days == 0 ? 0 : room
                history.append(contentsOf: restored.prefix(visible).map { item in
                    let url = sessionURL.appendingPathComponent(item.id.uuidString + ".png")
                    let preview = ShotStore.previewPath(item.id, in: Self.historyDirectory)
                    return Recent(media: .image(PhotoEntry(saved: item, url: url, preview: preview)))
                })
            } catch { self.error(error) }
        }
        outputChanges = settings.$output.removeDuplicates { old, new in
            old.days == new.days && old.count == new.count && old.megabytes == new.megabytes
        }.dropFirst().sink { [weak self] limits in
            self?.updateHistory(limits)
        }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.status = status
        icon = statusIcon()
        updateStatus()
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshLanguage), name: ModaLocale.changedNotification, object: ModaLocale.shared)
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemLocaleChanged), name: NSLocale.currentLocaleDidChangeNotification,
            object: nil)
        buildMainMenu()
        keys.start()
        displayCache.warm(settings: settings)
        Task {
            let clips = await recordings.recover()
            for clip in clips {
                unsaved.formUnion(clip.files)
                remember(Recent(media: .recording(clip)))
            }
            cleanRecordings()
        }
        configureUpdateCenter()
        UpdateCenter.shared.start()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            workspaceCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSystemWillSleep() }
            },
            workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSystemDidWake() }
            },
        ]
        if CGDisplayRegisterReconfigurationCallback(
            studioDisplayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque()
        ) == .success {
            displayCallbackRegistered = true
        }
        let currentSession = sessionURL
        let tempRoot = FileManager.default.temporaryDirectory
        Task.detached(priority: .utility) {
            _ = Studio.sweepStaleTempFiles(in: tempRoot, currentSession: currentSession, protectedFiles: [], now: Date(), maxAge: 6 * 3600)
        }
        ModaAppearancePreference.shared.applyToApplication()
        didFinishLaunching = true
        if !pendingOpenURLs.isEmpty {
            let queued = pendingOpenURLs
            pendingOpenURLs.removeAll()
            openURLs(queued)
        }
        if !didOpen && launch == .interactive {
            if !settings.hasCompletedOnboarding || !ScreenCaptureAccess.preflight() {
                showOnboarding()
            }
        }
    }
    func configureUpdateCenter(_ center: UpdateCenter? = nil) {
        let target = center ?? .shared
        target.updateBlocker = { [weak self] in self?.updateBlocker }
        target.onEvent = diagnostics.updateEventHandler()
    }
    @objc private func systemLocaleChanged() { _ = ModaLocale.shared.refresh() }

    @objc private func refreshLanguage() {
        buildMainMenu()
        updateStatus()
        settingsWindow?.title = tr("modaShot 设置")
        onboardingWindow?.title = tr("欢迎使用 modaShot")
        shortcutGuideWindow?.title = tr("快捷键速查")
        feedbackWindow?.title = tr("反馈与问题报告")
        libraryWindow?.title = tr("搜索截图")
        comparisonWindow?.title = tr("双图对比")
        privacyWindow?.title = tr("核对遮挡")
        for window in windows { window.configureToolbar() }
    }

    private func buildMainMenu() {
        let menuBar = NSMenu()
        let appMenu = NSMenu(title: "modaShot")
        menuBar.addItem(withTitle: appMenu.title, action: nil, keyEquivalent: "").submenu = appMenu
        let preferences = MenuAction(tr("设置…")) { [weak self] in self?.showSettings() }
        preferences.keyEquivalent = ","
        appMenu.addItem(preferences)
        appMenu.addItem(MenuAction(tr("检测更新")) { [weak self] in self?.showUpdates() })
        appMenu.addItem(MenuAction(tr("反馈问题…")) { [weak self] in self?.showFeedback() })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: tr("隐藏 modaShot"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: tr("退出 modaShot"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(title: tr("编辑"), action: nil, keyEquivalent: "")
        let edit = NSMenu(title: tr("编辑"))
        for (name, action, key) in [
            (tr("剪切"), "cut:", "x"), (tr("复制"), "copy:", "c"), (tr("粘贴"), "paste:", "v"), (tr("全选"), "selectAll:", "a"),
            (tr("撤销"), "undo:", "z"),
        ] { edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key) }
        editItem.submenu = edit
        menuBar.addItem(editItem)
        // 搜索、批量、对比和核对窗口没有自行处理 ⌘W 与 ⌘M。
        let windowItem = NSMenuItem(title: tr("窗口"), action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: tr("窗口"))
        windowMenu.addItem(withTitle: tr("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: tr("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        menuBar.addItem(windowItem)
        NSApp.mainMenu = menuBar
    }
    func statusIcon() -> NSImage {
        let icon = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            NSColor.black.setStroke()
            let path = NSBezierPath()
            path.lineWidth = 2.3
            path.lineCapStyle = .round
            for corner in [CGPoint(x: 2.5, y: 2.5), CGPoint(x: 17.5, y: 17.5)] {
                let d: CGFloat = corner.x < 10 ? 1 : -1
                path.move(to: corner.offset(5.5 * d, 0))
                path.line(to: corner.offset(2 * d, 0))
                path.curve(
                    to: corner.offset(0, 2 * d), controlPoint1: corner.offset(0.9 * d, 0),
                    controlPoint2: corner.offset(0, 0.9 * d))
                path.line(to: corner.offset(0, 5.5 * d))
            }
            path.stroke()
            NSColor.black.setFill()
            NSBezierPath(ovalIn: CGRect(x: 7.6, y: 7.6, width: 4.8, height: 4.8)).fill()
            return true
        }
        icon.isTemplate = true
        return icon
    }
    private func updateStatus() {
        let button = status?.button
        button?.image =
            recorder == nil
            ? icon : NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: tr("正在录制"))
        button?.contentTintColor = recorder == nil ? nil : .systemRed
        button?.toolTip = recorder == nil ? tr("modaShot　截图与录屏") : tr("modaShot　正在录制，点按以暂停或停止")
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ target: NSMenu, _ name: String, _ sf: String, _ key: Shortcut? = nil, _ action: @escaping () -> Void) -> MenuAction {
            let entry = MenuAction(name, sf, action: action)
            if let key { keys.applyMenuShortcut(key, to: entry) }
            target.addItem(entry)
            return entry
        }
        func item(_ name: String, _ sf: String, _ key: Shortcut? = nil, _ action: @escaping () -> Void) {
            _ = add(menu, name, sf, key, action)
        }
        if let recorder {
            item(tr("停止录制　") + durationText(recorder.seconds), "stop.circle", .stop) { recorder.stop() }
            item(recorder.state == .paused ? tr("继续录制") : tr("暂停录制"), "pause.circle", .pause) { recorder.toggle() }
            item(tr("放弃录制"), "xmark.circle") { recorder.requestCancel() }
            return
        }
        if loading != nil || selection != nil {
            item(tr("取消捕捉"), "xmark") { self.cancelCapture() }
            return
        }
        if privacyWindow != nil {
            item(tr("核对遮挡"), "lock.shield") { self.showPrivacyWindow() }
            return
        }
        if discarded.available {
            item(tr("恢复放弃的截图"), "arrow.uturn.backward") { self.restoreDiscarded() }
            menu.addItem(.separator())
        }
        item(tr("区域截图"), "rectangle.dashed", .screenshot) { self.begin(.shot) }
        item(tr("窗口截图"), "macwindow", .window) { self.begin(.shot, scope: .window) }
        item(tr("全屏截图"), "display", .display) { self.begin(.shot, scope: .display) }
        item(Shortcut.scroll.title, ScrollAxis.down.symbol, .scroll) { self.begin(.shot, scroll: .down) }
        item(Shortcut.captureText.title, "text.viewfinder", .captureText) { self.handle(.captureText) }
        item(Shortcut.pinArea.title, "pin", .pinArea) { self.handle(.pinArea) }
        menu.addItem(.separator())
        item(tr("录 GIF"), Mode.gif.symbol, .gif) { self.begin(.gif) }
        item(tr("录视频"), Mode.video.symbol, .movie) { self.begin(.video) }
        menu.addItem(.separator())
        let more = NSMenuItem(title: tr("更多捕捉"), action: nil, keyEquivalent: "")
        more.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        let moreMenu = NSMenu()
        let scrollDirections = NSMenuItem(title: tr("滚动方向"), action: nil, keyEquivalent: "")
        scrollDirections.image = NSImage(systemSymbolName: ScrollAxis.down.symbol, accessibilityDescription: nil)
        let scrollMenu = NSMenu()
        for axis in [ScrollAxis.down, .up, .left, .right] {
            scrollMenu.addItem(MenuAction(tr(axis.rawValue), axis.symbol) { self.begin(.shot, scroll: axis) })
        }
        scrollDirections.submenu = scrollMenu
        moreMenu.addItem(scrollDirections)
        _ = add(moreMenu, Shortcut.multiArea.title, "rectangle.stack.badge.plus", .multiArea) { self.handle(.multiArea) }
        _ = add(moreMenu, tr("隐私截图"), "lock.shield", .privateShot) { self.handle(.privateShot) }
        _ = add(moreMenu, tr("重复上次选区"), "repeat", .repeatArea) { self.handle(.repeatArea) }
        let plans = NSMenuItem(title: tr("捕捉方案"), action: nil, keyEquivalent: "")
        plans.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: nil)
        let planMenu = NSMenu()
        for key in Shortcut.plans {
            guard let plan = settings.plan(key) else { continue }
            _ = add(planMenu, plan.title(for: key), plan.symbol, key) { self.handle(key) }
        }
        planMenu.addItem(.separator())
        planMenu.addItem(MenuAction(tr("编辑捕捉方案…"), "gearshape") {
            self.settings.revealPlans = true
            self.showShortcuts()
        })
        plans.submenu = planMenu
        moreMenu.addItem(plans)
        moreMenu.addItem(.separator())
        _ = add(moreMenu, tr("打开图片…"), "folder", nil, openFile)
        _ = add(moreMenu, tr("标注剪贴板图片"), "clipboard", nil, paste)
        _ = add(moreMenu, tr("双图对比…"), "rectangle.split.2x1", nil, chooseComparison)
        _ = add(moreMenu, tr("转换 GIF 或 MP4…"), "arrow.triangle.2.circlepath", nil, convertMovie)
        more.submenu = moreMenu
        menu.addItem(more)
        if !previews.isEmpty || clipPreview != nil || !pins.isEmpty { item(tr("关闭全部浮窗"), "xmark.circle", nil, closePreviews) }
        let after = NSMenuItem(title: tr("截图后"), action: nil, keyEquivalent: "")
        after.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)
        let choices = NSMenu()
        for action in settings.choices {
            let option = MenuAction(action.title) { [settings] in settings.action = action }
            option.state = settings.action == action ? .on : .off
            choices.addItem(option)
        }
        after.submenu = choices
        menu.addItem(after)
        addDrafts(to: menu)
        if !history.isEmpty {
            let recent = NSMenuItem(title: tr("最近捕捉"), action: nil, keyEquivalent: "")
            recent.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: nil)
            let list = NSMenu()
            if history.contains(where: { $0.historyPhoto != nil }) {
                list.addItem(MenuAction(tr("搜索截图…"), "magnifyingglass", action: showLibrary))
            }
            if let latest = lastScreenshot {
                func command(_ key: Shortcut, _ symbol: String) {
                    _ = add(list, key.title, symbol, key) { self.handle(key) }
                }
                command(.editLast, "pencil")
                command(.copyLast, "square.on.square")
                if recall.id == latest.id { command(.reframeLast, "crop") }
                if batchCandidates.count > 1 {
                    list.addItem(MenuAction(tr("批量处理截图…"), "square.stack") { self.showBatch() })
                }
                list.addItem(.separator())
            }
            for entry in history { list.addItem(MenuAction(entry.name, entry.symbol) { self.reopen(entry) }) }
            recent.submenu = list
            menu.addItem(recent)
        }
        menu.addItem(.separator())
        item(tr("快速启动器"), "viewfinder", nil, showStart)
        let preferences = MenuAction(tr("设置…"), "gearshape", action: showSettings)
        preferences.keyEquivalent = ","
        menu.addItem(preferences)
        item(tr("快捷键…"), "keyboard", nil, showShortcuts)
        let help = NSMenuItem(title: tr("帮助"), action: nil, keyEquivalent: "")
        help.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)
        let helpMenu = NSMenu()
        _ = add(helpMenu, tr("使用帮助"), "questionmark.circle", nil, shortcuts)
        _ = add(helpMenu, tr("新手引导…"), "sparkles", nil, showOnboarding)
        let updateTitle = UpdateCenter.shared.availableVersion.map { tr("更新至 %@…", $0) } ?? tr("检测更新")
        _ = add(helpMenu, updateTitle, "arrow.triangle.2.circlepath", nil, showUpdates)
        helpMenu.addItem(.separator())
        _ = add(helpMenu, tr("生成 Markdown 问题报告…"), "doc.text", nil, showMarkdownReport)
        _ = add(helpMenu, tr("反馈问题…"), "bubble.left.and.exclamationmark.bubble.right", nil, showFeedback)
        _ = add(helpMenu, tr("导出诊断包…"), "doc.zipper", nil, exportDiagnostics)
        helpMenu.addItem(.separator())
        _ = add(helpMenu, tr("modaShot 官网"), "globe") { NSWorkspace.shared.open(ProductLinks.website) }
        _ = add(helpMenu, tr("GitHub 仓库"), "arrow.up.right.square") { NSWorkspace.shared.open(ProductLinks.repository) }
        help.submenu = helpMenu
        menu.addItem(help)
        menu.addItem(.separator())
        item(tr("退出 modaShot"), "power") { NSApp.terminate(nil) }
    }
    func addDrafts(to menu: NSMenu) {
        guard !drafts.items.isEmpty else { return }
        let item = NSMenuItem(title: tr("编辑草稿"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "doc.badge.clock", accessibilityDescription: nil)
        let list = NSMenu()
        for draft in drafts.items {
            let date = draft.date.formatted(date: .abbreviated, time: .shortened)
            list.addItem(MenuAction(draft.name + "　·　" + date) { [weak self] in
                guard let self else { return }
                if let current = history.first(where: { $0.id == draft.id }) {
                    reopen(current)
                    return
                }
                Task {
                    do {
                        let entry = try await self.drafts.reopen(draft.id, in: self.sessionURL)
                        self.reopen(entry)
                    } catch { self.error(error) }
                }
            })
        }
        item.submenu = list
        menu.addItem(item)
    }
    func presentWindow(_ window: NSWindow) {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            buildMainMenu()
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    func showStart() {
        guard recorder == nil, selection == nil, loading == nil else { return }
        let window = startWindow ?? StartWindow(studio: self)
        startWindow = window
        window.delegate = self
        presentWindow(window)
    }
    func showOnboarding() {
        guard recorder == nil, selection == nil, loading == nil else { return }
        let window = onboardingWindow ?? OnboardingWindow(studio: self)
        onboardingWindow = window
        window.delegate = self
        presentWindow(window)
    }
    func showMarkdownReport() {
        if let active = windows.last(where: { $0.editor != nil }), let editor = active.editor {
            editor.canvas?.finishEditing()
            presentWindow(active)
            editor.reporting = true
            return
        }
        showFeedback()
    }
    func showHUD(_ message: String, symbol: String? = nil, tone: ModaBannerTone = .info, on screen: NSScreen? = nil) {
        ModaHUD.shared.show(
            symbol: symbol,
            message: message,
            tone: tone,
            style: .darkHUD(material: .hudWindow),
            on: screen
        )
    }
    @discardableResult
    func showPin(_ image: CGImage, on screen: NSScreen, screenRect: CGRect? = nil) -> PinnedImage {
        let pin = PinnedImage(image: image)
        pin.show(screen, screenRect: screenRect, studio: self)
        return pin
    }
    func registerPin(_ pin: PinnedImage) {
        if !pins.contains(where: { $0 === pin }) {
            pins.append(pin)
        }
        convergePinMemory()
    }
    func convergePinMemory() {
        let limit = PinnedImage.residentLimit
        guard pins.count > limit else { return }
        for pin in pins.dropLast(limit) {
            pin.degradeRaster(directory: sessionURL)
        }
    }
    func unregisterPin(_ pin: PinnedImage) {
        pins.removeAll { $0 === pin }
    }
    func closePins() {
        let snapshot = pins
        pins.removeAll()
        for pin in snapshot { pin.close() }
    }
    func selectSettingsPage(_ page: SettingsPage) {
        keys.cancel()
        if page == .general && settings.page == .general { settings.generalPageID = UUID() }
        settings.page = page
    }
    func showUpdates() {
        showSettings()
        selectSettingsPage(.updates)
        configureUpdateCenter()
        UpdateCenter.shared.check()
    }
    func showSettings() {
        guard recorder == nil, selection == nil, loading == nil else { return }
        startWindow?.close()
        let window = settingsWindow ?? makeSettingsWindow()
        window.delegate = self
        settingsWindow = window
        presentWindow(window)
    }
    private func makeSettingsWindow() -> ModaSettingsWindow {
        ModaSettingsWindow(
            title: tr("modaShot 设置"),
            size: SettingsLayout.defaultSize,
            tabCount: SettingsPage.allCases.count,
            managesActivationPolicy: false,
            onSelectTabIndex: { [weak self] index in
                guard let self, SettingsPage.allCases.indices.contains(index) else { return }
                self.selectSettingsPage(SettingsPage.allCases[index])
            },
            onDidBecomeKey: { [weak self] in
                self?.loginItem.refresh()
            },
            onWillClose: { [weak self] in
                self?.keys.cancel()
            }
        ) {
            SettingsView(
                settings: self.settings,
                keys: self.keys,
                loginItem: self.loginItem,
                diagnostics: self.diagnostics,
                diagnosticSections: { [weak self] in
                    self?.makeDiagnosticContributor().diagnosticSections() ?? []
                }
            )
            .appLocale()
        }
    }
    func makeDiagnosticContributor(
        editor: EditorModel? = nil,
        settingsOverride: ScreenshotSettings? = nil,
        attachScreenshot: Bool = false
    ) -> ModaShotDiagnosticContributor {
        recordings.refreshSize()
        return ModaShotDiagnosticContributor(
            settings: settingsOverride ?? settings,
            keys: keys,
            loginItem: loginItem,
            editor: editor,
            attachScreenshot: attachScreenshot,
            recordings: recordings
        )
    }
    func showFeedback() {
        guard recorder == nil, selection == nil, loading == nil else { return }
        startWindow?.close()
        let window = feedbackWindow ?? FeedbackWindow(studio: self)
        window.delegate = self
        feedbackWindow = window
        presentWindow(window)
    }
    func exportDiagnostics() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await DiagnosticBundleExporter.presentSavePanelAsync(
                appName: "modaShot",
                center: diagnostics,
                extraSectionsProvider: { [weak self] in
                    self?.makeDiagnosticContributor().diagnosticSections() ?? []
                },
                locale: .shared
            )
            if case .failure(let error) = result {
                showErrorAlert(error)
            }
        }
    }
    func showShortcuts() {
        showSettings()
        selectSettingsPage(.shortcuts)
    }
    private func showPrivacyWindow() {
        if let privacyWindow { presentWindow(privacyWindow) }
    }
    func startIntent(_ key: Shortcut) throws {
        guard selection == nil, loading == nil, recorder == nil, privacyWindow == nil, NSApp.modalWindow == nil else {
            throw ShotError(tr("请先完成当前操作。"))
        }
        startWindow?.close()
        handle(key)
    }
    func resolvePendingIntent(_ result: Result<String, Error>) {
        guard let pending = pendingIntent else { return }
        pendingIntent = nil
        pending.timeoutTask.cancel()
        pending.continuation.resume(with: result)
    }
    private func finishPendingIntent(_ value: String) {
        resolvePendingIntent(.success(value))
    }
    private func failPendingIntent(_ error: Error) {
        resolvePendingIntent(.failure(error))
    }
    func awaitIntentOutput(
        codeMode: Bool? = nil,
        timeout: Duration = .seconds(300),
        start: @MainActor () throws -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        guard pendingIntent == nil else {
            throw ShotError(tr("请先完成当前操作。"))
        }
        try? FileManager.default.createDirectory(
            at: sessionURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let intentID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let timeoutTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    guard let self, self.pendingIntent?.id == intentID else { return }
                    self.cancelCapture()
                    self.failPendingIntent(CancellationError())
                }
                pendingIntent = PendingIntent(
                    id: intentID, codeMode: codeMode, timeoutTask: timeoutTask, continuation: continuation)
                do {
                    try start()
                } catch {
                    failPendingIntent(error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.pendingIntent?.id == intentID else { return }
                self.cancelCapture()
                self.failPendingIntent(CancellationError())
            }
        }
    }
    func runIntent(_ key: Shortcut, codeMode: Bool? = nil) async throws -> String {
        try await awaitIntentOutput(codeMode: codeMode) {
            try startIntent(key)
        }
    }
    func handle(_ key: Shortcut, pasteboard: NSPasteboard = .general) {
        if privacyWindow != nil { showPrivacyWindow(); return }
        if NSApp.modalWindow != nil { return }
        switch key {
        case .privateShot, .captureText, .pinArea, .multiArea: begin(.shot, shortcut: key)
        case .screenshot: begin(.shot)
        case .repeatArea, .quickCopy, .quickEdit, .quickSave: begin(.shot, shortcut: key)
        case .window: begin(.shot, scope: .window)
        case .display: begin(.shot, scope: .display)
        case .scroll: begin(.shot, scroll: .down)
        case .gif: begin(.gif)
        case .movie: begin(.video)
        case .editLast, .copyLast, .reframeLast:
            guard recorder == nil, selection == nil, loading == nil, let entry = lastScreenshot,
                let photo = entry.screenshot else { NSSound.beep(); return }
            if key == .reframeLast && recall.id != entry.id { NSSound.beep(); return }
            if key == .copyLast {
                if let editor = windows.first(where: { $0.recentID == entry.id })?.editor {
                    editor.copyImage(pasteboard: pasteboard)
                    return
                }
                let request = ClipboardRequest(pasteboard)
                let scale = settings.output.copyAtOne ? photo.scale : 1
                Task {
                    do {
                        let snapshot = try await photo.artwork()
                        try await ImageActions.copy(snapshot, scale: scale, request: request)
                    } catch is CancellationError { return }
                    catch { self.error(error) }
                }
            } else { reopen(entry, reframe: key == .reframeLast) }
        case .pause: recorder?.toggle()
        case .stop: recorder?.stop()
        }
    }
    func shortcuts() {
        let window = shortcutGuideWindow ?? ShortcutGuideWindow(keys: keys, settings: settings, studio: self)
        window.delegate = self
        shortcutGuideWindow = window
        presentWindow(window)
    }
    func error(_ error: Error) {
        reportError(error, category: "app", event: "error")
    }
    func reportError(_ error: Error, category: String, event: String, fields: [String: String] = [:]) {
        diagnostics.recordError(error, category: category, event: event, fields: fields)
        showErrorAlert(error)
    }
    private func showErrorAlert(_ error: Error) {
        // 上一次保存或导出的错误可能迟到。模态框会落在新选区背后，阻断鼠标和键盘。
        if let selection, let screen = selection.activeScreen ?? NSScreen.pointerDisplay ?? NSScreen.main {
            showScanNotice(error.localizedDescription, on: screen, duration: .seconds(5))
            selection.recordSelectionEvent("error_notice", notice: scanNotice)
            return
        }
        let a = NSAlert()
        a.messageText = "modaShot"
        a.informativeText = error.localizedDescription
        a.alertStyle = .warning
        a.addButton(withTitle: tr("好"))
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        bringBack()
        return true
    }
    private func bringBack() {
        if recorder != nil || loading != nil || selection != nil { return }
        if let window = windows.last {
            presentWindow(window)
        } else if settingsWindow != nil {
            showSettings()
        } else {
            showStart()
        }
    }
    private func show<V: View>(
        _ view: V, entry: Recent, size: CGSize, minimum: CGSize, editor: EditorModel? = nil, clip: ClipModel? = nil
    ) {
        let screen = NSScreen.pointerDisplay ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let w = max(minimum.width, min(size.width, visible.width * 0.91))
        let h = max(minimum.height, min(size.height, visible.height * 0.92))
        let rect = CGRect(x: visible.midX - w / 2, y: visible.midY - h / 2, width: w, height: h)
        let win = MainWindow(
            contentRect: rect, styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.isMovableByWindowBackground = true
        win.minSize = minimum
        let host = NSHostingView(rootView: view.appLocale())
        host.sizingOptions = []
        win.contentView = host
        win.setFrame(rect, display: true)
        win.recentID = entry.id
        win.editor = editor
        win.clip = clip
        win.configureToolbar()
        win.delegate = self
        startWindow?.close()
        windows.append(win)
        presentWindow(win)
        if let canvas = editor?.canvas { win.makeFirstResponder(canvas) }
        didOpen = true
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === privacyWindow { return privacy?.exporting != true }
        guard let win = sender as? MainWindow else { return true }
        if win.clip?.progress != nil {
            NSSound.beep()
            return false
        }
        return true
    }
    func windowWillClose(_ notification: Notification) {
        // 快速操作窗口可能在同一轮事件里交接给设置或编辑器；捕捉期间保持策略稳定，避免触发空间切换。
        DispatchQueue.main.async { [weak self] in
            self?.syncAccessoryPolicyIfIdle()
        }
        if let window = notification.object as? NSWindow, window === privacyWindow {
            privacy?.cancel()
            window.contentViewController = nil
            privacyWindow = nil
            privacy = nil
            return
        }
        if let window = notification.object as? NSWindow, window === libraryWindow {
            window.contentViewController = nil
            libraryWindow = nil
            return
        }
        if let window = notification.object as? NSWindow, window === comparisonWindow {
            comparisonLoad?.cancel()
            comparisonLoad = nil
            window.contentViewController = nil
            comparisonWindow = nil
            return
        }
        if let window = notification.object as? NSWindow, window === batchWindow {
            window.contentViewController = nil
            batchWindow = nil
            return
        }
        if let window = notification.object as? StartWindow, window === startWindow {
            startWindow = nil
            return
        }
        if let window = notification.object as? OnboardingWindow, window === onboardingWindow {
            permissionMonitor.stopPolling(for: .screenCapture)
            window.contentView = nil
            onboardingWindow = nil
            return
        }
        if let window = notification.object as? ModaSettingsWindow, window === settingsWindow {
            keys.cancel()
            settingsWindow = nil
            restoreSettings = false
            return
        }
        if let window = notification.object as? ShortcutGuideWindow, window === shortcutGuideWindow {
            shortcutGuideWindow = nil
            return
        }
        if let window = notification.object as? FeedbackWindow, window === feedbackWindow {
            feedbackWindow = nil
            return
        }
        guard let win = notification.object as? MainWindow else { return }
        win.editor?.cancelScan()
        win.editor?.canvas?.finishEditing()
        win.editor?.exitLiveText()
        // 关闭未导出的录制窗口不会删除或标记缓存：片段保留在「最近捕捉」并可跨重启恢复，
        // 不阻塞应用更新，直到用户导出、复制/拖出（markConsumed）或在设置中显式清空。
        win.clip?.close()
        windows.removeAll { $0 === win }
        hiddenWindows.removeAll { $0 === win }
        win.toolbarUpdates.removeAll()
        win.contentView = nil
        win.editor = nil
        win.clip = nil
    }
    private func updateHistory(_ limits: OutputPreferences, adding item: SavedShot? = nil, source: URL? = nil,
        preview: CGImage? = nil, annotatedPNG: Task<Data, Error>? = nil) {
        let preceding = historyWrite
        savingScreenshots += 1
        historyWrite = Task {
            defer { savingScreenshots -= 1 }
            await preceding?.value
            do {
                let rendered = try await annotatedPNG?.value
                let kept = try await store.update(limits, adding: item, source: source, preview: preview, rendered: rendered)
                removePrunedHistory(kept)
            } catch { self.error(error) }
        }
    }
    private func removePrunedHistory(_ kept: Set<UUID>) {
        history.removeAll { entry in
            guard let photo = entry.historyPhoto, let id = photo.storedID, !kept.contains(id) else { return false }
            try? FileManager.default.removeItem(at: photo.file)
            return true
        }
    }
    private func deliverRegions(_ regions: [FrozenRegion]) {
        let directory = sessionURL
        let name = settings.fileName(tr("截屏"))
        settings.playCaptureSound()
        savingScreenshots += 1
        loading = Task {
            defer { savingScreenshots -= 1 }
            do {
                let items = try await FrozenRegion.prepare(regions, name: name, in: directory)
                if Task.isCancelled {
                    for item in items {
                        try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.id.uuidString + ".png"))
                    }
                    return
                }
                let entries = zip(items, regions).map { item, region in
                    let file = directory.appendingPathComponent(item.id.uuidString + ".png")
                    let photo = PhotoEntry(saved: item, url: file, capture: true)
                    if let edits = region.edits { photo.edits = edits }
                    let entry = Recent(media: .image(photo))
                    remember(entry)
                    if region.edits != nil { drafts.save(entry) }
                    return entry
                }
                if let last = regions.last { lastRegion = (last.display, last.box) }
                recall.clear()
                showBatch(group: entries)
                if let id = pendingIntent?.id {
                    let paths = try await FrozenRegion.intentPaths(for: items, regions: regions, in: directory)
                    try Task.checkCancellation()
                    if pendingIntent?.id == id { finishPendingIntent(paths.joined(separator: "\n")) }
                }
                loading = nil
            } catch {
                guard !Task.isCancelled else { return }
                loading = nil
                failPendingIntent(error)
                reportError(error, category: "capture", event: "multi_area_failed")
            }
        }
    }

    private func remember(_ entry: Recent) {
        history.removeAll { $0.id == entry.id }
        history.insert(entry, at: 0)
        if history.count > settings.output.count {
            guard
                let i = history.indices.reversed().first(where: { i in
                    let old = history[i]
                    guard clipPreview?.entry.id != old.id, !previews.contains(where: { $0.entry.id == old.id }),
                        !windows.contains(where: { $0.recentID == old.id })
                    else { return false }
                    if case .recording(let clip) = old.media {
                        let protectedKeys = Set(unsaved.map { RecordingStore.folderKey($0.deletingLastPathComponent()) })
                            .union(transferring.values.map { RecordingStore.folderKey($0.deletingLastPathComponent()) })
                        return !clip.files.contains(where: { protectedKeys.contains(RecordingStore.folderKey($0.deletingLastPathComponent())) })
                    }
                    return true
                }), i > 0
            else { return }
            let old = history.remove(at: i)
            switch old.media {
            case .image(let photo): if !photo.isExample { try? FileManager.default.removeItem(at: photo.file) }
            case .recording(let clip):
                if let folder = clip.files.first?.deletingLastPathComponent() {
                    do {
                        try recordings.remove(folder)
                        recordings.refreshSize()
                    } catch { recordings.message = error.localizedDescription }
                }
            }
        }
    }
    var lastScreenshot: Recent? { history.first { $0.screenshot != nil } }

    func reopen(_ entry: Recent, reframe: Bool = false, clipFormat: Mode? = nil, preview: PreviewViewport? = nil) {
        if clipPreview?.entry.id == entry.id {
            guard clipPreview?.model.progress == nil else { return }
            clipPreview?.close()
        }
        previews.first(where: { $0.entry.id == entry.id })?.close()
        if let win = windows.first(where: { $0.recentID == entry.id }) {
            if reframe && recall.id == entry.id {
                win.editor?.canvas?.finishEditing()
                win.editor?.rangeAction = .reframe
            }
            presentWindow(win)
            return
        }
        guard openRequests.insert(entry.id).inserted else { return }
        switch entry.media {
        case .image(let photo):
            Task { [self] in
                defer { openRequests.remove(entry.id) }
                do {
                    let art = try await photo.artwork()
                    let editor = EditorModel(art, name: photo.name, sample: photo.isExample, settings: settings) {
                        [weak self] changes in
                        if photo.edits != changes {
                            if photo.isCapture { self?.batchWindow?.close() }
                            self?.libraryWindow?.close()
                            photo.edits = changes
                            self?.drafts.save(entry)
                        }
                    }
                    editor.sourceScale = photo.scale
                    if photo.isCapture || preview != nil { editor.startScreenshotZoom(from: preview) }
                    editor.seedPersistedFile(photo.savedFile, edits: art.edits)
                    editor.tool = settings.firstTool
                    editor.format = settings.format.type
                    show(
                        EditorView(model: editor), entry: entry, size: CGSize(width: 1220, height: 736),
                        minimum: CGSize(width: 900, height: 540), editor: editor)
                    if reframe && recall.id == entry.id { editor.rangeAction = .reframe }
                } catch { self.error(error) }
            }
        case .recording(let clip):
            let model = ClipModel(clip)
            if let clipFormat { model.format = clipFormat }
            show(
                ClipView(model: model), entry: entry, size: CGSize(width: 1040, height: 691),
                minimum: CGSize(width: 740, height: 475), clip: model)
            model.prepare()
            openRequests.remove(entry.id)
        }
    }
    func example() {
        if let current = history.first(where: {
            if case .image(let photo) = $0.media { return photo.isExample }
            return false
        }) {
            reopen(current)
            return
        }
        guard let url = Bundle.main.url(forResource: "Lago", withExtension: "jpg") else {
            openFile()
            return
        }
        load(url, example: true)
    }
    func finishOpenEdits() {
        for window in windows { window.editor?.canvas?.finishEditing() }
    }

    func openResult(_ result: Artwork, scale: CGFloat) {
        addImage(result.source, name: settings.fileName(tr("截屏")), scale: scale, edits: result.edits)
    }

    @discardableResult
    func addImage(
        _ image: CGImage, name: String, exampleURL: URL? = nil,
        capture: (screen: NSScreen, shot: ShotOptions, pasteboard: NSPasteboard)? = nil,
        scale: CGFloat = 1, edits: Edits? = nil, source: CaptureSource? = nil, rendered: CGImage? = nil
    ) -> Task<(url: URL, scale: CGFloat)?, Never>? {
        let file = exampleURL ?? sessionURL.appendingPathComponent(UUID().uuidString + ".png")
        let photo = PhotoEntry(name: name, source: image, example: exampleURL != nil, url: file,
            capture: capture != nil || edits != nil, sourceApp: capture?.shot.sourceApp)
        if let edits { photo.edits = edits }
        photo.scale = scale
        let entry = Recent(media: .image(photo))
        remember(entry)
        if photo.isCapture {
            recall.clear()
            if settings.allowReframe, settings.freezeScreen, let frame = source?.frozen, let region = source?.region {
                recall.keep(frame, region: region, for: entry.id)
            }
        }
        var png: Task<Data, Error>?
        var persistedTask: Task<(url: URL, scale: CGFloat)?, Never>?
        let keep = capture != nil && settings.output.days > 0
        if let (screen, shot, pasteboard) = capture {
            let output = rendered ?? image
            // 原始分辨率的 PNG 在剪贴板、自动保存和历史之间只编码一次。
            let nativeCopy = shot.action.copies && (!settings.output.copyAtOne || scale == 1)
            let nativeSave = shot.action.saves && settings.format.type == .png && (!settings.output.saveAtOne || scale == 1)
            if nativeCopy || nativeSave || (rendered != nil && keep) { png = ImageActions.encodePNG(Artwork(output)) }
            persistedTask = presentScreenshot(
                entry, image: output, screen: screen, action: shot.action, folder: shot.folder,
                pasteboard: pasteboard, png: png)
        } else {
            reopen(entry)
        }
        let date = photo.date
        let trackDraft = photo.isCapture && settings.drafts.days > 0
        if keep || trackDraft { savingScreenshots += 1 }
        let size = CGSize(width: image.width, height: image.height)
        // 本次会话保留可重编的矢量标注。跨次历史、预览和交付使用同一张成图。
        let annotatedPNG = rendered == nil ? nil : png
        photo.archive(png: rendered == nil ? png : nil) { [self] success in
            guard keep || trackDraft else { return }
            defer { savingScreenshots -= 1 }
            if success && trackDraft && photo.edits != Artwork(image).edits { drafts.save(entry) }
            guard keep, success, settings.output.days > 0 else { return }
            do {
                let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let saved = SavedShot(id: entry.id, name: name, date: date, size: size, scale: scale, bytes: bytes,
                    sourceApp: photo.sourceApp)
                updateHistory(settings.output, adding: saved, source: file, preview: photo.archivePreview,
                    annotatedPNG: annotatedPNG)
            } catch { self.error(error) }
        }
        return persistedTask
    }
    private func propagateSavedFile(_ url: URL, scale: CGFloat, for entry: Recent, overwrite: Bool = false) {
        guard url.pathExtension.lowercased() == "png" else { return }
        if overwrite || entry.screenshot?.savedFile == nil {
            entry.screenshot?.savedFile = (url, scale)
        }
        for card in previews where card.entry.id == entry.id {
            card.setPersistedFile(url, scale: scale)
        }
        for win in windows where win.recentID == entry.id {
            if let editor = win.editor, editor.edits == editor.savedEdits {
                editor.seedPersistedFile((url, scale), edits: editor.savedEdits)
            }
        }
    }
    @discardableResult
    func presentScreenshot(
        _ entry: Recent, image: CGImage, screen: NSScreen, action: ScreenshotAction, folder: URL? = nil,
        pasteboard: NSPasteboard, png: Task<Data, Error>? = nil
    ) -> Task<(url: URL, scale: CGFloat)?, Never>? {
        if !settings.output.stack { closeCards() }
        let output = settings.output
        let saveScale = output.saveAtOne ? entry.scale : 1
        let saveType = settings.format.type
        let saveTask: Task<(url: URL, scale: CGFloat)?, Never>?
        if action.saves {
            let folder = folder ?? settings.folder
            savingScreenshots += 1
            saveTask = Task {
                defer { savingScreenshots -= 1 }
                do {
                    let savedURL = try await ImageActions.autoSave(
                        image, name: entry.name, folder: folder, type: saveType,
                        scale: saveScale, png: png)
                    if saveType == .png {
                        propagateSavedFile(savedURL, scale: saveScale, for: entry, overwrite: true)
                    }
                    return (savedURL, saveScale)
                } catch {
                    diagnostics.recordError(error, category: "capture", event: "autosave_failed")
                    showErrorAlert(ShotError(tr("自动保存失败，截图可从「最近捕捉」重新打开。\n") + error.localizedDescription))
                    return nil
                }
            }
        } else {
            saveTask = nil
        }
        if action.destination == .editor { reopen(entry) }
        if action.showsPreview {
            let card = PreviewCard(entry, image: image, settings: settings, screen: screen)
            card.pasteboard = pasteboard
            previews.append(card)
            card.closeAll = { [weak self] in self?.closePreviews() }
            card.onClose = { [weak self, weak card] in
                self?.previews.removeAll { $0 === card }
                self?.arrangePreviews()
            }
            card.show(screen)
            if previews.count > 6 { previews.first?.close() }
            arrangePreviews()
        }
        var copyFileTask: Task<(url: URL, scale: CGFloat)?, Never>?
        if action.copies {
            let card = action.showsPreview ? preview : nil
            let copyFormat = action.copyFormat
            let request = ClipboardRequest(pasteboard)
            let copyScale = output.copyAtOne ? entry.scale : 1
            let directory = sessionURL
            let copyType: UTType = copyFormat == .file ? saveType : .png
            if copyFormat == .image {
                Task {
                    do {
                        try await ImageActions.copy(
                            Artwork(image), scale: copyScale, request: request, png: png)
                        card?.confirm(.copied)
                    } catch is CancellationError {
                        return
                    } catch { reportError(error, category: "capture", event: "copy_failed") }
                }
            } else {
                copyFileTask = Task {
                    do {
                        let saved = saveType == copyType && saveScale == copyScale ? await saveTask?.value : nil
                        let existing = saved?.scale == copyScale ? saved?.url : nil
                        let file = try await ImageActions.deliver(
                            Artwork(image), name: entry.name, format: copyFormat, scale: copyScale,
                            request: request, directory: directory, fileType: copyType, existingFile: existing, png: png)
                        if let file {
                            propagateSavedFile(file, scale: copyScale, for: entry)
                        }
                        if let card {
                            card.confirm(copyFormat == .path ? .copiedPath : .copied)
                        } else if copyFormat == .path {
                            showScanNotice(tr("已复制文件路径"), on: screen)
                        }
                        return file.map { ($0, copyScale) }
                    } catch is CancellationError {
                        return nil
                    } catch {
                        reportError(error, category: "capture", event: "copy_failed")
                        return nil
                    }
                }
            }
        }
        return copyFileTask ?? (saveType == .png ? saveTask : nil)
    }
    func presentRecording(_ entry: Recent, screen: NSScreen) {
        guard case .recording(let clip) = entry.media else { return }
        guard settings.recordingPreview,
            clipPreview?.model.progress == nil else {
            reopen(entry)
            return
        }
        clipPreview?.close()
        if !settings.output.stack { closeCards() }
        let card = RecordingPreview(entry: entry, clip: clip, studio: self)
        clipPreview = card
        card.onClose = { [weak self] in
            self?.clipPreview = nil
            self?.arrangePreviews()
        }
        card.show(screen, settings: settings)
        arrangePreviews()
    }
    func closePreviews() {
        closeCards()
        closePins()
    }
    // 关闭堆叠只替换上一张浮窗，用户主动置顶的图片保留。
    private func closeCards() {
        for card in previews { card.close() }
        if clipPreview?.model.progress == nil { clipPreview?.close() }
    }
    private func arrangePreviews() {
        var offsets: [CGFloat: CGFloat] = [:]
        if let panel = clipPreview?.panel, let frame = panel.screen?.visibleFrame {
            let x = panel.frame.midX < frame.midX ? frame.minX + 20 : frame.maxX - 20
            offsets[x] = panel.frame.maxY + 12
        }
        var excess: [PreviewCard] = []
        for card in previews.reversed() {
            guard let panel = card.panel, let frame = panel.screen?.visibleFrame else { continue }
            let left = panel.frame.midX < frame.midX
            let x = left ? frame.minX + 20 : frame.maxX - 20
            let y = offsets[x] ?? frame.minY + 20
            if y + card.size.height > frame.maxY {
                excess.append(card)
                continue
            }
            panel.setFrameOrigin(CGPoint(x: left ? x : x - card.size.width, y: y))
            offsets[x] = y + card.size.height + 12
        }
        for card in excess { card.close() }
    }
    func application(_ sender: NSApplication, open urls: [URL]) {
        didOpen = true
        if !didFinishLaunching {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        openURLs(urls)
    }
    private func openURLs(_ urls: [URL]) {
        for url in urls {
            if url.scheme?.lowercased() == URLRouter.scheme {
                _ = handleDeepLink(url)
            } else if url.isFileURL {
                load(url)
            }
        }
    }
    @discardableResult
    func handleDeepLink(_ url: URL) -> Bool {
        try? FileManager.default.createDirectory(
            at: sessionURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            switch try URLRouter.parseSyntax(url) {
            case .capture(let shortcut):
                handle(shortcut)
            case .annotateRawPath(let rawPath):
                Task { @MainActor [weak self] in
                    do {
                        let (canonical, image) = try await Task.detached(priority: .userInitiated) {
                            let canonical = try URLRouter.validateLocalImagePath(rawPath)
                            let image = try Artwork.load(canonical)
                            return (canonical, image)
                        }.value
                        self?.addImage(image, name: canonical.deletingPathExtension().lastPathComponent)
                    } catch {
                        self?.diagnostics.recordError(error, category: "url", event: "deep_link_rejected")
                        if let screen = NSScreen.pointerDisplay ?? NSScreen.main {
                            self?.showScanNotice(error.localizedDescription, on: screen)
                        }
                    }
                }
            }
            return true
        } catch {
            diagnostics.recordError(error, category: "url", event: "deep_link_rejected")
            if let screen = NSScreen.pointerDisplay ?? NSScreen.main {
                showScanNotice(error.localizedDescription, on: screen)
            }
            return false
        }
    }
    private func load(_ url: URL, example: Bool = false) {
        Task {
            do {
                let image = try await Task.detached(priority: .userInitiated) { try Artwork.load(url) }.value
                addImage(
                    image, name: example ? tr("示例 · 布莱埃斯湖") : url.deletingPathExtension().lastPathComponent,
                    exampleURL: example ? url : nil)
            } catch { self.error(error) }
        }
    }
    func openFile() {
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.image]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        if picker.runModal() == .OK { for url in picker.urls { load(url) } }
    }
    func paste() { if !importPasteboard(.general) { error(ShotError(tr("剪贴板中没有可标注的图片。"))) } }
    func importPasteboard(_ board: NSPasteboard) -> Bool {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL], let url = urls.first
        {
            load(url)
            return true
        }
        guard let ns = NSImage(pasteboard: board),
            let image = ns.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return false }
        addImage(image, name: settings.fileName(tr("粘贴")))
        return true
    }
    func markExported(_ clip: Clip) {
        guard clip.importedFrom == nil else { return }
        do {
            try recordings.markExported(clip)
            unsaved.subtract(clip.files)
        } catch { self.error(error) }
    }
    func markConsumed(_ clip: Clip) {
        unsaved.subtract(clip.files)
        guard clip.importedFrom == nil else { return }
        do {
            try recordings.markConsumed(clip)
        } catch {
            diagnostics.recordError(error, category: "recording", event: "mark_consumed_failed")
        }
    }
    private func autoSaveRecording(_ clip: Clip, screen: NSScreen?) {
        let folder = settings.folder
        let base = CaptureName.sanitized(clip.name, fallback: "modaShot")
        let ext = clip.fileExtension
        var target = folder.appendingPathComponent(base + "." + ext)
        var counter = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(base) \(counter).\(ext)")
            counter += 1
        }
        savingScreenshots += 1
        let transferKey = UUID()
        if let file = clip.files.first { transferring[transferKey] = file }
        Task {
            defer {
                transferring[transferKey] = nil
                savingScreenshots -= 1
            }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let asset = try await clip.asset()
                let duration = try await asset.load(.duration)
                guard duration.isNumeric, duration.seconds > 0 else { return }
                try await MediaExport.export(clip, from: 0, to: duration.seconds, url: target, diagnostics: diagnostics) { _ in }
                markExported(clip)
                if let screen { showScanNotice(tr("已保存 %@", target.lastPathComponent), on: screen) }
            } catch {
                reportError(error, category: "recording", event: "auto_save_failed")
            }
        }
    }
    func cleanRecordings() {
        let openFiles = windows.compactMap { $0.clip?.clip.files.first }
        let activeFolders = recorder.map { [$0.directory] } ?? []
        let files = openFiles + Array(unsaved) + Array(transferring.values) + (clipPreview?.model.clip.files ?? [])
        let protected = Set(files.map { $0.deletingLastPathComponent() }).union(activeFolders)
        let removed = recordings.cleanExported(excluding: protected)
        let removedKeys = Set(removed.map(RecordingStore.folderKey))
        history.removeAll { entry in
            guard case .recording(let clip) = entry.media, let file = clip.files.first else { return false }
            return removedKeys.contains(RecordingStore.folderKey(file.deletingLastPathComponent()))
        }
    }
    @discardableResult
    func discardUnexportedRecordings() -> Set<URL> {
        guard !recordings.recovering else { return [] }
        var protected = Set<URL>()
        if let active = recorder?.directory { protected.insert(active) }
        for win in windows {
            if let folder = win.clip?.clip.files.first?.deletingLastPathComponent() {
                protected.insert(folder)
            }
        }
        for file in transferring.values {
            protected.insert(file.deletingLastPathComponent())
        }
        if let preview = clipPreview, preview.model.progress != nil,
           let folder = preview.model.clip.files.first?.deletingLastPathComponent()
        {
            protected.insert(folder)
        }
        let removableKeys = Set(recordings.unexportedFolders(excluding: protected).map(RecordingStore.folderKey))
        if let preview = clipPreview, preview.model.progress == nil,
           let folder = preview.model.clip.files.first?.deletingLastPathComponent(),
           removableKeys.contains(RecordingStore.folderKey(folder))
        {
            preview.close()
        }
        let removed = recordings.discardUnexported(excluding: protected)
        let removedKeys = Set(removed.map(RecordingStore.folderKey))
        unsaved = unsaved.filter { !removedKeys.contains(RecordingStore.folderKey($0.deletingLastPathComponent())) }
        history.removeAll { entry in
            guard case .recording(let clip) = entry.media, let file = clip.files.first else { return false }
            return removedKeys.contains(RecordingStore.folderKey(file.deletingLastPathComponent()))
        }
        return removed
    }
    private var writingFiles: Bool {
        conversion != nil || batchSaves > 0 || savingScreenshots > 0 || clipPreview?.model.progress != nil || !transferring.isEmpty
            || windows.contains(where: { $0.clip?.progress != nil || $0.editor?.busy == true })
    }
    var updateBlocker: String? {
        if privacy != nil { return tr("请先完成隐私截图。") }
        if recorder != nil || selection != nil || loading != nil { return tr("请先结束捕捉，再安装更新。") }
        if drafts.busy || writingFiles {
            return tr("请等待保存或导出完成，再安装更新。")
        }
        if recordings.recovering { return tr("正在恢复录制缓存，请稍后再安装更新。") }
        if windows.contains(where: { $0.editor?.hasPendingEdits == true }) {
            return tr("请保存标注或关闭编辑窗口，再安装更新。")
        }
        return nil
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if privacy?.exporting == true || recordings.recovering { return .terminateCancel }
        if recorder != nil {
            recorder?.stop(reason: .quit)
            return .terminateCancel
        }
        if writingFiles {
            error(ShotError(tr("正在写入文件，请完成或取消导出后退出。")))
            return .terminateCancel
        }
        // 未导出录制保留在录制缓存中，下次启动自动恢复，不再阻塞退出。
        if settings.drafts.days > 0 { finishOpenEdits() }
        if drafts.busy {
            Task {
                await drafts.flush()
                sender.reply(toApplicationShouldTerminate: !drafts.busy)
            }
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) {
        selection = nil
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { workspaceCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        if displayCallbackRegistered {
            CGDisplayRemoveReconfigurationCallback(
                studioDisplayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
            displayCallbackRegistered = false
        }
        keys.stop()
        _ = recordings.cleanExported(excluding: [])
        try? FileManager.default.removeItem(at: sessionURL)
        diagnosticRun?.finish()
    }
}

extension Studio {
    static func currentScreenSnapshots() -> [ScreenSnapshot] {
        NSScreen.screens.map {
            ScreenSnapshot(displayID: $0.displayID ?? 0, frame: $0.frame, scale: $0.backingScaleFactor)
        }
    }
    static func currentScreenLayout() -> Set<String> {
        Set(currentScreenSnapshots().map(\.layoutKey))
    }
    nonisolated static func isRelevantDisplayReconfiguration(_ flags: CGDisplayChangeSummaryFlags) -> Bool {
        if flags.contains(.beginConfigurationFlag) { return false }
        let relevant: CGDisplayChangeSummaryFlags = [
            .addFlag, .removeFlag, .disabledFlag, .enabledFlag,
            .setModeFlag, .movedFlag, .desktopShapeChangedFlag, .mirrorFlag, .unMirrorFlag,
        ]
        return !flags.intersection(relevant).isEmpty
    }
    func convergeActiveScroll() {
        guard let active = activeScroll else { return }
        activeScroll = nil
        active.session.cancelled = true
        active.session.done = true
        loading?.cancel()
        loading = nil
        endOverlayCancelKeys()
        restoreWindows()
        failPendingIntent(CancellationError())
    }
    func convergeActiveSelection() {
        loading?.cancel()
        loading = nil
        endCountdown()
        if let picker = selection {
            picker.finish(.dismissed(nil))
            return
        }
        endOverlayCancelKeys()
        restoreWindows(restoreFocus: true)
        failPendingIntent(CancellationError())
    }
    @discardableResult
    func convergeOrphanPins(activeScreens: [ScreenSnapshot]) -> Int {
        let activeIDs = Set(activeScreens.map(\.displayID))
        var closed = 0
        for pin in Array(pins) {
            let orphanedID = !activeScreens.isEmpty && (pin.displayID.map { !activeIDs.contains($0) } ?? false)
            let offscreen = pin.panel.map { panel in
                !activeScreens.isEmpty && !activeScreens.contains(where: { $0.frame.intersects(panel.frame) })
            } ?? false
            if pin.panel == nil || orphanedID || offscreen {
                pin.close()
                closed += 1
            }
        }
        return closed
    }
    nonisolated static func sweepStaleTempFiles(
        in tempRoot: URL,
        currentSession: URL,
        protectedFiles: Set<String>,
        now: Date,
        maxAge: TimeInterval
    ) -> Int {
        let fm = FileManager.default
        let canonicalSession = RecordingStore.folderKey(currentSession)
        let dirCutoff = now.addingTimeInterval(-maxAge)
        let fileCutoff = now.addingTimeInterval(-min(maxAge, 3600))
        var removed = 0
        func lstatMode(_ url: URL) -> mode_t? {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            return st.st_mode & S_IFMT
        }
        func mtime(_ url: URL) -> Date? {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000)
        }
        if let items = try? fm.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil) {
            for item in items {
                let name = item.lastPathComponent
                guard name.hasPrefix("modaShot-"),
                      UUID(uuidString: String(name.dropFirst("modaShot-".count))) != nil,
                      lstatMode(item) == S_IFDIR,
                      RecordingStore.folderKey(item) != canonicalSession,
                      let modified = mtime(item), modified < dirCutoff
                else { continue }
                if (try? fm.removeItem(at: item)) != nil { removed += 1 }
            }
        }
        if lstatMode(currentSession) == S_IFDIR,
           let sessionItems = try? fm.contentsOfDirectory(at: currentSession, includingPropertiesForKeys: nil) {
            for item in sessionItems {
                guard item.lastPathComponent.hasPrefix(".modaShot-"),
                      lstatMode(item) == S_IFREG,
                      !protectedFiles.contains(RecordingStore.folderKey(item)),
                      let modified = mtime(item), modified < fileCutoff
                else { continue }
                if (try? fm.removeItem(at: item)) != nil { removed += 1 }
            }
        }
        return removed
    }
    @discardableResult
    func cleanStaleTempFiles(
        in tempRoot: URL = FileManager.default.temporaryDirectory,
        currentSession: URL? = nil,
        now: Date = Date(),
        maxAge: TimeInterval = 6 * 3600
    ) -> Int {
        let protected = Set(transferring.values.map(RecordingStore.folderKey))
        return Self.sweepStaleTempFiles(
            in: tempRoot,
            currentSession: currentSession ?? sessionURL,
            protectedFiles: protected,
            now: now,
            maxAge: maxAge
        )
    }
    func handleSystemWillSleep() {
        diagnostics.info(category: "lifecycle", event: "system_will_sleep")
        convergeActiveScroll()
        if selection != nil || loading != nil || countdown != nil {
            convergeActiveSelection()
        }
        recorder?.stop(reason: .sleep)
        discarded.clear()
        recall.clear()
        displayCache.clear()
        dismissScanNotice()
    }
    func handleSystemDidWake(
        activeScreens: [ScreenSnapshot]? = nil,
        tempRoot: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        staleTempAge: TimeInterval = 6 * 3600
    ) {
        diagnostics.info(category: "lifecycle", event: "system_did_wake")
        displayCache.clear()
        displayCache.warm(settings: settings)
        let screens = activeScreens ?? Self.currentScreenSnapshots()
        screenLayout = Set(screens.map(\.layoutKey))
        _ = convergeOrphanPins(activeScreens: screens)
        arrangePreviews()
        _ = cleanStaleTempFiles(in: tempRoot, now: now, maxAge: staleTempAge)
        recordings.refreshSize()
        cleanRecordings()
    }
    func handleDisplayChange(
        activeScreens: [ScreenSnapshot]? = nil,
        removedDisplayIDs: Set<CGDirectDisplayID> = []
    ) {
        let screens = activeScreens ?? Self.currentScreenSnapshots()
        let layout = Set(screens.map(\.layoutKey))
        let previousIDs = Set(screenLayout.compactMap { $0.split(separator: " ", maxSplits: 1).first.flatMap { UInt32($0) } })
        let currentIDs = Set(screens.map(\.displayID))
        let disconnected = removedDisplayIDs.union(previousIDs.subtracting(currentIDs))
        guard layout != screenLayout || !disconnected.isEmpty else { return }
        screenLayout = layout
        displayCache.clear()
        displayCache.warm(settings: settings)
        if selection != nil || countdown != nil || (loading != nil && activeScroll == nil) {
            convergeActiveSelection()
        }
        if let active = activeScroll,
           disconnected.isEmpty || active.displayID == nil || disconnected.contains(active.displayID!) {
            convergeActiveScroll()
        }
        if let rec = recorder, let recDisplay = rec.targetDisplayID, disconnected.contains(recDisplay) {
            rec.stop(reason: .displayRemoved)
        }
        _ = convergeOrphanPins(activeScreens: screens)
        discarded.clear()
        dismissScanNotice()
        arrangePreviews()
    }
    func handleDisplayReconfiguration(
        displayID: CGDirectDisplayID,
        flags: CGDisplayChangeSummaryFlags,
        activeScreens: [ScreenSnapshot]? = nil
    ) {
        guard Self.isRelevantDisplayReconfiguration(flags) else { return }
        let removed: Set<CGDirectDisplayID> = (flags.contains(.removeFlag) || flags.contains(.disabledFlag)) ? [displayID] : []
        handleDisplayChange(activeScreens: activeScreens, removedDisplayIDs: removed)
    }
    // 任何应用启动或退出都会改变程序坞大小，系统同样发这个通知。显示器没变时不能打断截图。
    @objc func screensChanged() {
        handleDisplayChange()
    }
    func begin(_ mode: Mode, scope: Scope = .area, shortcut: Shortcut? = nil, scroll: ScrollAxis? = nil) {
        let plan = settings.plan(shortcut)
        let scope = plan?.scope ?? scope
        let scroll = scroll ?? (scope == .area ? plan?.scroll : nil)
        if privacyWindow != nil { showPrivacyWindow(); return }
        guard loading == nil, selection == nil, recorder == nil, NSApp.modalWindow == nil else {
            NSSound.beep()
            return
        }
        guard DisplayCaptureCache.checkAccess() || ScreenCaptureAccess.request() else {
            permission(mic: false)
            return
        }
        dismissScanNotice()
        // 新截屏开始即释放 30 秒重选用的整屏冻结帧，避免与本轮多屏冻结叠在一起。
        recall.clear()
        if shortcut == .privateShot {
            discarded.clear()
        }
        keys.cancel()
        previousApp = NSWorkspace.shared.frontmostApplication
        if mode.isMovie || scroll != nil { hideOwnWindowsForLiveCapture() }
        Task { await DisplayCaptureCache.identify() }
        let quickCommand: SelectionCommand? = switch shortcut {
        case .captureText: .text
        case .pinArea: .pin
        default: nil
        }
        let picker = SelectionSession(
            mode: mode, scope: scope, content: nil, settings: settings, quickCommand: quickCommand,
            multiArea: shortcut == .multiArea, allowsRecording: pendingIntent == nil || mode.isMovie, plan: plan
        ) { [weak self] picker, outcome in
            guard let self else { return }
            finishSelection(picker, outcome) { error in
                guard DisplayCaptureCache.checkAccess(again: true) else {
                    self.permission(mic: false)
                    return
                }
                self.reportError(error, category: "capture", event: "begin_failed",
                    fields: ["mode": picker.mode.diagnosticKey, "scope": picker.scope.diagnosticKey])
            }
        }
        picker.shot.sourceApp = previousApp?.localizedName
        picker.shot.scroll = scroll
        picker.onLiveCapture = { [weak self, weak picker] in
            guard let self, let picker, self.selection === picker else { return }
            self.hideOwnWindowsForLiveCapture()
        }
        if shortcut == .privateShot {
            picker.shot.isPrivate = true
            picker.shot.action = .annotate
            picker.shot.scroll = nil
        } else if let shortcut, shortcut != .repeatArea {
            picker.shot.action = settings.workflow(shortcut)
            picker.shot.folder = settings.saveFolder(shortcut)
        }
        // 重复上次选区不需要遮罩；其余捕捉先按当前屏幕几何铺上暗色层，再去取窗口列表和画面。
        selection = picker
        if shortcut != .repeatArea {
            picker.reveal()
            guard selection === picker else { return }
            beginOverlayCancelKeys(for: picker)
        }
        loading = Task { [picker] in
            do {
                async let identified: Void = DisplayCaptureCache.identify()
                var snapshot: DisplayCaptureCache.WindowSnapshot?
                let content = try await displayCache.content(mode: mode, scope: scope, shortcut: shortcut,
                    scroll: scroll, settings: settings, excluding: picker.overlayWindowIDs) { snapshot = $0 }
                let generation = displayCache.generation
                await identified
                try Task.checkCancellation()
                guard selection === picker, !picker.isClosed else { return }
                picker.attach(content, snapshot: snapshot)
                loading = nil
                if shortcut == .repeatArea {
                    guard let (id, box) = lastRegion,
                        let screen = NSScreen.screens.first(where: { $0.displayID == id }),
                        let display = content.displays.first(where: { $0.displayID == id }),
                        CGRect(origin: .zero, size: screen.frame.size).contains(box)
                    else {
                        throw ShotError(tr("请先在当前显示器上框选一次截图区域。"))
                    }
                    let source = CaptureSource(filter: picker.displayFilter(display), region: box, displayID: display.displayID)
                    picker.finish(.capture(source, screen))
                    return
                }
                picker.latestContent = { [displayCache, weak picker] in
                    try await displayCache.latest(excluding: picker?.overlayWindowIDs ?? [], for: generation)
                }
                let presenting = DispatchTime.now()
                try await picker.present()
                if selection === picker {
                    endOverlayCancelKeys()
                    picker.recordSelectionEvent("interactive", since: presenting)
                }
            } catch {
                guard selection === picker else { return }
                picker.fail(error)
            }
        }
    }
    func finishSelection(_ picker: SelectionSession, _ outcome: SelectionSession.Outcome, reportFailure: (Error) -> Void) {
        // 先解除当前会话的所有权，再允许回调启动下一次捕捉。
        guard selection === picker else { return }
        selection = nil
        loading = nil
        endOverlayCancelKeys()
        switch outcome {
        case .capture(let source, let screen):
            capture(picker.mode, source: source, screen: screen, delay: picker.delay, shot: picker.shot)
        case .dragged(let source, let screen, let image):
            capture(.shot, source: source, screen: screen, delay: 0, shot: picker.shot, draggedImage: image)
        case .batch(let regions):
            restoreWindows(restoreFocus: true)
            deliverRegions(regions)
        case .dismissed(let screen):
            handleSelectionDismissed(picker: picker, screen: screen)
        case .failed(let error):
            displayCache.clear()
            let previous = previousApp
            restoreWindows()
            failPendingIntent(error)
            if !(error is CancellationError) { reportFailure(error) }
            restoreFocus(to: previous)
        }
    }
    func handleSelectionDismissed(picker: SelectionSession?, screen: NSScreen?) {
        restoreWindows(restoreFocus: true)
        if let picker, picker.suspended {
            if pendingIntent != nil {
                picker.abandon()
                failPendingIntent(CancellationError())
            } else {
                offerRestore(on: screen) {
                    if picker.mode.isMovie || picker.shot.scroll != nil { self.hideOwnWindowsForLiveCapture() }
                    self.selection = picker
                    picker.resume()
                } drop: { picker.abandon() }
            }
        } else {
            failPendingIntent(CancellationError())
        }
    }
    private func offerRestore(on screen: NSScreen?, restore: @escaping () -> Void, drop: @escaping () -> Void = {}) {
        discarded.keep(restore: restore, drop: drop)
        guard let screen = screen ?? NSScreen.main else { return }
        showScanNotice(tr("已放弃截图"), on: screen, action: (tr("恢复"), { [weak self] in self?.restoreDiscarded() }))
    }
    func restoreDiscarded() {
        guard loading == nil, selection == nil, recorder == nil, privacyWindow == nil, NSApp.modalWindow == nil,
            let restore = discarded.take() else {
            NSSound.beep()
            return
        }
        dismissScanNotice()
        keys.cancel()
        previousApp = NSWorkspace.shared.frontmostApplication
        restore()
    }
    private func syncAccessoryPolicyIfIdle() {
        guard loading == nil, selection == nil, recorder == nil,
            startWindow == nil, onboardingWindow == nil, settingsWindow == nil, shortcutGuideWindow == nil, feedbackWindow == nil,
            windows.isEmpty, libraryWindow == nil, batchWindow == nil, comparisonWindow == nil,
            privacyWindow == nil else { return }
        guard let app = NSApp else { return }
        if app.activationPolicy() != .accessory { app.setActivationPolicy(.accessory) }
    }
    func hideOwnWindowsForLiveCapture() {
        startWindow?.close()
        shortcutGuideWindow?.close()
        feedbackWindow?.close()
        libraryWindow?.close()
        batchWindow?.close()
        clipPreview?.model.pause()
        clipPreview?.panel?.orderOut(nil)
        for card in previews { card.panel?.orderOut(nil) }
        for pin in pins { pin.panel?.orderOut(nil) }
        if !restoreSettings, settingsWindow?.isVisible == true, settingsWindow?.isMiniaturized == false {
            restoreSettings = true
            settingsWindow?.orderOut(nil)
        }
        for window in windows where window.isVisible && !window.isMiniaturized {
            window.clip?.pause()
            window.orderOut(nil)
            if !hiddenWindows.contains(where: { $0 === window }) {
                hiddenWindows.append(window)
            }
        }
    }
    static func activationTargetPID(
        targetPID: pid_t?, previousPID: pid_t?, ownPID: pid_t, preferTarget: Bool
    ) -> pid_t? {
        if preferTarget, let targetPID, targetPID != ownPID { return targetPID }
        if preferTarget, let targetPID, targetPID == ownPID { return nil }
        if let previousPID, previousPID != ownPID { return previousPID }
        if let targetPID, targetPID != ownPID { return targetPID }
        return nil
    }
    private func restoreFocus(to previous: NSRunningApplication?) {
        guard let previous, previous.processIdentifier != ProcessInfo.processInfo.processIdentifier,
            selection == nil, loading == nil, let app = NSApp, app.isActive, app.modalWindow == nil else { return }
        previous.activate()
    }
    private func restoreWindows(restoreFocus: Bool = false) {
        clipPreview?.panel?.orderFrontRegardless()
        for card in previews { card.panel?.orderFrontRegardless() }
        for pin in pins { pin.panel?.orderFrontRegardless() }
        for window in hiddenWindows { window.orderFront(nil) }
        if restoreSettings { settingsWindow?.orderFront(nil) }
        restoreSettings = false
        hiddenWindows.removeAll()
        if restoreFocus { self.restoreFocus(to: previousApp) }
        previousApp = nil
        syncAccessoryPolicyIfIdle()
    }
    private func cancelCapture() {
        loading?.cancel()
        loading = nil
        endCountdown()
        if let selection {
            selection.cancel()
            return
        }
        endOverlayCancelKeys()
        if pendingIntent != nil, let privacyWindow {
            privacyWindow.close()
        }
        restoreWindows()
        failPendingIntent(CancellationError())
    }
    private func beginOverlayCancelKeys(for picker: SelectionSession) {
        endOverlayCancelKeys()
        overlayCancelKeys = keys.registerTemporary([
            .init(code: UInt32(kVK_Escape), modifiers: 0) { [weak self, weak picker] in
                guard let self, let picker, self.selection === picker else { return }
                self.cancelCapture()
            }
        ])
    }
    private func endOverlayCancelKeys() {
        guard !overlayCancelKeys.isEmpty else { return }
        keys.unregisterTemporary(overlayCancelKeys)
        overlayCancelKeys = []
    }
    private func endCountdown() {
        countdownID = nil
        countdown?.close()
        countdown?.contentView = nil
        countdown = nil
        keys.unregisterTemporary(cancelKeys)
        cancelKeys = []
    }
    private func wait(_ seconds: Int, screen: NSScreen) async throws {
        guard seconds > 0 else { return }
        try Task.checkCancellation()
        let id = UUID()
        countdownID = id
        let cancel = { [weak self] in
            guard let self, self.countdownID == id else { return }
            self.cancelCapture()
        }
        // 倒计时期间焦点在目标应用，本地事件监听收不到 Esc。
        cancelKeys = keys.registerTemporary([
            .init(code: UInt32(kVK_Escape), modifiers: 0, handler: cancel)
        ])
        defer { if countdownID == id { endCountdown() } }
        let p = screen.visibleFrame.center.offset(-58, -62)
        for n in (1...seconds).reversed() {
            try Task.checkCancellation()
            countdown?.close()
            let content = VStack(spacing: 6) {
                Text(String(n)).font(.system(size: 44, weight: .medium))
                Button(tr("取消"), action: cancel).buttonStyle(.plain)
            }.frame(width: 116, height: 124).floatingSurface(RoundedRectangle(cornerRadius: 28))
            countdown = floatingPanel(content, size: CGSize(width: 116, height: 124), origin: p)
            try await Task.sleep(for: .seconds(1))
        }
    }
    func completeScreenshot(_ image: CGImage, shot: ShotOptions, screen: NSScreen, scale: CGFloat,
        source: CaptureSource? = nil, pasteboard: NSPasteboard = .general,
        presentReview: ((PrivacyReview) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        let command: SelectionCommand? = shot.isPrivate ? .privacy : shot.command
        let request = command == .text || command == .qr ? ClipboardRequest(pasteboard) : nil
        var rendered: CGImage?
        if let annotations = shot.annotations {
            rendered = try await Task.detached(priority: .userInitiated) {
                var artwork = Artwork(image)
                artwork.edits = annotations
                return try artwork.render()
            }.value
            try Task.checkCancellation()
        }
        let output = rendered ?? image
        // 专用操作只消费选区成图。隐私核对、提取和置顶都绕过普通截图的自动交付与归档。
        switch command {
        case .privacy:
            recall.clear()
            let review = PrivacyReview(image: output, scale: scale, settings: settings,
                pasteboard: pasteboard, transferDirectory: sessionURL)
            if let id = pendingIntent?.id {
                review.onComplete = { [weak self] result in
                    guard let self, self.pendingIntent?.id == id else { return }
                    self.resolvePendingIntent(result)
                }
            }
            (presentReview ?? showPrivacy)(review)
            return
        case .pin:
            _ = showPin(output, on: screen, screenRect: source?.screenRect)
            if let id = pendingIntent?.id {
                let name = settings.fileName(tr("置顶图片"))
                let directory = sessionURL
                do {
                    let file = try await Task.detached(priority: .userInitiated) {
                        try ImageActions.transferFile(Artwork(output), name: name, in: directory, type: .png, scale: 1)
                    }.value
                    if pendingIntent?.id == id { finishPendingIntent(file.path) }
                } catch {
                    if pendingIntent?.id == id { failPendingIntent(error) }
                }
            }
            return
        case .text, .qr:
            let useCodeMode = pendingIntent?.codeMode ?? settings.ocrCodeMode
            let text = try await TextScan.content(output, qr: command == .qr, codeMode: useCodeMode)
            try Task.checkCancellation()
            if !text.isEmpty { try request?.write([text as NSString]) }
            showScanNotice(text.isEmpty ? tr("未识别到内容") : tr("已复制到剪贴板"), on: screen)
            if pendingIntent != nil { finishPendingIntent(text) }
            return
        case nil: break
        }
        if let region = source?.region, let id = screen.displayID { lastRegion = (id, region) }
        let intentID = pendingIntent?.id
        let persistedTask = addImage(
            image, name: settings.fileName(tr("截屏")), capture: (screen, shot, pasteboard),
            scale: scale, edits: shot.annotations, source: source, rendered: rendered)
        if let intentID {
            let targetEntry = lastScreenshot
            let name = settings.fileName(tr("截屏"))
            let directory = sessionURL
            let copyScale = settings.output.copyAtOne ? scale : 1
            do {
                let file: URL
                if let persisted = await persistedTask?.value,
                   persisted.url.pathExtension.lowercased() == "png",
                   FileManager.default.fileExists(atPath: persisted.url.path) {
                    file = persisted.url
                } else if let existing = targetEntry?.screenshot?.persistedFile(for: copyScale) {
                    file = existing
                } else {
                    file = try await Task.detached(priority: .userInitiated) {
                        try ImageActions.transferFile(Artwork(output), name: name, in: directory, type: .png, scale: copyScale)
                    }.value
                    if let targetEntry {
                        propagateSavedFile(file, scale: copyScale, for: targetEntry)
                    }
                }
                if pendingIntent?.id == intentID { finishPendingIntent(file.path) }
            } catch {
                if pendingIntent?.id == intentID { failPendingIntent(error) }
            }
        }
    }

    func dismissScanNotice() {
        scanNotice?.close()
        scanNotice = nil
        scanNoticeText = nil
    }

    func showScanNotice(_ text: String, on screen: NSScreen, duration: Duration? = nil,
        action: (title: String, perform: () -> Void)? = nil) {
        dismissScanNotice()
        let frame = screen.visibleFrame
        let measured = NSAttributedString(
            string: text + (action?.title ?? ""),
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular), weight: .medium)]
        ).size().width
        let width = min(frame.width - 24, max(208, ceil(measured) + (action == nil ? 44 : 84)))
        let panel = floatingPanel(
            HStack(spacing: 6) {
                Text(text).font(.callout.weight(.medium)).lineLimit(1)
                if let action {
                    BarPillButton(symbol: "arrow.uturn.backward", label: action.title, title: action.title, perform: action.perform)
                }
            }.frame(width: width, height: 38)
                // 阴影交给窗口画，自带的会被窗口边界裁成方角。
                .darkHUDSurface(Capsule(), shadow: false)
                .foregroundStyle(Color.white.opacity(0.95))
                .environment(\.colorScheme, .dark),
            size: CGSize(width: width, height: 38),
            origin: CGPoint(x: frame.midX - width / 2, y: frame.minY + 42),
            darkHUD: true
        )
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        panel.ignoresMouseEvents = action == nil
        panel.animationBehavior = .none
        scanNotice = panel
        scanNoticeText = text
        Task { [weak self, weak panel] in
            try? await Task.sleep(for: duration ?? (action == nil ? .milliseconds(1250) : .seconds(6)))
            guard let self, let panel, scanNotice === panel else { return }
            dismissScanNotice()
        }
    }

    private func capture(
        _ mode: Mode, source: CaptureSource, screen: NSScreen, delay: Int, shot: ShotOptions,
        resuming: ScrollCapture? = nil, draggedImage: CGImage? = nil
    ) {
        loading = Task {
            var scrolling = resuming
            do {
                let options = RecordingOptions(mode)
                if options.mic {
                    let granted = await AVCaptureDevice.requestAccess(for: .audio)
                    try Task.checkCancellation()
                    if !granted {
                        loading = nil
                        restoreWindows()
                        permission(mic: true)
                        return
                    }
                }
                try await wait(delay, screen: screen)
                try Task.checkCancellation()
                if mode.isMovie || shot.scroll != nil { hideOwnWindowsForLiveCapture() }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                if draggedImage == nil, let targetPID = Self.activationTargetPID(
                    targetPID: shot.targetPID, previousPID: previousApp?.processIdentifier,
                    ownPID: ownPID, preferTarget: shot.scroll != nil || mode.isMovie),
                    let targetApp = NSRunningApplication(processIdentifier: targetPID),
                    !targetApp.isActive
                {
                    targetApp.activate()
                }
                if mode == .shot {
                    let image: CGImage
                    var shot = shot
                    if let draggedImage {
                        image = draggedImage
                    } else if let axis = shot.scroll, source.region != nil {
                        shot.action = shot.action.landingInPreview
                        let session = scrolling ?? ScrollCapture(axis)
                        scrolling = session
                        activeScroll = (session, screen.displayID)
                        defer { if activeScroll?.session === session { activeScroll = nil } }
                        image = try await session.run(
                            source: source, screen: screen, hideDesktopIcons: shot.hideDesktopIcons, keys: keys)
                    } else {
                        image = try await source.screenshot(
                            includeCursor: shot.includeCursor, shadow: shot.windowShadow,
                            transparent: shot.windowClear)
                    }
                    try Task.checkCancellation()
                    settings.playCaptureSound()
                    try await completeScreenshot(image, shot: shot, screen: screen, scale: source.screenshotScale,
                        source: source)
                    try Task.checkCancellation()
                    loading = nil
                    restoreWindows()
                } else {
                    let name = settings.fileName(mode == .gif ? tr("动图") : tr("录屏"))
                    let folder = try recordings.create(name: name, mode: mode, fps: options.fps)
                    let rec = Recorder(
                        mode, source: source, options: options, screen: screen, directory: folder, name: name,
                        diagnostics: diagnostics
                    ) { [weak studio = self] clip, error in
                        guard let studio else { return }
                        let cancelled = studio.recorder?.cancelled ?? false
                        studio.completeRecording(
                            folder: folder, clip: clip, error: error, cancelled: cancelled, screen: screen)
                    }
                    recorder = rec
                    loading = nil
                    keys.setRecording(true)
                    updateStatus()
                    rec.start()
                }
            } catch {
                if !Task.isCancelled {
                    loading = nil
                    restoreWindows()
                    if !(error is CancellationError) {
                        failPendingIntent(error)
                        let category = mode == .shot ? "capture" : "recording"
                        let event = mode == .shot
                            ? (shot.scroll != nil ? "scroll_capture_failed" : "screenshot_failed")
                            : "recording_start_failed"
                        reportError(error, category: category, event: event, fields: ["mode": mode.diagnosticKey])
                    } else if let scrolling, scrolling.cancelled, scrolling.canUndo {
                        offerRestore(on: screen) { [self] in
                            capture(mode, source: source, screen: screen, delay: 0, shot: shot, resuming: scrolling)
                        }
                        failPendingIntent(CancellationError())
                    } else {
                        failPendingIntent(CancellationError())
                    }
                }
            }
        }
    }
    func completeRecording(folder: URL, clip: Clip?, error: Error?, cancelled: Bool, screen: NSScreen?) {
        recorder = nil
        if cancelled {
            try? recordings.remove(folder)
        } else if clip == nil {
            try? recordings.removeEmpty(folder)
        }
        recordings.refreshSize()
        updateStatus()
        keys.setRecording(false)
        restoreWindows()
        if !cancelled, let clip {
            unsaved.formUnion(clip.files)
            let entry = Recent(media: .recording(clip))
            remember(entry)
            if settings.autoSaveRecordings {
                autoSaveRecording(clip, screen: screen)
            }
            if let screen { presentRecording(entry, screen: screen) }
        }
        if !cancelled, let error { reportError(error, category: "recording", event: "recording_failed") }
        if pendingIntent != nil {
            if cancelled {
                failPendingIntent(CancellationError())
            } else if let error {
                failPendingIntent(error)
            } else if let clip, let file = clip.files.first {
                finishPendingIntent(file.path)
            } else {
                failPendingIntent(CancellationError())
            }
        }
    }
    private func permission(mic: Bool) {
        failPendingIntent(CancellationError())
        diagnostics.warning(category: "permissions", event: mic ? "microphone_denied" : "screen_capture_denied")
        let a = NSAlert()
        a.messageText = mic ? tr("允许 modaShot 访问麦克风") : tr("允许 modaShot 捕捉屏幕")
        a.informativeText =
            mic
            ? tr("在系统设置的「麦克风」中允许 modaShot，或在录制栏关闭麦克风。")
            : tr("在系统设置的「录屏与系统录音」中打开 modaShot。按系统提示重新打开应用，之后可以从菜单栏开始捕捉。")
        a.addButton(withTitle: tr("打开系统设置"))
        a.addButton(withTitle: tr("稍后"))
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            if mic {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            } else {
                _ = ScreenCaptureAccess.openSettings()
            }
        }
    }
}

extension Mode {
    var diagnosticKey: String {
        switch self {
        case .shot: "shot"
        case .gif: "gif"
        case .video: "video"
        }
    }
}

extension Scope {
    var diagnosticKey: String {
        switch self {
        case .area: "area"
        case .window: "window"
        case .display: "display"
        }
    }
}
