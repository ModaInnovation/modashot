import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import ModaDiagnostics
import Testing
import UniformTypeIdentifiers
@testable import modaShot

@Suite("PR4 throughput and memory", .serialized)
struct PR4ThroughputMemoryTests {
    private let colors = [
        CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 1, blue: 0, alpha: 1),
        CGColor(red: 0, green: 0, blue: 1, alpha: 1),
    ]

    @Test("持续变化的窗口录成 GIF 后，结尾仍能看到后半段的画面")
    @MainActor func gifRecordingKeepsLateFrames() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = NSApplication.shared
        let panel = NSPanel(
            contentRect: NSRect(x: 40, y: 50, width: 320, height: 160),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.backgroundColor = .black
        panel.orderBack(nil)
        defer { panel.close() }
        _ = try await WindowFixtureSnapshot([panel])
        let source = try await Smoke.ownSource(panel)
        var options = RecordingOptions(.gif, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        options.cursor = false
        let segment = CaptureSegment(directory: folder)
        try await segment.begin(source: source, options: options)
        // 前半段持续变暗、变亮，超过编码器的初始缓冲后再切到白色。
        for step in 0..<14 {
            panel.backgroundColor = NSColor(srgbRed: CGFloat(step % 2) * 0.3, green: 0, blue: 0, alpha: 1)
            panel.display()
            try await Task.sleep(for: .milliseconds(90))
        }
        panel.backgroundColor = .white
        panel.display()
        try await Task.sleep(for: .milliseconds(600))
        let movie = try await segment.end()

        let clip = Clip(files: [movie], mode: .gif, fps: options.fps, name: "连续录制")
        let file = folder.appendingPathComponent("recording.gif")
        let info = try await CaptureSegment.VideoInfo(url: movie)
        #expect(try #require(info.frames) > 4)
        let lastFrame = try #require(info.lastFrame)
        #expect(lastFrame.seconds > 1 && lastFrame <= info.duration)
        try await MediaExport.export(clip, from: 0, to: info.duration.seconds, url: file) { _ in }
        let gif = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let count = CGImageSourceGetCount(gif)
        try #require(count > 1)
        func green(_ index: Int) throws -> CGFloat {
            let frame = try #require(CGImageSourceCreateImageAtIndex(gif, index, nil))
            let bitmap = NSBitmapImageRep(cgImage: frame)
            let color = try #require(bitmap.colorAt(x: frame.width / 4, y: frame.height / 2)?.usingColorSpace(.sRGB))
            return color.greenComponent
        }
        #expect(try green(0) < 0.25)
        #expect(try green(count - 1) > 0.75)
    }

    @Test("取帧容忍轻微迟到，已到达的新画面优先，裁剪范围外的帧不能提前出现")
    func gifTimingJitterAndTrim() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 96, height: 64)
        let jitter = folder.appendingPathComponent("jitter.mp4")
        // 每帧 50 个刻度，奇数帧迟到 2 个刻度（3.33 毫秒）。
        let ticks = (0..<48).map { $0 * 50 + ($0 % 2) * 2 }
        try await writeSampleMovie(to: jitter, fps: 600, frames: 2400, size: size, ticks: ticks, colors: colors)
        let timing = try await CaptureSegment.VideoInfo(url: jitter)
        #expect(timing.frames == 48)
        #expect(timing.lastFrame == CMTime(value: 2352, timescale: 600))
        let clip = Clip(files: [jitter], mode: .gif, fps: 12, name: "抖动")
        let url = folder.appendingPathComponent("jitter.gif")
        for mode in [MediaExport.GIFPaletteMode.automatic, .local] {
            try await MediaExport.$gifPaletteMode.withValue(mode) {
                try await MediaExport.export(clip, from: 0, to: 4, url: url) { _ in }
            }
            #expect(try gifChannels(url) == (0..<48).map { $0 % 3 })
        }

        // 第 2、3 帧分处半帧边界两侧。直接把取帧上限放宽半帧会吞掉第 2 帧。
        let drift = folder.appendingPathComponent("drift.mp4")
        try await writeSampleMovie(to: drift, fps: 600, frames: 350, size: size,
            ticks: [0, 76, 124, 176, 224, 276], colors: colors)
        let shifted = Clip(files: [drift], mode: .gif, fps: 12, name: "时移")
        try await MediaExport.export(shifted, from: 0, to: 1, url: url) { _ in }
        #expect(try gifChannels(url) == [0, 0, 1, 2, 0, 1, 2])

        // 各帧只多走几个刻度，累计偏移超过半帧时仍应逐帧可见。
        let slow = folder.appendingPathComponent("slow.mp4")
        try await writeSampleMovie(to: slow, fps: 600, frames: 500, size: size,
            ticks: (0..<10).map { $0 * 54 }, colors: colors)
        let continuous = Clip(files: [slow], mode: .gif, fps: 12, name: "连续变化")
        try await MediaExport.export(continuous, from: 0, to: 1, url: url) { _ in }
        #expect(try gifChannels(url) == (0..<10).map { $0 % 3 })

        // 从静止段中间开始裁剪，保留恢复运动后的帧，并在下一个片段前精确截止。
        let sparse = folder.appendingPathComponent("sparse.mp4")
        try await writeSampleMovie(to: sparse, fps: 600, frames: 1200, size: size,
            ticks: [0, 600, 650, 700, 750], colors: colors)
        let joined = Clip(files: [sparse, jitter], mode: .gif, fps: 12, name: "续录")
        try await MediaExport.export(joined, from: 0.4, to: 2, url: url) { _ in }
        let held = Array(repeating: 0, count: 8) + [1, 2, 0] + Array(repeating: 1, count: 8)
        #expect(try gifChannels(url) == held)
        try await MediaExport.export(joined, from: 1.75, to: 2.25, url: url) { _ in }
        #expect(try gifChannels(url) == [1, 1, 1, 0, 1, 2])
    }

    @Test("自动调色保留采样点之间的短暂动作")
    func gifTransientColors() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("burst.mp4")
        let expected = (0..<120).map { (37...45).contains($0) ? 1 + $0 % 2 : 0 }
        try await writeSampleMovie(to: movie, fps: 12, frames: 120, size: CGSize(width: 96, height: 64),
            colors: expected.map { colors[$0] })
        let clip = Clip(files: [movie], mode: .gif, fps: 12, name: "短暂动作", gifMaxEdge: 76)
        let url = folder.appendingPathComponent("burst.gif")
        let diagnostics = DiagnosticCenter(directoryURL: folder, appName: "modaShot")
        try await MediaExport.$gifPaletteMode.withValue(.automatic) {
            try await MediaExport.export(clip, from: 0, to: 10, url: url, diagnostics: diagnostics) { _ in }
        }
        #expect(try gifChannels(url) == expected)
        #expect(throws: ShotError.self) { try MediaExport.validateGIF(url, expectedFrames: 121) }
        let entry = try #require(diagnostics.recentEntries(category: "recording").last)
        #expect(entry.event == "gif_export" && entry.fields["outcome"] == "saved")
        #expect(entry.fields["frames"] == "120" && entry.fields["decodedFrames"] == "120")
        #expect(entry.fields["heldFrames"] == "0" && entry.fields["paletteFallbacks"] == "9")

        // 多次缩放仍超限时，只记录一次失败，原文件应完整保留。
        let saved = try Data(contentsOf: url)
        await #expect(throws: ShotError.self) {
            try await MediaExport.export(clip, from: 0, to: 10, url: url, byteLimit: 1, diagnostics: diagnostics) { _ in }
        }
        #expect(try Data(contentsOf: url) == saved)
        let entries = diagnostics.recentEntries(category: "recording")
        #expect(entries.count == 2 && entries.last?.fields["outcome"] == "failed")
        #expect(entries.last?.fields["frames"] == "0")
        let log = await diagnostics.recentLogsAsync()
        #expect(log.contains("gif_export") && !log.contains(clip.name) && !log.contains("burst"))
    }

    @Test("12 fps GIF export stays decodable and records palette comparison")
    func gifExportValidatesAndComparesPaletteModes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "modaShot-pr4-gif-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let movie = folder.appendingPathComponent("sample.mp4")
        try await writeSampleMovie(to: movie, fps: 12, frames: 24, size: CGSize(width: 640, height: 360))
        let clip = Clip(files: [movie], mode: .gif, fps: 12, name: "样片", gifMaxEdge: 960)
        let duration = try await AVURLAsset(url: movie).load(.duration).seconds
        #expect(duration > 1)

        let baselineURL = folder.appendingPathComponent("baseline.gif")
        let baselineStarted = ContinuousClock.now
        try await writeLegacyGIF(movie: movie, fps: 12, duration: duration, to: baselineURL)
        let baselineElapsed = baselineStarted.duration(to: .now)
        try MediaExport.validateGIF(baselineURL)
        let baselineBytes = try ExportSize.bytes(baselineURL)

        let localURL = folder.appendingPathComponent("local.gif")
        try await MediaExport.$gifPaletteMode.withValue(.local) {
            try await MediaExport.export(clip, from: 0, to: duration, url: localURL) { _ in }
        }
        try MediaExport.validateGIF(localURL)
        let localBytes = try ExportSize.bytes(localURL)

        let optimizedURL = folder.appendingPathComponent("optimized.gif")
        let optimizedStarted = ContinuousClock.now
        try await MediaExport.$gifPaletteMode.withValue(.automatic) {
            try await MediaExport.export(clip, from: 0, to: duration, url: optimizedURL) { _ in }
        }
        let optimizedElapsed = optimizedStarted.duration(to: .now)
        try MediaExport.validateGIF(optimizedURL)
        let optimizedFrames = try gifFrameCount(optimizedURL)
        let optimizedBytes = try ExportSize.bytes(optimizedURL)

        #expect(try gifFrameCount(baselineURL) == 24)
        #expect(optimizedFrames == 24)
        #expect(optimizedBytes > 0 && baselineBytes > 0 && localBytes > 0)
        print(
            """
            GIF 12fps 对照 优化前 \(baselineBytes) B / \(baselineElapsed)  \
            局部调色板 \(localBytes) B  优化后 \(optimizedBytes) B / \(optimizedElapsed)
            """
        )
    }

    @Test("低帧率和变帧率调色板采样沿用最近的有效帧，导出保留颜色和时长")
    func gifSparsePalette() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // 时间以输出帧为单位。步长 3 时第 1、2 帧先后到达，第 3 帧必须采到蓝色。
        for (count, ticks, step) in [(10, Array(0..<10), 1), (20, [0, 5, 10, 15], 2), (30, [0, 1, 2, 7, 24, 28], 3)] {
            let url = folder.appendingPathComponent("\(count).mp4")
            let gif = folder.appendingPathComponent("\(count).gif")
            let fps = 10
            let duration = Double(count) / Double(fps)
            let sourceFrames = (0..<count).map { index in ticks.lastIndex { $0 <= index } ?? 0 }
            let expected = sourceFrames.map { $0 % colors.count }
            try await writeSampleMovie(to: url, fps: fps, frames: count, size: CGSize(width: 96, height: 64),
                ticks: ticks, colors: colors)
            let asset = AVURLAsset(url: url)
            let range = CMTimeRange(start: .zero, duration: CMTime(value: CMTimeValue(count), timescale: 10))
            var indices = [Int]()
            var samples = [Int]()
            var previous: CGImage?
            try await MediaExport.forEachGIFFrame(asset: asset, range: range, fps: fps, count: count, scale: 1,
                sampleStep: step) { index, image, _ in
                if let last = indices.last, sourceFrames[last] == sourceFrames[index] {
                    #expect(image === previous)
                }
                previous = image
                indices.append(index)
                samples.append(try primaryChannel(image))
            }
            #expect(indices == (0..<count).filter { $0 % step == 0 || $0 == count - 1 })
            #expect(samples == indices.map { expected[$0] })
            let clip = Clip(files: [url], mode: .gif, fps: fps, name: "色块")
            try await MediaExport.$gifPaletteMode.withValue(step == 3 ? .global : .automatic) {
                try await MediaExport.export(clip, from: 0, to: duration, url: gif) { _ in }
            }
            let source = try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))
            var decoded = [Int]()
            var seconds = 0.0
            for index in 0..<CGImageSourceGetCount(source) {
                let frame = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
                decoded.append(try primaryChannel(frame))
                let info = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let props = info?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                seconds += try #require(props?[kCGImagePropertyGIFDelayTime] as? Double)
            }
            #expect(decoded == expected)
            #expect(abs(seconds - duration) < 0.001)
        }
    }

    @Test("History first-pass OCR stays within concurrency, skips indexed text, and leaves no residue after cancel")
    @MainActor func historySearchConcurrencyAndCancel() async throws {
        #expect(HistorySearch.ocrConcurrency >= 2 && HistorySearch.ocrConcurrency <= 3)
        #expect(HistorySearch.shouldScan(indexedText: nil, matched: false, needleEmpty: false))
        #expect(!HistorySearch.shouldScan(indexedText: HistoryItem.normalized("kept"), matched: false, needleEmpty: false))
        #expect(!HistorySearch.shouldScan(indexedText: nil, matched: true, needleEmpty: false))
        #expect(!HistorySearch.shouldScan(indexedText: nil, matched: false, needleEmpty: true))

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "modaShot-pr4-ocr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var jobs: [(UUID, PhotoEntry)] = []
        for index in 0..<6 {
            let image = try renderLabel("HIST-\(index)-OCR", width: 720, height: 180)
            let url = folder.appendingPathComponent("hist-\(index).png")
            try Artwork.write(image, to: url)
            let photo = PhotoEntry(name: "hist-\(index)", source: image, url: url, capture: true)
            jobs.append((UUID(), photo))
        }

        HistorySearch.resetDebugCounters()
        var indexed: [UUID: Data] = [:]
        await HistorySearch.recognize(jobs, generation: 1, isCurrent: { true }) { id, text in
            indexed[id] = text
        } onFailure: {}
        #expect(indexed.count == jobs.count)
        #expect(HistorySearch.debugPeakInFlight <= HistorySearch.ocrConcurrency)
        #expect(HistorySearch.debugPeakInFlight >= 1)
        #expect(HistorySearch.debugInFlight == 0)
        #expect(indexed.values.contains { String(decoding: $0, as: UTF8.self).contains("hist") || !$0.isEmpty })

        HistorySearch.resetDebugCounters()
        var applied = 0
        var current = true
        let task = Task { @MainActor in
            await HistorySearch.recognize(jobs, generation: 2, isCurrent: { current }) { _, _ in
                applied += 1
            } onFailure: {}
        }
        try await Task.sleep(for: .milliseconds(30))
        current = false
        task.cancel()
        await task.value
        try await Task.sleep(for: .milliseconds(80))
        #expect(HistorySearch.debugInFlight == 0)
        let leftover = applied
        try await Task.sleep(for: .milliseconds(120))
        #expect(applied == leftover)
    }

    @Test("Preview cards keep thumbnails and still copy or drag the full-resolution image")
    @MainActor func previewCardsDropFullRasterWithoutQualityLoss() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "modaShot-pr4-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "modaShot.pr4.preview.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        settings.dismissAfterAction = false

        var cards: [PreviewCard] = []
        for index in 0..<6 {
            let image = try patternedCapture(width: 1600, height: 1000, seed: index + 3)
            let url = folder.appendingPathComponent("card-\(index).png")
            try Artwork.write(image, to: url)
            let photo = PhotoEntry(name: "card-\(index)", source: image, url: url, capture: true)
            let card = PreviewCard(Recent(media: .image(photo)), image: image, settings: settings)
            #expect(card.sourceWidth == 1600 && card.sourceHeight == 1000)
            #expect(max(card.image.width, card.image.height) <= 480)
            #expect(card.releaseResidentRaster())
            #expect(!card.holdsFullRaster)
            cards.append(card)
        }
        #expect(cards.allSatisfy { !$0.holdsFullRaster })
        #expect(cards.reduce(0) { $0 + $1.residentFullPixels } == 0)

        let card = try #require(cards.last)
        let full = try card.fullResolutionImage()
        #expect(full.width == 1600 && full.height == 1000)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        card.action(copy: true, pasteboard: board)
        for _ in 0..<80 where card.working { try await Task.sleep(for: .milliseconds(25)) }
        let copied = try #require(board.data(forType: .png) ?? board.data(forType: .tiff))
        let copiedImage = try #require(NSBitmapImageRep(data: copied)?.cgImage)
        #expect(copiedImage.width == 1600 && copiedImage.height == 1000)

        let provider = card.dragProvider(in: folder)
        let dragged: CGImage = try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.png.identifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let url {
                    do { continuation.resume(returning: try Artwork.load(url)) }
                    catch { continuation.resume(throwing: error) }
                } else {
                    continuation.resume(throwing: ShotError("Missing dragged PNG"))
                }
            }
        }
        #expect(dragged.width == 1600 && dragged.height == 1000)
        for card in cards { card.close() }
    }

    @Test("Older pins degrade rasters after the resident limit and still reload full pixels")
    @MainActor func pinRasterDegradesAfterResidentLimit() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "modaShot-pr4-pin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var pins: [PinnedImage] = []
        for index in 0..<6 {
            let image = try patternedCapture(width: 1280, height: 800, seed: 20 + index)
            pins.append(PinnedImage(image: image))
        }
        #expect(PinnedImage.residentLimit == 4)
        for pin in pins.dropLast(PinnedImage.residentLimit) {
            pin.degradeRaster(directory: folder)
            #expect(pin.rasterDegraded)
            #expect(pin.residentFullPixels == 0)
            #expect(pin.image.width < 1280)
        }
        for pin in pins.suffix(PinnedImage.residentLimit) {
            #expect(!pin.rasterDegraded)
            #expect(pin.residentFullPixels == 1280 * 800)
        }
        let restored = try pins[0].fullResolutionImage()
        #expect(restored.width == 1280 && restored.height == 800)
        #expect(!pins[0].rasterDegraded)
    }
}

