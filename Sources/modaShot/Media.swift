import AVFoundation
import AppKit
import ImageIO
import ModaDiagnostics
import ScreenCaptureKit
import UniformTypeIdentifiers

enum Mode: String, CaseIterable {
    case shot = "截图"
    case gif = "录 GIF"
    case video = "录视频"
    var symbol: String {
        switch self {
        case .shot: "camera"
        case .gif: "livephoto"
        case .video: "video"
        }
    }
    var isMovie: Bool { self != .shot }
}

enum Scope: String, CaseIterable, Codable {
    case area = "区域"
    case window = "窗口"
    case display = "全屏"
    var symbol: String {
        switch self {
        case .area: "rectangle.dashed"
        case .window: "macwindow"
        case .display: "display"
        }
    }
}

struct ShotError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum CaptureName {
    static let standard = "{类型} {日期} {时间}"
    static let tokens = ["{类型}", "{日期}", "{时间}", "{毫秒}"]
    static let englishTokens = ["{type}", "{date}", "{time}", "{ms}"]

    // 仅转换完整的模板变量，保留用户输入的前后缀。
    static func template(_ value: String, in language: AppLanguage) -> String {
        let useEnglishTokens = language != .chinese
        return zip(tokens, englishTokens).reduce(value) { result, pair in
            result.replacingOccurrences(of: useEnglishTokens ? pair.0 : pair.1, with: useEnglishTokens ? pair.1 : pair.0)
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss SSS"
        return formatter
    }()
    private static let stampLock = NSLock()

    static func render(_ template: String, kind: String, date: Date) -> String {
        let stamp = stampLock.withLock { stampFormatter.string(from: date) }
        let values = [kind] + stamp.components(separatedBy: " ")
        var result = Self.template(template, in: .chinese)
        for (key, value) in zip(tokens, values) {
            result = result.replacingOccurrences(of: key, with: value)
        }
        return sanitized(result, fallback: values.prefix(3).joined(separator: " "))
    }

    static func sanitized(_ result: String, fallback: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let clean = result.components(separatedBy: forbidden).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        // 为扩展名、自动编号和文件系统的字节上限留出空间。
        var name = ""
        for character in clean {
            guard name.utf8.count + character.utf8.count <= 220 else { break }
            name.append(character)
        }
        return name.isEmpty ? fallback : name
    }
}

func durationText(_ seconds: Double, fine: Bool = false) -> String {
    let tenths = Int(max(0, seconds) * 10)
    let time = String(format: "%02d:%02d", tenths / 600, tenths / 10 % 60)
    return fine ? time + ".\(tenths % 10)" : time
}

struct RecordingOptions {
    var fps: Int
    var cursor: Bool
    var clicks: Bool
    var microphoneID: String?
    var systemAudio: Bool
    var mic: Bool
    var maxEdge: Int

    init(_ mode: Mode, defaults: UserDefaults = .standard) {
        let gif = mode == .gif
        fps = defaults.integer(forKey: gif ? "gifFPS" : "videoFPS")
        if fps <= 0 { fps = gif ? 12 : 30 }
        cursor = mode.isMovie && !defaults.bool(forKey: "hideCursor")
        clicks = cursor && defaults.bool(forKey: "clicks")
        systemAudio = mode == .video && defaults.bool(forKey: "systemAudio")
        mic = mode == .video && defaults.bool(forKey: "mic")
        maxEdge = defaults.integer(forKey: gif ? "gifSize" : "videoSize")
        if maxEdge <= 0 { maxEdge = gif ? 960 : 2560 }
    }
}

struct FrozenFrame {
    let image: CGImage
    let size: CGSize

    // 倍率只由本帧像素和点尺寸决定，避免 mixed-DPI 时误用主屏 scale。
    var pixelScale: CGSize {
        CGSize(
            width: size.width > 0 ? CGFloat(image.width) / size.width : 1,
            height: size.height > 0 ? CGFloat(image.height) / size.height : 1)
    }

    func pixelRect(_ region: CGRect) -> CGRect {
        region.applying(CGAffineTransform(scaleX: pixelScale.width, y: pixelScale.height)).integral
    }

    func cropped(to region: CGRect?) throws -> CGImage {
        guard let region else { return image }
        return try copyPixels(pixelRect(region))
    }

    func copyPixels(_ pixels: CGRect) throws -> CGImage {
        // 独立拷贝选区，避免小截图在历史记录中一直持有整屏像素。
        guard let part = image.cropping(to: pixels),
            let context = Artwork.bitmap(part.width, part.height, colorSpace: image.colorSpace)
        else {
            throw ShotError(tr("无法裁切冻结画面。"))
        }
        context.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        guard let result = context.makeImage() else { throw ShotError(tr("无法生成截图。")) }
        return result
    }
}

// SCDisplay 和 SCWindow 共用左上角坐标。弱引用用于识别误用的整屏图，不延长副屏像素的生命周期。
struct WindowDisplay {
    let bounds: CGRect
    let pixels: CGSize
    weak var image: CGImage?

    func matches(_ image: CGImage) -> Bool {
        let size = CGSize(width: image.width, height: image.height)
        if let frame = self.image, frame.width == image.width, frame.height == image.height { return true }
        return pixels == size
    }
}

// 独立窗口按触发时的完整点尺寸和窗口过滤器倍率取图。当前屏幕上的高亮框只表示可见部分。
struct WindowGeometry {
    static let shadowPadding: CGFloat = 200
    let bounds: CGRect
    let scale: CGFloat

    func accepts(_ image: CGImage, shadow: Bool, display: FrozenFrame?, displays: [WindowDisplay]) -> Bool {
        guard scale.isFinite, scale > 0, !bounds.isEmpty, !bounds.isInfinite,
            image !== display?.image, !displays.contains(where: { $0.image === image }) else { return false }
        let dx = CGFloat(image.width) - (bounds.width * scale).rounded()
        let dy = CGFloat(image.height) - (bounds.height * scale).rounded()
        // 任何屏幕的整图大小都不能只靠阴影余量或尺寸巧合来解释。全屏窗口还必须与对应屏幕对齐。
        let matching = displays.filter { $0.matches(image) }
        if !matching.isEmpty || (image.width == display?.image.width && image.height == display?.image.height) {
            return dx == 0 && dy == 0 && matching.contains { $0.bounds == bounds }
        }
        let padding = shadow ? (Self.shadowPadding * scale).rounded(.up) : 0
        let tolerance = -1...(padding + 1)
        return tolerance.contains(dx) && tolerance.contains(dy)
    }
}

struct FrozenWindow {
    let id: CGWindowID
    var owner: pid_t?
    let bounds: CGRect
    let scale: CGFloat
    let shadow: Bool
    let task: Task<CGImage?, Never>

