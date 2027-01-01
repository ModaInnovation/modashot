import AppKit
import ModaDesign
import SwiftUI

// 部分命令行工具链仅提供属性包装器，未内置同名的 SwiftUI 宏。
typealias ViewState<Value> = SwiftUI.State<Value>

enum Theme {
    static let ink = ModaTheme.ink
    static let tint = ModaTheme.nsAccent
    static let workspace = ModaTheme.dynamicNSColor(
        name: "ModaShot.workspace",
        light: NSColor(hex: 0xf5f7fb),
        dark: NSColor(hex: 0x1c1e24),
        lightHighContrast: NSColor(hex: 0xeef0f6),
        darkHighContrast: NSColor(hex: 0x14161b)
    )
    static let accent = ModaTheme.accent
    // 白色文字或图标的底色。深色外观下 accent 会提亮，白字对比度只有 2.4:1。
    static let accentFill = ModaTheme.accentFill
    static let rule = ModaTheme.line
    static let card = ModaTheme.card
    static let spectrum = AngularGradient(
        colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .red], center: .center)
    static let secondary = ModaTheme.quiet
    static let text = ink
    static let hudBackground = Color(.sRGB, red: 28.0 / 255.0, green: 30.0 / 255.0, blue: 36.0 / 255.0, opacity: 0.88)
    static let hudInnerStroke = Color.white.opacity(0.14)
}

extension DrawingTool {
    var toolbarGlyph: ActionGlyph? {
        switch self {
        case .pen: .pen
        case .marker: .marker
        case .mosaic: .mosaic
        default: nil
        }
    }
}

enum ActionGlyph: CaseIterable, Equatable {
    case copy, save, dragImage, ocr, liveText, pin, moreCircle, recent, edit, check
    case close, pen, marker, arrow, rect, text, mosaic, shadow, scrollCapture, more, chevronUp, chevronDown

