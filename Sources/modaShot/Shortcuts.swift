import AppKit
import Carbon.HIToolbox
import Combine
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaHotKey
import SwiftUI

enum Shortcut: String, CaseIterable, Codable, HotKeyAction {
    case screenshot, window, display, scroll, gif, movie, pause, stop, repeatArea, quickCopy, quickEdit, quickSave
    case editLast, copyLast, reframeLast, privateShot, captureText, pinArea, multiArea

    var title: String {
        switch self {
        case .screenshot: tr("区域截图")
        case .window: tr("窗口截图")
        case .display: tr("全屏截图")
        case .scroll: tr("滚动截图")
        case .gif: tr("录 GIF")
        case .movie: tr("录视频")
        case .pause: tr("暂停或继续")
        case .stop: tr("停止录制")
        case .repeatArea: tr("重复上次选区")
        case .multiArea: tr("连续框选")
        case .privateShot: tr("隐私截图")
        case .captureText: tr("框选复制文字")
        case .pinArea: tr("框选并置顶")
        case .editLast: tr("编辑上一张截图")
        case .copyLast: tr("复制上一张截图")
        case .reframeLast: tr("调整上一张截图范围")
        case .quickCopy: tr("捕捉方案 1")
        case .quickEdit: tr("捕捉方案 2")
        case .quickSave: tr("捕捉方案 3")
        }
    }

    var duringRecording: Bool { self == .pause || self == .stop }

    var defaultCombo: KeyCombo? { standard }

    var standard: KeyCombo? {
        let key: (Int, String)
        switch self {
        case .screenshot: key = (kVK_ANSI_A, "A")
        case .window: key = (kVK_ANSI_W, "W")
        case .display: key = (kVK_ANSI_F, "F")
        case .scroll: key = (kVK_ANSI_L, "L")
        case .captureText: key = (kVK_ANSI_O, "O")
        case .pinArea: key = (kVK_ANSI_P, "P")
        case .gif: key = (kVK_ANSI_G, "G")
        case .movie: key = (kVK_ANSI_V, "V")
        case .stop: key = (kVK_ANSI_S, "S")
        // KeyCombo.name 会持久化并参与稳定诊断。KeyCombo.display(in:) 负责展示层的空格键本地化，
        // 因此这里必须使用跨语言稳定的值。
        case .pause: key = (kVK_Space, "空格")
        case .repeatArea, .quickCopy, .quickEdit, .quickSave, .editLast, .copyLast, .reframeLast,
            .privateShot, .multiArea: return nil
        }
        return KeyCombo(code: UInt32(key.0), modifiers: UInt32(controlKey | shiftKey), name: key.1)
    }
}

private extension KeyCombo {
    // AppKit 用按键字符绘制快捷键，功能键和导航键不能直接用显示名称。
    static let menuSpecialKeys: [Int: NSEvent.SpecialKey] = [
        kVK_Return: .carriageReturn, kVK_ANSI_KeypadEnter: .enter, kVK_Tab: .tab,
        kVK_Delete: .backspace, kVK_ForwardDelete: .deleteForward,
        kVK_LeftArrow: .leftArrow, kVK_RightArrow: .rightArrow, kVK_UpArrow: .upArrow, kVK_DownArrow: .downArrow,
        kVK_Home: .home, kVK_End: .end, kVK_PageUp: .pageUp, kVK_PageDown: .pageDown,
        kVK_F1: .f1, kVK_F2: .f2, kVK_F3: .f3, kVK_F4: .f4, kVK_F5: .f5,
        kVK_F6: .f6, kVK_F7: .f7, kVK_F8: .f8, kVK_F9: .f9, kVK_F10: .f10,
        kVK_F11: .f11, kVK_F12: .f12, kVK_F13: .f13, kVK_F14: .f14, kVK_F15: .f15,
        kVK_F16: .f16, kVK_F17: .f17, kVK_F18: .f18, kVK_F19: .f19, kVK_F20: .f20,
    ]

    var menuKeyEquivalent: String? {
        if Int(code) == kVK_Space { return " " }
        if let special = Self.menuSpecialKeys[Int(code)] { return String(special.unicodeScalar) }
        let character = name.lowercased()
        return character.count == 1 ? character : nil
    }
}

