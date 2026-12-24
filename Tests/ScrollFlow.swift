import AppKit
import SwiftUI
import Testing
@testable import modaShot

@Suite("Scroll flow")
struct ScrollFlowTests {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let visible = CGRect(x: 0, y: 70, width: 1440, height: 805)

    @Test("The live preview sits beside the region and never under the control bar", arguments: [false, true])
    func previewPlacement(_ horizontal: Bool) {
        let regions = [
            CGRect(x: 420, y: 150, width: 600, height: 500), CGRect(x: 20, y: 60, width: 500, height: 600),
            CGRect(x: 900, y: 60, width: 530, height: 600), CGRect(x: 300, y: 40, width: 700, height: 785),
            CGRect(x: 600, y: 400, width: 200, height: 90), CGRect(x: 0, y: 25, width: 1440, height: 805),
        ]
        for region in regions {
            let size = CGSize(width: 560, height: 72)
            let axis: ScrollAxis = horizontal ? .right : .down
            let bar = CGRect(origin: ScrollOverlayLayout.controlOrigin(
                barSize: size, region: region, axis: axis, screenFrame: screen, visibleFrame: visible), size: size)
            let frame = ScrollOverlayLayout.previewFrame(
                for: region, horizontal: horizontal, bar: bar, screenFrame: screen, visibleFrame: visible)
            #expect(visible.contains(frame), "\(region)")
            #expect(!frame.intersects(bar), "\(region)")
            #expect(horizontal ? frame.height == 160 : frame.width == 160)
        }
        // 旁边有空位时不遮挡选区，屏幕放满时贴在内侧。
        let target = ScrollOverlayLayout.screenRect(for: regions[0], on: screen)
        let beside = ScrollOverlayLayout.previewFrame(
            for: regions[0], horizontal: false, bar: .zero, screenFrame: screen, visibleFrame: visible)
        #expect(beside.minX == target.maxX + ScrollOverlayLayout.barGap && beside.height == target.height)
        let full = ScrollOverlayLayout.previewFrame(
            for: regions[5], horizontal: false, bar: .zero, screenFrame: screen, visibleFrame: visible)
        #expect(full.maxX > 1400 && full.intersects(ScrollOverlayLayout.screenRect(for: regions[5], on: screen)))
    }