private func writeLegacyGIF(movie: URL, fps: Int, duration: Double, to url: URL) async throws {
    let asset = AVURLAsset(url: movie)
    let count = max(1, Int((duration * Double(fps)).rounded()))
    guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, count, nil),
        let track = try await asset.loadTracks(withMediaType: .video).first
    else { throw ShotError("无法创建对照 GIF。") }
    CGImageDestinationSetProperties(
        writer, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? ShotError("无法读取对照样片。") }
    let context = CIContext(options: [.cacheIntermediates: false])
    var next = output.copyNextSampleBuffer()
    var image: CGImage?
    for index in 0..<count {
        let time = Double(index) / Double(fps)
        var current: CMSampleBuffer?
        while let sample = next, sample.presentationTimeStamp.seconds <= time + 0.0005 || (current == nil && image == nil)
        {
            current = sample
            next = output.copyNextSampleBuffer()
        }
        if let pixel = current?.imageBuffer {
            let ci = CIImage(cvPixelBuffer: pixel)
            image = context.createCGImage(ci, from: ci.extent.integral)
        }
        guard let image else { throw ShotError("对照 GIF 没有画面。") }
        CGImageDestinationAddImage(
            writer, image, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)]] as CFDictionary)
    }
    guard CGImageDestinationFinalize(writer) else { throw ShotError("对照 GIF 写入失败。") }
}

