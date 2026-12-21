import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI

enum ScrollAxis: String, CaseIterable, Codable {
    case down = "向下滚动"
    case right = "向右滚动"
    case up = "向上滚动"
    case left = "向左滚动"
    var horizontal: Bool { self == .right || self == .left }
    var backward: Bool { self == .up || self == .left }
    var symbol: String { "arrow." + String(describing: self) + ".to.line" }
}

// 仅缩小垂直于滚动方向的一边，沿滚动轴保留逐像素精度。
private struct StripSamples {
    static let lanes = 48
    let length: Int
    var bytes: [UInt8]
    init(_ image: CGImage, horizontal: Bool) throws {
        length = horizontal ? image.width : image.height
        let w = horizontal ? length : Self.lanes
        let h = horizontal ? Self.lanes : length
        guard
            let g = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let buffer = g.data
        else { throw ShotError(tr("无法分析截图。")) }
        g.interpolationQuality = .medium
        g.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = buffer.assumingMemoryBound(to: UInt8.self)
        bytes = Array(repeating: 0, count: w * h)
        for line in 0..<length {
            for lane in 0..<Self.lanes {
                bytes[line * Self.lanes + lane] = pixels[horizontal ? lane * w + line : line * w + lane]
            }
        }
    }

    func offset(to next: StripSamples) -> Int? {
        guard length == next.length, length >= 48 else { return nil }
        let lanes = Self.lanes
        let margin = max(2, length / 12)
        // 保留足够的重叠区域，避免重复内容在大位移下被误判为有效接缝。
        let maxShift = length * 7 / 10
        func score(_ shift: Int, probes: Int) -> Double {
            let available = length - shift - margin * 2
            var sum = 0
            var detail = 0
            for p in 0..<probes {
                let row = margin + p * (available - 2) / probes
                let start = row * lanes
                for column in stride(from: 3, to: lanes - 3, by: probes > 40 ? 1 : 3) {
                    let a = start + shift * lanes + column
                    let b = start + column
                    let edge =
                        abs(Int(bytes[a]) - Int(bytes[a + lanes]))
                        + abs(Int(next.bytes[b]) - Int(next.bytes[b + lanes]))
                    detail += edge
                    sum += min(64, abs(Int(bytes[a]) - Int(next.bytes[b])))
                }
            }
            return detail > probes ? Double(sum) / Double(detail) : 10000
        }
        if bytes == next.bytes || score(0, probes: 100) < 0.04 { return 0 }
        var best = (shift: 0, score: Double.infinity)
        var candidates: [Double] = []
        for shift in 1...maxShift {
            let cost = score(shift, probes: 32)
            candidates.append(cost)
            if cost < best.score { best = (shift, cost) }
        }
        guard best.score < 0.48, score(best.shift, probes: 150) < 0.5 else { return nil }
        // 重复的空白、表格线等可能产生多个相同偏移，等待更有辨识度的下一帧。
        for (i, cost) in candidates.enumerated() where abs(i + 1 - best.shift) > 3 && cost <= best.score + 0.01 {
            if score(i + 1, probes: 150) <= best.score + 0.01 { return nil }
        }
        return best.shift
    }
}