    @Test("Auto-scroll waits for the page, stops at the end, and reports pages it cannot move")
    func autoScrollPacing() {
        let origin = ContinuousClock.now
        func at(_ ms: Int) -> ContinuousClock.Instant { origin + .milliseconds(ms) }
        var pace = AutoScroll(from: 500, now: origin)
        #expect(pace.next(position: 500, step: 100, now: at(0)) == .scroll)
        #expect(pace.next(position: 500, step: 100, now: at(50)) == .wait)
        #expect(pace.next(position: 540, step: 100, now: at(80)) == .wait)
        #expect(pace.next(position: 600, step: 100, now: at(110)) == .scroll)
        // 事件偶尔丢失时重发，不会永远等下去。
        #expect(pace.next(position: 600, step: 100, now: at(270)) == .scroll)
        #expect(pace.next(position: 700, step: 100, now: at(1900)) == .scroll)
        // 到底后的回弹不算新内容。
        #expect(pace.next(position: 690, step: 100, now: at(3000)) == .scroll)
        #expect(pace.next(position: 700, step: 100, now: at(3950)) == .stop(moved: true))
        var stuck = AutoScroll(from: 0, now: origin)
        #expect(stuck.next(position: 0, step: 100, now: at(0)) == .scroll)
        #expect(stuck.next(position: 0, step: 100, now: at(2100)) == .stop(moved: false))
        for extent in [80.0, 300, 600, 1400] { #expect(AutoScroll.step(for: extent) <= max(16, extent * 0.2)) }
    }

    @Test("The pointer starts inside the region and clear of the control bar")
    func autoScrollAnchor() {
        let region = CGRect(x: 0, y: 0, width: 1440, height: 800)
        #expect(AutoScroll.anchor(in: region, avoiding: .zero) == CGPoint(x: 720, y: 400))
        let bar = CGRect(x: 440, y: 360, width: 560, height: 72)
        let moved = AutoScroll.anchor(in: region, avoiding: bar)
        #expect(region.contains(moved) && !bar.contains(moved))
    }

    @Test("Wheel deltas follow the capture direction")
    func wheel() {
        #expect(AutoScroll.wheel(.down, points: 90) == (-90, 0))
        #expect(AutoScroll.wheel(.up, points: 90) == (90, 0))
        #expect(AutoScroll.wheel(.right, points: 90) == (0, -90))
        #expect(AutoScroll.wheel(.left, points: 90) == (0, 90))
    }

    @Test("The floating auto-scroll button avoids the pointer, the bar and small areas")
    func autoButtonPlacement() {
        let region = CGRect(x: 100, y: 100, width: 800, height: 600)
        let size = CGSize(width: 150, height: 44)
        #expect(AutoScroll.button(size, in: region, avoiding: [.zero], pointer: .zero) == CGPoint(x: 425, y: 124))
        let top = CGPoint(x: 425, y: 632)
        #expect(AutoScroll.button(size, in: region, avoiding: [], pointer: CGPoint(x: 500, y: 140)) == top)
        #expect(AutoScroll.button(size, in: region, avoiding: [CGRect(x: 300, y: 110, width: 400, height: 60)], pointer: .zero) == top)
        #expect(AutoScroll.button(size, in: CGRect(x: 0, y: 0, width: 160, height: 600), avoiding: [], pointer: .zero) == nil)
    }

    @Test("Discarded captures can be restored once, and are dropped when replaced or expired")
    @MainActor func discardedCapture() async throws {
        let hold = DiscardedCapture()
        var restored = 0
        var dropped = 0
        hold.keep(restore: { restored += 1 }, drop: { dropped += 1 })
        hold.take()?()
        #expect(restored == 1 && dropped == 0 && !hold.available && hold.take() == nil)
        hold.keep(restore: {}, drop: { dropped += 1 })
        hold.keep(lifetime: .milliseconds(20), restore: {}, drop: { dropped += 1 })
        #expect(dropped == 1 && hold.available)
        for _ in 0..<100 where hold.available { try await Task.sleep(for: .milliseconds(20)) }
        #expect(dropped == 2 && !hold.available)
    }

    @Test("A screen change notification without a display change leaves captures alone")
    @MainActor func dockResizeKeepsCapture() throws {
        let suite = "modaShot.screens." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = Studio(defaults: defaults)
        studio.discarded.keep(restore: {})
        studio.screensChanged()
        #expect(studio.discarded.available)
        studio.screenLayout = ["unplugged"]
        studio.screensChanged()
        #expect(!studio.discarded.available && studio.screenLayout == Studio.currentScreenLayout())
    }

    @Test("Scrolling captures land in the preview, keeping copy, save and direct annotation")
    func landing() {
        #expect(ScreenshotAction.clipboard.landingInPreview == .copyAndPreview)
        #expect(ScreenshotAction.file.landingInPreview == ScreenshotAction(destination: .preview, saves: true))
        #expect(ScreenshotAction.copyAndPreview.landingInPreview == .copyAndPreview)
        #expect(ScreenshotAction.annotate.landingInPreview == .annotate)
    }

    @Test("Long images fill the card width and keep every row across tiles")
    @MainActor func longCard() async throws {
        let g = try #require(Artwork.bitmap(600, 9000))
        for row in 0..<9 {
            g.setFillColor(gray: CGFloat(row + 1) / 10, alpha: 1)
            g.fill(CGRect(x: 0, y: 9000 - (row + 1) * 1000, width: 600, height: 1000))
        }
        let image = try #require(g.makeImage())
        let tiles = LongImage.tiles(image, axis: .vertical, cross: 400)
        #expect(tiles.count == 3 && tiles.allSatisfy { $0.width == 400 && $0.height <= 2048 })
        #expect(abs(tiles.reduce(0) { $0 + $1.height } - 6000) <= 2)
        let top = try #require(NSBitmapImageRep(cgImage: tiles[0]).colorAt(x: 200, y: 20))
        let bottom = try #require(NSBitmapImageRep(cgImage: tiles[2]).colorAt(x: 200, y: tiles[2].height - 20))
        #expect(top.redComponent < 0.2 && bottom.redComponent > 0.8)

        let suite = "modaShot.longCard." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        func card(_ w: Int, _ h: Int) -> PreviewCard {
            let sample = Artwork.bitmap(w, h)!.makeImage()!
            let entry = PhotoEntry(name: "长图", source: sample, url: URL(fileURLWithPath: "/dev/null"))
            return PreviewCard(Recent(media: .image(entry)), image: sample, settings: settings)
        }
        let tall = card(1200, 24000)
        #expect(tall.longAxis == .vertical && tall.size == CGSize(width: 200, height: 300))
        #expect(card(8000, 800).longAxis == .horizontal)
        #expect(card(1200, 800).longAxis == nil && card(900, 1600).longAxis == nil)
        for _ in 0..<100 where tall.tiles.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(tall.tiles.count == 4)
    }

    @Test("Scroll flow strings exist in the English catalog")
    func localization() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
        for key in [
            "单击窗口或拖动框选，松手开始　⇧ 先调整　Esc 取消", "单击开始长图　拖动框选", "自动滚动", "停止自动滚动",
            "自动滚动，可随时停止", "请先在系统设置中允许辅助功能", "已允许，可以开始自动滚动", "已滚到头 · ↩ 完成",
            "这里无法自动滚动，请手动滚动", "指针移出选区，已停止自动滚动", "指针移出选区即停止", "停留或点按开始自动滚动",
            "已放弃截图", "恢复", "恢复放弃的截图",
        ] { #expect(table[key]?.isEmpty == false, "缺少英文：\(key)") }
    }
}
