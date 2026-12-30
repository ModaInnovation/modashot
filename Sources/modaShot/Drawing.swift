import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum DrawingTool: String, CaseIterable, Codable {
    case select = "选择"
    case pen = "画笔"
    case marker = "荧光笔"
    case line = "直线"
    case arrow = "箭头"
    case rect = "矩形"
    case oval = "椭圆"
    case text = "文字"
    case number = "序号"
    case mosaic = "马赛克"
    case measure = "测量"
    case magnify = "局部放大"
    case crop = "裁剪"
    var key: String {
        switch self {
        case .select: "v"
        case .pen: "p"
        case .marker: "h"
        case .line: "l"
        case .arrow: "a"
        case .rect: "r"
        case .oval: "o"
        case .text: "t"
        case .number: "n"
        case .mosaic: "m"
        case .measure: "u"
        case .magnify: "g"
        case .crop: "c"
        }
    }
    var symbol: String? {
        switch self {
        case .select: "cursorarrow"
        case .pen: "pencil"
        case .marker: "highlighter"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .rect: "square"
        case .oval: "circle"
        case .text: "textformat"
        case .number: "1.circle"
        case .mosaic: nil
        case .measure: "ruler"
        case .magnify: "plus.magnifyingglass"
        case .crop: "crop"
        }
    }
}

enum RedactStyle: String, CaseIterable, Codable {
    case pixelate = "马赛克"
    case blur = "高斯模糊"
    case solid = "纯色遮挡"
}

enum ArrowShape: String, CaseIterable, Codable {
    case simple = "线条"
    case filled = "实心"
    case curved = "弧形"
    case twoWay = "双向"
}

extension NSColor {
    convenience init(hex: Int) {
        self.init(
            srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    var readableText: NSColor {
        guard let rgb = usingColorSpace(.sRGB) else { return .white }
        return rgb.redComponent * 0.3 + rgb.greenComponent * 0.6 + rgb.blueComponent * 0.1 > 0.7 ? .black : .white
    }
}

enum AnnotationFont: String, CaseIterable, Codable {
    case system = "系统字体"
    case serif = "宋体"
    case kai = "楷体"
    case mono = "等宽字体"

    func font(size: CGFloat, bold: Bool) -> NSFont {
        let weight: NSFont.Weight = bold ? .semibold : .regular
        switch self {
        case .system: return .systemFont(ofSize: size, weight: weight)
        case .mono: return .monospacedSystemFont(ofSize: size, weight: weight)
        case .serif, .kai:
            let family = self == .serif ? "Songti SC" : "Kaiti SC"
            return NSFontManager.shared.font(
                withFamily: family, traits: bold ? .boldFontMask : [], weight: bold ? 9 : 5, size: size)
                ?? .systemFont(ofSize: size, weight: weight)
        }
    }
}

struct Ink: Equatable, Codable {
    static let palette = [
        0xff413b, 0xff9221, 0xffcb1e, 0x31c659, 0x1abed2, 0x0b82ff, 0x9753ff, 0xff3781, 0x22252e, 0x9095a1,
        0xffffff,
    ].map(NSColor.init(hex:))
    private struct RGB: Equatable, Codable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        init(_ color: NSColor) {
            let rgb = color.usingColorSpace(.extendedSRGB) ?? .red
            red = rgb.redComponent
            green = rgb.greenComponent
            blue = rgb.blueComponent
        }
    }
    // 与保存画笔时走同一次色彩空间转换，避免直接比较两种表示的 NSColor。
    private static let paletteRGB = palette.map(RGB.init)
    private var rgb = paletteRGB[0]
    var paletteIndex: Int? { Self.paletteRGB.firstIndex(of: rgb) }
    var color: NSColor {
        get { NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1) }
        set { rgb = RGB(newValue) }
    }
    var font: AnnotationFont = .system
    var width: CGFloat = 5
    var opacity: CGFloat = 1
    var fontSize: CGFloat = 21
    var arrow: ArrowShape = .curved
    var fill = false
    var redactStyle: RedactStyle?
    var redact: RedactStyle {
        get { fill ? .solid : (redactStyle ?? .pixelate) }
        set {
            redactStyle = newValue
            fill = (newValue == .solid)
        }
    }
    var bold = true
    var shadow = false
    var outline = false
    var label = true
    var dashed = false
    var magnification: Int?

