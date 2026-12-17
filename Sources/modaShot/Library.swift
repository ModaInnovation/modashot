import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PhotoEntry {
    let name: String
    let file: URL
    let isExample: Bool
    var edits: Edits
    private var loaded: CGImage?
    var scale: CGFloat = 1
    init(saved: SavedShot, url: URL) {
        name = saved.name
        file = url
        isExample = false
        scale = saved.scale
        edits = Edits(crop: CGRect(origin: .zero, size: saved.size))
    }
    init(name: String, source: CGImage, example: Bool = false, url: URL) {
        self.name = name
        isExample = example
        file = url
        loaded = source
        edits = Artwork(source, sample: example).edits
    }
    // 历史仅保留原图文件和矢量标注。写盘完成前仍可直接打开刚截的图片。
    func archive(completion: @escaping (Bool) -> Void = { _ in }) {
        guard let loaded else { return }
        if isExample {
            self.loaded = nil
            completion(false)
            return
        }
        let file = self.file
        Task { [weak self] in
            let task = Task.detached(priority: .utility) { try Artwork.write(loaded, to: file) }
            do {
                try await task.value
                self?.loaded = nil
                completion(true)
            } catch {
                completion(false)
                if self != nil { Studio.shared.error(error) }
            }
        }
    }
    func artwork() async throws -> Artwork {
        let image: CGImage
        if let loaded {
            image = loaded
        } else {
            let file = self.file
            image = try await Task.detached(priority: .userInitiated) { try Artwork.load(file) }.value
        }
        var art = Artwork(image)
        art.edits = edits
        return art
    }
}

@MainActor
struct Recent: Identifiable {
    enum Media {
        case image(PhotoEntry)
        case recording(Clip)
    }
    let id = UUID()
    let media: Media
    var scale: CGFloat {
        if case .image(let photo) = media { return photo.scale }
        return 1
    }
    var name: String {
        switch media {
        case .image(let entry): entry.name
        case .recording(let clip): clip.name
        }
    }
    var symbol: String {
        switch media {
        case .image: "photo"
        case .recording(let clip): clip.mode.symbol
        }
    }
}

@MainActor
enum ImageActions {
    static func chooseURL(name: String, type: UTType) -> URL? {
        let save = NSSavePanel()
        save.allowedContentTypes = [type]
        save.canCreateDirectories = true
        save.nameFieldStringValue = name + "." + (type.preferredFilenameExtension ?? "png")
        NSApp.activate(ignoringOtherApps: true)
        return save.runModal() == .OK ? save.url : nil
    }
    static func save(_ art: Artwork, to url: URL, type: UTType, scale: CGFloat = 1) async throws {
        try await MediaExport.write(to: url) { temp in
            let image = try art.render(scale: scale)
            try Artwork.write(image, to: temp, type: type)
        }
    }
    static func autoSave(_ image: CGImage, name: String, folder: URL, type: UTType, scale: CGFloat = 1) async throws
    {
        try await Task.detached(priority: .utility) {
            let manager = FileManager.default
            let ext = type.preferredFilenameExtension ?? "png"
            let staging = folder.appendingPathComponent(".modaShot-" + UUID().uuidString).appendingPathExtension(
                ext)
            defer { try? manager.removeItem(at: staging) }
            try Artwork.write(try Artwork(image).render(scale: scale), to: staging, type: type)
            var number = 1
            while true {
                let path = number == 1 ? name : "\(name) (\(number))"
                let file = folder.appendingPathComponent(path).appendingPathExtension(ext)
                // 由文件系统在同一次操作中判重和改名，避免并发保存覆盖同名文件。
                let result = renamex_np(staging.path, file.path, UInt32(RENAME_EXCL))
                if result == 0 { return }
                let code = errno
                guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                number += 1
            }
        }.value
    }
    private static var latestCopy: UUID?
    static func copy(_ art: Artwork, to pasteboard: NSPasteboard? = nil, scale: CGFloat = 1) async throws {
        let request = UUID()
        latestCopy = request
        let data: Data = try await Task.detached(priority: .userInitiated) {
            let image = try art.render(scale: scale)
            let data = NSMutableData()
            guard
                let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { throw ShotError(tr("无法编码图片。")) }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw ShotError(tr("无法编码图片。")) }
            return data as Data
        }.value
        // 连续截图时，较慢的旧图不能覆盖新一次复制。
        guard latestCopy == request else { throw CancellationError() }
        let board = pasteboard ?? NSPasteboard.general
        board.clearContents()
        guard board.setData(data, forType: .png) else { throw ShotError(tr("剪贴板不可用，请重试。")) }
    }
}

