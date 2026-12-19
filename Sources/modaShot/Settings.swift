import AppKit
import AVFoundation
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: String, CaseIterable {
    case general = "通用"
    case screenshot = "截图"
    case output = "输出"
    case recording = "录制"
    case shortcuts = "快捷键"
    case updates = "更新"

    var title: String { tr(rawValue) }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .screenshot: "rectangle.dashed"
        case .output: "square.and.arrow.up"
        case .recording: "record.circle"
        case .shortcuts: "keyboard"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }
}

struct ScreenshotAction: Codable, Hashable {
    enum Destination: String, Codable { case preview, editor, stay }
    var destination: Destination
    var copies = false
    var saves = false
    var showsPreview: Bool { destination == .preview }
    var valid: Bool { destination != .stay || copies || saves }

    static let preview = Self(destination: .preview)
    static let clipboard = Self(destination: .stay, copies: true)
    static let copyAndPreview = Self(destination: .preview, copies: true)
    static let annotate = Self(destination: .editor)
    static let file = Self(destination: .stay, saves: true)
    static let presets: [Self] = [.preview, .clipboard, .copyAndPreview, .annotate, .file]

    var title: String {
        switch self {
        case .preview: return tr("仅显示浮窗")
        case .clipboard: return tr("仅复制到剪贴板")
        case .copyAndPreview: return tr("复制并显示浮窗")
        case .annotate: return tr("直接打开标注")
        case .file: return tr("仅保存到文件夹")
        default:
            var steps: [String] = []
            if copies { steps.append(tr("复制")) }
            if saves { steps.append(tr("保存")) }
            if destination == .editor { steps.append(tr("标注")) }
            if showsPreview { steps.append(tr("浮窗")) }
            return steps.joined(separator: tr("、"))
        }
    }
}

enum ScreenshotFormat: String, CaseIterable {
    case png = "PNG"
    case jpeg = "JPEG"
    case heic = "HEIC"
    var type: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        }
    }
}

@MainActor
final class ScreenshotSettings: ObservableObject {
    @Published var page: SettingsPage = .screenshot
    @Published var revealPlans = false
    @Published var generalPageID = UUID()
    static let durations = [3, 5, 10, 15, 30, 0]
    static let defaultsSchemaVersionKey = "defaultsSchemaVersion"
    static let currentDefaultsSchemaVersion = 2

    static func migrateDefaultsIfNeeded(_ defaults: UserDefaults) {
        let version = defaults.integer(forKey: defaultsSchemaVersionKey)
        guard version < currentDefaultsSchemaVersion else { return }
        // v0 -> v1：将旧默认值迁移为「保留选区 + 复制并显示浮窗」。
        if version < 1 {
            if defaults.object(forKey: "instantShot") as? Bool == true {
                defaults.set(false, forKey: "instantShot")
            }
            if let data = defaults.data(forKey: "screenshotWorkflow"),
                let saved = try? JSONDecoder().decode(ScreenshotAction.self, from: data),
                saved.valid, saved == .preview
            {
                defaults.set(try? JSONEncoder().encode(ScreenshotAction.copyAndPreview), forKey: "screenshotWorkflow")
            }
            if defaults.string(forKey: "screenshotAction") == "preview" {
                defaults.removeObject(forKey: "screenshotAction")
            }
        }
        // v1 -> v2：一次性将默认全局快捷键刷新为统一 ⌃⇧ 方案，升级后保留用户自定义。
        if version < 2 {
            defaults.set(try? JSONEncoder().encode(GlobalKeys.standard), forKey: GlobalKeys.storageKey)
        }
        defaults.set(currentDefaultsSchemaVersion, forKey: defaultsSchemaVersionKey)
    }
    let defaults: UserDefaults
    @Published var drafts: DraftLimits {
        didSet { defaults.set(try? JSONEncoder().encode(drafts), forKey: "draftLimits") }
    }
    @Published var output: OutputPreferences {
        didSet { defaults.set(try? JSONEncoder().encode(output), forKey: "outputPreferences") }
    }