    init(_ tool: DrawingTool) {
        switch tool {
        case .marker:
            color = Self.palette[2]
            width = 18
            opacity = 0.5
        case .pen:
            width = 3
        case .number:
            fontSize = 30
            outline = true
        case .mosaic:
            width = 12
        case .measure, .magnify:
            color = Self.palette[5]
            width = 2
        default: break
        }
    }
}

extension CGRect {
    init(_ a: CGPoint, _ b: CGPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
    var center: CGPoint { CGPoint(x: midX, y: midY) }
    var handles: [CGPoint] {
        [
            CGPoint(x: minX, y: minY), CGPoint(x: midX, y: minY), CGPoint(x: maxX, y: minY),
            CGPoint(x: maxX, y: midY), CGPoint(x: maxX, y: maxY), CGPoint(x: midX, y: maxY),
            CGPoint(x: minX, y: maxY), CGPoint(x: minX, y: midY),
        ]
    }
}

extension CGPoint {
    func offset(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint { CGPoint(x: x + dx, y: y + dy) }
    func bounded(_ rect: CGRect) -> CGPoint {
        CGPoint(x: min(rect.maxX, max(rect.minX, x)), y: min(rect.maxY, max(rect.minY, y)))
    }
    func distance(to other: CGPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
}

struct Mark: Equatable, Codable {
    var tool: DrawingTool
    var a: CGPoint
    var b: CGPoint
    var ink: Ink
    var trail: [CGPoint] = []
    var text = ""

    enum HandleKind: Equatable {
        case endpoints
        case corners
        case none
    }

    var handleKind: HandleKind {
        switch tool {
        case .arrow, .line, .measure: return .endpoints
        case .rect, .oval, .mosaic, .magnify: return .corners
        case .text, .number, .pen, .marker, .select, .crop: return .none
        }
    }

    func updatingEndpoint(_ index: Int, to point: CGPoint) -> Mark {
        var copy = self
        if index == 0 {
            copy.a = point
        } else if index == 1 {
            copy.b = point
        }
        return copy
    }

    func moved(_ dx: CGFloat, _ dy: CGFloat) -> Mark {
        var mark = self
        mark.a = a.offset(dx, dy)
        mark.b = b.offset(dx, dy)
        mark.trail = trail.map { $0.offset(dx, dy) }
        return mark
    }
    func textLabel(_ unit: CGFloat) -> NSAttributedString {
        let numbered = tool == .number
        let font = ink.font.font(size: ink.fontSize * unit * (numbered ? 0.56 : 1), bold: ink.bold)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: ink.label || numbered ? ink.color.readableText : ink.color,
                .paragraphStyle: style,
            ])
    }
    func textSize(_ unit: CGFloat) -> CGSize {
        let attr = textLabel(unit)
        guard !attr.string.isEmpty else { return .zero }
        let rect = attr.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return CGSize(width: ceil(rect.width), height: ceil(rect.height))
    }
    func bounds(_ unit: CGFloat) -> CGRect {
        switch tool {
        case .text, .number:
            let size = textSize(unit)
            let r = ink.fontSize * unit
            let w = tool == .number ? r : size.width + (ink.label ? r * 1.32 : 0)
            let h = tool == .number ? r : size.height + (ink.label ? r * 0.56 : 0)
            return CGRect(x: a.x - w / 2, y: a.y - h / 2, width: w, height: h)
        case .pen, .marker:
            return trail.reduce(CGRect(a, b)) { $0.union(CGRect(origin: $1, size: .zero)) }
        case .arrow where ink.arrow == .curved:
            return CGRect(a, b).union(CGRect(origin: bend, size: .zero))
        default: return CGRect(a, b)
        }
    }
    // 描边、箭头头部和阴影会超出几何包围盒。脏矩形重绘必须把这些像素算进去。
    func paintBounds(_ unit: CGFloat) -> CGRect {
        var pad = (ink.width + 18) * unit
        if ink.shadow { pad += unit * 6 }
        if tool == .measure { pad = max(pad, 110 * unit) }
        if tool == .arrow { pad = max(pad, (ink.width * 6 + 20) * unit) }
        return bounds(unit).insetBy(dx: -pad, dy: -pad)
    }
    func intersectsPaint(_ dirty: CGRect, unit: CGFloat) -> Bool {
        paintBounds(unit).intersects(dirty)
    }
    var bend: CGPoint { CGRect(a, b).center.offset(-(b.y - a.y) * 0.24, (b.x - a.x) * 0.24) }
    func path(_ unit: CGFloat) -> CGPath {
        let p = CGMutablePath()
        switch tool {
        case .rect: p.addRoundedRect(in: CGRect(a, b), cornerWidth: 8 * unit, cornerHeight: 8 * unit)
        case .oval: p.addEllipse(in: CGRect(a, b))
        case .arrow:
            let d = a.distance(to: b)
            guard d > 1 else { return p }
            let s = min(d * 0.43, max(ink.width * 5.2, 13) * unit)
            var transform = CGAffineTransform(translationX: a.x, y: a.y).rotated(by: atan2(b.y - a.y, b.x - a.x))
            p.move(to: .zero)
            switch ink.arrow {
            case .simple, .twoWay:
                p.addLine(to: CGPoint(x: d, y: 0))
                p.move(to: CGPoint(x: d - s * 0.68, y: -s * 0.55))
                p.addLine(to: CGPoint(x: d, y: 0))
                p.addLine(to: CGPoint(x: d - s * 0.68, y: s * 0.55))
                if ink.arrow == .twoWay {
                    p.move(to: CGPoint(x: s * 0.68, y: -s * 0.55))
                    p.addLine(to: .zero)
                    p.addLine(to: CGPoint(x: s * 0.68, y: s * 0.55))
                }
            case .curved, .filled:
                let side = ink.arrow == .curved ? 0.24 * d : 0
                let angle = atan2(-side * 2, d)
                let head = CGAffineTransform(translationX: d, y: 0).rotated(by: angle)
                let w = min(ink.width * unit, 0.24 * s)
                p.addQuadCurve(
                    to: CGPoint(x: -s * 0.76, y: -w * 0.6).applying(head),
                    control: CGPoint(x: d * 0.48, y: side - w * 0.55))
                p.addLine(to: CGPoint(x: -s, y: -s * 0.35).applying(head))
                p.addLine(to: CGPoint(x: d, y: 0))
                p.addLine(to: CGPoint(x: -s, y: s * 0.35).applying(head))
                p.addLine(to: CGPoint(x: -s * 0.76, y: w * 0.6).applying(head))
                p.addQuadCurve(to: .zero, control: CGPoint(x: d * 0.48, y: side + w * 0.95))
                p.closeSubpath()
            }
            return p.copy(using: &transform) ?? p
        default:
            p.move(to: a)
            for point in trail { p.addLine(to: point) }
            p.addLine(to: b)
        }
        return p
    }
    func hit(_ point: CGPoint, unit: CGFloat, radius: CGFloat) -> Bool {
        if [.number, .text, .mosaic, .measure, .magnify].contains(tool) {
            return bounds(unit).insetBy(dx: -radius, dy: -radius).contains(point)
        }
        let shape = path(unit)
        if (ink.fill || tool == .arrow) && shape.contains(point) { return true }
        return shape.copy(
            strokingWithWidth: ink.width * unit + 2 * radius, lineCap: .round, lineJoin: .round, miterLimit: 1
        ).contains(point)
    }
}

struct BorderStyle: Equatable, Codable {
    static let themes: [[Int]] = [
        [], [0xc2e6ff, 0xf6e6ff, 0x9dbbfe], [0xffceb6, 0xf697bc], [0xacd9fe, 0x999cff], [0xa7efde, 0xb4c9ff],
        [0xffe2c9, 0xffaf85], [0xffffff, 0xffffff], [0xeceff5, 0xeceff5], [0xdbeafe, 0xdbeafe],
    ]
    var index = 0
    var margin: CGFloat = 60
    var radius: CGFloat = 18
    var shadow: CGFloat = 32
    var padding: CGFloat { index == 0 ? 0 : margin }
}

struct Edits: Equatable, Codable {
    var crop: CGRect
    var marks: [Mark] = []
    var border = BorderStyle()
    var annotationUnit: CGFloat?
    var output: CGRect { CGRect(origin: .zero, size: crop.insetBy(dx: -border.padding, dy: -border.padding).size) }
    var displacement: CGPoint { CGPoint(x: border.padding - crop.minX, y: border.padding - crop.minY) }
}

struct Artwork {
    let source: CGImage
    var edits: Edits
    var unit: CGFloat { edits.annotationUnit ?? min(4, max(0.6, CGFloat(max(source.width, source.height)) / 870)) }

