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
    @ViewState private var showStyle = false
    private var tools: [DrawingTool] { DrawingTool.allCases.filter { $0 != .crop } }

    var body: some View {
        HStack(spacing: 2) {
            if compact {
                Menu {
                    ForEach(tools, id: \.self) { tool in
                        Button { model.choose(tool) } label: {
                            Label(tr(tool.rawValue) + "　" + tool.key.uppercased(), systemImage: tool.symbol ?? "checkerboard.rectangle")
                        }
                    }
                } label: {
                    Image(systemName: model.tool.symbol ?? "checkerboard.rectangle").font(.system(size: 16))
                }.menuStyle(.borderlessButton).fixedSize().help(tr(model.tool.rawValue))
            } else {
                ForEach(tools, id: \.self) { tool in
                    ToolButton(symbol: tool.symbol, title: tr(tool.rawValue) + "　" + tool.key.uppercased(),
                        active: model.tool == tool, size: 16) {
                        model.choose(tool)
                    }
                }
            }
            Button {
                model.canvas?.finishEditing()
                showStyle.toggle()
            } label: {
                Group {
                    if model.activeTool == .select || model.activeTool == .mosaic {
                        Image(systemName: "paintpalette").font(.system(size: 16))
                    } else {
                        Circle().fill(Color(nsColor: model.ink.color)).frame(width: 17, height: 17)
                            .overlay(Circle().stroke(Theme.rule, lineWidth: 0.8))
                    }
                }.frame(width: 35, height: 35).contentShape(Circle())
            }.buttonStyle(.plain).help(tr("标注样式")).accessibilityLabel(tr("标注样式"))
                .popover(isPresented: $showStyle) {
                    VStack(alignment: .leading, spacing: 12) {
                        Inspector(model: model, inline: true).stylePanel
                        if model.activeTool != .select {
                            Button(tr("恢复默认")) { model.updateInk(Ink(model.activeTool)) }
                        }
                    }.frame(width: 232).padding(16).tint(Theme.accent)
                }
            Separator()
            ToolButton(symbol: "arrow.uturn.backward", title: tr("撤销　⌘Z"), size: 15) {
                model.undo()
            }.disabled(!model.canUndo)
            ToolButton(symbol: "arrow.uturn.forward", title: tr("重做　⇧⌘Z"), size: 15) {
                model.undo(true)
            }.disabled(!model.canRedo)
        }
    }
}