    @Published var plans: [String: CapturePlan] {
        didSet { defaults.set(try? JSONEncoder().encode(plans), forKey: "capturePlans") }
    }
    @Published var workflows: [String: ScreenshotAction] {
        didSet { defaults.set(try? JSONEncoder().encode(workflows), forKey: "workflows") }
    }
    @Published var folders: [String: String] {
        didSet { defaults.set(folders, forKey: "workflowFolders") }
    }
    func workflow(_ key: Shortcut) -> ScreenshotAction {
        if let stored = workflows[key.rawValue], stored.valid { return stored }
        switch key {
        case .quickCopy: return .clipboard
        case .quickEdit: return .annotate
        case .quickSave: return .file
        default: return action
        }
    }
    func saveFolder(_ key: Shortcut) -> URL {
        guard let path = folders[key.rawValue] else { return folder }
        return URL(fileURLWithPath: path)
    }
    @Published var action: ScreenshotAction {
        didSet {
            defaults.set(try? JSONEncoder().encode(action), forKey: "screenshotWorkflow")
            if !ScreenshotAction.presets.contains(action) { custom = action }
        }
    }
    @Published private(set) var custom: ScreenshotAction? {
        didSet { if let custom { defaults.set(try? JSONEncoder().encode(custom), forKey: "customWorkflow") } }
    }
    var choices: [ScreenshotAction] { ScreenshotAction.presets + (custom.map { [$0] } ?? []) }
    var flowSummary: String {
        let release = instantShot ? tr("立即截图") : tr("保留选区动作栏")
        return tr("当前流程：框选松手 → %@ → %@", release, action.title)
    }
    @Published var folder: URL { didSet { defaults.set(folder, forKey: "screenshotFolder") } }
    @Published var format: ScreenshotFormat { didSet { defaults.set(format.rawValue, forKey: "screenshotFormat") } }
    @Published var onLeft: Bool { didSet { defaults.set(onLeft, forKey: "previewOnLeft") } }
    @Published var duration: Int { didSet { defaults.set(duration, forKey: "previewSeconds") } }
    @Published var alwaysShowTools: Bool { didSet { defaults.set(alwaysShowTools, forKey: "previewTools") } }
    @Published var dismissAfterAction: Bool {
        didSet { defaults.set(dismissAfterAction, forKey: "previewDismiss") }
    }
    @Published var instantShot: Bool { didSet { defaults.set(instantShot, forKey: "instantShot") } }
    @Published var freezeScreen: Bool { didSet { defaults.set(freezeScreen, forKey: "freezeScreen") } }
    @Published var privateKeywords: String { didSet { defaults.set(privateKeywords, forKey: "privateKeywords") } }
    @Published var allowReframe: Bool { didSet { defaults.set(allowReframe, forKey: "allowReframe") } }
    @Published var captureSound: Bool {
        didSet {
            defaults.set(captureSound, forKey: "captureSound")
            if !captureSound { playingSound?.stop() }
        }
    }
    private let soundDirectory: URL
    @Published private(set) var customSounds: [CaptureTone]
    var selectedSound: CaptureTone? {
        (CaptureTone.builtIn + CaptureTone.system + customSounds).first { $0.id == soundName }
    }

    func importSound(_ source: URL) async throws {
        let directory = soundDirectory
        let id = try await Task.detached(priority: .userInitiated) {
            try CaptureTone.importFile(source, into: directory)
        }.value
        customSounds = CaptureTone.custom(in: directory)
        soundName = id
    }

    func removeSound() throws {
        guard let sound = customSounds.first(where: { $0.id == soundName }) else { return }
        try FileManager.default.removeItem(at: sound.url)
        soundName = "Pop"
        customSounds.removeAll { $0.id == sound.id }
    }
    @Published var soundName: String {
        didSet {
            defaults.set(soundName, forKey: "captureSoundName")
            playingSound?.stop()
            playingSound = nil
        }
    }
    @Published var soundVolume: Double {
        didSet {
            defaults.set(soundVolume, forKey: "captureSoundVolume")
            playingSound?.volume = Float(soundVolume)
        }
    }
    private var playingSound: AVAudioPlayer?