    init(_ image: CGImage, sample: Bool = false) {
        source = image
        edits = Edits(crop: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        if sample {
            var label = Ink(.text)
            label.fontSize = 15
            label.color = Ink.palette[10]
            var frame = Ink(.rect)
            frame.color = label.color
            frame.width = 2
            var arrow = Ink(.arrow)
            arrow.width = 4
            arrow.color = label.color
            edits.marks = [
                Mark(tool: .rect, a: CGPoint(x: 1110, y: 436), b: CGPoint(x: 1422, y: 644), ink: frame),
                Mark(tool: .text, a: CGPoint(x: 877, y: 343), b: .zero, ink: label, text: tr("湖畔船屋")),
                Mark(tool: .arrow, a: CGPoint(x: 907, y: 389), b: CGPoint(x: 1086, y: 507), ink: arrow),
            ]
        }
    }

    static func load(_ url: URL) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                src, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary)
        else { throw ShotError(tr("这张图片无法打开，请选择 PNG、JPEG 或其他系统支持的图片。")) }
        return image
    }

    // 画布和导出共用左上角原点与源像素坐标，裁剪不会改写图片或已有标注。
    func draw(in context: CGContext, mosaicCache: NSCache<NSString, CGImage>? = nil) {
        context.saveGState()
        defer { context.restoreGState() }
        drawBase(in: context)
        drawMarks(in: context, mosaicCache: mosaicCache)
    }

