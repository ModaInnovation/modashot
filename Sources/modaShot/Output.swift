import AppKit
import SwiftUI

struct OutputPreferences: Codable, Equatable {
    var copyAtOne = false
    var saveAtOne = false
    var previewSize = 1
    var stack = true
    var days = 0
    var count = 50
    var megabytes = 512
}

struct OutputSettings: View {
    @ObservedObject var settings: ScreenshotSettings
    var body: some View {
        Form {
            Section(tr("截图分辨率")) {
                resolution(tr("复制"), $settings.output.copyAtOne)
                resolution(tr("保存与拖出"), $settings.output.saveAtOne)
            }
            Section(tr("编辑草稿")) {
                Picker(tr("跨次保留"), selection: $settings.drafts.days) {
                    Text(tr("关闭")).tag(0)
                    ForEach([1, 7, 30], id: \.self) { days in
                        Text(days == 1 ? tr("1 天") : tr("%ld 天", days)).tag(days)
                    }
                }
                if settings.drafts.days > 0 {
                    Picker(tr("空间上限"), selection: $settings.drafts.megabytes) {
                        ForEach([128, 256, 512, 1024], id: \.self) { Text("\($0) MB").tag($0) }
                    }
                }
                Text(tr("开启后在本机保留已编辑截图的原图和标注。隐私截图除外。关闭会清除草稿。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(tr("截图原图历史")) {
                Picker(tr("保留时间"), selection: $settings.output.days) {
                    Text(tr("仅本次运行")).tag(0)
                    ForEach([1, 7, 14, 30, 90], id: \.self) { days in
                        Text(days == 1 ? tr("1 天") : tr("%ld 天", days)).tag(days)
                    }
                }
                Picker(tr("最多保留"), selection: $settings.output.count) {
                    ForEach([10, 25, 50, 100, 200], id: \.self) { Text(tr("%ld 张", $0)).tag($0) }
                }
                if settings.output.days > 0 {
                    Picker(tr("空间上限"), selection: $settings.output.megabytes) {
                        ForEach([128, 256, 512, 1024, 2048], id: \.self) { Text("\($0) MB").tag($0) }
                    }
                }
            }
        }.formStyle(.grouped)
    }
    private func resolution(_ title: String, _ binding: Binding<Bool>) -> some View {
        Picker(title, selection: binding) {
            Text(tr("原始像素")).tag(false)
            Text("1×").tag(true)
        }.pickerStyle(.segmented)
    }
}

struct SavedShot: Codable {
    let id: UUID
    let name: String
    let date: Date
    let size: CGSize
    let scale: CGFloat
    let bytes: Int
    var sourceApp: String? = nil
    var previewBytes: Int? = nil
    var storageBytes: Int {
        let extra = max(0, previewBytes ?? 0)
        guard bytes >= 0, bytes <= Int.max - extra else { return Int.max }
        return bytes + extra
    }
}

// 会话和历史分别引用原图，历史过期后仍可编辑当前窗口。
final class ShotStore {
    let directory: URL
    private let files = FileManager.default
    private(set) var shots: [SavedShot] = []
    init(directory: URL) { self.directory = directory }
    func path(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".png") }
    static func previewPath(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString + ".preview.png")
    }
    func previewPath(_ id: UUID) -> URL { Self.previewPath(id, in: directory) }
    var index: URL { directory.appendingPathComponent("index.json") }

