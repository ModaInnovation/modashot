import AppKit
import Carbon.HIToolbox
import ModaAppCore
import ModaDesign
import ModaHotKey
import ModaPermissions
import SwiftUI

enum ShortcutPreset: String, CaseIterable, Identifiable {
    case modaDefault
    case systemCapture

    var id: Self { self }

    static let systemKeyboardSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!

    var title: String {
        switch self {
        case .modaDefault: return tr("保留系统键，使用 ⌃⇧A / W / F")
        case .systemCapture: return tr("接管系统 ⌘⇧3 / 4 / 5")
        }
    }

    var detail: String {
        switch self {
        case .modaDefault: return tr("与 macOS 自带截图互不冲突，立即可用。")
        case .systemCapture: return tr("需先在「系统设置 → 键盘 → 键盘快捷键 → 截屏」中关闭系统热键。")
        }
    }

    @MainActor
    func apply(to keys: GlobalKeys) {
        switch self {
        case .modaDefault:
            keys.reset()
        case .systemCapture:
            for (key, combo) in Self.systemCombos { keys.assign(combo, to: key) }
        }
    }

    private static let systemCombos: [(Shortcut, KeyCombo)] = [
        (.display, KeyCombo(code: UInt32(kVK_ANSI_3), modifiers: UInt32(cmdKey | shiftKey), name: "3")),
        (.screenshot, KeyCombo(code: UInt32(kVK_ANSI_4), modifiers: UInt32(cmdKey | shiftKey), name: "4")),
        (.window, KeyCombo(code: UInt32(kVK_ANSI_5), modifiers: UInt32(cmdKey | shiftKey), name: "5")),
    ]

    // 重新打开引导时按实际绑定标记选项，自定义过的快捷键不属于任何预设。
    @MainActor static func matching(_ bindings: [Shortcut: KeyCombo]) -> ShortcutPreset? {
        if bindings == GlobalKeys.standard { return .modaDefault }
        return systemCombos.allSatisfy { bindings[$0.0] == $0.1 } ? .systemCapture : nil
    }
}

final class OnboardingWindow: NSWindow {
    static let defaultSize = CGSize(width: 580, height: 470)

