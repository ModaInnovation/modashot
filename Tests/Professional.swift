import AppKit
import ScreenCaptureKit

extension Smoke {
    @MainActor static func page(_ axis: ScrollAxis) throws -> CGImage {
        let width = axis == .right ? 1800 : 800
        let height = axis == .right ? 550 : 1800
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
        if axis == .right {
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
    @MainActor static func liveScroll(_ axis: ScrollAxis, page: CGImage) async throws {
        guard let screen = NSScreen.main else { throw ShotError("缺少显示器。") }
        let scale = screen.backingScaleFactor
        let pixels =
            axis == .right ? CGSize(width: 800, height: page.height) : CGSize(width: page.width, height: 800)
        let rect = CGRect(x: 40, y: 110, width: pixels.width / scale, height: pixels.height / scale)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        defer { window.close() }
        let view = NSImageView(frame: CGRect(origin: .zero, size: rect.size))
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        func display(_ origin: CGFloat) {
            let offset = axis == .right ? CGPoint(x: origin, y: 0) : CGPoint(x: 0, y: origin)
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
        session.done = true
        let image = try await run.value
        try check(image.width == page.width && image.height == page.height, "实机拼接尺寸错误。")
        try Artwork.write(image, to: url(axis == .right ? "live-wide.png" : "live-long.png"))
        print("ScreenCaptureKit 连续采样通过", axis.rawValue, image.width, image.height)
    }
    @MainActor static func professionalChecks(live: Bool = true) async throws {
        for axis in ScrollAxis.allCases {
            let full = try page(axis)
            let mosaic = ScrollMosaic(axis)
            for start in [0, 205, 205, 524, 782, 1000] {
                let box =
                    axis == .right
                    ? CGRect(x: start, y: 0, width: 800, height: full.height)
                    : CGRect(x: 0, y: start, width: full.width, height: 800)
                let length = try await mosaic.append(full.cropping(to: box)!)
                try check(length == start + 800, "\(axis.rawValue)偏移错误，期望 \(start + 800)，得到 \(length ?? -1)。")
            }
            let result = try await mosaic.finish()
            try check(
                result.width == full.width && result.height == full.height
                    && result.dataProvider!.data! as Data == full.dataProvider!.data! as Data,
                "\(axis.rawValue)像素不一致。")
            try Artwork.write(result, to: url(axis == .right ? "wide.png" : "long.png"))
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