    func accepts(_ image: CGImage, display: FrozenFrame?, displays: [WindowDisplay] = []) -> Bool {
        WindowGeometry(bounds: bounds, scale: scale).accepts(image, shadow: shadow, display: display, displays: displays)
    }
}

struct CaptureSource {
    let filter: SCContentFilter
    let region: CGRect?
    var frozen: FrozenFrame?
    var windowFrame: FrozenWindow?
    var windowBounds: CGRect?
    var window: SCWindow?
    var windowDisplays: [WindowDisplay] = []
    var screenRect: CGRect?
    var displayID: CGDirectDisplayID? = nil
    var points: CGSize { region?.size ?? filter.contentRect.size }
    var screenshotScale: CGFloat { windowFrame?.scale ?? CGFloat(filter.pointPixelScale) }

    static func pixels(_ size: CGSize, scale: CGFloat, limit: Int?) -> (Int, Int) {
        let factor = limit.map { min(scale, CGFloat($0) / max(size.width, size.height, 1)) } ?? scale
        let divisor = limit == nil ? 1 : 2
        func edge(_ n: CGFloat) -> Int { max(divisor, Int((n * factor).rounded()) / divisor * divisor) }
        return (edge(size.width), edge(size.height))
    }

    static func screenshotFlags(shadow: Bool, transparent: Bool)
        -> (ignoreShadowsSingleWindow: Bool, shouldBeOpaque: Bool)
    {
        (!shadow, !transparent)
    }

    static func colorSpaceName(for displayID: CGDirectDisplayID?) -> CFString {
        let resolvedID = displayID ?? CGMainDisplayID()
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var active = [CGDirectDisplayID](repeating: 0, count: Int(count))
        if resolvedID != kCGNullDirectDisplay,
           count > 0,
           CGGetActiveDisplayList(count, &active, &count) == .success,
           active.prefix(Int(count)).contains(resolvedID)
        {
            let space = CGDisplayCopyColorSpace(resolvedID)
            if space.model == .rgb, space.supportsOutput, !CGColorSpaceUsesExtendedRange(space),
               !Artwork.isLinearRGB(space),
               let name = space.name
            {
                return name
            }
        }
        return CGColorSpace.displayP3
    }

    func configuration(
        _ options: RecordingOptions? = nil, shadow: Bool = false, transparent: Bool = true
    ) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        (c.width, c.height) = Self.pixels(points, scale: CGFloat(filter.pointPixelScale), limit: options?.maxEdge)
        if let region { c.sourceRect = region }
        c.showsCursor = options?.cursor ?? false
        let flags = Self.screenshotFlags(shadow: shadow, transparent: transparent)
        c.ignoreShadowsSingleWindow = flags.ignoreShadowsSingleWindow
        c.shouldBeOpaque = flags.shouldBeOpaque
        c.captureResolution = .best
        c.colorSpaceName = Self.colorSpaceName(for: displayID)
        if let options {
            c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.fps))
            // macOS 27.3 上，H.264 录制使用三帧队列时可能从第 4 帧起停画，时长仍在增长。
            c.queueDepth = 5
            c.capturesAudio = options.systemAudio
            c.captureMicrophone = options.mic
            c.microphoneCaptureDeviceID = options.microphoneID
            c.excludesCurrentProcessAudio = true
            c.showMouseClicks = options.clicks
            c.streamName = "modaShot"
        }
        return c
    }

    func screenshot(includeCursor: Bool = false, shadow: Bool = false, transparent: Bool = true) async throws
        -> CGImage
    {
        // 确认发生在选区面板关闭、前台应用恢复之后。只要有冻结帧，就必须先消费
        // 触发时缓存的窗口帧或屏幕帧，避免确认时重新采样到更晚的动态内容。
        if let frame = windowFrame {
            guard window == nil || window?.windowID == frame.id else { throw ShotError(tr("无法生成截图。")) }
            if let owner = frame.owner, let current = window?.owningApplication?.processID, owner != current {
                throw ShotError(tr("无法生成截图。"))
            }
            if frame.shadow == shadow {
                guard let image = await frame.task.value, frame.accepts(image, display: frozen, displays: windowDisplays)
                else { throw ShotError(tr("无法生成截图。")) }
                // 先与全部到帧的屏幕比对对象身份，再为关闭透明背景的用户铺白底。
                return shadow && !transparent ? Self.flattenOpaque(image) : image
            }
            guard window != nil else { throw ShotError(tr("无法生成截图。")) }
        }
        if let window {
            // 非冻结入口或显式更改阴影也要验证实际独窗结果，不能递归丢失屏幕布局。
            var source = self
            if windowFrame != nil || filter.style != .window {
                source = CaptureSource(filter: SCContentFilter(desktopIndependentWindow: window), region: nil,
                    frozen: frozen, window: window, windowDisplays: windowDisplays, displayID: displayID)
            }
            return try await source.captureImage(includeCursor: includeCursor, shadow: shadow, transparent: transparent)
        }
        if let frozen {
            let crop = windowBounds ?? region
            let frame = frozen
            return try await Task.detached(priority: .userInitiated) {
                try frame.cropped(to: crop)
            }.value
        }
        return try await captureImage(includeCursor: includeCursor, shadow: shadow, transparent: transparent)
    }

    private func checkedWindowImage(_ image: CGImage, shadow: Bool) throws -> CGImage {
        guard let window else { return image }
        let geometry = WindowGeometry(bounds: window.frame, scale: CGFloat(filter.pointPixelScale))
        guard geometry.accepts(image, shadow: shadow, display: frozen, displays: windowDisplays)
        else { throw ShotError(tr("无法生成截图。")) }
        return image
    }

    private func captureImage(includeCursor: Bool, shadow: Bool, transparent: Bool) async throws -> CGImage {
        if filter.style == .window && region == nil && shadow {
            let image: CGImage
            if #available(macOS 26.0, *),
               let native = try await nativeWindowShadowScreenshot(includeCursor: includeCursor) {
                image = native
            } else {
                image = try await legacyWindowShadowScreenshot(includeCursor: includeCursor)
            }
            let checked = try checkedWindowImage(image, shadow: true)
            return transparent ? checked : Self.flattenOpaque(checked)
        }
        let config = configuration(shadow: shadow, transparent: transparent)
        config.showsCursor = includeCursor
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return try checkedWindowImage(image, shadow: shadow)
    }

    // 通过运行时查找 macOS 26+ 的 SCScreenshotConfiguration，避免在 macOS 15 加载时因缺失类符号导致 dyld 崩溃。
    func nativeWindowShadowScreenshot(includeCursor: Bool) async throws -> CGImage? {
        let captureSelector = NSSelectorFromString("captureScreenshotWithFilter:configuration:completionHandler:")
        let imageSelector = NSSelectorFromString("sdrImage")
        guard let configType = NSClassFromString("SCScreenshotConfiguration") as? NSObject.Type,
              SCScreenshotManager.responds(to: captureSelector),
              let captureMethod = class_getClassMethod(SCScreenshotManager.self, captureSelector)
        else { return nil }
        let config = configType.init()
        config.setValue(includeCursor, forKey: "showsCursor")
        config.setValue(false, forKey: "ignoreShadows")
        typealias CaptureBlock = @convention(block) (NSObject?, NSError?) -> Void
        typealias CaptureIMP = @convention(c) (AnyClass, Selector, SCContentFilter, NSObject, @escaping CaptureBlock) -> Void
        typealias ImageGetter = @convention(c) (NSObject, Selector) -> Unmanaged<CGImage>?
        let capture = unsafeBitCast(method_getImplementation(captureMethod), to: CaptureIMP.self)
        return try await withCheckedThrowingContinuation { continuation in
            let handler: CaptureBlock = { output, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let output,
                          output.responds(to: imageSelector),
                          let getterMethod = class_getInstanceMethod(type(of: output), imageSelector)
                {
                    let getter = unsafeBitCast(method_getImplementation(getterMethod), to: ImageGetter.self)
                    continuation.resume(returning: getter(output, imageSelector)?.takeUnretainedValue())
                } else {
                    continuation.resume(returning: nil)
                }
            }
            capture(SCScreenshotManager.self, captureSelector, filter, config, handler)
        }
    }

    func legacyWindowShadowScreenshot(includeCursor: Bool) async throws -> CGImage {
        let scale = CGFloat(filter.pointPixelScale)
        let pad = WindowGeometry.shadowPadding
        let config = configuration()
        (config.width, config.height) = Self.pixels(
            CGSize(width: points.width + pad, height: points.height + pad), scale: scale, limit: nil)
        config.scalesToFit = false
        config.showsCursor = includeCursor
        config.ignoreShadowsSingleWindow = false
        config.shouldBeOpaque = false
        let raw = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        _ = try checkedWindowImage(raw, shadow: true)
        return await Task.detached(priority: .userInitiated) { Self.trimTransparent(raw) }.value
    }

    static func flattenOpaque(_ image: CGImage) -> CGImage {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let space = Artwork.outputColorSpace(for: image)
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            ?? CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: Artwork.defaultColorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let context else { return image }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage() ?? image
    }

    static func trimTransparent(_ image: CGImage) -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        let space = Artwork.outputColorSpace(for: image)
        guard let context = CGContext(
            data: &buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ?? CGContext(
                data: &buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: Artwork.defaultColorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1
        buffer.withUnsafeBufferPointer { pixels in
            guard let base = pixels.baseAddress else { return }
            for y in 0..<height {
                let row = base + y * bytesPerRow
                var rowMin = width
                var rowMax = -1
                for x in 0..<width where row[x * 4 + 3] != 0 {
                    if rowMin == width { rowMin = x }
                    rowMax = x
                }
                guard rowMax >= 0 else { continue }
                if rowMin < minX { minX = rowMin }
                if rowMax > maxX { maxX = rowMax }
                if y < minY { minY = y }
                maxY = y
            }
        }
        guard maxX >= minX, maxY >= minY else { return image }
        let crop = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        if crop.width == CGFloat(width), crop.height == CGFloat(height) { return image }
        return image.cropping(to: crop) ?? image
    }
}