    init(studio: Studio) {
        super.init(
            contentRect: CGRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = tr("欢迎使用 modaShot")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        backgroundColor = NSColor(ModaTheme.canvas)
        let view = OnboardingView(
            studio: studio,
            settings: studio.settings,
            keys: studio.keys,
            monitor: studio.permissionMonitor,
            onClose: { [weak self] in self?.performClose(nil) }
        ).appLocale()
        contentView = NSHostingView(rootView: view)
        center()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.keyCode == kVK_ANSI_W {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct OnboardingView: View {
    let studio: Studio
    @ObservedObject var settings: ScreenshotSettings
    @ObservedObject var keys: GlobalKeys
    let monitor: PermissionMonitor
    let onClose: () -> Void

    @ViewState private var step = 0
    @ViewState private var preset: ShortcutPreset?
    @ViewState private var captureAfterFinish = false

    private var steps: [ModaOnboardingStep] {
        [
            ModaOnboardingStep(
                id: "permission",
                title: tr("屏幕录制权限"),
                subtitle: tr("允许 modaShot 读取屏幕内容以完成截图、滚动长图与录屏。"),
                symbol: "rectangle.dashed.badge.record"
            ),
            ModaOnboardingStep(
                id: "shortcuts",
                title: tr("选择全局快捷键"),
                subtitle: tr("随时可在设置中调整每个功能的快捷键。"),
                symbol: "keyboard"
            ),
            ModaOnboardingStep(
                id: "delivery",
                title: tr("默认交付偏好"),
                subtitle: tr("确认默认保存位置与截图后的去向。"),
                symbol: "square.and.arrow.up"
            ),
        ]
    }

    var body: some View {
        ModaOnboardingFlow(
            productSuffix: "Shot",
            appIcon: NSImage(named: "modaShot") ?? NSApp.applicationIconImage,
            steps: steps,
            currentStep: $step,
            locale: .shared,
            canContinue: true,
            onSkip: { finish(startCapture: false) },
            onComplete: { finish(startCapture: captureAfterFinish) }
        ) { index in
            switch index {
            case 0: permissionStep
            case 1: shortcutStep
            default: deliveryStep
            }
        }
        .frame(width: OnboardingWindow.defaultSize.width, height: OnboardingWindow.defaultSize.height)
        .onAppear {
            preset = ShortcutPreset.matching(keys.bindings)
            monitor.refresh()
            if monitor.status(for: .screenCapture) != .granted && monitor.status(for: .screenCapture) != .needsRelaunch {
                monitor.startPolling(for: .screenCapture)
            }
        }
        .onDisappear {
            monitor.stopPolling(for: .screenCapture)
        }
    }

    private var permissionStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 8) {
                ModaPermissionRow(
                    kind: .screenCapture,
                    monitor: monitor,
                    detail: tr("授权后会自动检测；若系统提示需要重启，可一键重新打开。"),
                    prominentAction: true
                )
            }
            if monitor.status(for: .screenCapture) == .granted {
                ModaInlineBanner(
                    tone: .success,
                    message: tr("权限已就绪，可以继续下一步。")
                )
            } else if monitor.status(for: .screenCapture) == .needsRelaunch {
                ModaInlineBanner(
                    tone: .warning,
                    message: tr("屏幕录制权限需要重新打开应用后生效。"),
                    actionTitle: tr("立即重启"),
                    onAction: { _ = monitor.relaunchApplication() }
                )
            } else {
                ModaInlineBanner(
                    tone: .info,
                    message: tr("授权过程中本页会自动检测状态，无需手动刷新。")
                )
            }
        }
    }

    private var shortcutStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(ShortcutPreset.allCases) { option in
                let selected = preset == option
                Button {
                    preset = option
                    option.apply(to: keys)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(selected ? ModaTheme.accent : ModaTheme.quiet)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(option.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(ModaTheme.ink)
                            Text(option.detail)
                                .font(.system(size: 12))
                                .foregroundStyle(ModaTheme.quiet)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .background(
                        selected ? ModaTheme.selectedFill : ModaTheme.card,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selected ? ModaTheme.selectedBorder : ModaTheme.line, lineWidth: 0.8)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            if preset == .systemCapture {
                HStack(spacing: 10) {
                    Text(tr("先在系统设置中取消勾选 ⌘⇧3/4/5，再返回本应用即可生效。"))
                        .font(.system(size: 12))
                        .foregroundStyle(ModaTheme.quiet)
                    Spacer(minLength: 8)
                    Button(tr("打开系统键盘设置…")) {
                        NSWorkspace.shared.open(ShortcutPreset.systemKeyboardSettingsURL)
                    }
                    .buttonStyle(ActionStyle(size: .small))
                }
                .padding(.top, 2)
            }
        }
    }

    private var deliveryStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 8) {
                ModaSettingRow(tr("默认保存目录"), "folder", detail: settings.folder.path) {
                    Button(tr("更改…")) { chooseFolder() }
                        .buttonStyle(ActionStyle(size: .small))
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("截图后"), "arrow.right.to.line") {
                    Picker(tr("截图后"), selection: $settings.action) {
                        ForEach(settings.choices, id: \.self) { action in
                            Text(action.title).tag(action)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("完成后直接试截一张"), "rectangle.dashed") {
                    Toggle(tr("完成后直接试截一张"), isOn: $captureAfterFinish)
                        .labelsHidden()
                }
            }
            ModaInlineBanner(
                tone: .info,
                message: tr("更多选项（捕捉方案、快速启动器、外观）可随时在菜单栏或设置中打开。")
            )
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = settings.folder
        if panel.runModal() == .OK, let url = panel.url {
            settings.folder = url
        }
    }

    private func finish(startCapture: Bool) {
        settings.hasCompletedOnboarding = true
        onClose()
        if startCapture {
            DispatchQueue.main.async {
                studio.begin(.shot)
            }
        }
    }
}
