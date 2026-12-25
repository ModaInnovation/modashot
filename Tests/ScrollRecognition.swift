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
                #expect(ahead == .moved(step), "位置 \(base)")
                let behind = first.shift(to: try StripSamples(scene.frame(base - step), horizontal: false))
                #expect(behind == .moved(-step), "位置 \(base)")
            }
            #expect(first.shift(to: try StripSamples(scene.frame(base), horizontal: false)) == .still)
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

    // 模拟采集流的一帧，颜色整体略暗。
    private func streamed(_ image: CGImage) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, nil, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let g = try #require(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        let box = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        g.draw(image, in: box)
        g.setFillColor(gray: 0, alpha: 0.015)
        g.fill(box)
        return buffer
    }

    @Test("Stream frames bridge sudden jumps without leaking their colors into the result")
    func bridge() async throws {
        let scene = ScrollScene()
        // 两张截图还有重叠时，流帧只用来推算位移，成图必须逐字节一致。
        var mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(scene.frame(0)) == .aligned)
        #expect(try await mosaic.track(scene.frame(500)) != .aligned)
        #expect(try await mosaic.track(scene.frame(500), through: [streamed(scene.frame(250))]) == .aligned)
        #expect(try await mosaic.track(scene.frame(800)) == .aligned)
        var image = try await mosaic.takeImage()
        #expect(pixels(image) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 1400))!))
        // 中间一段没有截图拍到，才用流帧补上，位置仍然准确。
        mosaic = ScrollMosaic(.down)
        _ = try await mosaic.track(scene.frame(0))
        #expect(try await mosaic.track(
            scene.frame(900), through: [streamed(scene.frame(300)), streamed(scene.frame(600))]) == .aligned)
        image = try await mosaic.takeImage()
        #expect(image.height == 1500)
        func part(_ image: CGImage, _ y: Int, _ height: Int) -> CGImage {
            image.cropping(to: CGRect(x: 0, y: y, width: 600, height: height))!
        }
        for y in [0, 1200] { #expect(pixels(part(image, y, 300)) == pixels(part(scene.page, y, 300))) }
        let middle = try StripSamples(part(scene.page, 450, 600), horizontal: false)
        #expect(middle.shift(to: try StripSamples(part(image, 450, 600), horizontal: false)) == .still)
    }

    @Test("Capture pacing keeps overlap and never waits while speeding up or scrolling fast")
    @MainActor func pacing() {
        #expect(ScrollCapture.pause(extent: 1000, speed: 500, before: 500) == 0.1)
        #expect(ScrollCapture.pause(extent: 1000, speed: 600, before: 600) == 0.1)
        #expect(ScrollCapture.pause(extent: 1000, speed: 650, before: 650) == 0)
        #expect(ScrollCapture.pause(extent: 1000, speed: 5000, before: 5000) == 0)
        #expect(ScrollCapture.pause(extent: 1000, speed: 2000, before: 500) == 0)
        #expect(ScrollCapture.pause(extent: 1000, speed: 0, before: 0) == 0.1)
    }

    // 预览与原页面同一段按相同比例缩小后比较，返回平均灰度差。
    private func difference(_ glimpse: ScrollMosaic.Glimpse, _ page: CGImage, _ box: CGRect) -> Double {
        let w = glimpse.image.width, h = glimpse.image.height
        func gray(_ image: CGImage) -> [UInt8] {
            let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            g.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return Array(UnsafeBufferPointer(start: g.data!.assumingMemoryBound(to: UInt8.self), count: w * h))
        }
        let a = gray(glimpse.image), b = gray(page.cropping(to: box)!)
        return zip(a, b).reduce(0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(a.count)
    }

    @Test("The live preview shows pending content and follows the viewport back")
    func glimpse() async throws {
        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        _ = try await mosaic.track(scene.frame(0))
        // 位移不足四分之一屏还没落块，预览也要立即跟上。
        #expect(try await mosaic.track(scene.frame(60)) == .aligned)
        var shown = try await mosaic.glimpse(ratio: 3)
        #expect(difference(shown, scene.page, CGRect(x: 0, y: 0, width: 600, height: 660)) < 6)
        #expect(abs(shown.viewport.minY - 60.0 / 660) < 0.01 && abs(shown.viewport.maxY - 1) < 0.01)
        for offset in stride(from: 300, through: 3000, by: 300) { _ = try await mosaic.track(scene.frame(offset)) }
        shown = try await mosaic.glimpse(ratio: 3)
        // 长图再长，预览也只画显示得下的一段。
        #expect(shown.image.width == 320 && shown.image.height == 960)
        #expect(difference(shown, scene.page, CGRect(x: 0, y: 1800, width: 600, height: 1800)) < 6)
        for offset in stride(from: 2700, through: 300, by: -300) {
            #expect(try await mosaic.track(scene.frame(offset)) == .aligned)
        }
        shown = try await mosaic.glimpse(ratio: 3)
        #expect(difference(shown, scene.page, CGRect(x: 0, y: 0, width: 600, height: 1800)) < 6)
        #expect(abs(shown.viewport.minY - 300.0 / 1800) < 0.01)
        #expect(await mosaic.progress.length == 3600)
    }

    @Test("The live preview keeps orientation when scrolling up, left or right", arguments: [ScrollAxis.up, .right, .left])
    func glimpseDirections(_ axis: ScrollAxis) async throws {
        let scene = ScrollScene(horizontal: axis.horizontal)
        let mosaic = ScrollMosaic(axis)
        for step in [0, 200, 400, 600, 800] {
            #expect(try await mosaic.track(scene.frame(axis.backward ? 3000 - step : 3000 + step)) == .aligned)
        }
        let low = axis.backward ? 2200 : 3000
        let box = axis.horizontal ? CGRect(x: low, y: 0, width: 1400, height: 600)
            : CGRect(x: 0, y: low, width: 600, height: 1400)
        let shown = try await mosaic.glimpse(ratio: 3)
        // 密集条纹缩小后本身有采样误差，因此与错开 8 像素时的差异相比，而不是只看绝对值。
        let gap = difference(shown, scene.page, box)
        for slip in [-8.0, 8] {
            let moved = box.offsetBy(dx: axis.horizontal ? slip : 0, dy: axis.horizontal ? 0 : slip)
            let wrong = difference(shown, scene.page, moved)
            #expect(gap * 2 < wrong, "\(axis) \(gap) \(wrong)")
        }
        // 片段交界不能透出底色。
        let alpha = try #require(shown.image.dataProvider?.data as Data?)
        let row = shown.image.bytesPerRow
        let opaque = (0..<shown.image.height).allSatisfy { y in
            (0..<shown.image.width).allSatisfy { alpha[y * row + $0 * 4 + 3] == 255 }
        }
        #expect(opaque, "\(axis)")
        let view = shown.viewport
        let edge = axis.horizontal ? (view.minX, view.maxX) : (view.minY, view.maxY)
        #expect(axis.backward ? abs(edge.0) < 0.01 : abs(edge.1 - 1) < 0.01, "\(axis)")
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

    @Test("Translucent sticky headers and moving scrollbars stay aligned without losing overlap")
    func translucentHeaderAndScrollbar() async throws {
        let scene = ScrollScene()
        func renderFrame(offset: Int, view: Int, head: Int, foot: Int, drift: CGFloat) -> CGImage {
            let part = scene.page.cropping(to: CGRect(x: 0, y: offset, width: 600, height: view))!
            let g = Artwork.bitmap(600, view)!
            g.draw(part, in: CGRect(x: 0, y: 0, width: 600, height: view))
            func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ gray: CGFloat) {
                g.setFillColor(gray: gray, alpha: 1)
                g.fill(CGRect(x: x, y: view - y - h, width: w, height: h))
            }
            fill(0, 0, 600, head, min(1, 0.84 + drift))
            fill(24, max(4, head / 3), 180, max(6, head / 4), min(1, 0.22 + drift))
            if foot > 0 {
                fill(0, view - foot, 600, foot, min(1, 0.84 + drift))
                fill(24, view - foot + max(4, foot / 3), 160, max(6, foot / 4), min(1, 0.24 + drift))
            }
            let thumbY = min(view - 70, 20 + offset / 3)
            fill(584, thumbY, 12, 60, 0.35)
            return g.makeImage()!
        }
        let mosaic = ScrollMosaic(.down)
        let offsets = [0, 180, 360, 540]
        for (index, offset) in offsets.enumerated() {
            let drift: CGFloat = index.isMultiple(of: 2) ? 0 : 0.016
            #expect(try await mosaic.track(renderFrame(offset: offset, view: 600, head: 70, foot: 0, drift: drift)) == .aligned)
        }
        let stitched = try await mosaic.takeImage()
        #expect(stitched.height == 1140)
        let body = CGRect(x: 0, y: 70, width: 560, height: 1070)
        #expect(pixels(stitched.cropping(to: body)!) == pixels(scene.page.cropping(to: body)!))

        // 短选区同时含固定顶栏与底栏（占比超过 55%）时仍继续拼接。
        let short = ScrollMosaic(.down)
        for (index, offset) in [0, 50, 100].enumerated() {
            let drift: CGFloat = index.isMultiple(of: 2) ? 0 : 0.016
            #expect(try await short.track(renderFrame(offset: offset, view: 320, head: 100, foot: 80, drift: drift)) == .aligned)
        }
        #expect(await short.progress.length == 420)
    }

    @Test("Repeating chat rows and whitespace hold calmly without backward jumps or false warnings")
    func repeatingChatAndWhitespace() async throws {
        let chat = drawPage(600, 1800) {
            for row in 0..<36 {
                fillBox(20, row * 50 + 6, 360, 36, 0.90)
                drawText("OK message bubble", 34, row * 50 + 14, 18)
            }
        }
        let chat0 = try StripSamples(chat.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 600))!, horizontal: false)
        // 半行位移确保帧内容不同（不走 bytes == next.bytes），但多个周期偏移得分相同。
        let chat25 = try StripSamples(chat.cropping(to: CGRect(x: 0, y: 25, width: 600, height: 600))!, horizontal: false)
        #expect(chat0.shift(to: chat25) == .ambiguous)
        #expect(chat0.shift(to: chat25, preferred: .ahead) == .ambiguous)

        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(scene.frame(0)) == .aligned)
        #expect(try await mosaic.track(scene.frame(200)) == .aligned)
        let positionBefore = await mosaic.progress.position
        let blank = drawPage(600, 600) {}
        let blankResult = try await mosaic.track(blank)
        #expect(blankResult == .hold)
        #expect(await mosaic.progress.position == positionBefore)

        // 非周期对称窗口 [U, V] 与 [V, U]（顶/底带各不匹配），无先验时判为模糊，有先验时稳定偏向指定方向。
        func bandFrame(top: Int, upper: Int, lower: Int, bottom: Int) -> CGImage {
            let g = Artwork.bitmap(600, 600)!
            let slices: [(Int, Int, Int)] = [(top, 50, 550), (upper, 250, 300), (lower, 250, 50), (bottom, 50, 0)]
            for (srcY, h, dstY) in slices {
                let slice = scene.page.cropping(to: CGRect(x: 0, y: srcY, width: 600, height: h))!
                g.draw(slice, in: CGRect(x: 0, y: dstY, width: 600, height: h))
            }
            return g.makeImage()!
        }
        let a = try StripSamples(bandFrame(top: 1000, upper: 0, lower: 500, bottom: 1100), horizontal: false)
        let b = try StripSamples(bandFrame(top: 1200, upper: 500, lower: 0, bottom: 1300), horizontal: false)
        #expect(a.shift(to: b, preferred: nil) == .ambiguous)
        #expect(a.shift(to: b, preferred: .ahead) == .moved(250))
        #expect(a.shift(to: b, preferred: .behind) == .moved(-250))
    }

    @Test("Mostly-white pages with narrow muted content and fixed sidebars with narrow tokens do not stall")
    func narrowMutedAndSidebarTokensDoNotFalseMask() async throws {
        // (a) 大面积留白 + 窄浅灰时间戳/柔和气泡（宽度约 3~6%，相邻列对比度低于 6）。
        let muted = drawPage(600, 2400) {
            for row in 0..<60 {
                let y = row * 40 + 10
                let x = 30 + (row * 97) % 480
                let w = 22 + (row * 13) % 14
                for step in 0..<3 {
                    let gray: CGFloat = 0.99 - CGFloat(step + 1) * 0.015
                    fillBox(x - (2 - step) * 2, y, w + (2 - step) * 4, 14, gray)
                }
            }
        }
        let mutedMosaic = ScrollMosaic(.down)
        for offset in [0, 120, 240, 360, 480] {
            #expect(try await mutedMosaic.track(muted.cropping(to: CGRect(x: 0, y: offset, width: 600, height: 600))!) == .aligned)
        }
        #expect(await mutedMosaic.progress.length == 1080)

        // (b) 左侧固定竖向侧栏（提供稳定边缘）+ 右侧窄高对比度滚动字符（10~14px，约 2~3 列）。
        let body = drawPage(600, 2400) {
            for row in 0..<60 {
                let x = 180 + (row * 137) % 320
                fillBox(x, row * 40 + 10, 12, 16, 0.08)
            }
        }
        func withSidebar(_ offset: Int) -> CGImage {
            let part = body.cropping(to: CGRect(x: 0, y: offset, width: 600, height: 600))!
            let g = Artwork.bitmap(600, 600)!
            g.draw(part, in: CGRect(x: 0, y: 0, width: 600, height: 600))
            g.setFillColor(gray: 0.92, alpha: 1)
            g.fill(CGRect(x: 0, y: 0, width: 140, height: 600))
            for i in 0..<24 {
                g.setFillColor(gray: 0.25, alpha: 1)
                g.fill(CGRect(x: 16, y: i * 25 + 6, width: 40 + (i * 19) % 70, height: 8))
            }
            return g.makeImage()!
        }
        let sidebarMosaic = ScrollMosaic(.down)
        for offset in [0, 150, 300, 450, 600] {
            #expect(try await sidebarMosaic.track(withSidebar(offset)) == .aligned)
        }
        let sidebarProgress = await sidebarMosaic.progress
        #expect(sidebarProgress.length == 1200)
        let stitched = try await sidebarMosaic.takeImage()
        let contentBox = CGRect(x: 140, y: 0, width: stitched.width - 140, height: 1200)
        let sourceBox = CGRect(x: 140, y: 0, width: stitched.width - 140, height: 1200)
        #expect(pixels(stitched.cropping(to: contentBox)!) == pixels(body.cropping(to: sourceBox)!))
    }

    @Test("Deep bridge recovers longer jumps and rolls back atomically when alignment fails")
    func deepBridgeAndAtomicRollback() async throws {
        #expect(ScrollFeed.kept == 14)
        let scene = ScrollScene()
        var mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(scene.frame(0)) == .aligned)
        let frames = (1...9).map { try! streamed(scene.frame($0 * 240)) }
        #expect(try await mosaic.track(scene.frame(2400), through: frames) == .aligned)
        #expect(await mosaic.progress.length == 3000)

        // 桥接链无法接回目标精确帧时（含跨提交阈值和反向改轴），不污染任何状态。
        mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(scene.frame(0)) == .aligned)
        let commitCrossingBridge = [try streamed(scene.frame(300)), try streamed(scene.frame(600))]
        #expect(try await mosaic.track(scene.frame(1800), through: commitCrossingBridge) == .lost(nil))
        let afterFail = await mosaic.progress
        #expect(afterFail.axis == .down && afterFail.committed == 0 && afterFail.position == 0 && afterFail.length == 600 && !afterFail.canUndo)
        #expect(try await mosaic.track(scene.frame(200)) == .aligned)
        let clean = try await mosaic.takeImage()
        #expect(pixels(clean) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 800))!))

        mosaic = ScrollMosaic(.down)
        #expect(try await mosaic.track(scene.frame(1000)) == .aligned)
        let flippingBridge = [try streamed(scene.frame(700)), try streamed(scene.frame(400))]
        #expect(try await mosaic.track(scene.frame(3000), through: flippingBridge) == .lost(nil))
        let afterFlipFail = await mosaic.progress
        #expect(afterFlipFail.axis == .down && afterFlipFail.committed == 0 && afterFlipFail.position == 0 && afterFlipFail.length == 600 && !afterFlipFail.canUndo)
        #expect(try await mosaic.track(scene.frame(1200)) == .aligned)
        let cleanAfterFlip = try await mosaic.takeImage()
        #expect(pixels(cleanAfterFlip) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 1000, width: 600, height: 800))!))
    }

    @Test("Recovery relocks against earlier committed steps when scrolling back past previous")
    func multiStepRecoveryRelock() async throws {
        let scene = ScrollScene()
        let mosaic = ScrollMosaic(.down)
        for offset in [0, 200, 400, 600, 800] {
            #expect(try await mosaic.track(scene.frame(offset)) == .aligned)
        }
        #expect(try await mosaic.track(scene.frame(1600)) == .lost(.up))
        // 往回滚越过 previous (800)，直接落回较早锚点 (200) 附近。
        #expect(try await mosaic.track(scene.frame(200)) == .aligned)
        #expect(await mosaic.progress.position == 200)
        for offset in [400, 600, 800, 1000] {
            #expect(try await mosaic.track(scene.frame(offset)) == .aligned)
        }
        let image = try await mosaic.takeImage()
        #expect(pixels(image) == pixels(scene.page.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 1600))!))
    }

    @Test("Short overscroll bounces inside grace period do not trigger matchFailed warnings")
    @MainActor func overscrollBounceDoesNotFalseWarn() {
        let start = ContinuousClock.now
        let capture = ScrollCapture(.down)
        capture.recordAligned(now: start)
        // 先停留 >= 500ms 再出现短时回弹：宽限期必须从 firstLostAt 而非 lastAlignedAt 起算。
        capture.recordLost(.up, now: start + .milliseconds(600))
        capture.recordLost(.up, now: start + .milliseconds(700))
        capture.recordLost(.up, now: start + .milliseconds(820))
        #expect(!capture.matchFailed && !capture.recovery && capture.recoveryAxis == nil)
        capture.recordAligned(now: start + .milliseconds(860))
        #expect(!capture.matchFailed)

        capture.recordLost(.up, now: start + .milliseconds(1000))
        capture.recordLost(.up, now: start + .milliseconds(1250))
        capture.recordLost(.up, now: start + .milliseconds(1450))
        #expect(capture.matchFailed && capture.recovery && capture.recoveryAxis == .up)

        #expect(ScrollCapture.shouldSettleOnFinish(lastTracking: .aligned, hasCommitted: false))
        #expect(ScrollCapture.shouldSettleOnFinish(lastTracking: .hold, hasCommitted: false))
        #expect(ScrollCapture.shouldSettleOnFinish(lastTracking: .lost(.up), hasCommitted: true))
        #expect(!ScrollCapture.shouldSettleOnFinish(lastTracking: .lost(.up), hasCommitted: false))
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
