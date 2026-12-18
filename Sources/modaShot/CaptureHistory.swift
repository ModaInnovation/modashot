import AppKit
import SwiftUI

// 文字索引随搜索窗口释放。按统一的大小写和 Unicode 规范形式检索。
struct HistoryItem: Identifiable {
    let id: UUID
    let name: String
    let date: Date
    let application: String
    let preview: CGImage
    private let labels: [Data]
    var indexedText: Data?

    static func normalized(_ value: String) -> Data {
        let folded = value.folding(options: .caseInsensitive, locale: .current)
        return Data(folded.precomposedStringWithCanonicalMapping.utf8)
    }

    init(id: UUID, name: String, date: Date, application: String, preview: CGImage, text: String? = nil) {
        self.id = id
        self.name = name
        self.date = date
        self.application = application
        self.preview = preview
        indexedText = text.map(Self.normalized)
        labels = [name, application, date.formatted(date: .numeric, time: .omitted)].map(Self.normalized)
    }

    func matches(_ query: String, app: String, days: Int, now: Date = Date()) -> Bool {
        guard app.isEmpty || app == application else { return false }
        if days > 0 && date < now.addingTimeInterval(-86400 * Double(days)) { return false }
        guard !query.isEmpty else { return true }
        let needle = Self.normalized(query)
        return labels.contains { $0.range(of: needle) != nil } || indexedText?.range(of: needle) != nil
    }
}

struct CaptureHistory: View {
    @ObservedObject var studio: Studio
    @ViewState private var index: [UUID: HistoryItem] = [:]
    @ViewState private var matches = Set<UUID>()
    @ViewState private var query = ""
    @ViewState private var source = ""
    @ViewState private var days = 0
    @ViewState private var progress = false
    @ViewState private var failures = 0
    @FocusState private var focused: Bool

    private struct IndexKey: Equatable {
        let ids: [UUID]
        let query: String
        let app: String
        let days: Int
    }
    private var entries: [Recent] { studio.history.filter { $0.historyPhoto != nil } }
    private var apps: [String] { Set(entries.compactMap { $0.historyPhoto?.sourceApp }).sorted() }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var results: [HistoryItem] {
        entries.compactMap { matches.contains($0.id) ? index[$0.id] : nil }
    }
    var body: some View {
        let visible = results
        let key = IndexKey(ids: entries.map(\.id), query: search, app: source, days: days)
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
                    ForEach(visible) { item in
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
                if !progress && visible.isEmpty { Text(tr("没有匹配的截图")).foregroundStyle(.secondary) }
            }
            HStack {
                Text(tr("%ld 张截图", visible.count))
                Spacer()
                if progress {
                    ProgressView().controlSize(.small)
                    Text(search.isEmpty ? tr("正在加载缩略图…") : tr("正在本机搜索文字…"))
                } else if failures > 0 { Text(tr("%ld 张图片无法读取或识别", failures)) }
            }.font(.callout).foregroundStyle(.secondary)
        }.padding(18).frame(minWidth: 580, minHeight: 380)
            .background(Color(nsColor: Theme.workspace)).tint(Theme.accent).preferredColorScheme(.light)
            .task(id: key) { await updateIndex(key) }
    }

    private func updateIndex(_ key: IndexKey) async {
        let items = entries
        let ids = Set(items.map(\.id))
        if !index.keys.allSatisfy(ids.contains) { index = index.filter { ids.contains($0.key) } }
        if !apps.contains(source) { source = "" }
        progress = true
        failures = 0
        defer { if !Task.isCancelled { progress = false } }
        // 一次查询只扫描一次已有文本。识别后仅计算新增条目的匹配结果。
        if !key.query.isEmpty {
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
        }
        let snapshot = index
        let filtered = await Task.detached(priority: .userInitiated) {
            Set(snapshot.values.compactMap { item in
                item.matches(key.query, app: key.app, days: key.days) ? item.id : nil
            })
        }.value
        guard !Task.isCancelled else { return }
        matches = filtered
        for entry in items {
            if Task.isCancelled { return }
            guard let photo = entry.historyPhoto, index[entry.id] == nil else { continue }
            do {
                let preview = try await photo.thumbnail(maxEdge: 400)
                guard !Task.isCancelled else { return }
                let item = HistoryItem(id: entry.id, name: entry.name, date: photo.date,
                    application: photo.sourceApp ?? "", preview: preview)
                index[entry.id] = item
                if item.matches(key.query, app: key.app, days: key.days) { matches.insert(entry.id) }
            } catch { if !Task.isCancelled { failures += 1 } }
        }
        guard !key.query.isEmpty else { return }
        let needle = HistoryItem.normalized(key.query)
        for entry in items {
            if Task.isCancelled { return }
            guard let photo = entry.historyPhoto, let item = index[entry.id], item.indexedText == nil,
                !matches.contains(entry.id), item.matches("", app: key.app, days: key.days) else { continue }
            do {
                let art = try await photo.artwork()
                guard !Task.isCancelled else { return }
                let text = try await HistoryScan.shared.read(art)
                guard !Task.isCancelled else { return }
                index[entry.id]?.indexedText = text
                if text.range(of: needle) != nil { matches.insert(entry.id) }
            } catch { if !Task.isCancelled { failures += 1 } }
        }
    }
}

// 切换关键词时，等待当前 Vision 请求返回，防止多个旧查询并行识别整张图。
private actor HistoryScan {
    static let shared = HistoryScan()
    func read(_ art: Artwork) throws -> Data {
        try Task.checkCancellation()
        return try autoreleasepool { try HistoryItem.normalized(TextScan.content(art.render(), qr: false)) }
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
