import AppKit
import SwiftUI

// 索引与缩略图只存在于搜索窗口。逐张低优先级处理，关闭窗口后停止。
struct HistoryItem: Identifiable {
    let id: UUID
    let name: String
    let date: Date
    let application: String
    let preview: CGImage
    var text: String?

    func matches(_ query: String, app: String, days: Int, now: Date = Date()) -> Bool {
        guard app.isEmpty || app == application else { return false }
        if days > 0 && date < now.addingTimeInterval(-86400 * Double(days)) { return false }
        guard !query.isEmpty else { return true }
        return [name, application, date.formatted(date: .numeric, time: .omitted), text ?? ""].contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }
}

struct CaptureHistory: View {
    @ObservedObject var studio: Studio
    @ViewState private var index: [UUID: HistoryItem] = [:]
    @ViewState private var query = ""
    @ViewState private var source = ""
    @ViewState private var days = 0
    @ViewState private var progress = false
    @ViewState private var failures = 0
    @FocusState private var focused: Bool

    private struct IndexKey: Equatable {
        let ids: [UUID]
        let needsText: Bool
    }
    private var entries: [Recent] { studio.history.filter { $0.historyPhoto != nil } }
    private var apps: [String] { Set(entries.compactMap { $0.historyPhoto?.sourceApp }).sorted() }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var results: [HistoryItem] {
        entries.compactMap { index[$0.id] }.filter { $0.matches(search, app: source, days: days) }
    }
    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                TextField(tr("搜索截图文字、应用或文件名"), text: $query).textFieldStyle(.roundedBorder)
                    .focused($focused).onAppear { focused = true }
                Picker(tr("来源"), selection: $source) {
                    Text(tr("所有应用")).tag("")
                    ForEach(apps, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().frame(width: 155)
                Picker(tr("日期"), selection: $days) {
                    Text(tr("全部日期")).tag(0)
                    Text(tr("最近 24 小时")).tag(1)
                    ForEach([7, 30], id: \.self) { Text(tr("近 %ld 天", $0)).tag($0) }
                }.labelsHidden().frame(width: 120)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12)], spacing: 12) {
                    ForEach(results) { item in
                        Button {
                            guard let entry = studio.history.first(where: { $0.id == item.id }) else { return }
                            studio.libraryWindow?.close()
                            studio.reopen(entry)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Image(decorative: item.preview, scale: 1).resizable().scaledToFit()
                                    .frame(maxWidth: .infinity).frame(height: 120)
                                Text(item.name).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                                HStack {
                                    Text(item.application).lineLimit(1)
                                    Spacer()
                                    Text(item.date, format: .dateTime.month().day().hour().minute())
                                }.font(.caption).foregroundStyle(.secondary)
                            }.padding(12).background(.white, in: RoundedRectangle(cornerRadius: 14))
                        }.buttonStyle(.plain)
                    }
                }
            }.overlay {
                if !progress && results.isEmpty { Text(tr("没有匹配的截图")).foregroundStyle(.secondary) }
            }
            HStack {
                Text(tr("%ld 张截图", results.count))
                Spacer()
                if progress {
                    ProgressView().controlSize(.small)
                    Text(search.isEmpty ? tr("正在加载缩略图…") : tr("正在本机搜索文字…"))
                } else if failures > 0 { Text(tr("%ld 张图片无法读取或识别", failures)) }
            }.font(.callout).foregroundStyle(.secondary)
        }.padding(18).frame(minWidth: 580, minHeight: 380)
            .background(Color(nsColor: Theme.workspace)).tint(Theme.accent).preferredColorScheme(.light)
            .task(id: IndexKey(ids: entries.map(\.id), needsText: !search.isEmpty)) { await updateIndex() }
    }

    private func updateIndex() async {
        let items = entries
        let ids = Set(items.map(\.id))
        index = index.filter { ids.contains($0.key) }
        if !apps.contains(source) { source = "" }
        progress = true
        failures = 0
        defer { if !Task.isCancelled { progress = false } }
        for entry in items {
            if Task.isCancelled { return }
            guard let photo = entry.historyPhoto, index[entry.id] == nil else { continue }
            do {
                let art = try await photo.artwork()
                let preview = try await Task.detached(priority: .utility) {
                    let size = art.edits.output.size
                    return try art.render(scale: max(1, max(size.width, size.height) / 400))
                }.value
                guard !Task.isCancelled else { return }
                index[entry.id] = HistoryItem(id: entry.id, name: entry.name, date: photo.date,
                    application: photo.sourceApp ?? "", preview: preview)
            } catch { failures += 1 }
        }
        if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        for entry in items {
            if Task.isCancelled || search.isEmpty { return }
            guard let photo = entry.historyPhoto, let item = index[entry.id], item.text == nil else { continue }
            do {
                let art = try await photo.artwork()
                let text = try await Task.detached(priority: .utility) {
                    try TextScan.content(art.render(), qr: false)
                }.value
                guard !Task.isCancelled else { return }
                index[entry.id]?.text = text
            } catch { failures += 1 }
        }
    }
}

extension Studio {
    func showLibrary() {
        if libraryWindow == nil {
            finishOpenEdits()
            let host = NSHostingController(rootView: CaptureHistory(studio: self).appLocale())
            let window = NSWindow(contentViewController: host)
            window.setContentSize(CGSize(width: 810, height: 560))
            window.title = tr("搜索截图")
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.appearance = NSAppearance(named: .aqua)
            window.center()
            libraryWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        libraryWindow?.makeKeyAndOrderFront(nil)
    }
}
