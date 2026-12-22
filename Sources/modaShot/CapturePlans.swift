import ModaDesign
import SwiftUI

struct CapturePlan: Codable, Equatable {
    var name = ""
    var scope: Scope = .area
    var scroll: ScrollAxis?
    var freeze: Bool?
    var cursor: Bool?
    var hideIcons: Bool?
    var instant: Bool?

    var symbol: String { (scope == .area ? scroll?.symbol : nil) ?? scope.symbol }
    var scopeSummary: String {
        if scope == .area, let scroll { return tr(scroll.rawValue) }
        return tr(scope.rawValue)
    }

    func title(for key: Shortcut) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? key.title : clean
    }
}

extension Shortcut {
    static let plans: [Self] = [.quickCopy, .quickEdit, .quickSave]
}

extension ScreenshotSettings {
    func plan(_ shortcut: Shortcut?) -> CapturePlan? {
        guard let shortcut, Shortcut.plans.contains(shortcut) else { return nil }
        return plans[shortcut.rawValue] ?? CapturePlan()
    }

    func planSummary(_ shortcut: Shortcut) -> (scope: String, workflow: String)? {
        guard let plan = plan(shortcut) else { return nil }
        return (plan.scopeSummary, workflow(shortcut).title)
    }
}

struct CapturePlanSettings: View {
    @ObservedObject var settings: ScreenshotSettings
    let key: Shortcut
    @Binding var plan: CapturePlan
    @ViewState private var confirmingReset = false

    var body: some View {
        ModaSettingRow(tr("方案名称")) {
            TextField(tr("方案名称"), text: $plan.name, prompt: Text(key.title))
                .textFieldStyle(.roundedBorder).labelsHidden().frame(width: 230)
                .onChange(of: plan.name) { plan.name = String(plan.name.prefix(32)) }
        }
        row(tr("捕捉范围")) {
            Picker(tr("捕捉范围"), selection: $plan.scope) {
                ForEach(Scope.allCases, id: \.self) { Text(tr($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented)
            .onChange(of: plan.scope) { if plan.scope != .area { plan.scroll = nil } }
        }
        if plan.scope == .area {
            row(tr("滚动截图")) {
                Picker(tr("滚动截图"), selection: $plan.scroll) {
                    Text(tr("关闭")).tag(ScrollAxis?.none)
                    ForEach(ScrollAxis.allCases, id: \.self) { Text(tr($0.rawValue)).tag(Optional($0)) }
                }
            }
        }
        row(tr("截图后")) {
            Picker(tr("截图后"), selection: Binding(
                get: { settings.workflow(key) }, set: { settings.workflows[key.rawValue] = $0 })
            ) {
                let chosen = settings.workflow(key)
                let choices = settings.choices
                ForEach(choices.contains(chosen) ? choices : choices + [chosen], id: \.self) { action in
                    Text(action.title).tag(action)
                }
            }
        }
        if settings.workflow(key).saves {
            row(tr("保存位置")) {
                Button(settings.saveFolder(key).lastPathComponent) {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.directoryURL = settings.saveFolder(key)
                    if panel.runModal() == .OK { settings.folders[key.rawValue] = panel.url?.path }
                }.buttonStyle(ActionStyle()).help(settings.saveFolder(key).path)
            }
        }
        if plan.scope == .area && plan.scroll == nil { option(tr("松手截图"), $plan.instant) }
        if plan.scroll == nil { option(tr("截图时冻结画面"), $plan.freeze) }
        if plan.scroll == nil { option(tr("包含鼠标指针"), $plan.cursor) }
        if plan.scope != .window { option(tr("隐藏桌面图标"), $plan.hideIcons) }
        row(tr("重置方案")) {
            Button(tr("重置")) { confirmingReset = true }.buttonStyle(ActionStyle(destructive: true))
        }
        .alert(tr("重置「%@」？", plan.title(for: key)), isPresented: $confirmingReset) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("重置"), role: .destructive) {
                settings.plans[key.rawValue] = nil
                settings.workflows[key.rawValue] = nil
                settings.folders[key.rawValue] = nil
            }
        } message: {
            Text(tr("方案名称、范围、截图后动作和保存位置会恢复默认，快捷键不受影响。"))
        }
    }

    @ViewBuilder private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        ModaSettingsDivider()
        ModaSettingRow(title) { control().labelsHidden().fixedSize() }
    }

    private func option(_ title: String, _ value: Binding<Bool?>) -> some View {
        row(title) {
            Picker(title, selection: value) {
                Text(tr("跟随设置")).tag(Bool?.none)
                Text(tr("开启")).tag(Optional(true))
                Text(tr("关闭")).tag(Optional(false))
            }
        }
    }
}