actor ScrollMosaic {
    private struct Step {
        let image: CGImage
        let start: Int
        var shift: Int
    }
    private struct Piece {
        let image: CGImage
        let thumbnail: CGImage

        init(_ image: CGImage) {
            self.image = image
            let scale = CGFloat(240) / CGFloat(max(image.width, image.height))
            guard scale < 1,
                let bitmap = Artwork.bitmap(max(1, Int(ceil(CGFloat(image.width) * scale))),
                    max(1, Int(ceil(CGFloat(image.height) * scale)))) else {
                thumbnail = image
                return
            }
            bitmap.interpolationQuality = .low
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
            thumbnail = bitmap.makeImage() ?? image
        }
    }
    let axis: ScrollAxis
    private var previous: StripSamples?
    private var last: CGImage?
    private var pieces: [Piece] = []
    private var steps: [Step] = []
    private var offset = 0
    private var start = 0
    init(_ axis: ScrollAxis) { self.axis = axis }
    private var horizontal: Bool { axis.horizontal }
    private var length: Int { offset + (previous?.length ?? 0) }
    var canUndo: Bool { !steps.isEmpty }

    // 拼接沿滚动方向累积，上、左方向只反转坐标和片段次序，原始像素始终正向。
    private func rect(_ origin: Int, _ count: Int, extent: Int, cross: Int) -> CGRect {
        let position = axis.backward ? extent - origin - count : origin
        return horizontal ? CGRect(x: position, y: 0, width: count, height: cross)
            : CGRect(x: 0, y: position, width: cross, height: count)
    }
    private func cross(_ image: CGImage) -> Int { horizontal ? image.height : image.width }
    private func validate(_ total: Int, image: CGImage) throws {
        guard total <= 60000, total * cross(image) <= 64_000_000 else {
            throw ShotError(tr("已达到长图尺寸上限，请完成截图。"))
        }
    }
    private func slice(_ step: Step, extent: Int) throws -> (CGImage, Int) {
        let cut = (extent + step.shift) / 2
        let box = rect(step.start, cut - step.start, extent: extent, cross: cross(step.image))
        guard cut > step.start, let part = step.image.cropping(to: box),
            let bitmap = Artwork.bitmap(part.width, part.height) else { throw ShotError(tr("无法拼接图片。")) }
        bitmap.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        guard let copy = bitmap.makeImage() else { throw ShotError(tr("无法保存图片片段。")) }
        return (copy, cut - step.shift)
    }
    func append(_ image: CGImage) throws -> Int? {
        let sample = try StripSamples(image, horizontal: horizontal)
        if let previous, let last {
            guard image.width == last.width, image.height == last.height else { return nil }
            let match = axis.backward ? sample.offset(to: previous) : previous.offset(to: sample)
            guard let shift = match else { return nil }
            guard shift > 0 else { return length }
            try validate(length + shift, image: image)
            let step = Step(image: last, start: start, shift: shift)
            let (copy, nextStart) = try slice(step, extent: sample.length)
            pieces.append(Piece(copy))
            steps.append(step)
            let bytes = max(1, last.bytesPerRow * last.height)
            let capacity = max(1, min(8, 32_000_000 / bytes))
            if steps.count > capacity { steps.removeFirst(steps.count - capacity) }
            start = nextStart
            offset += shift
        } else { try validate(sample.length, image: image) }
        last = image
        previous = sample
        return length
    }
    func undo() throws -> Int {
        guard let step = steps.last else { return length }
        let sample = try StripSamples(step.image, horizontal: horizontal)
        last = step.image
        previous = sample
        offset -= step.shift
        start = step.start
        steps.removeLast()
        pieces.removeLast()
        return length
    }
    func adjust(_ delta: Int) throws -> Int {
        guard var step = steps.last, let previous else { return length }
        step.shift += delta
        guard step.shift > 0, step.shift < previous.length else { return length }
        try validate(length + delta, image: step.image)
        let (copy, nextStart) = try slice(step, extent: previous.length)
        steps[steps.count - 1] = step
        pieces[pieces.count - 1] = Piece(copy)
        offset += delta
        start = nextStart
        return length
    }
    func finish(maxEdge: Int? = nil) throws -> CGImage {
        try compose(maxEdge: maxEdge, consuming: false)
    }

    // 用户确认后只合成一次。释放撤销帧，并在写入每块像素后立即释放该块。
    func takeImage() throws -> CGImage {
        defer {
            pieces.removeAll()
            previous = nil
            last = nil
            start = 0
            offset = 0
        }
        steps.removeAll()
        return try compose(maxEdge: nil, consuming: true)
    }

    private func compose(maxEdge: Int?, consuming: Bool) throws -> CGImage {
        guard let last, let previous else { throw ShotError(tr("没有可用的截图。")) }
        if pieces.isEmpty && maxEdge == nil { return last }
        let width = cross(last)
        let bounds = rect(0, length, extent: length, cross: width)
        let ratio = min(1, CGFloat(maxEdge ?? max(length, width)) / CGFloat(max(length, width)))
        let targetWidth = max(1, Int((bounds.width * ratio).rounded()))
        let targetHeight = max(1, Int((bounds.height * ratio).rounded()))
        let tailBox = rect(start, previous.length - start, extent: previous.length, cross: width)
        guard let g = Artwork.bitmap(targetWidth, targetHeight), let tail = last.cropping(to: tailBox)
        else { throw ShotError(tr("无法分配长图内存。")) }
        g.translateBy(x: 0, y: CGFloat(targetHeight))
        g.scaleBy(x: CGFloat(targetWidth) / bounds.width, y: -CGFloat(targetHeight) / bounds.height)
        var position = length - (previous.length - start)
        g.drawUpright(tail, in: rect(position, length - position, extent: length, cross: width))
        let preview = (maxEdge ?? Int.max) <= 240
        // 按下标倒序访问，避免迭代器持有整份数组，导致移除时复制。
        for index in pieces.indices.reversed() {
            try Task.checkCancellation()
            autoreleasepool {
                let piece = consuming ? pieces.removeLast() : pieces[index]
                let image = preview ? piece.thumbnail : piece.image
                let size = horizontal ? piece.image.width : piece.image.height
                position -= size
                g.drawUpright(image, in: rect(position, size, extent: length, cross: width))
            }
        }
        guard let image = g.makeImage() else { throw ShotError(tr("长图生成失败。")) }
        return image
    }
}