    func playCaptureSound() {
        guard captureSound, soundVolume > 0 else { return }
        if playingSound == nil, let tone = selectedSound {
            playingSound = try? AVAudioPlayer(contentsOf: tone.url)
            if playingSound == nil, soundName != "Pop" {
                soundName = "Pop"
                if let fallback = selectedSound { playingSound = try? AVAudioPlayer(contentsOf: fallback.url) }
            }
        }
        guard let sound = playingSound else { return }
        sound.currentTime = 0
        sound.volume = Float(soundVolume)
        sound.play()
    }
    @Published var includeCursor: Bool { didSet { defaults.set(includeCursor, forKey: "shotCursor") } }
    @Published var windowShadow: Bool { didSet { defaults.set(windowShadow, forKey: "windowShadow") } }
    @Published var windowClear: Bool { didSet { defaults.set(windowClear, forKey: "windowClear") } }
    @Published var firstTool: DrawingTool { didSet { defaults.set(firstTool.key, forKey: "firstTool") } }
    @Published var hideDesktopIcons: Bool { didSet { defaults.set(hideDesktopIcons, forKey: "hideDesktopIcons") } }
    @Published var nameTemplate: String { didSet { defaults.set(nameTemplate, forKey: "nameTemplate") } }
    @Published var rememberStyles: Bool {
        didSet {
            defaults.set(rememberStyles, forKey: "rememberStyles")
            inks = rememberStyles ? Self.savedInks(defaults) : [:]
        }
    }
    @Published private(set) var inks: [String: Ink]

    func fileName(_ kind: String, date: Date = Date()) -> String {
        CaptureName.render(nameTemplate, kind: kind, date: date)
    }

    private static func savedInks(_ defaults: UserDefaults) -> [String: Ink] {
        guard let data = defaults.data(forKey: "annotationStyles") else { return [:] }
        return (try? JSONDecoder().decode([String: Ink].self, from: data)) ?? [:]
    }

    func store(_ ink: Ink, for key: String) {
        guard rememberStyles, inks[key] != ink else { return }
        inks[key] = ink
        defaults.set(try? JSONEncoder().encode(inks), forKey: "annotationStyles")
    }

    func resetStyles() {
        defaults.removeObject(forKey: "annotationStyles")
        inks = [:]
    }

