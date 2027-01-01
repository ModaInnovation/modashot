import AppKit
import SwiftUI

// 原点在浮窗左上角。zoom 是每个源像素占用的屏幕像素数，窗口尺寸和偏移量使用点。
struct PreviewViewport {
    let pixels: CGSize
    let size: CGSize
    let longAxis: Axis?
    private(set) var backingScale: CGFloat
    private(set) var zoom: CGFloat = 1
    private(set) var isFitted = true
    private var origin = CGPoint.zero

    static let presets = [50, 100, 200, 400, 800]
    static let maximum: CGFloat = 8

    init(pixels: CGSize, preference: Int, backingScale: CGFloat, visible: CGSize) {
        self.pixels = pixels
        self.backingScale = backingScale
        longAxis = LongImage.axis(pixels)
        if preference == OutputPreferences.actualPixels {
            // 小图为控件留白，大图限制浮窗而非缩小图像。
            size = CGSize(
                width: min(max(180, ceil(pixels.width / backingScale)), floor(visible.width * 0.6)),
                height: min(max(100, ceil(pixels.height / backingScale)), floor(visible.height * 0.6)))
            isFitted = false
            constrain()
        } else {
            let factor: CGFloat = preference == 0 ? 0.75 : preference == 2 ? 1.3 : 1
            switch longAxis {
            case .vertical: size = CGSize(width: (200 * factor).rounded(), height: (300 * factor).rounded())
            case .horizontal: size = CGSize(width: (264 * factor).rounded(), height: (110 * factor).rounded())
            case nil:
                let scale = factor * min(264 / pixels.width, 216 / pixels.height)
                let width = max(86, (pixels.width * scale).rounded())
                let height = max(width < 150 ? 178 : 80, (pixels.height * scale).rounded())
                size = CGSize(width: width, height: height)
            }
            fit()
        }
    }

    private var fittedZoom: CGFloat {
        let x = size.width / pixels.width
        let y = size.height / pixels.height
        let scale: CGFloat
        switch longAxis {
        case .vertical: scale = x
        case .horizontal: scale = y
        case nil: scale = min(x, y)
        }
        return min(Self.maximum, scale * backingScale)
    }

    var minimum: CGFloat { min(0.25, fittedZoom) }
    private var pointsPerPixel: CGFloat { zoom / backingScale }
    var imageRect: CGRect {
        CGRect(x: (origin.x * backingScale).rounded() / backingScale,
               y: (origin.y * backingScale).rounded() / backingScale,
               width: pixels.width * pointsPerPixel, height: pixels.height * pointsPerPixel)
    }

    var visiblePixels: CGRect {
        let rect = imageRect
        let source = CGRect(x: -rect.minX, y: -rect.minY, width: size.width, height: size.height)
            .applying(CGAffineTransform(scaleX: 1 / pointsPerPixel, y: 1 / pointsPerPixel))
        // 插值时给可视区域边缘留出邻近像素。
        return source.insetBy(dx: -2, dy: -2).integral.intersection(CGRect(origin: .zero, size: pixels))
    }

    func destination(for area: CGRect) -> CGRect {
        area.applying(CGAffineTransform(scaleX: pointsPerPixel, y: pointsPerPixel))
            .offsetBy(dx: imageRect.minX, dy: imageRect.minY)
    }

    mutating func fit() {
        isFitted = true
        zoom = fittedZoom
        origin = .zero
        constrain()
    }

    mutating func setZoom(_ value: CGFloat, at anchor: CGPoint? = nil) {
        let old = pointsPerPixel
        isFitted = false
        zoom = min(Self.maximum, max(minimum, value))
        rescale(from: old, at: anchor ?? CGRect(origin: .zero, size: size).center)
    }

    mutating func setBackingScale(_ value: CGFloat) {
        guard value != backingScale, value > 0 else { return }
        let old = pointsPerPixel
        backingScale = value
        if isFitted { zoom = fittedZoom }
        rescale(from: old, at: CGRect(origin: .zero, size: size).center)
    }

