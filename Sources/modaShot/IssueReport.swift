import SwiftUI

struct IssueReport {
    var title = ""
    var steps = ""
    var expected = ""
    var actual = ""

    func markdown(attachment: Bool) -> String {
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = ["# " + (heading.isEmpty ? tr("问题报告") : heading)]
        for (label, value) in [(tr("复现步骤"), steps), (tr("预期结果"), expected), (tr("实际结果"), actual)] {
            let body = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { parts.append("## \(label)\n\n\(body)") }
        }
        if attachment { parts.append("![\(tr("截图"))](screenshot.png)") }
        return parts.joined(separator: "\n\n") + "\n"
    }

    func export(_ artwork: Artwork, in directory: URL) async throws -> URL {
        let name = CaptureName.sanitized(title, fallback: tr("问题报告"))
        let text = markdown(attachment: true)
        return try ExportFolder.write(in: directory, name: name) { folder in
            try Artwork.write(try artwork.render(), to: folder.appendingPathComponent("screenshot.png"))
            try Data(text.utf8).write(to: folder.appendingPathComponent("report.md"))
        }
    }
}

struct ReportSheet: View {
    @ObservedObject var model: EditorModel
    @ViewState private var report = IssueReport()
    @ViewState private var message = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("问题报告")).font(.title2.weight(.semibold))
            TextField(tr("问题标题"), text: $report.title).focused($focused)
            TextField(tr("复现步骤"), text: $report.steps, axis: .vertical).lineLimit(3...6)
            TextField(tr("预期结果"), text: $report.expected, axis: .vertical).lineLimit(2...4)
            TextField(tr("实际结果"), text: $report.actual, axis: .vertical).lineLimit(2...4)
            if !message.isEmpty { Text(message).foregroundStyle(.secondary).lineLimit(3) }
            HStack {
                Button(tr("取消")) { model.reporting = false }.keyboardShortcut(.cancelAction)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button(tr("复制 Markdown")) {
                    do {
                        try ClipboardRequest().write([report.markdown(attachment: false) as NSString])
                        message = tr("已复制报告正文")
                    } catch { message = error.localizedDescription }
                }
                Button(tr("导出报告和截图…"), action: save).buttonStyle(.borderedProminent)
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 490)
            .disabled(model.busy).interactiveDismissDisabled(model.busy).onAppear { focused = true }
    }

    private func save() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let art = model.artwork
        model.busy = true
        Task {
            defer { model.busy = false }
            do {
                let result = try await report.export(art, in: folder)
                model.reporting = false
                model.notify(tr("已保存 %@", result.lastPathComponent))
            } catch { message = error.localizedDescription }
        }
    }
}