@MainActor
final class GlobalKeys: ObservableObject {
    struct TemporaryHotKey {
        let code: UInt32
        let modifiers: UInt32
        let handler: @MainActor () -> Void
    }

    private struct TemporaryRegistration {
        let code: UInt32
        let modifiers: UInt32
        let ref: EventHotKeyRef
        let handler: @MainActor () -> Void
    }

    static let storageKey = "globalShortcuts"
    static let signature: OSType = 0x4d53_4854
    private static let temporarySignature: OSType = 0x4d53_5450
    static let validationPolicy = HotKeyValidationPolicy(
        additionalBlockedCombos: [
            KeyCombo(code: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | shiftKey), name: "C"),
        ]
    )

    static var standard: [Shortcut: KeyCombo] {
        var map: [Shortcut: KeyCombo] = [:]
        for shortcut in Shortcut.allCases { map[shortcut] = shortcut.standard }
        return map
    }

    let center: HotKeyCenter<Shortcut>
    private var centerChanges: AnyCancellable?
    private var recording = false
    private var temporaryHandler: EventHandlerRef?
    private var temporaryRegistrations: [UInt32: TemporaryRegistration] = [:]
    private var nextTemporaryID: UInt32 = 0x8000_0001

    var bindings: [Shortcut: KeyCombo] { center.bindings }
    var failed: Set<Shortcut> { center.failed }
    var editing: Shortcut? {
        get { center.editing }
        set {
            if let newValue {
                center.beginRecording(newValue)
            } else {
                center.cancelRecording()
            }
        }
    }
    var message: String {
        get { center.message }
        set { center.message = newValue }
    }

    var activeTemporaryKeyCodes: Set<UInt32> { Set(temporaryRegistrations.values.map(\.code)) }
    var temporaryRegistrationCount: Int { temporaryRegistrations.count }

    // 兼容旧配置缺失 .scroll 或含已移除键名，以及字典对象格式 JSON。
    static func decodeBindings(from data: Data) -> [Shortcut: KeyCombo]? {
        let decoder = JSONDecoder()
        if let decoded = try? decoder.decode([Shortcut: KeyCombo].self, from: data) {
            return decoded
        }
        if let object = try? decoder.decode([String: KeyCombo].self, from: data) {
            var map: [Shortcut: KeyCombo] = [:]
            for (raw, combo) in object {
                if let key = Shortcut(rawValue: raw) { map[key] = combo }
            }
            return map
        }
        if let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any], rawArray.count.isMultiple(of: 2) {
            var map: [Shortcut: KeyCombo] = [:]
            for index in stride(from: 0, to: rawArray.count, by: 2) {
                guard let raw = rawArray[index] as? String,
                    let key = Shortcut(rawValue: raw),
                    JSONSerialization.isValidJSONObject(rawArray[index + 1]),
                    let entry = try? JSONSerialization.data(withJSONObject: rawArray[index + 1]),
                    let combo = try? decoder.decode(KeyCombo.self, from: entry)
                else { continue }
                map[key] = combo
            }
            return map
        }
        return nil
    }

    init(
        defaults: UserDefaults,
        backend: (any HotKeyRegistrationBackend)? = nil,
        diagnostics: DiagnosticCenter = ModaShotDiagnostics.center
    ) {
        ScreenshotSettings.migrateDefaultsIfNeeded(defaults)
        center = HotKeyCenter<Shortcut>(
            defaults: defaults,
            storageKey: Self.storageKey,
            signature: Self.signature,
            validationPolicy: Self.validationPolicy,
            locale: .shared,
            backend: backend,
            migrateLoaded: { loaded, defaults in
                guard let data = defaults.data(forKey: Self.storageKey),
                    (try? JSONDecoder().decode([Shortcut: KeyCombo].self, from: data)) == nil,
                    let legacy = Self.decodeBindings(from: data)
                else { return }
                loaded = legacy
            }
        )
        center.setActiveFilter { [weak self] shortcut in
            (self?.recording ?? false) || !shortcut.duringRecording
        }
        center.perform = { action in
            Studio.shared.handle(action)
        }
        center.onFailure = { action, combo, reason in
            ModaShotDiagnostics.recordHotKeyFailure(
                center: diagnostics,
                action: action,
                combo: combo,
                reason: reason
            )
        }
        centerChanges = center.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func start() {
        center.start()
    }

    func setRecording(_ active: Bool) {
        recording = active
        center.refreshRegistrations()
    }

    func stop() {
        for reg in temporaryRegistrations.values { UnregisterEventHotKey(reg.ref) }
        temporaryRegistrations.removeAll()
        if let temporaryHandler {
            RemoveEventHandler(temporaryHandler)
            self.temporaryHandler = nil
        }
        center.stop()
    }

    func cancel() {
        center.cancelRecording()
    }

    func record(_ event: NSEvent) {
        _ = center.handleRecordedEvent(event)
    }

    func assign(_ combo: KeyCombo?, to key: Shortcut) {
        _ = center.assign(combo, to: key)
    }

    func reset() {
        _ = center.reset(transactional: true)
    }

    func hint(_ key: Shortcut) -> String {
        center.hint(for: key)
    }

    func applyMenuShortcut(_ key: Shortcut, to item: NSMenuItem) {
        guard let combo = bindings[key] else { return }
        guard !failed.contains(key), let equivalent = combo.menuKeyEquivalent else {
            item.subtitle = hint(key)
            return
        }
        item.keyEquivalent = equivalent
        item.keyEquivalentModifierMask = combo.modifierFlags
    }

    @discardableResult
    func receive(_ id: UInt32) -> Bool {
        if let temp = temporaryRegistrations[id] {
            temp.handler()
            return true
        }
        center.receive(id)
        return center.bindings.values.contains { $0.id == id }
    }

    @discardableResult
    private func installTemporaryHandlerIfNeeded() -> Bool {
        guard temporaryHandler == nil else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let result = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                var identity = EventHotKeyID()
                guard let event, let userData,
                    GetEventParameter(
                        event, EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identity)
                        == noErr,
                    identity.signature == GlobalKeys.temporarySignature
                else { return OSStatus(eventNotHandledErr) }
                let id = identity.id
                let keys = Unmanaged<GlobalKeys>.fromOpaque(userData).takeUnretainedValue()
                let handled = MainActor.assumeIsolated { keys.receive(id) }
                return handled ? noErr : OSStatus(eventNotHandledErr)
            }, 1, &spec, pointer, &temporaryHandler)
        return result == noErr
    }

    func registerTemporary(_ items: [TemporaryHotKey]) -> [UInt32] {
        guard installTemporaryHandlerIfNeeded() else { return [] }
        var registered: [UInt32] = []
        for item in items where item.code != UInt32(kVK_Space) {
            let id = nextTemporaryID
            nextTemporaryID = nextTemporaryID == UInt32.max ? 0x8000_0001 : nextTemporaryID + 1
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                item.code, item.modifiers, EventHotKeyID(signature: Self.temporarySignature, id: id),
                GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
            if status == noErr, let ref {
                temporaryRegistrations[id] = TemporaryRegistration(
                    code: item.code, modifiers: item.modifiers, ref: ref, handler: item.handler)
                registered.append(id)
            }
        }
        if registered.isEmpty && temporaryRegistrations.isEmpty, let temporaryHandler {
            RemoveEventHandler(temporaryHandler)
            self.temporaryHandler = nil
        }
        return registered
    }

    func unregisterTemporary(_ ids: [UInt32]) {
        for id in ids {
            if let reg = temporaryRegistrations.removeValue(forKey: id) {
                UnregisterEventHotKey(reg.ref)
            }
        }
        if temporaryRegistrations.isEmpty, let temporaryHandler {
            RemoveEventHandler(temporaryHandler)
            self.temporaryHandler = nil
        }
    }
}

