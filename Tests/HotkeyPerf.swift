import AppKit
import ScreenCaptureKit
import Testing
@testable import modaShot

// 实机测量按下快捷键到选区上屏的耗时，只在设置 MODASHOT_HOTKEY 时运行，值为逗号分隔的闲置秒数。选区会在每块屏幕上短暂闪现。
@Suite("Hotkey latency", .serialized) struct HotkeyPerfTests {
    private static func bytes(_ image: CGImage) -> [UInt8] {
        let g = Artwork.bitmap(image.width / 4, image.height / 4)!
        g.interpolationQuality = .none
        g.draw(image, in: CGRect(x: 0, y: 0, width: image.width / 4, height: image.height / 4))
        return Array(UnsafeBufferPointer(start: g.data!.assumingMemoryBound(to: UInt8.self), count: g.bytesPerRow * g.height))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MODASHOT_HOTKEY"] != nil))
    @MainActor func present() async throws {
        let env = ProcessInfo.processInfo.environment
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let settings = ScreenshotSettings(defaults: UserDefaults(suiteName: "modaShot.hotkey." + UUID().uuidString)!)
        let cache = DisplayCaptureCache()
        cache.warm(settings: settings)
        for gap in env["MODASHOT_HOTKEY"]!.split(separator: ",").compactMap({ Double($0) }) {
            try await Task.sleep(for: .seconds(gap))
            let mouse = NSEvent.mouseLocation
            let screen = try #require(NSScreen.screens.first { $0.frame.contains(mouse) })
            let plain = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let display = try #require(plain.displays.first { $0.displayID == screen.displayID })
            let before = try await CaptureSource(filter: SCContentFilter(display: display, excludingWindows: []), region: nil)
                .screenshot(shadow: true, transparent: false)
            let start = ContinuousClock.now
            func now() -> Double { start.duration(to: .now) / .milliseconds(1) }
            _ = DisplayCaptureCache.checkAccess()
            let content = try await cache.content(mode: .shot, scope: .area, shortcut: nil, scroll: nil, settings: settings)
            let picker = SelectionSession(mode: .shot, scope: .area, content: content, settings: settings) { _, _ in }
            picker.latestContent = { try await cache.latest() }
            var times: [String: Double] = [:]
            let watch = Task { @MainActor in
                var last = now()
                while times["工具条"] == nil || times["冻结"] == nil {
                    await Task.yield()
                    times["主线程最长卡顿"] = max(times["主线程最长卡顿"] ?? 0, now() - last)
                    last = now()
                    let panel = NSApp.windows.lazy.compactMap { $0 as? SelectionPanel }
                        .first { $0.selectionView?.session === picker && $0.selectionView?.screen == screen && $0.isVisible }
                    guard let view = panel?.selectionView else { continue }
                    if times["遮罩"] == nil {
                        times["遮罩"] = now()
                    }
                    if times["冻结"] == nil, picker.frame(for: view.display) != nil { times["冻结"] = now() }
                    if times["工具条"] == nil, view.bar != nil { times["工具条"] = now() }
                    if now() > 3000 { break }
                }
            }
            try await picker.present()
            times["全部屏幕"] = now()
            await watch.value
            let frozen = try #require(picker.frame(for: display)).image
            let a = Self.bytes(before), b = Self.bytes(frozen)
            let changed = zip(a, b).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
            let line = ["遮罩", "冻结", "工具条", "全部屏幕", "主线程最长卡顿"].map { String(format: "%@ %.0f", $0, times[$0] ?? -1) }
            print("HOT 闲置 \(gap)s｜" + line.joined(separator: "，") + String(format: "｜与按键前画面不同 %.2f%%", Double(changed) / Double(a.count) * 100))
            #expect(times["遮罩"]! < 150 && Double(changed) / Double(a.count) < 0.05)
            let panels = NSApp.windows.compactMap { $0 as? SelectionPanel }.filter { $0.selectionView?.session === picker }
            #expect(panels.allSatisfy { $0.isVisible && !$0.ignoresMouseEvents } && panels.filter(\.isKeyWindow).count == 1)
            try await Task.sleep(for: .milliseconds(100))
            picker.cancel()
        }
    }

    // 遮罩先于画面出现后的几种边界：缓存之后才打开的自有窗口、立即取消、画面未取完就确认。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MODASHOT_HOTKEY"] != nil))
    @MainActor func edges() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let settings = ScreenshotSettings(defaults: UserDefaults(suiteName: "modaShot.hotkey." + UUID().uuidString)!)
        let cache = DisplayCaptureCache()
        await DisplayCaptureCache.identify()
        #expect(DisplayCaptureCache.ownApp != nil)
        func content() async throws -> SCShareableContent {
            try await cache.content(mode: .shot, scope: .area, shortcut: nil, scroll: nil, settings: settings)
        }
        let first = try await content()
        #expect(try await content() === first)
        let screen = try #require(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) })
        let pin = NSPanel(contentRect: CGRect(x: screen.frame.midX, y: screen.frame.midY, width: 120, height: 80),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        pin.isReleasedWhenClosed = false
        // 高于系统弹窗，避免被遮住。
        pin.level = .statusBar
        pin.backgroundColor = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        pin.orderFrontRegardless()
        defer { pin.close() }
        try await Task.sleep(for: .milliseconds(200))
        var delivered: [CaptureSource?] = []
        func session(_ content: SCShareableContent, scope: Scope = .area) -> SelectionSession {
            SelectionSession(mode: .shot, scope: scope, content: content, settings: settings) { _, outcome in delivered.append(outcome.source) }
        }
        // 缓存不认得新窗口，必须重新取列表，窗口要留在冻结画面里。
        let next = try await content()
        #expect(next !== first)
        let picker = session(next)
        try await picker.present()
        let display = try #require(next.displays.first { $0.displayID == screen.displayID })
        let frozen = try #require(picker.frame(for: display))
        let sample = try frozen.cropped(to: CGRect(x: screen.frame.width / 2 + 20, y: screen.frame.height / 2 - 60, width: 20, height: 20))
        // 先把冻结帧的显示器色域转换到测试窗口设置的 sRGB，再比较通道值。
        let rgb = try #require(Artwork.bitmap(sample.width, sample.height, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)))
        rgb.draw(sample, in: CGRect(x: 0, y: 0, width: sample.width, height: sample.height))
        let image = try #require(rgb.makeImage())
        let color = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: 5, y: 5))
        #expect(color.redComponent > 0.95 && color.greenComponent < 0.05 && color.blueComponent > 0.95)
        if let dir = ProcessInfo.processInfo.environment["MODASHOT_HOTKEY_PROOF"],
            let view = NSApp.windows.compactMap({ ($0 as? SelectionPanel)?.selectionView }).first(where: { $0.session === picker && $0.screen == screen }),
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            try await Task.sleep(for: .milliseconds(300))
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("overlay.png"))
        }
        picker.cancel()
        #expect(delivered.count == 1 && delivered[0] == nil)
        // 遮罩刚出现就取消，不能报错，也不能再次弹出。
        let quick = session(next)
        let presenting = Task { try await quick.present() }
        while !NSApp.windows.contains(where: { ($0 as? SelectionPanel)?.selectionView?.session === quick && $0.isVisible }) { await Task.yield() }
        quick.cancel()
        try await presenting.value
        #expect(!NSApp.windows.contains { ($0 as? SelectionPanel)?.selectionView?.session === quick && $0.isVisible })
        #expect(delivered.count == 2)
        // 画面没取完就确认，等取完再交付冻结画面，不能改拍实时画面。
        let hasty = session(next, scope: .display)
        let showing = Task { try await hasty.present() }
        while !NSApp.windows.contains(where: { ($0 as? SelectionPanel)?.selectionView?.session === hasty && $0.isVisible }) { await Task.yield() }
        #expect(hasty.frame(for: display) == nil)
        hasty.confirm()
        try await showing.value
        for _ in 0..<50 where delivered.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(delivered.count == 3 && delivered.last??.frozen != nil)
    }
}