enum ScrollOverlayLayout {
    static let borderOutset: CGFloat = 4
    static let barGap: CGFloat = 14
    static let screenInset: CGFloat = 14

    // 将显示器左上角坐标系的选区矩形转换为 AppKit 全局屏幕坐标（左下角原点）。
    static func screenRect(for region: CGRect, on screenFrame: CGRect) -> CGRect {
        CGRect(
            x: screenFrame.minX + region.minX,
            y: screenFrame.maxY - region.maxY,
            width: region.width,
            height: region.height)
    }

    static func borderPanelFrame(for region: CGRect, on screenFrame: CGRect, outset: CGFloat = borderOutset) -> CGRect {
        screenRect(for: region, on: screenFrame)
            .insetBy(dx: -outset, dy: -outset)
            .intersection(screenFrame)
            .integral
    }

    // 优先将悬浮控制条摆放在选区外侧；贴边占满屏幕时避开新内容进入的滚动边缘。
    static func controlOrigin(
        barSize: CGSize, region: CGRect?, axis: ScrollAxis, screenFrame: CGRect, visibleFrame: CGRect
    ) -> CGPoint {
        func clampX(_ preferred: CGFloat) -> CGFloat {
            let low = visibleFrame.minX + screenInset
            let high = max(low, visibleFrame.maxX - barSize.width - screenInset)
            return min(max(preferred, low), high).rounded()
        }
        func clampY(_ preferred: CGFloat) -> CGFloat {
            let low = visibleFrame.minY + screenInset
            let high = max(low, visibleFrame.maxY - barSize.height - screenInset)
            return min(max(preferred, low), high).rounded()
        }
        guard let region else {
            return CGPoint(x: clampX(visibleFrame.midX - barSize.width / 2), y: clampY(visibleFrame.minY + 22))
        }
        let target = screenRect(for: region, on: screenFrame)
        let belowY = target.minY - barGap - barSize.height
        if belowY >= visibleFrame.minY + screenInset {
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: belowY.rounded())
        }
        let aboveY = target.maxY + barGap
        if aboveY + barSize.height <= visibleFrame.maxY - screenInset {
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: aboveY.rounded())
        }
        let rightX = target.maxX + barGap
        if rightX + barSize.width <= visibleFrame.maxX - screenInset {
            return CGPoint(x: rightX.rounded(), y: clampY(target.midY - barSize.height / 2))
        }
        let leftX = target.minX - barGap - barSize.width
        if leftX >= visibleFrame.minX + screenInset {
            return CGPoint(x: leftX.rounded(), y: clampY(target.midY - barSize.height / 2))
        }
        switch axis {
        case .down:
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: clampY(visibleFrame.maxY - barSize.height - screenInset))
        case .up:
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: clampY(visibleFrame.minY + screenInset))
        case .right:
            return CGPoint(x: clampX(visibleFrame.minX + screenInset), y: clampY(visibleFrame.minY + screenInset))
        case .left:
            return CGPoint(x: clampX(visibleFrame.maxX - barSize.width - screenInset), y: clampY(visibleFrame.minY + screenInset))
        }
    }
}

@MainActor
private final class ScrollRegionBorderView: NSView {
    let targetRect: CGRect
    var paused = false { didSet { if paused != oldValue { needsDisplay = true } } }
    var matchFailed = false {
        didSet {
            guard matchFailed != oldValue else { return }
            needsDisplay = true
            updatePulseAnimation()
        }
    }

    init(frame: CGRect, targetRect: CGRect) {
        self.targetRect = targetRect
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }

