import AppKit
import ModaAppCore
import ModaDesign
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
    @Bindable private var appLocale = ModaLocale.shared
    @ObservedObject var settings: ScreenshotSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ModaSettingsSection(tr("预览浮窗"), subtitle: tr("设置浮窗的位置、大小和关闭行为。")) {
                ModaSettingRow(tr("显示位置"), "rectangle.bottomthird.inset.filled") {
                    HStack(spacing: 10) {
                        positionPreview
                        Picker(tr("显示位置"), selection: $settings.onLeft) {
                            Text(tr("左下角")).tag(true)
                            Text(tr("右下角")).tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 164)
                    }
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("浮窗大小"), "rectangle.resize") {
                    Picker(tr("浮窗大小"), selection: $settings.output.previewSize) {
                        Text(tr("小")).tag(0)
                        Text(tr("中")).tag(1)
                        Text(tr("大")).tag(2)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("连续截图时堆叠浮窗"), "square.stack") {
                    Toggle(tr("连续截图时堆叠浮窗"), isOn: $settings.output.stack).labelsHidden()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("自动关闭"), "timer") {
                    Picker(tr("自动关闭"), selection: $settings.duration) {
                        ForEach(ScreenshotSettings.durations, id: \.self) { seconds in
                            Text(seconds == 0 ? tr("从不") : tr("%ld 秒后", seconds)).tag(seconds)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("始终显示操作按钮"), "ellipsis.circle") {
                    Toggle(tr("始终显示操作按钮"), isOn: $settings.alwaysShowTools).labelsHidden()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("手动复制或保存后关闭浮窗"), "xmark.circle") {
                    Toggle(tr("手动复制或保存后关闭浮窗"), isOn: $settings.dismissAfterAction).labelsHidden()
                }
            }
            ModaSettingsSection(tr("文件"), subtitle: tr("设置格式、保存位置和文件名。")) {
                ModaSettingRow(tr("默认图片格式"), "photo") {
                    Picker(tr("默认图片格式"), selection: $settings.format) {
                        ForEach(ScreenshotFormat.allCases, id: \.self) { format in Text(format.rawValue).tag(format) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("默认保存位置"), "folder") {
                    Button { chooseFolder() } label: {
                        Label(settings.folder.lastPathComponent, systemImage: "folder")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(ActionStyle())
                    .help(settings.folder.path)
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("命名模板"), "textformat") {
                    HStack(spacing: 6) {
                        TextField(CaptureName.template(CaptureName.standard, in: appLocale.language), text: Binding(
                            get: { CaptureName.template(settings.nameTemplate, in: appLocale.language) },
                            set: { settings.nameTemplate = CaptureName.template($0, in: .chinese) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 230)
                        Menu {
                            ForEach(CaptureName.tokens, id: \.self) { token in
                                Button(CaptureName.template(token, in: appLocale.language)) {
                                    settings.nameTemplate += token
                                }
                            }
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help(tr("追加命名变量"))
                        Button { settings.nameTemplate = CaptureName.standard } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.plain)
                        .disabled(settings.nameTemplate == CaptureName.standard)
                        .help(tr("恢复默认命名模板"))
                    }
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("文件名预览"), "doc.text") {
                    Text(settings.fileName(tr("截屏")) + "." + (settings.format.type.preferredFilenameExtension ?? "png"))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(ModaTheme.quiet)
                }
            }
            ModaSettingsSection(tr("输出分辨率")) {
                resolutionRow(tr("复制"), $settings.output.copyAtOne)
                ModaSettingsDivider()
                resolutionRow(tr("保存与拖出"), $settings.output.saveAtOne)
            }
            ModaSettingsSection(tr("历史与存储"), subtitle: tr("管理已编辑草稿、截图历史与录制缓存。")) {
                storageGroupHeader(tr("编辑草稿"), detail: tr("在本机保留已编辑截图的原图和标注。"))
                ModaSettingRow(tr("跨次保留"), "doc.badge.clock") {
                    Picker(tr("跨次保留"), selection: $settings.drafts.days) {
                        Text(tr("关闭")).tag(0)
                        ForEach([1, 7, 30], id: \.self) { days in
                            Text(days == 1 ? tr("1 天") : tr("%ld 天", days)).tag(days)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if settings.drafts.days > 0 {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("空间上限"), "internaldrive") {
                        Picker(tr("空间上限"), selection: $settings.drafts.megabytes) {
                            ForEach([128, 256, 512, 1024], id: \.self) { Text("\($0) MB").tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                ModaSettingsDivider()
                storageGroupHeader(tr("截图原图历史"), detail: tr("控制最近捕捉中原图的保留时间和数量。"))
                ModaSettingRow(tr("保留时间"), "clock") {
                    Picker(tr("保留时间"), selection: $settings.output.days) {
                        Text(tr("仅本次运行")).tag(0)
                        ForEach([1, 7, 14, 30, 90], id: \.self) { days in
                            Text(days == 1 ? tr("1 天") : tr("%ld 天", days)).tag(days)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                ModaSettingsDivider()
                ModaSettingRow(tr("最多保留"), "square.stack") {
                    Picker(tr("最多保留"), selection: $settings.output.count) {
                        ForEach([10, 25, 50, 100, 200], id: \.self) { Text(tr("%ld 张", $0)).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if settings.output.days > 0 {
                    ModaSettingsDivider()
                    ModaSettingRow(tr("空间上限"), "internaldrive") {
                        Picker(tr("空间上限"), selection: $settings.output.megabytes) {
                            ForEach([128, 256, 512, 1024, 2048], id: \.self) { Text("\($0) MB").tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                ModaSettingsDivider()
                storageGroupHeader(tr("录制缓存"), detail: tr("后台安全保留未导出片段，按需清理已导出文件。"))
                RecordingStorageSettings(embedded: true)
            }
        }
    }

    private func storageGroupHeader(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ModaTheme.ink)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(ModaTheme.quiet)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = settings.folder
        panel.prompt = tr("选择")
        if panel.runModal() == .OK, let url = panel.url { settings.folder = url }
    }

    private var positionPreview: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(
                LinearGradient(
                    colors: [Color(nsColor: NSColor(hex: 0xc9e8ff)), Color(nsColor: NSColor(hex: 0x9caef2))],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 78, height: 48)
            .overlay(alignment: .bottom) {
                Image(systemName: "photo.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 23, height: 16)
                    .background(.white, in: RoundedRectangle(cornerRadius: 3))
                    .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                    .offset(x: settings.onLeft ? -22 : 22, y: -5)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: settings.onLeft)
            }
            .accessibilityHidden(true)
    }

    private func resolutionRow(_ title: String, _ binding: Binding<Bool>) -> some View {
        ModaSettingRow(title, "arrow.up.left.and.arrow.down.right") {
            Picker(title, selection: binding) {
                Text(tr("原始像素")).tag(false)
                Text("1×").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 190)
        }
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