extension EditorModel {
    func copyImage() {
        guard !busy else { return }
        canvas?.finishEditing()
        busy = true
        let snapshot = artwork
        Task {
            defer { busy = false }
            do {
                try await ImageActions.copy(snapshot, scale: settings?.output.copyAtOne == true ? sourceScale : 1)
                notify(tr("已复制到剪贴板"))
            } catch is CancellationError {
                return
            } catch { Studio.shared.error(error) }
        }
    }
    func save() {
        guard !busy else { return }
        canvas?.finishEditing()
        guard let url = ImageActions.chooseURL(name: name, type: format) else { return }
        let snapshot = artwork
        let type = format
        busy = true
        Task {
            defer { busy = false }
            do {
                try await ImageActions.save(
                    snapshot, to: url, type: type, scale: settings?.output.saveAtOne == true ? sourceScale : 1)
                savedEdits = snapshot.edits
                notify(tr("已保存 %@", url.lastPathComponent))
            } catch { Studio.shared.error(error) }
        }
    }
}

@MainActor
final class PreviewCard: NSObject, ObservableObject {
    enum Result: String {
        case copied = "已复制"
        case saved = "已保存"
    }

    let entry: Recent
    let image: CGImage
    let size: CGSize
    let alwaysShowTools: Bool
    private let onLeft: Bool
    private let duration: Int
    private let dismissAfterAction: Bool
    let saveType: UTType
    let copyScale: CGFloat
    let saveScale: CGFloat
    var closeAll: (() -> Void)?
    @Published private(set) var hovering = false
    @Published private(set) var working = false
    @Published private(set) var notice: Result?
    private(set) var panel: NSPanel?
    private var timer: Task<Void, Never>?
    private var feedback: Task<Void, Never>?
    var onClose: (() -> Void)?

    init(_ entry: Recent, image: CGImage, settings: ScreenshotSettings) {
        self.entry = entry
        self.image = image
        onLeft = settings.onLeft
        duration = settings.duration
        alwaysShowTools = settings.alwaysShowTools
        dismissAfterAction = settings.dismissAfterAction
        saveType = settings.format.type
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        let factor: CGFloat = settings.output.previewSize == 0 ? 0.75 : settings.output.previewSize == 2 ? 1.3 : 1
        let scale = factor * min(264 / width, 216 / height)
        copyScale = settings.output.copyAtOne ? entry.scale : 1
        saveScale = settings.output.saveAtOne ? entry.scale : 1
        // 极窄的截图也要为操作栏留出一个按钮的宽度。
        size = CGSize(width: max(64, (width * scale).rounded()), height: max(64, (height * scale).rounded()))
    }