private func gifFrameCount(_ url: URL) throws -> Int {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
        throw ShotError("GIF 无法打开。")
    }
    #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil)
    return CGImageSourceGetCount(source)
}

private func gifChannels(_ url: URL) throws -> [Int] {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    return try (0..<CGImageSourceGetCount(source)).map { index in
        let frame = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
        return try primaryChannel(frame)
    }
}

private func primaryChannel(_ image: CGImage) throws -> Int {
    let bitmap = NSBitmapImageRep(cgImage: image)
    let color = try #require(bitmap.colorAt(x: image.width / 2, y: image.height / 2)?.usingColorSpace(.sRGB))
    let channels = [color.redComponent, color.greenComponent, color.blueComponent]
    // H.264 和显示器色彩转换会改变分量值，检查主色及其与次强分量的差距。
    let index = try #require(channels.firstIndex(where: { $0 > 0.75 }))
    #expect(channels[index] - channels.sorted()[1] > 0.25)
    return index
}

private func writeSampleMovie(to url: URL, fps: Int, frames: Int, size: CGSize,
    ticks: [Int]? = nil, colors: [CGColor] = []) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(size.width),
        AVVideoHeightKey: Int(size.height),
    ])
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ])
    guard writer.canAdd(input) else { throw ShotError("无法创建样片。") }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? ShotError("无法创建样片。") }
    writer.startSession(atSourceTime: .zero)
    for (index, tick) in (ticks ?? Array(0..<frames)).enumerated() {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(4))
        }
        var pixel: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel
        else { throw ShotError("无法创建样片帧。") }
        CVPixelBufferLockBaseAddress(pixel, [])
        if let base = CVPixelBufferGetBaseAddress(pixel) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixel)
            let context = CGContext(
                data: base, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            context?.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.97, alpha: 1))
            context?.fill(CGRect(origin: .zero, size: size))
            for band in 0..<8 {
                let tone = CGFloat((band * 28 + index * 3) % 255) / 255
                context?.setFillColor(CGColor(red: tone, green: 0.35, blue: 1 - tone, alpha: 1))
                context?.fill(CGRect(x: 16, y: 16 + band * 18, width: 180, height: 14))
            }
            context?.setFillColor(CGColor(red: 0.12, green: 0.38, blue: 0.86, alpha: 1))
            context?.fill(CGRect(x: 24 + index * 6, y: 180, width: 160, height: 56))
            context?.setFillColor(CGColor(red: 0.18, green: 0.18, blue: 0.2, alpha: 1))
            context?.fill(CGRect(x: 24, y: 260, width: 280, height: 18))
            if !colors.isEmpty {
                context?.setFillColor(colors[index % colors.count])
                context?.fill(CGRect(origin: .zero, size: size))
            }
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        let time = CMTime(value: CMTimeValue(tick), timescale: CMTimeScale(fps))
        guard adaptor.append(pixel, withPresentationTime: time) else {
            throw writer.error ?? ShotError("无法写入样片帧。")
        }
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps)))
    await writer.finishWriting()
    if writer.status != .completed { throw writer.error ?? ShotError("样片写入失败。") }
}

private func patternedCapture(width: Int, height: Int, seed: Int) throws -> CGImage {
    let context = try #require(Artwork.bitmap(width, height, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)))
    context.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: CGFloat((seed * 37) % 200) / 255, green: 0.28, blue: 0.62, alpha: 1))
    context.fill(CGRect(x: 40, y: 50, width: 280, height: 90))
    context.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.12, alpha: 1))
    context.fill(CGRect(x: 40, y: 180, width: 520, height: 24))
    return try #require(context.makeImage())
}

private func renderLabel(_ text: String, width: Int, height: Int) throws -> CGImage {
    let context = try #require(Artwork.bitmap(width, height))
    context.setFillColor(NSColor.white.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    (text as NSString).draw(
        at: CGPoint(x: 28, y: 64),
        withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 36, weight: .semibold),
            .foregroundColor: NSColor.black,
        ])
    NSGraphicsContext.restoreGraphicsState()
    return try #require(context.makeImage())
}