    func path(in rect: CGRect) -> Path {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width.isFinite, rect.size.height.isFinite, rect.size.width > 0, rect.size.height > 0 else { return Path() }
        let sx = rect.width / 24
        let sy = rect.height / 24
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        var path = Path()
        switch self {
        case .dragImage:
            // 图框右下角为实心鼠标指针留白。
            path.move(to: pt(10, 17))
            path.addLine(to: pt(6, 17))
            path.addQuadCurve(to: pt(4, 15), control: pt(4, 17))
            path.addLine(to: pt(4, 6))
            path.addQuadCurve(to: pt(6, 4), control: pt(4, 4))
            path.addLine(to: pt(17, 4))
            path.addQuadCurve(to: pt(19, 6), control: pt(19, 4))
            path.addLine(to: pt(19, 10))
            path.move(to: pt(4, 14))
            path.addLine(to: pt(8, 10))
            path.addLine(to: pt(10, 12))

        case .copy:
            let front = CGRect(
                x: rect.minX + 8.5 * sx,
                y: rect.minY + 8.5 * sy,
                width: 11.5 * sx,
                height: 11.5 * sy
            )
            path.addRoundedRect(in: front, cornerSize: CGSize(width: 2.0 * sx, height: 2.0 * sy))
            path.move(to: pt(5.5, 15.5))
            path.addQuadCurve(to: pt(4.0, 14.0), control: pt(4.0, 15.5))
            path.addLine(to: pt(4.0, 6.0))
            path.addQuadCurve(to: pt(6.0, 4.0), control: pt(4.0, 4.0))
            path.addLine(to: pt(14.0, 4.0))
            path.addQuadCurve(to: pt(15.5, 5.5), control: pt(15.5, 4.0))

        case .save:
            path.move(to: pt(20, 15))
            path.addLine(to: pt(20, 18))
            path.addQuadCurve(to: pt(18, 20), control: pt(20, 20))
            path.addLine(to: pt(6, 20))
            path.addQuadCurve(to: pt(4, 18), control: pt(4, 20))
            path.addLine(to: pt(4, 15))
            path.move(to: pt(12, 4))
            path.addLine(to: pt(12, 15))
            path.move(to: pt(7.5, 10.5))
            path.addLine(to: pt(12, 15))
            path.addLine(to: pt(16.5, 10.5))

        case .ocr:
            // 4 rounded viewfinder corners bounding 4...20
            path.move(to: pt(4, 8))
            path.addLine(to: pt(4, 6))
            path.addQuadCurve(to: pt(6, 4), control: pt(4, 4))
            path.addLine(to: pt(8, 4))

            path.move(to: pt(16, 4))
            path.addLine(to: pt(18, 4))
            path.addQuadCurve(to: pt(20, 6), control: pt(20, 4))
            path.addLine(to: pt(20, 8))

            path.move(to: pt(20, 16))
            path.addLine(to: pt(20, 18))
            path.addQuadCurve(to: pt(18, 20), control: pt(20, 20))
            path.addLine(to: pt(16, 20))

            path.move(to: pt(8, 20))
            path.addLine(to: pt(6, 20))
            path.addQuadCurve(to: pt(4, 18), control: pt(4, 20))
            path.addLine(to: pt(4, 16))

            path.move(to: pt(8, 8.7))
            path.addLine(to: pt(16, 8.7))
            path.move(to: pt(8, 12.0))
            path.addLine(to: pt(16, 12.0))
            path.move(to: pt(8, 15.3))
            path.addLine(to: pt(13, 15.3))

        case .liveText:
            path.move(to: pt(4, 18))
            path.addLine(to: pt(8.5, 6))
            path.addLine(to: pt(13, 18))
            path.move(to: pt(5.6, 13.8))
            path.addLine(to: pt(11.4, 13.8))
            path.move(to: pt(15, 4))
            path.addLine(to: pt(20, 4))
            path.move(to: pt(17.5, 4))
            path.addLine(to: pt(17.5, 20))
            path.move(to: pt(15, 20))
            path.addLine(to: pt(20, 20))

        case .pin:
            path.move(to: pt(14, 4))
            path.addLine(to: pt(20, 10))
            path.addLine(to: pt(15.4, 12.3))
            path.addQuadCurve(to: pt(14.2, 17), control: pt(15.8, 15.3))
            path.addLine(to: pt(7, 9.8))
            path.addQuadCurve(to: pt(11.7, 8.6), control: pt(8.7, 8.2))
            path.closeSubpath()
            path.move(to: pt(4, 20))
            path.addLine(to: pt(10.6, 13.4))

        case .moreCircle:
            path.addEllipse(in: CGRect(origin: pt(4, 4), size: CGSize(width: 16 * sx, height: 16 * sy)))

        case .recent:
            path.move(to: pt(4, 10))
            path.addCurve(to: pt(12, 4), control1: pt(5, 6.5), control2: pt(8, 4))
            path.addCurve(to: pt(20, 12), control1: pt(16.4, 4), control2: pt(20, 7.6))
            path.addCurve(to: pt(12, 20), control1: pt(20, 16.4), control2: pt(16.4, 20))
            path.addCurve(to: pt(5, 16), control1: pt(9, 20), control2: pt(6.5, 18.5))
            path.move(to: pt(4, 5.5))
            path.addLine(to: pt(4, 10))
            path.addLine(to: pt(8.5, 10))
            path.move(to: pt(12, 8))
            path.addLine(to: pt(12, 12))
            path.addLine(to: pt(15, 14.5))

        case .edit:
            // Open rounded square (4...19, 5...20) + diagonal pen nib
            path.move(to: pt(12, 5))
            path.addLine(to: pt(6, 5))
            path.addQuadCurve(to: pt(4, 7), control: pt(4, 5))
            path.addLine(to: pt(4, 18))
            path.addQuadCurve(to: pt(6, 20), control: pt(4, 20))
            path.addLine(to: pt(17, 20))
            path.addQuadCurve(to: pt(19, 18), control: pt(19, 20))
            path.addLine(to: pt(19, 12))

            path.move(to: pt(17.2, 4.4))
            path.addQuadCurve(to: pt(19.6, 6.8), control: pt(19.6, 4.4))
            path.addLine(to: pt(12.2, 14.2))
            path.addLine(to: pt(9.2, 14.8))
            path.addLine(to: pt(9.8, 11.8))
            path.closeSubpath()

        case .check:
            path.move(to: pt(5.5, 12.5))
            path.addLine(to: pt(10.0, 17.0))
            path.addLine(to: pt(18.5, 7.5))

        case .close:
            path.move(to: pt(6, 6))
            path.addLine(to: pt(18, 18))
            path.move(to: pt(18, 6))
            path.addLine(to: pt(6, 18))

        case .pen:
            // 细长笔杆与水滴形笔锋。
            path.move(to: pt(8.6, 12.6))
            path.addLine(to: pt(17, 4.7))
            path.addQuadCurve(to: pt(19.4, 4.6), control: pt(18.4, 3.5))
            path.addQuadCurve(to: pt(19.3, 7), control: pt(20.5, 5.6))
            path.addLine(to: pt(11.4, 15.4))
            path.closeSubpath()

        case .marker:
            // 斜切扁头接触下方色带，笔肩与笔身分开。
            path.move(to: pt(6.5, 11.4))
            path.addLine(to: pt(12.5, 4))
            path.addLine(to: pt(18.5, 8.3))
            path.addLine(to: pt(12.5, 15.6))
            path.addLine(to: pt(9.6, 15.3))
            path.addLine(to: pt(8, 17))
            path.addLine(to: pt(4, 17))
            path.addLine(to: pt(7, 13.4))
            path.closeSubpath()
            path.move(to: pt(6.5, 11.4))
            path.addLine(to: pt(12.5, 15.6))

        case .arrow:
            path.move(to: pt(6, 18))
            path.addLine(to: pt(18, 6))
            path.move(to: pt(9, 6))
            path.addLine(to: pt(18, 6))
            path.addLine(to: pt(18, 15))

        case .rect:
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 4 * sx, y: rect.minY + 4 * sy, width: 16 * sx, height: 16 * sy),
                cornerSize: CGSize(width: 2.5 * sx, height: 2.5 * sy)
            )

        case .text:
            path.move(to: pt(5, 7))
            path.addLine(to: pt(5, 5))
            path.addLine(to: pt(19, 5))
            path.addLine(to: pt(19, 7))
            path.move(to: pt(12, 5))
            path.addLine(to: pt(12, 19))
            path.move(to: pt(9, 19))
            path.addLine(to: pt(15, 19))

