import AppKit
import SwiftUI

struct PrivacyMask: Identifiable {
    let id = UUID()
    let box: CGRect
    var enabled = true
    // 核对窗口按输出成图的颜色显示遮挡，不随外观变化。
    static let color = NSColor(hex: 0x252830)
    static let fill = Color(nsColor: color)

    static func detect(_ lines: [RecognizedLine], rules: String, bounds: CGRect) -> [Self] {
        let words = rules.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let patterns = #"(?i)(?:\b(?:\d{1,3}\.){3}\d{1,3}\b|(?:[0-9a-f]{1,4}:){3,}[0-9a-f:]*|[0-9a-f]*::[0-9a-f:]+|/Users/[^/\s]+|\b(?:Bearer\s+|Cookie\s*:|authorization\s*:|api[_ -]?key\s*[:=]|password\s*[:=]|token\s*[:=])|(?:gh[pousr]_|github_pat_|sk-|AKIA|ASIA)[a-z0-9_-]{8,}|eyJ[\w-]+\.[\w-]+\.)"#
        return lines.compactMap { line in
            guard line.sensitive || line.text.range(of: patterns, options: .regularExpression) != nil
                || words.contains(where: { line.text.localizedCaseInsensitiveContains($0) }) else { return nil }
            let margin = max(4, line.box.height * 0.15)
            let box = line.box.insetBy(dx: -margin, dy: -margin).integral.intersection(bounds)
            return box.isEmpty ? nil : Self(box: box)
        }
    }

    static func flattened(_ source: CGImage, masks: [Self]) throws -> CGImage {
        guard let g = Artwork.bitmap(source.width, source.height, colorSpace: source.colorSpace) else { throw ShotError(tr("无法生成图片。")) }
        g.translateBy(x: 0, y: CGFloat(source.height))
        g.scaleBy(x: 1, y: -1)
        g.drawUpright(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        g.setBlendMode(.copy)
        g.setFillColor(color.cgColor)
        for mask in masks where mask.enabled { g.fill(mask.box.integral) }
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }
}

// 原图生命周期止于核对窗口。只有在确认后才创建用于输出的扁平位图。
@MainActor
final class PrivacyReview: ObservableObject {
    let image: CGImage
    let scale: CGFloat
    let settings: ScreenshotSettings
    @Published var masks: [PrivacyMask] = []
    @Published var scanning = true
    @Published var exporting = false
    @Published var message = ""
    weak var window: NSWindow?
    var onComplete: ((Result<String, Error>) -> Void)?
    var transferDirectory: URL = Studio.shared.sessionURL

    init(image: CGImage, scale: CGFloat, settings: ScreenshotSettings) {
        self.image = image
        self.scale = scale
        self.settings = settings
    }

