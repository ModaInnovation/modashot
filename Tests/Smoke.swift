import AVFoundation
import AppKit
import Carbon.HIToolbox
import Combine
import ModaAppCore
import ModaDesign
import ModaHotKey
import ModaPermissions
import ModaUpdate
import ScreenCaptureKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import modaShot

func tr(_ key: String) -> String {
    modaShot.tr(key)
}

func tr(_ key: String, _ argument: String) -> String {
    modaShot.tr(key, argument)
}

func tr(_ key: String, _ arguments: CVarArg...) -> String {
    ModaLocale.shared.format(key, bundle: ModaShotLocalization.bundle, arguments: arguments)
}

struct ModaShotSmokeTests {
    @Test @MainActor func smoke() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        try await Smoke.run()
    }
}

// 只捕捉测试程序自己的窗口，和真实桌面及剪贴板隔离。
struct Smoke {
    static var arguments: [String] {
        if let raw = ProcessInfo.processInfo.environment["MODASHOT_TEST_ARGS"] {
            return raw.split(separator: " ").map(String.init)
        }
        return ["--ci"]
    }
    static let dir: URL = {
        if let raw = ProcessInfo.processInfo.environment["MODASHOT_TEST_PROOF_DIR"], !raw.isEmpty {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-tests-" + UUID().uuidString, isDirectory: true)
    }()
    static func url(_ name: String) -> URL { dir.appendingPathComponent(name) }
    static func check(_ test: Bool, _ why: String) throws { if !test { throw ShotError(why) } }
    @MainActor static func ownSource(_ window: NSWindow) async throws -> CaptureSource {
        let shareable = try await SCShareableContent.currentProcess
        guard
            let own = shareable.windows.first(where: {
                $0.windowID == window.windowNumber
                    && $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
            })
        else { throw ShotError("未找到测试窗口。") }
        return CaptureSource(filter: SCContentFilter(desktopIndependentWindow: own), region: nil)
    }
    @MainActor static func click(_ window: NSWindow, x: CGFloat, fromTop: CGFloat) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let point = CGPoint(x: x, y: window.frame.height - fromTop)
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
        }
    }

    @MainActor static func checkShortcuts(_ studio: Studio, window: ModaSettingsWindow, defaults: UserDefaults)
        async throws
    {
        let keys = studio.keys
        let menu = NSMenu()
        studio.menuNeedsUpdate(menu)
        let index = menu.indexOfItem(withTitle: tr("快捷键…"))
        try check(index >= 0, "菜单栏缺少快捷键入口。")
        menu.performActionForItem(at: index)
        try check(studio.settings.page == .shortcuts, "快捷键入口打开了错误的设置页。")
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(window).screenshot(), to: url("shortcuts.png"))
        keys.start()
        defer { keys.stop() }
        func press(_ key: Int, _ character: String, flags: NSEvent.ModifierFlags = [.control, .option, .command]) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                keyCode: UInt16(key))!
            keys.record(event)
        }
        func claim(_ combo: KeyCombo) -> EventHotKeyRef? {
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(
                combo.code, combo.modifiers, EventHotKeyID(signature: 0x5445_5354, id: combo.id),
                GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
            return result == noErr ? ref : nil
        }
        try await Task.sleep(for: .milliseconds(120))
        keys.editing = .window
        try check(keys.editing == .window, "无法点按窗口截图快捷键。")
        press(kVK_ANSI_J, "j", flags: [])
        try check(keys.bindings[.window] == Shortcut.window.standard && !keys.message.isEmpty, "单独的字母被注册成了全局快捷键。")
        press(kVK_ANSI_J, "j")
        guard let assigned = keys.bindings[.window] else { throw ShotError("快捷键录入失败。" + keys.message) }
        try check(assigned.display == "⌃⌥⌘J" && claim(assigned) == nil, "自定义快捷键未生效。")
        try check(GlobalKeys(defaults: defaults).bindings[.window] == assigned, "快捷键未保存。")
        keys.editing = .display
        press(kVK_ANSI_J, "j")
        try check(keys.bindings[.display] == Shortcut.display.standard && keys.message.contains(Shortcut.window.title), "重复快捷键未拦截。")
        press(kVK_Escape, "", flags: [])
        try check(keys.editing == nil, "取消录入失败。")
        let reserved = KeyCombo(code: UInt32(kVK_ANSI_K), modifiers: assigned.modifiers, name: "K")
        guard let other = claim(reserved) else { throw ShotError("测试组合键正被占用。") }
        defer { UnregisterEventHotKey(other) }
        keys.editing = .window
        press(kVK_ANSI_K, "k")
        try check(
            keys.bindings[.window] == assigned && claim(assigned) == nil && !keys.message.isEmpty, "注册冲突后旧按键失效。")
        press(kVK_Delete, "", flags: [])
        try check(GlobalKeys(defaults: defaults).bindings[.window] == nil, "清除后快捷键未持久化。")
        keys.assign(assigned, to: .pause)
        guard let free = claim(assigned) else { throw ShotError("未录制时占用了暂停快捷键。") }
        UnregisterEventHotKey(free)
        keys.setRecording(true)
        try check(claim(assigned) == nil, "录制时未注册暂停快捷键。")
        keys.setRecording(false)
        guard let released = claim(assigned) else { throw ShotError("结束录制时未释放快捷键。") }
        UnregisterEventHotKey(released)
        keys.reset()
        try check(keys.bindings[.pause] == Shortcut.pause.standard, "恢复默认失败。")
        studio.selectSettingsPage(.recording)
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(window).screenshot(), to: url("recording-settings.png"))
        guard let plans = menu.item(withTitle: tr("更多捕捉"))?.submenu?.item(withTitle: tr("捕捉方案"))?.submenu,
            plans.items.count == 5
        else {
            throw ShotError("缺少捕捉方案菜单。")
        }
        plans.performActionForItem(at: plans.items.count - 1)
        try await Task.sleep(for: .milliseconds(400))
        try check(studio.settings.page == .shortcuts && !studio.settings.revealPlans, "未定位捕捉方案。")
        try Artwork.write(try await ownSource(window).screenshot(), to: url("plans.png"))
        studio.selectSettingsPage(.screenshot)
        print("快捷键注册、冲突、持久化、清除和恢复默认检查通过")
    }

    @MainActor static func checkLanguage() throws {
        let suite = "modaShot.language." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = AppLocale(defaults: defaults)
        try check(locale.preference == .system, "语言应默认跟随系统。")
        try check(AppLanguage.system.resolved(preferences: ["zh-Hans-CN", "en"]) == .chinese,
                  "系统中文未匹配。")
        try check(AppLanguage.system.resolved(preferences: ["fr", "en-GB", "zh"]) == .english,
                  "未按系统语言顺序匹配。")
        locale.preference = .english
        try check(locale.string("保留选区") == "Keep Selection" && locale.string("马赛克") == "Pixelate",
                  "英文资源缺失或未加载。")
        let captureNames = Scope.allCases.map(\.rawValue) + ScrollAxis.allCases.map(\.rawValue)
        let menuKeys = captureNames + captureNames.map { $0 + "截图" } + Mode.allCases.map(\.rawValue)
        let toolKeys = DrawingTool.allCases.map(\.rawValue) + AnnotationFont.allCases.map(\.rawValue)
        let styleKeys = ArrowShape.allCases.map { $0.rawValue + "箭头" }
        let deliveryKeys = ["隐私截图", "核对遮挡", "搜索截图", "录制缓存", "复制文件路径", "上一张截图", "调整截图范围", "移除中间区域", "批量处理截图…", "复制二维码内容", "文件大小上限"]
        let selectionKeys = ["网格拼接", "连续框选", "自动编号", "编辑草稿", "裁剪录制", "转换 GIF 或 MP4…", "框选复制文字", "框选并置顶", "放大镜与取色　Z", "C 复制 HEX　⇧C 复制 RGB　Esc 退出取色", "长图", "滚动长图", "选择滚动方向", "贴图", "展开标注工具　E", "收起标注工具　E", "滚动截图（向下）　L", "更多捕捉", "滚动方向", "帮助", "E 标注　L 长图　O 文字　P 贴图　↩ 完成　Esc 取消", "V/A/R/O/T/M 切换工具　[ / ] 粗细　⌘Z 撤销　E 收起工具　↩ 完成　Esc 取消", "拖动选区　回车截图　空格/Tab 切换窗口　Esc 取消", "单击窗口或拖动框选，松手开始　⇧ 先调整　Esc 取消", "↩ 完成 · Esc 取消", "完成　↩", "撤销上次拼接　⌘Z", "识别文字", "更多工具", "显示或隐藏样式与背景　I", "已复制 %@", "放弃录制", "放弃本次录制？", "保留选区动作栏", "当前流程：框选松手 → %@ → %@", "快捷键速查", "全局快捷键", "选区动作与窗口悬停", "选区内联标注", "滚动拼接", "贴图窗口", "⌘C 复制　O 文字　P 贴图　↩ 截图", "单击/↩ 截图　⌘C 复制　O 文字　P 贴图　空格 区域　Esc 取消", "反馈问题…", "导出诊断包…", "反馈与问题报告", "附件", "导出诊断包时附加当前标注截图", "默认不附带截图图像或 OCR 原文，开启后仅在手动导出诊断包时附带当前标注图。"]
        for key in menuKeys + toolKeys + styleKeys + deliveryKeys + selectionKeys + SettingsPage.allCases.map(\.rawValue) {
            try check(locale.string(key) != key, "缺少英文文案：" + key)
        }
        try check(AppLocale(defaults: defaults).language == .english, "语言偏好未持久化。")
        locale.preference = .chinese
        try check(locale.string("保留选区") == "保留选区", "未恢复中文。")
        print("系统语言匹配、英文资源、切换和持久化通过")
    }

    @MainActor static func respondToScrollConfirmation(on panel: SelectionPanel, confirm: Bool) async throws {
        guard let sheet = panel.attachedSheet else { throw ShotError("未显示清空标注确认框。") }
        // 并发 UI 测试共用一个应用，其他测试的窗口会暂时抢走默认按钮的回车键。
        if !sheet.isKeyWindow { sheet.makeKey() }
        let key = confirm ? "\r" : "\u{1b}"
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: sheet.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: UInt16(confirm ? kVK_Return : kVK_Escape))
        guard let event, panel.attachedSheet === sheet, sheet.performKeyEquivalent(with: event) else {
            throw ShotError(confirm ? "确认框未响应回车。" : "确认框未响应 Esc。")
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor static func checkSelectionReview() async throws {
        let content = try await SCShareableContent.currentProcess
        guard let screen = NSScreen.main,
            let display = content.displays.first(where: { $0.displayID == screen.displayID })
        else { throw ShotError("未找到选区测试屏幕。") }
        let suite = "modaShot.selection." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = ScreenshotSettings(defaults: defaults)
        try check(!prefs.instantShot && prefs.action == .copyAndPreview, "默认应保留选区并复制显示浮窗。")
        let plan = CapturePlan(name: "Test", freeze: false, cursor: true, hideIcons: true, instant: true)
        let custom = SelectionSession(mode: .shot, scope: .area, content: content, settings: prefs, plan: plan) {
            _, _ in
        }
        try check(!custom.freezes && custom.instantShot && custom.shot.includeCursor && custom.shot.hideDesktopIcons,
            "方案偏好没有应用到选区。")
        prefs.instantShot = false
        prefs.action = ScreenshotAction(destination: .stay, copies: true, saves: true)
        var results: [(CGRect?, ScreenshotAction)] = []
        var annotations: Edits?
        var completedShot: ShotOptions?
        func picker(_ mode: Mode = .shot, quick: SelectionCommand? = nil) -> (SelectionSession, SelectionView) {
            let session = SelectionSession(
                mode: mode, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults), quickCommand: quick
            ) { picker, outcome in
                let shot = picker.shot
                results.append((outcome.source?.region, shot.action))
                annotations = shot.annotations
                completedShot = shot
            }
            let view = SelectionView(session: session, display: display, screen: screen)
            session.activate(view)
            return (session, view)
        }
        func drag(_ view: NSView, _ start: CGPoint, _ end: CGPoint, shift: Bool = false) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let point = type == .leftMouseDown ? start : end
                let event = NSEvent.mouseEvent(
                    with: type, location: view.convert(point, to: nil), modifierFlags: shift ? .shift : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1)!
                switch type {
                case .leftMouseDown: view.mouseDown(with: event)
                case .leftMouseDragged: view.mouseDragged(with: event)
                default: view.mouseUp(with: event)
                }
            }
        }
        func key(_ view: SelectionView, _ code: Int, flags: NSEvent.ModifierFlags = [], character: String = "") {
            view.keyDown(with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false,
                keyCode: UInt16(code))!)
        }
        let start = CGPoint(x: 80, y: 90)
        let end = CGPoint(x: 300, y: 220)
        let (review, view) = picker()
        drag(view, start, start)
        try check(!review.reviewing && results.isEmpty, "空选区不能进入编辑。")
        drag(view, start, end)
        try check(review.reviewing && !review.annotating && results.isEmpty, "松手后应保留选区并默认收起标注工具。")
        guard let model = review.inlineEditor, let canvas = model.canvas else { throw ShotError("缺少选区标注层。") }
        try check(canvas.hitTest(view.selection.center) == nil, "空白处应可以移动选区。")
        try check(view.canConfirmDoubleClick(at: view.selection.center)
            && !view.canConfirmDoubleClick(at: view.selection.origin),
            "双击确认应仅响应选区内部非手柄区域。")
        review.setAnnotating(true)
        try check(review.annotating && model.tool == prefs.firstTool && !view.canConfirmDoubleClick(at: view.selection.center),
            "展开标注工具后应切换默认工具并禁用双击确认。")
        review.setAnnotating(false)
        try check(!review.annotating && model.tool == .select && view.canConfirmDoubleClick(at: view.selection.center),
            "收起标注工具后应恢复选择工具与双击确认。")
        key(view, kVK_ANSI_A, character: "a")
        try check(review.annotationPanel == .quick && model.tool == .arrow, "动作态按 A 应直接打开箭头选项。")
        let sizeBefore = model.ink.width
        key(view, kVK_ANSI_RightBracket, character: "]")
        try check(model.ink.width > sizeBefore, "内联标注态按 ] 应增大线宽。")
        key(view, kVK_ANSI_LeftBracket, character: "[")
        try check(model.ink.width == sizeBefore, "内联标注态按 [ 应减小线宽。")
        review.setAnnotating(false)
        key(view, kVK_ANSI_E, character: "e")
        try check(review.annotationPanel == .allTools && model.tool == prefs.firstTool, "动作态按 E 应展开全部工具并选中默认工具。")
        key(view, kVK_ANSI_L, character: "l")
        try check(review.annotating && model.tool == .line && results.isEmpty, "标注态按 L 应切直线而非触发滚动长图。")
        key(view, kVK_ANSI_O, character: "o")
        try check(review.annotating && model.tool == .oval && results.isEmpty, "标注态按 O 应切椭圆而非触发 OCR。")
        key(view, kVK_ANSI_P, character: "p")
        try check(review.annotating && model.tool == .pen && results.isEmpty, "标注态按 P 应切画笔而非触发贴图。")
        key(view, kVK_ANSI_A, character: "a")
        try check(review.annotating && model.tool == .arrow, "标注态按 A 应切换为箭头工具。")
        try check(canvas.hitTest(view.selection.center) === canvas && canvas.hitTest(start) == nil,
            "标注层抢占了选区调整点，或无法绘制。")
        drag(canvas, CGPoint(x: 60, y: 45), CGPoint(x: 180, y: 95))
        try check(model.edits.marks.count == 1 && review.hasAnnotations && results.isEmpty, "画箭头时意外结束选区。")
        // 验证收起标注栏后按 ⌘Z 撤销最后一条标注时，hasAnnotations 与 Session 发布事件同步刷新（驱动 badge 消失）。
        key(view, kVK_ANSI_E, character: "e")
        try check(!review.annotating && model.tool == .select && review.reviewing && results.isEmpty,
            "标注态按 E 应收起标注退回动作态而非退出选区。")
        var badgeChanges = 0
        let badgeSub = review.objectWillChange.sink { badgeChanges += 1 }
        key(view, kVK_ANSI_Z, flags: .command, character: "z")
        try check(model.edits.marks.isEmpty && !review.hasAnnotations && badgeChanges > 0,
            "收起标注栏后按 ⌘Z 撤销最后一条标注，未即时刷新 hasAnnotations 与 badge。")
        badgeChanges = 0
        key(view, kVK_ANSI_Z, flags: [.command, .shift], character: "z")
        try check(model.edits.marks.count == 1 && review.hasAnnotations && badgeChanges > 0,
            "收起标注栏后重做标注未恢复 hasAnnotations 与 badge。")
        badgeSub.cancel()
        let firstArea = view.selection
        for code in [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow] {
            key(view, code, flags: .option)
            try check(view.selection.contains(firstArea) && view.selection != firstArea, "键盘扩展边界失败。")
            key(view, code, flags: [.option, .shift])
            try check(view.selection == firstArea, "键盘收缩边界失败。")
        }
        key(view, kVK_ANSI_Z, character: "z")
        try check(review.inspecting, "未进入取色模式。")
        if let bitmap = Artwork.bitmap(200, 200, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) {
            bitmap.setFillColor(NSColor(hex: 0x1a75d2).cgColor)
            bitmap.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            review.setFrame(FrozenFrame(image: bitmap.makeImage()!, size: view.bounds.size), for: display.displayID)
            let colorBoard = NSPasteboard.withUniqueName()
            defer {
                colorBoard.releaseGlobally()
                Studio.shared.dismissScanNotice()
            }
            view.colorPasteboard = colorBoard
            view.mouseMoved(with: NSEvent.mouseEvent(
                with: .mouseMoved, location: CGPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 0, pressure: 0)!)
            key(view, kVK_ANSI_C, character: "c")
            try check(!review.inspecting && colorBoard.string(forType: .string) == "#1A75D2"
                && Studio.shared.scanNoticeText == tr("已复制 %@", "#1A75D2")
                && Studio.shared.scanNotice?.isVisible == true,
                "取色按 C 未复制 HEX 或未弹出轻提示。")
            key(view, kVK_ANSI_Z, character: "z")
            view.mouseMoved(with: NSEvent.mouseEvent(
                with: .mouseMoved, location: CGPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 2, clickCount: 0, pressure: 0)!)
            key(view, kVK_ANSI_C, flags: .shift, character: "C")
            try check(!review.inspecting && colorBoard.string(forType: .string) == "rgb(26, 117, 210)"
                && Studio.shared.scanNoticeText == tr("已复制 %@", "rgb(26, 117, 210)"),
                "取色按 ⇧C 未复制 RGB 或轻提示文案错误。")
            Studio.shared.dismissScanNotice()
        }
        key(view, kVK_ANSI_Z, character: "z")
        key(view, kVK_Escape)
        try check(!review.inspecting && review.reviewing && model.edits.marks.count == 1, "退出取色丢失标注。")
        key(view, kVK_Tab)
        try check(review.scope == .window && review.inlineEditor == nil, "Tab 未切换到窗口模式。")
        key(view, kVK_Tab)
        try check(review.scope == .area && view.selection == firstArea && review.inlineEditor === model, "Tab 切回区域丢失了选区或标注。")
        key(view, kVK_Space)
        try check(review.scope == .window && review.inlineEditor == nil, "窗口模式不应显示区域标注。")
        key(view, kVK_Space)
        try check(view.selection == firstArea && review.inlineEditor === model, "切回区域丢失了选区或标注。")
        review.shot.scroll = .right
        try check(review.inlineEditor == nil, "滚动截图不应携带单帧标注。")
        review.shot.scroll = nil
        review.mode = .video
        try check(review.inlineEditor == nil, "切换到录制时仍显示标注。")
        review.mode = .shot
        try check(view.selection == firstArea && review.inlineEditor === model && model.edits.marks.count == 1 && model.canUndo,
            "切换捕捉模式丢失了原有标注或撤销记录。")
        model.undo()
        review.select(.display)
        review.select(.area)
        model.undo(true)
        try check(model.edits.marks.count == 1, "切换全屏后无法重做。")
        review.setAnnotating(true)
        key(view, kVK_ANSI_E, character: "e")
        try check(!review.annotating && review.reviewing && results.isEmpty && model.tool == .select, "退出标注态时意外取消了截图。")
        drag(view, .zero, CGPoint(x: 1, y: 1))
        try check(view.selection == firstArea, "误点选区外部清空了选区。")
        let other = SelectionView(session: review, display: display, screen: screen)
        review.activate(other, onClick: true)
        drag(other, start, start.offset(8, 8))
        try check(review.inlineEditor !== model && review.inlineEditor?.canvas?.hitTest(other.selection.center) == nil,
            "另一块屏幕复用了前一个选区的标注。")
        review.inlineEditor?.choose(.pen)
        try check(review.inlineEditor?.canvas?.hitTest(other.selection.center) != nil, "小选区中心无法绘图。")
        review.activate(view, onClick: true)
        try check(view.selection == firstArea && review.inlineEditor === model, "返回原屏幕时未恢复标注。")
        let compact = NSHostingView(rootView: CaptureBar(session: review, availableWidth: 616).fixedSize())
        try check(compact.fittingSize.width <= 616, "窄屏动作栏超出屏幕。")
        review.setAnnotating(true)
        let compactAnnotating = NSHostingView(rootView: CaptureBar(session: review, availableWidth: 616).fixedSize())
        try check(compactAnnotating.fittingSize.width <= 616, "窄屏展开标注栏超出屏幕。")
        review.setAnnotating(false)
        model.choose(.select)
        drag(view, CGPoint(x: 110, y: 120), CGPoint(x: 130, y: 140))
        drag(view, CGPoint(x: 320, y: 240), CGPoint(x: 350, y: 270))
        key(view, kVK_RightArrow)
        let expected = CGRect(x: 101, y: 110, width: 250, height: 160)
        try check(view.selection == expected && results.isEmpty, "拖移、缩放或键盘微调有误。")
        review.confirm(action: .annotate)
        review.confirm()
        let scale = screen.backingScaleFactor
        try check(annotations?.marks.first?.a == CGPoint(x: 39 * scale, y: 25 * scale)
            && annotations?.crop.size == CGSize(width: 250 * scale, height: 160 * scale), "调整选区后标注偏移。")
        try check(results.count == 1 && results[0].0 == expected && results[0].1 == .annotate,
                  "编辑应仅提交一次调整后的选区。")
        let (regular, next) = picker()
        let corner = CGPoint(x: next.bounds.maxX - 5, y: next.bounds.maxY - 5)
        drag(next, corner.offset(-140, -100), corner)
        guard let bar = next.bar else { throw ShotError("保留选区后缺少操作栏。") }
        try check(!bar.isHidden && next.bounds.contains(bar.frame) && bar.frame.maxY <= next.selection.minY - 36,
                  "贴近右下角时，操作栏应在选区和尺寸标签上方。")
        key(next, kVK_Return)
        try check(results.count == 2 && results[1].1 == prefs.action && regular.shot.action == prefs.action,
                  "一次编辑不应改变回车或默认输出。")
        prefs.instantShot = true
        let (instant, immediate) = picker()
        drag(immediate, start, end)
        try check(instant.instantShot && results.count == 3, "松手截图未生效。")
        let (temporary, held) = picker()
        drag(held, start, end, shift: true)
        try check(temporary.reviewing && results.count == 3, "按住 Shift 应临时保留选区。")
        key(held, kVK_Escape)
        try check(results.count == 4 && results[3].0 == nil, "取消后仍有截图。")
        let (movie, recording) = picker(.video)
        drag(recording, start, end)
        try check(!movie.reviewing && results.count == 4, "录制不应进入截图编辑。")
        movie.mode = .shot
        movie.shot.scroll = .right
        movie.confirm(action: .annotate)
        try check(!movie.reviewing && movie.inlineEditor == nil && results.count == 4, "滚动截图不应进入单帧编辑。")
        let (privateShot, privateView) = picker()
        privateShot.shot.isPrivate = true
        drag(privateView, start, end, shift: true)
        privateShot.confirm(action: .clipboard)
        privateShot.confirm(command: .text)
        privateShot.confirm(command: .pin)
        try check(privateShot.inlineEditor == nil && results.count == 4, "隐私截图绕过了遮挡核对。")
        privateShot.cancel()
        prefs.instantShot = false
        for command in SelectionCommand.allCases {
            let (session, area) = picker()
            drag(area, start, end)
            session.inlineEditor?.put(Mark(tool: .rect, a: start, b: end, ink: Ink(.rect)))
            key(area, 0, character: command.key)
            try check(completedShot?.command == command && completedShot?.isPrivate == (command == .privacy)
                && completedShot?.annotations?.marks.count == 1, "选区操作丢失了标注或使用了错误的交付方式。")
        }
        for command in [SelectionCommand.text, .pin] {
            let (session, area) = picker(quick: command)
            drag(area, start, end)
            try check(session.instantShot && completedShot?.command == command && !prefs.instantShot,
                "专用快捷键未直接交付或改变了默认操作。")
        }
        // 验证选区后双击选区内部确认、手柄与标注态不误触发，以及带标注切入滚动长图时彻底清理标注与冻结帧。
        func doubleClick(_ view: SelectionView, at point: CGPoint) {
            let event = NSEvent.mouseEvent(
                with: .leftMouseDown, location: view.convert(point, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                eventNumber: 1, clickCount: 2, pressure: 1)!
            view.mouseDown(with: event)
        }
        let (dblSession, dblView) = picker()
        drag(dblView, start, end)
        let beforeDoubleClick = results.count
        dblSession.setAnnotating(true)
        doubleClick(dblView, at: dblView.selection.center)
        try check(results.count == beforeDoubleClick, "标注态双击选区内部不应直接交付。")
        dblSession.setAnnotating(false)
        doubleClick(dblView, at: dblView.selection.origin)
        try check(results.count == beforeDoubleClick, "双击选区控制手柄不应直接交付。")
        doubleClick(dblView, at: dblView.selection.center)
        try check(results.count == beforeDoubleClick + 1 && results.last?.1 == prefs.action,
            "非标注态双击选区内部应执行默认交付。")
        var scrollResult: (CaptureSource?, ShotOptions)?
        var liveCaptureTriggered = 0
        let scrollPicker = SelectionSession(
            mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)
        ) { picker, outcome in
            scrollResult = (outcome.source, picker.shot)
        }
        scrollPicker.onLiveCapture = { liveCaptureTriggered += 1 }
        defer { scrollPicker.abandon() }
        scrollPicker.show()
        guard let panel = NSApp.windows.compactMap({ $0 as? SelectionPanel }).first(where: {
            $0.selectionView?.session === scrollPicker && $0.screen == screen
        }), let scrollView = panel.selectionView else { throw ShotError("未找到滚动截图选区。") }
        scrollPicker.activate(scrollView, onClick: true)
        drag(scrollView, start, end)
        scrollPicker.setAnnotating(true)
        scrollPicker.inlineEditor?.put(Mark(tool: .rect, a: start, b: end, ink: Ink(.rect)))
        // 标注态按 E 收起标注，动作态按 L 立即触发滚动长图。
        key(scrollView, kVK_ANSI_E, character: "e")
        try check(!scrollPicker.annotating && scrollResult == nil, "标注态按 E 应先退回动作态。")
        key(scrollView, kVK_ANSI_L, character: "l")
        try await respondToScrollConfirmation(on: panel, confirm: true)
        try check(liveCaptureTriggered > 0 && !scrollPicker.annotating && scrollPicker.inlineEditor == nil
            && scrollResult?.1.scroll == .down && scrollResult?.1.annotations == nil
            && scrollResult?.0?.frozen == nil && scrollResult?.0?.region == scrollView.selection.integral,
            "动作态按 L 触发滚动长图未清理标注、隐藏窗口或解除冻结帧。")
        // 从滚动截图进入时，松手即开始，按住 ⇧ 先保留选区，单击则选中指针下的窗口。
        func scrolling(_ content: SCShareableContent) -> (SelectionSession, SelectionView) {
            scrollResult = nil
            let session = SelectionSession(
                mode: .shot, scope: .area, content: content, settings: ScreenshotSettings(defaults: defaults)
            ) { picker, outcome in scrollResult = (outcome.source, picker.shot) }
            session.shot.scroll = .down
            let view = SelectionView(session: session, display: display, screen: screen)
            session.activate(view)
            return (session, view)
        }
        let (dragging, dragged) = scrolling(content)
        drag(dragged, start, end)
        try check(dragging.phase == .idle && scrollResult?.1.scroll == .down
            && scrollResult?.0?.region == CGRect(x: 80, y: 90, width: 220, height: 130), "滚动截图松手后没有立即开始。")
        let (paused, pausedView) = scrolling(content)
        drag(pausedView, start, end, shift: true)
        try check(scrollResult == nil && paused.hasArea, "按住 ⇧ 松手应保留滚动选区。")
        key(pausedView, kVK_Return)
        try check(scrollResult?.0?.region?.width == 220, "调整后按回车没有开始滚动截图。")
        // 只读取其他应用的窗口位置，不截取画面。
        let desktop = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let (snapping, snapView) = scrolling(desktop)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let spot = SelectionSession.orderedWindows(desktop)
            .filter { $0.windowLayer == 0 && $0.owningApplication?.processID != ownPID }
            .map { CGPoint(x: $0.frame.midX - display.frame.minX, y: $0.frame.midY - display.frame.minY) }
            .first { snapView.bounds.contains($0) && snapView.bar?.frame.contains($0) != true }
        if let spot {
            snapView.mouseMoved(with: NSEvent.mouseEvent(
                with: .mouseMoved, location: snapView.convert(spot, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 0, pressure: 0)!)
            guard let window = snapView.snappedWindow else { throw ShotError("滚动截图没有识别指针下的窗口。") }
            let expected = snapView.snappedRect.integral.intersection(snapView.bounds)
            drag(snapView, spot, spot)
            try check(window.windowLayer == 0 && scrollResult?.0?.region == expected
                && scrollResult?.1.targetPID == window.owningApplication?.processID,
                "单击窗口后没有以该窗口开始滚动截图。")
        } else {
            snapping.abandon()
            print("当前屏幕没有其他应用窗口，跳过单击选窗")
        }
        // 标注态没有画过内容，按一次 Esc 直接放弃，不留恢复。
        let (escSession, escView) = picker()
        drag(escView, start, end)
        let beforeEsc = results.count
        key(escView, kVK_ANSI_E, character: "e")
        try check(escSession.annotating, "按 E 未进入标注态。")
        key(escView, kVK_Escape)
        try check(results.count == beforeEsc + 1 && results.last?.0 == nil && !escSession.suspended, "标注态按一次 Esc 未放弃截图。")
        // 已有标注时，放弃后可以原样恢复，恢复后仍能完成或再次放弃。
        let (keptSession, keptView) = picker()
        drag(keptView, start, end)
        keptSession.setAnnotating(true, tool: .mosaic)
        keptSession.inlineEditor?.put(Mark(tool: .mosaic, a: start, b: end, ink: Ink(.mosaic)))
        key(keptView, kVK_Escape)
        try check(results.count == beforeEsc + 2 && results.last?.0 == nil && keptSession.suspended, "画过马赛克后按一次 Esc 未放弃截图。")
        key(keptView, kVK_Escape)
        try check(results.count == beforeEsc + 2, "已放弃的截图又回调了一次。")
        keptSession.resume()
        try check(!keptSession.suspended && keptSession.annotating && keptView.selection.width > 4
            && keptSession.inlineEditor?.edits.marks.count == 1, "恢复后选区或标注丢失。")
        keptSession.confirm()
        try check(results.count == beforeEsc + 3 && results.last?.0 != nil && annotations?.marks.count == 1,
            "恢复后完成截图没有带上标注。")
        // 验证 selectCaptureMode 在录制态与滚动长图互切时不触发多余的冻结帧任务。
        do {
            let modeSession = SelectionSession(
                mode: .video, scope: .window, content: content, settings: ScreenshotSettings(defaults: defaults)
            ) { _, _ in }
            try await modeSession.present()
            defer { modeSession.abandon() }
            modeSession.selectCaptureMode(.shot, scroll: .down)
            try check(modeSession.scope == .area && modeSession.mode == .shot && modeSession.shot.scroll == .down
                && modeSession.freezeTaskCount == 0,
                "从录制态切到长图模式应自动切至区域且不创建多余冻结帧任务。")
            modeSession.selectCaptureMode(.video)
            try check(modeSession.mode == .video && modeSession.shot.scroll == nil && modeSession.freezeTaskCount == 0,
                "从长图切回录制模式不应创建多余冻结帧任务。")
        }
        prefs.freezeScreen = false
        prefs.instantShot = true
        var batch: [FrozenRegion]?
        let multiple = SelectionSession(mode: .shot, scope: .area, content: content, settings: prefs, multiArea: true) {
            _, outcome in
            if case .batch(let regions) = outcome { batch = regions }
        }
        try await multiple.present()
        defer { multiple.abandon() }
        guard let area = NSApp.windows.compactMap({ ($0 as? SelectionPanel)?.selectionView }).first(where: {
            $0.session === multiple && $0.display.displayID == display.displayID
        }) else { throw ShotError("连续框选没有创建选区面板。") }
        multiple.activate(area, onClick: true)
        drag(area, start, end)
        try check(multiple.collected.count == 1 && area.selection.isEmpty, "连续框选没有自动添加。")
        key(area, kVK_ANSI_Z, flags: .command, character: "z")
        try check(multiple.collected.isEmpty, "未能撤销上一个区域。")
        drag(area, start, end, shift: true)
        multiple.inlineEditor?.put(Mark(tool: .rect, a: start, b: end, ink: Ink(.rect)))
        key(area, kVK_ANSI_B, character: "b")
        drag(area, start.offset(20, 5), end, shift: true)
        key(area, kVK_Return)
        guard let group = batch, group.count == 2 else { throw ShotError("连续框选交付数量错误。") }
        try check(group[0].frame.image === group[1].frame.image && group[0].edits?.marks.count == 1
            && group[1].edits == nil && !prefs.freezeScreen, "连续截图没有复用画面、标注串图或改写了冻结偏好。")
        try await checkWindowMouseCoordinates(screen: screen, display: display)
        print("选区保留、移动、缩放、微调、编辑、回车、取消、模式切换及同帧连续框选通过")
    }

    // 使用两个上下错位的真实窗口和 NSEvent.mouseMoved，覆盖翻转视图与
    // SCDisplay 坐标的互逆转换。事件只通过 SelectionView.mouseMoved 进入，
    // 不直接设置 hovered 或 selection。
    @MainActor static func checkWindowMouseCoordinates(screen: NSScreen, display: SCDisplay) async throws {
        let topWindow = NSWindow(
            contentRect: CGRect(x: 80, y: screen.frame.height - 320, width: 300, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false, screen: screen)
        let bottomWindow = NSWindow(
            contentRect: CGRect(x: 440, y: 100, width: 300, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: false, screen: screen)
        topWindow.title = "modaShot A"
        bottomWindow.title = "modaShot B"
        topWindow.isReleasedWhenClosed = false
        bottomWindow.isReleasedWhenClosed = false
        topWindow.hasShadow = true
        bottomWindow.hasShadow = true
        for (window, color) in [(topWindow, NSColor.systemRed), (bottomWindow, NSColor.systemBlue)] {
            window.animationBehavior = .none
            let content = NSView(frame: window.contentView?.bounds ?? .zero)
            content.wantsLayer = true
            content.layer?.backgroundColor = color.cgColor
            content.autoresizingMask = [.width, .height]
            window.contentView = content
        }
        topWindow.orderFrontRegardless()
        bottomWindow.orderFrontRegardless()
        defer {
            topWindow.close()
            bottomWindow.close()
        }
        let snapshot = try await WindowFixtureSnapshot([topWindow, bottomWindow])
        let content = snapshot.content
        guard let top = content.windows.first(where: { $0.windowID == topWindow.windowNumber }),
            let bottom = content.windows.first(where: { $0.windowID == bottomWindow.windowNumber })
        else { throw ShotError("没有找到真实鼠标坐标回归的受控窗口。") }
        let suite = "modaShot.windowCoordinates." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.freezeScreen = false
        let session = SelectionSession(
            mode: .shot, scope: .window, content: content, settings: settings, windowOrder: snapshot.order
        ) {
            _, _ in
        }
        defer { session.abandon() }
        try await session.present()
        guard let panel = NSApp.windows.compactMap({ $0 as? SelectionPanel }).first(where: {
            $0.selectionView?.session === session && $0.selectionView?.display.displayID == display.displayID
        }), let view = panel.selectionView else {
            throw ShotError("没有找到真实鼠标坐标回归的选区面板。")
        }
        session.activate(view, onClick: true)
        func move(to window: NSWindow, info: SCWindow) throws {
            let screenPoint = window.frame.center
            let localPoint = panel.convertPoint(fromScreen: screenPoint)
            let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: localPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0)!
            view.mouseMoved(with: event)
            let flippedLocalPoint = view.convert(localPoint, from: nil)
            let expectedLocalPoint = CGPoint(
                x: screenPoint.x - screen.frame.minX, y: screen.frame.maxY - screenPoint.y)
            let expectedCocoa = CGRect(
                x: screen.frame.minX + info.frame.minX - display.frame.minX,
                y: screen.frame.minY + screen.frame.height
                    - (info.frame.minY - display.frame.minY + info.frame.height),
                width: info.frame.width, height: info.frame.height)
            let expected = view.convert(panel.convertFromScreen(expectedCocoa), from: nil).intersection(view.bounds)
            try check(abs(flippedLocalPoint.x - expectedLocalPoint.x) < 0.5
                && abs(flippedLocalPoint.y - expectedLocalPoint.y) < 0.5,
                "翻转视图局部点与 Cocoa 全局点转换不一致。")
            try check(view.hovered?.windowID == info.windowID,
                "真实鼠标事件未命中窗口 \(window.title)。")
            try check(view.selection == expected, "窗口 \(window.title) 的选框未与 SCWindow 对齐。")
            print("真实鼠标窗口命中", window.title, "SC", info.frame, "Cocoa事件", screenPoint,
                "面板事件", localPoint, "翻转视图局部点", flippedLocalPoint, "选框", view.selection)
        }
        try move(to: topWindow, info: top)
        try move(to: bottomWindow, info: bottom)
        // 验证窗口悬停态 P / O / ⌘C 直达路由、底部键位提示不溢出，以及无悬停/录屏态安全忽略。
        try check(session.hasHoveredWindow && session.canQuickWindowAction, "窗口悬停态未激活快捷直达状态。")
        let wideHint = CaptureBar(session: session, availableWidth: 960).shortcutHint
        let narrowBar = NSHostingView(rootView: CaptureBar(session: session, availableWidth: 616).fixedSize())
        try check(wideHint.contains("⌘C") && wideHint.contains("O") && wideHint.contains("P")
            && narrowBar.fittingSize.width <= 616, "窗口悬停态底部提示缺失或窄屏溢出。")
        func keyEv(_ code: Int, _ char: String, flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: UInt16(code))!
        }
        var hoverResults: [(CGWindowID?, ShotOptions)] = []
        func makeHoverSession(_ mode: Mode = .shot) -> (SelectionSession, SelectionView) {
            let s = SelectionSession(
                mode: mode, scope: .window, content: content, settings: settings, windowOrder: snapshot.order
            ) { picker, outcome in
                hoverResults.append((outcome.source?.window?.windowID, picker.shot))
            }
            let v = SelectionView(session: s, display: display, screen: screen)
            s.activate(v)
            return (s, v)
        }
        let (noHover, noHoverView) = makeHoverSession()
        defer { noHover.abandon() }
        noHoverView.hovered = nil
        for ev in [keyEv(kVK_ANSI_P, "p"), keyEv(kVK_ANSI_O, "o"), keyEv(kVK_ANSI_C, "c", flags: .command)] {
            noHoverView.keyDown(with: ev)
        }
        try check(hoverResults.isEmpty && !noHover.canQuickWindowAction, "无悬停窗口时应安全忽略 P / O / ⌘C。")
        let (recHover, recHoverView) = makeHoverSession(.video)
        defer { recHover.abandon() }
        recHoverView.hovered = top
        for ev in [keyEv(kVK_ANSI_P, "p"), keyEv(kVK_ANSI_O, "o"), keyEv(kVK_ANSI_C, "c", flags: .command)] {
            recHoverView.keyDown(with: ev)
        }
        try check(hoverResults.isEmpty && !recHover.canQuickWindowAction, "录屏窗口态应忽略 P / O / ⌘C。")
        let cases: [(NSEvent, SelectionCommand?, ScreenshotAction, String)] = [
            (keyEv(kVK_ANSI_P, "p"), .pin, settings.action, "P 置顶贴图"),
            (keyEv(kVK_ANSI_O, "o"), .text, settings.action, "O 文字识别"),
            (keyEv(kVK_ANSI_C, "c", flags: .command), nil, .clipboard, "⌘C 复制窗口"),
        ]
        for (ev, expectedCmd, expectedAction, label) in cases {
            hoverResults.removeAll()
            let (s, v) = makeHoverSession()
            v.hovered = top
            try check(s.hasHoveredWindow && s.canQuickWindowAction, label + " 悬停状态异常。")
            v.keyDown(with: ev)
            try check(hoverResults.count == 1 && hoverResults[0].0 == top.windowID
                && hoverResults[0].1.command == expectedCmd && hoverResults[0].1.action == expectedAction,
                "窗口悬停直达失败：" + label)
        }
        print("顶部和底部窗口真实 NSEvent 坐标回归与悬停直达动作通过")
    }

    @MainActor static func checkGeneral(_ input: CGImage, defaults: UserDefaults) throws {
        let prefs = ScreenshotSettings(defaults: defaults)
        let date = Date(timeIntervalSince1970: 1700000000.125)
        try check(prefs.rememberStyles && !prefs.hideDesktopIcons, "新偏好初始值错误。")
        try check(prefs.freezeScreen && prefs.captureSound, "截图冻结和提示音应默认开启。")
        try check(prefs.soundName == "Pop" && prefs.soundVolume == 1, "默认提示音或音量错误。")
        prefs.soundName = "Glass"
        prefs.soundVolume = 0.35
        prefs.freezeScreen = false
        prefs.captureSound = false
        let silent = ScreenshotSettings(defaults: defaults)
        try check(!silent.freezeScreen && !silent.captureSound, "截图冻结或提示音偏好丢失。")
        try check(silent.soundName == "Glass" && silent.soundVolume == 0.35, "关闭提示音后音效或音量丢失。")
        defaults.set("missing-sound", forKey: "captureSoundName")
        defaults.set(2.0, forKey: "captureSoundVolume")
        let fallback = ScreenshotSettings(defaults: defaults)
        try check(fallback.soundName == "Pop" && fallback.soundVolume == 1, "无效提示音设置未恢复。")
        guard let bitmap = Artwork.bitmap(80, 60, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { throw ShotError("测试画布创建失败。") }
        bitmap.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        bitmap.fill(CGRect(x: 8, y: 40, width: 20, height: 16))
        let frame = FrozenFrame(image: bitmap.makeImage()!, size: CGSize(width: 40, height: 30))
        let crop = try frame.cropped(to: CGRect(x: 4, y: 2, width: 10, height: 8))
        let color = NSBitmapImageRep(cgImage: crop).colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)
        try check(crop.width == 20 && crop.height == 16 && color?.redComponent == 1 && color?.alphaComponent == 1,
                  "冻结画面的裁切方向或倍率错误。")
        try check(SelectionSession.shouldPrepareDisplayFrames(scope: .area, freezes: true), "区域截图应准备冻结画面。")
        try check(SelectionSession.shouldPrepareDisplayFrames(scope: .window, freezes: true)
            && !SelectionSession.shouldPrepareDisplayFrames(scope: .window, freezes: false),
            "窗口截图应在交互面板出现前冻结整屏画面。")
        let freezeFlags = CaptureSource.screenshotFlags(shadow: true, transparent: false)
        try check(!freezeFlags.ignoreShadowsSingleWindow && freezeFlags.shouldBeOpaque,
                  "冻结屏幕必须保留阴影并输出不透明合成帧。")
        try check(prefs.windowShadow && prefs.windowClear, "窗口阴影或透明背景默认值错误。")
        prefs.windowShadow = false
        prefs.windowClear = false
        let windowPrefs = ScreenshotSettings(defaults: defaults)
        try check(!windowPrefs.windowShadow && !windowPrefs.windowClear, "窗口阴影或透明背景偏好未持久化。")
        prefs.windowShadow = true
        guard let shadowCanvas = Artwork.bitmap(60, 50) else { throw ShotError("阴影测试画布创建失败。") }
        shadowCanvas.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.4))
        shadowCanvas.fill(CGRect(x: 4, y: 14, width: 32, height: 24))
        shadowCanvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        shadowCanvas.fill(CGRect(x: 10, y: 20, width: 20, height: 12))
        let trimmed = CaptureSource.trimTransparent(shadowCanvas.makeImage()!)
        try check(trimmed.width == 32 && trimmed.height == 24, "窗口阴影透明边距裁切尺寸错误。")
        let flattened = CaptureSource.flattenOpaque(trimmed)
        let flatRep = NSBitmapImageRep(cgImage: flattened)
        let flatCorner = flatRep.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)
        try check(flattened.width == trimmed.width && flattened.height == trimmed.height && flatCorner?.alphaComponent == 1
            && (flatCorner?.redComponent ?? 1) < 0.8, "不透明窗口阴影合成白底失败。")
        prefs.hideDesktopIcons = true
        prefs.nameTemplate = "../测试:{类型}_{日期}_{时间}_{毫秒}"
        let name = prefs.fileName("动图", date: date)
        let english = CaptureName.template(prefs.nameTemplate, in: .english)
        try check(english == "../测试:{type}_{date}_{time}_{ms}", "模板转换修改了自定义内容。")
        try check(CaptureName.template(english, in: .chinese) == prefs.nameTemplate &&
                  CaptureName.render(english, kind: "动图", date: date) == name, "中英文模板结果不一致。")
        try check(name.hasPrefix("-测试-动图_") && name.hasSuffix("_125") && !name.contains("/"), "命名变量或路径过滤错误。")
        let long = CaptureName.render(String(repeating: "长名称", count: 100), kind: "截屏", date: date)
        try check(long.utf8.count <= 220 && !long.isEmpty, "文件名过长。")
        try check(CaptureName.render("...", kind: "录屏", date: date).hasPrefix("录屏 "), "空名称缺少回退。")
        let first = EditorModel(Artwork(input), name: "标注", settings: prefs) { _ in }
        let second = EditorModel(Artwork(input), name: "另一张", settings: prefs) { _ in }
        var arrow = Ink(.arrow)
        arrow.color = Ink.palette[3]
        arrow.width = 11
        first.sliderEditingChanged(true)
        first.updateInk(arrow, slider: true)
        try check(first.ink == arrow && second.ink == Ink(.arrow), "拖动时过早保存了样式。")
        first.sliderEditingChanged(false)
        try check(second.ink == arrow, "窗口间样式没有同步。")
        first.choose(.text)
        var style = Ink(.text)
        style.font = .kai
        style.fontSize = 32
        style.bold = false
        first.updateInk(style)
        let mark = Mark(tool: .text, a: .zero, b: .zero, ink: style, text: "示例")
        first.put(mark)
        let restored = ScreenshotSettings(defaults: defaults)
        try check(restored.hideDesktopIcons && restored.fileName("动图", date: date) == name, "命名或图标偏好丢失。")
        try check(
            restored.inks[DrawingTool.text.key] == style && restored.inks[DrawingTool.arrow.key] == arrow,
            "样式重启后丢失。")
        prefs.rememberStyles = false
        second.updateInk(Ink(.pen))
        try check(ScreenshotSettings(defaults: defaults).inks.isEmpty, "停用记忆后仍加载了样式。")
        prefs.rememberStyles = true
        try check(second.ink == arrow, "关闭记忆时覆盖了原来的样式。")
        prefs.resetStyles()
        try check(first.ink == style && first.newInk == Ink(.text), "重置后仍沿用旧标注的样式。")
        first.choose(.text)
        try check(
            first.ink == Ink(.text) && second.ink == Ink(.arrow) && first.edits.marks.last == mark, "重置影响了已有标注。")
        try check(ScreenshotSettings(defaults: defaults).inks.isEmpty, "样式重置未保存。")
        print("模板、桌面图标偏好和多窗口样式记忆、重置检查通过")
    }

    @MainActor static func checkSettings(_ input: CGImage, on screen: NSScreen) async throws {
        let suite = "modaShot.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let board = NSPasteboard.withUniqueName()
        defer {
            defaults.removePersistentDomain(forName: suite)
            board.releaseGlobally()
        }
        try checkGeneral(input, defaults: defaults)
        defaults.removePersistentDomain(forName: suite)
        let original = ScreenshotSettings(defaults: defaults)
        try check(original.action == .copyAndPreview && !original.instantShot && !original.onLeft && original.duration == 10,
            "默认截图与浮窗设置错误。")
        var workflows: Set<ScreenshotAction> = []
        for destination in [ScreenshotAction.Destination.preview, .editor, .stay] {
            for copy in [false, true] {
                for save in [false, true] {
                    let action = ScreenshotAction(destination: destination, copies: copy, saves: save)
                    guard action.valid else { continue }
                    original.action = action
                    let restored = ScreenshotSettings(defaults: defaults)
                    try check(restored.action == action && restored.choices.contains(action), "组合设置无法恢复。")
                    workflows.insert(action)
                }
            }
        }
        try check(workflows.count == 11 && Set(workflows.map(\.title)).count == 11, "组合数或名称异常。")
        defaults.removePersistentDomain(forName: suite)
        defaults.set(60, forKey: "videoFPS")
        defaults.set(1920, forKey: "videoSize")
        defaults.set(15, forKey: "gifFPS")
        defaults.set(640, forKey: "gifSize")
        defaults.set(true, forKey: "clicks")
        defaults.set(true, forKey: "systemAudio")
        defaults.set(true, forKey: "mic")
        let video = RecordingOptions(.video, defaults: defaults)
        try check(
            video.fps == 60 && video.maxEdge == 1920 && video.clicks && video.systemAudio && video.mic, "视频配置错误。")
        defaults.set(true, forKey: "hideCursor")
        let gif = RecordingOptions(.gif, defaults: defaults)
        try check(
            gif.fps == 15 && gif.maxEdge == 640 && !gif.cursor && !gif.clicks && !gif.systemAudio && !gif.mic,
            "GIF 配置错误。")
        defaults.set(true, forKey: "copyOnCapture")
        let studio = Studio(defaults: defaults)
        let prefs = studio.settings
        try check(prefs.action == .copyAndPreview, "旧版自动复制设置丢失。")
        let menu = NSMenu()
        studio.menuNeedsUpdate(menu)
        studio.showStart()
        studio.showStart()
        let starters = NSApp.windows.filter { $0 is StartWindow && $0.isVisible }
        try check(starters.count == 1, "启动窗口未显示或重复打开。")
        guard let helpMenu = menu.item(withTitle: tr("帮助"))?.submenu else {
            throw ShotError("菜单栏缺少帮助子菜单。")
        }
        try check(helpMenu.item(withTitle: tr("modaShot 官网")) != nil && helpMenu.item(withTitle: tr("GitHub 仓库")) != nil,
                  "菜单栏缺少官网或 GitHub 入口。")
        try await Task.sleep(for: .milliseconds(250))
        try Artwork.write(try await ownSource(starters[0]).screenshot(), to: url("start.png"))
        let updateIndex = helpMenu.indexOfItem(withTitle: tr("检测更新"))
        try check(updateIndex >= 0, "菜单栏缺少检测更新。")
        helpMenu.performActionForItem(at: updateIndex)
        try check(prefs.page == .updates && !starters[0].isVisible && NSApp.modalWindow == nil, "未进入应用内更新。")
        let center = UpdateCenter()
        var cancelled = false
        center.showDownloadInitiated { cancelled = true }
        center.showDownloadDidReceiveExpectedContentLength(100)
        center.showDownloadDidReceiveData(ofLength: 45)
        try check(center.progress == 0.45, "下载进度错误。")
        center.cancel()
        try check(cancelled && center.progress == nil && center.phase == .idle, "取消更新后状态异常。")
        prefs.page = .screenshot
        let settingsIndex = menu.indexOfItem(withTitle: tr("设置…"))
        try check(settingsIndex >= 0, "菜单栏没有设置入口。")
        menu.performActionForItem(at: settingsIndex)
        try check(NSApp.windows.contains { $0 is ModaSettingsWindow && $0.isVisible }, "设置菜单没有打开窗口。")
        studio.showSettings()
        try await Task.sleep(for: .milliseconds(450))
        let windows = NSApp.windows.compactMap { $0 as? ModaSettingsWindow }.filter(\.isVisible)
        guard windows.count == 1, let window = windows.first else { throw ShotError("设置窗口打开失败或重复打开。") }
        defer { if window.isVisible { window.close() } }
        let appMenu = NSApp.mainMenu?.items.first?.submenu
        try check(NSApp.activationPolicy() == .regular && appMenu?.title == "modaShot"
            && appMenu?.item(withTitle: tr("设置…"))?.keyEquivalent == ",", "设置窗口没有激活应用菜单。")
        try Artwork.write(try await ownSource(window).screenshot(), to: url("settings.png"))
        click(window, x: 34, fromTop: 185)
        try await Task.sleep(for: .milliseconds(450))
        try Artwork.write(try await ownSource(window).screenshot(), to: url("settings-custom.png"))
        studio.selectSettingsPage(.general)
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(window).screenshot(), to: url("general.png"))
        try await checkShortcuts(studio, window: window, defaults: defaults)
        let entry = Recent(media: .image(PhotoEntry(name: "截图设置", source: input, url: url("settings-source.png"))))
        func capture() {
            studio.presentScreenshot(entry, image: input, screen: screen, action: prefs.action, pasteboard: board)
        }
        guard let actions = menu.item(withTitle: tr("截图后"))?.submenu else { throw ShotError("缺少截图后菜单。") }
        actions.performActionForItem(at: actions.indexOfItem(withTitle: ScreenshotAction.clipboard.title))
        capture()
        try check(prefs.action == .clipboard && studio.preview == nil, "仅复制模式弹出了浮窗。")
        for _ in 0..<80 where board.data(forType: .png) == nil { try await Task.sleep(for: .milliseconds(30)) }
        guard let data = board.data(forType: .png), let image = NSBitmapImageRep(data: data) else {
            throw ShotError("剪贴板缺少截图。")
        }
        try check(image.pixelsWide == input.width && image.pixelsHigh == input.height, "复制的截图尺寸异常。")
        try Artwork.write(try await ownSource(window).screenshot(), to: url("settings-clipboard.png"))
        prefs.action = .preview
        prefs.duration = 3
        let count = board.changeCount
        capture()
        try await Task.sleep(for: .milliseconds(250))
        try check(
            studio.preview?.panel?.frame.maxX == screen.visibleFrame.maxX - 20 && board.changeCount == count,
            "仅浮窗模式写入剪贴板或右下角定位错误。")
        guard let first = studio.preview, let firstPanel = first.panel else { throw ShotError("缺少右下角浮窗。") }
        let exit = NSEvent.enterExitEvent(
            with: .mouseExited, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: firstPanel.windowNumber,
            context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)!
        first.mouseExited(exit)
        try await Task.sleep(for: .milliseconds(3300))
        try check(studio.preview == nil && !firstPanel.isVisible, "3 秒自动关闭失败。")
        prefs.onLeft = true
        prefs.duration = 0
        prefs.alwaysShowTools = true
        prefs.dismissAfterAction = true
        prefs.instantShot = false
        prefs.includeCursor = true
        prefs.action = .copyAndPreview
        capture()
        for _ in 0..<80 where studio.preview?.notice == nil { try await Task.sleep(for: .milliseconds(30)) }
        guard let card = studio.preview, let panel = card.panel else { throw ShotError("自动复制意外关闭了浮窗。") }
        try check(
            card.notice == .copied && panel.frame.minX == screen.visibleFrame.minX + 20 && card.alwaysShowTools,
            "组合模式、左下角定位或常显按钮异常。")
        let restored = ScreenshotSettings(defaults: defaults)
        try check(
            restored.action == .copyAndPreview && restored.onLeft && restored.duration == 0
                && restored.alwaysShowTools && restored.dismissAfterAction && !restored.instantShot
                && restored.includeCursor,
            "设置未持久化。")
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(window).screenshot(), to: url("settings-left.png"))
        card.mouseExited(exit)
        try await Task.sleep(for: .milliseconds(3300))
        try check(panel.isVisible && card.notice == nil, "切换到从不关闭后仍在使用先前的计时。")
        card.action(copy: true, pasteboard: board)
        for _ in 0..<80 where card.working { try await Task.sleep(for: .milliseconds(30)) }
        try check(studio.preview == nil && !panel.isVisible, "手动复制没有关闭浮窗。")
        let folder = url(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        prefs.folder = folder
        let store = ShotStore(directory: folder.appendingPathComponent("history"))
        let originalURL = folder.appendingPathComponent("sample.png")
        try Artwork.write(input, to: originalURL)
        var limits = OutputPreferences()
        limits.days = 1
        limits.count = 1
        for i in 1...2 {
            let shot = SavedShot(
                id: UUID(), name: String(i), date: Date().addingTimeInterval(Double(i)),
                size: CGSize(width: input.width, height: input.height), scale: 2, bytes: 100)
            try store.retain(shot, source: originalURL, limits: limits)
        }
        let restoredStore = ShotStore(directory: store.directory)
        try restoredStore.load()
        try check(restoredStore.shots.map(\.name) == ["2"], "历史重载或数量限制失败。")
        try restoredStore.prune(limits, now: Date().addingTimeInterval(90000))
        try check(
            restoredStore.shots.isEmpty && FileManager.default.fileExists(atPath: originalURL.path), "历史过期清理失败。")
        prefs.output.saveAtOne = true
        prefs.output.days = 7
        studio.selectSettingsPage(.output)
        try await Task.sleep(for: .milliseconds(300))
        try Artwork.write(try await ownSource(window).screenshot(), to: url("output.png"))
        prefs.action = .preview
        if case .image(let photo) = entry.media { photo.scale = 2 }
        capture()
        capture()
        try check(
            studio.previews.count == 2
                && studio.previews[0].panel!.frame.minY > studio.previews[1].panel!.frame.maxY, "堆叠浮窗重叠。")
        let provider = studio.preview!.dragProvider()
        let dragged: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? ShotError("拖出失败。"))
                }
            }
        }
        try check(
            NSBitmapImageRep(data: dragged)?.pixelsWide == Int((CGFloat(input.width) / 2).rounded()), "1× 拖出尺寸错误。")
        studio.preview?.close()
        try check(studio.preview?.panel?.frame.minY == screen.visibleFrame.minY + 20, "浮窗没有补位。")
        studio.closePreviews()
        if case .image(let photo) = entry.media { photo.scale = 1 }
        prefs.output = OutputPreferences()
        prefs.workflows[Shortcut.quickCopy.rawValue] = .annotate
        try check(ScreenshotSettings(defaults: defaults).workflow(.quickCopy) == .annotate, "快捷键工作流丢失。")
        print("历史保留、堆叠浮窗、1× 拖出和快捷键工作流通过")
        prefs.action = ScreenshotAction(destination: .stay, copies: true, saves: true)
        let custom = ScreenshotSettings(defaults: defaults)
        try check(custom.action == prefs.action && custom.folder.path == folder.path, "组合动作或保存目录丢失。")
        let oldCount = board.changeCount
        capture()
        capture()
        for _ in 0..<100 {
            if try FileManager.default.contentsOfDirectory(atPath: folder.path).filter({ $0.hasPrefix(entry.name) })
                .count == 2,
                board.changeCount != oldCount
            {
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try check(
            files.contains("截图设置.png") && files.contains("截图设置 (2).png") && studio.preview == nil
                && board.changeCount != oldCount, "连续保存异常，文件 \(files)，剪贴板变化 \(board.changeCount - oldCount)。")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for width in 32...47 {
                let part = input.cropping(to: CGRect(x: 0, y: 0, width: width, height: 32))!
                group.addTask {
                    try await ImageActions.autoSave(part, name: "并发截图", folder: folder, type: .png)
                }
            }
            try await group.waitForAll()
        }
        let batch = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("并发截图") }
        let widths = try batch.map { try Artwork.load($0).width }.sorted()
        try check(widths == Array(32...47), "并发保存时图片被覆盖。")
        print("11 种组合持久化、16 张同名图片并发保存通过")
        prefs.action = .annotate
        try check(ScreenshotSettings(defaults: defaults).custom == custom.action, "切换预设后自定义组合丢失。")
        prefs.firstTool = .mosaic
        prefs.format = .jpeg
        let saved = ScreenshotSettings(defaults: defaults)
        try check(saved.firstTool == .mosaic && saved.format == .jpeg, "标注与保存偏好未保存。")
        try check(PreviewCard(entry, image: input, settings: saved).saveType == .jpeg, "浮窗保存格式错误。")
        prefs.action = ScreenshotAction(destination: .editor, saves: true)
        capture()
        let jpeg = folder.appendingPathComponent(entry.name).appendingPathExtension(
            UTType.jpeg.preferredFilenameExtension!)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: jpeg.path) { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        let archive = try Artwork.load(jpeg)
        try check(archive.width == input.width && archive.height == input.height, "标注前原图未保存。")
        try await Task.sleep(for: .milliseconds(350))
        guard
            let editor = NSApp.windows.compactMap({ $0 as? MainWindow }).first(where: { $0.recentID == entry.id }),
            studio.preview == nil
        else { throw ShotError("截图后直接标注失败。") }
        try check(editor.editor?.tool == .mosaic && editor.editor?.format == .jpeg, "打开标注没有使用偏好设置。")
        if let model = editor.editor {
            try check(studio.updateBlocker == nil, "无改动时阻止了更新。")
            model.put(Mark(tool: .rect, a: .zero, b: CGPoint(x: 80, y: 80), ink: Ink(.rect)))
            try check(studio.updateBlocker != nil, "更新可能中断未保存的标注。")
            model.undo()
            try check(studio.updateBlocker == nil, "撤销后仍阻止更新。")
        }
        editor.close()
        try check(NSApp.activationPolicy() == .regular, "设置窗口仍在时提前退出了前台模式。")
        window.close()
        try await Task.sleep(for: .milliseconds(100))
        try check(NSApp.activationPolicy() == .accessory, "最后一个主窗口关闭后未回到菜单栏。")
        print("截图设置、菜单、偏好迁移、剪贴板及标注检查通过")
    }

    @MainActor static func checkPreview(_ input: CGImage, on screen: NSScreen) async throws {
        let samples = [
            ("preview", input),
            ("portrait", input.cropping(to: CGRect(x: 1040, y: 0, width: 424, height: 887))!),
            ("strip", input.cropping(to: CGRect(x: 0, y: 360, width: 1774, height: 155))!),
        ]
        for (name, image) in samples {
            let entry = PhotoEntry(name: "样片", source: image, url: url(name + ".png"))
            let card = PreviewCard(Recent(media: .image(entry)), image: image, settings: Studio.shared.settings)
            card.show(screen)
            defer { card.close() }
            guard let panel = card.panel, let view = panel.contentView,
                let area = view.trackingAreas.first(where: { $0.owner === card })
            else { throw ShotError("缺少截图浮窗或指针跟踪区域。") }
            try check(
                area.options.contains(.activeAlways) && panel.styleMask.contains(.nonactivatingPanel),
                "浮窗须在后台响应指针。")
            try check(screen.visibleFrame.contains(panel.frame) && panel.frame.size == card.size, "浮窗位置或尺寸异常。")
            for inside in [false, true] {
                let type: NSEvent.EventType = inside ? .mouseEntered : .mouseExited
                let event = NSEvent.enterExitEvent(
                    with: type, location: view.bounds.center, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, trackingNumber: 0, userData: nil)!
                if inside { card.mouseEntered(event) } else { card.mouseExited(event) }
                try await Task.sleep(for: .milliseconds(280))
                try check(card.hovering == inside && panel.frame.size == card.size, "浮窗悬停状态异常。")
                let sample = try await ownSource(panel).screenshot()
                try check(
                    sample.width >= Int(card.size.width) && sample.height >= Int(card.size.height),
                    "截图浮窗尚未完成渲染。")
                try Artwork.write(sample, to: url(name + (inside ? "-hover" : "") + ".png"))
            }
            let closePoint = CGPoint(x: 22, y: panel.frame.height - 22)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let click = NSEvent.mouseEvent(
                    with: type, location: closePoint, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
                panel.sendEvent(click)
            }
            try await Task.sleep(for: .milliseconds(100))
            try check(card.panel == nil && !panel.isVisible, "点按浮窗关闭按钮失败。")
            print("浮窗", name, card.size)
        }
    }
    @MainActor static func checkPopup(over window: NSWindow) async throws {
        let popup = NSPanel(contentRect: CGRect(x: window.frame.midX, y: window.frame.midY, width: 125, height: 80),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        popup.level = .popUpMenu
        popup.isReleasedWhenClosed = false
        popup.animationBehavior = .none
        popup.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)
        popup.orderFrontRegardless()
        defer { popup.close() }
        let snapshot = try await WindowFixtureSnapshot([window, popup])
        let content = snapshot.content
        let candidates = SelectionSession.orderedWindows(content, order: snapshot.order)
        guard let top = candidates.first(where: { $0.windowID == popup.windowNumber }),
            let base = candidates.first(where: { $0.windowID == window.windowNumber }) else {
            throw ShotError("缺少测试弹窗或底层窗口。")
        }
        let point = CGPoint(x: top.frame.midX, y: top.frame.midY)
        let picker = SelectionSession(mode: .shot, scope: .window, content: content,
            settings: Studio.shared.settings, windowOrder: snapshot.order) { _, _ in }
        defer { picker.abandon() }
        try check(picker.window(at: point)?.windowID == top.windowID, "本应用弹窗被窗口截图跳过。")
        let cocoaPoint = CGPoint(x: popup.frame.midX, y: popup.frame.midY)
        try check(picker.window(atNSPoint: cocoaPoint)?.windowID == top.windowID, "Cocoa 鼠标坐标未命中顶层弹窗。")
        if CGPreflightScreenCaptureAccess(), let display = content.displays.first(where: { $0.frame.contains(point) }) {
            let sample = CGRect(x: point.x - display.frame.minX - 8, y: point.y - display.frame.minY - 8,
                width: 16, height: 16)
            let filter = picker.displayFilter(display)
            let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
            let displaySource: CaptureSource
            if locked, #available(macOS 15.2, *) {
                // 锁屏层覆盖整个显示器。先验证系统过滤器，再单独取测试窗口的像素。
                try check(filter.includedWindows.contains { $0.windowID == top.windowID }, "系统过滤器未包含测试弹窗。")
                displaySource = CaptureSource(filter: SCContentFilter(display: display, including: [top]), region: sample)
            } else {
                displaySource = CaptureSource(filter: filter, region: sample)
            }
            let pixels = try await displaySource.screenshot()
            guard let color = NSBitmapImageRep(cgImage: pixels).colorAt(x: pixels.width / 2, y: pixels.height / 2)?
                .usingColorSpace(.sRGB) else { throw ShotError("无法读取弹窗像素。") }
            try check(color.blueComponent > 0.75 && color.redComponent < 0.3,
                "区域与全屏截图的过滤器遗漏本应用弹窗。")
            print(locked ? "锁屏中，已核对过滤器与独立弹窗像素，整屏合成待解锁复验" : "显示器过滤器保留了测试弹窗像素")
        }
        picker.mode = .video
        try check(picker.window(at: point) == nil, "录制窗口不应包含自己的浮层或编辑器。")
        try check(base.frame.contains(point) && candidates.first(where: { $0.frame.contains(point) }) === top,
                  "窗口选择未命中顶层弹窗。")
        var source = try await ownSource(popup)
        let shot = ShotOptions(action: .preview, includeCursor: false, hideDesktopIcons: false, windowShadow: false)
        let frame = SelectionSession.freezeWindow(top, shot: shot)
        guard let frozen = await frame.task.value else { throw ShotError("冻结弹窗失败。") }
        try check(
            frozen.width <= Int(popup.frame.width * 3) && frozen.height <= Int(popup.frame.height * 3),
            "独立窗口冻结不应退化为整屏透明画布。")
        var shadowShot = shot
        shadowShot.windowShadow = true
        guard let shadowFrame = await SelectionSession.freezeWindow(top, shot: shadowShot).task.value else {
            throw ShotError("冻结窗口阴影失败。")
        }
        try check(shadowFrame.width > frozen.width && shadowFrame.height > frozen.height,
            "窗口阴影开关没有改变原生阴影画布边缘。")
        let transparentCorner = NSBitmapImageRep(cgImage: shadowFrame)
            .colorAt(x: 0, y: 0)?.alphaComponent ?? 1
        try check(transparentCorner < 1, "透明窗口阴影导出丢失边缘 alpha。")
        source.frozen = FrozenFrame(image: frozen, size: popup.frame.size)
        let frozenFirst = try await source.screenshot()
        try check(frozenFirst === frozen, "窗口仍存在时确认重新采样了晚于触发的画面。")
        source.frozen = nil
        source.windowFrame = frame
        popup.orderOut(nil)
        let result = try await source.screenshot()
        try check(result === frozen, "弹窗消失后未使用冻结画面。")
        source.windowFrame = nil
        source.frozen = FrozenFrame(image: frozen, size: popup.frame.size)
        source.windowBounds = CGRect(x: 10, y: 10, width: 25, height: 20)
        let fallback = try await source.screenshot()
        try check(fallback.width == frozen.width / 5 && fallback.height == frozen.height / 4,
                  "切换到窗口截图后，弹窗区域裁切错误。")
        print("弹窗层级和冻结取图通过")
    }

    @MainActor static func checkCaptureSounds() async throws {
        let suite = "modaShot.sounds." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let root = url(suite)
        let folder = root.appendingPathComponent("Sounds")
        let manager = FileManager.default
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: root)
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let prefs = ScreenshotSettings(defaults: defaults, soundDirectory: folder)
        for preset in CaptureTone.builtIn {
            let path = URL(fileURLWithPath: "Resources/Sounds").appendingPathComponent(preset.url.lastPathComponent)
            let player = try AVAudioPlayer(contentsOf: path)
            try check(player.duration > 0 && player.duration < 1, "预置音效无法解码或过长。")
        }
        let source = root.appendingPathComponent("自定义.wav")
        try manager.copyItem(at: URL(fileURLWithPath: "Resources/Sounds/Tap.wav"), to: source)
        try await prefs.importSound(source)
        let first = prefs.soundName
        try await prefs.importSound(source)
        try check(prefs.customSounds.count == 2 && prefs.soundName != first, "同名音效被覆盖。")
        try prefs.removeSound()
        try check(manager.fileExists(atPath: source.path) && prefs.soundName == "Pop", "移除音效影响了原文件。")
        prefs.soundName = first
        try Data("损坏的音频".utf8).write(to: source)
        let accepted: Void? = try? await prefs.importSound(source)
        try check(accepted == nil && prefs.soundName == first, "损坏的提示音改变了当前选择。")
        try manager.removeItem(at: source)
        let restored = ScreenshotSettings(defaults: defaults, soundDirectory: folder)
        guard let sound = restored.selectedSound, sound.id == first, restored.customSounds.count == 1 else {
            throw ShotError("重启后自定义提示音未恢复。")
        }
        let player = try AVAudioPlayer(contentsOf: sound.url)
        try check(player.duration > 0, "移动原文件后音效不可用。")
        print("音效预设、导入、重名、移除、损坏文件和重启恢复通过")
    }

    @MainActor static func checkRecordingPreview(_ clip: Clip, screen: NSScreen, gif: URL) async throws {
        let studio = Studio.shared
        let manager = FileManager.default
        let board = NSPasteboard.withUniqueName()
        try manager.createDirectory(at: studio.sessionURL, withIntermediateDirectories: true)
        defer {
            studio.closePreviews()
            board.releaseGlobally()
            try? manager.removeItem(at: studio.sessionURL)
        }
        let entry = Recent(media: .recording(clip))
        studio.presentRecording(entry, screen: screen)
        guard let card = studio.clipPreview, let panel = card.panel else { throw ShotError("没有录制浮窗。") }
        let model = card.model
        for _ in 0..<80 where model.thumbnails.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        try check(model.thumbnails.count == 1 && model.player.currentItem == nil, "浮窗预先启动了播放器或加载了完整时间轴。")
        try Artwork.write(try await ownSource(panel).screenshot(), to: url("recording-preview.png"))
        model.play()
        try await Task.sleep(for: .milliseconds(450))
        model.pause()
        try check(model.position > 0, "录制浮窗无法播放。")
        model.start = 0.15
        model.end = min(1.1, model.duration - 0.1)
        model.format = .gif
        model.export(copy: true, pasteboard: board)
        for _ in 0..<200 where model.progress != nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let copied = (board.readObjects(forClasses: [NSURL.self]) as? [URL])?.first,
            let gifSource = CGImageSourceCreateWithURL(copied as CFURL, nil) else { throw ShotError("录制浮窗没有复制文件。" + model.note) }
        let expectedFrames = Int(((model.end - model.start) * Double(model.transfer.clip.fps)).rounded())
        try check(copied.pathExtension == "gif" && CGImageSourceGetCount(gifSource) == expectedFrames,
            "录制复制没有遵循格式或裁剪范围。")
        model.format = .video
        let provider = model.transfer.dragProvider()
        let output = url("dragged.mp4")
        try? manager.removeItem(at: output)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.mpeg4Movie.identifier) { file, error in
                do {
                    guard let file else { throw error ?? ShotError("拖出 MP4 失败。") }
                    try FileManager.default.copyItem(at: file, to: output)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
        let time = try await AVURLAsset(url: output).load(.duration).seconds
        try check(abs(time - (model.end - model.start)) < 0.15, "拖出的 MP4 裁剪范围有误。")
        card.close()
        let imported = try await MovieImport.open(gif, in: studio.sessionURL)
        let movie = imported.converted(to: .video)
        let converted = url("converted.mp4")
        let seconds = try await imported.asset().load(.duration).seconds
        try await MediaExport.export(movie, from: 0, to: seconds, url: converted) { _ in }
        let fromMovie = try await MovieImport.open(converted, in: studio.sessionURL)
        let back = fromMovie.converted(to: .gif)
        try await MediaExport.export(back, from: 0, to: seconds, url: url("converted.gif")) { _ in }
        try check(seconds > 0 && movie.mode == .video && back.mode == .gif && back.gifMaxEdge != nil,
            "现有 GIF 和 MP4 未正确互转。")
        print("录制浮窗按需播放、剪贴板 GIF、拖出 MP4、裁剪范围与独立文件互转通过")
    }

    @MainActor static func run() async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try checkLanguage()
        if !arguments.contains("--ci") {
            if arguments.contains("--scroll") {
                try await checkScrollOverlay(live: true)
                for axis in ScrollAxis.allCases {
                    let full = try page(axis)
                    try await liveScroll(axis, page: full)
                }
                return
            }
            try await checkSelectionReview()
            if arguments.contains("--selection") { return }
        }
        try await checkCaptureSounds()
        NSApp.applicationIconImage = NSImage(contentsOfFile: "Resources/modaShot.png")
        let icon = Studio.shared.statusIcon()
        guard let iconData = icon.tiffRepresentation, let bitmap = NSBitmapImageRep(data: iconData),
            let template = bitmap.cgImage
        else { throw ShotError("菜单栏图标无法渲染。") }
        try Artwork.write(template, to: url("template.png"))
        let input = try Artwork.load(URL(fileURLWithPath: "Resources/Lago.jpg"))
        try await checkDelivery(input)
        try await checkProfessionalTools()
        try await checkDrafts(input)
        try await checkReliability()
        if arguments.contains("--ci") {
            let suite = "modaShot.ci." + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            try checkGeneral(input, defaults: defaults)
            try await professionalChecks(live: false)
            return
        }
        guard let display = NSScreen.main else { throw ShotError("没有测试显示器。") }
        try await professionalChecks()
        try await checkSettings(input, on: display)
        try await checkDeliveryWindows(input, screen: display)
        try await checkPrivacyWindows(on: display)
        let art = Artwork(input, sample: true)
        let model = EditorModel(art, name: "示例 · 布莱埃斯湖", sample: true) { _ in }
        let frame = CGRect(x: 100, y: 120, width: 1220, height: 736)
        let win = MainWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: EditorView(model: model))
        host.sizingOptions = []
        win.contentView = host
        win.editor = model
        win.configureToolbar()
        win.setFrame(frame, display: true)
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(450))
        let rendered = try await Task.detached { try art.render() }.value
        try check(input.width == 1774 && input.height == 887 && rendered.width == input.width, "图片尺寸异常")
        try Artwork.write(rendered, to: url("render.png"))
        for tool in DrawingTool.allCases where ![.crop, .select].contains(tool) {
            var item = Mark(tool: tool, a: CGPoint(x: 200, y: 200), b: CGPoint(x: 370, y: 300), ink: Ink(tool))
            item.text = "1"
            model.put(item)
            _ = try model.artwork.render()
            model.undo()
            try check(model.edits == art.edits, "撤销后画布变化")
        }
        let moved = BoxDrag(
            CGPoint(x: 110, y: 110), selection: CGRect(x: 80, y: 80, width: 60, height: 60), radius: 6
        ).updated(CGPoint(x: 450, y: 600), in: frame)
        try check(moved.origin.x == 420, "移动选区错误")
        model.cropping = CGRect(x: 50, y: 60, width: 701, height: 461)
        model.applyCrop()
        let cropped = try model.artwork.render()
        try check(cropped.width == 701 && cropped.height == 461, "裁剪错误")
        model.undo()
        model.choose(.arrow)
        model.selection = 2
        let pixels = CaptureSource.pixels(CGSize(width: 1843, height: 1322), scale: 2, limit: 960)
        try check(pixels.0 == 960 && pixels.1 % 2 == 0, "录制尺寸错误")
        try await Task.sleep(for: .milliseconds(300))
        guard let canvas = model.canvas else { throw ShotError("缺少编辑画布。") }
        func pointer(_ kind: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
            let point = canvas.convert(CGPoint(x: x, y: y), to: nil)
            let event = NSEvent.mouseEvent(
                with: kind, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            win.sendEvent(event)
        }
        model.choose(.rect)
        pointer(.leftMouseDown, 240, 240)
        pointer(.leftMouseDragged, 510, 380)
        pointer(.leftMouseUp, 510, 380)
        try check(model.edits.marks.count == 4 && model.edits.marks.last?.tool == .rect, "窗口鼠标拖动未创建矩形。")
        model.undo()
        model.choose(.text)
        try await Task.sleep(for: .milliseconds(110))
        pointer(.leftMouseDown, 210, 260)
        pointer(.leftMouseUp, 210, 260)
        guard let field = canvas.subviews.compactMap({ $0 as? NSTextField }).first else {
            throw ShotError("没有进入文字编辑。")
        }
        if let editor = field.currentEditor() { editor.string = "字幕" } else { field.stringValue = "字幕" }
        canvas.finishEditing()
        try check(model.edits.marks.last?.text == "字幕", "文字标注丢失。")
        model.undo()
        model.choose(.arrow)
        model.selection = 2
        try await Task.sleep(for: .milliseconds(200))
        let source = try await ownSource(win)
        try await checkPopup(over: win)
        let opaque = try await source.screenshot(shadow: true, transparent: false)
        try check(opaque.width > 0 && opaque.height > 0, "带阴影的窗口截图失败。")
        let plain = try await source.screenshot(shadow: false, transparent: true)
        let screenshot = try await source.screenshot(shadow: true, transparent: true)
        let plainData = plain.dataProvider?.data as Data?
        let shadowData = screenshot.dataProvider?.data as Data?
        try check(plainData != shadowData, "窗口阴影设置没有改变截图内容。")
        try check(screenshot.width > plain.width && screenshot.height > plain.height,
            "开启窗口阴影后应扩展画布尺寸，而非压缩窗口内容。")
        try check(opaque.width == screenshot.width && opaque.height == screenshot.height,
            "不透明窗口阴影尺寸与透明背景不一致。")
        let opaqueRep = NSBitmapImageRep(cgImage: opaque)
        let opaqueRight = opaqueRep.colorAt(x: opaque.width - 1, y: opaque.height / 2)?.usingColorSpace(.sRGB)
        let opaqueBottom = opaqueRep.colorAt(x: opaque.width / 2, y: opaque.height - 1)?.usingColorSpace(.sRGB)
        try check(opaqueRight?.alphaComponent == 1 && opaqueBottom?.alphaComponent == 1,
            "不透明窗口阴影边缘出现透明留白。")
        let legacyShadow = try await source.legacyWindowShadowScreenshot(includeCursor: false)
        try check(legacyShadow.width > plain.width && legacyShadow.height > plain.height,
            "兼容模式窗口阴影未正确保留阴影区域。")
        if #available(macOS 26.0, *) {
            guard let nativeShadow = try await source.nativeWindowShadowScreenshot(includeCursor: false) else {
                throw ShotError("macOS 26+ 动态调用窗口阴影接口失败。")
            }
            try check(nativeShadow.width == screenshot.width && nativeShadow.height == screenshot.height,
                "macOS 26+ 动态窗口阴影尺寸与预期不一致。")
        }
        let ownShareable = try await SCShareableContent.currentProcess
        if let ownWindow = ownShareable.windows.first(where: { $0.windowID == win.windowNumber }) {
            let selectionSource = CaptureSource(
                filter: source.filter, region: nil,
                windowFrame: FrozenWindow(id: ownWindow.windowID, bounds: ownWindow.frame, scale: source.screenshotScale,
                    shadow: false, task: Task { plain }), window: ownWindow)
            let fromSelection = try await selectionSource.screenshot(shadow: true, transparent: true)
            try check(fromSelection.width == screenshot.width && fromSelection.height == screenshot.height,
                "选区窗口入口未按最新阴影选项重新采样。")
        }
        try Artwork.write(screenshot, to: url("editor.png"))
        print("窗口截图", screenshot.width, screenshot.height, "窗口有焦点", win.isKeyWindow)
        let menus = win.toolbar?.items.compactMap { ($0 as? NSMenuToolbarItem)?.menu } ?? []
        try check(menus.count == 5, "截图、历史、复制或格式菜单缺失。")
        for menu in menus {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            try check(menu.items.count >= 3, "工具栏菜单为空。")
        }
        guard let formats = menus.first(where: { $0.identifier?.rawValue == "saveImage" }) else {
            throw ShotError("缺少图片保存菜单。")
        }
        formats.performActionForItem(at: 2)
        let jpeg = UTType.jpeg.preferredFilenameExtension?.uppercased() ?? "JPEG"
        try check(model.format == .jpeg && win.subtitle.hasSuffix(jpeg), "窗口的保存格式没有更新。")
        formats.performActionForItem(at: 1)
        try check(model.format == .png, "切回 PNG 失败。")
        try check(!formats.items.contains(where: { $0.title == tr("生成 Markdown 问题报告…") }),
                  "保存菜单不应再包含生成 Markdown 问题报告入口。")
        model.reporting = true
        try await Task.sleep(for: .milliseconds(400))
        guard let report = win.attachedSheet else { throw ShotError("问题报告面板未弹出。") }
        try Artwork.write(try await ownSource(report).screenshot(), to: url("report.png"))
        model.reporting = false
        try await Task.sleep(for: .milliseconds(380))
        model.choose(.measure)
        pointer(.leftMouseDown, 240, 240)
        pointer(.leftMouseDragged, 510, 241)
        pointer(.leftMouseUp, 510, 241)
        try check(model.edits.marks.last?.a.y == model.edits.marks.last?.b.y, "间距测量未吸附到水平线。")
        model.choose(.magnify)
        pointer(.leftMouseDown, 570, 230)
        pointer(.leftMouseDragged, 830, 390)
        pointer(.leftMouseUp, 830, 390)
        try await Task.sleep(for: .milliseconds(280))
        try Artwork.write(try await source.screenshot(), to: url("detail-marks.png"))
        model.undo()
        model.undo()
        try check(model.edits == art.edits, "新标注撤销未还原原图。")
        model.choose(.arrow)
        let regular = win.frame
        let originalWidth = canvas.bounds.width
        model.inspectorVisible = true
        for _ in 0..<50 where canvas.bounds.width >= originalWidth {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(280))
        try check(canvas.bounds.width < originalWidth, "面板挡住画布。")
        try Artwork.write(try await source.screenshot(), to: url("inspector.png"))
        model.choose(.text)
        try await Task.sleep(for: .milliseconds(300))
        try Artwork.write(try await source.screenshot(), to: url("font-inspector.png"))
        model.background = true
        win.setFrame(CGRect(origin: regular.origin, size: CGSize(width: 900, height: 540)), display: true)
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(win).screenshot(), to: url("compact.png"))
        win.setFrame(regular, display: true)
        model.background = false
        model.inspectorVisible = false
        try await Task.sleep(for: .milliseconds(450))
        try check(canvas.bounds.width == originalWidth, "关闭面板后画布宽度没有恢复。")
        model.choose(.crop)
        pointer(.leftMouseDown, 165, 88)
        pointer(.leftMouseDragged, 1080, 558)
        pointer(.leftMouseUp, 1080, 558)
        try await Task.sleep(for: .milliseconds(260))
        try check(model.cropping != nil && canvas.bounds.width == originalWidth, "选择裁剪区域时画布发生了移动。")
        try Artwork.write(try await source.screenshot(), to: url("crop.png"))
        model.choose(.arrow)
        model.selection = 2
        var options = RecordingOptions(.video, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        options.cursor = false
        let imageSize = CGSize(
            width: model.scale * model.edits.output.width, height: model.scale * model.edits.output.height)
        let center = canvas.convert(canvas.bounds.center, to: nil)
        let region = CGRect(
            x: center.x - imageSize.width / 2, y: win.frame.height - center.y - imageSize.height / 2,
            width: imageSize.width, height: imageSize.height
        ).insetBy(dx: 5, dy: 5).integral
        let scene = CaptureSource(filter: source.filter, region: region)
        var segments: [URL] = []
        for i in 0..<2 {
            let segment = CaptureSegment(directory: dir)
            try await segment.begin(source: scene, options: options)
            for j in 0..<8 {
                var ink = model.ink
                ink.color = Ink.palette[(i * 3 + j) % 8]
                model.updateInk(ink)
                try await Task.sleep(for: .milliseconds(115))
            }
            let part = try await segment.end()
            segments.append(part)
            print("片段", i, part.lastPathComponent)
        }
        try await checkRecovery(segments)
        let clip = Clip(files: segments, mode: .video, fps: 30, name: "窗口录制")
        let asset = try await clip.asset()
        let duration = try await asset.load(.duration).seconds
        try check(duration > 1.0, "拼接时长不足")
        let trimmed = duration - 0.25
        try await MediaExport.export(clip, from: 0.1, to: trimmed, url: url("trim.mp4")) { _ in }
        try await MediaExport.export(clip, from: 0, to: duration, url: url("whole.mp4")) { _ in }
        let gif = Clip(files: segments, mode: .gif, fps: 12, name: "录制动图")
        try await MediaExport.export(gif, from: 0.1, to: trimmed, url: url("clip.gif")) { _ in }
        guard let data = CGImageSourceCreateWithURL(url("clip.gif") as CFURL, nil) else {
            throw ShotError("GIF 无法打开。")
        }
        try check(CGImageSourceGetCount(data) == Int(((trimmed - 0.1) * 12).rounded()), "GIF 帧数不正确")
        let sizeLimit = try ExportSize.bytes(url("clip.gif")) / 2
        let limitedGIF = url("limited.gif")
        try await MediaExport.export(gif, from: 0.1, to: trimmed, url: limitedGIF, byteLimit: sizeLimit) { _ in }
        try check(try ExportSize.bytes(limitedGIF) <= sizeLimit, "GIF 超过目标大小。")
        guard let capped = CGImageSourceCreateWithURL(limitedGIF as CFURL, nil) else { throw ShotError("压缩 GIF 无法打开。") }
        try check(CGImageSourceGetCount(capped) == CGImageSourceGetCount(data), "压缩 GIF 丢帧。")
        let video = url("limited.mp4")
        try await MediaExport.export(clip, from: 0.1, to: trimmed, url: video, byteLimit: 5_000_000) { _ in }
        let recordedDuration = try await AVURLAsset(url: video).load(.duration).seconds
        try check(try ExportSize.bytes(video) <= 5_000_000 && abs(recordedDuration - (trimmed - 0.1)) < 0.15,
            "压缩视频超出限制或被截断。")
        print("录制时长", duration, "GIF 帧数", CGImageSourceGetCount(data))
        try await checkRecordingPreview(clip, screen: display, gif: url("clip.gif"))
        let cm = ClipModel(clip)
        let clipView = NSHostingView(rootView: ClipView(model: cm))
        clipView.sizingOptions = []
        win.contentView = clipView
        win.editor = nil
        win.clip = cm
        win.configureToolbar()
        cm.prepare()
        try await Task.sleep(for: .milliseconds(1000))
        cm.play()
        try await Task.sleep(for: .milliseconds(420))
        cm.pause()
        cm.start = 0.18
        cm.end = trimmed
        try await Task.sleep(for: .milliseconds(260))
        try Artwork.write(try await source.screenshot(), to: url("clip-window.png"))
        try check(cm.thumbnails.count > 0 && cm.position > 0, "时间轴没有画面或播放失败")
        cm.close()
        win.toolbar = nil
        win.toolbarUpdates.removeAll()
        win.styleMask = [.borderless]
        win.setFrame(regular, display: true)
        win.clip = nil
        let shared = try await SCShareableContent.currentProcess
        if let display = shared.displays.first(where: { $0.displayID == win.screen?.displayID }),
            let screen = win.screen
        {
            let prefs = ScreenshotSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
            let picker = SelectionSession(mode: .video, scope: .area, content: shared, settings: prefs) {
                _, _ in
            }
            try check(!picker.freezes, "录制应使用实时画面。")
            picker.mode = .shot
            try check(picker.freezes, "普通截图应冻结。")
            picker.delay = 3
            try check(!picker.freezes, "倒计时应在结束时取帧。")
            picker.delay = 0
            picker.shot.scroll = .right
            try check(!picker.freezes, "滚动截图应使用实时画面。")
            picker.shot.scroll = nil
            picker.mode = .video
            let overlay = SelectionView(session: picker, display: display, screen: screen)
            let demo = NSImageView(frame: win.contentView!.bounds)
            demo.image = NSImage(cgImage: input, size: demo.frame.size)
            demo.imageScaling = .scaleAxesIndependently
            overlay.frame = demo.bounds
            overlay.showBar()
            overlay.selection = CGRect(x: 224, y: 132, width: 750, height: 417)
            demo.addSubview(overlay)
            win.contentView = demo
            overlay.needsLayout = true
            try await Task.sleep(for: .milliseconds(500))
            guard let bar = overlay.bar else { throw ShotError("缺少捕捉栏。") }
            print("视频捕捉栏", bar.frame)
            try check(
                bar.frame.width > 400 && bar.frame.height > 32 && overlay.bounds.contains(bar.frame), "视频捕捉栏超出窗口。")
            try Artwork.write(try await source.screenshot(), to: url("capture.png"))
            let videoWidth = bar.frame.width
            picker.mode = .shot
            picker.shot.action = .annotate
            picker.shot.includeCursor = true
            picker.shot.hideDesktopIcons = true
            try check(!prefs.hideDesktopIcons, "临时隐藏图标影响了默认值。")
            try check(prefs.action == .copyAndPreview && !prefs.includeCursor, "本次截图覆盖了默认设置。")
            try await Task.sleep(for: .milliseconds(260))
            print("截图捕捉栏", bar.frame)
            try Artwork.write(try await source.screenshot(), to: url("capture-once.png"))
            try check(
                bar.frame.width < videoWidth && bar.frame.width > 300 && overlay.bounds.contains(bar.frame),
                "捕捉栏没有跟随模式调整。")
            picker.shot.action = .preview
            picker.activate(overlay)
            overlay.selection = CGRect(x: 224, y: 132, width: 750, height: 417)
            picker.updateArea(overlay.selection)
            guard let model = picker.inlineEditor, let canvas = model.canvas else { throw ShotError("未进入原位标注。") }
            let unit = model.sourceScale
            model.choose(.arrow)
            model.put(Mark(tool: .arrow, a: CGPoint(x: 460 * unit, y: 295 * unit),
                b: CGPoint(x: 610 * unit, y: 375 * unit), ink: Ink(.arrow)))
            try await Task.sleep(for: .milliseconds(300))
            try Artwork.write(try await source.screenshot(), to: url("selection-tools.png"))
            print("选区标注栏", bar.frame, "标注区域", canvas.frame)
            let button = bar.convert(bar.bounds.center, to: overlay)
            try check(overlay.bounds.contains(bar.frame) && bar.hitTest(button) != nil
                && canvas.frame == overlay.selection && !bar.frame.intersects(overlay.selection), "选区标注栏布局错误。")
            picker.cancel()
        }
        guard let testScreen = win.screen else { throw ShotError("没有测试显示器。") }
        try await checkPreview(input, on: testScreen)
        let demoImage = NSImageView(frame: win.contentView!.bounds)
        demoImage.image = NSImage(cgImage: input, size: demoImage.frame.size)
        demoImage.imageScaling = .scaleAxesIndependently
        win.contentView = demoImage
        let entry = PhotoEntry(name: "样片", source: input, url: url("preview.png"))
        let card = PreviewCard(Recent(media: .image(entry)), image: input, settings: Studio.shared.settings)
        let preview = NSHostingView(rootView: PreviewView(card: card))
        preview.sizingOptions = []
        preview.frame = CGRect(
            origin: CGPoint(x: demoImage.bounds.maxX - card.size.width - 20, y: 20), size: card.size)
        demoImage.addSubview(preview)
        try await Task.sleep(for: .milliseconds(400))
        let gifOpts = RecordingOptions(.gif, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let segment = CaptureSegment(directory: dir)
        try await segment.begin(source: source, options: gifOpts)
        try await Task.sleep(for: .milliseconds(940))
        let part = try await segment.end()
        let gifClip = Clip(files: [part], mode: .gif, fps: 12, name: "静态画面")
        try await MediaExport.export(gifClip, from: 0.2, to: 0.8, url: url("static.gif")) { _ in }
        if let src = CGImageSourceCreateWithURL(url("static.gif") as CFURL, nil),
            let first = CGImageSourceCreateImageAtIndex(src, 0, nil)
        {
            print("GIF 尺寸", first.width, first.height)
            try check(first.width <= 960, "GIF 尺寸上限失效。")
        }
        var completed: Clip?
        var recordingError: Error?
        let capture = Recorder(
            .gif, source: source, options: gifOpts, screen: testScreen, directory: dir, name: "测试动图"
        ) {
            clip, error in
            completed = clip
            recordingError = error
        }
        capture.start()
        for _ in 0..<120 where capture.state == .starting { try await Task.sleep(for: .milliseconds(50)) }
        let controls = NSHostingView(rootView: RecordBar(recorder: capture))
        controls.sizingOptions = []
        controls.frame = CGRect(x: 56, y: 55, width: 344, height: 56)
        demoImage.addSubview(controls)
        try await Task.sleep(for: .milliseconds(1120))
        try Artwork.write(try await source.screenshot(), to: url("panels.png"))
        capture.toggle()
        for _ in 0..<120 where capture.state == .pausing { try await Task.sleep(for: .milliseconds(50)) }
        try check(capture.state == .paused, "暂停失败。")
        let pausedTime = capture.seconds
        try await Task.sleep(for: .milliseconds(220))
        try check(capture.seconds == pausedTime, "暂停计时仍在前进。")
        capture.toggle()
        for _ in 0..<120 where capture.state == .starting { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .milliseconds(650))
        capture.stop()
        for _ in 0..<120 where completed == nil && recordingError == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        if let recordingError { throw recordingError }
        try check(completed?.files.count == 2, "续录拼接失败。")
        try check(completed?.name == "测试动图", "录制文件名丢失。")
        if let completed {
            let asset = try await completed.asset()
            let seconds = try await asset.load(.duration).seconds
            try await MediaExport.export(completed, from: 0, to: seconds, url: url("resumed.gif")) { _ in }
            print("暂停续录时长", seconds)
        }
        let existing = url("keep.txt")
        try Data("original".utf8).write(to: existing)
        do {
            try await MediaExport.write(to: existing) { _ in throw CancellationError() }
        } catch is CancellationError {}
        try check(try Data(contentsOf: existing) == Data("original".utf8), "取消导出覆盖了原文件。")
        win.close()
    }
}