    private func updatePulseAnimation() {
        layer?.removeAnimation(forKey: "mismatchPulse")
        guard matchFailed, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.45
        pulse.duration = 0.28
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        layer?.add(pulse, forKey: "mismatchPulse")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        let strokeRect = targetRect.insetBy(dx: -2, dy: -2).intersection(bounds.insetBy(dx: 1.5, dy: 1.5))
        guard strokeRect.width > 1, strokeRect.height > 1 else { return }
        let path = NSBezierPath(roundedRect: strokeRect, xRadius: 3, yRadius: 3)
        NSColor.white.withAlphaComponent(0.9).setStroke()
        path.lineWidth = matchFailed ? 3.8 : 3.2
        path.stroke()
        let borderColor: NSColor = matchFailed ? .systemRed : (paused ? .systemOrange : Theme.tint)
        borderColor.setStroke()
        path.lineWidth = matchFailed ? 2.6 : 2
        if paused || matchFailed {
            let dash: [CGFloat] = [6, 4]
            path.setLineDash(dash, count: dash.count, phase: 0)
        }
        path.stroke()
    }
}

@MainActor
final class ScrollCapture: ObservableObject {
    // 70% 的匹配位移上限要求保留足够重叠，280ms 给用户更顺手的滚动节奏。
    static let samplingInterval = Duration.milliseconds(280)
    // 匹配失败时快速重试，缩短恢复空窗并尽快捕获用户放慢后的下一帧。
    static let mismatchRetryInterval = Duration.milliseconds(180)

