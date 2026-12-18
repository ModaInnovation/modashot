import SwiftUI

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
    @ViewState private var showStyle = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(DrawingTool.allCases.filter { $0 != .crop }, id: \.self) { tool in
                ToolButton(symbol: tool.symbol, title: tr(tool.rawValue) + "　" + tool.key.uppercased(),
                    active: model.tool == tool, size: 16) {
                    model.choose(tool)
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
