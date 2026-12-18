import AppKit

extension Mark {
    var dimensions: String {
        let width = Int(abs(a.x - b.x).rounded()), height = Int(abs(a.y - b.y).rounded())
        if min(width, height) == 0 { return "\(max(width, height)) px" }
        return "\(width) × \(height) px"
    }

    func drawMeasurement(in context: CGContext, unit: CGFloat, bounds: CGRect) {
        let box = CGRect(a, b)
        let cap = 5 * unit
        if box.width < 0.5 || box.height < 0.5 {
            let horizontal = box.width > box.height
            let x = horizontal ? 0 : cap
            let y = horizontal ? cap : 0
            context.strokeLineSegments(between: [a, b, a.offset(-x, -y), a.offset(x, y), b.offset(-x, -y), b.offset(x, y)])
        } else {
            context.stroke(box)
        }
        let label = NSAttributedString(string: dimensions, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12 * unit, weight: .semibold),
            .foregroundColor: ink.color.readableText,
        ])
        let text = label.size()
        let width = text.width + 14 * unit, height = text.height + 6 * unit
        let x = min(max(box.midX - width / 2, bounds.minX), bounds.maxX - width)
        let above = box.minY - height - 6 * unit
        let y = above >= bounds.minY ? above : min(bounds.maxY - height, box.minY + 6 * unit)
        let tag = CGRect(x: x, y: y, width: width, height: height)
        context.addPath(CGPath(roundedRect: tag, cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
        context.fillPath()
        label.draw(at: tag.center.offset(-text.width / 2, -text.height / 2))
    }
}

extension Artwork {
    func drawMagnifier(_ mark: Mark, in context: CGContext, live: Bool) {
        let box = CGRect(mark.a, mark.b)
        guard box.width >= 1, box.height >= 1 else { return }
        let factor = CGFloat(min(4, max(2, mark.ink.magnification ?? 2)))
        let sample = CGRect(x: box.midX - box.width / (2 * factor), y: box.midY - box.height / (2 * factor),
            width: box.width / factor, height: box.height / factor)
        context.saveGState()
        defer { context.restoreGState() }
        if !live, edits.crop.contains(sample), let image = source.cropping(to: sample.integral) {
            context.saveGState()
            context.clip(to: box)
            context.translateBy(x: box.minX, y: box.minY)
            context.scaleBy(x: factor, y: factor)
            context.translateBy(x: -sample.minX, y: -sample.minY)
            context.drawUpright(image, in: sample.integral)
            // 放大区域和原遮挡的坐标不同。覆盖放大后的对应像素，并留出插值边缘。
            for mask in edits.marks where mask.tool == .mosaic {
                let covered = CGRect(mask.a, mask.b).integral.insetBy(dx: -2, dy: -2)
                if covered.intersects(sample) {
                    context.setFillColor(NSColor(hex: 0x252830).cgColor)
                    context.fill(covered)
                }
            }
            context.restoreGState()
        }
        context.setStrokeColor(mark.ink.color.cgColor)
        context.setLineWidth(mark.ink.width * unit)
        context.stroke(box)
    }
}