    static func nextFrameInterval(matchFailed: Bool) -> Duration {
        matchFailed ? mismatchRetryInterval : samplingInterval
    }
    enum Edit { case undo, adjust(Int) }
    enum HotKeyAction: Equatable { case finish, cancel, undo }
    @Published var status = tr("准备中…")
    @Published var ready = false
    @Published var paused = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.paused = paused
            wake()
        }
    }
    @Published var matchFailed = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.matchFailed = matchFailed
        }
    }
    @Published var showSeamTools = false
    @Published var preview: CGImage?
    @Published var canUndo = false
    @Published private(set) var edit: Edit?
    let axis: ScrollAxis
    var done = false { didSet { wake() } }
    var cancelled = false
    private(set) var borderPanel: NSPanel?
    private(set) var controlPanel: NSPanel?
    private var lastLength = 0
    private var delay: Task<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    init(_ axis: ScrollAxis) { self.axis = axis }

    private func wake() {
        delay?.cancel()
        waiting?.resume()
        waiting = nil
    }

    private func waitForNextFrame() async {
        guard !done, edit == nil, !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            if paused {
                await withCheckedContinuation { waiting = $0 }
            } else {
                let interval = Self.nextFrameInterval(matchFailed: matchFailed)
                let timer = Task<Void, Never> { try? await Task.sleep(for: interval) }
                delay = timer
                await timer.value
                delay = nil
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
    }

    func request(_ action: Edit) {
        guard edit == nil, canUndo else { return }
        matchFailed = false
        paused = true
        edit = action
    }

    @discardableResult
    func handleHotKey(_ action: HotKeyAction) -> Bool {
        switch action {
        case .finish:
            guard ready, edit == nil, !done else { return false }
            done = true
            return true
        case .cancel:
            guard !done else { return false }
            cancelled = true
            done = true
            return true
        case .undo:
            guard canUndo, edit == nil, !done else { return false }
            request(.undo)
            return true
        }
    }

    func registerHotKeys(on keys: GlobalKeys) -> [UInt32] {
        keys.registerTemporary([
            .init(code: UInt32(kVK_Return), modifiers: 0) { [weak self] in self?.handleHotKey(.finish) },
            .init(code: UInt32(kVK_ANSI_KeypadEnter), modifiers: 0) { [weak self] in self?.handleHotKey(.finish) },
            .init(code: UInt32(kVK_Escape), modifiers: 0) { [weak self] in self?.handleHotKey(.cancel) },
            .init(code: UInt32(kVK_ANSI_Z), modifiers: UInt32(cmdKey)) { [weak self] in self?.handleHotKey(.undo) },
        ])
    }

    private func makeBorderPanel(for region: CGRect, on screen: NSScreen) -> NSPanel {
        let frame = ScrollOverlayLayout.borderPanelFrame(for: region, on: screen.frame)
        let target = ScrollOverlayLayout.screenRect(for: region, on: screen.frame)
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = ScrollRegionBorderView(
            frame: CGRect(origin: .zero, size: frame.size),
            targetRect: target.offsetBy(dx: -frame.minX, dy: -frame.minY))
        view.paused = paused
        panel.contentView = view
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        return panel
    }

    enum OverlayExclusionDecision: Equatable {
        case excludeApp
        case excludeAllWindows(Set<CGWindowID>)
        case partialWindows(Set<CGWindowID>)
        case none
    }

    static func validOverlayIDs(_ windowNumbers: [Int?]) -> Set<CGWindowID> {
        Set(windowNumbers.compactMap { number -> CGWindowID? in
            guard let number, number > 0 else { return nil }
            return CGWindowID(number)
        })
    }

    static func overlayExclusionDecision(
        overlayIDs: Set<CGWindowID>, foundWindowIDs: Set<CGWindowID>, hasOwnApp: Bool, excludeOwnApp: Bool
    ) -> OverlayExclusionDecision {
        if excludeOwnApp && hasOwnApp { return .excludeApp }
        let matched = overlayIDs.intersection(foundWindowIDs)
        if !overlayIDs.isEmpty && overlayIDs.isSubset(of: matched) {
            return excludeOwnApp ? .partialWindows(matched) : .excludeAllWindows(matched)
        }
        return matched.isEmpty ? .none : .partialWindows(matched)
    }

    // 滚动截图启动前可能已隐藏全部自有窗口，需在浮条与边框上屏后刷新过滤器以排除本进程窗口或指定浮层。
    static func excludingOwnOverlays(
        from source: CaptureSource, displayID: CGDirectDisplayID, overlayIDs: Set<CGWindowID>,
        hideDesktopIcons: Bool, excludeOwnApp: Bool = true
    ) async -> CaptureSource {
        guard source.filter.style == .display, excludeOwnApp || !overlayIDs.isEmpty else { return source }
        let pid = ProcessInfo.processInfo.processIdentifier
        var bestMatchCount = 0
        var bestFallback: CaptureSource?
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                let display = content.displays.first(where: { $0.displayID == displayID })
            else { continue }
            let finderDesktop = hideDesktopIcons ? content.windows.filter { window in
                window.windowLayer == CGWindowLevelForKey(.desktopIconWindow)
                    && window.owningApplication?.bundleIdentifier == "com.apple.finder"
            } : []
            let own = excludeOwnApp ? content.applications.filter { $0.processID == pid } : []
            let foundOverlays = content.windows.filter { overlayIDs.contains($0.windowID) }
            let foundIDs = Set(foundOverlays.map(\.windowID))
            switch overlayExclusionDecision(
                overlayIDs: overlayIDs, foundWindowIDs: foundIDs,
                hasOwnApp: !own.isEmpty, excludeOwnApp: excludeOwnApp
            ) {
            case .excludeApp:
                let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: finderDesktop)
                filter.includeMenuBar = true
                return CaptureSource(filter: filter, region: source.region)
            case .excludeAllWindows:
                let filter = SCContentFilter(display: display, excludingWindows: foundOverlays + finderDesktop)
                filter.includeMenuBar = true
                return CaptureSource(filter: filter, region: source.region)
            case .partialWindows(let matched):
                if matched.count > bestMatchCount {
                    bestMatchCount = matched.count
                    let filter = SCContentFilter(display: display, excludingWindows: foundOverlays + finderDesktop)
                    filter.includeMenuBar = true
                    bestFallback = CaptureSource(filter: filter, region: source.region)
                }
            case .none:
                break
            }
        }
        return bestFallback ?? source
    }

    func run(
        source: CaptureSource, screen: NSScreen, hideDesktopIcons: Bool = false, excludeOwnApp: Bool = true,
        keys: GlobalKeys? = nil
    ) async throws -> CGImage {
        let mosaic = ScrollMosaic(axis)
        let size = CGSize(width: 516, height: 84)
        if let region = source.region {
            borderPanel = makeBorderPanel(for: region, on: screen)
        }
        let origin = ScrollOverlayLayout.controlOrigin(
            barSize: size, region: source.region, axis: axis, screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
        let bar = floatingPanel(ScrollControls(session: self), size: size, origin: origin, darkHUD: true)
        bar.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        bar.animationBehavior = .none
        controlPanel = bar
        let hotKeyIDs = keys.map { registerHotKeys(on: $0) } ?? []
        defer {
            showSeamTools = false
            if let keys { keys.unregisterTemporary(hotKeyIDs) }
            borderPanel?.orderOut(nil)
            borderPanel?.contentView = nil
            borderPanel?.close()
            borderPanel = nil
            bar.orderOut(nil)
            bar.contentView = nil
            bar.close()
            controlPanel = nil
        }
        let overlayIDs = Self.validOverlayIDs([borderPanel?.windowNumber, bar.windowNumber])
        let captureSource: CaptureSource
        if source.filter.style == .display, let displayID = screen.displayID {
            captureSource = await Self.excludingOwnOverlays(
                from: source, displayID: displayID, overlayIDs: overlayIDs,
                hideDesktopIcons: hideDesktopIcons, excludeOwnApp: excludeOwnApp)
        } else {
            captureSource = source
        }
        while !done {
            try Task.checkCancellation()
            do {
                if let edit {
                    defer { self.edit = nil }
                    switch edit {
                    case .undo: try await update(mosaic.undo(), mosaic: mosaic)
                    case .adjust(let delta): try await update(mosaic.adjust(delta), mosaic: mosaic)
                    }
                } else if !paused {
                    let frame = try await captureSource.screenshot()
                    if !paused && !done {
                        if let length = try await mosaic.append(frame) {
                            if matchFailed { matchFailed = false }
                            try await update(length, mosaic: mosaic)
                        } else {
                            matchFailed = true
                            status = tr("滚太快了，慢一点")
                        }
                    }
                }
            } catch {
                if !ready { throw error }
                paused = true
                status = tr("已暂停，可继续或完成")
            }
            await waitForNextFrame()
        }
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
        return try await mosaic.takeImage()
    }
    private func update(_ length: Int, mosaic: ScrollMosaic) async throws {
        if length != lastLength {
            preview = try await mosaic.finish(maxEdge: 240)
            canUndo = await mosaic.canUndo
            lastLength = length
            ready = true
        }
        let label = "\(length) px"
        if status != label { status = label }
    }
}

