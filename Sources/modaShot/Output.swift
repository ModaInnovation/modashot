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
}

// 会话和历史分别引用原图，历史过期后仍可编辑当前窗口。
final class ShotStore {
    let directory: URL
    private let files = FileManager.default
    private(set) var shots: [SavedShot] = []
    init(directory: URL) { self.directory = directory }
    func path(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".png") }
    var index: URL { directory.appendingPathComponent("index.json") }

    func load() throws {
        guard files.fileExists(atPath: index.path) else { return }
        let data = try Data(contentsOf: index)
        shots = try JSONDecoder().decode([SavedShot].self, from: data).filter {
            files.fileExists(atPath: path($0.id).path)
        }
    }
    func retain(_ item: SavedShot, source: URL, limits: OutputPreferences) throws {
        guard limits.days > 0, item.bytes <= limits.megabytes * 1_048_576 else { return }
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = path(item.id)
        try files.linkItem(at: source, to: target)
        do { try prune(limits, adding: item) } catch {
            try? files.removeItem(at: target)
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
            if limits.days > 0 && item.date >= cutoff && keep.count < limits.count && item.bytes <= remaining {
                keep.append(item)
                remaining -= item.bytes
            } else {
                removed.append(item)
            }
        }
        guard adding != nil || !removed.isEmpty else { return }
        try JSONEncoder().encode(keep).write(to: index, options: .atomic)
        shots = keep
        for item in removed { try? files.removeItem(at: path(item.id)) }
    }
}
