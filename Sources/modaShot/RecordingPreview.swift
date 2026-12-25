import AppKit
import AVFoundation
import ModaDesign
import SwiftUI
import UniformTypeIdentifiers

struct ClipTransfer {
    let clip: Clip
    let start: Double
    let end: Double
    let directory: URL
    private var name: String { CaptureName.sanitized(clip.name, fallback: "modaShot") + "." + clip.fileExtension }

    func file(progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name)
        do {
            try await MediaExport.export(clip, from: start, to: end, url: url, progress: progress)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // 拖动开始时锁定格式与裁剪点，接收方实际请求文件时才编码。
    func dragProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerFileRepresentation(forTypeIdentifier: clip.type.identifier, fileOptions: [], visibility: .all) { done in
            let progress = Progress(totalUnitCount: 100)
            let task = Task { @MainActor in
                let key = UUID()
                Studio.shared.transferring[key] = clip.files.first
                defer { Studio.shared.transferring[key] = nil }
                do {
                    let url = try await file { progress.completedUnitCount = Int64($0 * 100) }
                    progress.completedUnitCount = 100
                    Studio.shared.markConsumed(clip)
                    done(url, false, nil)
                } catch { done(nil, false, error) }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
        }
        return provider
    }
}

struct ClipActions: View {
    @ObservedObject var model: ClipModel
    var body: some View {
        HStack(spacing: 4) {
            ModaSegmentedPicker(tr("导出格式"), selection: $model.format, options: [Mode.gif, .video]) { $0 == .gif ? "GIF" : "MP4" }
                .onChange(of: model.format) { model.note = "" }
            ToolButton(symbol: "doc.on.doc", title: tr("复制为文件"), size: 15) { model.export(copy: true) }
                .onDrag { model.transfer.dragProvider() }
                .help(tr("复制为文件，或直接拖出"))
        }.disabled(model.duration == 0 || model.progress != nil)
    }
}

@MainActor
final class RecordingPreview {
    let entry: Recent
    let model: ClipModel
    private weak var studio: Studio?
    var autoCloseDelay: Duration?
    var onClose: (() -> Void)?
    private(set) var panel: NSPanel?
    init(entry: Recent, clip: Clip, studio: Studio? = nil) {
        self.entry = entry
        self.studio = studio ?? .shared
        model = ClipModel(clip)
    }
    func dismissManually() {
        studio?.markConsumed(model.clip)
        close()
    }
    func autoDismiss() {
        close()
    }
    func show(_ screen: NSScreen, settings: ScreenshotSettings) {
        let size = CGSize(width: 290, height: 208)
        let frame = screen.visibleFrame
        let origin = CGPoint(x: settings.onLeft ? frame.minX + 20 : frame.maxX - 20 - size.width, y: frame.minY + 20)
        let view = RecordingCard(
            model: model,
            duration: settings.duration,
            autoCloseDelay: autoCloseDelay,
            manualClose: { [weak self] in self?.dismissManually() },
            autoClose: { [weak self] in self?.autoDismiss() },
            edit: { [weak self] in
                guard let self else { return }
                self.studio?.reopen(self.entry, clipFormat: self.model.format)
            }
        )
        panel = floatingPanel(view, size: size, origin: origin)
        model.prepare(preview: true)
    }
    func close() {
        model.close()
        panel?.contentView = nil
        panel?.close()
        panel = nil
        onClose?()
        onClose = nil
    }
}

private struct RecordingCard: View {
    @ObservedObject var model: ClipModel
    let duration: Int
    let autoCloseDelay: Duration?
    let manualClose: () -> Void
    let autoClose: () -> Void
    let edit: () -> Void
    @ViewState private var hover = false
    private var dismissible: Bool { duration > 0 && !hover && !model.playing && model.progress == nil && model.duration > 0 }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Color(nsColor: Theme.workspace)
                if model.playing || model.position > 0 {
                    PlayerSurface(player: model.player).allowsHitTesting(false)
                } else if let thumbnail = model.thumbnails.first {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                } else if model.duration == 0 && model.note.isEmpty { ProgressView().controlSize(.small) }
                if model.duration > 0 {
                    Color.clear.contentShape(Rectangle()).onTapGesture { model.play() }
                        .onDrag { model.transfer.dragProvider() }
                        .help(tr("点按播放或暂停，拖出文件"))
                        .accessibilityLabel(tr("点按播放或暂停，拖出文件")).accessibilityAddTraits(.isButton)
                    if !model.playing || hover {
                        Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.title3)
                            .frame(width: 38, height: 38).floatingSurface(Circle()).allowsHitTesting(false)
                    }
                }
            }.frame(height: 148).clipShape(RoundedRectangle(cornerRadius: 13))
                .overlay(alignment: .topLeading) {
                    Button(action: manualClose) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                            .frame(width: 25, height: 25).contentShape(Circle())
                    }.buttonStyle(.plain).floatingSurface(Circle()).padding(7).disabled(model.progress != nil)
                        .accessibilityLabel(tr("关闭预览"))
                }
                .overlay(alignment: .bottomTrailing) {
                    if model.note.isEmpty {
                        Text(durationText(model.duration)).font(.caption.monospacedDigit())
                            .padding(.horizontal, 7).padding(.vertical, 3).floatingSurface(Capsule()).padding(7)
                    } else {
                        Text(model.note).font(.caption).lineLimit(3).padding(7)
                            .floatingSurface(RoundedRectangle(cornerRadius: 9)).padding(6)
                    }
                }
            HStack(spacing: 5) {
                if let progress = model.progress {
                    ProgressView(value: progress)
                    Button(tr("取消导出"), action: model.cancelExport)
                } else {
                    ClipActions(model: model)
                    Spacer(minLength: 0)
                    ToolButton(symbol: "timeline.selection", title: tr("裁剪录制"), size: 16, perform: edit)
                    ToolButton(symbol: "square.and.arrow.down", title: tr("保存…"), size: 16) { model.export() }
                        .disabled(model.duration == 0)
                }
            }.frame(height: 36).padding(.horizontal, 5)
        }.padding(9).frame(width: 290, height: 208)
            .floatingSurface(RoundedRectangle(cornerRadius: 20))
            .onHover { hover = $0 }.environment(\.appearsActive, true).tint(Theme.accent)
            .task(id: dismissible) {
                guard dismissible else { return }
                do { try await Task.sleep(for: autoCloseDelay ?? .seconds(duration)) } catch { return }
                if !Task.isCancelled && dismissible { autoClose() }
            }
    }
}
