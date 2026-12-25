import AppKit
import Carbon.HIToolbox
import CoreImage
import ModaHotKey
import ScreenCaptureKit
@testable import modaShot

extension Smoke {
    @MainActor static func page(_ axis: ScrollAxis) throws -> CGImage {
        let width = axis.horizontal ? 1800 : 800
        let height = axis.horizontal ? 550 : 1800
        let g = Artwork.bitmap(width, height)!
        g.setFillColor(NSColor.white.cgColor)
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        g.translateBy(x: 0, y: CGFloat(height))
        g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        func label(_ string: String, x: Int, y: Int, size: CGFloat) {
            NSAttributedString(
                string: string,
                attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: .medium),
                    .foregroundColor: NSColor(hex: 0x172744),
                ]
            ).draw(at: CGPoint(x: x, y: y))
        }
        if axis.horizontal {
            for col in 0..<12 {
                for row in 0..<10 {
                    let x = col * 150
                    let y = row * 55
                    g.setFillColor(NSColor(hex: row == 0 ? 0xdceafe : row % 2 == 0 ? 0xf4f7fa : 0xffffff).cgColor)
                    g.fill(CGRect(x: x, y: y, width: 149, height: 54))
                    let value = (col * 14797 + row * 8209 + row * col * 1713) % 100000
                    label(row == 0 ? "第 \(col + 1) 列" : String(value), x: x + 20, y: y + 14, size: 20)
                }
            }
        } else {
            label("本地识别  modaShot", x: 40, y: 40, size: 44)
            label("hello@example.com", x: 40, y: 120, size: 36)
            for i in 1...24 {
                label("第 \(i) 行     Section \(i * 1789)", x: 40 + i * 6, y: 150 + i * 63, size: 24)
            }
        }
        return g.makeImage()!
    }
    private static func fixedBars(_ image: CGImage, horizontal: Bool) throws -> CGImage {
        let bitmap = Artwork.bitmap(image.width, image.height)!
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        bitmap.draw(image, in: full)
        bitmap.setFillColor(NSColor(hex: 0xe1e4ef).cgColor)
        bitmap.fill(full.divided(atDistance: 56, from: horizontal ? .minXEdge : .minYEdge).slice)
        bitmap.fill(full.divided(atDistance: 48, from: horizontal ? .maxXEdge : .maxYEdge).slice)
        return bitmap.makeImage()!
    }
    @MainActor static func liveScroll(_ axis: ScrollAxis, page: CGImage) async throws {
        guard let screen = NSScreen.main else { throw ShotError("缺少显示器。") }
        let scale = screen.backingScaleFactor
        let pixels =
            axis.horizontal ? CGSize(width: 800, height: page.height) : CGSize(width: page.width, height: 800)
        let rect = CGRect(x: 40, y: 110, width: pixels.width / scale, height: pixels.height / scale)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        defer { window.close() }
        let view = NSImageView(frame: CGRect(origin: .zero, size: rect.size))
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        func display(_ origin: CGFloat) {
            let coordinate = axis.backward ? 1000 - origin : origin
            let offset = axis.horizontal ? CGPoint(x: coordinate, y: 0) : CGPoint(x: 0, y: coordinate)
            let frame = page.cropping(to: CGRect(origin: offset, size: pixels))!
            view.image = NSImage(cgImage: frame, size: rect.size)
            window.displayIfNeeded()
        }
        display(0)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(250))
        let source = try await ownSource(window)
        let session = ScrollCapture(axis)
        let run = Task { try await session.run(source: source, screen: screen) }
        defer { run.cancel() }
        for origin in [0, 205, 524, 782, 1000] {
            display(CGFloat(origin))
            let expected = "\(origin + 800) px"
            for _ in 0..<60 where session.status != expected { try await Task.sleep(for: .milliseconds(50)) }
            try check(session.status == expected, "实机\(axis.rawValue)未对齐，期望 \(expected)，得到 \(session.status)。")
        }
        try check(session.preview != nil && session.canUndo, "长图预览或撤销不可用。")
        session.request(.adjust(-1))
        for _ in 0..<60 where session.edit != nil { try await Task.sleep(for: .milliseconds(30)) }
        try check(session.paused && session.status == "1799 px", "接缝微调未暂停采样。")
        session.request(.undo)
        for _ in 0..<60 where session.edit != nil { try await Task.sleep(for: .milliseconds(30)) }
        try check(session.status == "1582 px", "暂停后撤销的位置错误。")
        try await Task.sleep(for: .milliseconds(100))
        try check(session.paused && session.status == "1582 px", "暂停后仍在采样。")
        session.paused = false
        for _ in 0..<60 where session.status != "1800 px" { try await Task.sleep(for: .milliseconds(50)) }
        session.done = true
        let image = try await run.value
        try check(image.width == page.width && image.height == page.height, "实机拼接尺寸错误。")
        try Artwork.write(image, to: url("live-\(axis).png"))
        if axis == .down {
            let cancelled = ScrollCapture(.down)
            cancelled.paused = true
            let waiting = Task { try await cancelled.run(source: source, screen: screen) }
            try await Task.sleep(for: .milliseconds(80))
            waiting.cancel()
            do {
                _ = try await waiting.value
                throw ShotError("暂停时取消长图仍生成了输出。")
            } catch is CancellationError {}
        }
        print("ScreenCaptureKit 连续采样通过", axis.rawValue, image.width, image.height)
    }
    // 统一到同一种像素布局后逐字节比较。
    static func samePixels(_ first: CGImage, _ second: CGImage) -> Bool {
        func bytes(_ image: CGImage) -> Data? {
            let g = Artwork.bitmap(image.width, image.height)
            g?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return g?.makeImage()?.dataProvider?.data as Data?
        }
        guard let a = bytes(first), let b = bytes(second) else { return false }
        return a == b
    }
    @MainActor static func checkScrollOverlay(live: Bool) async throws {
        // 1. 验证多屏与单屏坐标系转换、紧凑边框和防遮挡控制条布局。
        let screenFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let barSize = CGSize(width: 584, height: 78)

        let midRegion = CGRect(x: 320, y: 180, width: 600, height: 420)
        let midScreenRect = ScrollOverlayLayout.screenRect(for: midRegion, on: screenFrame)
        try check(midScreenRect == CGRect(x: 320, y: 300, width: 600, height: 420), "滚动选区 AppKit 坐标转换错误。")
        let borderFrame = ScrollOverlayLayout.borderPanelFrame(for: midRegion, on: screenFrame)
        try check(
            borderFrame == CGRect(x: 316, y: 296, width: 608, height: 428) && borderFrame.width < screenFrame.width,
            "选区边框面板应紧贴选区而非全屏遮罩。")

        let belowOrigin = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: midRegion, axis: .down, screenFrame: screenFrame, visibleFrame: visibleFrame)
        let belowRect = CGRect(origin: belowOrigin, size: barSize)
        try check(!belowRect.intersects(midScreenRect) && belowRect.maxY <= midScreenRect.minY, "下方空间充足时控制条不应遮挡选区。")

        let bottomRegion = CGRect(x: 320, y: 420, width: 600, height: 440)
        let bottomScreenRect = ScrollOverlayLayout.screenRect(for: bottomRegion, on: screenFrame)
        let aboveOrigin = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: bottomRegion, axis: .down, screenFrame: screenFrame, visibleFrame: visibleFrame)
        let aboveRect = CGRect(origin: aboveOrigin, size: barSize)
        try check(!aboveRect.intersects(bottomScreenRect) && aboveRect.minY >= bottomScreenRect.maxY,
            "选区贴近屏幕底部时控制条应移至选区上方。")

        let leftTallRegion = CGRect(x: 20, y: 30, width: 640, height: 820)
        let leftTallRect = ScrollOverlayLayout.screenRect(for: leftTallRegion, on: screenFrame)
        let rightOrigin = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: leftTallRegion, axis: .down, screenFrame: screenFrame, visibleFrame: visibleFrame)
        try check(!CGRect(origin: rightOrigin, size: barSize).intersects(leftTallRect) && rightOrigin.x >= leftTallRect.maxX,
            "上下空间不足时控制条应避让到选区右侧。")

        let rightTallRegion = CGRect(x: 780, y: 30, width: 640, height: 820)
        let rightTallRect = ScrollOverlayLayout.screenRect(for: rightTallRegion, on: screenFrame)
        let leftOrigin = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: rightTallRegion, axis: .down, screenFrame: screenFrame, visibleFrame: visibleFrame)
        try check(!CGRect(origin: leftOrigin, size: barSize).intersects(rightTallRect) && leftOrigin.x + barSize.width <= rightTallRect.minX,
            "右侧空间不足时控制条应避让到选区左侧。")

        let fullRegion = CGRect(x: 0, y: 25, width: 1440, height: 835)
        let downFallback = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: fullRegion, axis: .down, screenFrame: screenFrame, visibleFrame: visibleFrame)
        let upFallback = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: fullRegion, axis: .up, screenFrame: screenFrame, visibleFrame: visibleFrame)
        let rightFallback = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: fullRegion, axis: .right, screenFrame: screenFrame, visibleFrame: visibleFrame)
        let leftFallback = ScrollOverlayLayout.controlOrigin(
            barSize: barSize, region: fullRegion, axis: .left, screenFrame: screenFrame, visibleFrame: visibleFrame)
        try check(downFallback.y > visibleFrame.midY && upFallback.y < visibleFrame.midY,
            "满屏滚动时控制条应避开新内容进入的滚动边缘。")
        try check(rightFallback.x < visibleFrame.midX && leftFallback.x + barSize.width > visibleFrame.midX,
            "横向满屏滚动时控制条应避开新内容进入的一侧。")

        let secondaryScreen = CGRect(x: 1440, y: -100, width: 1920, height: 1080)
        let secRect = ScrollOverlayLayout.screenRect(for: CGRect(x: 100, y: 50, width: 400, height: 300), on: secondaryScreen)
        try check(secRect == CGRect(x: 1540, y: 630, width: 400, height: 300), "副屏滚动选区坐标转换错误。")

        let edgeBorder = ScrollOverlayLayout.borderPanelFrame(for: CGRect(x: 0, y: 0, width: 300, height: 200), on: screenFrame)
        try check(screenFrame.contains(edgeBorder) && edgeBorder.width <= 304 && edgeBorder.height <= 204,
            "贴边选区的边框面板超出显示器范围。")

        // 2. 验证目标应用激活决策：优先保持选区所在目标窗口应用，绝不激活无关前序应用或自身。
        try check(Studio.activationTargetPID(targetPID: 200, previousPID: 100, ownPID: 50, preferTarget: true) == 200,
            "滚动截图应优先保留选区下方的目标窗口应用，避免被无关前序应用遮盖。")
        try check(Studio.activationTargetPID(targetPID: nil, previousPID: 100, ownPID: 50, preferTarget: true) == 100,
            "未命中外部窗口时应回退到前序应用。")
        try check(Studio.activationTargetPID(targetPID: 200, previousPID: 50, ownPID: 50, preferTarget: true) == 200,
            "从 modaShot 自身窗口发起滚动截图时应激活目标窗口应用。")
        try check(Studio.activationTargetPID(targetPID: 50, previousPID: 100, ownPID: 50, preferTarget: true) == nil,
            "不应激活 modaShot 自身进程。")
        try check(Studio.activationTargetPID(targetPID: nil, previousPID: 50, ownPID: 50, preferTarget: true) == nil,
            "没有外部应用时不应错误激活自身。")

        // 2b. 验证非正 windowNumber 过滤、全部 overlayIDs 匹配与 excludeOwnApp 决策。
        try check(ScrollCapture.validOverlayIDs([nil, -1, 0, 42, 99]) == Set<CGWindowID>([42, 99]),
            "应过滤非正 windowNumber 避免 CGWindowID 溢出。")
        try check(ScrollCapture.validOverlayIDs([nil, -1, 0]).isEmpty, "全部非正 windowNumber 时应返回空集合。")
        let bothOverlays = Set<CGWindowID>([101, 202])
        try check(
            ScrollCapture.overlayExclusionDecision(
                overlayIDs: bothOverlays, foundWindowIDs: [101], hasOwnApp: true, excludeOwnApp: true) == .excludeApp,
            "生产路径找到本进程应用时应优先按应用排除全部自有窗口。")
        try check(
            ScrollCapture.overlayExclusionDecision(
                overlayIDs: bothOverlays, foundWindowIDs: bothOverlays, hasOwnApp: false, excludeOwnApp: true)
                == .partialWindows(bothOverlays),
            "生产路径暂未同步到本进程应用时应保留窗口级兜底并继续重试。")
        try check(
            ScrollCapture.overlayExclusionDecision(
                overlayIDs: bothOverlays, foundWindowIDs: [101], hasOwnApp: true, excludeOwnApp: false)
                == .partialWindows([101]),
            "仅命中部分浮层窗口时不应提前返回，应保留局部兜底继续重试。")
        try check(
            ScrollCapture.overlayExclusionDecision(
                overlayIDs: bothOverlays, foundWindowIDs: [101, 202, 303], hasOwnApp: true, excludeOwnApp: false)
                == .excludeAllWindows(bothOverlays),
            "全部浮层窗口就绪时应完成窗口级排除。")
        try check(
            ScrollCapture.overlayExclusionDecision(
                overlayIDs: bothOverlays, foundWindowIDs: [999], hasOwnApp: false, excludeOwnApp: false) == .none,
            "未命中任何浮层窗口时应返回 none。")

        guard live, let screen = NSScreen.main else { return }

        // 3. 验证普通冻结截图切换到滚动模式时立即解除冻结并触发隐藏自有窗口回调。
        let content = try await SCShareableContent.currentProcess
        let suite = "modaShot.scrollState." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = ScreenshotSettings(defaults: defaults)
        prefs.freezeScreen = true
        var liveCallbacks = 0
        let picker = SelectionSession(mode: .shot, scope: .area, content: content, settings: prefs) { _, _, _, _, _ in }
        picker.onLiveCapture = { liveCallbacks += 1 }
        try check(picker.freezes, "普通区域截图应默认启用冻结画面。")
        picker.shot.scroll = .down
        try check(!picker.freezes && liveCallbacks == 1, "切换到滚动截图后未立即退出冻结或隐藏自有窗口。")
        picker.abandon()

        // 4. 实机验证滚动截图运行期：透传边框面板不遮挡屏幕、控制条避让选区且结束/取消后彻底清理。
        let targetPage = try page(.down)
        let scale = screen.backingScaleFactor
        let winSize = CGSize(width: 400, height: 320)
        let winOrigin = CGPoint(x: screen.visibleFrame.minX + 120, y: screen.visibleFrame.midY - winSize.height / 2)
        let targetWindow = NSWindow(
            contentRect: CGRect(origin: winOrigin, size: winSize), styleMask: .borderless, backing: .buffered, defer: false)
        targetWindow.isReleasedWhenClosed = false
        targetWindow.hasShadow = false
        let imageView = NSImageView(frame: CGRect(origin: .zero, size: winSize))
        imageView.imageScaling = .scaleAxesIndependently
        let firstCrop = targetPage.cropping(to: CGRect(x: 0, y: 0, width: targetPage.width, height: Int(winSize.height * scale)))!
        imageView.image = NSImage(cgImage: firstCrop, size: winSize)
        targetWindow.contentView = imageView
        targetWindow.orderFrontRegardless()
        defer { targetWindow.close() }
        try await Task.sleep(for: .milliseconds(200))

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = shareable.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw ShotError("未找到滚动测试显示器。")
        }
        let regionTopLeft = CGRect(
            x: winOrigin.x - screen.frame.minX,
            y: screen.frame.maxY - (winOrigin.y + winSize.height),
            width: winSize.width,
            height: winSize.height)
        let regionSource = CaptureSource(
            filter: SCContentFilter(display: display, excludingWindows: []), region: regionTopLeft)
        let capture = ScrollCapture(.down)
        let task = Task { try await capture.run(source: regionSource, screen: screen, excludeOwnApp: false) }
        defer { task.cancel() }

        for _ in 0..<60 where capture.borderPanel == nil || capture.controlPanel == nil || !capture.ready {
            try await Task.sleep(for: .milliseconds(40))
        }
        guard let border = capture.borderPanel, let bar = capture.controlPanel else {
            throw ShotError("滚动截图未创建选区边框或悬浮控制条。")
        }
        let targetScreenRect = ScrollOverlayLayout.screenRect(for: regionTopLeft, on: screen.frame)
        try check(
            border.isVisible && border.ignoresMouseEvents && !border.isOpaque
                && border.backgroundColor == .clear && border.styleMask.contains(.nonactivatingPanel)
                && border.frame.width < screen.frame.width && border.frame.contains(targetScreenRect),
            "滚动选区边框必须是紧凑、透明、透传鼠标事件且非激活的面板。")
        try check(
            bar.isVisible && bar.styleMask.contains(.nonactivatingPanel)
                && !bar.frame.intersects(targetScreenRect) && targetWindow.isVisible,
            "悬浮控制条不应遮挡目标滚动区域，且目标窗口必须持续可见。")
        let extraOwnPanel = NSPanel(
            contentRect: CGRect(
                x: targetScreenRect.midX - 24, y: targetScreenRect.midY - 24, width: 48, height: 48),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        extraOwnPanel.isReleasedWhenClosed = false
        extraOwnPanel.hidesOnDeactivate = false
        extraOwnPanel.hasShadow = false
        extraOwnPanel.level = .floating
        extraOwnPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        extraOwnPanel.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        extraOwnPanel.ignoresMouseEvents = true
        extraOwnPanel.orderFrontRegardless()
        extraOwnPanel.displayIfNeeded()
        defer { extraOwnPanel.close() }
        try await Task.sleep(for: .milliseconds(120))

        func centerColor(of image: CGImage) throws -> NSColor {
            guard let color = NSBitmapImageRep(cgImage: image)
                .colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB)
            else { throw ShotError("无法采样实时滚动帧像素。") }
            return color
        }
        func isMagenta(_ color: NSColor) -> Bool {
            color.redComponent > 0.8 && color.greenComponent < 0.45 && color.blueComponent > 0.8
        }

        let liveOverlayIDs = ScrollCapture.validOverlayIDs([border.windowNumber, bar.windowNumber])
        let windowOnlyExcluded = await ScrollCapture.excludingOwnOverlays(
            from: regionSource, displayID: display.displayID, overlayIDs: liveOverlayIDs,
            hideDesktopIcons: false, excludeOwnApp: false)
        let withExtraColor = try centerColor(of: try await windowOnlyExcluded.screenshot())
        try check(isMagenta(withExtraColor), "excludeOwnApp 为 false 时应保留不在 overlayIDs 内的同进程窗口。")

        let allOverlayIDs = ScrollCapture.validOverlayIDs([border.windowNumber, bar.windowNumber, extraOwnPanel.windowNumber])
        let allWindowsExcluded = await ScrollCapture.excludingOwnOverlays(
            from: regionSource, displayID: display.displayID, overlayIDs: allOverlayIDs,
            hideDesktopIcons: false, excludeOwnApp: false)
        let withoutExtraColor = try centerColor(of: try await allWindowsExcluded.screenshot())
        try check(!isMagenta(withoutExtraColor), "窗口级排除应同步排除全部指定的 overlayIDs。")

        let appExcluded = await ScrollCapture.excludingOwnOverlays(
            from: regionSource, displayID: display.displayID, overlayIDs: liveOverlayIDs,
            hideDesktopIcons: false, excludeOwnApp: true)
        let appExcludedColor = try centerColor(of: try await appExcluded.screenshot())
        try check(!isMagenta(appExcludedColor), "excludeOwnApp 为 true 时应排除全部本进程窗口（含其他未隐藏浮窗）。")
        extraOwnPanel.orderOut(nil)
        capture.paused = true
        try await Task.sleep(for: .milliseconds(60))
        try check(border.isVisible && bar.isVisible && targetWindow.isVisible, "暂停滚动时窗口或边框异常消失。")
        capture.done = true
        let captured = try await task.value
        try check(captured.width == Int(winSize.width * scale) && captured.height == Int(winSize.height * scale),
            "带透传边框的实时显示采集尺寸错误。")
        try check(capture.borderPanel == nil && capture.controlPanel == nil && !border.isVisible && !bar.isVisible,
            "滚动截图完成后未清理边框或控制条。")

        let cancelled = ScrollCapture(.down)
        let cancelTask = Task { try await cancelled.run(source: regionSource, screen: screen, excludeOwnApp: false) }
        for _ in 0..<60 where cancelled.borderPanel == nil || cancelled.controlPanel == nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        guard let cancelBorder = cancelled.borderPanel, let cancelBar = cancelled.controlPanel else {
            throw ShotError("取消场景未创建滚动边框或控制条。")
        }
        cancelled.cancelled = true
        cancelled.done = true
        do {
            _ = try await cancelTask.value
            throw ShotError("取消滚动截图后仍返回了图片。")
        } catch is CancellationError {}
        try check(cancelled.borderPanel == nil && cancelled.controlPanel == nil
            && !cancelBorder.isVisible && !cancelBar.isVisible,
            "取消滚动截图后未清理边框或控制条。")
        print("滚动截图边框透传、控制条避让、目标窗口保活与状态机检查通过")
    }

    @MainActor static func checkScrollHotKeys(live: Bool) throws {
        // 1. 验证 ready / canUndo 守卫与取消逻辑
        let guardSession = ScrollCapture(.down)
        try check(!guardSession.handleHotKey(.finish) && !guardSession.done, "首帧未就绪时应忽略 Return。")
        try check(!guardSession.handleHotKey(.undo) && guardSession.edit == nil, "无可撤销段时应忽略 ⌘Z。")
        guardSession.canUndo = true
        try check(guardSession.handleHotKey(.undo) && guardSession.paused, "可撤销时 ⌘Z 应触发撤销并暂停。")
        try check(!guardSession.handleHotKey(.finish) && !guardSession.done, "编辑处理中不应触发完成。")
        let finishSession = ScrollCapture(.down)
        finishSession.ready = true
        try check(finishSession.handleHotKey(.finish) && finishSession.done && !finishSession.cancelled,
            "就绪后 Return 应完成拼接。")
        let cancelSession = ScrollCapture(.down)
        try check(cancelSession.handleHotKey(.cancel) && cancelSession.done && cancelSession.cancelled,
            "未就绪时 Esc 也应立即取消拼接。")

        // 2. 验证 GlobalKeys 临时热键注册、分发、防劫持 Space 与注销清理
        let suite = "modaShot.scrollHotKeys." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = GlobalKeys(defaults: defaults)
        defer { keys.stop() }
        let spaceBlocked = keys.registerTemporary([.init(code: UInt32(kVK_Space), modifiers: 0) {}])
        try check(spaceBlocked.isEmpty && keys.temporaryRegistrationCount == 0, "临时热键绝不应注册空格键。")

        let active = ScrollCapture(.down)
        let ids = active.registerHotKeys(on: keys)
        defer { keys.unregisterTemporary(ids) }
        func tryClaim(_ code: Int, modifiers: UInt32 = 0) -> EventHotKeyRef? {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(code), modifiers, EventHotKeyID(signature: 0x5343_524c, id: modifiers << 8 | UInt32(code)),
                GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
            return status == noErr ? ref : nil
        }
        if live {
            try check(ids.count >= 3, "实时环境下滚动热键未完成 Carbon 注册。")
        }
        if !ids.isEmpty {
            try check(!keys.activeTemporaryKeyCodes.contains(UInt32(kVK_Space)), "滚动热键不应占用空格键。")
            if let spaceRef = tryClaim(kVK_Space) {
                UnregisterEventHotKey(spaceRef)
            } else if live {
                throw ShotError("滚动热键意外劫持了空格键。")
            }
            if keys.activeTemporaryKeyCodes.contains(UInt32(kVK_Return)) {
                try check(tryClaim(kVK_Return) == nil, "注册期间 Return 应处于临时热键接管状态。")
            }
            // 未就绪时触发 Return ID 不应结束；就绪后再触发 Return ID 应结束。
            let returnID = ids[0]
            try check(keys.receive(returnID) && !active.done, "通过临时热键触发 Return 时未执行 ready 守卫。")
            active.ready = true
            try check(keys.receive(returnID) && active.done && !active.cancelled, "通过临时热键触发 Return 未完成拼接。")
        }
        keys.unregisterTemporary(ids)
        try check(keys.temporaryRegistrationCount == 0 && keys.activeTemporaryKeyCodes.isEmpty,
            "注销临时热键后仍有残留记录。")
        if live {
            for (code, mods) in [(kVK_Return, UInt32(0)), (kVK_ANSI_KeypadEnter, UInt32(0)),
                (kVK_Escape, UInt32(0)), (kVK_ANSI_Z, UInt32(cmdKey))]
            {
                guard let released = tryClaim(code, modifiers: mods) else {
                    throw ShotError("注销后临时热键未释放，仍残留拦截按键。")
                }
                UnregisterEventHotKey(released)
            }
        }
        print("滚动截图临时热键注册、ready 守卫、防劫持空格与注销释放通过")
    }

    @MainActor static func professionalChecks(live: Bool = true) async throws {
        try checkScrollHotKeys(live: live)
        try await checkScrollOverlay(live: live)
        for axis in ScrollAxis.allCases {
            let full = try page(axis)
            let mosaic = ScrollMosaic(axis)
            let pinned = ScrollMosaic(axis)
            for start in [0, 205, 205, 524, 782, 1000] {
                let position = axis.backward ? 1000 - start : start
                let box =
                    axis.horizontal
                    ? CGRect(x: position, y: 0, width: 800, height: full.height)
                    : CGRect(x: 0, y: position, width: full.width, height: 800)
                let sample = full.cropping(to: box)!
                let length = try await mosaic.append(sample)
                let header = try fixedBars(sample, horizontal: axis.horizontal)
                let sticky = try await pinned.append(header)
                try check(sticky == length, "固定导航栏影响了滚动偏移。")
                try check(length == start + 800, "\(axis.rawValue)偏移错误，期望 \(start + 800)，得到 \(length ?? -1)。")
            }
            try check(try await mosaic.adjust(-1) == 1799, "接缝微调失败。")
            try check(try await mosaic.adjust(1) == 1800, "接缝还原失败。")
            try check(try await mosaic.undo() == 1582, "撤销拼接失败。")
            let edge = axis.backward ? 0 : 1000
            let last = axis.horizontal ? CGRect(x: edge, y: 0, width: 800, height: full.height)
                : CGRect(x: 0, y: edge, width: full.width, height: 800)
            try check(try await mosaic.append(full.cropping(to: last)!) == 1800, "续截失败。")
            let result = try await mosaic.takeImage()
            try check(await !mosaic.canUndo, "最终合成后仍持有撤销帧。")
            let withBars = try await pinned.takeImage()
            let expected = try fixedBars(full, horizontal: axis.horizontal)
            try check(samePixels(withBars, expected),
                "固定导航栏在拼接中重复出现。")
            try check(
                result.width == full.width && result.height == full.height
                    && samePixels(result, full),
                "\(axis.rawValue)像素不一致。")
            try Artwork.write(result, to: url("scroll-\(axis).png"))
            print(axis.rawValue, result.width, result.height, "逐像素一致")
            if live { try await liveScroll(axis, page: full) }
        }
        let page = try page(.down)
        let lines = try await Task.detached { try TextScan.read(page) }.value
        try check(
            lines.contains { $0.text.contains("本地") } && lines.contains { $0.sensitive && $0.text.contains("@") },
            "中英文文字或邮箱识别失败。")
        let editor = EditorModel(Artwork(page), name: "识别测试") { _ in }
        editor.applyMasks(lines)
        try check(editor.edits.marks.contains { $0.ink.fill && $0.a.y < 150 && $0.b.y > 130 }, "打码位置错误。")
        try Artwork.write(try editor.artwork.render(), to: url("redacted.png"))
        editor.undo()
        try check(editor.edits.marks.isEmpty, "自动打码无法撤销。")
        print("文字识别和敏感信息遮挡通过")
    }
}