struct ScrollControls: View {
    @ObservedObject var session: ScrollCapture
    private var previewAlignment: Alignment {
        switch session.axis {
        case .down: .bottom
        case .up: .top
        case .right: .trailing
        case .left: .leading
        }
    }
    var body: some View {
        HStack(spacing: 7) {
            ToolButton(symbol: "xmark", title: tr("取消　Esc")) {
                session.handleHotKey(.cancel)
            }
            if let preview = session.preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 68, height: 60, alignment: previewAlignment)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8).stroke(
                            session.matchFailed ? Color.red.opacity(0.9) : Color.white.opacity(0.22),
                            lineWidth: session.matchFailed ? 1.5 : 0.75
                        )
                    )
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(session.matchFailed ? Color.red : (session.paused ? Color.orange : Theme.accent))
                        .frame(width: 7, height: 7)
                    Label(tr(session.axis.rawValue), systemImage: session.axis.symbol).fontWeight(.medium)
                }
                Text(session.status)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(session.matchFailed ? Color.orange : .secondary)
                    .lineLimit(1)
                Text(tr("↩ 完成 · Esc 取消")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Separator()
            ToolButton(symbol: "arrow.uturn.backward", title: tr("撤销上次拼接　⌘Z")) { session.request(.undo) }
                .disabled(!session.canUndo || session.edit != nil)
            ToolButton(symbol: "plusminus.circle", title: tr("接缝微调"), active: session.showSeamTools) {
                session.showSeamTools.toggle()
            }
            .disabled(!session.canUndo || session.edit != nil)
            .popover(isPresented: $session.showSeamTools, arrowEdge: .top) {
                HStack(spacing: 8) {
                    Text(tr("接缝微调")).font(.callout.weight(.medium))
                    Button { session.request(.adjust(-1)) } label: {
                        Label("−1 px", systemImage: "minus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(tr("接缝缩短 1 像素"))
                    Button { session.request(.adjust(1)) } label: {
                        Label("+1 px", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(tr("接缝延长 1 像素"))
                }
                .padding(10)
                .disabled(!session.canUndo || session.edit != nil)
                .foregroundStyle(Color.white.opacity(0.95))
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
            }
            ToolButton(symbol: session.paused ? "play.fill" : "pause.fill", title: session.paused ? tr("继续") : tr("暂停")) {
                session.paused.toggle()
            }.disabled(!session.ready || session.edit != nil)
            Button { session.handleHotKey(.finish) } label: {
                HStack(spacing: 4) {
                    Text(tr("完成"))
                    Text("↩").font(.caption.weight(.semibold)).opacity(0.85)
                }
            }.primaryAction(Theme.accent).disabled(!session.ready || session.edit != nil)
                .help(tr("完成　↩"))
        }.padding(.horizontal, 10).padding(.vertical, 8)
            .darkHUDSurface(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .foregroundStyle(Color.white.opacity(0.95))
            .environment(\.appearsActive, true)
            .environment(\.colorScheme, .dark)
    }
}
