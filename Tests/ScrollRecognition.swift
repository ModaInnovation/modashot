import AppKit
import Testing
@testable import modaShot

extension ScrollMosaic {
    func append(_ image: CGImage) throws -> Int? { try track(image) == .aligned ? progress.length : nil }
}

// 用合成长页面模拟浏览器和聊天窗口的滚动，固定栏画在视口上而不是页面里。
private struct ScrollScene {
    static let view = CGSize(width: 600, height: 600)
    let page: CGImage
    var side = 0
    var head = 0
    var horizontal = false

    init(side: Int = 0, head: Int = 0, horizontal: Bool = false) {
        self.side = side
        self.head = head
        self.horizontal = horizontal
        var seed: UInt64 = 7
        func random(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(n))
        }
        let long = 6000
        let size = horizontal ? CGSize(width: long, height: 600) : CGSize(width: 600, height: long)
        let g = Artwork.bitmap(Int(size.width), Int(size.height))!
        g.setFillColor(gray: 1, alpha: 1)
        g.fill(CGRect(origin: .zero, size: size))
        for row in stride(from: 12, to: Int(size.height) - 30, by: 23) {
            var x = side + 40
            let end = horizontal ? long - 20 : x + 120 + random(380 - side)
            while x < end {
                let width = 8 + random(45)
                g.setFillColor(gray: CGFloat(random(50)) / 100, alpha: 1)
                g.fill(CGRect(x: x, y: row, width: min(width, end - x), height: 9 + random(4)))
                x += width + 7
            }
        }
        page = g.makeImage()!
    }

    func frame(_ offset: Int) -> CGImage {
        let origin = horizontal ? CGPoint(x: offset, y: 0) : CGPoint(x: 0, y: offset)
        let part = page.cropping(to: CGRect(origin: origin, size: Self.view))!
        guard side > 0 || head > 0 else { return part }
        let g = Artwork.bitmap(600, 600)!
        g.draw(part, in: CGRect(origin: .zero, size: Self.view))
        func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ gray: CGFloat) {
            g.setFillColor(gray: gray, alpha: 1)
            g.fill(CGRect(x: x, y: 600 - y - h, width: w, height: h))
        }
        if side > 0 {
            box(0, 0, side, 600, 0.93)
            for index in 0..<26 { box(12, 14 + index * 22, 30 + (index * 37) % max(1, side - 50), 8, 0.3) }
        }
        if head > 0 {
            box(0, 0, 600, head, 0.85)
            box(20, head / 3, 150, head / 4, 0.2)
        }
        return g.makeImage()!
    }
}

private func pixels(_ image: CGImage) -> Data {
    let g = Artwork.bitmap(image.width, image.height)!
    g.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return g.makeImage()!.dataProvider!.data! as Data
}

@Suite("Scroll recognition")
struct ScrollRecognitionTests {
    @Test("Fixed sidebars and headers do not break matching", arguments: [(0, 0), (120, 0), (180, 0), (0, 60), (120, 60)])
    func fixedChrome(_ chrome: (Int, Int)) throws {
        let scene = ScrollScene(side: chrome.0, head: chrome.1)
        for base in [1900, 3100] {
            let first = try StripSamples(scene.frame(base), horizontal: false)
            for step in [1, 2, 7, 60, 150, 260, 380] {
                let ahead = first.shift(to: try StripSamples(scene.frame(base + step), horizontal: false))
                #expect(ahead == step, "位置 \(base)")
                let behind = first.shift(to: try StripSamples(scene.frame(base - step), horizontal: false))
                #expect(behind == -step, "位置 \(base)")
            }
            #expect(first.shift(to: try StripSamples(scene.frame(base), horizontal: false)) == 0)
        }
    }

    @Test("Losing overlap reports a recovery direction and resumes after scrolling back")
    func recovery() async throws {
        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(scene.frame(0)) == .aligned)
        #expect(try await mosaic.track(scene.frame(200)) == .aligned)
        #expect(try await mosaic.track(scene.frame(1400)) == .lost(.up))
        #expect(try await mosaic.track(scene.frame(1450)) == .lost(.up))
        #expect(await mosaic.progress.length == 800)
        for offset in [400, 700, 1000] { #expect(try await mosaic.track(scene.frame(offset)) == .aligned) }
        let image = try await mosaic.takeImage()
        #expect(pixels(image) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 1600))!))
    }

