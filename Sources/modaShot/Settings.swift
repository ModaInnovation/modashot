import AppKit
import AVFoundation
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaUpdate
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: String, CaseIterable, Hashable {
    case screenshot = "截图"
    case output = "输出"
    case recording = "录制"
    case shortcuts = "快捷键"
    case general = "通用"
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

    var navGroup: ModaSettingsNavGroup {
        switch self {
        case .screenshot, .output, .recording, .shortcuts: .primary
        case .general, .updates: .system
        }
    }

    static func navItems(updateAvailable: Bool) -> [ModaSettingsNavItem<SettingsPage>] {
        allCases.map { page in
            ModaSettingsNavItem(
                id: page,
                title: page.title,
                symbol: page.icon,
                group: page.navGroup,
                hasBadge: page == .updates && updateAvailable
            )
        }
    }
}

struct ScreenshotAction: Codable, Hashable {
    enum Destination: String, Codable { case preview, editor, stay }
    enum CodingKeys: String, CodingKey { case destination, copies, saves, copyFormat }
    var destination: Destination
    var copies = false {
        didSet { if !copies { copyFormat = .image } }
    }
    var saves = false
    var copyFormat: CopyFormat = .image

    init(destination: Destination, copies: Bool = false, saves: Bool = false, copyFormat: CopyFormat = .image) {
        self.destination = destination
        self.copies = copies
        self.saves = saves
        self.copyFormat = copies ? copyFormat : .image
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        destination = try container.decode(Destination.self, forKey: .destination)
        copies = try container.decodeIfPresent(Bool.self, forKey: .copies) ?? false
        saves = try container.decodeIfPresent(Bool.self, forKey: .saves) ?? false
        let format = try container.decodeIfPresent(CopyFormat.self, forKey: .copyFormat) ?? .image
        copyFormat = copies ? format : .image
    }

    var showsPreview: Bool { destination == .preview }
    // 长图完成后停在浮窗里供检查，原有的自动复制和保存照常执行。
    var landingInPreview: Self {
        destination == .stay ? Self(destination: .preview, copies: copies, saves: saves, copyFormat: copyFormat) : self
    }
    var valid: Bool { destination != .stay || copies || saves }

    static let preview = Self(destination: .preview)
    static let clipboard = Self(destination: .stay, copies: true)
    static let copyAndPreview = Self(destination: .preview, copies: true)
    static let copyPath = Self(destination: .stay, copies: true, copyFormat: .path)
    static let copyPathAndPreview = Self(destination: .preview, copies: true, copyFormat: .path)
    static let annotate = Self(destination: .editor)
    static let file = Self(destination: .stay, saves: true)
    static let presets: [Self] = [.preview, .clipboard, .copyAndPreview, .copyPath, .copyPathAndPreview, .annotate, .file]