// 暂停时结束当前文件并释放采集流。只有收到系统的写入完成通知才允许读取该片段。
@MainActor
final class CaptureSegment: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    struct VideoInfo {
        let duration: CMTime
        var frames: Int64?
        var lastFrame: CMTime?

        init(url: URL) async throws {
            let asset = AVURLAsset(url: url)
            duration = try await asset.load(.duration)
            guard duration.isNumeric, duration.seconds > 0,
                let track = try await asset.loadTracks(withMediaType: .video).first
            else {
                throw ShotError(tr("这段录制时间太短，未收到有效画面。"))
            }
            // 从成片的样本表统计，避免采集回调额外持有像素。静止画面可以长期没有新帧。
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: .zero) else { return }
            let first = cursor.presentationTimeStamp
            frames = cursor.stepInPresentationOrder(byCount: .max) + 1
            // H.264 的首帧时间戳可能带有编码偏移。
            let offset = cursor.presentationTimeStamp - first
            if offset.isNumeric, offset >= .zero { lastFrame = offset }
        }
    }

    struct FileProgress: Equatable, Sendable {
        let size: UInt64
        let modified: Date?
    }
    nonisolated static func readFileProgress(_ url: URL) -> FileProgress? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = attrs[.modificationDate] as? Date
        return FileProgress(size: size, modified: modified)
    }

    let meter = RecordingMeter()
    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var result: Result<URL, Error>?
    private var waiter: CheckedContinuation<URL, Error>?
    var interrupted: ((Error?) -> Void)?
    let url: URL
    private let stallTimeout: Duration
    private let maxTimeout: Duration
    private let pollInterval: Duration
    private let fileProgress: @Sendable (URL) -> FileProgress?
    private var timeoutTask: Task<Void, Never>?
    private var timeoutError: Error?
    private var stopping = false
    private var started = false

    init(
        directory: URL,
        index: Int = 0,
        stallTimeout: Duration = .seconds(8),
        maxTimeout: Duration = .seconds(60),
        pollInterval: Duration = .milliseconds(500),
        fileProgress: @escaping @Sendable (URL) -> FileProgress? = { CaptureSegment.readFileProgress($0) }
    ) {
        let name = String(format: "%06d-", index) + UUID().uuidString + ".mp4"
        url = directory.appendingPathComponent(name)
        self.stallTimeout = stallTimeout
        self.maxTimeout = maxTimeout
        self.pollInterval = pollInterval
        self.fileProgress = fileProgress
    }

    func changeInput(_ options: RecordingOptions, source: CaptureSource) async throws {
        guard let stream, !stopping else { throw CancellationError() }
        try await stream.updateConfiguration(source.configuration(options))
    }

    func begin(source: CaptureSource, options: RecordingOptions) async throws {
        let config = SCRecordingOutputConfiguration()
        config.outputURL = url
        config.outputFileType = .mp4
        config.videoCodecType = .h264
        let output = SCRecordingOutput(configuration: config, delegate: self)
        let stream = SCStream(filter: source.filter, configuration: source.configuration(options), delegate: self)
        try meter.attach(to: stream, options: options)
        try stream.addRecordingOutput(output)
        self.output = output
        self.stream = stream
        do {
            try await stream.startCapture()
            if let result {
                _ = try result.get()
                throw ShotError(tr("系统已结束本次录制。"))
            }
            started = true
        } catch {
            stopping = true
            try? await stream.stopCapture()
            finish(.failure(error))
            throw error
        }
    }

    func end() async throws -> URL {
        stopping = true
        if let stream, result == nil {
            do { try await stream.stopCapture() } catch { startFinalizationWatchdog(error) }
        }
        if let result { return try result.get() }
        startFinalizationWatchdog(ShotError(tr("系统尚未完成录制文件写入，请检查磁盘空间。")))
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func completeForTest(_ outcome: Result<URL, Error>) {
        finish(outcome)
    }

    private func startFinalizationWatchdog(_ error: Error) {
        if timeoutError == nil { timeoutError = error }
        guard timeoutTask == nil else { return }
        let stallTimeout = stallTimeout
        let maxTimeout = maxTimeout
        let pollInterval = pollInterval
        let fileProgress = fileProgress
        let url = url
        timeoutTask = Task { @MainActor [weak self] in
            let startedAt = ContinuousClock.now
            var lastProgressAt = startedAt
            var lastObserved = fileProgress(url)
            while !Task.isCancelled {
                do { try await Task.sleep(for: pollInterval) } catch { return }
                guard let self, !Task.isCancelled, self.result == nil else { return }
                let now = ContinuousClock.now
                let current = fileProgress(url)
                if let current, current != lastObserved {
                    lastObserved = current
                    lastProgressAt = now
                }
                if lastProgressAt.duration(to: now) >= stallTimeout || startedAt.duration(to: now) >= maxTimeout {
                    self.finish(.failure(self.timeoutError ?? error))
                    return
                }
            }
        }
    }

    private func finish(_ outcome: Result<URL, Error>) {
        guard result == nil else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        result = outcome
        stream = nil
        output = nil
        waiter?.resume(with: outcome)
        waiter = nil
        if started && !stopping {
            switch outcome {
            case .success: interrupted?(nil)
            case .failure(let error): interrupted?(error)
            }
        }
        interrupted = nil
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.finish(.success(self.url))
        }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stream = self.stream
            self.finish(.failure(error))
            try? await stream?.stopCapture()
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in self?.startFinalizationWatchdog(error) }
    }
}