        case .mosaic:
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 4 * sx, y: rect.minY + 4 * sy, width: 16 * sx, height: 16 * sy),
                cornerSize: CGSize(width: 2.0 * sx, height: 2.0 * sy)
            )

        case .shadow:
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 4 * sx, y: rect.minY + 4 * sy, width: 11.5 * sx, height: 11.5 * sy),
                cornerSize: CGSize(width: 2.0 * sx, height: 2.0 * sy)
            )

        case .scrollCapture:
            // Omni-directional 4-way scroll capture frame bounding 4...20
            path.addRoundedRect(
                in: CGRect(x: rect.minX + 9 * sx, y: rect.minY + 9 * sy, width: 6 * sx, height: 6 * sy),
                cornerSize: CGSize(width: 1.5 * sx, height: 1.5 * sy)
            )
            path.move(to: pt(10, 6))
            path.addLine(to: pt(12, 4))
            path.addLine(to: pt(14, 6))
            path.move(to: pt(10, 18))
            path.addLine(to: pt(12, 20))
            path.addLine(to: pt(14, 18))
            path.move(to: pt(6, 10))
            path.addLine(to: pt(4, 12))
            path.addLine(to: pt(6, 14))
            path.move(to: pt(18, 10))
            path.addLine(to: pt(20, 12))
            path.addLine(to: pt(18, 14))

        case .more:
            for cx in [6.0, 12.0, 18.0] {
                path.addEllipse(
                    in: CGRect(
                        x: rect.minX + (cx - 0.5) * sx,
                        y: rect.minY + 11.5 * sy,
                        width: 1.0 * sx,
                        height: 1.0 * sy
                    )
                )
            }

        case .chevronUp:
            path.move(to: pt(6, 15))
            path.addLine(to: pt(12, 9))
            path.addLine(to: pt(18, 15))

        case .chevronDown:
            path.move(to: pt(6, 9))
            path.addLine(to: pt(12, 15))
            path.addLine(to: pt(18, 9))
        }
        return path
    }

    func fillPath(in rect: CGRect) -> Path {
        guard rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width.isFinite, rect.size.height.isFinite, rect.size.width > 0, rect.size.height > 0 else { return Path() }
        let sx = rect.width / 24
        let sy = rect.height / 24
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        switch self {
        case .dragImage:
            path.addEllipse(in: CGRect(origin: pt(11, 6.5), size: CGSize(width: 2.6 * sx, height: 2.6 * sy)))
            path.move(to: pt(11.4, 10.2))
            path.addLine(to: pt(20, 14))
            path.addLine(to: pt(16.9, 15.1))
            path.addLine(to: pt(20, 18.5))
            path.addLine(to: pt(18.5, 20))
            path.addLine(to: pt(15.4, 16.5))
            path.addLine(to: pt(14, 19.6))
            path.closeSubpath()
        case .pen:
            path.move(to: pt(4, 19.6))
            path.addCurve(to: pt(7, 13), control1: pt(7, 18.2), control2: pt(4.6, 15))
            path.addCurve(to: pt(11.3, 17.3), control1: pt(10.1, 10.4), control2: pt(13.6, 14.4))
            path.addQuadCurve(to: pt(4, 19.6), control: pt(9.2, 20.5))
            path.closeSubpath()
        case .marker:
            path.addRoundedRect(
                in: CGRect(origin: pt(4, 17.2), size: CGSize(width: 16 * sx, height: 2.8 * sy)),
                cornerSize: CGSize(width: sx, height: sy)
            )
        case .moreCircle:
            for x: CGFloat in [8, 12, 16] {
                path.addEllipse(in: CGRect(origin: pt(x - 1.15, 10.85), size: CGSize(width: 2.3 * sx, height: 2.3 * sy)))
            }
        case .mosaic:
            let origin = 4.8
            let cell = 3.6
            for row in 0..<4 {
                for col in 0..<4 where (row + col).isMultiple(of: 2) {
                    path.addRect(
                        CGRect(
                            x: rect.minX + (origin + Double(col) * cell) * sx,
                            y: rect.minY + (origin + Double(row) * cell) * sy,
                            width: cell * sx,
                            height: cell * sy
                        )
                    )
                }
            }
        case .shadow:
            path.move(to: pt(15.5, 8.0))
            path.addLine(to: pt(18.0, 8.0))
            path.addQuadCurve(to: pt(20.0, 10.0), control: pt(20.0, 8.0))
            path.addLine(to: pt(20.0, 18.0))
            path.addQuadCurve(to: pt(18.0, 20.0), control: pt(20.0, 20.0))
            path.addLine(to: pt(10.0, 20.0))
            path.addQuadCurve(to: pt(8.0, 18.0), control: pt(8.0, 20.0))
            path.addLine(to: pt(8.0, 15.5))
            path.addLine(to: pt(13.5, 15.5))
            path.addQuadCurve(to: pt(15.5, 13.5), control: pt(15.5, 15.5))
            path.closeSubpath()
        default:
            break
        }
        return path
    }

    // 原生工具栏按钮和拖拽控件共用画布、可见范围与描边宽度。
    var editorToolbarImage: NSImage { image(size: 20, strokeWidthRatio: 1.8 / 24) }

    func image(size: CGFloat = 16, strokeWidthRatio: CGFloat = 1.9 / 24.0, color: NSColor? = nil) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let strokeCGPath = self.path(in: rect).cgPath
            let fillCGPath = self.fillPath(in: rect).cgPath
            let hasStroke = !strokeCGPath.isEmpty
            let hasFill = !fillCGPath.isEmpty
            let drawColor = color ?? NSColor.black
            let alpha = drawColor.alphaComponent
            let needsLayer = hasStroke && hasFill && alpha < 0.999
            let layerColor = needsLayer ? drawColor.withAlphaComponent(1.0).cgColor : drawColor.cgColor

            if needsLayer {
                ctx.saveGState()
                ctx.setAlpha(alpha)
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            }
            if hasFill {
                ctx.addPath(fillCGPath)
                ctx.setFillColor(layerColor)
                ctx.fillPath()
            }
            if hasStroke {
                ctx.addPath(strokeCGPath)
                ctx.setStrokeColor(layerColor)
                ctx.setLineWidth(size * strokeWidthRatio)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            }
            if needsLayer {
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            }
            return true
        }
        image.isTemplate = (color == nil)
        return image
    }
}

private struct ActionGlyphShape: Shape {
    let glyph: ActionGlyph