    // 裁剪、边框和正向源图像素。编辑器把这一层栅格化后复用，标注变化不必重画 4K/5K 原图。
    func drawBase(in context: CGContext) {
        let frame = edits.border
        let box = edits.output
        let imageBox = box.insetBy(dx: frame.padding, dy: frame.padding)
        if frame.index != 0 {
            let colors = BorderStyle.themes[frame.index].map { NSColor(hex: $0).cgColor }
            if let gradient = CGGradient(
                colorsSpace: context.colorSpace ?? Self.defaultColorSpace, colors: colors as CFArray, locations: nil)
            {
                context.drawLinearGradient(
                    gradient, start: .zero, end: CGPoint(x: box.maxX, y: box.maxY), options: [])
            }
            let outline = CGPath(
                roundedRect: imageBox, cornerWidth: frame.radius, cornerHeight: frame.radius, transform: nil)
            context.saveGState()
            if frame.shadow > 0 {
                context.setShadow(
                    offset: CGSize(width: 0, height: -frame.shadow * 0.3), blur: frame.shadow,
                    color: NSColor.black.withAlphaComponent(0.32).cgColor)
                context.setFillColor(NSColor.white.cgColor)
                context.addPath(outline)
                context.fillPath()
            }
            context.restoreGState()
            context.addPath(outline)
            context.clip()
        } else {
            context.clip(to: box)
        }
        context.translateBy(x: edits.displacement.x, y: edits.displacement.y)
        context.drawUpright(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
    }

    func clipMarks(in context: CGContext) {
        let frame = edits.border
        let box = edits.output
        let imageBox = box.insetBy(dx: frame.padding, dy: frame.padding)
        if frame.index != 0 {
            let outline = CGPath(
                roundedRect: imageBox, cornerWidth: frame.radius, cornerHeight: frame.radius, transform: nil)
            context.addPath(outline)
            context.clip()
        } else {
            context.clip(to: box)
        }
        context.translateBy(x: edits.displacement.x, y: edits.displacement.y)
    }

    func drawMarks(
        in context: CGContext, mosaicCache: NSCache<NSString, CGImage>?, livePreview: Bool = false,
        dirtyRect: CGRect? = nil, mosaicPreview: Mark? = nil
    ) {
        for mark in edits.marks {
            if let dirtyRect, !mark.intersectsPaint(dirtyRect, unit: unit) { continue }
            if mark.tool == .magnify {
                drawMagnifier(mark, in: context, live: livePreview)
            } else if livePreview && mark.tool == .mosaic {
                // 实时和倒计时模式在快门触发后才有像素可采样。
                context.setFillColor(NSColor(hex: 0x252830).cgColor)
                context.fill(CGRect(mark.a, mark.b))
            } else if mosaicPreview == mark, mark.tool == .mosaic, mark.ink.redact != .solid {
                drawCheapMosaic(mark, in: context)
            } else {
                draw(mark, in: context, mosaicCache: mosaicCache)
            }
        }
    }

    private func drawCheapMosaic(_ mark: Mark, in g: CGContext) {
        let r = CGRect(mark.a, mark.b).integral.intersection(
            CGRect(x: 0, y: 0, width: source.width, height: source.height))
        guard !r.isEmpty else { return }
        g.saveGState()
        defer { g.restoreGState() }
        g.setAlpha(1)
        let maxEdge: CGFloat = 192
        let factor = min(1, maxEdge / max(r.width, r.height))
        let w = max(1, Int((r.width * factor).rounded()))
        let h = max(1, Int((r.height * factor).rounded()))
        if let fragment = source.cropping(to: r), let small = Self.bitmap(w, h, colorSpace: source.colorSpace) {
            small.interpolationQuality = .low
            small.draw(fragment, in: CGRect(x: 0, y: 0, width: w, height: h))
            if mark.ink.redact == .blur, let scaled = small.makeImage() {
                let radius = max(1, mark.ink.width * unit * 0.85 * factor)
                let ci = CIImage(cgImage: scaled)
                let blurred = ci.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: ci.extent)
                let targetSpace = Self.outputColorSpace(for: source.colorSpace)
                if let image = Self.blurCIContext.createCGImage(
                    blurred, from: ci.extent, format: .RGBA8, colorSpace: targetSpace)
                {
                    g.interpolationQuality = .low
                    g.drawUpright(image, in: r)
                }
            } else if let image = small.makeImage() {
                g.interpolationQuality = .none
                g.drawUpright(image, in: r)
            }
        }
        g.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
        g.setLineWidth(max(1, unit))
        g.stroke(r)
    }