    init(defaults: UserDefaults = .standard, soundDirectory: URL = CaptureTone.directory) {
        self.defaults = defaults
        self.soundDirectory = soundDirectory
        let imported = CaptureTone.custom(in: soundDirectory)
        customSounds = imported
        windowShadow = defaults.bool(forKey: "windowShadow")
        windowClear = defaults.object(forKey: "windowClear") as? Bool ?? true
        folders = defaults.dictionary(forKey: "workflowFolders") as? [String: String] ?? [:]
        plans = defaults.data(forKey: "capturePlans").flatMap {
            try? JSONDecoder().decode([String: CapturePlan].self, from: $0)
        } ?? [:]
        workflows =
            defaults.data(forKey: "workflows").flatMap {
                try? JSONDecoder().decode([String: ScreenshotAction].self, from: $0)
            } ?? [:]
        drafts = defaults.data(forKey: "draftLimits").flatMap {
            try? JSONDecoder().decode(DraftLimits.self, from: $0)
        } ?? DraftLimits()
        output =
            defaults.data(forKey: "outputPreferences").flatMap {
                try? JSONDecoder().decode(OutputPreferences.self, from: $0)
            } ?? OutputPreferences()
        hideDesktopIcons = defaults.bool(forKey: "hideDesktopIcons")
        nameTemplate = defaults.string(forKey: "nameTemplate") ?? CaptureName.standard
        let remember = defaults.object(forKey: "rememberStyles") as? Bool ?? true
        rememberStyles = remember
        inks = remember ? Self.savedInks(defaults) : [:]
        func load(_ key: String) -> ScreenshotAction? {
            guard let data = defaults.data(forKey: key),
                let value = try? JSONDecoder().decode(ScreenshotAction.self, from: data), value.valid
            else { return nil }
            return value
        }
        Self.migrateDefaultsIfNeeded(defaults)
        let previous: [String: ScreenshotAction] = [
            "preview": .preview, "clipboard": .clipboard,
            "copyAndPreview": .copyAndPreview, "annotate": .annotate,
        ]
        let saved =
            load("screenshotWorkflow") ?? previous[defaults.string(forKey: "screenshotAction") ?? ""] ?? .copyAndPreview
        action = saved
        custom = ScreenshotAction.presets.contains(saved) ? load("customWorkflow") : saved
        folder = defaults.url(forKey: "screenshotFolder") ?? URL.picturesDirectory
        format = ScreenshotFormat(rawValue: defaults.string(forKey: "screenshotFormat") ?? "") ?? .png
        onLeft = defaults.bool(forKey: "previewOnLeft")
        let seconds = defaults.object(forKey: "previewSeconds") as? Int ?? 10
        duration = Self.durations.contains(seconds) ? seconds : 10
        alwaysShowTools = defaults.bool(forKey: "previewTools")
        dismissAfterAction = defaults.bool(forKey: "previewDismiss")
        instantShot = defaults.object(forKey: "instantShot") as? Bool ?? false
        freezeScreen = defaults.object(forKey: "freezeScreen") as? Bool ?? true
        privateKeywords = defaults.string(forKey: "privateKeywords") ?? ""
        allowReframe = defaults.object(forKey: "allowReframe") as? Bool ?? true
        captureSound = defaults.object(forKey: "captureSound") as? Bool ?? true
        let name = defaults.string(forKey: "captureSoundName") ?? "Pop"
        let sounds = CaptureTone.builtIn + CaptureTone.system + imported
        soundName = sounds.contains { $0.id == name } ? name : "Pop"
        let volume = defaults.object(forKey: "captureSoundVolume") as? Double ?? 1
        soundVolume = min(1, max(0, volume))
        includeCursor = defaults.bool(forKey: "shotCursor")
        let toolKey = defaults.string(forKey: "firstTool")
        firstTool = DrawingTool.allCases.first { $0.key == toolKey } ?? .arrow
    }
}

final class SettingsWindow: NSWindow {
    static let defaultSize = CGSize(width: 816, height: 620)
    let settings: ScreenshotSettings
    let keys: GlobalKeys

    init(settings: ScreenshotSettings, keys: GlobalKeys) {
        self.settings = settings
        self.keys = keys
        super.init(
            contentRect: CGRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = tr("modaShot 设置")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isMovableByWindowBackground = true
        appearance = NSAppearance(named: .aqua)
        backgroundColor = NSColor(hex: 0xf9fafc)
        isReleasedWhenClosed = false
        let view = NSHostingView(rootView: SettingsView(settings: settings, keys: keys).appLocale())
        view.safeAreaRegions = []
        view.sizingOptions = []
        contentView = view
        center()
    }

    func select(_ page: SettingsPage) {
        keys.cancel()
        if page == .general && settings.page == .general { settings.generalPageID = UUID() }
        settings.page = page
    }

    override func resignKey() {
        keys.cancel()
        super.resignKey()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keys.editing != nil {
            keys.record(event)
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keys.editing != nil, event.type == .keyDown {
            keys.record(event)
            return true
        }
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command {
            switch event.charactersIgnoringModifiers {
            case "w": performClose(nil)
            case "q": NSApp.terminate(nil)
            case let key? where key.count == 1:
                if let index = Int(key), SettingsPage.allCases.indices.contains(index - 1) {
                    select(SettingsPage.allCases[index - 1])
                    return true
                }
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum SettingsAppearance {
    static let canvas = Color(red: 0.977, green: 0.979, blue: 0.985)
}

private enum SettingsLayout {
    static let titleBarHeight: CGFloat = 32
    static let headingHeight: CGFloat = 40
    static let contentInset: CGFloat = 22
}

struct SettingsCard<Content: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let content: Content

    init(_ title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 15, weight: .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 7)
            content
                .padding(.horizontal, 9)
                .padding(.bottom, 7)
        }
        .background(Color.white.opacity(0.88), in: RoundedRectangle(cornerRadius: 15))
        .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.6))
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let symbol: String
    let detail: String?
    let value: String?
    @ViewBuilder let control: Control

    init(_ title: String, _ symbol: String, detail: String? = nil, value: String? = nil,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.value = value
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.secondary)
                .frame(width: 23)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .medium))
                if let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let value {
                Text(value).font(.system(size: 12)).monospacedDigit().foregroundStyle(Color.secondary)
            }
            control
        }
        .toggleStyle(.switch)
        .controlSize(.regular)
        .frame(minHeight: 50)
    }
}