    func dragProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let image = image
        let scale = saveScale
        provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let output = try Artwork(image).render(scale: scale)
                    let data = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
                    done(data, data == nil ? ShotError(tr("无法生成拖出的图片。")) : nil)
                } catch { done(nil, error) }
            }
            return nil
        }
        return provider
    }
    func show(_ screen: NSScreen) {
        let r = screen.visibleFrame
        let point = CGPoint(x: onLeft ? r.minX + 20 : r.maxX - size.width - 20, y: r.minY + 20)
        let window = floatingPanel(PreviewView(card: self), size: size, origin: point)
        panel = window
        // 截图后焦点会回到原应用。非激活浮窗也要收到指针进出事件。
        window.contentView?.addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
        hovering = window.frame.contains(NSEvent.mouseLocation)
        schedule()
    }

    @objc func mouseEntered(_ event: NSEvent) {
        hovering = true
        schedule()
    }

    @objc func mouseExited(_ event: NSEvent) {
        hovering = false
        schedule()
    }

    func close() {
        timer?.cancel()
        feedback?.cancel()
        panel?.contentView = nil
        panel?.close()
        panel = nil
        onClose?()
        onClose = nil
    }

    private func schedule() {
        timer?.cancel()
        guard panel != nil, !hovering, !working, duration > 0 else { return }
        timer = Task { [weak self, duration] in
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled { self?.close() }
        }
    }

    func confirm(_ result: Result) {
        guard panel != nil else { return }
        feedback?.cancel()
        notice = result
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1250))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func edit() {
        close()
        Studio.shared.reopen(entry)
    }
    func action(copy: Bool, pasteboard: NSPasteboard? = nil) {
        guard !working else { return }
        working = true
        notice = nil
        timer?.cancel()
        let art = Artwork(image)
        Task {
            defer {
                working = false
                schedule()
            }
            do {
                if copy {
                    try await ImageActions.copy(art, to: pasteboard, scale: copyScale)
                } else {
                    guard let url = ImageActions.chooseURL(name: entry.name, type: saveType) else { return }
                    try await ImageActions.save(art, to: url, type: saveType, scale: saveScale)
                }
                if dismissAfterAction { close() } else { confirm(copy ? .copied : .saved) }
            } catch is CancellationError {
                return
            } catch { Studio.shared.error(error) }
        }
    }
}

struct PreviewView: View {
    @ObservedObject var card: PreviewCard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    private var vertical: Bool { card.size.width < 150 }
    private var showingTools: Bool { card.alwaysShowTools || card.hovering || voiceOver }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        Button(action: card.edit) {
            Image(decorative: card.image, scale: 1).resizable().interpolation(.high).scaledToFit()
                .frame(width: card.size.width, height: card.size.height)
                .background(Color(nsColor: Theme.workspace)).clipShape(shape)
                .overlay(shape.strokeBorder(.white.opacity(0.88), lineWidth: 2))
                .overlay(shape.strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
                .contentShape(shape)
        }.buttonStyle(.plain).accessibilityLabel(tr("打开截图并标注"))
            .onDrag { card.dragProvider() }
            .contextMenu {
                Button(tr("关闭全部浮窗")) { card.closeAll?() }
            }
            .overlay(alignment: .topLeading) {
                if showingTools {
                    Button(action: card.close) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                            .frame(width: 27, height: 27).contentShape(Circle())
                    }.buttonStyle(.plain).floatingSurface(Circle()).padding(9)
                        .accessibilityLabel(tr("关闭预览")).help(tr("关闭预览"))
                }
            }
            .overlay(alignment: vertical ? .bottomTrailing : .bottom) {
                if showingTools {
                    actions.padding(10)
                        .transition(reduceMotion ? .opacity : .offset(y: 6).combined(with: .opacity))
                }
            }
            .overlay {
                if let notice = card.notice, !showingTools {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        if !vertical { Text(tr(notice.rawValue)).font(.callout.weight(.medium)) }
                    }.padding(.horizontal, 10).frame(height: 28).floatingSurface(Capsule())
                        .padding(9).accessibilityLabel(tr(notice.rawValue)).allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: card.hovering)
            .animation(.easeOut(duration: 0.12), value: card.notice)
            .environment(\.appearsActive, true).preferredColorScheme(.light)
    }

    private var actions: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ToolButton(
                symbol: card.notice == .copied ? "checkmark.circle.fill" : "square.on.square",
                title: tr("复制"), active: card.notice == .copied, size: 15
            ) {
                card.action(copy: true)
            }.disabled(card.working)
            ToolButton(
                symbol: card.notice == .saved ? "checkmark.circle.fill" : "square.and.arrow.down",
                title: tr("保存…"), active: card.notice == .saved, size: 15
            ) {
                card.action(copy: false)
            }.disabled(card.working)
            Button(action: card.edit) {
                Image(systemName: "pencil").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 34, height: 34)
                    .background(Theme.accent, in: Circle()).contentShape(Circle())
            }.buttonStyle(.plain).accessibilityLabel(tr("标注")).help(tr("标注"))
        }.padding(5).floatingSurface(Capsule())
    }
}