struct ShortcutPreferences: View {
    @ObservedObject var keys: GlobalKeys
    @ObservedObject var settings: ScreenshotSettings
    @ViewState private var confirmingReset = false

    var body: some View {
        VStack(spacing: 16) {
            ScrollViewReader { scroll in
                shortcutList.onChange(of: settings.revealPlans, initial: true) {
                    guard settings.revealPlans else { return }
                    scroll.scrollTo(Shortcut.quickSave, anchor: .bottom)
                    settings.revealPlans = false
                }
            }
            footer
        }
    }

    private var shortcutList: some View {
        VStack(alignment: .leading, spacing: 16) {
            ModaSettingsSection(tr("截图")) {
                row(.screenshot, "rectangle.dashed")
                ModaSettingsDivider()
                row(.window, "macwindow")
                ModaSettingsDivider()
                row(.display, "display")
                ModaSettingsDivider()
                row(.scroll, ScrollAxis.down.symbol)
                ModaSettingsDivider()
                row(.repeatArea, "repeat")
                ModaSettingsDivider()
                row(.multiArea, "rectangle.stack.badge.plus")
                ModaSettingsDivider()
                row(.privateShot, "lock.shield")
                ModaSettingsDivider()
                row(.captureText, "text.viewfinder")
                ModaSettingsDivider()
                row(.pinArea, "pin")
            }
            ModaSettingsSection(tr("录制")) {
                row(.gif, Mode.gif.symbol)
                ModaSettingsDivider()
                row(.movie, Mode.video.symbol)
                ModaSettingsDivider()
                row(.pause, "pause.circle")
                ModaSettingsDivider()
                row(.stop, "stop.circle")
            }
            ModaSettingsSection(tr("上一张截图")) {
                row(.editLast, "pencil")
                ModaSettingsDivider()
                row(.copyLast, "square.on.square")
                ModaSettingsDivider()
                row(.reframeLast, "crop")
            }
            ModaSettingsSection(tr("捕捉方案"), subtitle: tr("为常用截图流程设置快捷键和默认行为。")) {
                ForEach(Shortcut.plans, id: \.self) { key in
                    DisclosureGroup {
                        CapturePlanSettings(settings: settings, key: key, plan: Binding(
                            get: { settings.plans[key.rawValue] ?? CapturePlan() },
                            set: { settings.plans[key.rawValue] = $0 }))
                    } label: {
                        planRow(key, settings.plan(key)?.symbol ?? "rectangle.dashed")
                    }
                    .disclosureGroupStyle(PlanDisclosureStyle(title: settings.plan(key)?.title(for: key) ?? key.title))
                    .id(key)
                    if key != Shortcut.plans.last { ModaSettingsDivider() }
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !keys.message.isEmpty {
                Label(keys.message, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(ModaTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if keys.editing != nil {
                Button(tr("取消"), action: keys.cancel)
                    .buttonStyle(ActionStyle())
            }
            Spacer(minLength: 8)
            Button(tr("恢复默认快捷键")) {
                keys.cancel()
                confirmingReset = true
            }
            .buttonStyle(ActionStyle())
            .alert(tr("恢复默认快捷键？"), isPresented: $confirmingReset) {
                Button(tr("取消"), role: .cancel) {}
                Button(tr("恢复默认"), role: .destructive) { keys.reset() }
            } message: {
                Text(tr("你设置的全部快捷键会被替换。"))
            }
        }
        .padding(.top, 2)
    }

    private func row(_ key: Shortcut, _ symbol: String) -> some View {
        ModaHotKeyRow(action: key, symbol: symbol, center: keys.center, allowClear: true, showsInlineError: false)
    }

    private func planRow(_ key: Shortcut, _ symbol: String) -> some View {
        let plan = settings.plan(key)
        let planSummary = settings.planSummary(key)
        return HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ModaTheme.quiet)
                .frame(width: 23)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(key.title)
                        .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                    if let plan, plan.title(for: key) != key.title {
                        Text(plan.title(for: key))
                            .font(.system(size: 12.5))
                            .foregroundStyle(ModaTheme.quiet)
                            .lineLimit(1)
                    }
                }
                if let planSummary {
                    HStack(spacing: 6) {
                        planTag(planSummary.scope, accent: true)
                        planTag(planSummary.workflow, accent: false)
                    }
                }
            }
            Spacer(minLength: 8)
            ShortcutRecorder(action: key, center: keys.center, allowClear: true, showsInlineError: false)
        }
        .padding(.vertical, 8)
        .frame(minHeight: ModaSettingsLayout.rowMinHeight)
    }

    private func planTag(_ text: String, accent: Bool) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(accent ? ModaTheme.accent : ModaTheme.ink.opacity(0.75))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                accent ? ModaTheme.selectedFill : ModaTheme.well,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(accent ? ModaTheme.selectedBorder : ModaTheme.line, lineWidth: 0.6))
    }
}