struct SettingsDivider: View {
    var body: some View { Divider().padding(.leading, 35) }
}

struct SettingsView: View {
    @ObservedObject var settings: ScreenshotSettings
    let keys: GlobalKeys
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(settings: settings) { page in
                keys.cancel()
                if page == .general && settings.page == .general { settings.generalPageID = UUID() }
                if reduceMotion {
                    settings.page = page
                } else {
                    withAnimation(.easeOut(duration: 0.14)) { settings.page = page }
                }
            }
            Rectangle().fill(Color.black.opacity(0.09)).frame(width: 0.5)
            VStack(spacing: 0) {
                SettingsPageHeader(page: settings.page)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch settings.page {
                        case .general: GeneralPreferences().id(settings.generalPageID)
                        case .screenshot: ScreenshotSettingsView(settings: settings)
                        case .output: OutputSettings(settings: settings)
                        case .recording: RecordingPreferences()
                        case .shortcuts: ShortcutPreferences(keys: keys, settings: settings)
                        case .updates: UpdateSettings()
                        }
                    }
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(settings.page)
                .transition(reduceMotion ? .identity : .opacity)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: settings.page)
            .padding(.horizontal, SettingsLayout.contentInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsAppearance.canvas)
        .foregroundStyle(Theme.ink)
        .tint(Theme.accent)
        .preferredColorScheme(.light)
        .ignoresSafeArea()
    }
}

private struct SettingsSidebar: View {
    @ObservedObject var settings: ScreenshotSettings
    let select: (SettingsPage) -> Void
    @ObservedObject private var updates = UpdateCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Image(nsImage: NSImage(named: "modaShot") ?? NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
                    .accessibilityHidden(true)
                BrandName(size: 18)
            }
            .frame(height: SettingsLayout.headingHeight)
            .padding(.top, SettingsLayout.titleBarHeight)

            ForEach(SettingsPage.allCases, id: \.self) { page in
                if page == .general {
                    Divider().padding(.horizontal, 10).padding(.vertical, 10)
                }
                SettingsNavigationRow(page: page, selected: page == settings.page,
                                      updateAvailable: page == .updates && updates.availableVersion != nil) {
                    select(page)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(width: 144)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color.black.opacity(0.045))
    }
}

private struct SettingsNavigationRow: View {
    let page: SettingsPage
    let selected: Bool
    let updateAvailable: Bool
    let action: () -> Void
    @ViewState private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: page.icon)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(page.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if updateAvailable {
                    Circle().fill(Theme.accent).frame(width: 6, height: 6)
                }
            }
            .foregroundStyle(selected ? Theme.accent : Theme.ink)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(selected ? Theme.accent.opacity(0.11) : hovered ? Color.black.opacity(0.045) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(selected ? Theme.accent.opacity(0.28) : .clear, lineWidth: 0.7)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.vertical, 1)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(page.title)
    }
}