    func path(in rect: CGRect) -> Path {
        glyph.path(in: rect)
    }
}

private struct ActionGlyphFillShape: Shape {
    let glyph: ActionGlyph

    func path(in rect: CGRect) -> Path {
        glyph.fillPath(in: rect)
    }
}

struct ActionGlyphView: View {
    let glyph: ActionGlyph
    var size: CGFloat = 16
    var strokeWidthRatio: CGFloat = 1.9 / 24.0

    var body: some View {
        Rectangle()
            .fill()
            .mask {
                ZStack {
                    ActionGlyphFillShape(glyph: glyph)
                        .fill(Color.white)
                    ActionGlyphShape(glyph: glyph)
                        .stroke(
                            Color.white,
                            style: StrokeStyle(
                                lineWidth: size * strokeWidthRatio,
                                lineCap: .round,
                                lineJoin: .round
                            )
                        )
                }
                .compositingGroup()
            }
            .overlay {
                if glyph == .marker {
                    ActionGlyphFillShape(glyph: glyph).fill(Color(nsColor: Ink.palette[2]))
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

extension Ink {
    // 顺序与 palette 一致。
    static var paletteNames: [String] {
        [tr("红色"), tr("橙色"), tr("黄色"), tr("绿色"), tr("青色"), tr("蓝色"), tr("紫色"), tr("粉色"), tr("黑色"), tr("灰色"), tr("白色")]
    }
}

extension View {
    @ViewBuilder func floatingSurface<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Theme.rule, lineWidth: 0.5).allowsHitTesting(false))
                .shadow(color: .black.opacity(0.10), radius: 7, y: 3)
        }
    }

    // 内容铺满浮层窗口时由系统画阴影，自绘阴影会被窗口边界裁出方角。
    func darkHUDSurface<S: InsettableShape>(_ shape: S, shadow: Bool = true) -> some View {
        background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Theme.hudBackground)
            }
        }
        .overlay(shape.strokeBorder(Theme.hudInnerStroke, lineWidth: 0.5).allowsHitTesting(false))
        .shadow(color: .black.opacity(shadow ? 0.28 : 0), radius: 14, y: 5)
    }

    func solidFloatingSurface<S: InsettableShape>(_ shape: S) -> some View {
        darkHUDSurface(shape)
    }

    func primaryAction(_ color: Color = Theme.accentFill, height: CGFloat = 34) -> some View {
        buttonStyle(FloatingActionStyle(color: color, height: height))
    }
}

// 截图预览与录制条不抢前台焦点，主操作仍需清晰可辨。
private struct FloatingActionStyle: ButtonStyle {
    let color: Color
    var height: CGFloat = 34
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = Capsule(style: .circular)
        let compact = height <= 28
        // 固定为文字的自然宽度，避免按钮换行，或撑到上限后挤掉同一行的其他文字。
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, compact ? 11 : 14)
            .frame(height: height)
            .foregroundStyle(.white)
            .background {
                ZStack {
                    shape.fill(color)
                    shape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.10), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
            .overlay(shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
            .overlay(
                shape.fill(
                    configuration.isPressed
                        ? Color.black.opacity(0.14)
                        : (hovered && enabled ? Color.white.opacity(0.10) : .clear)
                )
            )
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
            .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: hovered)
            .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: configuration.isPressed)
    }
}

struct EditorDragHandle: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ScreenshotDragButton(origin: .editor(model))
            .frame(width: 34, height: 28)
            .disabled(model.busy || model.cropping != nil)
    }
}

