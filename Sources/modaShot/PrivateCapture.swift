import AppKit
import ModaAppCore
import ModaDesign
import SwiftUI
import UniformTypeIdentifiers

enum SecretRedaction {
    enum Mode: Sendable { case secrets, contacts, privacy }

    private static let emailRegex = compile(#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
    private static let phoneRegex = compile(#"(?<!\d)(?:\+?\d[\d\s\-()（）]{5,}\d|\d{7,})(?!\d)"#)
    private static let ipv4Regex = compile(#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
    private static let ipv6Regex = compile(#"(?:[0-9a-fA-F]{1,4}:){3,}[0-9a-fA-F:]*|[0-9a-fA-F]*::[0-9a-fA-F:]+"#)
    private static let homePathRegex = compile(#"/Users/[^/\s]+"#)
    private static let authHeaderRegex = compile(#"(?i)\bauthorization[ \t]*:[ \t]*((?:Bearer[ \t]+)?\S+)"#)
    private static let bearerFallbackRegex = compile(#"(?i)\bBearer[ \t]+(\S+)"#)
    private static let credentialValueRegex = compile(#"(?i)\b(?:Cookie|api[_ -]?key|password|token)[ \t]*[:=][ \t]*([^\s]+)"#)

    private static func compile(_ pattern: String) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern) }
        catch { preconditionFailure("Invalid SecretRedaction pattern: \(pattern) (\(error))") }
    }

    private static func appendMatches(_ regex: NSRegularExpression, in text: String, group: Int = 0, filter: ((Substring) -> Bool)? = nil, into output: inout [Range<String.Index>]) {
        let full = NSRange(text.startIndex..., in: text)
        regex.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
            guard let result, let range = Range(result.range(at: group), in: text) else { return }
            if let filter, !filter(text[range]) { return }
            output.append(range)
        }
    }

    static func mergedRanges(_ ranges: [Range<String.Index>]) -> [Range<String.Index>] {
        let sorted = ranges.filter { $0.lowerBound < $0.upperBound }.sorted {
            $0.lowerBound != $1.lowerBound ? $0.lowerBound < $1.lowerBound : $0.upperBound < $1.upperBound
        }
        var merged: [Range<String.Index>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound < last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    static func ranges(in text: String, mode: Mode, keywords: [String]) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        var found: [Range<String.Index>] = []
        if mode == .secrets || mode == .privacy {
            found.append(contentsOf: ModaSecretRedactor.matches(in: text).map(\.range))
            for word in keywords {
                var searchStart = text.startIndex
                while searchStart < text.endIndex,
                      let hit = text.range(of: word, options: .caseInsensitive, range: searchStart..<text.endIndex) {
                    found.append(hit)
                    searchStart = hit.upperBound
                }
            }
        }
        if mode == .contacts || mode == .privacy {
            appendMatches(emailRegex, in: text, into: &found)
            appendMatches(phoneRegex, in: text, filter: { $0.filter(\.isNumber).count >= 7 }, into: &found)
        }
        if mode == .privacy {
            appendMatches(ipv4Regex, in: text, into: &found)
            appendMatches(ipv6Regex, in: text, into: &found)
            appendMatches(homePathRegex, in: text, into: &found)
            appendMatches(authHeaderRegex, in: text, group: 1, into: &found)
            appendMatches(bearerFallbackRegex, in: text, group: 1, into: &found)
            appendMatches(credentialValueRegex, in: text, group: 1, into: &found)
        }
        return mergedRanges(found)
    }

    static func detectBoxes(rows: [[RecognizedLine]], mode: Mode, rules: String, bounds: CGRect) -> [CGRect] {
        let keywords = rules.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var lineRanges = rows.map { row in row.map { ranges(in: $0.text, mode: mode, keywords: keywords) } }

        if mode == .secrets || mode == .privacy {
            for (rowIdx, row) in rows.enumerated() where row.count > 1 {
                let joined = row.map(\.text).joined(separator: " ")
                var spans: [(col: Int, range: Range<String.Index>)] = []
                var cursor = joined.utf8.startIndex
                for (col, line) in row.enumerated() {
                    let end = joined.utf8.index(cursor, offsetBy: line.text.utf8.count)
                    spans.append((col, cursor..<end))
                    cursor = end
                    if col + 1 < row.count { cursor = joined.utf8.index(after: cursor) }
                }
                for match in ModaSecretRedactor.matches(in: joined) {
                    for span in spans where match.range.lowerBound < span.range.upperBound && match.range.upperBound > span.range.lowerBound {
                        let low = max(match.range.lowerBound, span.range.lowerBound)
                        let high = min(match.range.upperBound, span.range.upperBound)
                        let startOffset = joined.utf8.distance(from: span.range.lowerBound, to: low)
                        let endOffset = joined.utf8.distance(from: span.range.lowerBound, to: high)
                        let text = row[span.col].text
                        let localStart = text.utf8.index(text.utf8.startIndex, offsetBy: startOffset)
                        let localEnd = text.utf8.index(text.utf8.startIndex, offsetBy: endOffset)
                        if localStart < localEnd { lineRanges[rowIdx][span.col].append(localStart..<localEnd) }
                    }
                }
            }

            let flatCoords = rows.enumerated().flatMap { r, row in row.indices.map { (r, $0) } }
            let beginPrefix = "-----BEGIN "
            let endPrefix = "-----END "
            let keySuffix = "PRIVATE KEY-----"
            var index = 0
            while index < flatCoords.count {
                let (r, c) = flatCoords[index]
                let text = rows[r][c].text
                if text.contains(beginPrefix), text.contains(keySuffix) {
                    let limit = min(flatCoords.count - 1, index + 64)
                    if let endIndex = (index...limit).first(where: { k in
                        let (er, ec) = flatCoords[k]
                        let t = rows[er][ec].text
                        return t.contains(endPrefix) && t.contains(keySuffix)
                    }) {
                        for k in index...endIndex {
                            let (kr, kc) = flatCoords[k]
                            let t = rows[kr][kc].text
                            if !t.isEmpty { lineRanges[kr][kc].append(t.startIndex..<t.endIndex) }
                        }
                        index = endIndex + 1
                        continue
                    }
                }
                index += 1
            }
        }

        var boxes: [CGRect] = []
        for (rowIdx, row) in rows.enumerated() {
            for (colIdx, line) in row.enumerated() {
                for range in mergedRanges(lineRanges[rowIdx][colIdx]) {
                    let raw = line.boundingBox(for: range)
                    let padX = max(2, min(4, raw.height * 0.08))
                    let padY = max(2, raw.height * 0.12)
                    let box = raw.insetBy(dx: -padX, dy: -padY).integral.intersection(bounds)
                    if !box.isEmpty { boxes.append(box) }
                }
            }
        }
        return boxes
    }
}

struct PrivacyMask: Identifiable {
    let id = UUID()
    let box: CGRect
    var enabled = true
    // 核对窗口按输出成图的颜色显示遮挡，不随外观变化。
    static let color = NSColor(hex: 0x252830)
    static let fill = Color(nsColor: color)

    static func detect(_ lines: [RecognizedLine], rules: String, bounds: CGRect) -> [Self] {
        detect(rows: lines.map { [$0] }, rules: rules, bounds: bounds)
    }

    static func detect(rows: [[RecognizedLine]], rules: String, bounds: CGRect) -> [Self] {
        SecretRedaction.detectBoxes(rows: rows, mode: .privacy, rules: rules, bounds: bounds)
            .map { Self(box: $0) }
    }

    static func flattened(_ source: CGImage, masks: [Self], style: RedactStyle = .solid, strength: CGFloat = 12) throws -> CGImage {
        var artwork = Artwork(source)
        var ink = Ink(.mosaic)
        ink.redact = .solid
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        for mask in masks where mask.enabled {
            guard mask.box.minX.isFinite, mask.box.minY.isFinite, mask.box.maxX.isFinite, mask.box.maxY.isFinite,
                !mask.box.isEmpty else { throw ShotError(tr("无法生成图片。")) }
            let rect = mask.box.integral.intersection(bounds)
            guard !rect.isEmpty else { throw ShotError(tr("无法生成图片。")) }
            // 先覆盖完整像素，再从 Artwork.source 采样。透明效果或滤镜失败时下面只会露出实色。
            var mark = Mark(tool: .mosaic, a: rect.origin, b: CGPoint(x: rect.maxX, y: rect.maxY), ink: ink)
            artwork.edits.marks.append(mark)
            guard style != .solid, min(rect.width, rect.height) >= 2,
                strength.isFinite, strength * artwork.unit >= 2 else { continue }
            mark.ink.redact = style
            mark.ink.width = strength
            artwork.edits.marks.append(mark)
        }
        return try artwork.render()
    }
}

// 原图生命周期止于核对窗口。只有在确认后才创建用于输出的扁平位图。
@MainActor
final class PrivacyReview: ObservableObject {
    let image: CGImage
    let scale: CGFloat
    let settings: ScreenshotSettings
    @Published var masks: [PrivacyMask] = []
    @Published var style: RedactStyle = .solid
    @Published var scanning = true
    @Published var exporting = false
    @Published var message = ""
    private var previousMasks: [[PrivacyMask]] = []
    private var nextMasks: [[PrivacyMask]] = []
    var canUndo: Bool { !previousMasks.isEmpty }
    var canRedo: Bool { !nextMasks.isEmpty }
    weak var window: NSWindow?
    var onComplete: ((Result<String, Error>) -> Void)?
    var transferDirectory: URL
    var chooseDestination: (String, UTType) -> ExportDestination? = ExportDestination.choose
    private let pasteboard: NSPasteboard
    private var finished = false
    private(set) var exportTask: Task<Void, Never>?

    init(image: CGImage, scale: CGFloat, settings: ScreenshotSettings,
        pasteboard: NSPasteboard, transferDirectory: URL = FileManager.default.temporaryDirectory) {
        self.image = image
        self.scale = scale
        self.settings = settings
        self.pasteboard = pasteboard
        self.transferDirectory = transferDirectory
    }

    private func commitMasks(_ updated: [PrivacyMask]) {
        previousMasks.append(masks)
        if previousMasks.count > 60 { previousMasks.removeFirst() }
        nextMasks.removeAll()
        masks = updated
    }

    func toggleMask(at index: Int) {
        guard !scanning, !exporting, masks.indices.contains(index) else { return }
        var updated = masks
        updated[index].enabled.toggle()
        commitMasks(updated)
    }

    func addMask(_ box: CGRect) {
        guard !scanning, !exporting, !box.isEmpty else { return }
        var updated = masks
        updated.append(PrivacyMask(box: box))
        commitMasks(updated)
    }

    func undo() {
        guard !scanning, !exporting, let state = previousMasks.popLast() else { return }
        nextMasks.append(masks)
        masks = state
    }

    func redo() {
        guard !scanning, !exporting, let state = nextMasks.popLast() else { return }
        previousMasks.append(masks)
        masks = state
    }

    func scan() async {
        let image = image
        let rules = settings.privateKeywords
        do {
            let rows = try await TextScan.readRows(image, codeMode: true)
            let detected = PrivacyMask.detect(
                rows: rows, rules: rules,
                bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !Task.isCancelled, !finished else { return }
            masks = detected
            previousMasks.removeAll()
            nextMasks.removeAll()
        } catch { message = tr("识别失败，请手动框选遮挡。") }
        scanning = false
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        exportTask?.cancel()
        let callback = onComplete
        onComplete = nil
        callback?(.failure(CancellationError()))
    }

    func confirm(save: Bool) {
        guard !scanning, !exporting, !finished else { return }
        exporting = true
        let target = settings.format.type
        var destination: ExportDestination?
        if save {
            destination = chooseDestination(settings.fileName(tr("隐私截图")), target)
            guard destination != nil, !finished else {
                exporting = false
                return
            }
        }
        let request = save ? nil : ClipboardRequest(pasteboard)
        let snapshot = masks
        let currentStyle = style
        let image = image
        let oneX = save ? settings.output.saveAtOne : settings.output.copyAtOne
        let factor = oneX ? scale : 1
        exportTask = Task {
            defer {
                request?.discard()
                exporting = false
                exportTask = nil
            }
            do {
                try Task.checkCancellation()
                let safe = try await Task.detached(priority: .userInitiated) {
                    try PrivacyMask.flattened(image, masks: snapshot, style: currentStyle)
                }.value
                try Task.checkCancellation()
                var output = destination?.url
                if let destination {
                    try await ImageActions.save(Artwork(safe), to: destination, type: target, scale: factor)
                } else if let request {
                    // 快捷指令先准备同一份脱敏 PNG，再提交剪贴板，避免文件失败后的重试重复写入。
                    let data = try await ImageActions.encodePNG(Artwork(safe), scale: factor).value
                    try Task.checkCancellation()
                    if onComplete != nil {
                        let name = settings.fileName(tr("隐私截图"))
                        let directory = transferDirectory
                        output = try await Task.detached(priority: .userInitiated) {
                            try ImageActions.transferFile(name: name, in: directory, type: .png) { try data.write(to: $0) }
                        }.value
                    }
                    do {
                        try ImageActions.writePNG(data, request: request)
                    } catch {
                        if let output { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
                        throw error
                    }
                }
                finished = true
                let callback = onComplete
                onComplete = nil
                if let output { callback?(.success(output.path)) }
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
            HStack(spacing: 12) {
                Label(tr("隐私截图"), systemImage: "lock.shield").font(.headline)
                Spacer()
                ModaSegmentedPicker(tr("遮挡方式"), selection: $review.style, options: RedactStyle.allCases) { tr($0.rawValue) }
                    .fixedSize()
                    .disabled(review.exporting)
                HStack(spacing: 4) {
                    Button { review.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                        .disabled(review.scanning || review.exporting || !review.canUndo)
                        .keyboardShortcut("z", modifiers: .command)
                        .help(tr("撤销"))
                        .accessibilityLabel(tr("撤销"))
                    Button { review.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                        .disabled(review.scanning || review.exporting || !review.canRedo)
                        .keyboardShortcut("z", modifiers: [.command, .shift])
                        .help(tr("重做"))
                        .accessibilityLabel(tr("重做"))
                }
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

    @ViewBuilder
    private func maskOverlay(enabled: Bool) -> some View {
        if !enabled {
            Color.clear
        } else {
            switch review.style {
            case .solid: PrivacyMask.fill
            case .blur: Rectangle().fill(.ultraThinMaterial)
            case .pixelate: PrivacyMask.fill.opacity(0.62)
            }
        }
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
                        maskOverlay(enabled: mask.enabled)
                            .overlay(Rectangle().stroke(Theme.accent, lineWidth: 1))
                            .frame(width: rect.width, height: rect.height).position(rect.center)
                    }
                    if let draft {
                        let rect = draft.applying(transform)
                        maskOverlay(enabled: true).opacity(0.75)
                            .frame(width: rect.width, height: rect.height).position(rect.center)
                    }
                }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { event in
                    draft = CGRect(event.startLocation, event.location).applying(transform.inverted()).integral.intersection(bounds)
                }.onEnded { event in
                    defer { draft = nil }
                    let point = event.startLocation.applying(transform.inverted())
                    if event.startLocation.distance(to: event.location) < 4 {
                        if let index = review.masks.lastIndex(where: { $0.box.contains(point) }) {
                            review.toggleMask(at: index)
                        }
                    } else if let draft, !draft.isEmpty { review.addMask(draft) }
                }).position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
    }
}

extension Studio {
    func showPrivacy(_ review: PrivacyReview) {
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