private struct SettingsPageHeader: View {
    let page: SettingsPage

    var body: some View {
        Text(page.title)
            .font(.system(size: 20, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: SettingsLayout.headingHeight)
            .padding(.top, SettingsLayout.titleBarHeight)
    }
}

struct UpdateSettings: View {
    var body: some View {
        SettingsCard(tr("软件更新"), subtitle: tr("保持 modaShot 为最新版本。")) {
            UpdatePreferences()
        }
    }
}

struct GeneralPreferences: View {
    @Bindable private var appLocale = AppLocale.shared
    private static let loginService: SMAppService? = {
        guard Bundle.main.bundleIdentifier == "com.modashot.capture",
            Bundle.main.bundleURL.lastPathComponent == "modaShot.app"
        else { return nil }
        return SMAppService.mainApp
    }()
    @ViewState private var loginStatus = Self.loginService?.status
    @ViewState private var loginError = ""

    private func updateLogin(_ enabled: Bool) {
        guard let service = Self.loginService else { return }
        loginError = ""
        do {
            if enabled { try service.register() } else { try service.unregister() }
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = service.status
    }

    var body: some View {
        SettingsCard(tr("应用"), subtitle: tr("语言和登录启动行为。")) {
            VStack(spacing: 0) {
                SettingsRow(tr("语言"), "globe") {
                    Picker(tr("语言"), selection: $appLocale.preference) {
                        Text(tr("跟随系统")).tag(AppLanguage.system)
                        Text(verbatim: "简体中文").tag(AppLanguage.chinese)
                        Text(verbatim: "English").tag(AppLanguage.english)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsDivider()
                SettingsRow(tr("登录时启动 modaShot"), "power",
                            detail: loginStatus == nil ? tr("请从应用程序文件夹打开 modaShot.app。") : nil) {
                    Toggle(tr("登录时启动 modaShot"),
                           isOn: Binding(get: { loginStatus == .enabled }, set: updateLogin))
                        .labelsHidden()
                        .disabled(loginStatus == nil || loginStatus == .requiresApproval)
                }
                if loginStatus == .requiresApproval || !loginError.isEmpty {
                    HStack {
                        Text(loginStatus == .requiresApproval ? tr("等待系统批准") : loginError)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button(tr("打开登录项…")) { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(.link)
                    }
                    .padding(.leading, 35)
                    .padding(.vertical, 8)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = Self.loginService?.status
        }
    }
}

struct ScreenshotSettingsView: View {
    @ObservedObject var settings: ScreenshotSettings
    @ViewState private var expanded = false
    @ViewState private var confirmingReset = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text(settings.flowSummary)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(0.18), lineWidth: 0.7)
            )
            .accessibilityElement(children: .combine)
            SettingsCard(tr("截图流程"), subtitle: tr("决定松手后的行为和截图完成后的交付方式。")) {
                VStack(spacing: 0) {
                    SettingsRow(tr("选区松手后"), "hand.tap") {
                        Picker(tr("选区松手后"), selection: $settings.instantShot) {
                            Text(tr("立即截图")).tag(true)
                            Text(tr("保留选区")).tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                    SettingsDivider()
                    SettingsRow(tr("完成截图后"), "arrow.right.to.line") {
                        Picker(tr("完成截图后"), selection: $settings.action) {
                            ForEach(settings.choices, id: \.self) { action in Text(action.title).tag(action) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    SettingsDivider()
                    Button {
                        if reduceMotion { expanded.toggle() }
                        else { withAnimation(.easeOut(duration: 0.14)) { expanded.toggle() } }
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color.secondary)
                            Text(tr("自定义组合")).font(.system(size: 14, weight: .medium))
                            Spacer()
                        }
                        .frame(minHeight: 50)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? tr("已展开") : tr("已折叠"))
                    if expanded {
                        SettingsDivider()
                        SettingsRow(tr("打开方式"), "rectangle.on.rectangle") {
                            Picker(tr("打开方式"), selection: Binding(
                                get: { settings.action.destination },
                                set: { destination in
                                    var action = settings.action
                                    action.destination = destination
                                    if !action.valid { action.copies = true }
                                    settings.action = action
                                })) {
                                Text(tr("浮窗")).tag(ScreenshotAction.Destination.preview)
                                Text(tr("标注")).tag(ScreenshotAction.Destination.editor)
                                Text(tr("留在当前应用")).tag(ScreenshotAction.Destination.stay)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        SettingsDivider()
                        SettingsRow(tr("复制原图到剪贴板"), "square.on.square") {
                            Toggle(tr("复制原图到剪贴板"), isOn: $settings.action.copies)
                                .labelsHidden()
                                .disabled(settings.action == .clipboard)
                        }
                        SettingsDivider()
                        SettingsRow(tr("保存原图到文件夹"), "folder") {
                            Toggle(tr("保存原图到文件夹"), isOn: $settings.action.saves)
                                .labelsHidden()
                                .disabled(settings.action == .file)
                        }
                    }
                }
            }
            SettingsCard(tr("画面"), subtitle: tr("决定截图中包含哪些屏幕内容。")) {
                VStack(spacing: 0) {
                    SettingsRow(tr("截图时冻结画面"), "pause.rectangle") {
                        Toggle(tr("截图时冻结画面"), isOn: $settings.freezeScreen).labelsHidden()
                    }
                    if settings.freezeScreen {
                        SettingsDivider()
                        SettingsRow(tr("在内存中保留冻结画面 30 秒以调整选区"), "crop") {
                            Toggle(tr("在内存中保留冻结画面 30 秒以调整选区"), isOn: $settings.allowReframe).labelsHidden()
                        }
                    }
                    SettingsDivider()
                    SettingsRow(tr("截图中包含鼠标指针"), "cursorarrow") {
                        Toggle(tr("截图中包含鼠标指针"), isOn: $settings.includeCursor).labelsHidden()
                    }
                    SettingsDivider()
                    SettingsRow(tr("截图时隐藏桌面图标"), "rectangle.on.rectangle") {
                        Toggle(tr("截图时隐藏桌面图标"), isOn: $settings.hideDesktopIcons).labelsHidden()
                    }
                }
            }
            SettingsCard(tr("声音")) {
                VStack(spacing: 0) {
                    SettingsRow(tr("截图后播放提示音"), "speaker.wave.2") {
                        Toggle(tr("截图后播放提示音"), isOn: $settings.captureSound).labelsHidden()
                    }
                    if settings.captureSound {
                        SettingsDivider()
                        CaptureToneControls(settings: settings).padding(.leading, 35).padding(.vertical, 8)
                    }
                }
            }
            SettingsCard(tr("隐私截图"), subtitle: tr("在本机匹配整行文字，分享前请核对遮挡结果。")) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(tr("额外遮挡的关键词，每行一个"), text: $settings.privateKeywords, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                    Text(tr("可填写内部域名、客户名或项目名。"))
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            SettingsCard(tr("窗口截图")) {
                VStack(spacing: 0) {
                    SettingsRow(tr("保留窗口阴影"), "rectangle.dashed") {
                        Toggle(tr("保留窗口阴影"), isOn: $settings.windowShadow).labelsHidden()
                    }
                    SettingsDivider()
                    SettingsRow(tr("透明背景"), "rectangle.on.rectangle") {
                        Toggle(tr("透明背景"), isOn: $settings.windowClear).labelsHidden()
                    }
                }
            }
            SettingsCard(tr("标注"), subtitle: tr("配置打开编辑器时默认使用的工具和样式。")) {
                VStack(spacing: 0) {
                    SettingsRow(tr("默认标注工具"), "pencil.tip") {
                        Picker(tr("默认标注工具"), selection: $settings.firstTool) {
                            ForEach(DrawingTool.allCases, id: \.self) { tool in Text(tr(tool.rawValue)).tag(tool) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    SettingsDivider()
                    SettingsRow(tr("记住每种工具的样式"), "paintbrush") {
                        Toggle(tr("记住每种工具的样式"), isOn: $settings.rememberStyles).labelsHidden()
                    }
                    SettingsDivider()
                    SettingsRow(tr("重置所有标注样式"), "arrow.counterclockwise") {
                        Button(tr("重置")) { confirmingReset = true }.buttonStyle(.borderless)
                    }
                    .alert(tr("重置所有工具的标注样式？"), isPresented: $confirmingReset) {
                        Button(tr("取消"), role: .cancel) {}
                        Button(tr("重置"), role: .destructive) { settings.resetStyles() }
                    } message: {
                        Text(tr("现有标注会保留原来的样式。"))
                    }
                }
            }
        }
    }
}

struct RecordingPreferences: View {
    @AppStorage("recordingPreview") private var recordingPreview = true
    @AppStorage("mic") private var mic = false
    @AppStorage("systemAudio") private var systemAudio = false
    @AppStorage("hideCursor") private var hideCursor = false
    @AppStorage("clicks") private var clicks = false
    @AppStorage("videoFPS") private var videoFPS = 30
    @AppStorage("videoSize") private var videoSize = 2560
    @AppStorage("gifFPS") private var gifFPS = 12
    @AppStorage("gifSize") private var gifSize = 960

    var body: some View {
        VStack(spacing: 14) {
            SettingsCard(tr("录制结束后")) {
                SettingsRow(tr("完成后打开"), "arrow.right.to.line") {
                    Picker(tr("录制结束后"), selection: $recordingPreview) {
                        Text(tr("预览浮窗")).tag(true)
                        Text(tr("打开编辑器")).tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
            SettingsCard(tr("视频")) {
                VStack(spacing: 0) {
                    RecordingQuality(gif: false, fps: $videoFPS, size: $videoSize)
                    SettingsDivider()
                    SettingsRow(tr("录制麦克风"), "mic") {
                        Toggle(tr("录制麦克风"), isOn: $mic).labelsHidden()
                    }
                    SettingsDivider()
                    SettingsRow(tr("录制系统声音"), "speaker.wave.2") {
                        Toggle(tr("录制系统声音"), isOn: $systemAudio).labelsHidden()
                    }
                }
            }
            SettingsCard(tr("GIF")) {
                RecordingQuality(gif: true, fps: $gifFPS, size: $gifSize)
            }
            SettingsCard(tr("指针")) {
                VStack(spacing: 0) {
                    SettingsRow(tr("显示鼠标指针"), "cursorarrow") {
                        Toggle(tr("显示鼠标指针"), isOn: Binding(get: { !hideCursor }, set: { hideCursor = !$0 }))
                            .labelsHidden()
                    }
                    SettingsDivider()
                    SettingsRow(tr("突出显示点击"), "cursorarrow.click") {
                        Toggle(tr("突出显示点击"), isOn: $clicks).labelsHidden().disabled(hideCursor)
                    }
                }
            }
        }
    }
}

struct RecordingQuality: View {
    let gif: Bool
    @Binding var fps: Int
    @Binding var size: Int
    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(tr("帧率"), "speedometer") {
                Picker(tr("帧率"), selection: $fps) {
                    ForEach(gif ? [8, 12, 15, 20, 24] : [24, 30, 60], id: \.self) { n in Text("\(n) fps").tag(n) }
                }
                .labelsHidden()
                .fixedSize()
            }
            SettingsDivider()
            SettingsRow(tr("最长边"), "rectangle.resize") {
                Picker(tr("最长边"), selection: $size) {
                    ForEach(gif ? [480, 640, 800, 960, 1280] : [1280, 1920, 2560, 3840], id: \.self) { n in
                        Text("\(n) px").tag(n)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}
