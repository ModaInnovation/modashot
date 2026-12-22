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

    private func play(_ page: CGImage, _ offsets: [Int], view: Int, chrome: ((CGImage) -> CGImage)? = nil) async throws -> (image: CGImage, end: Int) {
        let mosaic = ScrollMosaic(.down)
        var end = offsets[0]
        for offset in offsets {
            let frame = page.cropping(to: CGRect(x: 0, y: offset, width: page.width, height: view))!
            if try await mosaic.track(chrome?(frame) ?? frame) == .aligned { end = max(end, offset) }
        }
        return (try await mosaic.takeImage(), end)
    }

    @Test("Ruled tables with sparse columns never join on the wrong row", arguments: [(2, 48, 97), (3, 42, 55), (3, 60, 20), (5, 48, 150)])
    func ruledTable(_ table: (Int, Int, Int)) async throws {
        let (columns, height, step) = table
        let page = drawPage(1200, height * 70) {
            for row in 0..<70 {
                fillBox(0, row * height, 1200, 2, 0.86)
                drawText("\(row + 1)", 20, row * height + 8, 22)
                for column in 1..<columns { drawText("\(100 + (row * 7919 + column * 104_729) % 900)", 20 + column * 200, row * height + 8, 22) }
            }
        }
        let (image, end) = try await play(page, Array(stride(from: 0, through: 1200, by: step)), view: 900)
        #expect(end > 900)
        #expect(pixels(image) == pixels(page.cropping(to: CGRect(x: 0, y: 0, width: 1200, height: end + 900))!))
    }

    @Test("Narrow content in a wide region is tracked instead of treated as still")
    func narrowContent() async throws {
        let page = drawPage(2400, 32 * 110) {
            for row in 0..<110 {
                let long = (0..<8).map { "word\((row * 31 + $0 * 17) % 97)" }.joined(separator: " ")
                drawText(row > 25 && row < 85 ? "f\(row * 7919 % 9973).txt" : "\(row) " + long, 10, row * 32, 24, mono: true)
            }
        }
        let (image, end) = try await play(page, Array(stride(from: 0, through: 64 * 32, by: 96)), view: 1280)
        #expect(end >= 60 * 32)
        #expect(pixels(image) == pixels(page.cropping(to: CGRect(x: 0, y: 0, width: 2400, height: end + 1280))!))
    }

    @Test("Repeated log prefixes are content, not a fixed sidebar", arguments: [96, 45])
    func logPrefix(_ step: Int) async throws {
        let page = drawPage(1400, 32 * 80) {
            for row in 0..<80 {
                let tail = (0..<6).map { "item\((row * 37 + $0 * 13) % 89)" }.joined(separator: " ")
                drawText("2026-12-22 INFO  worker-1  " + tail, 10, row * 32, 24, mono: true)
            }
        }
        let (image, end) = try await play(page, Array(stride(from: 0, through: 1440, by: step)), view: 960)
        #expect(end >= 1390)
        #expect(pixels(image) == pixels(page.cropping(to: CGRect(x: 0, y: 0, width: 1400, height: end + 960))!))
    }

    @Test("A tall fixed header is neither stamped into the body nor used to trim the sides", arguments: [200, 250, 290])
    func tallHeader(_ height: Int) async throws {
        let page = drawPage(1200, 2400) {
            for row in 0..<54 { drawText("\(row) " + (0..<6).map { "text\((row * 41 + $0 * 23) % 101)" }.joined(separator: " "), 10, row * 44, 26) }
        }
        let (image, end) = try await play(page, [0, 200, 440, 590, 800, 1000], view: 900) { frame in
            drawPage(1200, 900) {
                NSGraphicsContext.current!.cgContext.drawUpright(frame, in: CGRect(x: 0, y: 0, width: 1200, height: 900))
                fillBox(0, 0, 1200, height, 0.9)
                for row in 0..<(height / 50) { drawText("HEADER \(row) pinned toolbar across the whole region width", 10, 8 + row * 50, 28) }
            }
        }
        #expect(end == 1000 && image.width == 1200 && image.height == 1900)
        let body = CGRect(x: 0, y: height, width: 1200, height: 1900 - height)
        #expect(pixels(image.cropping(to: body)!) == pixels(page.cropping(to: body)!))
    }
}

private func drawPage(_ width: Int, _ height: Int, _ body: () -> Void) -> CGImage {
    let g = Artwork.bitmap(width, height)!
    g.setFillColor(gray: 1, alpha: 1)
    g.fill(CGRect(x: 0, y: 0, width: width, height: height))
    g.translateBy(x: 0, y: CGFloat(height))
    g.scaleBy(x: 1, y: -1)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
    body()
    return g.makeImage()!
}
private func drawText(_ text: String, _ x: Int, _ y: Int, _ size: CGFloat, mono: Bool = false) {
    let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : NSFont.systemFont(ofSize: size)
    (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: NSColor(white: 0.1, alpha: 1)])
}
private func fillBox(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ gray: CGFloat) {
    NSColor(white: gray, alpha: 1).setFill()
    NSRect(x: x, y: y, width: width, height: height).fill()
}
