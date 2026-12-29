import SwiftUI

enum SelectionCommand: CaseIterable {
    case text, qr, pin, privacy

    var title: String {
        switch self {
        case .text: tr("识别并复制文字")
        case .qr: tr("复制二维码内容")
        case .pin: tr("置顶图片")
        case .privacy: tr("核对遮挡")
        }
    }
    var key: String {
        switch self {
        case .text: "o"
        case .qr: "q"
        case .pin: "p"
        case .privacy: "d"
        }
    }
    var symbol: String {
        switch self {
        case .text: "text.viewfinder"
        case .qr: "qrcode.viewfinder"
        case .pin: "pin"
        case .privacy: "lock.shield"
        }
    }
}

extension EditorModel {
    func annotations(in area: CGRect) -> Edits? {
        guard !edits.marks.isEmpty else { return nil }
        let box = area.applying(CGAffineTransform(scaleX: sourceScale, y: sourceScale)).integral
        let marks = edits.marks.map { $0.moved(-box.minX, -box.minY) }
        return Edits(crop: CGRect(origin: .zero, size: box.size), marks: marks, annotationUnit: sourceScale)
    }
}

struct SelectionTools: View {
    @ObservedObject var model: EditorModel
    let compact: Bool
    private var tools: [DrawingTool] { DrawingTool.allCases.filter { $0 != .crop } }
    private var quickPalette: [Int] { compact ? [0, 1, 3, 5, 8, 10] : [0, 1, 2, 3, 5, 6, 8, 10] }

    private func applyColor(_ color: NSColor) {
        var ink = model.ink
        ink.color = color
        model.updateInk(ink)
    }

