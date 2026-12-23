import AppKit
import AVFoundation
import ModaDesign
import SwiftUI
import UniformTypeIdentifiers

struct CaptureTone: Identifiable {
    let id: String
    let title: String
    let url: URL

    static let directory = URL.applicationSupportDirectory.appendingPathComponent("modaShot/Sounds")
    static var builtIn: [CaptureTone] {
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let folder = resources.appendingPathComponent("Sounds")
        return [("Shutter", "快门"), ("Tap", "轻触"), ("Chime", "双音")].map { name, title in
            CaptureTone(id: name, title: tr(title), url: folder.appendingPathComponent(name + ".wav"))
        }
    }
    static let system: [CaptureTone] = {
        let folder = URL(fileURLWithPath: "/System/Library/Sounds")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "aiff" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { url in
                let name = url.deletingPathExtension().lastPathComponent
                return CaptureTone(id: name, title: name, url: url)
            }
    }()

    static func custom(in directory: URL) -> [CaptureTone] {
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
        return (files ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { CaptureTone(id: "file:" + $0.lastPathComponent, title: $0.lastPathComponent, url: $0) }
    }

    static func importFile(_ source: URL, into directory: URL) throws -> String {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent("." + UUID().uuidString).appendingPathExtension(source.pathExtension)
        defer { try? manager.removeItem(at: temp) }
        let original = source.resolvingSymlinksInPath()
        guard try original.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ShotError(tr("请选择音频文件。"))
        }
        try manager.copyItem(at: original, to: temp)
        guard let player = try? AVAudioPlayer(contentsOf: temp), player.duration > 0 else {
            throw ShotError(tr("无法播放这个文件，请选择有效的音频。"))
        }
        let stem = String(source.deletingPathExtension().lastPathComponent.drop(while: { $0 == "." }))
        let base = stem.isEmpty ? tr("提示音") : stem
        var index = 1
        while true {
            let title = index == 1 ? base : "\(base) (\(index))"
            let url = directory.appendingPathComponent(title).appendingPathExtension(source.pathExtension)
            do {
                try manager.moveItem(at: temp, to: url)
                return "file:" + url.lastPathComponent
            } catch CocoaError.fileWriteFileExists { index += 1 }
        }
    }
}

struct CaptureToneControls: View {
    @ObservedObject var settings: ScreenshotSettings
    @ViewState private var importing = false
    @ViewState private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Menu {
                    Picker(tr("提示音"), selection: $settings.soundName) {
                        ForEach(CaptureTone.builtIn) { Text($0.title).tag($0.id) }
                        if !settings.customSounds.isEmpty {
                            Section(tr("自定义")) {
                                ForEach(settings.customSounds) { Text($0.title).tag($0.id) }
                            }
                        }
                    }.pickerStyle(.inline)
                    Menu(tr("系统音效")) {
                        Picker(tr("系统音效"), selection: $settings.soundName) {
                            ForEach(CaptureTone.system) { Text($0.title).tag($0.id) }
                        }.pickerStyle(.inline)
                    }
                    Divider()
                    Button(tr("导入自定义音效…"), systemImage: "plus", action: chooseFile)
                    if settings.customSounds.contains(where: { $0.id == settings.soundName }) {
                        Button(tr("移除当前音效"), systemImage: "trash", role: .destructive) {
                            do { try settings.removeSound() } catch { message = error.localizedDescription }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(importing ? tr("正在导入…") : settings.selectedSound?.title ?? "Pop")
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(ModaTheme.accentText)
                    }
                }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(ActionStyle(size: .small))
                    .frame(width: 122, alignment: .leading).disabled(importing).help(settings.selectedSound?.title ?? tr("提示音"))
                Button(tr("导入自定义音效"), systemImage: "plus.circle", action: chooseFile)
                    .labelStyle(.iconOnly).buttonStyle(.plain).help(tr("导入自定义音效…")).disabled(importing)
                Image(systemName: "speaker.wave.2").foregroundStyle(.secondary).accessibilityHidden(true)
                Slider(value: $settings.soundVolume, in: 0...1, step: 0.05) {
                    Text(tr("提示音音量"))
                }.labelsHidden()
                Text(settings.soundVolume.formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                Button(tr("试听"), action: settings.playCaptureSound).buttonStyle(ActionStyle(size: .small))
                    .disabled(settings.soundVolume == 0 || importing)
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }.onChange(of: settings.soundName) { message = nil }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.prompt = tr("导入")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        message = nil
        importing = true
        Task {
            defer { importing = false }
            do { try await settings.importSound(url) } catch { message = error.localizedDescription }
        }
    }
}
