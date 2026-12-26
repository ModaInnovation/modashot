import AppKit
import ModaDesign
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
    @ViewState private var searchGeneration = 0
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
                ModaMenuPicker(tr("来源"), selection: $source, options: [""] + apps) { $0.isEmpty ? tr("所有应用") : $0 }
                ModaMenuPicker(tr("日期"), selection: $days, options: [0, 1, 7, 30]) { days in
                    switch days {
                    case 0: tr("全部日期")
                    case 1: tr("最近 24 小时")
                    default: tr("近 %ld 天", days)
                    }
                }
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
                            }.padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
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
            .background(Color(nsColor: Theme.workspace)).tint(Theme.accent)
            .task(id: key) {
                searchGeneration += 1
                await updateIndex(key, generation: searchGeneration)
            }
    }

    private func updateIndex(_ key: IndexKey, generation: Int) async {
        let items = entries
        let ids = Set(items.map(\.id))
        if !index.keys.allSatisfy(ids.contains) { index = index.filter { ids.contains($0.key) } }
        if !apps.contains(source) { source = "" }
        progress = true
        failures = 0
        defer { if !Task.isCancelled, generation == searchGeneration { progress = false } }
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
        guard !Task.isCancelled, generation == searchGeneration else { return }
        matches = filtered
        let needle = HistoryItem.normalized(key.query)
        let cutoff = Date().addingTimeInterval(-86400 * Double(key.days))
        var pending: [(UUID, PhotoEntry)] = []
        for entry in items {
            if Task.isCancelled || generation != searchGeneration { return }
            guard let photo = entry.historyPhoto, key.app.isEmpty || key.app == photo.sourceApp,
                key.days == 0 || photo.date >= cutoff else { continue }
            do {
                if index[entry.id] == nil {
                    let preview = try await photo.thumbnail(maxEdge: 400, storage: studio.store, limits: studio.settings.output)
                    try Task.checkCancellation()
                    guard generation == searchGeneration else { return }
                    let item = HistoryItem(id: entry.id, name: entry.name, date: photo.date,
                        application: photo.sourceApp ?? "", preview: preview)
                    index[entry.id] = item
                    if item.matches(key.query, app: key.app, days: key.days) { matches.insert(entry.id) }
                }
                guard HistorySearch.shouldScan(
                    indexedText: index[entry.id]?.indexedText, matched: matches.contains(entry.id),
                    needleEmpty: needle.isEmpty)
                else { continue }
                pending.append((entry.id, photo))
            } catch is CancellationError {
                return
            } catch { if !Task.isCancelled { failures += 1 } }
        }
        guard !pending.isEmpty else { return }
        await HistorySearch.recognize(pending, generation: generation, isCurrent: { generation == searchGeneration }) {
            id, text in
            guard generation == searchGeneration else { return }
            index[id]?.indexedText = text
            if text.range(of: needle) != nil { matches.insert(id) }
        } onFailure: {
            if generation == searchGeneration { failures += 1 }
        }
    }
}

// 首次全文搜索以 2–3 路并发识别。取消或 generation 过期后丢弃结果，已有 indexedText 的条目不会再次进入队列。
@MainActor
enum HistorySearch {
    nonisolated static let ocrConcurrency = 3
    nonisolated(unsafe) static var debugInFlight = 0
    nonisolated(unsafe) static var debugPeakInFlight = 0
    nonisolated private static let flightLock = NSLock()

    static func shouldScan(indexedText: Data?, matched: Bool, needleEmpty: Bool) -> Bool {
        !needleEmpty && indexedText == nil && !matched
    }

    static func resetDebugCounters() {
        flightLock.lock()
        debugInFlight = 0
        debugPeakInFlight = 0
        flightLock.unlock()
    }

    static func recognize(
        _ jobs: [(UUID, PhotoEntry)],
        generation: Int,
        limit: Int = ocrConcurrency,
        isCurrent: @escaping @MainActor () -> Bool,
        onText: @escaping @MainActor (UUID, Data) -> Void,
        onFailure: @escaping @MainActor () -> Void
    ) async {
        _ = generation
        let concurrency = max(1, min(limit, 3))
        await withTaskGroup(of: (UUID, Result<Data, Error>).self) { group in
            var next = 0
            var inFlight = 0
            func enqueue() {
                while next < jobs.count, inFlight < concurrency {
                    let job = jobs[next]
                    next += 1
                    inFlight += 1
                    beginFlight()
                    group.addTask {
                        defer { endFlight() }
                        do {
                            try Task.checkCancellation()
                            let image = try await job.1.recognitionImage()
                            let text = try await HistoryScan.read(image)
                            return (job.0, .success(text))
                        } catch {
                            return (job.0, .failure(error))
                        }
                    }
                }
            }
            enqueue()
            for await (id, result) in group {
                inFlight -= 1
                if Task.isCancelled || !isCurrent() {
                    group.cancelAll()
                    return
                }
                switch result {
                case .success(let text):
                    onText(id, text)
                case .failure(let error):
                    if error is CancellationError {
                        group.cancelAll()
                        return
                    }
                    onFailure()
                }
                enqueue()
            }
        }
    }

    nonisolated private static func beginFlight() {
        flightLock.lock()
        debugInFlight += 1
        debugPeakInFlight = max(debugPeakInFlight, debugInFlight)
        flightLock.unlock()
    }

    nonisolated private static func endFlight() {
        flightLock.lock()
        debugInFlight = max(0, debugInFlight - 1)
        flightLock.unlock()
    }
}

// 切换关键词时取消上一轮识别。Vision 请求本身也可中断，避免旧查询继续占满识别。
enum HistoryScan {
    static func read(_ image: CGImage) async throws -> Data {
        try Task.checkCancellation()
        let text = try await TextScan.content(image, qr: false, recognition: .fast)
        return HistoryItem.normalized(text)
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
            window.center()
            libraryWindow = window
        }
        if let libraryWindow { presentWindow(libraryWindow) }
    }
}