extension Smoke {
    @MainActor static func checkProfessionalTools() async throws {
        let suite = "modaShot.plans." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let directory = url(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let prefs = ScreenshotSettings(defaults: defaults)
        try check(prefs.plan(.screenshot) == nil && prefs.plan(.quickEdit) == CapturePlan(), "旧方案默认范围丢失。")
        prefs.workflows[Shortcut.quickCopy.rawValue] = .copyAndPreview
        let plan = CapturePlan(name: "UI", scope: .window, freeze: false, cursor: true, hideIcons: true, instant: false)
        prefs.plans[Shortcut.quickCopy.rawValue] = plan
        let restored = ScreenshotSettings(defaults: defaults)
        try check(restored.plan(CaptureTask.first.shortcut) == plan && restored.workflow(.quickCopy) == .copyAndPreview
            && restored.freezeScreen && !restored.includeCursor && !restored.hideDesktopIcons, "捕捉方案未持久化或意外改变全局设置。")
        try check(Set(CaptureTask.allCases.map(\.shortcut)).count == CaptureTask.allCases.count
            && CaptureTask.privacy.shortcut == .privateShot && CaptureTask.scroll.shortcut == .scroll,
            "快捷指令捕捉方式重复或隐私入口错误。")
        let ruler = Mark(tool: .measure, a: CGPoint(x: 120, y: 70), b: CGPoint(x: 30, y: 70), ink: Ink(.measure))
        var area = ruler
        area.b.y = 30
        try check(ruler.dimensions == "90 px" && area.dimensions == "90 × 40 px", "反向测量未按原图像素计算。")
        guard let bitmap = Artwork.bitmap(160, 120, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { throw ShotError("无法准备测试图。") }
        bitmap.setFillColor(NSColor.white.cgColor)
        bitmap.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        bitmap.setFillColor(NSColor(hex: 0xff0000).cgColor)
        bitmap.fill(CGRect(x: 90, y: 55, width: 8, height: 10))
        var art = Artwork(bitmap.makeImage()!)
        var lens = Mark(tool: .magnify, a: .zero, b: CGPoint(x: 160, y: 120), ink: Ink(.magnify))
        lens.ink.magnification = 3
        art.edits.marks = [lens]
        func sample(_ image: CGImage) -> String? {
            let frame = FrozenFrame(image: image, size: CGSize(width: 160, height: 120))
            return PixelSample(frame, at: CGPoint(x: 122, y: 60))?.hex
        }
        try check(try sample(art.render()) == "#FF0000", "放大标注取样位置或倍率有误。")
        let mask = Mark(tool: .mosaic, a: CGPoint(x: 90, y: 55), b: CGPoint(x: 98, y: 65), ink: Ink(.mosaic))
        for marks in [[mask, lens], [lens, mask]] {
            art.edits.marks = marks
            try check(try sample(art.render()) == "#252830", "放大标注恢复了被遮挡内容。")
        }
        let edits = try JSONDecoder().decode(Edits.self, from: JSONEncoder().encode(art.edits))
        try check(edits == art.edits, "放大标注草稿恢复失败。")
        let report = IssueReport(title: "UI", steps: "1. Test", expected: "A", actual: "B")
        let result = try await report.export(art, in: directory)
        let second = try await report.export(art, in: directory)
        let md = try String(contentsOf: result.appendingPathComponent("report.md"), encoding: .utf8)
        let file = result.appendingPathComponent("screenshot.png")
        try check(result != second && md.contains("(screenshot.png)") && md.contains("1. Test")
            && !md.contains(directory.path) && !report.markdown(attachment: false).contains("screenshot.png"),
            "报告丢失附件、覆盖已有文件或包含本机路径。")
        try check(try sample(Artwork.load(file)) == "#252830", "报告附件未包含遮挡。")
        let compare = try ComparisonImage.load(file)
        try check(compare.size == CGSize(width: 160, height: 120), "对比图片尺寸错误。")
        print("捕捉方案、快捷指令映射、像素测量、局部放大遮挡、对比图和问题报告通过")
    }

    @MainActor static func checkDelivery(_ input: CGImage) async throws {
        let folder = url(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let suite = "modaShot.delivery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let prefs = ScreenshotSettings(defaults: defaults)
        let recall = CaptureRecall(settings: prefs)
        let frame = FrozenFrame(image: input, size: CGSize(width: 887, height: 443.5))
        let region = CGRect(x: 50, y: 40, width: 250, height: 150)
        recall.keep(frame, region: region, for: UUID())
        try check(recall.origin == CGPoint(x: 100, y: 80), "冻结画面原点没有转换到像素。")
        var art = Artwork(try frame.cropped(to: region))
        var mark = Mark(tool: .pen, a: CGPoint(x: 20, y: 60), b: CGPoint(x: 40, y: 90), ink: Ink(.pen))
        mark.trail = [CGPoint(x: 30, y: 72)]
        art.edits.marks = [mark]
        let revised = try ImageRange.adjusted(art, frame: frame, origin: recall.origin,
            to: CGRect(x: 10, y: 15, width: 1400, height: 800))
        try check(revised.source.width == 1400 && revised.source.height == 800 && revised.unit == art.unit
            && revised.edits.marks == [mark.moved(90, 65)], "扩大截图后标注错位或粗细改变。")
        prefs.allowReframe = false
        try check(recall.frame == nil && recall.id == nil && !ScreenshotSettings(defaults: defaults).allowReframe,
            "关闭选区调整后缓存或偏好未更新。")
        prefs.allowReframe = true
        recall.keep(frame, region: region, for: UUID(), lifetime: .milliseconds(15))
        for _ in 0..<40 where recall.frame != nil || recall.id != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try check(recall.frame == nil && recall.id == nil, "冻结画面超时未释放。")

        let band = CGRect(x: 50, y: 40, width: 140, height: 90)
        let rows = try ImageRange.omitting(art.source, band: band, columns: false)
        let columns = try ImageRange.omitting(art.source, band: band, columns: true)
        try check(rows.height == 228 && rows.width == 500 && columns.width == 378 && columns.height == 300,
            "移除行列时尺寸错误。")
        do {
            _ = try ImageRange.omitting(art.source, band: art.edits.crop, columns: true)
            throw ShotError("误删了整张图。")
        } catch let failure as ShotError where failure.errorDescription == tr("请在要移除的区域两侧保留内容。") {}
        let first = try BatchImage.prepare(id: UUID(), art: Artwork(rows), name: "1", scale: 1,
            folder: folder, selected: true)
        let second = try BatchImage.prepare(id: UUID(), art: Artwork(columns), name: "2", scale: 1,
            folder: folder, selected: true)
        let wide = try BatchImage.join([first, second], options: JoinOptions(layout: .horizontal))
        let tall = try BatchImage.join([second, first], options: JoinOptions())
        try check(wide.width == 878 && wide.height == 300 && tall.width == 500 && tall.height == 528, "多图拼接尺寸错误。")
        let grid = JoinOptions(layout: .grid, spacing: 16, numbered: true)
        let cells = grid.frames(for: [first, second, second, first])
        let result = try BatchImage.join([first, second, second, first], options: grid)
        try check(cells[0].minY == 34 && cells[1].minX == 516 && cells[2].minY == 384
            && result.width == 1016 && result.height == 684, "网格拼接、间距或编号占位错误。")
        let saved = try await BatchImage.save([second, first], to: folder)
        let duplicate = try await BatchImage.save([first, second], to: folder)
        try check(saved != duplicate && FileManager.default.fileExists(atPath: saved.appendingPathComponent("1 - 2.png").path),
            "批量保存覆盖了同名目录或打乱了文件顺序。")
        let areas = [region, band].map { box in
            FrozenRegion(frame: frame, display: 1, box: box, scale: 2, edits: nil, application: nil)
        }
        let prepared = try await FrozenRegion.prepare(areas, name: "test", in: folder)
        try check(prepared.map(\.size) == [CGSize(width: 500, height: 300), CGSize(width: 280, height: 180)],
            "同帧裁剪丢失了选区或屏幕倍率。")
        let ordered = try BatchImage.orderedFiles([second, first])
        try check(ordered.first?.lastPathComponent == "1 - 2.png", "复制或拖出的编号没有跟随排序。")
        try ClipboardRequest(board).write(ordered)
        try check(board.pasteboardItems?.count == 2, "批量复制丢失文件。")
        let stale = ClipboardRequest(board)
        try await ImageActions.deliver(art, name: "截图", format: .path, scale: 2, request: ClipboardRequest(board), directory: folder)
        guard let path = board.string(forType: .string) else { throw ShotError("缺少文件路径。") }
        let exported = try Artwork.load(URL(fileURLWithPath: path))
        try check(exported.width == 250 && exported.height == 150, "复制路径没有应用输出倍率。")
        do {
            try stale.write(["old" as NSString])
            throw ShotError("过期复制覆盖了新内容。")
        } catch is CancellationError {}
        try await ImageActions.deliver(art, name: "截图", format: .file, scale: 1, request: ClipboardRequest(board), directory: folder)
        try check(board.string(forType: .fileURL) != nil, "复制为文件缺少文件地址。")
        let otherApp = ClipboardRequest(board)
        board.clearContents()
        board.setString("new", forType: .string)
        do {
            try otherApp.write(["old" as NSString])
            throw ShotError("覆盖了其他应用的剪贴板。")
        } catch is CancellationError {}
        let destination = folder.appendingPathComponent("compressed.png")
        let limit = 150_000
        try await ImageActions.save(Artwork(input), to: ExportDestination(url: destination, byteLimit: limit), type: .png)
        let kept = try Data(contentsOf: destination)
        try check(kept.count <= limit && NSImage(data: kept) != nil, "压缩图片无效或超过上限。")
        do {
            try await ImageActions.save(art, to: ExportDestination(url: destination, byteLimit: 1), type: .png)
            throw ShotError("无法满足大小限制时误报成功。")
        } catch let failure as ShotError where failure.errorDescription == ExportSize.tooLarge.errorDescription {}
        try check(try Data(contentsOf: destination) == kept, "压缩失败破坏了已有文件。")
        let payload = "https://example.com/modashot"
        let code = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(payload.utf8)])!.outputImage!
        let large = code.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let image = CIContext().createCGImage(large, from: large.extent)!
        try check(try TextScan.content(image, qr: true) == payload, "未正确读取二维码。")
        print("冻结选区调整、标注对齐、移除行列、批量拼接、剪贴板、二维码和目标体积导出通过")
    }
}

extension Smoke {
    @MainActor static func checkDeliveryWindows(_ input: CGImage, screen: NSScreen) async throws {
        let studio = Studio.shared
        let board = NSPasteboard.withUniqueName()
        let directory = studio.sessionURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            board.releaseGlobally()
            studio.recall.clear()
            studio.batchWindow?.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let frame = FrozenFrame(image: input, size: CGSize(width: input.width, height: input.height))
        let region = CGRect(x: 302, y: 117, width: 996, height: 581)
        let art = Artwork(try frame.cropped(to: region))
        studio.openResult(art, scale: 1)
        guard let entry = studio.lastScreenshot else { throw ShotError("未记录最新截图。") }
        func window() -> MainWindow? {
            NSApp.windows.compactMap { $0 as? MainWindow }.first { $0.recentID == entry.id && $0.isVisible }
        }
        for _ in 0..<60 where window() == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let original = window(), let model = original.editor else { throw ShotError("无法打开截图。") }
        let mark = Mark(tool: .arrow, a: CGPoint(x: 200, y: 150), b: CGPoint(x: 100, y: 200), ink: Ink(.arrow))
        model.put(mark)
        model.copyImage(close: true, pasteboard: board)
        model.put(mark.moved(0, 42))
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(40)) }
        try check(original.isVisible && board.data(forType: .png) != nil, "复制时的新标注导致窗口误关。")
        model.copyImage(close: true, pasteboard: board)
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(40)) }
        try check(!original.isVisible, "复制成功后未关闭窗口。")
        let edited = board.data(forType: .png)
        board.clearContents()
        studio.handle(.copyLast, pasteboard: board)
        for _ in 0..<100 where board.data(forType: .png) == nil { try await Task.sleep(for: .milliseconds(40)) }
        try check(edited != nil && board.data(forType: .png) == edited, "复制上一张截图没有保留标注。")
        studio.handle(.editLast)
        for _ in 0..<60 where window() == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let reopened = window(), let editor = reopened.editor else { throw ShotError("没有重新打开编辑器。") }
        try check(editor.edits.marks.count == 2, "重新打开后丢失了矢量标注。")
        studio.recall.keep(frame, region: region, for: entry.id)
        studio.handle(.reframeLast)
        try await Task.sleep(for: .milliseconds(600))
        guard let sheet = reopened.attachedSheet else { throw ShotError("调整范围面板未显示。") }
        try Artwork.write(try await ownSource(sheet).screenshot(), to: url("reframe.png"))
        studio.recall.clear()
        try await Task.sleep(for: .milliseconds(420))
        try check(editor.rangeAction == nil && reopened.attachedSheet == nil, "缓存过期后仍显示冻结画面。")
        reopened.close()
        studio.openResult(Artwork(input), scale: 1)
        try await Task.sleep(for: .milliseconds(340))
        studio.showBatch()
        guard let batch = studio.batchWindow else { throw ShotError("批量处理窗口未打开。") }
        try await Task.sleep(for: .milliseconds(950))
        try Artwork.write(try await ownSource(batch).screenshot(), to: url("batch.png"))
        var photos: [BatchImage] = []
        for candidate in studio.batchCandidates.suffix(2) {
            let image = try await BatchImage.prepare(candidate, oneX: false, folder: directory, selected: true)
            photos.append(image)
        }
        studio.compare(photos.map(\.url), retaining: photos)
        await studio.comparisonLoad?.value
        guard let comparison = studio.comparisonWindow else { throw ShotError("未打开双图对比。") }
        try await Task.sleep(for: .milliseconds(400))
        try Artwork.write(try await ownSource(comparison).screenshot(), to: url("compare.png"))
        comparison.close()
        try check(studio.comparisonWindow == nil && comparison.contentViewController == nil, "关闭对比后仍持有图片。")
        batch.close()
        NSApp.windows.compactMap { $0 as? MainWindow }.filter { $0.recentID == studio.lastScreenshot?.id }.forEach { $0.close() }
        let text = try page(.down)
        let sample = PhotoEntry(name: "识别", source: text, url: url("scan.png"))
        let card = PreviewCard(Recent(media: .image(sample)), image: text, settings: studio.settings)
        card.show(screen)
        defer { card.close() }
        card.scan(qr: false, pasteboard: board)
        for _ in 0..<200 where card.working { try await Task.sleep(for: .milliseconds(50)) }
        try check(board.string(forType: .string)?.contains("@") == true, "浮窗没有复制识别结果。")
        print("复制并关闭、继续编辑、调整冻结画面、批量窗口与浮窗识别通过")
    }
}