    @Test("Scrolling back over captured content is not an error and adds nothing")
    func revisit() async throws {
        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        for offset in [0, 200, 400, 600, 450, 250, 80, 250, 500, 640] {
            #expect(try await mosaic.track(scene.frame(offset)) == .aligned)
        }
        #expect(await mosaic.progress.length == 1240)
        let image = try await mosaic.takeImage()
        #expect(pixels(image) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 1240))!))
    }

    @Test("Small steps are merged and the uncommitted tail is kept")
    func smallSteps() async throws {
        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        for offset in stride(from: 0, through: 410, by: 41) { _ = try await mosaic.track(scene.frame(offset)) }
        let progress = await mosaic.progress
        #expect(progress.length == 1010 && progress.committed < 410 && progress.canUndo)
        let image = try await mosaic.takeImage()
        #expect(pixels(image) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 1010))!))
    }

    @Test("The initial direction follows the actual scroll, including a small bounce")
    func direction() async throws {
        let scene = ScrollScene()
        let up = ScrollMosaic(.down)
        for offset in [1000, 800, 600] { #expect(try await up.track(scene.frame(offset)) == .aligned) }
        #expect(await up.axis == .up)
        #expect(pixels(try await up.takeImage()) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 600, width: 600, height: 1000))!))

        let bounce = ScrollMosaic(.down)
        for offset in [1000, 980, 1100, 1300] { #expect(try await bounce.track(scene.frame(offset)) == .aligned) }
        #expect(await bounce.axis == .down)
        #expect(pixels(try await bounce.takeImage()) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 1000, width: 600, height: 900))!))

        let wide = ScrollScene(horizontal: true)
        let right = ScrollMosaic(.down)
        for offset in [0, 180, 360] { #expect(try await right.track(wide.frame(offset)) == .aligned) }
        #expect(await right.axis == .right)
        #expect(pixels(try await right.takeImage()) == pixels(wide.page.cropping(to: CGRect(x: 0, y: 0, width: 960, height: 600))!))
    }

    @Test("Overshooting is not misread as a direction change")
    func overshoot() async throws {
        let scene = ScrollScene()
        for base in stride(from: 0, through: 3600, by: 600) {
            let mosaic = ScrollMosaic(.down)
            _ = try await mosaic.track(scene.frame(base))
            #expect(try await mosaic.track(scene.frame(base + 1100)) == .lost(nil))
            #expect(await mosaic.axis == .down)
        }
    }

    @Test("A popup or animation over still content is not a scroll")
    func popup() async throws {
        let scene = ScrollScene()
        let still = scene.frame(900)
        let mosaic = ScrollMosaic(.down)
        _ = try await mosaic.track(still)
        // 大块弹窗允许暂时断开，但不能凭空增加长度，关闭后要能接上。
        for (box, aligned) in [(CGRect(x: 270, y: 270, width: 72, height: 90), true),
            (CGRect(x: 60, y: 300, width: 260, height: 200), false), (CGRect(x: 0, y: 20, width: 600, height: 120), true)] {
            let g = Artwork.bitmap(600, 600)!
            g.draw(still, in: CGRect(x: 0, y: 0, width: 600, height: 600))
            g.setFillColor(gray: 0.55, alpha: 1)
            g.fill(box)
            let result = try await mosaic.track(g.makeImage()!)
            #expect(result == .aligned || !aligned)
            #expect(await mosaic.progress.length == 600)
            #expect(try await mosaic.track(still) == .aligned)
        }
        #expect(await mosaic.progress.length == 600)
    }

    @Test("Undo drops the pending tail first and can continue")
    func undo() async throws {
        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        for offset in [0, 200, 280] { _ = try await mosaic.track(scene.frame(offset)) }
        #expect(await mosaic.progress.length == 880)
        #expect(try await mosaic.undo() == 800)
        _ = try await mosaic.track(scene.frame(390))
        #expect(await mosaic.progress.length == 990)
    }

    @Test("A fixed sidebar is trimmed from the output while plain margins stay")
    func sidebar() async throws {
        let scene = ScrollScene(side: 120, head: 60)
        let mosaic = ScrollMosaic(.down)
        for offset in [0, 200, 390, 610] { #expect(try await mosaic.track(scene.frame(offset)) == .aligned) }
        let image = try await mosaic.takeImage()
        #expect(image.width == 480 && image.height == 1210)

        let plain = ScrollMosaic(.down)
        let open = ScrollScene()
        for offset in [0, 200, 390, 610] { _ = try await plain.track(open.frame(offset)) }
        #expect(try await plain.takeImage().width == 600)
    }
}