struct Clip {
    let files: [URL]
    let mode: Mode
    let fps: Int
    let name: String
    var gifMaxEdge: Int?
    var importedFrom: URL?

    func converted(to format: Mode, defaults: UserDefaults = .standard) -> Clip {
        guard mode != format else { return self }
        let options = RecordingOptions(.gif, defaults: defaults)
        return Clip(files: files, mode: format, fps: format == .gif ? min(fps, options.fps) : fps,
            name: name, gifMaxEdge: format == .gif ? options.maxEdge : nil, importedFrom: importedFrom)
    }

    var type: UTType { mode == .gif ? .gif : .mpeg4Movie }
    var fileExtension: String { mode == .gif ? "gif" : "mp4" }

    struct SegmentTiming: Equatable, Sendable {
        let videoRange: CMTimeRange
        let audioRanges: [CMTimeRange]
    }
    struct AudioPlacement: Equatable, Sendable {
        let trackIndex: Int
        let sourceRange: CMTimeRange
        let insertAt: CMTime
    }
    struct SegmentPlan: Equatable, Sendable {
        let videoSourceRange: CMTimeRange
        let videoInsertAt: CMTime
        let audioPlacements: [AudioPlacement]
    }

    static func alignSegments(_ segments: [SegmentTiming]) throws -> (plans: [SegmentPlan], totalDuration: CMTime) {
        var cursor = CMTime.zero
        var plans: [SegmentPlan] = []
        for segment in segments {
            let videoWindow = segment.videoRange
            guard videoWindow.isValid, videoWindow.duration.isNumeric, videoWindow.duration > .zero else {
                throw ShotError(tr("录制片段无法读取。"))
            }
            var audioPlacements: [AudioPlacement] = []
            for (index, audioRange) in segment.audioRanges.enumerated() {
                let overlap = videoWindow.intersection(audioRange)
                guard overlap.isValid, !overlap.isEmpty, overlap.duration.isNumeric, overlap.duration > .zero else {
                    continue
                }
                let relative = CMTimeSubtract(overlap.start, videoWindow.start)
                audioPlacements.append(AudioPlacement(
                    trackIndex: index,
                    sourceRange: overlap,
                    insertAt: CMTimeAdd(cursor, relative)))
            }
            plans.append(SegmentPlan(
                videoSourceRange: videoWindow,
                videoInsertAt: cursor,
                audioPlacements: audioPlacements))
            cursor = CMTimeAdd(cursor, videoWindow.duration)
        }
        return (plans, cursor)
    }

    func asset() async throws -> AVAsset {
        guard let first = files.first else { throw ShotError(tr("没有可用的录制片段。")) }
        if files.count == 1 { return AVURLAsset(url: first) }
        var loaded: [(asset: AVURLAsset, video: AVAssetTrack, audio: [AVAssetTrack], timing: SegmentTiming)] = []
        var firstTransform = CGAffineTransform.identity
        for (index, url) in files.enumerated() {
            let segment = AVURLAsset(url: url)
            guard let videoTrack = try await segment.loadTracks(withMediaType: .video).first else {
                throw ShotError(tr("录制片段无法读取。"))
            }
            let videoRange = try await videoTrack.load(.timeRange)
            if index == 0 { firstTransform = try await videoTrack.load(.preferredTransform) }
            let audioTracks = try await segment.loadTracks(withMediaType: .audio)
            var audioRanges: [CMTimeRange] = []
            for track in audioTracks { audioRanges.append(try await track.load(.timeRange)) }
            loaded.append((segment, videoTrack, audioTracks, SegmentTiming(videoRange: videoRange, audioRanges: audioRanges)))
        }
        let (plans, _) = try Self.alignSegments(loaded.map(\.timing))
        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ShotError(tr("录制片段无法读取。")) }
        compVideo.preferredTransform = firstTransform
        var compAudioTracks: [AVMutableCompositionTrack] = []
        for (segment, plan) in zip(loaded, plans) {
            try compVideo.insertTimeRange(plan.videoSourceRange, of: segment.video, at: plan.videoInsertAt)
            for audio in plan.audioPlacements {
                while compAudioTracks.count <= audio.trackIndex {
                    guard let track = composition.addMutableTrack(
                        withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    else { throw ShotError(tr("录制片段无法读取。")) }
                    compAudioTracks.append(track)
                }
                try compAudioTracks[audio.trackIndex].insertTimeRange(
                    audio.sourceRange, of: segment.audio[audio.trackIndex], at: audio.insertAt)
            }
        }
        return composition
    }
}

