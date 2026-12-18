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
        // 旧版自动复制时也显示预览，首次升级沿用该行为。
        let legacy: ScreenshotAction = defaults.bool(forKey: "copyOnCapture") ? .copyAndPreview : .preview
        func load(_ key: String) -> ScreenshotAction? {
            guard let data = defaults.data(forKey: key),
                let value = try? JSONDecoder().decode(ScreenshotAction.self, from: data), value.valid
            else { return nil }
            return value
        }
        let previous: [String: ScreenshotAction] = [
            "preview": .preview, "clipboard": .clipboard,
            "copyAndPreview": .copyAndPreview, "annotate": .annotate,
        ]
        let saved =
            load("screenshotWorkflow") ?? previous[defaults.string(forKey: "screenshotAction") ?? ""] ?? legacy
        action = saved
        custom = ScreenshotAction.presets.contains(saved) ? load("customWorkflow") : saved
        folder = defaults.url(forKey: "screenshotFolder") ?? URL.picturesDirectory
        format = ScreenshotFormat(rawValue: defaults.string(forKey: "screenshotFormat") ?? "") ?? .png
        onLeft = defaults.bool(forKey: "previewOnLeft")
        let seconds = defaults.object(forKey: "previewSeconds") as? Int ?? 10
        duration = Self.durations.contains(seconds) ? seconds : 10
        alwaysShowTools = defaults.bool(forKey: "previewTools")
        dismissAfterAction = defaults.bool(forKey: "previewDismiss")
        instantShot = defaults.object(forKey: "instantShot") as? Bool ?? true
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
    let settings: ScreenshotSettings
    let keys: GlobalKeys

    init(settings: ScreenshotSettings, keys: GlobalKeys) {
        self.settings = settings
        self.keys = keys
        let view = NSHostingView(rootView: SettingsView(settings: settings, keys: keys).appLocale())
        super.init(
            contentRect: CGRect(origin: .zero, size: view.fittingSize),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        title = tr("modaShot 设置")
        appearance = NSAppearance(named: .aqua)
        isReleasedWhenClosed = false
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
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

struct SettingsView: View {
    @ObservedObject var settings: ScreenshotSettings
    let keys: GlobalKeys

    var body: some View {
        VStack(spacing: 0) {
            Picker(tr("设置"), selection: $settings.page) {
                ForEach(SettingsPage.allCases, id: \.self) { page in Text(tr(page.rawValue)).tag(page) }
            }.pickerStyle(.segmented).labelsHidden().controlSize(.large)
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 2)
                .onChange(of: settings.page) { keys.cancel() }
            switch settings.page {
            case .general: GeneralPreferences(settings: settings).id(settings.generalPageID)
            case .screenshot: ScreenshotSettingsView(settings: settings)
            case .output: OutputSettings(settings: settings)
            case .recording: RecordingPreferences()
            case .shortcuts: ShortcutPreferences(keys: keys, settings: settings)
            }
        }.frame(width: 570, height: 550).tint(Theme.accent).preferredColorScheme(.light)
    }
}

struct GeneralPreferences: View {
    @Bindable private var appLocale = AppLocale.shared
    @ObservedObject var settings: ScreenshotSettings
    private static let loginService: SMAppService? = {
        guard Bundle.main.bundleIdentifier == "com.modashot.capture",
            Bundle.main.bundleURL.lastPathComponent == "modaShot.app"
        else { return nil }
        return SMAppService.mainApp
    }()
    @ViewState private var loginStatus = Self.loginService?.status
    @ViewState private var loginError = ""
    @ViewState private var confirmingReset = false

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
        Form {
            Section {
                Picker(tr("语言"), selection: $appLocale.preference) {
                    Text(tr("跟随系统")).tag(AppLanguage.system)
                    Text(verbatim: "简体中文").tag(AppLanguage.chinese)
                    Text(verbatim: "English").tag(AppLanguage.english)
                }
                Toggle(tr("登录时启动 modaShot"), isOn: Binding(get: { loginStatus == .enabled }, set: updateLogin))
                    .disabled(loginStatus == nil || loginStatus == .requiresApproval)
                if loginStatus == nil {
                    Text(tr("请从应用程序文件夹打开 modaShot.app。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if loginStatus == .requiresApproval || !loginError.isEmpty {
                    LabeledContent(loginStatus == .requiresApproval ? tr("等待系统批准") : loginError) {
                        Button(tr("打开登录项…")) { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
            }
            UpdatePreferences()
            Section(tr("标注")) {
                Picker(tr("默认标注工具"), selection: $settings.firstTool) {
                    ForEach(DrawingTool.allCases, id: \.self) { tool in Text(tr(tool.rawValue)).tag(tool) }
                }
                Toggle(tr("记住每种工具的样式"), isOn: $settings.rememberStyles)
                Button(tr("重置所有标注样式…")) { confirmingReset = true }
                    .alert(tr("重置所有工具的标注样式？"), isPresented: $confirmingReset) {
                        Button(tr("取消"), role: .cancel) {}
                        Button(tr("重置"), role: .destructive) { settings.resetStyles() }
                    } message: {
                        Text(tr("现有标注会保留原来的样式。"))
                    }
            }
            Section(tr("文件")) {
                Picker(tr("默认图片格式"), selection: $settings.format) {
                    ForEach(ScreenshotFormat.allCases, id: \.self) { format in Text(format.rawValue).tag(format) }
                }
                HStack {
                    Text(tr("命名模板"))
                    TextField(CaptureName.template(CaptureName.standard, in: appLocale.language), text: Binding(
                        get: { CaptureName.template(settings.nameTemplate, in: appLocale.language) },
                        set: { settings.nameTemplate = CaptureName.template($0, in: .chinese) }
                    ))
                        .textFieldStyle(.roundedBorder).labelsHidden()
                    Menu {
                        ForEach(CaptureName.tokens, id: \.self) { token in
                            Button(CaptureName.template(token, in: appLocale.language)) { settings.nameTemplate += token }
                        }
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .menuStyle(.borderlessButton).fixedSize().help(tr("追加命名变量"))
                    Button {
                        settings.nameTemplate = CaptureName.standard
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }.buttonStyle(.plain).disabled(settings.nameTemplate == CaptureName.standard).help(tr("恢复默认命名模板"))
                }
                LabeledContent(tr("文件名预览")) {
                    Text(settings.fileName(tr("截屏")) + "." + (settings.format.type.preferredFilenameExtension ?? "png"))
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
        }.formStyle(.grouped).toggleStyle(.switch)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                loginStatus = Self.loginService?.status
            }
    }
}

struct ScreenshotSettingsView: View {
    @ObservedObject var settings: ScreenshotSettings
    @ViewState private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Form {
            Section(tr("默认操作")) {
                Picker(tr("选区松手后"), selection: $settings.instantShot) {
                    Text(tr("立即截图")).tag(true)
                    Text(tr("保留选区")).tag(false)
                }.pickerStyle(.segmented)
                Picker(tr("完成截图后"), selection: $settings.action) {
                    ForEach(settings.choices, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary).rotationEffect(.degrees(expanded ? 90 : 0))
                        Text(tr("自定义组合"))
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(expanded ? tr("已展开") : tr("已折叠"))
                if expanded {
                    Picker(
                        tr("打开方式"),
                        selection: Binding(
                            get: { settings.action.destination },
                            set: { destination in
                                var action = settings.action
                                action.destination = destination
                                if !action.valid { action.copies = true }
                                settings.action = action
                            })
                    ) {
                        Text(tr("浮窗")).tag(ScreenshotAction.Destination.preview)
                        Text(tr("标注")).tag(ScreenshotAction.Destination.editor)
                        Text(tr("留在当前应用")).tag(ScreenshotAction.Destination.stay)
                    }
                    Toggle(tr("复制原图到剪贴板"), isOn: $settings.action.copies).disabled(settings.action == .clipboard)
                    Toggle(tr("保存原图到文件夹"), isOn: $settings.action.saves).disabled(settings.action == .file)
                }
                if settings.action.saves {
                    LabeledContent(tr("保存位置")) {
                        Button {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            panel.directoryURL = settings.folder
                            panel.prompt = tr("选择")
                            if panel.runModal() == .OK, let url = panel.url { settings.folder = url }
                        } label: {
                            Label(settings.folder.lastPathComponent, systemImage: "folder").lineLimit(1)
                                .truncationMode(.middle)
                        }.help(settings.folder.path)
                    }
                }
                Toggle(tr("截图时冻结画面"), isOn: $settings.freezeScreen)
                if settings.freezeScreen {
                    Toggle(tr("在内存中保留冻结画面 30 秒以调整选区"), isOn: $settings.allowReframe)
                }
                Toggle(tr("截图后播放提示音"), isOn: $settings.captureSound)
                if settings.captureSound {
                    CaptureToneControls(settings: settings)
                }
                Toggle(tr("截图中包含鼠标指针"), isOn: $settings.includeCursor)
                Toggle(tr("截图时隐藏桌面图标"), isOn: $settings.hideDesktopIcons)
            }
            if settings.action.showsPreview {
                previewOptions
            }
            Section(tr("隐私截图")) {
                TextField(tr("额外遮挡的关键词，每行一个"), text: $settings.privateKeywords, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder).disableAutocorrection(true)
                Text(tr("在本机匹配整行文字。可填写内部域名、客户名或项目名。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(tr("窗口截图")) {
                Toggle(tr("保留窗口阴影"), isOn: $settings.windowShadow)
                Toggle(tr("透明背景"), isOn: $settings.windowClear)
            }
        }.formStyle(.grouped).toggleStyle(.switch)
    }

    private var previewOptions: some View {
        Section(tr("预览浮窗")) {
            HStack(spacing: 12) {
                positionPreview
                Text(tr("显示位置"))
                Spacer()
                Picker(tr("显示位置"), selection: $settings.onLeft) {
                    Text(tr("左下角")).tag(true)
                    Text(tr("右下角")).tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 164)
            }.padding(.vertical, 4)
            Picker(tr("浮窗大小"), selection: $settings.output.previewSize) {
                Text(tr("小")).tag(0)
                Text(tr("中")).tag(1)
                Text(tr("大")).tag(2)
            }.pickerStyle(.segmented)
            Toggle(tr("连续截图时堆叠浮窗"), isOn: $settings.output.stack)
            Picker(tr("自动关闭"), selection: $settings.duration) {
                ForEach(ScreenshotSettings.durations, id: \.self) { seconds in
                    Text(seconds == 0 ? tr("从不") : tr("%ld 秒后", seconds)).tag(seconds)
                }
            }
            Toggle(tr("始终显示操作按钮"), isOn: $settings.alwaysShowTools)
            Toggle(tr("手动复制或保存后关闭浮窗"), isOn: $settings.dismissAfterAction)
        }
    }

    private var positionPreview: some View {
        RoundedRectangle(cornerRadius: 6).fill(
            LinearGradient(
                colors: [Color(nsColor: NSColor(hex: 0xc9e8ff)), Color(nsColor: NSColor(hex: 0x9caef2))],
                startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .frame(width: 78, height: 48)
        .overlay(alignment: .bottom) {
            Image(systemName: "photo.fill").font(.system(size: 12)).foregroundStyle(Theme.accent)
                .frame(width: 23, height: 16).background(.white, in: RoundedRectangle(cornerRadius: 3))
                .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                .offset(x: settings.onLeft ? -22 : 22, y: -5)
                .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: settings.onLeft)
        }.accessibilityHidden(true)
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
        Form {
            Section {
                Picker(tr("录制结束后"), selection: $recordingPreview) {
                    Text(tr("预览浮窗")).tag(true)
                    Text(tr("打开编辑器")).tag(false)
                }.pickerStyle(.segmented)
            }
            Section(tr("视频")) {
                RecordingQuality(gif: false, fps: $videoFPS, size: $videoSize)
                Toggle(tr("录制麦克风"), isOn: $mic)
                Toggle(tr("录制系统声音"), isOn: $systemAudio)
            }
            Section("GIF") { RecordingQuality(gif: true, fps: $gifFPS, size: $gifSize) }
            RecordingStorageSettings()
            Section(tr("指针")) {
                Toggle(tr("显示鼠标指针"), isOn: Binding(get: { !hideCursor }, set: { hideCursor = !$0 }))
                Toggle(tr("突出显示点击"), isOn: $clicks).disabled(hideCursor)
            }
        }.formStyle(.grouped).toggleStyle(.switch)
    }
}

struct RecordingQuality: View {
    let gif: Bool
    @Binding var fps: Int
    @Binding var size: Int
    var body: some View {
        Picker(tr("帧率"), selection: $fps) {
            ForEach(gif ? [8, 12, 15, 20, 24] : [24, 30, 60], id: \.self) { n in Text("\(n) fps").tag(n) }
        }
        Picker(tr("最长边"), selection: $size) {
            ForEach(gif ? [480, 640, 800, 960, 1280] : [1280, 1920, 2560, 3840], id: \.self) { n in
                Text("\(n) px").tag(n)
            }
        }
    }
}