    private mutating func rescale(from old: CGFloat, at anchor: CGPoint) {
        let ratio = pointsPerPixel / old
        origin.x = anchor.x + (origin.x - anchor.x) * ratio
        origin.y = anchor.y + (origin.y - anchor.y) * ratio
        constrain()
    }

    mutating func pan(x: CGFloat, y: CGFloat) {
        origin.x += x
        origin.y += y
        constrain()
    }

    private mutating func constrain() {
        func clamped(_ position: CGFloat, gap: CGFloat) -> CGFloat {
            gap >= 0 ? gap / 2 : max(gap, min(0, position))
        }
        origin.x = clamped(origin.x, gap: size.width - pixels.width * pointsPerPixel)
        origin.y = clamped(origin.y, gap: size.height - pixels.height * pointsPerPixel)
    }
}

struct PreviewDetail: Sendable {
    let image: CGImage
    let area: CGRect

    init(_ image: CGImage, origin: CGPoint = .zero) {
        self.image = image
        area = CGRect(origin: origin, size: CGSize(width: image.width, height: image.height))
    }

    // CGImage.cropping 会保留整张原图。闲置浮窗只留独立的可见区域副本。
    func compacted(to visible: CGRect) -> PreviewDetail {
        guard area.contains(visible), visible != area,
              let part = image.cropping(to: visible.offsetBy(dx: -area.minX, dy: -area.minY)),
              let bitmap = Artwork.bitmap(part.width, part.height, colorSpace: part.colorSpace)
        else { return self }
        bitmap.interpolationQuality = .none
        bitmap.draw(part, in: CGRect(origin: .zero, size: visible.size))
        guard let copy = bitmap.makeImage() else { return self }
        return PreviewDetail(copy, origin: visible.origin)
    }

    func draw(in context: CGContext, viewport: PreviewViewport, smooth: Bool) {
        let visible = viewport.visiblePixels
        guard let part = image.cropping(to: visible.offsetBy(dx: -area.minX, dy: -area.minY)) else { return }
        context.interpolationQuality = smooth && viewport.zoom != 1 ? .high : .none
        context.drawUpright(part, in: viewport.destination(for: visible))
    }
}

struct PreviewPicture: View {
    let viewport: PreviewViewport
    let thumbnail: CGImage
    let tiles: [CGImage]
    let detail: PreviewDetail?
    let smooth: Bool

    var body: some View {
        Canvas { graphics, _ in
            graphics.withCGContext { context in
                if let detail, detail.area.contains(viewport.visiblePixels) {
                    detail.draw(in: context, viewport: viewport, smooth: smooth)
                } else if let axis = viewport.longAxis, !tiles.isEmpty {
                    drawTiles(in: context, vertical: axis == .vertical)
                } else {
                    context.interpolationQuality = smooth ? .high : .none
                    context.drawUpright(thumbnail, in: viewport.imageRect)
                }
            }
        }
        .clipped()
    }

    private func drawTiles(in context: CGContext, vertical: Bool) {
        let rect = viewport.imageRect
        let bounds = CGRect(origin: .zero, size: viewport.size)
        let length = tiles.reduce(0) { $0 + (vertical ? $1.height : $1.width) }
        let scale = (vertical ? rect.height : rect.width) / CGFloat(length)
        var start = vertical ? rect.minY : rect.minX
        context.interpolationQuality = smooth ? .high : .none
        for tile in tiles {
            let extent = CGFloat(vertical ? tile.height : tile.width) * scale
            let frame = vertical
                ? CGRect(x: rect.minX, y: start, width: rect.width, height: extent)
                : CGRect(x: start, y: rect.minY, width: extent, height: rect.height)
            if bounds.intersects(frame) { context.drawUpright(tile, in: frame) }
            start += extent
        }
    }
}