    var title: String {
        switch self {
        case .preview: return tr("仅显示浮窗")
        case .clipboard: return tr("仅复制到剪贴板")
        case .copyAndPreview: return tr("复制并显示浮窗")
        case .copyPath: return tr("仅复制文件路径")
        case .copyPathAndPreview: return tr("复制路径并显示浮窗")
        case .annotate: return tr("直接打开标注")
        case .file: return tr("仅保存到文件夹")
        default:
            var steps: [String] = []
            if copies {
                switch copyFormat {
                case .image: steps.append(tr("复制"))
                case .file: steps.append(tr("复制为文件"))
                case .path: steps.append(tr("复制路径"))
                }
            }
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
    @Published var ocrCodeMode: Bool { didSet { defaults.set(ocrCodeMode, forKey: "ocrCodeMode") } }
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
    @Published var recordingPreview: Bool {
        didSet { defaults.set(recordingPreview, forKey: "recordingPreview") }
    }
    @Published var autoSaveRecordings: Bool {
        didSet { defaults.set(autoSaveRecordings, forKey: "autoSaveRecordings") }
    }
    @Published var recordMic: Bool { didSet { defaults.set(recordMic, forKey: "mic") } }
    @Published var recordSystemAudio: Bool { didSet { defaults.set(recordSystemAudio, forKey: "systemAudio") } }
    @Published var recordHideCursor: Bool { didSet { defaults.set(recordHideCursor, forKey: "hideCursor") } }
    @Published var recordClicks: Bool { didSet { defaults.set(recordClicks, forKey: "clicks") } }
    @Published var videoFPS: Int { didSet { defaults.set(videoFPS, forKey: "videoFPS") } }
    @Published var videoSize: Int { didSet { defaults.set(videoSize, forKey: "videoSize") } }
    @Published var gifFPS: Int { didSet { defaults.set(gifFPS, forKey: "gifFPS") } }
    @Published var gifSize: Int { didSet { defaults.set(gifSize, forKey: "gifSize") } }
    @Published var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding") }
    }
    @Published var windowShadow: Bool { didSet { defaults.set(windowShadow, forKey: "windowShadow") } }
    @Published var windowClear: Bool { didSet { defaults.set(windowClear, forKey: "windowClear") } }
    nonisolated static let defaultQuickTools: [DrawingTool] = [.arrow, .rect, .mosaic, .text, .pen]
    nonisolated static let customizableTools: [DrawingTool] = DrawingTool.allCases.filter { $0 != .select && $0 != .crop }
    nonisolated static let maxQuickTools = 6

    nonisolated static func normalizedQuickTools(_ tools: [DrawingTool]) -> [DrawingTool] {
        let allowed = Set(customizableTools)
        var seen = Set<DrawingTool>()
        var result: [DrawingTool] = []
        for tool in tools where allowed.contains(tool) && !seen.contains(tool) {
            seen.insert(tool)
            result.append(tool)
            if result.count == maxQuickTools { break }
        }
        return result.isEmpty ? defaultQuickTools : result
    }

    @Published var firstTool: DrawingTool { didSet { defaults.set(firstTool.key, forKey: "firstTool") } }
    @Published var quickTools: [DrawingTool] {
        didSet {
            let normalized = Self.normalizedQuickTools(quickTools)
            if quickTools != normalized {
                quickTools = normalized
                return
            }
            defaults.set(normalized.map(\.key), forKey: "quickAnnotationTools")
        }
    }
    @Published var editorHiddenTools: Set<String> {
        didSet {
            let allowed = Set(Self.customizableTools.map(\.key))
            let filtered = editorHiddenTools.intersection(allowed)
            if editorHiddenTools != filtered {
                editorHiddenTools = filtered
                return
            }
            defaults.set(Array(filtered).sorted(), forKey: "editorHiddenTools")
        }
    }
    var visibleEditorTools: [DrawingTool] {
        DrawingTool.allCases.filter { $0 == .select || $0 == .crop || !editorHiddenTools.contains($0.key) }
    }
    func toggleQuickTool(_ tool: DrawingTool) {
        guard Self.customizableTools.contains(tool) else { return }
        if let idx = quickTools.firstIndex(of: tool) {
            guard quickTools.count > 1 else { return }
            quickTools.remove(at: idx)
        } else if quickTools.count < Self.maxQuickTools {
            quickTools.append(tool)
        }
    }
    func moveQuickTool(_ tool: DrawingTool, offset: Int) {
        guard let idx = quickTools.firstIndex(of: tool) else { return }
        let target = idx + offset
        guard quickTools.indices.contains(target) else { return }
        var copy = quickTools
        copy.swapAt(idx, target)
        quickTools = copy
    }
    func resetQuickTools() {
        quickTools = Self.defaultQuickTools
    }
    func toggleEditorTool(_ tool: DrawingTool) {
        guard Self.customizableTools.contains(tool) else { return }
        if editorHiddenTools.contains(tool.key) {
            editorHiddenTools.remove(tool.key)
        } else {
            editorHiddenTools.insert(tool.key)
        }
    }
    func resetEditorTools() {
        editorHiddenTools = []
    }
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
        if defaults.object(forKey: "hasCompletedOnboarding") == nil {
            let isExistingUser = defaults.integer(forKey: Self.defaultsSchemaVersionKey) > 0
                || defaults.object(forKey: "screenshotWorkflow") != nil
                || defaults.object(forKey: GlobalKeys.storageKey) != nil
            if isExistingUser {
                defaults.set(true, forKey: "hasCompletedOnboarding")
            }
        }
        hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        windowShadow = defaults.object(forKey: "windowShadow") as? Bool ?? true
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
        folder = defaults.url(forKey: "screenshotFolder") ?? URL.desktopDirectory
        format = ScreenshotFormat(rawValue: defaults.string(forKey: "screenshotFormat") ?? "") ?? .png
        onLeft = defaults.bool(forKey: "previewOnLeft")
        let seconds = defaults.object(forKey: "previewSeconds") as? Int ?? 10
        duration = Self.durations.contains(seconds) ? seconds : 10
        alwaysShowTools = defaults.bool(forKey: "previewTools")
        dismissAfterAction = defaults.object(forKey: "previewDismiss") as? Bool ?? true
        instantShot = defaults.object(forKey: "instantShot") as? Bool ?? false
        freezeScreen = defaults.object(forKey: "freezeScreen") as? Bool ?? true
        privateKeywords = defaults.string(forKey: "privateKeywords") ?? ""
        ocrCodeMode = defaults.bool(forKey: "ocrCodeMode")
        allowReframe = defaults.object(forKey: "allowReframe") as? Bool ?? true
        captureSound = defaults.object(forKey: "captureSound") as? Bool ?? true
        let name = defaults.string(forKey: "captureSoundName") ?? "Pop"
        let sounds = CaptureTone.builtIn + CaptureTone.system + imported
        soundName = sounds.contains { $0.id == name } ? name : "Pop"
        let volume = defaults.object(forKey: "captureSoundVolume") as? Double ?? 1
        soundVolume = min(1, max(0, volume))
        includeCursor = defaults.bool(forKey: "shotCursor")
        recordingPreview = defaults.object(forKey: "recordingPreview") as? Bool ?? true
        autoSaveRecordings = defaults.bool(forKey: "autoSaveRecordings")
        recordMic = defaults.bool(forKey: "mic")
        recordSystemAudio = defaults.bool(forKey: "systemAudio")
        recordHideCursor = defaults.bool(forKey: "hideCursor")
        recordClicks = defaults.bool(forKey: "clicks")
        let storedVideoFPS = defaults.integer(forKey: "videoFPS")
        videoFPS = storedVideoFPS > 0 ? storedVideoFPS : 30
        let storedVideoSize = defaults.integer(forKey: "videoSize")
        videoSize = storedVideoSize > 0 ? storedVideoSize : 2560
        let storedGifFPS = defaults.integer(forKey: "gifFPS")
        gifFPS = storedGifFPS > 0 ? storedGifFPS : 12
        let storedGifSize = defaults.integer(forKey: "gifSize")
        gifSize = storedGifSize > 0 ? storedGifSize : 960
        let toolKey = defaults.string(forKey: "firstTool")
        firstTool = DrawingTool.allCases.first { $0.key == toolKey } ?? .arrow
        if let savedQuickKeys = defaults.stringArray(forKey: "quickAnnotationTools") {
            let decoded = savedQuickKeys.compactMap { key in DrawingTool.allCases.first { $0.key == key } }
            quickTools = Self.normalizedQuickTools(decoded)
        } else {
            quickTools = Self.defaultQuickTools
        }
        let allowedKeys = Set(Self.customizableTools.map(\.key))
        editorHiddenTools = Set((defaults.stringArray(forKey: "editorHiddenTools") ?? []).filter { allowedKeys.contains($0) })
    }
}