struct EditorToolbarTools: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var settings: ScreenshotSettings

    init(model: EditorModel, settings: ScreenshotSettings? = nil) {
        self.model = model
        self.settings = settings ?? model.settings ?? Studio.shared.settings
    }

    private var toolGroups: [[DrawingTool]] {
        let visible = settings.visibleEditorTools
        let leading = visible.filter { $0 == .select }
        let shapes = visible.filter { [.pen, .marker, .line, .arrow, .rect, .oval].contains($0) }
        let extras = visible.filter { [.text, .number, .mosaic, .measure, .magnify, .crop].contains($0) }
        return [leading, shapes, extras].filter { !$0.isEmpty }
    }

    var body: some View {
        HStack(spacing: 1) {
            ToolButton(symbol: "arrow.uturn.backward", title: tr("撤销　⌘Z"), size: 13, buttonSize: 28) {
                model.undo()
            }.disabled(!model.canUndo)
            ToolButton(symbol: "arrow.uturn.forward", title: tr("重做　⇧⌘Z"), size: 13, buttonSize: 28) {
                model.undo(true)
            }.disabled(!model.canRedo)
            Divider().frame(height: 16).padding(.horizontal, 4)
            ForEach(Array(toolGroups.enumerated()), id: \.offset) { groupIndex, group in
                if groupIndex > 0 {
                    Divider().frame(height: 16).padding(.horizontal, 2)
                }
                ForEach(group, id: \.self) { tool in
                    ToolButton(
                        symbol: tool.symbol,
                        glyph: tool.toolbarGlyph,
                        title: tr(tool.rawValue) + "　" + tool.key.uppercased(),
                        active: model.tool == tool,
                        size: 14,
                        buttonSize: 28
                    ) {
                        model.choose(tool)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }
}

struct ToolButton: View {
    let symbol: String?
    var glyph: ActionGlyph? = nil
    let title: String
    var active = false
    var size: CGFloat = 17
    var buttonSize: CGFloat = 35
    let perform: () -> Void
    @ViewState private var hover = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: perform) {
            Group {
                if let glyph {
                    ActionGlyphView(glyph: glyph, size: buttonSize < 32 ? 18 : 20)
                } else if symbol == "textformat" {
                    Text("T").font(.system(size: buttonSize < 32 ? 15 : 19, weight: .semibold, design: .serif))
                } else if let symbol {
                    Image(systemName: symbol).font(.system(size: size, weight: .medium))
                }
            }
            .frame(width: buttonSize, height: buttonSize).contentShape(Circle())
            .foregroundStyle(active ? Color.white : (colorScheme == .dark ? Color.white.opacity(0.92) : Theme.ink))
            .opacity(enabled ? 1 : 0.33)
            .background(
                active ? Theme.accentFill : (colorScheme == .dark ? Color.white.opacity(hover && enabled ? 0.12 : 0) : Color.primary.opacity(hover && enabled ? 0.07 : 0)),
                in: Circle())
        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
            .accessibilityAddTraits(active ? .isSelected : [])
            .onHover { hover = $0 }
    }
}

struct Separator: View {
    var body: some View { Divider().frame(height: 18).padding(.horizontal, 4) }
}

struct EditorView: View {
    @ObservedObject var model: EditorModel
    @AppStorage(ImageZoom.smoothKey) private var smooth = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .trailing) {
                ImageCanvas(model: model, smooth: smooth)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                    .contextMenu {
                        Menu(tr("缩放比例与适合窗口")) { ImageZoomOptions { model.setZoom($0) } }
                        Toggle(tr("平滑插值"), isOn: $smooth)
                    }
                    .overlay(alignment: .bottom) { feedback.padding(.bottom, 18) }
                if model.inspectorVisible {
                    Inspector(model: model).frame(width: 272).padding(.trailing, 14).padding(.vertical, 10)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: model.inspectorVisible)
            bottomStrip
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .padding(.top, 6)
        }
        .background(Color(nsColor: Theme.workspace).ignoresSafeArea())
        .sheet(item: $model.rangeAction) { action in ImageRangeSheet(model: model, action: action) }
        .sheet(isPresented: $model.reporting) { ReportSheet(model: model) }
        .tint(Theme.accent)
    }

    @ViewBuilder private var feedback: some View {
        if !model.message.isEmpty {
            Label(model.message, systemImage: "checkmark.circle.fill").lineLimit(1).font(.body.weight(.medium))
                .padding(.horizontal, 17).padding(.vertical, 10).floatingSurface(Capsule()).allowsHitTesting(false)
        }
    }

    private var bottomStrip: some View {
        HStack(spacing: 10) {
            zoomBar
            if let area = model.cropping {
                HStack(spacing: 12) {
                    Text("\(Int(area.width)) × \(Int(area.height)) px").font(.callout.monospacedDigit())
                    Button(tr("取消")) { model.choose(.select) }.buttonStyle(.plain)
                    Button(tr("完成裁剪")) { model.applyCrop() }.primaryAction(height: 26).disabled(area.width < 2 || area.height < 2)
                }
                .padding(.leading, 14).padding([.vertical, .trailing], 4)
                .floatingSurface(Capsule()).fixedSize()
            } else {
                AnnotationProperties(model: model)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .floatingSurface(Capsule())
                    .fixedSize()
            }
            Spacer(minLength: 0)
            inspectorToggle
        }
        .frame(height: 36)
    }

    struct AnnotationProperties: View {
        @ObservedObject var model: EditorModel
        var inSelection = false
        private var tool: DrawingTool { model.activeTool }
        private var divider: some View { Divider().frame(height: 14) }

        private func change<Value>(_ key: WritableKeyPath<Ink, Value>, _ value: Value) {
            var ink = model.ink
            ink[keyPath: key] = value
            model.updateInk(ink)
        }

        var body: some View {
            HStack(spacing: 6) {
                if tool == .select {
                    Text(tr("点选标注可调整端点或属性"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.secondary)
                        .padding(.horizontal, 6)
                } else if tool != .crop {
                    colorOrRedaction
                    sizes
                    arrowStyles
                    if inSelection { selectionStyles }
                    if tool == .text {
                        divider
                        toggle(tr("底色标签"), \.label)
                    }
                    shadow
                }
            }
        }

        @ViewBuilder private var colorOrRedaction: some View {
            if tool == .mosaic {
                HStack(spacing: 2) {
                    ForEach(RedactStyle.allCases, id: \.self) { style in
                        option(tr(style.rawValue), selected: model.ink.redact == style) {
                            change(\.redact, style)
                        }
                    }
                }
            } else {
                let names = Ink.paletteNames
                let selectedColor = model.ink.paletteIndex
                HStack(spacing: 5) {
                    ForEach([0, 1, 2, 3, 5, 6, 8, 10], id: \.self) { i in
                        let color = Ink.palette[i]
                        let isSelected = selectedColor == i
                        Button { change(\.color, color) } label: {
                            Circle().fill(Color(nsColor: color)).frame(width: 15, height: 15)
                                .overlay(Circle().stroke(inSelection ? Color.white.opacity(0.35) : Theme.rule, lineWidth: 0.7))
                                .overlay(
                                    Circle().stroke(
                                        isSelected ? (inSelection || i == 10 ? Theme.accent : Color(nsColor: color)) : .clear,
                                        lineWidth: 1.8
                                    ).padding(-2.5)
                                )
                                .frame(width: 20, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(names[i])
                        .accessibilityLabel(names[i])
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
        }

        @ViewBuilder private var sizes: some View {
            if tool != .mosaic || model.ink.redact != .solid {
                divider
                HStack(spacing: 2) {
                    ForEach(Array(model.sizePresets.enumerated()), id: \.offset) { idx, val in
                        let dot: CGFloat = idx == 0 ? 5 : (idx == 1 ? 8 : 11)
                        let active = model.selectedPreset == val
                        Button { model.applyPreset(val) } label: {
                            Group {
                                if inSelection && (tool == .text || tool == .number) {
                                    Text("\(Int(val))").font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                                } else {
                                    Circle().frame(width: dot, height: dot)
                                }
                            }
                            .foregroundStyle(active ? Theme.accent : Color.primary.opacity(inSelection ? 0.88 : 0.65))
                            .frame(width: 22, height: 24)
                            .background(active ? Theme.accent.opacity(0.15) : .clear, in: Circle())
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(model.sizeLabel + " \(Int(val)) px　[ / ]")
                        .accessibilityLabel(model.sizeLabel + " \(Int(val)) px")
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
        }

        @ViewBuilder private var arrowStyles: some View {
            if tool == .arrow {
                divider
                HStack(spacing: 2) {
                    ForEach(ArrowShape.allCases, id: \.self) { shape in
                        let selected = model.ink.arrow == shape
                        Button { change(\.arrow, shape) } label: {
                            Canvas { context, _ in
                                var ink = Ink(.arrow)
                                ink.arrow = shape
                                let path = Path(
                                    Mark(tool: .arrow, a: CGPoint(x: 2, y: 12), b: CGPoint(x: 16, y: 2), ink: ink).path(0.28)
                                )
                                let c = GraphicsContext.Shading.color(selected ? Theme.accent : Theme.text)
                                if [.curved, .filled].contains(shape) {
                                    context.fill(path, with: c)
                                } else {
                                    context.stroke(
                                        path, with: c,
                                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                                }
                            }
                            .frame(width: 18, height: 14)
                            .frame(width: 26, height: 24)
                            .background(selected ? Theme.accent.opacity(0.15) : .clear, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(tr(shape.rawValue + "箭头"))
                        .accessibilityLabel(tr(shape.rawValue + "箭头"))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }

        @ViewBuilder private var shadow: some View {
            if tool != .mosaic && tool != .magnify {
                divider
                Button { change(\.shadow, !model.ink.shadow) } label: {
                    HStack(spacing: 4) {
                        ActionGlyphView(glyph: .shadow, size: inSelection ? 15 : 13.5)
                        if !inSelection {
                            Text(tr("阴影")).font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .padding(.horizontal, inSelection ? 5 : 8)
                    .frame(height: 24)
                    .foregroundStyle(model.ink.shadow ? Theme.accent : .primary)
                    .background(model.ink.shadow ? Theme.accent.opacity(0.15) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(model.ink.shadow ? tr("关闭阴影") : tr("开启阴影"))
                .accessibilityLabel(tr("阴影"))
                .accessibilityAddTraits(model.ink.shadow ? .isSelected : [])
            }
        }

        // 选区没有常驻检查器，直接提供当前工具最常用的样式。
        @ViewBuilder private var selectionStyles: some View {
            switch tool {
            case .rect, .oval, .line:
                divider
                if tool != .line { toggle(tr("填充"), \.fill) }
                toggle(tr("虚线"), \.dashed)
            case .pen, .marker:
                divider
                Menu {
                    ForEach([25, 50, 75, 100], id: \.self) { percent in
                        Button("\(percent)%") { change(\.opacity, CGFloat(percent) / 100) }
                    }
                } label: {
                    Text("\(Int((model.ink.opacity * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help(tr("不透明度")).accessibilityLabel(tr("不透明度"))
            case .text:
                divider
                toggle(tr("加粗"), \.bold)
            case .number:
                divider
                toggle(tr("白色描边"), \.outline)
            case .magnify:
                divider
                ForEach([2, 3, 4], id: \.self) { factor in
                    option("\(factor)×", selected: (model.ink.magnification ?? 2) == factor) {
                        change(\.magnification, factor)
                    }
                }
            default:
                EmptyView()
            }
        }

        private func toggle(_ title: String, _ key: WritableKeyPath<Ink, Bool>) -> some View {
            let selected = model.ink[keyPath: key]
            return option(title, selected: selected) { change(key, !selected) }
        }

        private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .foregroundStyle(selected ? Theme.accent : .primary)
                    .background(selected ? Theme.accent.opacity(0.15) : .clear, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private var inspectorToggle: some View {
        Button {
            model.inspectorVisible.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3").font(.system(size: 12.5, weight: .medium))
                Text(tr("样式与背景")).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .foregroundStyle(model.inspectorVisible ? Theme.accent : .primary)
            .background(model.inspectorVisible ? Theme.accent.opacity(0.14) : .clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .floatingSurface(Capsule())
        .accessibilityLabel(tr("样式与背景"))
        .accessibilityAddTraits(model.inspectorVisible ? .isSelected : [])
        .help(tr("显示或隐藏样式与背景　I"))
    }

    private var zoomBar: some View {
        HStack(spacing: 0) {
            ToolButton(symbol: "minus", title: tr("缩小　⌘−"), size: 11, buttonSize: 26) {
                model.setZoom(model.zoomFactor / ImageZoom.step)
            }
            .disabled(model.zoomFactor <= ImageZoom.minimum(fit: model.fitted))
            Menu {
                ImageZoomOptions { model.setZoom($0) }
                Divider()
                Toggle(tr("平滑插值"), isOn: $smooth)
            } label: {
                Text(verbatim: ImageZoom.label(model.zoomFactor))
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 42)
                .help(tr("捏合或按住 ⌘ 滚动缩放，⌘1 恢复 100%，⌘0 适合窗口"))
            ToolButton(symbol: "plus", title: tr("放大　⌘+"), size: 11, buttonSize: 26) {
                model.setZoom(model.zoomFactor * ImageZoom.step)
            }
            .disabled(model.zoomFactor >= ImageZoom.maximum)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .floatingSurface(Capsule())
        .fixedSize()
    }
}

struct Inspector: View {
    @ObservedObject var model: EditorModel
    var inline = false
    var tool: DrawingTool { model.activeTool }
    func change<T>(_ key: WritableKeyPath<Ink, T>, _ value: T, slider: Bool = false) {
        var ink = model.ink
        ink[keyPath: key] = value
        model.updateInk(ink, slider: slider)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ModaSegmentedPicker(tr("设置"), selection: $model.background, options: [false, true]) { $0 ? tr("背景") : tr("标注样式") }
                    .controlSize(.large)
                Spacer(minLength: 0)
                Button {
                    model.inspectorVisible = false
                } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(
                        width: 28, height: 28
                    )
                    .background(.primary.opacity(0.065), in: Circle())
                }.buttonStyle(.plain).help(tr("收起面板")).accessibilityLabel(tr("收起面板"))
            }.padding(16)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.background { borderPanel } else { stylePanel }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 6)
            }.scrollBounceBehavior(.basedOnSize)
            HStack {
                Button {
                    if model.background { model.updateBorder(BorderStyle()) } else { model.updateInk(Ink(tool)) }
                } label: {
                    Label(tr("恢复默认"), systemImage: "arrow.counterclockwise")
                }.buttonStyle(.plain).disabled(!model.background && [.select, .crop].contains(tool))
                Spacer()
                Button {
                    Studio.shared.showShortcuts()
                } label: {
                    Image(systemName: "keyboard").font(.system(size: 17))
                }
                .buttonStyle(.plain).help(tr("快捷键")).accessibilityLabel(tr("快捷键"))
            }.padding(.horizontal, 20).frame(height: 48).foregroundStyle(.secondary).font(.system(size: 12))
        }.floatingSurface(RoundedRectangle(cornerRadius: 24))
    }
    @ViewBuilder var stylePanel: some View {
        if tool == .select {
            Label(tr("选择与移动"), systemImage: "cursorarrow")
            Text(tr("点选标注来修改样式，拖动可移动。双击文字可编辑内容。")).font(.system(size: 13)).foregroundStyle(Theme.secondary).lineSpacing(
                4)
            Button(tr("清空标注")) {
                var state = model.edits
                state.marks = []
                model.replace(state)
            }.disabled(model.edits.marks.isEmpty)
        } else if tool == .crop {
            Label(tr("裁剪"), systemImage: "crop")
            Text(tr("拖动选择保留的区域，按回车键完成裁剪。")).foregroundStyle(Theme.secondary).lineSpacing(4)
            if let box = model.cropping { Text("\(Int(box.width)) × \(Int(box.height)) px").monospacedDigit() }
        } else if tool == .mosaic {
            VStack(alignment: .leading, spacing: 8) {
                Text(tr("遮挡方式"))
                ModaSegmentedPicker(
                    tr("遮挡方式"),
                    selection: Binding(get: { model.ink.redact }, set: { change(\.redact, $0) }),
                    options: RedactStyle.allCases
                ) { tr($0.rawValue) }
            }
            if model.ink.redact != .solid {
                numberField(model.ink.redact == .blur ? tr("模糊强度") : tr("马赛克大小"), model.ink.width, 3...40) {
                    change(\.width, $0, slider: true)
                }
            }
        } else {
            if tool == .arrow { arrowPicker }
            if tool == .magnify {
                HStack {
                    Text(tr("放大倍数"))
                    Spacer()
                    ModaSegmentedPicker(tr("放大倍数"), selection: Binding(get: { model.ink.magnification ?? 2 },
                        set: { change(\.magnification, $0) }), options: [2, 3, 4]) { "\($0)×" }
                }
            }
            HStack {
                Text(tr("颜色"))
                Spacer()
                if !inline {
                    Button {
                        NSColorSampler().show { color in if let color { change(\.color, color) } }
                    } label: {
                        Image(systemName: "eyedropper").font(.system(size: 14))
                    }.buttonStyle(.plain).help(tr("从屏幕取色")).accessibilityLabel(tr("从屏幕取色"))
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: 6), spacing: 13) {
                ForEach(Ink.palette.indices, id: \.self) { i in
                    let color = Ink.palette[i]
                    let isSelected = model.ink.paletteIndex == i
                    Button {
                        change(\.color, color)
                    } label: {
                        Circle().fill(Color(nsColor: color)).frame(width: 23, height: 23)
                            .overlay(Circle().stroke(Theme.rule, lineWidth: 0.8))
                            .overlay(
                                Circle().stroke(
                                    isSelected
                                        ? (i == 10 ? Theme.accent : Color(nsColor: color)) : .clear, lineWidth: 1.8
                                ).padding(-3))
                    }.buttonStyle(.plain).accessibilityLabel(
                        Ink.paletteNames[i])
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
                if !inline {
                    ColorPicker(
                        tr("自定义颜色"),
                        selection: Binding(
                            get: { Color(nsColor: model.ink.color) }, set: { change(\.color, NSColor($0)) }),
                        supportsOpacity: false
                    ).labelsHidden().controlSize(.large).frame(width: 23, height: 23)
                        .clipShape(Circle()).contentShape(Circle())
                        .overlay(Circle().strokeBorder(Theme.spectrum, lineWidth: 4).allowsHitTesting(false))
                        .help(tr("自定义颜色"))
                }
            }.padding(.bottom, 4)
            Divider()
            if [.text, .number].contains(tool) {
                numberField(tool == .number ? tr("直径") : tr("字号"), model.ink.fontSize, 10...64) {
                    change(\.fontSize, $0, slider: true)
                }
            } else {
                numberField(tr("粗细"), model.ink.width, 1...(tool == .marker ? 36 : 14)) {
                    change(\.width, $0, slider: true)
                }
            }
            if tool != .magnify {
                numberField(tr("不透明度"), model.ink.opacity * 100, 5...100, unit: "%") {
                    change(\.opacity, $0 / 100, slider: true)
                }
            }
            if tool != .magnify { Divider() }
            if tool == .text {
                HStack {
                    Text(tr("字体"))
                    Spacer()
                    ModaMenuPicker(tr("字体"), selection: Binding(get: { model.ink.font }, set: { change(\.font, $0) }), options: AnnotationFont.allCases) { tr($0.rawValue) }
                }
                toggle(tr("加粗"), \.bold)
                toggle(tr("底色标签"), \.label)
            }
            if [.rect, .oval].contains(tool) { toggle(tr("填充"), \.fill) }
            if [.rect, .oval, .line].contains(tool) { toggle(tr("虚线"), \.dashed) }
            if tool != .magnify { toggle(tr("阴影"), \.shadow) }
            if ![.measure, .magnify].contains(tool) && (tool != .text || model.ink.label) { toggle(tr("白色描边"), \.outline) }
        }
        if model.tool == .select && model.selected != nil {
            Button(tr("删除标注"), role: .destructive, action: model.delete)
        }
    }
    var arrowPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("箭头样式"))
            HStack(spacing: 0) {
                ForEach(ArrowShape.allCases, id: \.self) { shape in
                    let selected = model.ink.arrow == shape
                    Button {
                        change(\.arrow, shape)
                    } label: {
                        Canvas { context, size in
                            var ink = Ink(.arrow)
                            ink.arrow = shape
                            let path = Path(
                                Mark(tool: .arrow, a: CGPoint(x: 2, y: 15), b: CGPoint(x: 21, y: 3), ink: ink).path(
                                    0.24))
                            let c = GraphicsContext.Shading.color(selected ? Theme.accent : Theme.text)
                            if [.curved, .filled].contains(shape) {
                                context.fill(path, with: c)
                            } else {
                                context.stroke(
                                    path, with: c,
                                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            }
                        }.frame(width: 23, height: 18).frame(maxWidth: .infinity).frame(height: 32)
                            .background(selected ? Theme.card : .clear, in: Capsule())
                            .shadow(color: .black.opacity(selected ? 0.08 : 0), radius: 2, y: 1)
                            .contentShape(Capsule())
                    }.buttonStyle(.plain).help(tr(shape.rawValue + "箭头")).accessibilityLabel(tr(shape.rawValue + "箭头"))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }.padding(3).background(Color.primary.opacity(0.055), in: Capsule())
        }
    }
    func toggle(_ label: String, _ key: WritableKeyPath<Ink, Bool>) -> some View {
        HStack {
            Text(label)
            Spacer()
            Toggle(label, isOn: Binding(get: { model.ink[keyPath: key] }, set: { change(key, $0) })).labelsHidden()
                .toggleStyle(.modaSwitch).controlSize(.small)
        }
    }
    func numberField(
        _ label: String, _ value: CGFloat, _ range: ClosedRange<CGFloat>, unit: String = " px",
        onChange: @escaping (CGFloat) -> Void
    ) -> some View {
        VStack(spacing: 7) {
            HStack {
                Text(label)
                Spacer()
                Text(String(Int(value.rounded())) + unit).font(.callout.monospacedDigit()).foregroundStyle(
                    .secondary)
            }
            Slider(
                value: Binding(get: { value }, set: { onChange($0.rounded()) }), in: range,
                onEditingChanged: model.sliderEditingChanged
            ).accessibilityLabel(label).controlSize(.small)
        }
    }
    @ViewBuilder var borderPanel: some View {
        BackgroundPresets(model: model)
        Text(tr("背景样式"))
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: 3), spacing: 9) {
            ForEach(BorderStyle.themes.indices, id: \.self) { i in
                Button {
                    var frame = model.displayedBorder
                    frame.index = i
                    model.updateBorder(frame)
                } label: {
                    ZStack {
                        if i == 0 {
                            Theme.card
                            Image(systemName: "nosign").foregroundStyle(Theme.secondary)
                        } else {
                            LinearGradient(
                                colors: BorderStyle.themes[i].map { Color(nsColor: NSColor(hex: $0)) },
                                startPoint: .topLeading, endPoint: .bottomTrailing)
                        }
                    }.frame(height: 43).clipShape(RoundedRectangle(cornerRadius: 8)).overlay(
                        RoundedRectangle(cornerRadius: 8).stroke(
                            model.displayedBorder.index == i ? Theme.accent : Theme.rule,
                            lineWidth: model.displayedBorder.index == i ? 2 : 1))
                }.buttonStyle(.plain).help(i == 0 ? tr("无背景") : tr("背景 %ld", i))
                    .accessibilityLabel(i == 0 ? tr("无背景") : tr("背景 %ld", i))
                    .accessibilityAddTraits(model.displayedBorder.index == i ? .isSelected : [])
            }
        }
        Divider()
        borderField(tr("边距"), \.margin, 180)
        borderField(tr("圆角"), \.radius, 70)
        borderField(tr("阴影"), \.shadow, 100)
    }
    func borderField(_ title: String, _ key: WritableKeyPath<BorderStyle, CGFloat>, _ max: CGFloat) -> some View {
        numberField(title, model.displayedBorder[keyPath: key], 0...max) { value in
            var style = model.displayedBorder
            if style.index == 0 { style.index = 1 }
            style[keyPath: key] = value
            model.updateBorder(style, slider: true)
        }
    }
}