// 系统样式会让标题行右侧内缩，与上方快捷键行的右边缘对不齐。
private struct PlanDisclosureStyle: DisclosureGroupStyle {
    let title: String
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { configuration.isExpanded.toggle() } label: {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(ModaTheme.quiet)
                        .frame(width: 14, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(configuration.isExpanded ? tr("已展开") : tr("已折叠"))
                configuration.label
            }
            if configuration.isExpanded { configuration.content }
        }
    }
}

struct ShortcutGuideItem: Identifiable, Equatable {
    let id: String
    let title: String
    let keys: [String]
}

struct ShortcutGuideGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let items: [ShortcutGuideItem]
}

@MainActor
enum ShortcutGuide {
    private static func item(_ id: String, _ title: String, _ keys: [String]) -> ShortcutGuideItem {
        ShortcutGuideItem(id: id, title: title, keys: keys)
    }

    static func groups(keys: GlobalKeys, settings: ScreenshotSettings) -> [ShortcutGuideGroup] {
        let globalItems = Shortcut.allCases
            .filter { $0.standard != nil || keys.bindings[$0] != nil }
            .map { shortcut in
                let label = settings.plan(shortcut)?.title(for: shortcut) ?? shortcut.title
                let binding = keys.hint(shortcut)
                return item(shortcut.rawValue, label, binding.isEmpty ? [] : [binding])
            }
        return [
            ShortcutGuideGroup(id: "global", title: tr("全局快捷键"), symbol: "command", items: globalItems),
            ShortcutGuideGroup(id: "selection", title: tr("选区动作与窗口悬停"), symbol: "viewfinder", items: [
                item("annotate", tr("展开标注工具"), ["E"]),
                item("scroll", tr("滚动截图"), ["L"]),
                item("ocr", tr("文字识别（选区 / 悬停窗口）"), ["O"]),
                item("pin", tr("置顶贴图（选区 / 悬停窗口）"), ["P"]),
                item("qr", tr("复制二维码内容"), ["Q"]),
                item("privacy", tr("核对遮挡"), ["D"]),
                item("batch", tr("连续框选 / 添加选区"), ["B"]),
                item("loupe", tr("取色（C HEX / ⇧C RGB）"), ["Z"]),
                item("scope", tr("切换区域与窗口"), ["Tab", tr("空格")]),
                item("confirm", tr("完成截图"), ["↩"]),
                item("copy", tr("复制图片（选区 / 悬停窗口）"), ["⌘C"]),
                item("save", tr("保存图片"), ["⌘S"]),
                item("nudge", tr("扩展选区（加 ⇧ 收缩）"), ["⌥↑↓←→"]),
                item("cancel", tr("取消捕捉"), ["Esc"]),
            ]),
            ShortcutGuideGroup(id: "inlineAnnotate", title: tr("选区内联标注"), symbol: "pencil.tip", items: [
                item("coreTools", tr("选择 / 箭头 / 矩形 / 椭圆 / 文字"), ["V", "A", "R", "O", "T"]),
                item("moreTools", tr("画笔 / 荧光笔 / 直线 / 序号 / 马赛克"), ["P", "H", "L", "N", "M"]),
                item("detailTools", tr("测量 / 局部放大"), ["U", "G"]),
                item("inlineUndo", tr("撤销 / 重做"), ["⌘Z", "⇧⌘Z"]),
                item("toggleTools", tr("展开或收起标注工具"), ["E"]),
                item("inlineDone", tr("完成并应用标注"), ["↩"]),
            ]),
            ShortcutGuideGroup(id: "scroll", title: tr("滚动拼接"), symbol: ScrollAxis.down.symbol, items: [
                item("scrollDone", tr("完成拼接"), ["↩"]),
                item("scrollUndo", tr("撤销上次拼接"), ["⌘Z"]),
                item("scrollCancel", tr("取消滚动截图"), ["Esc"]),
            ]),
            ShortcutGuideGroup(id: "editor", title: tr("编辑器"), symbol: "slider.horizontal.3", items: [
                item("styleSize", tr("调整粗细、字号或马赛克大小"), ["[", "]"]),
                item("inspector", tr("显示或隐藏样式面板"), ["I"]),
                item("duplicate", tr("复制选中标注"), ["⌘D"]),
                item("copyClose", tr("复制并关闭（裁剪时应用）"), ["↩", "⌘↩"]),
                item("crop", tr("裁剪工具"), ["C"]),
                item("copySave", tr("复制 / 保存"), ["⌘C", "⌘S"]),
                item("liveText", tr("划词取字"), ["Esc"]),
                item("copyPath", tr("复制文件路径"), ["⌥⌘C"]),
                item("editorUndo", tr("撤销 / 重做"), ["⌘Z", "⇧⌘Z"]),
                item("editorZoom", tr("缩放、原始像素与适合窗口"), ["⌘+", "⌘-", "⌘1", "⌘0"]),
            ]),
            ShortcutGuideGroup(id: "pinned", title: tr("贴图窗口"), symbol: "pin", items: [
                item("pinClose", tr("关闭贴图"), ["Esc", "⌘W"]),
                item("pinLiveText", tr("划词取字"), ["Esc"]),
                item("pinCopy", tr("复制图片"), ["⌘C"]),
                item("pinSave", tr("保存图片"), ["⌘S"]),
                item("pinZoom", tr("放大 / 缩小 / 重置 100%"), ["+", "-", "0"]),
            ]),
        ]
    }
}