// 在目标目录中写临时文件，导出完成后一次性替换，取消或失败时保留原文件。
enum MediaExport {
    // GIF 导出按帧创建 CIContext 会反复初始化 Metal/CPU 管线。仅在栅格化回退时使用。
    private static let gifContext = CIContext(options: [.cacheIntermediates: false])
    // automatic：界面/截图走全局 256 色；照片或渐变过多时退回逐帧局部调色板。
    // global / local 可强制指定，便于对照体积与画质。
    @TaskLocal static var gifPaletteMode: GIFPaletteMode = GIFPaletteMode(
        rawValue: UserDefaults.standard.string(forKey: "gifPaletteMode") ?? "") ?? .automatic

    enum GIFPaletteMode: String {
        case automatic
        case global
        case local
    }

    static func validateVideo(_ url: URL, expected: Double? = nil) async throws {
        let asset = AVURLAsset(url: url)
        let time = try await asset.load(.duration)
        guard time.isNumeric, time.seconds > 0, try await asset.load(.isPlayable),
            try await !asset.loadTracks(withMediaType: .video).isEmpty else { throw ShotError(tr("无法验证导出文件。")) }
        if let expected, time.seconds + 0.15 < expected { throw ShotError(tr("无法验证导出文件。")) }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 96, height: 96)
        do {
            _ = try await generator.image(at: .zero)
        } catch let error as AVError where error.code == .noImageAtTime {
            // 跨片段裁剪可能在时间零点留下空隙。仍须实际解码一帧才能通过校验。
            try Task.checkCancellation()
            _ = try await generator.image(at: CMTimeMultiplyByFloat64(time, multiplier: 0.5))
        }
    }

    static func validateGIF(_ url: URL, expectedFrames: Int? = nil) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetStatus(source) == .statusComplete,
            CGImageSourceGetCount(source) > 0,
            expectedFrames == nil || CGImageSourceGetCount(source) == expectedFrames,
            CGImageSourceCreateImageAtIndex(source, CGImageSourceGetCount(source) - 1, nil) != nil else {
            throw ShotError(tr("无法验证导出文件。"))
        }
    }

    static func write(to destination: URL, verify: ((URL) async throws -> Void)? = nil,
        body: (URL) async throws -> Void) async throws {
        let manager = FileManager.default
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".modaShot-" + UUID().uuidString)
            .appendingPathExtension(destination.pathExtension)
        defer { try? manager.removeItem(at: temp) }
        try await body(temp)
        try Task.checkCancellation()
        try await verify?(temp)
        try Task.checkCancellation()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: temp)
        } else {
            try manager.moveItem(at: temp, to: destination)
        }
    }

    static func videoExportPresets(trimmed: Bool, segmentCount: Int, byteLimit: Int?) -> [String] {
        if byteLimit != nil {
            let base = (!trimmed && segmentCount > 1)
                ? [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
                : [AVAssetExportPresetHighestQuality]
            return base + [AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]
        }
        return trimmed ? [AVAssetExportPresetHighestQuality] : [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
    }

    static func exportVideoWithFallback(
        presets: [String],
        temp: URL,
        byteLimit: Int?,
        expectedDuration: Double,
        progress: @escaping @Sendable (Double) -> Void,
        runPreset: (_ preset: String, _ output: URL, _ progress: @escaping @Sendable (Double) -> Void) async throws -> Void,
        validate: (_ url: URL, _ expected: Double) async throws -> Void = { try await validateVideo($0, expected: $1) }
    ) async throws {
        for (index, preset) in presets.enumerated() {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: temp)
            do {
                try await runPreset(preset, temp, progress)
                try Task.checkCancellation()
                if preset == AVAssetExportPresetPassthrough, index + 1 < presets.count {
                    try await validate(temp, expectedDuration)
                }
                guard let byteLimit else { return }
                if try ExportSize.bytes(temp) <= byteLimit { return }
                try? FileManager.default.removeItem(at: temp)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if preset == AVAssetExportPresetPassthrough, index + 1 < presets.count {
                    try? FileManager.default.removeItem(at: temp)
                    progress(0)
                    continue
                }
                throw error
            }
        }
        throw ExportSize.tooLarge
    }

    static func export(
        _ clip: Clip, from: Double, to: Double, url: URL, byteLimit: Int? = nil,
        diagnostics: DiagnosticCenter = ModaShotDiagnostics.center,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let cache = RecordingStore.directory.resolvingSymlinksInPath().path + "/"
        let output = url.resolvingSymlinksInPath()
        if clip.importedFrom?.resolvingSymlinksInPath() == output {
            throw ShotError(tr("请另选位置，避免覆盖源文件。"))
        }
        guard !output.path.hasPrefix(cache), !clip.files.contains(output) else {
            throw ShotError(tr("请选择录制缓存之外的保存位置。"))
        }
        let asset = try await clip.asset()
        let duration = try await asset.load(.duration)
        guard from >= 0, to > from, duration.isNumeric, from < duration.seconds else {
            throw ShotError(tr("请选择有效的时间范围。"))
        }
        let end = min(duration.seconds, to)
        let trimmed = from > 0.0001 || duration.seconds - end > 0.0001
        let range = CMTimeRange(
            start: CMTime(seconds: from, preferredTimescale: 60000),
            end: CMTime(seconds: end, preferredTimescale: 60000))
        var gifStats = GIFStats()
        var saved = false
        defer {
            if clip.mode == .gif {
                // 限制大小时可能多次重编码。只记录最终结果，落盘后才计入导出帧数。
                let outcome = saved ? "saved" : (Task.isCancelled ? "cancelled" : "failed")
                diagnostics.record(level: outcome == "failed" ? .error : .info, category: "recording",
                    event: "gif_export", fields: [
                        "outcome": outcome, "fps": String(clip.fps), "segments": String(clip.files.count),
                        "durationMs": String(range.duration.convertScale(1000, method: .default).value),
                        "frames": String(saved ? gifStats.frames : 0), "decodedFrames": String(gifStats.decoded),
                        "heldFrames": String(gifStats.held), "paletteFallbacks": String(gifStats.paletteFallbacks),
                    ])
            }
        }
        try await write(to: url, verify: { file in
            if clip.mode == .gif { try validateGIF(file, expectedFrames: gifStats.frames) }
            else { try await validateVideo(file, expected: range.duration.seconds) }
        }) { temp in
            if clip.mode == .gif {
                var scale: CGFloat = 1
                if let limit = clip.gifMaxEdge, let track = try await asset.loadTracks(withMediaType: .video).first {
                    let size = try await track.load(.naturalSize)
                    scale = min(1, CGFloat(limit) / max(size.width, size.height, 1))
                }
                for _ in 0..<5 {
                    gifStats = try await gif(asset: asset, range: range, fps: clip.fps, output: temp, scale: scale,
                        progress: progress)
                    guard let byteLimit else { return }
                    let size = try ExportSize.bytes(temp)
                    if size <= byteLimit { return }
                    scale *= ExportSize.shrinkFactor(limit: byteLimit, bytes: size)
                    try FileManager.default.removeItem(at: temp)
                }
                throw ExportSize.tooLarge
            }
            if !trimmed, clip.files.count == 1 {
                let size = try ExportSize.bytes(clip.files[0])
                if size <= (byteLimit ?? Int.max) {
                    try FileManager.default.copyItem(at: clip.files[0], to: temp)
                    return
                }
            }
            // 每次编码完整的时间范围。截断到指定字节数会丢掉视频尾部。
            let presets = videoExportPresets(trimmed: trimmed, segmentCount: clip.files.count, byteLimit: byteLimit)
            try await exportVideoWithFallback(
                presets: presets,
                temp: temp,
                byteLimit: byteLimit,
                expectedDuration: range.duration.seconds,
                progress: progress
            ) { preset, destination, report in
                guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
                    throw ShotError(tr("系统无法创建视频导出任务。"))
                }
                let updates = Task {
                    for await state in session.states(updateInterval: 0.2) {
                        if case .exporting(let value) = state { report(value.fractionCompleted) }
                    }
                }
                defer { updates.cancel() }
                session.timeRange = range
                try await session.export(to: destination, as: .mp4)
            }
        }
        saved = true
    }

    struct GIFStats {
        var decoded = 0
        var frames = 0
        var held = 0
        var paletteFallbacks = 0
    }

    private static func gif(asset: AVAsset, range: CMTimeRange, fps: Int, output: URL, scale: CGFloat, progress: (Double) -> Void)
        async throws -> GIFStats
    {
        let requested = (range.duration.seconds * Double(fps)).rounded()
        guard fps > 0, let count = Int(exactly: max(1, requested)) else {
            throw ShotError(tr("无法创建 GIF 文件。"))
        }
        let mode = gifPaletteMode
        var palette: GIFPalette?
        if mode != .local {
            let sampled = try await sampleGIFPalette(asset: asset, range: range, fps: fps, count: count, scale: scale) {
                progress($0 * 0.12)
            }
            if mode == .global || sampled.uniqueCoarseColors <= 2800 {
                palette = sampled.palette
            }
        }
        return try await writeGIF(
            asset: asset, range: range, fps: fps, count: count, output: output, scale: scale, palette: palette
        ) { value in
            progress(palette == nil ? value : 0.12 + value * 0.88)
        }
    }

    private struct GIFPalette {
        var colors: [(UInt8, UInt8, UInt8)]
        var lookup: [UInt8?]
    }

    private struct GIFSample {
        var palette: GIFPalette
        var uniqueCoarseColors: Int
    }

    private static func sampleGIFPalette(
        asset: AVAsset, range: CMTimeRange, fps: Int, count: Int, scale: CGFloat, progress: (Double) -> Void
    ) async throws -> GIFSample {
        let sampleCount = min(count, 10)
        let step = max(1, Int((Double(count) / Double(sampleCount)).rounded()))
        var histogram = [Int](repeating: 0, count: 32 * 32 * 32)
        try await forEachGIFFrame(
            asset: asset, range: range, fps: fps, count: count, scale: scale, sampleStep: step
        ) { index, image, _ in
            collectGIFHistogram(image, into: &histogram)
            progress(Double(index + 1) / Double(count))
        }
        let unique = histogram.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
        return GIFSample(palette: buildGIFPalette(histogram), uniqueCoarseColors: unique)
    }

    private static func writeGIF(
        asset: AVAsset, range: CMTimeRange, fps: Int, count: Int, output: URL, scale: CGFloat, palette: GIFPalette?,
        progress: (Double) -> Void
    ) async throws -> GIFStats {
        guard
            let writer = CGImageDestinationCreateWithURL(
                output as CFURL, UTType.gif.identifier as CFString, count, nil)
        else {
            throw ShotError(tr("无法创建 GIF 文件。"))
        }
        CGImageDestinationSetProperties(
            writer, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        var fallbacks = 0
        var stats = try await forEachGIFFrame(
            asset: asset, range: range, fps: fps, count: count, scale: scale
        ) { index, image, delay in
            let indexed = try palette.flatMap { try indexedGIFImage(image, palette: $0) }
            if palette != nil && indexed == nil { fallbacks += 1 }
            CGImageDestinationAddImage(
                writer, indexed ?? image,
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary)
            if index % 4 == 0 { progress(Double(index + 1) / Double(count)) }
        }
        guard CGImageDestinationFinalize(writer) else { throw ShotError(tr("GIF 写入失败，请检查可用空间。")) }
        stats.paletteFallbacks = fallbacks
        return stats
    }

    @discardableResult
    static func forEachGIFFrame(
        asset: AVAsset, range: CMTimeRange, fps: Int, count: Int, scale: CGFloat, sampleStep: Int = 1,
        body: (Int, CGImage, Double) throws -> Void
    ) async throws -> GIFStats {
        guard let slots = Int32(exactly: count), slots > 0, let rate = CMTimeScale(exactly: fps), rate > 0 else {
            throw ShotError(tr("无法创建 GIF 文件。"))
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ShotError(tr("录制文件没有视频轨道。"))
        }
        let transform = try await track.load(.preferredTransform)
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        let orientation = flip.concatenating(transform).concatenating(flip)
        let reader = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        frames.alwaysCopiesSampleData = false
        guard reader.canAdd(frames) else { throw ShotError(tr("无法解码视频。")) }
        reader.add(frames)
        reader.timeRange = range
        guard reader.startReading() else { throw reader.error ?? ShotError(tr("无法读取录制片段。")) }
        defer { reader.cancelReading() }
        var next = frames.copyNextSampleBuffer()
        var stats = GIFStats()
        let step = CMTime(value: 1, timescale: rate)
        let continuousGap = CMTimeMultiplyByRatio(step, multiplier: 3, divisor: 2)
        let jitter = CMTimeMultiplyByRatio(step, multiplier: 1, divisor: 8)
        var time = range.start
        var lastTime: CMTime?
        // 非采样点也会推进解码器。只暂存最新的有效像素，等下个采样点再栅格化一次。
        var pending: CVPixelBuffer?
        var image: CGImage?
        for index in 0..<count {
            try Task.checkCancellation()
            try autoreleasepool {
                // 帧数经过取整，把所选时间段均分，避免余量全部挤在最后一帧。
                let nextTime = range.start + CMTimeMultiplyByRatio(
                    range.duration, multiplier: Int32(index + 1), divisor: slots)
                defer { time = nextTime }
                let finalTick = index > 0 && index == count - 1
                var advanced = false
                while let sample = next {
                    let pts = sample.presentationTimeStamp
                    guard pts.isNumeric, let pixel = sample.imageBuffer else {
                        next = frames.copyNextSampleBuffer()
                        continue
                    }
                    guard pts < range.end else { break }
                    // 优先使用已到达的新帧。即将重复时才接纳本格内的连续帧，
                    // 静止后恢复只容忍八分之一帧抖动。末格保留裁剪终点前的最后画面。
                    if pts > time, !finalTick, let lastTime {
                        guard !advanced, pts < nextTime,
                            pts - lastTime <= continuousGap || pts - time <= jitter else { break }
                    }
                    next = frames.copyNextSampleBuffer()
                    pending = pixel
                    lastTime = pts
                    advanced = true
                    stats.decoded += 1
                }
                guard sampleStep <= 1 || index % sampleStep == 0 || index == count - 1 else { return }
                if let pixel = pending {
                    image = try rasterizeGIFFrame(pixel, orientation: orientation, scale: scale)
                    pending = nil
                } else {
                    stats.held += 1
                }
                guard let image else { throw reader.error ?? ShotError(tr("没有可用的视频画面。")) }
                let tick = 100.0 / Double(fps)
                let delay = ((Double(index + 1) * tick).rounded() - (Double(index) * tick).rounded()) / 100
                try body(index, image, delay)
                stats.frames += 1
            }
        }
        if let error = reader.error { throw error }
        return stats
    }

    // 直接从 BGRA 像素缓冲栅格化，避免每帧再走一遍 Core Image 中间图。
    private static func rasterizeGIFFrame(_ pixel: CVPixelBuffer, orientation: CGAffineTransform, scale: CGFloat) throws
        -> CGImage
    {
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
            throw ShotError(tr("无法读取录制片段。"))
        }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let width = CVPixelBufferGetWidth(pixel)
        let height = CVPixelBufferGetHeight(pixel)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixel)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(pixel) else {
            throw ShotError(tr("没有可用的视频画面。"))
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let provider = CGDataProvider(
            dataInfo: nil, data: base, size: bytesPerRow * height, releaseData: { _, _, _ in }),
            let source = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else {
            return try fallbackGIFFrame(pixel, orientation: orientation, scale: scale)
        }
        if orientation.isIdentity, abs(scale - 1) < 0.0001 {
            guard let context = Artwork.bitmap(width, height),
                let image = {
                    context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
                    return context.makeImage()
                }()
            else { throw ShotError(tr("没有可用的视频画面。")) }
            return image
        }
        let box = CGRect(x: 0, y: 0, width: width, height: height).applying(orientation)
        guard !box.isEmpty else { throw ShotError(tr("没有可用的视频画面。")) }
        let outW = max(1, Int((abs(box.width) * scale).rounded()))
        let outH = max(1, Int((abs(box.height) * scale).rounded()))
        guard let context = Artwork.bitmap(outW, outH) else { throw ShotError(tr("没有可用的视频画面。")) }
        context.interpolationQuality = .high
        context.translateBy(x: 0, y: CGFloat(outH))
        // 对齐取整后的画布边缘，避免缩放重试产生半透明边缘并触发额外的局部调色。
        context.scaleBy(x: CGFloat(outW) / box.width, y: -CGFloat(outH) / box.height)
        context.concatenate(orientation)
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw ShotError(tr("没有可用的视频画面。")) }
        return image
    }

    private static func fallbackGIFFrame(_ pixel: CVPixelBuffer, orientation: CGAffineTransform, scale: CGFloat) throws
        -> CGImage
    {
        let ci = CIImage(cvPixelBuffer: pixel).transformed(by: orientation)
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = gifContext.createCGImage(scaled, from: scaled.extent.integral) else {
            throw ShotError(tr("没有可用的视频画面。"))
        }
        return image
    }

    private static func collectGIFHistogram(_ image: CGImage, into histogram: inout [Int]) {
        guard let data = image.dataProvider?.data, let base = CFDataGetBytePtr(data) else { return }
        let bpp = max(1, image.bitsPerPixel / 8)
        let stepX = max(1, image.width / 48)
        let stepY = max(1, image.height / 48)
        let little = image.bitmapInfo.contains(.byteOrder32Little) || bpp == 4 && image.alphaInfo == .premultipliedFirst
        for (line, y) in stride(from: 0, to: image.height, by: stepY).enumerated() {
            let row = base + y * image.bytesPerRow
            // 逐行错开采样列，覆盖细线和文字的抗锯齿边缘。
            for x in stride(from: line % stepX, to: image.width, by: stepX) {
                let p = row + x * bpp
                let r = little ? p[2] : p[0]
                let g = p[1]
                let b = little ? p[0] : p[2]
                histogram[(Int(r) >> 3) << 10 | (Int(g) >> 3) << 5 | (Int(b) >> 3)] += 1
            }
        }
    }

    private struct GIFBin {
        var r: Int
        var g: Int
        var b: Int
        var count: Int
    }

    private static func buildGIFPalette(_ histogram: [Int]) -> GIFPalette {
        var bins: [GIFBin] = []
        bins.reserveCapacity(histogram.reduce(0) { $0 + ($1 > 0 ? 1 : 0) })
        for (index, count) in histogram.enumerated() where count > 0 {
            bins.append(GIFBin(r: (index >> 10) & 31, g: (index >> 5) & 31, b: index & 31, count: count))
        }
        if bins.isEmpty { bins = [GIFBin(r: 0, g: 0, b: 0, count: 1)] }
        var boxes: [[GIFBin]] = [bins]
        while boxes.count < 256 {
            guard let index = boxes.indices.max(by: { colorRange(boxes[$0]) < colorRange(boxes[$1]) }),
                boxes[index].count > 1, colorRange(boxes[index]) > 0
            else { break }
            let split = splitGIFBox(boxes[index])
            boxes[index] = split.0
            boxes.append(split.1)
        }
        var colors: [(UInt8, UInt8, UInt8)] = boxes.map { box in
            let total = max(1, box.reduce(0) { $0 + $1.count })
            let r = box.reduce(0) { $0 + $1.r * $1.count } / total
            let g = box.reduce(0) { $0 + $1.g * $1.count } / total
            let b = box.reduce(0) { $0 + $1.b * $1.count } / total
            return (UInt8(min(255, r << 3)), UInt8(min(255, g << 3)), UInt8(min(255, b << 3)))
        }
        // 预先标出与最近颜色相距超过三个量化级的色格。单色样片遇到其他色格就需要局部调色。
        let tolerance = colors.count == 1 ? 0 : 24
        let maxDistance = gifPaletteMode == .automatic ? tolerance * tolerance : Int.max
        var lookup = [UInt8?](repeating: nil, count: 32 * 32 * 32)
        colors.withUnsafeBufferPointer { palette in
            lookup.withUnsafeMutableBufferPointer { table in
                DispatchQueue.concurrentPerform(iterations: 32) { r in
                    let red = r << 3
                    for g in 0..<32 {
                        let green = g << 3
                        for b in 0..<32 {
                            let blue = b << 3
                            var best = 0
                            var bestDistance = Int.max
                            for colorIndex in 0..<palette.count {
                                let color = palette[colorIndex]
                                let dr = red - Int(color.0)
                                let dg = green - Int(color.1)
                                let db = blue - Int(color.2)
                                let distance = dr * dr + dg * dg + db * db
                                if distance < bestDistance {
                                    bestDistance = distance
                                    best = colorIndex
                                    if distance == 0 { break }
                                }
                            }
                            if bestDistance <= maxDistance {
                                table[(r << 10) | (g << 5) | b] = UInt8(best)
                            }
                        }
                    }
                }
            }
        }
        while colors.count < 256 { colors.append(colors.last ?? (0, 0, 0)) }
        return GIFPalette(colors: colors, lookup: lookup)
    }

    private static func colorRange(_ box: [GIFBin]) -> Int {
        guard let first = box.first else { return 0 }
        var minR = first.r, maxR = first.r, minG = first.g, maxG = first.g, minB = first.b, maxB = first.b
        for bin in box {
            minR = min(minR, bin.r); maxR = max(maxR, bin.r)
            minG = min(minG, bin.g); maxG = max(maxG, bin.g)
            minB = min(minB, bin.b); maxB = max(maxB, bin.b)
        }
        return max(maxR - minR, maxG - minG, maxB - minB)
    }

    private static func splitGIFBox(_ box: [GIFBin]) -> ([GIFBin], [GIFBin]) {
        guard let first = box.first else { return ([], []) }
        var minR = first.r, maxR = first.r, minG = first.g, maxG = first.g, minB = first.b, maxB = first.b
        for bin in box {
            minR = min(minR, bin.r); maxR = max(maxR, bin.r)
            minG = min(minG, bin.g); maxG = max(maxG, bin.g)
            minB = min(minB, bin.b); maxB = max(maxB, bin.b)
        }
        let rangeR = maxR - minR, rangeG = maxG - minG, rangeB = maxB - minB
        let sorted: [GIFBin]
        if rangeR >= rangeG && rangeR >= rangeB {
            sorted = box.sorted { $0.r < $1.r }
        } else if rangeG >= rangeB {
            sorted = box.sorted { $0.g < $1.g }
        } else {
            sorted = box.sorted { $0.b < $1.b }
        }
        let mid = max(1, sorted.count / 2)
        return (Array(sorted[..<mid]), Array(sorted[mid...]))
    }

    private static func indexedGIFImage(_ image: CGImage, palette: GIFPalette) throws -> CGImage? {
        guard let source = image.dataProvider?.data, let base = CFDataGetBytePtr(source) else {
            throw ShotError(tr("没有可用的视频画面。"))
        }
        let width = image.width
        let height = image.height
        let bpp = max(1, image.bitsPerPixel / 8)
        var indices = [UInt8](repeating: 0, count: width * height)
        var missingRows = [Bool](repeating: false, count: height)
        let little = image.bitmapInfo.contains(.byteOrder32Little) || image.alphaInfo == .premultipliedFirst
        let bytesPerRow = image.bytesPerRow
        palette.lookup.withUnsafeBufferPointer { lookup in
            indices.withUnsafeMutableBufferPointer { output in
                missingRows.withUnsafeMutableBufferPointer { missing in
                    DispatchQueue.concurrentPerform(iterations: height) { y in
                        let row = base + y * bytesPerRow
                        let dest = y * width
                        for x in 0..<width {
                            let p = row + x * bpp
                            let r = little ? p[2] : p[0]
                            let g = p[1]
                            let b = little ? p[0] : p[2]
                            let key = (Int(r) >> 3) << 10 | (Int(g) >> 3) << 5 | (Int(b) >> 3)
                            guard let index = lookup[key] else {
                                missing[y] = true
                                return
                            }
                            output[dest + x] = index
                        }
                    }
                }
            }
        }
        // 仅缺色的这一帧交给 ImageIO 生成局部调色板。
        if missingRows.contains(true) { return nil }
        var table = [UInt8](repeating: 0, count: 256 * 3)
        for (index, color) in palette.colors.enumerated() {
            table[index * 3] = color.0
            table[index * 3 + 1] = color.1
            table[index * 3 + 2] = color.2
        }
        guard let space = CGColorSpace(indexedBaseSpace: CGColorSpaceCreateDeviceRGB(), last: 255, colorTable: &table),
            let provider = CGDataProvider(data: Data(indices) as CFData),
            let indexed = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else {
            throw ShotError(tr("无法创建 GIF 文件。"))
        }
        return indexed
    }
}