    private func draw(_ mark: Mark, in g: CGContext, mosaicCache: NSCache<NSString, CGImage>?) {
        g.saveGState()
        defer { g.restoreGState() }
        let ink = mark.ink
        let color = ink.color.cgColor
        let width = ink.width * unit
        g.setFillColor(color)
        g.setStrokeColor(color)
        g.setLineWidth(width)
        g.setLineCap(.round)
        g.setLineJoin(.round)
        g.setAlpha(ink.opacity)
        if ink.shadow {
            g.setShadow(
                offset: CGSize(width: 0, height: -unit * 1.5), blur: unit * 4,
                color: NSColor.black.withAlphaComponent(0.3).cgColor)
        }
        switch mark.tool {
        case .measure:
            mark.drawMeasurement(in: g, unit: unit, bounds: edits.crop)
        case .magnify: break
        case .text, .number:
            let frame = mark.bounds(unit)
            if ink.label || mark.tool == .number {
                let radius = mark.tool == .number ? frame.width / 2 : ink.fontSize * unit * 0.46
                let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
                g.addPath(outline)
                g.fillPath()
                g.setShadow(offset: .zero, blur: 0, color: nil)
                if ink.outline {
                    g.setStrokeColor(NSColor.white.cgColor)
                    g.setLineWidth(unit * 2)
                    g.addPath(outline)
                    g.strokePath()
                }
            }
            let text = mark.textLabel(unit)
            let size = mark.textSize(unit)
            let textRect = CGRect(
                x: mark.a.x - size.width / 2,
                y: mark.a.y - size.height / 2,
                width: size.width,
                height: size.height
            )
            text.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        case .mosaic:
            let r = CGRect(mark.a, mark.b).integral.intersection(
                CGRect(x: 0, y: 0, width: source.width, height: source.height))
            guard !r.isEmpty else { return }
            switch ink.redact {
            case .solid:
                g.setFillColor(NSColor(hex: 0x252830).cgColor)
                g.fill(r)
            case .blur:
                let radius = max(2, width * 0.85)
                let key = "blur:\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height)),\(Int((radius * 10).rounded()))" as NSString
                if let cached = mosaicCache?.object(forKey: key) {
                    g.drawUpright(cached, in: r)
                    return
                }
                guard let fragment = source.cropping(to: r) else { return }
                let ci = CIImage(cgImage: fragment)
                let blurred = ci.clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: ci.extent)
                let targetSpace = Self.outputColorSpace(for: source.colorSpace)
                if let image = Self.blurCIContext.createCGImage(blurred, from: ci.extent, format: .RGBA8, colorSpace: targetSpace) {
                    mosaicCache?.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
                    g.drawUpright(image, in: r)
                }
            case .pixelate:
                let w = max(1, Int(r.width / width))
                let h = max(1, Int(r.height / width))
                // 缓存限定在同一原图画布中，原图像素、位置和采样尺寸共同决定马赛克。
                let key = "pixel:\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height)),\(w),\(h)" as NSString
                if let cached = mosaicCache?.object(forKey: key) {
                    g.interpolationQuality = .none
                    g.drawUpright(cached, in: r)
                    return
                }
                guard let fragment = source.cropping(to: r), let small = Self.bitmap(w, h, colorSpace: source.colorSpace)
                else { return }
                small.interpolationQuality = .low
                small.draw(fragment, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
                if let image = small.makeImage() {
                    mosaicCache?.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
                    g.interpolationQuality = .none
                    g.drawUpright(image, in: r)
                }
            }
        default:
            let path = mark.path(unit)
            let solid = mark.tool == .arrow && [.curved, .filled].contains(ink.arrow)
            if ink.dashed { g.setLineDash(phase: 0, lengths: [unit * 8, unit * 6]) }
            if ink.outline {
                g.setStrokeColor(NSColor.white.cgColor)
                g.setLineWidth((solid ? 0 : width) + unit * 3)
                g.addPath(path)
                g.strokePath()
                g.setStrokeColor(color)
                g.setLineWidth(width)
                g.setShadow(offset: .zero, blur: 0, color: nil)
            }
            if ink.fill {
                g.saveGState()
                g.setAlpha(0.23 * ink.opacity)
                g.addPath(path)
                g.fillPath()
                g.restoreGState()
            }
            g.addPath(path)
            g.drawPath(using: solid ? .fill : .stroke)
        }
    }

