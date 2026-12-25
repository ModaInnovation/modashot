import AppKit

// 阅读冻结画面的原始像素，避免采到选区遮罩、光标工具或浮层。
struct PixelSample {
    let image: CGImage
    let offset: CGPoint
    let hex: String
    let rgb: String
    static let radius = 7

    init?(_ frame: FrozenFrame, at point: CGPoint) {
        guard CGRect(origin: .zero, size: frame.size).contains(point) else { return nil }
        let x = floor(point.x * CGFloat(frame.image.width) / frame.size.width)
        let y = floor(point.y * CGFloat(frame.image.height) / frame.size.height)
        let radius = CGFloat(Self.radius)
        let region = CGRect(x: x - radius, y: y - radius, width: radius * 2 + 1, height: radius * 2 + 1)
        let bounds = CGRect(x: 0, y: 0, width: frame.image.width, height: frame.image.height)
        let slice = region.intersection(bounds)
        guard let part = frame.image.cropping(to: slice),
            let buffer = Artwork.bitmap(part.width, part.height, colorSpace: frame.image.colorSpace)
        else { return nil }
        buffer.draw(part, in: CGRect(origin: .zero, size: slice.size))
        guard let image = buffer.makeImage(), let bytes = buffer.data else { return nil }
        self.image = image
        offset = CGPoint(x: slice.minX - region.minX, y: slice.minY - region.minY)
        // 放大镜位图保留原图色域；读出的 HEX/RGB 仅把单个采样像素转换到 sRGB。
        let index = Int(y - slice.minY) * buffer.bytesPerRow + Int(x - slice.minX) * 4
        let pixel = bytes.advanced(by: index).assumingMemoryBound(to: UInt8.self)
        let alpha = Int(pixel[3])
        var red = Int(pixel[0])
        var green = Int(pixel[1])
        var blue = Int(pixel[2])
        if alpha == 0 {
            (red, green, blue) = (0, 0, 0)
        } else if alpha < 255 {
            red = min(255, (red * 255 + alpha / 2) / alpha)
            green = min(255, (green * 255 + alpha / 2) / alpha)
            blue = min(255, (blue * 255 + alpha / 2) / alpha)
        }
        if let space = buffer.colorSpace, space.name != CGColorSpace.sRGB,
           let srgb = CGColorSpace(name: CGColorSpace.sRGB),
           let color = CGColor(
               colorSpace: space,
               components: [CGFloat(red) / 255, CGFloat(green) / 255, CGFloat(blue) / 255, 1]
           ),
           let converted = color.converted(to: srgb, intent: .defaultIntent, options: nil),
           let components = converted.components, components.count >= 3
        {
            red = Int((min(max(components[0], 0), 1) * 255).rounded())
            green = Int((min(max(components[1], 0), 1) * 255).rounded())
            blue = Int((min(max(components[2], 0), 1) * 255).rounded())
        }
        hex = String(format: "#%02X%02X%02X", red, green, blue)
        rgb = "rgb(\(red), \(green), \(blue))"
    }
}

final class PixelLoupe: NSView {
    private(set) var sample: PixelSample?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ frame: FrozenFrame, at point: CGPoint, in area: CGRect) {
        sample = PixelSample(frame, at: point)
        isHidden = sample == nil
        let x = point.x + 22 + bounds.width <= area.maxX ? point.x + 22 : point.x - bounds.width - 22
        let y = point.y + 22 + bounds.height <= area.maxY ? point.y + 22 : point.y - bounds.height - 22
        setFrameOrigin(CGPoint(x: max(0, x), y: max(0, y)))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let sample, let context = NSGraphicsContext.current?.cgContext else { return }
        let outerRect = bounds.insetBy(dx: 1, dy: 1)
        let shape = NSBezierPath(roundedRect: outerRect, xRadius: 15, yRadius: 15)
        NSColor(srgbRed: 28.0 / 255.0, green: 30.0 / 255.0, blue: 36.0 / 255.0, alpha: 0.88).setFill()
        shape.fill()
        NSColor.black.withAlphaComponent(0.35).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let innerShape = NSBezierPath(roundedRect: outerRect.insetBy(dx: 1, dy: 1), xRadius: 14, yRadius: 14)
        NSColor.white.withAlphaComponent(0.14).setStroke()
        innerShape.lineWidth = 1
        innerShape.stroke()
        let cell: CGFloat = 10
        let origin = CGPoint(x: 6, y: 6)
        context.saveGState()
        NSBezierPath(roundedRect: CGRect(origin: origin, size: CGSize(width: 150, height: 150)), xRadius: 10, yRadius: 10).addClip()
        context.interpolationQuality = .none
        context.drawUpright(sample.image, in: CGRect(x: origin.x + sample.offset.x * cell, y: origin.y + sample.offset.y * cell,
            width: CGFloat(sample.image.width) * cell, height: CGFloat(sample.image.height) * cell))
        context.restoreGState()
        let inset = CGFloat(PixelSample.radius) * cell
        let target = CGRect(origin: origin.offset(inset, inset), size: CGSize(width: cell, height: cell))
        context.setStrokeColor(NSColor.black.cgColor)
        context.stroke(target.insetBy(dx: -1, dy: -1), width: 2)
        context.setStrokeColor(NSColor.white.cgColor)
        context.stroke(target, width: 1)
        let label = NSAttributedString(string: "C  " + sample.hex + "   ⇧C  RGB", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)])
        label.draw(at: CGPoint(x: (bounds.width - label.size().width) / 2, y: 164))
    }
}