enum SettingsLayout {
    static let defaultSize = CGSize(width: 816, height: 620)
}

private enum SettingsAssets {
    @MainActor
    static var appIcon: NSImage {
        NSImage(named: "modaShot") ?? NSApplication.shared.applicationIconImage
    }
}

struct SettingsView: View {
    @ObservedObject var settings: ScreenshotSettings
    let keys: GlobalKeys
    let loginItem: LoginItemController
    let diagnostics: DiagnosticCenter
    let diagnosticSections: () -> [DiagnosticSection]
    @ObservedObject private var updates = UpdateCenter.shared
    @Bindable private var appLocale = ModaLocale.shared

    var body: some View {
        let _ = appLocale.language
        ModaSettingsContainer(
            productSuffix: "Shot",
            appIcon: SettingsAssets.appIcon,
            items: SettingsPage.navItems(updateAvailable: updates.availableVersion != nil),
            selection: $settings.page,
            pageTitle: settings.page.title,
            onSelect: { page in
                keys.cancel()
                if page == .general && settings.page == .general { settings.generalPageID = UUID() }
            }
        ) {
            switch settings.page {
            case .general:
                GeneralPreferences(
                    loginItem: loginItem,
                    diagnostics: diagnostics,
                    diagnosticSections: diagnosticSections
                ).id(settings.generalPageID)
            case .screenshot: ScreenshotSettingsView(settings: settings)
            case .output: OutputSettings(settings: settings)
            case .recording: RecordingPreferences(settings: settings)
            case .shortcuts: ShortcutPreferences(keys: keys, settings: settings)
            case .updates: UpdateSettings()
            }
        }
        .onChange(of: settings.page) { keys.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            keys.cancel()
        }
    }
}