final class ShortcutGuideWindow: NSWindow {
    static let defaultSize = CGSize(width: 760, height: 600)
    private weak var studio: Studio?

    init(keys: GlobalKeys, settings: ScreenshotSettings, studio: Studio) {
        self.studio = studio
        super.init(
            contentRect: CGRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        title = tr("快捷键速查")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isMovableByWindowBackground = true
        backgroundColor = NSColor(ModaTheme.canvas)
        isReleasedWhenClosed = false
        let view = NSHostingView(rootView: ShortcutGuideView(keys: keys, settings: settings, studio: studio).appLocale())
        view.safeAreaRegions = []
        view.sizingOptions = []
        contentView = view
        center()
    }

    override func cancelOperation(_ sender: Any?) { performClose(nil) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == kVK_Escape { performClose(nil); return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods.isEmpty && event.keyCode == kVK_Escape { performClose(nil); return true }
        if mods == .command {
            switch Int(event.keyCode) {
            case kVK_ANSI_W: performClose(nil); return true
            case kVK_ANSI_Comma: studio?.showSettings(); return true
            case kVK_ANSI_Q: NSApp.terminate(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct ShortcutGuideView: View {
    @ObservedObject var keys: GlobalKeys
    @ObservedObject var settings: ScreenshotSettings
    @Bindable private var appLocale = ModaLocale.shared
    weak var studio: Studio?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .leading), count: 2)

    var body: some View {
        let _ = appLocale.language
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ShortcutGuide.groups(keys: keys, settings: settings)) { groupCard($0) }
                }.padding(.horizontal, 22).padding(.vertical, 14)
            }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ModaTheme.canvas)
        .foregroundStyle(ModaTheme.ink)
        .tint(ModaTheme.accent)
        .ignoresSafeArea()
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSImage(named: "modaShot") ?? NSApp.applicationIconImage)
                .resizable().scaledToFit().frame(width: 28, height: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(tr("快捷键速查")).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Text(settings.flowSummary).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(tr("自定义快捷键…")) { studio?.showShortcuts() }
                .buttonStyle(ActionStyle())
            Button(tr("打开示例")) { studio?.example() }
                .buttonStyle(ActionStyle())
        }
        .padding(.horizontal, 22).padding(.top, 34).padding(.bottom, 12)
    }

    private func groupCard(_ group: ShortcutGuideGroup) -> some View {
        ModaSettingsCard(paddingHorizontal: 16, paddingVertical: 13) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: group.symbol).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ModaTheme.accent).accessibilityHidden(true)
                    Text(group.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(ModaTheme.ink)
                }
                LazyVGrid(columns: columns, spacing: 7) {
                    ForEach(group.items) { itemRow($0) }
                }
            }
        }
    }

    private func itemRow(_ entry: ShortcutGuideItem) -> some View {
        HStack(spacing: 8) {
            Text(entry.title).font(.system(size: 12.5)).foregroundStyle(ModaTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if entry.keys.isEmpty {
                Text(tr("未设置")).font(.system(size: 11.5)).foregroundStyle(ModaTheme.quiet)
            } else {
                HStack(spacing: 3) {
                    ForEach(Array(entry.keys.enumerated()), id: \.offset) { _, cap in
                        KeyCap(text: cap, compact: true)
                    }
                }
            }
        }.accessibilityElement(children: .combine)
    }
}