    func scan() async {
        let image = image
        let rules = settings.privateKeywords
        do {
            let detected = try await Task.detached(priority: .userInitiated) {
                PrivacyMask.detect(try TextScan.read(image), rules: rules,
                    bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }.value
            guard !Task.isCancelled else { return }
            masks = detected
        } catch { message = tr("识别失败，请手动框选遮挡。") }
        scanning = false
    }

    func confirm(save: Bool, pasteboard: NSPasteboard = .general) {
        guard !scanning, !exporting else { return }
        let target = settings.format.type
        var destination: ExportDestination?
        if save {
            destination = ExportDestination.choose(name: settings.fileName(tr("隐私截图")), type: target)
            guard destination != nil else { return }
        }
        let request = save ? nil : ClipboardRequest(pasteboard)
        let snapshot = masks
        let image = image
        let oneX = save ? settings.output.saveAtOne : settings.output.copyAtOne
        let factor = oneX ? scale : 1
        exporting = true
        Task {
            defer { exporting = false }
            do {
                let safe = try await Task.detached(priority: .userInitiated) {
                    try PrivacyMask.flattened(image, masks: snapshot)
                }.value
                if let destination {
                    try await ImageActions.save(Artwork(safe), to: destination, type: target, scale: factor)
                    let callback = onComplete
                    onComplete = nil
                    callback?(.success(destination.url.path))
                } else if let request {
                    try await ImageActions.copy(Artwork(safe), scale: factor, request: request)
                    if onComplete != nil {
                        let name = settings.fileName(tr("隐私截图"))
                        let directory = transferDirectory
                        let file = try await Task.detached(priority: .userInitiated) {
                            try ImageActions.transferFile(Artwork(safe), name: name, in: directory, scale: factor)
                        }.value
                        let callback = onComplete
                        onComplete = nil
                        callback?(.success(file.path))
                    }
                }
                exporting = false
                window?.close()
            } catch is CancellationError { message = tr("剪贴板已变化，请重试。") }
            catch { message = error.localizedDescription }
        }
    }
}

struct PrivacyView: View {
    @ObservedObject var review: PrivacyReview
    @ViewState private var draft: CGRect?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Label(tr("隐私截图"), systemImage: "lock.shield").font(.headline)
                Spacer()
                Text(tr("原图仅在内存中处理")).foregroundStyle(.secondary)
            }
            if review.scanning {
                Spacer()
                ProgressView(tr("正在识别文字…"))
                Spacer()
            } else {
                canvas.disabled(review.exporting)
                HStack {
                    Text(review.message.isEmpty ? tr("点击遮挡块可切换，拖动可补充遮挡。请核对后输出。") : review.message)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Text(tr("已遮挡 %ld 处", review.masks.filter(\.enabled).count)).monospacedDigit()
                }
            }
            HStack {
                Button(tr("取消")) { review.window?.close() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(tr("确认并保存…")) { review.confirm(save: true) }.disabled(review.scanning)
                Button(tr("确认并复制")) { review.confirm(save: false) }.buttonStyle(.borderedProminent).tint(Theme.accentFill).disabled(review.scanning)
            }.disabled(review.exporting)
        }.padding(22).frame(minWidth: 680, minHeight: 430).tint(Theme.accent)
            .background(Color(nsColor: Theme.workspace))
            .task { await review.scan() }
    }

    private var canvas: some View {
        GeometryReader { proxy in
            let bounds = CGRect(x: 0, y: 0, width: review.image.width, height: review.image.height)
            let scale = min(proxy.size.width / bounds.width, proxy.size.height / bounds.height)
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            Image(decorative: review.image, scale: 1).resizable()
                .frame(width: bounds.width * scale, height: bounds.height * scale)
                .overlay {
                    ForEach(review.masks) { mask in
                        let rect = mask.box.applying(transform)
                        Rectangle().fill(mask.enabled ? PrivacyMask.fill : Color.clear)
                            .overlay(Rectangle().stroke(Theme.accent, lineWidth: 1))
                            .frame(width: rect.width, height: rect.height).position(rect.center)
                    }
                    if let draft {
                        let rect = draft.applying(transform)
                        Rectangle().fill(PrivacyMask.fill.opacity(0.7)).frame(width: rect.width, height: rect.height).position(rect.center)
                    }
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    draft = CGRect(event.startLocation, event.location).applying(transform.inverted()).integral.intersection(bounds)
                }.onEnded { event in
                    defer { draft = nil }
                    let point = event.startLocation.applying(transform.inverted())
                    if event.startLocation.distance(to: event.location) < 4 {
                        if let index = review.masks.lastIndex(where: { $0.box.contains(point) }) {
                            review.masks[index].enabled.toggle()
                        }
                    } else if let draft, !draft.isEmpty { review.masks.append(PrivacyMask(box: draft)) }
                }).position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }
}

extension Studio {
    func showPrivacy(_ image: CGImage, scale: CGFloat) {
        recall.clear()
        let review = PrivacyReview(image: image, scale: scale, settings: settings)
        review.onComplete = { [weak self] result in
            self?.resolvePendingIntent(result)
        }
        let window = NSWindow(contentViewController: NSHostingController(rootView: PrivacyView(review: review).appLocale()))
        window.title = tr("核对遮挡")
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.delegate = self
        window.setContentSize(CGSize(width: 900, height: 600))
        window.center()
        review.window = window
        privacy = review
        privacyWindow = window
        presentWindow(window)
    }
}