struct UpdateSettings: View {
    var body: some View {
        ModaUpdateView(
            productSuffix: "Shot",
            appIcon: SettingsAssets.appIcon,
            repositoryURL: ProductLinks.repository,
            releasesURL: ProductLinks.releases
        )
        .onAppear {
            if UpdateCenter.shared.updateBlocker == nil {
                Studio.shared.configureUpdateCenter()
            }
        }
    }
}

struct GeneralPreferences: View {
    @ObservedObject var loginItem: LoginItemController
    let diagnostics: DiagnosticCenter
    let diagnosticSections: () -> [DiagnosticSection]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ModaSettingsSection(tr("应用"), subtitle: tr("外观、语言和登录启动行为。")) {
                ModaAppearanceRow(preference: .shared, locale: .shared, symbol: "circle.lefthalf.filled")
                ModaSettingsDivider()
                ModaLanguageRow(symbol: "globe")
                ModaSettingsDivider()
                ModaLoginItemRow(controller: loginItem, symbol: "power")
            }
            ModaDiagnosticsSection(
                config: ModaShotDiagnostics.feedbackConfig,
                center: diagnostics,
                locale: .shared,
                extraSectionsProvider: diagnosticSections
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }
}

struct ScreenshotSettingsView: View {
    @ObservedObject var settings: ScreenshotSettings
    @ViewState private var expanded = false
    @ViewState private var confirmingReset = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(ModaTheme.accent)
                    .accessibilityHidden(true)
                Text(settings.flowSummary)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(ModaTheme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(ModaTheme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(ModaTheme.accent.opacity(0.18), lineWidth: 0.7)
            )
            .accessibilityElement(children: .combine)
            ModaSettingsSection(tr("截图流程"), subtitle: tr("决定松手后的行为和截图完成后的交付方式。")) {
                ModaSettingRow(tr("选区松手后"), "hand.tap") {
                    ModaSegmentedPicker(tr("选区松手后"), selection: $settings.instantShot, options: [true, false]) { $0 ? tr("立即截图") : tr("保留选区") }
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("完成截图后"), "arrow.right.to.line") {
                    ModaMenuPicker(tr("完成截图后"), selection: $settings.action, options: settings.choices) { $0.title }
                }
                if settings.action.copies {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("复制格式"), "doc.on.clipboard") {
                        ModaSegmentedPicker(tr("复制格式"), selection: $settings.action.copyFormat, options: CopyFormat.allCases) { $0.title }
                    }
                }
                ModaSettingsDivider()
                Button {
                    if reduceMotion { expanded.toggle() }
                    else { withAnimation(.easeOut(duration: 0.14)) { expanded.toggle() } }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ModaTheme.quiet)
                            .frame(width: 23)
                            .accessibilityHidden(true)
                        Text(tr("自定义组合")).font(.system(size: 13.5, weight: .medium))
                        Spacer()
                    }
                    .frame(minHeight: ModaSettingsLayout.rowMinHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? tr("已展开") : tr("已折叠"))
                if expanded {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("打开方式"), "rectangle.on.rectangle") {
                        ModaMenuPicker(tr("打开方式"), selection: Binding(
                            get: { settings.action.destination },
                            set: { destination in
                                var action = settings.action
                                action.destination = destination
                                if !action.valid { action.copies = true }
                                settings.action = action
                            }), options: [.preview, .editor, .stay]) { (destination: ScreenshotAction.Destination) in
                            switch destination {
                            case .preview: tr("浮窗")
                            case .editor: tr("标注")
                            case .stay: tr("留在当前应用")
                            }
                        }
                    }
                    ModaSettingsDivider()
                    ModaSettingRow(tr("复制原图到剪贴板"), "square.on.square") {
                        Toggle(tr("复制原图到剪贴板"), isOn: $settings.action.copies)
                            .labelsHidden()
                            .disabled(settings.action.destination == .stay && settings.action.copies && !settings.action.saves)
                    }
                    ModaSettingsDivider()
                    ModaSettingRow(tr("保存原图到文件夹"), "folder") {
                        Toggle(tr("保存原图到文件夹"), isOn: $settings.action.saves)
                            .labelsHidden()
                            .disabled(settings.action == .file)
                    }
                }
            }
            ModaSettingsSection(tr("画面"), subtitle: tr("决定截图中包含哪些屏幕内容。")) {
                ModaSettingRow(tr("截图时冻结画面"), "pause.rectangle") {
                    Toggle(tr("截图时冻结画面"), isOn: $settings.freezeScreen).labelsHidden()
                }
                if settings.freezeScreen {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("截图后 30 秒内可调整范围"), "crop") {
                        Toggle(tr("截图后 30 秒内可调整范围"), isOn: $settings.allowReframe).labelsHidden()
                    }
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("截图中包含鼠标指针"), "cursorarrow") {
                    Toggle(tr("截图中包含鼠标指针"), isOn: $settings.includeCursor).labelsHidden()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("截图时隐藏桌面图标"), "rectangle.on.rectangle") {
                    Toggle(tr("截图时隐藏桌面图标"), isOn: $settings.hideDesktopIcons).labelsHidden()
                }
            }
            ModaSettingsSection(tr("声音")) {
                ModaSettingRow(tr("截图后播放提示音"), "speaker.wave.2") {
                    Toggle(tr("截图后播放提示音"), isOn: $settings.captureSound).labelsHidden()
                }
                if settings.captureSound {
                    ModaSettingsDivider()
                    CaptureToneControls(settings: settings).padding(.leading, 35).padding(.vertical, 8)
                }
            }
            ModaSettingsSection(tr("隐私截图"), subtitle: tr("在本机匹配整行文字，分享前请核对遮挡结果。")) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(tr("额外遮挡的关键词，每行一个"), text: $settings.privateKeywords, axis: .vertical)
                        .lineLimit(2...5)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                    Text(tr("可填写内部域名、客户名或项目名。"))
                        .font(.system(size: 12))
                        .foregroundStyle(ModaTheme.quiet)
                }
                .padding(.vertical, 12)
            }
            ModaSettingsSection(tr("窗口截图")) {
                ModaSettingRow(tr("保留窗口阴影"), "rectangle.dashed") {
                    Toggle(tr("保留窗口阴影"), isOn: $settings.windowShadow).labelsHidden()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("透明背景"), "rectangle.on.rectangle") {
                    Toggle(tr("透明背景"), isOn: $settings.windowClear).labelsHidden()
                }
            }
            ModaSettingsSection(tr("标注"), subtitle: tr("配置打开编辑器时默认使用的工具和样式。")) {
                ModaSettingRow(tr("默认标注工具"), "pencil.tip") {
                    ModaMenuPicker(tr("默认标注工具"), selection: $settings.firstTool, options: DrawingTool.allCases) { tr($0.rawValue) }
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("记住每种工具的样式"), "paintbrush") {
                    Toggle(tr("记住每种工具的样式"), isOn: $settings.rememberStyles).labelsHidden()
                }
                ModaSettingsDivider()
                QuickToolsCustomizer(settings: settings)
                ModaSettingsDivider()
                EditorToolsCustomizer(settings: settings)
                ModaSettingsDivider()
                ModaSettingRow(tr("重置所有标注样式"), "arrow.counterclockwise") {
                    Button(tr("重置")) { confirmingReset = true }
                        .buttonStyle(ActionStyle(destructive: true))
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

private struct ToolGlyphBadge: View {
    let tool: DrawingTool
    var size: CGFloat = 13.5

    var body: some View {
        if let glyph = CaptureBar.directToolGlyph(for: tool) {
            ActionGlyphView(glyph: glyph, size: size, strokeWidthRatio: 1.9 / 24.0)
        } else if let symbol = tool.symbol {
            Image(systemName: symbol).font(.system(size: size - 1.5, weight: .medium))
        } else {
            ActionGlyphView(glyph: .mosaic, size: size, strokeWidthRatio: 1.9 / 24.0)
        }
    }
}

private struct ToolChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

private struct QuickToolsCustomizer: View {
    @ObservedObject var settings: ScreenshotSettings

    private var isCustomized: Bool {
        settings.quickTools != ScreenshotSettings.defaultQuickTools
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("选区快捷工具"))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(ModaTheme.ink)
                    Text(tr("勾选并排序在截图快捷栏直接显示的工具（最多 6 个，窄屏显示前 3 个）。"))
                        .font(.system(size: 12))
                        .foregroundStyle(ModaTheme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isCustomized {
                    Button(tr("恢复默认"), action: settings.resetQuickTools)
                        .buttonStyle(ActionStyle(size: .small))
                }
            }

            ToolChipFlowLayout(spacing: 6) {
                ForEach(Array(settings.quickTools.enumerated()), id: \.element) { index, tool in
                    HStack(spacing: 4) {
                        ToolGlyphBadge(tool: tool, size: 13)
                            .foregroundStyle(ModaTheme.accentText)
                        Text(tr(tool.rawValue))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ModaTheme.ink)
                            .lineLimit(1)
                        HStack(spacing: 1) {
                            Button {
                                settings.moveQuickTool(tool, offset: -1)
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 9, weight: .semibold))
                                    .frame(width: 16, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(index == 0)
                            .opacity(index == 0 ? 0.3 : 0.75)
                            .help(tr("左移"))
                            .accessibilityLabel(tr("左移"))

                            Button {
                                settings.moveQuickTool(tool, offset: 1)
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .frame(width: 16, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(index == settings.quickTools.count - 1)
                            .opacity(index == settings.quickTools.count - 1 ? 0.3 : 0.75)
                            .help(tr("右移"))
                            .accessibilityLabel(tr("右移"))

                            if settings.quickTools.count > 1 {
                                Button {
                                    settings.toggleQuickTool(tool)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .frame(width: 16, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .opacity(0.65)
                                .help(tr("移除"))
                                .accessibilityLabel(tr("移除"))
                            }
                        }
                        .foregroundStyle(ModaTheme.ink)
                    }
                    .padding(.leading, 8)
                    .padding(.trailing, 4)
                    .frame(height: 26)
                    .background(ModaTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(ModaTheme.accent.opacity(0.42), lineWidth: 0.8)
                    )
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], spacing: 6) {
                ForEach(ScreenshotSettings.customizableTools, id: \.self) { tool in
                    let selected = settings.quickTools.contains(tool)
                    let lockedAtMax = !selected && settings.quickTools.count >= ScreenshotSettings.maxQuickTools
                    Button {
                        settings.toggleQuickTool(tool)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(selected ? ModaTheme.accent : ModaTheme.quiet)
                            ToolGlyphBadge(tool: tool, size: 13)
                                .foregroundStyle(selected ? ModaTheme.accentText : ModaTheme.ink)
                            Text(tr(tool.rawValue))
                                .font(.system(size: 12, weight: selected ? .medium : .regular))
                                .foregroundStyle(ModaTheme.ink)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(
                            selected ? ModaTheme.accent.opacity(0.12) : ModaTheme.card,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selected ? ModaTheme.accent.opacity(0.45) : ModaTheme.line, lineWidth: 0.8)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(lockedAtMax || (selected && settings.quickTools.count == 1))
                    .opacity(lockedAtMax ? 0.42 : 1)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 12)
    }
}

private struct EditorToolsCustomizer: View {
    @ObservedObject var settings: ScreenshotSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("编辑器工具栏"))
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(ModaTheme.ink)
                    Text(tr("取消勾选不常用的标注工具可精简编辑器顶部工具栏。"))
                        .font(.system(size: 12))
                        .foregroundStyle(ModaTheme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !settings.editorHiddenTools.isEmpty {
                    Button(tr("恢复默认"), action: settings.resetEditorTools)
                        .buttonStyle(ActionStyle(size: .small))
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], spacing: 6) {
                ForEach(ScreenshotSettings.customizableTools, id: \.self) { tool in
                    let visible = !settings.editorHiddenTools.contains(tool.key)
                    Button {
                        settings.toggleEditorTool(tool)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: visible ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(visible ? ModaTheme.accent : ModaTheme.quiet)
                            ToolGlyphBadge(tool: tool, size: 13)
                                .foregroundStyle(visible ? ModaTheme.accentText : ModaTheme.ink)
                            Text(tr(tool.rawValue))
                                .font(.system(size: 12, weight: visible ? .medium : .regular))
                                .foregroundStyle(ModaTheme.ink)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(
                            visible ? ModaTheme.accent.opacity(0.12) : ModaTheme.card,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(visible ? ModaTheme.accent.opacity(0.45) : ModaTheme.line, lineWidth: 0.8)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(visible ? .isSelected : [])
                }
            }
        }
        .padding(.vertical, 12)
    }
}

struct RecordingPreferences: View {
    @ObservedObject var settings: ScreenshotSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ModaSettingsSection(tr("录制结束后")) {
                ModaSettingRow(tr("完成后打开"), "arrow.right.to.line") {
                    ModaSegmentedPicker(tr("完成后打开"), selection: $settings.recordingPreview, options: [true, false]) { $0 ? tr("预览浮窗") : tr("打开编辑器") }
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("录完自动保存到默认文件夹"), "square.and.arrow.down") {
                    Toggle(tr("录完自动保存到默认文件夹"), isOn: $settings.autoSaveRecordings).labelsHidden()
                }
            }
            ModaSettingsSection(tr("视频")) {
                RecordingQuality(gif: false, fps: $settings.videoFPS, size: $settings.videoSize)
                ModaSettingsDivider()
                ModaSettingRow(tr("录制麦克风"), "mic") {
                    Toggle(tr("录制麦克风"), isOn: $settings.recordMic).labelsHidden()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("录制系统声音"), "speaker.wave.2") {
                    Toggle(tr("录制系统声音"), isOn: $settings.recordSystemAudio).labelsHidden()
                }
            }
            ModaSettingsSection(tr("GIF")) {
                RecordingQuality(gif: true, fps: $settings.gifFPS, size: $settings.gifSize)
            }
            ModaSettingsSection(tr("指针")) {
                ModaSettingRow(tr("显示鼠标指针"), "cursorarrow") {
                    Toggle(tr("显示鼠标指针"), isOn: Binding(get: { !settings.recordHideCursor }, set: { settings.recordHideCursor = !$0 }))
                        .labelsHidden()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("突出显示点击"), "cursorarrow.click") {
                    Toggle(tr("突出显示点击"), isOn: $settings.recordClicks).labelsHidden().disabled(settings.recordHideCursor)
                }
            }
        }
    }
}

struct RecordingQuality: View {
    let gif: Bool
    @Binding var fps: Int
    @Binding var size: Int
    // 设置行放进菜单会拆成空白项和重复标题，菜单内只提供选择器本身。
    var inMenu = false
    var body: some View {
        if inMenu {
            fpsPicker
            sizePicker
        } else {
            ModaSettingRow(tr("帧率"), "speedometer") { fpsPicker.labelsHidden().fixedSize() }
            ModaSettingsDivider()
            ModaSettingRow(tr("最长边"), "aspectratio") { sizePicker.labelsHidden().fixedSize() }
        }
    }
    private var fpsPicker: some View {
        ModaMenuPicker(tr("帧率"), selection: $fps, options: gif ? [8, 12, 15, 20, 24] : [24, 30, 60]) { "\($0) fps" }
    }
    private var sizePicker: some View {
        ModaMenuPicker(tr("最长边"), selection: $size, options: gif ? [480, 640, 800, 960, 1280] : [1280, 1920, 2560, 3840]) { "\($0) px" }
    }
}