    func load() throws {
        guard files.fileExists(atPath: index.path) else { return }
        let data = try Data(contentsOf: index)
        let saved = try JSONDecoder().decode([SavedShot].self, from: data)
        shots = saved.filter { files.fileExists(atPath: path($0.id).path) }
        let ids = Set(shots.filter { $0.previewBytes != nil }.map(\.id))
        for file in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasSuffix(".preview.png") {
            let name = file.deletingPathExtension().deletingPathExtension().lastPathComponent
            if let id = UUID(uuidString: name), !ids.contains(id), !file.hasDirectoryPath {
                try? files.removeItem(at: file)
            }
        }
    }
    // 旧版历史首次被浏览时补齐预览。空间不足时优先保留已有原图。
    func addPreview(_ image: CGImage, id: UUID, limits: OutputPreferences) throws {
        guard limits.days > 0, let position = shots.firstIndex(where: { $0.id == id }),
            shots[position].previewBytes == nil else { return }
        let url = previewPath(id)
        let remaining = limits.megabytes * 1_048_576 - shots.reduce(0) { $0 + $1.storageBytes }
        do {
            try Artwork.write(image, to: url)
            let bytes = try ExportSize.bytes(url)
            guard bytes <= remaining else {
                try? files.removeItem(at: url)
                return
            }
            shots[position].previewBytes = bytes
            try JSONEncoder().encode(shots).write(to: index, options: .atomic)
        } catch {
            shots[position].previewBytes = nil
            try? files.removeItem(at: url)
            throw error
        }
    }
    func retain(_ item: SavedShot, source: URL, limits: OutputPreferences, preview: CGImage? = nil,
        rendered: Data? = nil) throws {
        let bytes = rendered?.count ?? item.bytes
        guard limits.days > 0, bytes <= limits.megabytes * 1_048_576 else { return }
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = path(item.id)
        if let rendered {
            try rendered.write(to: target, options: .atomic)
        } else {
            try files.linkItem(at: source, to: target)
        }
        var saved = SavedShot(id: item.id, name: item.name, date: item.date, size: item.size,
            scale: item.scale, bytes: bytes, sourceApp: item.sourceApp)
        let thumbnail = previewPath(item.id)
        if let preview {
            do {
                try Artwork.write(preview, to: thumbnail)
                let count = try ExportSize.bytes(thumbnail)
                if count <= limits.megabytes * 1_048_576 - bytes {
                    saved.previewBytes = count
                } else { try? files.removeItem(at: thumbnail) }
            } catch { try? files.removeItem(at: thumbnail) }
        }
        do { try prune(limits, adding: saved) } catch {
            try? files.removeItem(at: target)
            try? files.removeItem(at: thumbnail)
            throw error
        }
    }
    func prune(_ limits: OutputPreferences, adding: SavedShot? = nil, now: Date = Date()) throws {
        var all = shots
        if let adding { all.append(adding) }
        guard !all.isEmpty else { return }
        all.sort { $0.date > $1.date }
        let cutoff = now.addingTimeInterval(-Double(limits.days) * 86400)
        var keep: [SavedShot] = []
        var remaining = limits.megabytes * 1_048_576
        var removed: [SavedShot] = []
        for item in all {
            if limits.days > 0 && item.date >= cutoff && keep.count < limits.count && item.storageBytes <= remaining {
                keep.append(item)
                remaining -= item.storageBytes
            } else {
                removed.append(item)
            }
        }
        guard adding != nil || !removed.isEmpty else { return }
        try JSONEncoder().encode(keep).write(to: index, options: .atomic)
        shots = keep
        for item in removed {
            try? files.removeItem(at: path(item.id))
            if item.previewBytes != nil { try? files.removeItem(at: previewPath(item.id)) }
        }
    }
}

// 顺序处理索引、原图硬链接与预览文件，避免在主线程读取历史目录。
actor HistoryStorage {
    private let store: ShotStore
    private var loaded = false
    init(directory: URL) { store = ShotStore(directory: directory) }

    private func load() throws {
        guard !loaded else { return }
        try store.load()
        loaded = true
    }
    func restore(limits: OutputPreferences, session: URL) throws -> [SavedShot] {
        try load()
        try store.prune(limits)
        for item in store.shots {
            let target = session.appendingPathComponent(item.id.uuidString + ".png")
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.linkItem(at: store.path(item.id), to: target)
            }
        }
        return store.shots
    }
    func addPreview(_ image: CGImage, id: UUID, limits: OutputPreferences) {
        guard loaded else { return }
        try? store.addPreview(image, id: id, limits: limits)
    }
    func update(_ limits: OutputPreferences, adding item: SavedShot? = nil, source: URL? = nil,
        preview: CGImage? = nil, rendered: Data? = nil) throws -> Set<UUID> {
        try load()
        if let item, let source {
            try store.retain(item, source: source, limits: limits, preview: preview, rendered: rendered)
        } else { try store.prune(limits) }
        return Set(store.shots.map(\.id))
    }
}
