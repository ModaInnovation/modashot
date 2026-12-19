import AppKit
import Carbon.HIToolbox
import SwiftUI

enum Shortcut: String, CaseIterable, Codable {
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
        case .pause: key = (kVK_Space, "空格")
        case .repeatArea, .quickCopy, .quickEdit, .quickSave, .editLast, .copyLast, .reframeLast,
            .privateShot, .multiArea: return nil
        }
        return KeyCombo(code: UInt32(key.0), modifiers: UInt32(controlKey | shiftKey), name: key.1)
    }
}

struct KeyCombo: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let name: String
    var id: UInt32 { modifiers << 8 | code }
    var display: String {
        var result = ""
        for (mask, symbol) in [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")] {
            if modifiers & UInt32(mask) != 0 { result += symbol }
        }
        return result + (code == UInt32(kVK_Space) ? tr("空格") : name)
    }

    static func read(_ event: NSEvent) throws -> KeyCombo {
        let code = Int(event.keyCode)
        let functions = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
            kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        ]
        let special = [
            kVK_Space: "空格", kVK_Return: "↩", kVK_Tab: "⇥", kVK_LeftArrow: "←", kVK_RightArrow: "→",
            kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        ]
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        let name: String
        if let index = functions.firstIndex(of: code) {
            name = "F\(index + 1)"
        } else {
            guard !flags.intersection([.command, .control, .option]).isEmpty else {
                throw ShotError(tr("请搭配 ⌘、⌥ 或 ⌃，也可以单独使用功能键。"))
            }
            if let symbol = special[code] {
                name = symbol
            } else {
                guard let text = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers,
                    text.count == 1, text.rangeOfCharacter(from: .controlCharacters) == nil
                else { throw ShotError(tr("请换一个按键。")) }
                name = text.uppercased()
            }
        }
        let editing = [
            kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_S, kVK_ANSI_O,
            kVK_ANSI_W, kVK_ANSI_Q, kVK_ANSI_Comma, kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_Equal, kVK_ANSI_Minus,
        ]
        if (flags == .command && editing.contains(code)) || (flags == [.command, .shift] && [kVK_ANSI_Z, kVK_ANSI_C].contains(code)) {
            throw ShotError(tr("这个组合键用于编辑或窗口操作，请换一个。"))
        }
        return KeyCombo(code: UInt32(code), modifiers: mods, name: name)
    }

    var reservedBySystem: Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let items = list?.takeRetainedValue() as? [[String: Any]] else {
            return false
        }
        return items.contains {
            $0[kHISymbolicHotKeyEnabled] as? Bool == true && $0[kHISymbolicHotKeyCode] as? UInt32 == code
                && $0[kHISymbolicHotKeyModifiers] as? UInt32 == modifiers
        }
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

    private let defaults: UserDefaults
    private var handler: EventHandlerRef?
    private var started = false
    private var registrations: [UInt32: EventHotKeyRef] = [:]
    private var temporaryRegistrations: [UInt32: TemporaryRegistration] = [:]
    private var nextTemporaryID: UInt32 = 0x8000_0001
    private var recording = false
    @Published private(set) var bindings: [Shortcut: KeyCombo]
    @Published private(set) var failed: Set<Shortcut> = []
    @Published var editing: Shortcut?
    @Published var message = ""

    var activeTemporaryKeyCodes: Set<UInt32> { Set(temporaryRegistrations.values.map(\.code)) }
    var temporaryRegistrationCount: Int { temporaryRegistrations.count }

    static let storageKey = "globalShortcuts"

    static var standard: [Shortcut: KeyCombo] {
        var map: [Shortcut: KeyCombo] = [:]
        for shortcut in Shortcut.allCases { map[shortcut] = shortcut.standard }
        return map
    }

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

    init(defaults: UserDefaults) {
        self.defaults = defaults
        ScreenshotSettings.migrateDefaultsIfNeeded(defaults)
        if let data = defaults.data(forKey: Self.storageKey),
            let stored = Self.decodeBindings(from: data)
        {
            bindings = stored
        } else {
            bindings = Self.standard
        }
    }

    @discardableResult
    private func installHandlerIfNeeded() -> Bool {
        guard handler == nil else { return true }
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
                    identity.signature == 0x4d53_4854
                else { return OSStatus(eventNotHandledErr) }
                let id = identity.id
                let keys = Unmanaged<GlobalKeys>.fromOpaque(userData).takeUnretainedValue()
                let handled = MainActor.assumeIsolated { keys.receive(id) }
                return handled ? noErr : OSStatus(eventNotHandledErr)
            }, 1, &spec, pointer, &handler)
        return result == noErr
    }

    func start() {
        started = true
        guard installHandlerIfNeeded() else {
            failed = Set(bindings.keys)
            return
        }
        refresh()
    }

    @discardableResult
    func receive(_ id: UInt32) -> Bool {
        if let temp = temporaryRegistrations[id] {
            temp.handler()
            return true
        }
        guard registrations[id] != nil, let key = bindings.first(where: { $0.value.id == id })?.key else {
            return false
        }
        if let editing { assign(bindings[key], to: editing) } else { Studio.shared.handle(key) }
        return true
    }

    func registerTemporary(_ items: [TemporaryHotKey]) -> [UInt32] {
        guard installHandlerIfNeeded() else { return [] }
        var registered: [UInt32] = []
        for item in items where item.code != UInt32(kVK_Space) {
            let id = nextTemporaryID
            nextTemporaryID = nextTemporaryID == UInt32.max ? 0x8000_0001 : nextTemporaryID + 1
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                item.code, item.modifiers, EventHotKeyID(signature: 0x4d53_4854, id: id),
                GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
            if status == noErr, let ref {
                temporaryRegistrations[id] = TemporaryRegistration(
                    code: item.code, modifiers: item.modifiers, ref: ref, handler: item.handler)
                registered.append(id)
            }
        }
        if registered.isEmpty && !started && temporaryRegistrations.isEmpty, let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
        return registered
    }

    func unregisterTemporary(_ ids: [UInt32]) {
        for id in ids {
            if let reg = temporaryRegistrations.removeValue(forKey: id) {
                UnregisterEventHotKey(reg.ref)
            }
        }
        if !started && temporaryRegistrations.isEmpty, let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    private func register(_ combo: KeyCombo) -> EventHotKeyRef? {
        guard !combo.reservedBySystem else { return nil }
        let id = EventHotKeyID(signature: 0x4d53_4854, id: combo.id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.code, combo.modifiers, id, GetApplicationEventTarget(),
            UInt32(kEventHotKeyExclusive), &ref)
        return status == noErr ? ref : nil
    }

    func setRecording(_ active: Bool) {
        recording = active
        refresh()
    }

    private func refresh() {
        let active = bindings.filter { recording || !$0.key.duringRecording }
        let wanted = Set(active.values.map(\.id))
        for id in Array(registrations.keys) where !wanted.contains(id) {
            if let ref = registrations.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        }
        var unavailable: Set<Shortcut> = []
        for (key, combo) in active where registrations[combo.id] == nil {
            if let ref = register(combo) { registrations[combo.id] = ref } else { unavailable.insert(key) }
        }
        failed = unavailable
    }

    func stop() {
        started = false
        for reg in temporaryRegistrations.values { UnregisterEventHotKey(reg.ref) }
        temporaryRegistrations.removeAll()
        for ref in registrations.values { UnregisterEventHotKey(ref) }
        registrations.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    func cancel() {
        editing = nil
        message = ""
    }

    func record(_ event: NSEvent) {
        guard let editing, !event.isARepeat else { return }
        if event.keyCode == kVK_Escape {
            cancel()
            return
        }
        if event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete {
            assign(nil, to: editing)
            return
        }
        do { assign(try KeyCombo.read(event), to: editing) } catch { message = error.localizedDescription }
    }

    func assign(_ combo: KeyCombo?, to key: Shortcut) {
        if let combo, let other = bindings.first(where: { $0.key != key && $0.value.id == combo.id }) {
            message = tr("%@ 已用于「%@」。", combo.display, other.key.title)
            return
        }
        var updated = bindings
        updated[key] = combo
        apply(updated)
    }

    func reset() { apply(Self.standard) }

    private func apply(_ updated: [Shortcut: KeyCombo]) {
        guard handler != nil else {
            message = tr("全局快捷键服务不可用。")
            return
        }
        // 先试注册变更项，任一失败时释放本轮新增的注册，保留原绑定。
        var pending: [UInt32: EventHotKeyRef] = [:]
        for (key, combo) in updated where registrations[combo.id] == nil {
            if bindings[key] == combo && editing != key { continue }
            guard let ref = register(combo) else {
                for value in pending.values { UnregisterEventHotKey(value) }
                message = tr("%@ 已被系统或其他应用占用。", combo.display)
                return
            }
            pending[combo.id] = ref
        }
        registrations.merge(pending) { old, _ in old }
        bindings = updated
        defaults.set(try? JSONEncoder().encode(updated), forKey: Self.storageKey)
        refresh()
        cancel()
    }

    func hint(_ key: Shortcut) -> String {
        guard let combo = bindings[key] else { return "" }
        return combo.display + (failed.contains(key) ? tr("（已占用）") : "")
    }
}

struct ShortcutPreferences: View {
    @ObservedObject var keys: GlobalKeys
    @ObservedObject var settings: ScreenshotSettings

    var body: some View {
        VStack(spacing: 0) {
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
        VStack(spacing: 14) {
            SettingsCard(tr("截图")) {
                VStack(spacing: 0) {
                row(.screenshot, "rectangle.dashed")
                SettingsDivider()
                row(.window, "macwindow")
                SettingsDivider()
                row(.display, "display")
                SettingsDivider()
                row(.scroll, ScrollAxis.down.symbol)
                SettingsDivider()
                row(.repeatArea, "repeat")
                SettingsDivider()
                row(.multiArea, "rectangle.stack.badge.plus")
                SettingsDivider()
                row(.privateShot, "lock.shield")
                SettingsDivider()
                row(.captureText, "text.viewfinder")
                SettingsDivider()
                row(.pinArea, "pin")
            }
            }
            SettingsCard(tr("录制")) {
                VStack(spacing: 0) {
                row(.gif, Mode.gif.symbol)
                SettingsDivider()
                row(.movie, Mode.video.symbol)
                SettingsDivider()
                row(.pause, "pause.circle")
                SettingsDivider()
                row(.stop, "stop.circle")
            }
            }
            SettingsCard(tr("上一张截图")) {
                VStack(spacing: 0) {
                row(.editLast, "pencil")
                SettingsDivider()
                row(.copyLast, "square.on.square")
                SettingsDivider()
                row(.reframeLast, "crop")
            }
            }
            SettingsCard(tr("捕捉方案"), subtitle: tr("为常用截图流程设置快捷键和默认行为。")) {
                VStack(spacing: 0) {
                ForEach(Shortcut.plans, id: \.self) { key in
                    DisclosureGroup {
                        CapturePlanSettings(settings: settings, key: key, plan: Binding(
                            get: { settings.plans[key.rawValue] ?? CapturePlan() },
                            set: { settings.plans[key.rawValue] = $0 }))
                    } label: { row(key, settings.plan(key)?.symbol ?? "rectangle.dashed") }
                    .id(key)
                    if key != Shortcut.plans.last { SettingsDivider() }
                }
            }
            }
        }
    }

    private var footer: some View {
        HStack {
            if !keys.message.isEmpty {
                Label(keys.message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if keys.editing != nil {
                Button(tr("取消"), action: keys.cancel)
            }
            Spacer()
            Button(tr("恢复默认快捷键")) {
                keys.cancel()
                keys.reset()
            }
        }.frame(height: 36).padding(.horizontal, 22).padding(.bottom, 12)
    }

    private func row(_ key: Shortcut, _ symbol: String) -> some View {
        let selected = keys.editing == key
        let combo = keys.bindings[key]
        let plan = settings.plan(key)
        let planSummary = settings.planSummary(key)
        return HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(key.title).lineLimit(1)
                    if let plan, plan.title(for: key) != key.title {
                        Text(plan.title(for: key)).foregroundStyle(.secondary).lineLimit(1)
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
            if keys.failed.contains(key) {
                Label(tr("已占用"), systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            Button {
                keys.cancel()
                if !selected { keys.editing = key }
            } label: {
                Text(selected ? tr("请按组合键") : combo?.display ?? tr("添加快捷键"))
                    .font(.system(size: 13, weight: combo == nil ? .regular : .medium))
                    .foregroundStyle(selected ? Theme.accent : combo == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 116, minHeight: 27)
                    .background(selected ? Theme.accent.opacity(0.09) : Color.white, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            selected ? Theme.accent : Theme.rule, lineWidth: selected ? 1.5 : 0.6)
                    )
                    .contentShape(Capsule())
            }.buttonStyle(.plain).accessibilityLabel(
                [plan?.title(for: key) ?? key.title, planSummary?.scope, planSummary?.workflow, combo?.display ?? tr("添加快捷键")]
                    .compactMap { $0 }.joined(separator: tr("，")))
            Button {
                keys.cancel()
                keys.assign(nil, to: key)
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 20, height: 25)
            }.buttonStyle(.plain).help(tr("清除快捷键")).accessibilityLabel(tr("清除%@快捷键", key.title))
                .disabled(combo == nil).opacity(combo == nil ? 0 : 1)
        }
        .padding(.vertical, planSummary == nil ? 0 : 7)
        .frame(minHeight: 50)
    }

    private func planTag(_ text: String, accent: Bool) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(accent ? Theme.accent : Theme.ink.opacity(0.75))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                accent ? Theme.accent.opacity(0.08) : Color.black.opacity(0.045),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(accent ? Theme.accent.opacity(0.22) : Color.black.opacity(0.09), lineWidth: 0.6))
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
                item("layeredEsc", tr("先收起标注，再按取消选区"), ["Esc"]),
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
                item("editorUndo", tr("撤销 / 重做"), ["⌘Z", "⇧⌘Z"]),
                item("editorZoom", tr("缩放与适应窗口"), ["⌘+", "⌘-", "⌘0"]),
            ]),
            ShortcutGuideGroup(id: "pinned", title: tr("贴图窗口"), symbol: "pin", items: [
                item("pinClose", tr("关闭贴图"), ["Esc", "⌘W"]),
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
        appearance = NSAppearance(named: .aqua)
        backgroundColor = NSColor(hex: 0xf9fafc)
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
    @Bindable private var appLocale = AppLocale.shared
    weak var studio: Studio?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .leading), count: 2)

    var body: some View {
        let _ = appLocale.language
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSImage(named: "modaShot") ?? NSApp.applicationIconImage)
                    .resizable().scaledToFit().frame(width: 28, height: 28).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("快捷键速查")).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Text(settings.flowSummary).font(.system(size: 11.5)).foregroundStyle(Color.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                headerButton(tr("自定义快捷键…")) { studio?.showShortcuts() }
                headerButton(tr("打开示例")) { studio?.example() }
            }
            .padding(.horizontal, 22).padding(.top, 34).padding(.bottom, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ShortcutGuide.groups(keys: keys, settings: settings)) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 7) {
                                Image(systemName: group.symbol).font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.accent).accessibilityHidden(true)
                                Text(group.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                            }
                            LazyVGrid(columns: columns, spacing: 7) {
                                ForEach(group.items) { entry in
                                    HStack(spacing: 8) {
                                        Text(entry.title).font(.system(size: 12.5)).foregroundStyle(Theme.ink)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 6)
                                        if entry.keys.isEmpty {
                                            Text(tr("未设置")).font(.system(size: 11.5)).foregroundStyle(Color.secondary)
                                        } else {
                                            HStack(spacing: 3) {
                                                ForEach(Array(entry.keys.enumerated()), id: \.offset) { _, cap in
                                                    Text(cap)
                                                        .font(.system(size: 11, weight: .medium, design: .rounded))
                                                        .foregroundStyle(Theme.ink).lineLimit(1)
                                                        .padding(.horizontal, 6).padding(.vertical, 2).frame(minWidth: 22)
                                                        .background(Color(red: 0.955, green: 0.96, blue: 0.975),
                                                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                            .strokeBorder(Color.black.opacity(0.14), lineWidth: 0.7))
                                                }
                                            }
                                        }
                                    }.accessibilityElement(children: .combine)
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 13)
                        .background(Color.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.6))
                    }
                }.padding(.horizontal, 22).padding(.vertical, 14)
            }.scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(SettingsAppearance.canvas)
        .foregroundStyle(Theme.ink).tint(Theme.accent).preferredColorScheme(.light).ignoresSafeArea()
    }

    private func headerButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(1)
                .padding(.horizontal, 11).frame(height: 27).background(Color.white, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.7))
                .shadow(color: .black.opacity(0.04), radius: 2, y: 1).contentShape(Capsule())
        }.buttonStyle(.plain)
    }
}