    private static let blurCIContext: CIContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? defaultColorSpace,
        .cacheIntermediates: false,
    ])

    static let defaultColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3)
        ?? CGColorSpace(name: CGColorSpace.sRGB)
        ?? CGColorSpaceCreateDeviceRGB()

    static func isLinearRGB(_ space: CGColorSpace) -> Bool {
        guard let name = space.name else { return false }
        return name == CGColorSpace.linearSRGB
            || name == CGColorSpace.linearDisplayP3
            || name == CGColorSpace.genericRGBLinear
    }

    static func outputColorSpace(for space: CGColorSpace?) -> CGColorSpace {
        guard let space, space.model == .rgb, space.supportsOutput,
            !CGColorSpaceUsesExtendedRange(space), !isLinearRGB(space) else {
            return defaultColorSpace
        }
        return space
    }

    static func outputColorSpace(for image: CGImage) -> CGColorSpace {
        outputColorSpace(for: image.colorSpace)
    }

    static let mosaicCacheCountLimit = 128

    // 4K/5K 文档上单块模糊就可能超过旧的 4 MB 预算。按源图像素给缓存留出多块遮挡的空间。
    static func mosaicCacheCostLimit(for source: CGImage) -> Int {
        let bytes = max(1, source.bytesPerRow * source.height)
        return min(256 * 1024 * 1024, max(32 * 1024 * 1024, bytes))
    }

    static func bitmap(_ width: Int, _ height: Int, colorSpace: CGColorSpace? = nil) -> CGContext? {
        let space = outputColorSpace(for: colorSpace)
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ?? CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: defaultColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    func render(scale: CGFloat = 1) throws -> CGImage {
        if scale > 1 {
            let size = edits.output.size
            let width = max(1, Int((size.width / scale).rounded()))
            let height = max(1, Int((size.height / scale).rounded()))
            guard let g = Self.bitmap(width, height, colorSpace: source.colorSpace) else { throw ShotError(tr("无法缩放图片。")) }
            g.interpolationQuality = .high
            g.translateBy(x: 0, y: CGFloat(height))
            g.scaleBy(x: CGFloat(width) / size.width, y: -CGFloat(height) / size.height)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
            draw(in: g)
            guard let image = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
            return image
        }
        let rect = edits.output
        if edits.marks.isEmpty && edits.border.index == 0, let cropped = source.cropping(to: edits.crop) {
            return cropped
        }
        guard let g = Self.bitmap(Int(rect.width), Int(rect.height), colorSpace: source.colorSpace) else { throw ShotError(tr("没有足够的内存来处理这张图片。")) }
        g.translateBy(x: 0, y: rect.height)
        g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        draw(in: g)
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }

    // 全尺寸导出复用编辑器缓存底图，只叠标注，像素与 render() 保持一致。
    func render(reusingBase cachedBase: CGImage) throws -> CGImage {
        let rect = edits.output
        guard cachedBase.width == Int(rect.width), cachedBase.height == Int(rect.height) else {
            return try render()
        }
        if edits.marks.isEmpty && edits.border.index == 0 {
            return try render()
        }
        guard let g = Self.bitmap(Int(rect.width), Int(rect.height), colorSpace: source.colorSpace) else {
            throw ShotError(tr("没有足够的内存来处理这张图片。"))
        }
        g.translateBy(x: 0, y: rect.height)
        g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        g.drawUpright(cachedBase, in: CGRect(origin: .zero, size: rect.size))
        g.saveGState()
        clipMarks(in: g)
        drawMarks(in: g, mosaicCache: nil)
        g.restoreGState()
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }

    func renderForExport(scale: CGFloat = 1, cachedBase: CGImage? = nil) throws -> CGImage {
        if scale == 1, let cachedBase {
            return try render(reusingBase: cachedBase)
        }
        return try render(scale: scale)
    }

    func renderBase() throws -> CGImage {
        let rect = edits.output
        guard let g = Self.bitmap(Int(rect.width), Int(rect.height), colorSpace: source.colorSpace) else {
            throw ShotError(tr("没有足够的内存来处理这张图片。"))
        }
        g.translateBy(x: 0, y: rect.height)
        g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        g.saveGState()
        drawBase(in: g)
        g.restoreGState()
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }

    static func write(_ image: CGImage, to url: URL, type: UTType = .png, quality: Double = 0.96) throws {
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw ShotError(tr("无法创建图片文件。"))
        }
        CGImageDestinationAddImage(file, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        if !CGImageDestinationFinalize(file) { throw ShotError(tr("图片写入失败，请检查磁盘空间。")) }
    }
}

extension CGContext {
    func drawUpright(_ image: CGImage, in rect: CGRect) {
        saveGState()
        translateBy(x: rect.minX, y: rect.maxY)
        scaleBy(x: 1, y: -1)
        draw(image, in: CGRect(origin: .zero, size: rect.size))
        restoreGState()
    }
}
