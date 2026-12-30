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
    let showsAllTools: Bool
    private var tools: [DrawingTool] { DrawingTool.allCases.filter { $0 != .crop } }
    private var divider: some View { Divider().frame(height: 16).opacity(0.35) }

    var body: some View {
        HStack(spacing: compact ? 3 : 5) {
            if showsAllTools {
                if compact {
                    toolMenu
                } else {
                    ForEach(tools, id: \.self) { tool in
                        DirectToolButton(model: model, tool: tool, annotating: true, title: title(for: tool)) {
                            model.choose(tool)
                        }
                    }
                }
                divider
            }
            EditorView.AnnotationProperties(model: model, inSelection: true)
            if showsAllTools || model.canUndo || model.canRedo {
                divider
                history
            }
        }
        .frame(height: 32)
    }

    private func title(for tool: DrawingTool) -> String {
        tr(tool.rawValue) + "　" + tool.key.uppercased()
    }

    private var toolMenu: some View {
        Menu {
            ForEach(tools, id: \.self) { tool in
                Button { model.choose(tool) } label: {
                    Label {
                        Text(title(for: tool))
                    } icon: {
                        if let glyph = CaptureBar.directToolGlyph(for: tool) {
                            Image(nsImage: glyph.image(size: 16))
                        } else if let symbol = tool.symbol {
                            Image(systemName: symbol)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                if let glyph = CaptureBar.directToolGlyph(for: model.tool) {
                    ActionGlyphView(glyph: glyph, size: 16)
                } else if let symbol = model.tool.symbol {
                    Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.75)
            }
            .frame(minWidth: 34, minHeight: 26)
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(tr(model.tool.rawValue))
    }

    @ViewBuilder private var history: some View {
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
}