    var body: some View {
        HStack(spacing: compact ? 3 : 5) {
            if compact {
                Menu {
                    ForEach(tools, id: \.self) { tool in
                        Button { model.choose(tool) } label: {
                            if let symbol = tool.symbol {
                                Label(tr(tool.rawValue) + "　" + tool.key.uppercased(), systemImage: symbol)
                            } else {
                                Label {
                                    Text(tr(tool.rawValue) + "　" + tool.key.uppercased())
                                } icon: {
                                    Image(nsImage: ActionGlyph.mosaic.image(size: 15, strokeWidthRatio: 1.9 / 24.0))
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        if let symbol = model.tool.symbol {
                            Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                        } else {
                            Image(
                                nsImage: ActionGlyph.mosaic.image(
                                    size: 15.5,
                                    strokeWidthRatio: 1.9 / 24.0,
                                    color: NSColor.white.withAlphaComponent(0.92)
                                )
                            )
                            .renderingMode(.original)
                        }
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.75)
                    }
                    .frame(minWidth: 34, minHeight: 26)
                    .contentShape(Capsule())
                }.menuStyle(.borderlessButton).fixedSize().help(tr(model.tool.rawValue))
            } else {
                ForEach(tools, id: \.self) { tool in
                    compactToolButton(tool)
                }
            }
            Divider().frame(height: 16).opacity(0.35)
            if model.activeTool != .select && model.activeTool != .mosaic {
                HStack(spacing: compact ? 4 : 5) {
                    ForEach(quickPalette, id: \.self) { idx in
                        let color = Ink.palette[idx]
                        let isSelected = model.ink.color == color
                        Button {
                            applyColor(color)
                        } label: {
                            Circle().fill(Color(nsColor: color))
                                .frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.white.opacity(idx == 8 ? 0.45 : 0.25), lineWidth: 0.7))
                                .overlay(
                                    Circle().stroke(isSelected ? Theme.accent : .clear, lineWidth: 1.8)
                                        .padding(-2.5)
                                )
                                .frame(width: 20, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(Ink.paletteNames[idx])
                        .accessibilityLabel(Ink.paletteNames[idx])
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                Divider().frame(height: 16).opacity(0.35)
            }
            if model.activeTool == .mosaic {
                if compact {
                    Menu {
                        ForEach(RedactStyle.allCases, id: \.self) { style in
                            Button {
                                var ink = model.ink
                                ink.redact = style
                                model.updateInk(ink)
                            } label: {
                                Text(tr(style.rawValue))
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(tr(model.ink.redact.rawValue)).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.75)
                        }
                        .padding(.horizontal, 6)
                        .frame(minHeight: 24)
                        .contentShape(Capsule())
                    }.menuStyle(.borderlessButton).fixedSize().help(tr("遮挡方式"))
                } else {
                    HStack(spacing: 2) {
                        ForEach(RedactStyle.allCases, id: \.self) { style in
                            let isSelected = model.ink.redact == style
                            Button {
                                var ink = model.ink
                                ink.redact = style
                                model.updateInk(ink)
                            } label: {
                                Text(tr(style.rawValue))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 7)
                                    .frame(height: 22)
                                    .foregroundStyle(isSelected ? Theme.accent : Color.white.opacity(0.86))
                                    .background(isSelected ? Theme.accent.opacity(0.22) : .clear, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(tr(style.rawValue))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
                Divider().frame(height: 16).opacity(0.35)
            }
            if model.activeTool != .select && !(model.activeTool == .mosaic && model.ink.redact == .solid) {
                HStack(spacing: 2) {
                    ForEach(Array(model.sizePresets.enumerated()), id: \.offset) { index, value in
                        let dotSize: CGFloat = index == 0 ? 5 : (index == 1 ? 8 : 11)
                        let isSelected = model.selectedPreset == value
                        Button {
                            model.applyPreset(value)
                        } label: {
                            Circle()
                                .fill(isSelected ? Theme.accent : Color.white.opacity(0.85))
                                .frame(width: dotSize, height: dotSize)
                                .frame(width: 22, height: 24)
                                .background(isSelected ? Theme.accent.opacity(0.22) : .clear, in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(model.sizeLabel + " \(Int(value)) px　[ / ]")
                        .accessibilityLabel(model.sizeLabel + " \(Int(value)) px")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                Divider().frame(height: 16).opacity(0.35)
            }
            if ![.select, .crop, .mosaic, .magnify].contains(model.activeTool) {
                Button {
                    var ink = model.ink
                    ink.shadow.toggle()
                    model.updateInk(ink)
                } label: {
                    ActionGlyphView(glyph: .shadow, size: 15.0, strokeWidthRatio: 1.9 / 24.0)
                        .frame(width: 26, height: 26)
                        .foregroundStyle(model.ink.shadow ? Theme.accent : Color.white.opacity(0.84))
                        .background(model.ink.shadow ? Theme.accent.opacity(0.22) : .clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(model.ink.shadow ? tr("关闭阴影") : tr("开启阴影"))
                .accessibilityLabel(tr("阴影"))
                .accessibilityAddTraits(model.ink.shadow ? .isSelected : [])
                Divider().frame(height: 16).opacity(0.35)
            }
            Button { model.undo() } label: {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 12.5, weight: .medium))
                    .frame(width: 26, height: 26).contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(!model.canUndo)
            .opacity(model.canUndo ? 0.95 : 0.35)
            .help(tr("撤销　⌘Z")).accessibilityLabel(tr("撤销　⌘Z"))

            Button { model.undo(true) } label: {
                Image(systemName: "arrow.uturn.forward").font(.system(size: 12.5, weight: .medium))
                    .frame(width: 26, height: 26).contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(!model.canRedo)
            .opacity(model.canRedo ? 0.95 : 0.35)
            .help(tr("重做　⇧⌘Z")).accessibilityLabel(tr("重做　⇧⌘Z"))
        }
        .frame(height: 32)
    }

    private func compactToolButton(_ tool: DrawingTool) -> some View {
        let active = model.tool == tool
        return Button { model.choose(tool) } label: {
            Group {
                if let glyph = CaptureBar.directToolGlyph(for: tool) {
                    ActionGlyphView(glyph: glyph, size: 15.5, strokeWidthRatio: 1.9 / 24.0)
                } else if tool.symbol == "textformat" {
                    Text("T").font(.system(size: 15, weight: .semibold, design: .serif))
                } else if let symbol = tool.symbol {
                    Image(systemName: symbol).font(.system(size: 13.5, weight: .medium))
                } else {
                    ActionGlyphView(glyph: .mosaic, size: 15.5, strokeWidthRatio: 1.9 / 24.0)
                }
            }
            .frame(width: 26, height: 26)
            .foregroundStyle(active ? Color.white : Color.white.opacity(0.9))
            .background(active ? Theme.accentFill : .clear, in: Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(tr(tool.rawValue) + "　" + tool.key.uppercased())
        .accessibilityLabel(tr(tool.rawValue) + "　" + tool.key.uppercased())
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
