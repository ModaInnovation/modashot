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

    @Test("Speed zone normalizes Cocoa Y top-to-bottom and ramps quadratically past standby")
    func speedZoneNormalizationAndCurve() {
        let zone = CGRect(x: 100, y: 200, width: 148, height: 124)
        #expect(AutoScroll.normalizedY(for: CGPoint(x: 174, y: zone.maxY), in: zone) == 0)
        #expect(AutoScroll.normalizedY(for: CGPoint(x: 174, y: zone.minY), in: zone) == 1)
        let mid = AutoScroll.normalizedY(for: CGPoint(x: 174, y: zone.midY), in: zone)
        #expect(mid.map { abs($0 - 0.5) < 0.001 } == true)
        #expect(AutoScroll.normalizedY(for: CGPoint(x: zone.minX - 1, y: zone.midY), in: zone) == nil)
        #expect(AutoScroll.normalizedY(for: CGPoint(x: zone.midX, y: zone.maxY + 1), in: zone) == nil)

        #expect(AutoScroll.speed(for: 0) == 0)
        #expect(AutoScroll.speed(for: 0.139) == 0)
        #expect(abs(AutoScroll.speed(for: 0.14) - 45) < 0.01)
        let s1 = AutoScroll.speed(for: 0.35)
        let s2 = AutoScroll.speed(for: 0.65)
        let s3 = AutoScroll.speed(for: 1.0)
        #expect(s1 > 45 && s2 > s1 && abs(s3 - 460) < 0.01)
    }

    @Test("Speed zone accumulates subpixel ticks, caps jumps, honors backpressure, and stalls cleanly")
    func speedZoneDriverAndBackpressure() {
        let origin = ContinuousClock.now
        func at(_ ms: Int) -> ContinuousClock.Instant { origin + .milliseconds(ms) }
        let zone = CGRect(x: 0, y: 0, width: 148, height: 124)
        let standbyPoint = CGPoint(x: 74, y: zone.maxY - 124 * 0.08)
        let slowPoint = CGPoint(x: 74, y: zone.maxY - 124 * 0.1401)
        let fastPoint = CGPoint(x: 74, y: zone.minY)
        let outside = CGPoint(x: 200, y: 60)

        var auto = AutoScroll()
        if case .standby = auto.tick(pointer: standbyPoint, in: zone, extent: 600, position: 0, backpressured: false, now: at(0)) {} else {
            Issue.record("Expected standby inside top band")
        }
        var total = 0
        for step in 0..<30 {
            if case .scroll(let pts, _, _) = auto.tick(
                pointer: slowPoint, in: zone, extent: 600, position: step * 2, backpressured: false, dt: 1.0 / 30.0, now: at(step * 33)) {
                #expect(pts <= AutoScroll.maxTickStep(for: 600))
                total += pts
            } else {
                Issue.record("Expected scroll tick")
            }
        }
        #expect(abs(total - 45) <= 1)
        for extent in [40.0, 200, 600, 1400] {
            #expect(AutoScroll.maxTickStep(for: extent) == Int(min(24, max(4, (extent * 0.08).rounded()))))
        }
        if case .scroll(let fastPts, _, _) = auto.tick(
            pointer: fastPoint, in: zone, extent: 80, position: 60, backpressured: false, dt: 1.0 / 30.0, now: at(1000)) {
            #expect(fastPts <= AutoScroll.maxTickStep(for: 80))
        } else {
            Issue.record("Expected clamped fast tick")
        }
        #expect(auto.tick(pointer: outside, in: zone, extent: 600, position: 60, backpressured: false, now: at(1033)) == .idle)

        if case .paused = auto.tick(pointer: fastPoint, in: zone, extent: 600, position: 60, backpressured: true, now: at(1100)) {} else {
            Issue.record("Expected paused under backpressure")
        }
        // 背压期间不应触发到头判断。
        if case .paused = auto.tick(pointer: fastPoint, in: zone, extent: 600, position: 60, backpressured: true, now: at(4000)) {} else {
            Issue.record("Backpressure should reset stall clock")
        }
        _ = auto.tick(pointer: slowPoint, in: zone, extent: 600, position: 100, backpressured: false, now: at(4100))
        _ = auto.tick(pointer: slowPoint, in: zone, extent: 600, position: 140, backpressured: false, now: at(4500))
        if case .stalled(let moved, _) = auto.tick(pointer: slowPoint, in: zone, extent: 600, position: 140, backpressured: false, now: at(6600)) {
            #expect(moved == true)
        } else {
            Issue.record("Expected stalled(moved: true)")
        }
        // 退回顶部待机区也会清除 stalled，再向下移入时应立刻恢复滚动。
        if case .standby = auto.tick(pointer: standbyPoint, in: zone, extent: 600, position: 140, backpressured: false, now: at(6620)) {} else {
            Issue.record("Expected standby to clear stall")
        }
        if case .scroll = auto.tick(pointer: slowPoint, in: zone, extent: 600, position: 140, backpressured: false, now: at(6640)) {} else {
            Issue.record("Expected scroll after leaving standby")
        }
        #expect(auto.tick(pointer: outside, in: zone, extent: 600, position: 140, backpressured: false, now: at(6650)) == .idle)
        _ = auto.tick(pointer: slowPoint, in: zone, extent: 600, position: 140, backpressured: false, now: at(6700))
        if case .stalled(let moved, _) = auto.tick(pointer: slowPoint, in: zone, extent: 600, position: 140, backpressured: false, now: at(8800)) {
            #expect(moved == false)
        } else {
            Issue.record("Expected stalled(moved: false)")
        }
        #expect(ScrollFeed.maxBridgeBytes == 128 * 1024 * 1024)
        #expect(ScrollFeed.minKept == 4)
        #expect(ScrollFeed.bridgeLimit(frameBytes: 4_000_000) == 14)
        #expect(ScrollFeed.bridgeLimit(frameBytes: 60_000_000) == 4)
    }

    @Test("Wheel deltas follow the capture direction")
    func wheel() {
        #expect(AutoScroll.wheel(.down, points: 90) == (-90, 0))
        #expect(AutoScroll.wheel(.up, points: 90) == (90, 0))
        #expect(AutoScroll.wheel(.right, points: 90) == (0, -90))
        #expect(AutoScroll.wheel(.left, points: 90) == (0, 90))
    }

    @Test("Speed zone places stably inside region, avoids obstacles, shrinks on compact areas, and hides on tiny areas")
    func speedZonePlacement() {
        let region = CGRect(x: 100, y: 100, width: 800, height: 600)
        let standard = ScrollOverlayLayout.speedZoneFrame(in: region, avoiding: [.zero])
        #expect(standard == CGRect(x: 426, y: 122, width: 148, height: 124))
        // 避开底部的控制条和预览面板。
        let bottomBar = CGRect(x: 200, y: 110, width: 600, height: 140)
        let moved = ScrollOverlayLayout.speedZoneFrame(in: region, avoiding: [bottomBar])
        #expect(moved.map { region.contains($0) && !$0.intersects(bottomBar) } == true)
        // 紧凑选区缩小为 124x96。
        let compact = ScrollOverlayLayout.speedZoneFrame(in: CGRect(x: 0, y: 0, width: 220, height: 180), avoiding: [])
        #expect(compact?.size == ScrollOverlayLayout.compactSpeedZoneSize)
        // 过小选区自动隐藏。
        #expect(ScrollOverlayLayout.speedZoneFrame(in: CGRect(x: 0, y: 0, width: 179, height: 240), avoiding: []) == nil)
        #expect(ScrollOverlayLayout.speedZoneFrame(in: CGRect(x: 0, y: 0, width: 240, height: 139), avoiding: []) == nil)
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

    @Test("Scroll flow strings exist in the English catalog and axis SF Symbols resolve")
    func localization() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
        for key in [
            "单击窗口或拖动框选，松手开始　⇧ 先调整　Esc 取消", "单击开始长图　拖动框选", "自动滚动", "停止自动滚动",
            "自动滚动，可随时停止", "请先在系统设置中允许辅助功能", "已允许，可以开始自动滚动", "已滚到头 · ↩ 完成",
            "这里无法自动滚动，请手动滚动", "已放弃截图", "恢复", "恢复放弃的截图",
            "点按开启自动滚动", "需要辅助功能权限", "上慢下快 · 移出即停", "自动滚动中",
            "隐藏自动滚动区", "显示自动滚动区", "自动滚动速度控制区", "已滚到头", "请手动滚动", "已暂停",
        ] { #expect(table[key]?.isEmpty == false, "缺少英文：\(key)") }
        for axis in ScrollAxis.allCases {
            for symbol in [axis.symbol, axis.chevronSymbol, axis.circleSymbol] {
                #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "Missing SF Symbol: \(symbol)")
            }
        }
    }
}
