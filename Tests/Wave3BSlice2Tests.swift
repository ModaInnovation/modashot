import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreVideo
import Foundation
import ModaDiagnostics
import os
import ScreenCaptureKit
import Testing
@testable import modaShot

@Suite("Wave 3B Slice 2", .serialized)
struct Wave3BSlice2Tests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-w3b2-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func runtimeGitHubToken() -> String {
        ["gh", "p_", "A1b2C3d4", "E5f6G7h8", "I9j0K1l2", "M3n4O5p6", "Q7r8"].joined()
    }

    private static func runtimeOpenAIToken() -> String {
        ["sk", "-", "proj", "-", "A1b2C3d4E5f6G7h8I9j0K1"].joined()
    }

    private static func runtimePassword() -> String {
        ["My", "Str0ng", "Pass", "9876"].joined()
    }

    private static func samplePixel(_ image: CGImage, x: Int, y: Int) throws -> (Int, Int, Int, Int) {
        let data = try #require(image.dataProvider?.data as Data?)
        let offset = y * image.bytesPerRow + x * 4
        let isLittle = image.bitmapInfo.contains(.byteOrder32Little)
        switch (isLittle, image.alphaInfo) {
        case (true, .premultipliedFirst), (true, .first), (true, .noneSkipFirst):
            return (Int(data[offset + 2]), Int(data[offset + 1]), Int(data[offset]), Int(data[offset + 3]))
        case (false, .premultipliedFirst), (false, .first), (false, .noneSkipFirst):
            return (Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]), Int(data[offset]))
        default:
            return (Int(data[offset]), Int(data[offset + 1]), Int(data[offset + 2]), Int(data[offset + 3]))
        }
    }

    private static func renderMonospaceTextImage(lines: [String], width: Int = 1500, height: Int = 260) throws -> CGImage {
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(Artwork.bitmap(width, height, colorSpace: p3))
        ctx.setFillColor(try #require(CGColor(colorSpace: p3, components: [1, 1, 1, 1])))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = NSFont.monospacedSystemFont(ofSize: 30, weight: .semibold)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for (index, line) in lines.enumerated() {
            let y = CGFloat(height) - 84 - CGFloat(index) * 86
            (line as NSString).draw(at: CGPoint(x: 36, y: y), withAttributes: [
                .font: font,
                .foregroundColor: NSColor.black,
            ])
        }
        NSGraphicsContext.restoreGraphicsState()
        return try #require(ctx.makeImage())
    }

    private static func makeMP4(
        at url: URL,
        width: Int = 64,
        height: Int = 64,
        frameCount: Int = 15,
        fps: Int32 = 30,
        includeAudio: Bool = false,
        audioExtraFrames: Int = 0
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        #expect(writer.canAdd(videoInput))
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
            input.expectsMediaDataInRealTime = false
            #expect(writer.canAdd(input))
            writer.add(input)
            audioInput = input
        }

        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<frameCount {
            while !videoInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            #expect(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
            let pb = try #require(buffer)
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32((frame * 17) & 0xFF), CVPixelBufferGetBytesPerRow(pb) * height)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            #expect(adaptor.append(pb, withPresentationTime: CMTime(value: Int64(frame), timescale: fps)))
        }
        videoInput.markAsFinished()

        if let audioInput {
            let sampleRate = 48_000
            let samplesPerChunk = 1024
            let videoSeconds = Double(frameCount) / Double(fps)
            let totalSamples = Int(videoSeconds * Double(sampleRate)) + audioExtraFrames * samplesPerChunk
            var asbd = AudioStreamBasicDescription(
                mSampleRate: Double(sampleRate),
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var formatDesc: CMAudioFormatDescription?
            #expect(CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault, asbd: &asbd,
                layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                extensions: nil, formatDescriptionOut: &formatDesc) == noErr)
            let audioFormat = try #require(formatDesc)

            var offset = 0
            while offset < totalSamples {
                while !audioInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                let count = min(samplesPerChunk, totalSamples - offset)
                let byteCount = count * 2
                var blockBuffer: CMBlockBuffer?
                #expect(CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                    blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                    offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer) == noErr)
                let bb = try #require(blockBuffer)
                #expect(CMBlockBufferFillDataBytes(with: 0, blockBuffer: bb, offsetIntoDestination: 0, dataLength: byteCount) == noErr)
                var sampleBuffer: CMSampleBuffer?
                let pts = CMTime(value: Int64(offset), timescale: Int32(sampleRate))
                #expect(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: audioFormat,
                    sampleCount: count, presentationTimeStamp: pts, packetDescriptions: nil,
                    sampleBufferOut: &sampleBuffer) == noErr)
                if let sb = sampleBuffer { #expect(audioInput.append(sb)) }
                offset += count
            }
            audioInput.markAsFinished()
        }

        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    @MainActor static func checkTokenLevelSecretRedactionAndUndo() async throws {
        let ghToken = Self.runtimeGitHubToken()
        let oaiToken = Self.runtimeOpenAIToken()
        let password = Self.runtimePassword()
        let line1 = "SAFE_LEFT  \(ghToken)  SAFE_RIGHT"
        let line2 = "DB_PASSWORD=\(password)  KEEP"
        let image = try Self.renderMonospaceTextImage(lines: [line1, line2])
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)

        let rows = try await TextScan.readRows(image, codeMode: true)
        let flat = rows.flatMap { $0 }
        let boxes = SecretRedaction.detectBoxes(rows: rows, mode: .secrets, rules: "", bounds: bounds)
        #expect(boxes.count >= 2)

        if let firstLine = flat.first(where: { $0.text.contains("SAFE") && $0.text.contains(ghToken.prefix(4)) }) {
            let tokenBox = try #require(boxes.first(where: { abs($0.midY - firstLine.box.midY) < firstLine.box.height }))
            #expect(tokenBox.width < firstLine.box.width * 0.78)
            let editor = EditorModel(Artwork(image), name: "Secrets") { _ in }
            editor.applyRedactionBoxes(boxes, style: .solid, emptyMessage: "")
            let rendered = try editor.artwork.render()
            #expect(rendered.colorSpace?.name == CGColorSpace.displayP3)
            let centerPx = try Self.samplePixel(rendered, x: Int(tokenBox.midX), y: Int(tokenBox.midY))
            #expect(abs(centerPx.0 - 0x25) <= 12 && abs(centerPx.1 - 0x28) <= 12 && abs(centerPx.2 - 0x30) <= 12)
            let leftSampleX = max(1, Int(firstLine.box.minX + 8))
            let leftSampleY = min(rendered.height - 1, max(1, Int(firstLine.box.midY)))
            let leftPx = try Self.samplePixel(rendered, x: leftSampleX, y: leftSampleY)
            #expect(!(abs(leftPx.0 - 0x25) <= 6 && abs(leftPx.1 - 0x28) <= 6 && abs(leftPx.2 - 0x30) <= 6))

            let markCount = editor.edits.marks.count
            #expect(markCount == boxes.count)
            // Follow-up annotation after auto-redacting
            editor.put(Mark(tool: .rect, a: CGPoint(x: 10, y: 10), b: CGPoint(x: 80, y: 50), ink: Ink(.rect)))
            #expect(editor.edits.marks.count == markCount + 1)
            editor.undo()
            #expect(editor.edits.marks.count == markCount)
            editor.undo()
            #expect(editor.edits.marks.isEmpty)
            editor.undo(true)
            #expect(editor.edits.marks.count == markCount)
            // Honor explicit pixelate/blur styles while preserving Display P3
            for style in [RedactStyle.pixelate, .blur] {
                let styled = EditorModel(Artwork(image), name: "Styled") { _ in }
                styled.applyRedactionBoxes(boxes, style: style, emptyMessage: "")
                #expect(styled.edits.marks.allSatisfy { $0.ink.redact == style })
                #expect(try styled.artwork.render().colorSpace?.name == CGColorSpace.displayP3)
            }
            let toolbarEditor = EditorModel(Artwork(image), name: "ToolbarCheck") { _ in }
            let win = MainWindow(
                contentRect: CGRect(x: 0, y: 0, width: 960, height: 640),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.editor = toolbarEditor
            win.configureToolbar()
            let toolbar = try #require(win.toolbar)
            let scanItem = try #require(toolbar.items.first { $0.itemIdentifier == .scanText })
            let moreItem = try #require(toolbar.items.first { $0.itemIdentifier == .photoTools } as? NSMenuToolbarItem)
            #expect(!(scanItem is NSMenuToolbarItem) && scanItem.action != nil && scanItem.label == tr("识别文字"))
            let menuTitles = moreItem.menu.items.map(\.title)
            #expect(menuTitles.contains(tr("自动遮挡密钥")) && menuTitles.contains(tr("遮挡手机号与邮箱")))
        } else {
            Issue.record("Vision did not recognize expected synthetic secret line: \(flat.map(\.text))")
        }

        // Multi-token single line, cross-observation row split, and multi-line PEM block
        let multiLineText = "k1=\(oaiToken) k2=\(ghToken)"
        let multiBox = CGRect(x: 0, y: 0, width: 900, height: 30)
        let multiDetected = SecretRedaction.detectBoxes(
            rows: [[RecognizedLine(text: multiLineText, box: multiBox)]],
            mode: .secrets, rules: "", bounds: CGRect(x: 0, y: 0, width: 1000, height: 200))
        #expect(multiDetected.count == 2)
        #expect(multiDetected.allSatisfy { $0.width < multiBox.width * 0.7 })

        let splitRow = [
            RecognizedLine(text: "Bearer", box: CGRect(x: 10, y: 40, width: 70, height: 22)),
            RecognizedLine(text: "tok9X2aB7cD4eF8g", box: CGRect(x: 90, y: 40, width: 180, height: 22)),
        ]
        let splitDetected = SecretRedaction.detectBoxes(
            rows: [splitRow], mode: .secrets, rules: "", bounds: CGRect(x: 0, y: 0, width: 400, height: 100))
        #expect(splitDetected.count == 2)

        let pemBegin = ["-----BEGIN ", "RSA ", "PRIVATE KEY-----"].joined()
        let pemBody = ["MIIE", "FAKE", "BODY", "123456"].joined()
        let pemEnd = ["-----END ", "RSA ", "PRIVATE KEY-----"].joined()
        let pemRows = [
            [RecognizedLine(text: pemBegin, box: CGRect(x: 10, y: 10, width: 300, height: 20))],
            [RecognizedLine(text: pemBody, box: CGRect(x: 10, y: 34, width: 300, height: 20))],
            [RecognizedLine(text: pemEnd, box: CGRect(x: 10, y: 58, width: 300, height: 20))],
        ]
        let pemDetected = SecretRedaction.detectBoxes(
            rows: pemRows, mode: .secrets, rules: "", bounds: CGRect(x: 0, y: 0, width: 400, height: 120))
        #expect(pemDetected.count == 3)

        // PrivacyReview undo/redo & flattened styles preserving Display P3
        let suite = "com.modashot.w3b2.privacy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let review = PrivacyReview(image: image, scale: 1, settings: ScreenshotSettings(defaults: defaults), pasteboard: board)
        review.scanning = false
        review.addMask(CGRect(x: 20, y: 20, width: 120, height: 40))
        #expect(review.masks.count == 1 && review.canUndo && !review.canRedo)
        review.toggleMask(at: 0)
        #expect(!review.masks[0].enabled)
        review.undo()
        #expect(review.masks[0].enabled)
        review.undo()
        #expect(review.masks.isEmpty && !review.canUndo && review.canRedo)
        review.redo()
        #expect(review.masks.count == 1 && review.masks[0].enabled)
        for style in RedactStyle.allCases {
            let flatImg = try PrivacyMask.flattened(image, masks: review.masks, style: style)
            #expect(flatImg.colorSpace?.name == CGColorSpace.displayP3)
        }
    }

    @Test("Multi-segment export falls back from Passthrough to HighestQuality, watchdog tracks progress, and pause/resume aligns A/V")
    @MainActor func recordingExportFallbackWatchdogAndAlignment() async throws {
        let dir = try Self.makeTempDir("recording")
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(MediaExport.videoExportPresets(trimmed: false, segmentCount: 2, byteLimit: nil)
            == [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality])
        #expect(MediaExport.videoExportPresets(trimmed: true, segmentCount: 2, byteLimit: nil)
            == [AVAssetExportPresetHighestQuality])
        #expect(MediaExport.videoExportPresets(trimmed: false, segmentCount: 2, byteLimit: 5_000_000)
            == [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality, AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality])
        #expect(MediaExport.videoExportPresets(trimmed: false, segmentCount: 1, byteLimit: 5_000_000)
            == [AVAssetExportPresetHighestQuality, AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality])

        // Simulated Passthrough failure falls back cleanly and resets progress
        let tempFile = dir.appendingPathComponent("fallback.mp4")
        var attempts: [String] = []
        let progressLog = OSAllocatedUnfairLock(initialState: [Double]())
        try await MediaExport.exportVideoWithFallback(
            presets: [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality],
            temp: tempFile,
            byteLimit: nil,
            expectedDuration: 1.0,
            progress: { value in progressLog.withLock { $0.append(value) } },
            runPreset: { preset, output, report in
                attempts.append(preset)
                if preset == AVAssetExportPresetPassthrough {
                    try Data("partial".utf8).write(to: output)
                    throw ShotError("passthrough-failed")
                }
                report(1.0)
                try Data("valid".utf8).write(to: output)
            },
            validate: { _, _ in }
        )
        let progressValues = progressLog.withLock { $0 }
        #expect(attempts == [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality])
        #expect(progressValues.contains(0) && progressValues.last == 1.0)
        #expect(try Data(contentsOf: tempFile) == Data("valid".utf8))

        // Silent corrupt passthrough output also falls back
        attempts.removeAll()
        try await MediaExport.exportVideoWithFallback(
            presets: [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality],
            temp: tempFile,
            byteLimit: nil,
            expectedDuration: 1.0,
            progress: { _ in },
            runPreset: { preset, output, _ in
                attempts.append(preset)
                try Data(preset.utf8).write(to: output)
            },
            validate: { _, _ in throw ShotError("corrupt-passthrough") }
        )
        #expect(attempts == [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality])

        // CancellationError never retries
        attempts.removeAll()
        await #expect(throws: CancellationError.self) {
            try await MediaExport.exportVideoWithFallback(
                presets: [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality],
                temp: tempFile,
                byteLimit: nil,
                expectedDuration: 1.0,
                progress: { _ in },
                runPreset: { preset, _, _ in
                    attempts.append(preset)
                    throw CancellationError()
                }
            )
        }
        #expect(attempts == [AVAssetExportPresetPassthrough])

        // Real AVFoundation multi-segment export with mismatched segment sizes
        let segA = dir.appendingPathComponent("seg-a.mp4")
        let segB = dir.appendingPathComponent("seg-b.mp4")
        try await Self.makeMP4(at: segA, width: 64, height: 64, frameCount: 15, includeAudio: true, audioExtraFrames: 12)
        try await Self.makeMP4(at: segB, width: 96, height: 64, frameCount: 15, includeAudio: true, audioExtraFrames: 8)
        let multiClip = Clip(files: [segA, segB], mode: .video, fps: 30, name: "MultiSeg")
        let exported = dir.appendingPathComponent("multi-exported.mp4")
        try await MediaExport.export(multiClip, from: 0, to: 10, url: exported) { _ in }
        try await MediaExport.validateVideo(exported, expected: 1.0)
        let outAsset = AVURLAsset(url: exported)
        let outDuration = try await outAsset.load(.duration).seconds
        #expect(abs(outDuration - 1.0) < 0.15)
        #expect(try await !outAsset.loadTracks(withMediaType: .audio).isEmpty)

        // Pause/resume timestamp alignment math (overhang, pause gap, leading skew, delayed audio)
        let timing = try Clip.alignSegments([
            Clip.SegmentTiming(
                videoRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 2.0, preferredTimescale: 600)),
                audioRanges: [CMTimeRange(start: .zero, duration: CMTime(seconds: 2.4, preferredTimescale: 600))]),
            Clip.SegmentTiming(
                videoRange: CMTimeRange(start: CMTime(seconds: 0.2, preferredTimescale: 600), duration: CMTime(seconds: 1.5, preferredTimescale: 600)),
                audioRanges: [CMTimeRange(start: .zero, duration: CMTime(seconds: 2.0, preferredTimescale: 600))]),
            Clip.SegmentTiming(
                videoRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 1.0, preferredTimescale: 600)),
                audioRanges: [CMTimeRange(start: CMTime(seconds: 0.1, preferredTimescale: 600), duration: CMTime(seconds: 0.7, preferredTimescale: 600))]),
        ])
        #expect(abs(timing.totalDuration.seconds - 4.5) < 0.001)
        #expect(abs(timing.plans[0].audioPlacements[0].sourceRange.duration.seconds - 2.0) < 0.001)
        #expect(abs(timing.plans[1].videoInsertAt.seconds - 2.0) < 0.001)
        #expect(abs(timing.plans[1].audioPlacements[0].sourceRange.start.seconds - 0.2) < 0.001)
        #expect(abs(timing.plans[1].audioPlacements[0].insertAt.seconds - 2.0) < 0.001)
        #expect(abs(timing.plans[2].videoInsertAt.seconds - 3.5) < 0.001)
        #expect(abs(timing.plans[2].audioPlacements[0].insertAt.seconds - 3.6) < 0.001)

        // CaptureSegment progress-aware watchdog: growing file survives past stallTimeout; stalled file times out
        let tick = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let growing = CaptureSegment(
            directory: dir,
            stallTimeout: .milliseconds(120),
            maxTimeout: .seconds(2),
            pollInterval: .milliseconds(30),
            fileProgress: { _ in
                let next = tick.withLock { value -> UInt64 in
                    value += 1
                    return value
                }
                return CaptureSegment.FileProgress(size: next * 1024, modified: nil)
            }
        )
        let growingTask = Task { @MainActor in try await growing.end() }
        try await Task.sleep(for: .milliseconds(210))
        growing.completeForTest(.success(growing.url))
        #expect(try await growingTask.value == growing.url)

        let stalled = CaptureSegment(
            directory: dir,
            stallTimeout: .milliseconds(100),
            maxTimeout: .seconds(2),
            pollInterval: .milliseconds(25),
            fileProgress: { _ in CaptureSegment.FileProgress(size: 512, modified: nil) }
        )
        await #expect(throws: ShotError.self) { _ = try await stalled.end() }
    }

    @Test("RecordingPreview auto-close preserves unconsumed recovery state while manual close marks consumed")
    @MainActor func recordingPreviewAutoClosePreservesRecovery() async throws {
        let root = try Self.makeTempDir("preview-store")
        let suite = "com.modashot.w3b2.preview.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let screen = try #require(NSScreen.main)

        var store: RecordingStore? = RecordingStore(root: root)
        var studio: Studio? = Studio(defaults: defaults, recordings: store)
        studio!.settings.duration = 10

        let folder = try store!.create(name: "auto-close-clip", mode: .video, fps: 30)
        let file = folder.appendingPathComponent("000000.mp4")
        try await Self.makeMP4(at: file, frameCount: 6)
        let clip = Clip(files: [file], mode: .video, fps: 30, name: "auto-close-clip")
        studio!.completeRecording(folder: folder, clip: clip, error: nil, cancelled: false, screen: nil)

        let preview = RecordingPreview(entry: Recent(media: .recording(clip)), clip: clip, studio: studio!)
        preview.autoCloseDelay = .milliseconds(120)
        preview.show(screen, settings: studio!.settings)
        #expect(preview.panel != nil)
        for _ in 0..<80 where preview.panel != nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(preview.panel == nil)
        #expect(studio!.hasUnsavedRecordings)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("consumed").path))
        studio!.cleanRecordings()
        #expect(FileManager.default.fileExists(atPath: folder.path))

        // Relaunch simulation recovers the auto-closed clip
        studio = nil
        store = nil
        let relaunchedStore = RecordingStore(root: root)
        let recovered = await relaunchedStore.recover()
        #expect(recovered.count == 1)
        #expect(recovered.first?.files.first?.deletingLastPathComponent() == folder)

        // Manual close still marks consumed
        let relaunchedStudio = Studio(defaults: defaults, recordings: relaunchedStore)
        relaunchedStudio.completeRecording(folder: folder, clip: clip, error: nil, cancelled: false, screen: nil)
        let manualPreview = RecordingPreview(entry: Recent(media: .recording(clip)), clip: clip, studio: relaunchedStudio)
        manualPreview.show(screen, settings: relaunchedStudio.settings)
        manualPreview.dismissManually()
        #expect(manualPreview.panel == nil)
        #expect(!relaunchedStudio.hasUnsavedRecordings)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("consumed").path))
    }

    @Test("Sleep/wake and display-hotplug converge affected sessions without canceling frozen selection on app activation")
    @MainActor func sleepWakeAndDisplayConvergence() async throws {
        let root = try Self.makeTempDir("lifecycle")
        let tempRoot = root.appendingPathComponent("tmp", isDirectory: true)
        let suite = "com.modashot.w3b2.lifecycle.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let screen = try #require(NSScreen.main)
        let mainID = try #require(screen.displayID)
        let mainSnapshot = Studio.ScreenSnapshot(displayID: mainID, frame: screen.frame, scale: screen.backingScaleFactor)

        let store = RecordingStore(root: root.appendingPathComponent("rec", isDirectory: true))
        let studio = Studio(defaults: defaults, recordings: store)
        studio.screenLayout = Studio.currentScreenLayout()

        // 1. Focus/activation changes and beginConfigurationFlag must NOT cancel frozen selection
        let content = try await SCShareableContent.currentProcess
        let frozenSession = SelectionSession(
            mode: .shot, scope: .area, content: content, settings: studio.settings
        ) { picker, outcome in
            studio.finishSelection(picker, outcome) { Issue.record($0) }
        }
        let selectionPanel = SelectionPanel(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        selectionPanel.isReleasedWhenClosed = false
        defer { selectionPanel.close() }
        studio.setSelectionForTest(frozenSession)
        selectionPanel.resignKey()
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        studio.screensChanged()
        studio.handleDisplayReconfiguration(displayID: 999, flags: .beginConfigurationFlag, activeScreens: Studio.currentScreenSnapshots())
        #expect(studio.hasActiveSelection)

        // 2. willSleep converges selection, scroll, stops recorder non-cancelled, and clears transient state
        let scroll = ScrollCapture(.down)
        studio.setActiveScrollForTest(scroll, displayID: mainID)
        studio.discarded.keep(restore: {})
        studio.recall.keep(
            FrozenFrame(image: try #require(Artwork.bitmap(16, 16)?.makeImage()), size: CGSize(width: 16, height: 16)),
            region: CGRect(x: 0, y: 0, width: 16, height: 16), for: UUID())
        var recorderOutcome: (cancelled: Bool, called: Bool) = (true, false)
        let diagnostics = DiagnosticCenter(directoryURL: root, appName: "modaShot")
        let recFolder = try store.create(name: "sleep-rec", mode: .video, fps: 30)
        let rec = Recorder(
            .video, source: nil, options: RecordingOptions(.video, defaults: defaults),
            screen: screen, directory: recFolder, name: "sleep-rec", diagnostics: diagnostics
        ) { _, _ in recorderOutcome = (false, true) }
        rec.setStateForTest(.recording, seconds: 2)
        studio.setRecorderForTest(rec)

        studio.handleSystemWillSleep()
        #expect(!studio.hasActiveSelection)
        #expect(!studio.hasActiveScroll && scroll.cancelled && scroll.done)
        #expect(!studio.discarded.available && studio.recall.frame == nil)
        #expect(recorderOutcome.called && !recorderOutcome.cancelled)
        let stopped = try #require(diagnostics.recentEntries(category: "recording").last)
        #expect(stopped.event == "recording_finished" && stopped.fields["reason"] == "sleep")
        #expect(stopped.fields["elapsedMs"] == "2000")
        studio.setRecorderForTest(nil)

        // 3. Display disconnect closes orphan pins only on disconnected display and stops only matching recordings
        let pinImg = try #require(Artwork.bitmap(32, 32)?.makeImage())
        let keepPin = studio.showPin(pinImg, on: screen)
        let orphanPin = studio.showPin(pinImg, on: screen)
        orphanPin.updateDisplayID(88_888)
        defer { studio.closePins() }

        var disconnectedStopped = false
        let extSource = CaptureSource(
            filter: SCContentFilter(display: try #require(content.displays.first), excludingWindows: []),
            region: nil, displayID: 88_888)
        let taggedRec = Recorder(
            .video, source: extSource, options: RecordingOptions(.video, defaults: defaults),
            screen: nil, directory: recFolder, name: "ext-rec", diagnostics: diagnostics
        ) { _, _ in disconnectedStopped = true }
        taggedRec.setStateForTest(.recording, seconds: 1)
        studio.setRecorderForTest(taggedRec)

        studio.handleDisplayReconfiguration(displayID: 88_888, flags: .removeFlag, activeScreens: [mainSnapshot])
        #expect(orphanPin.panel == nil)
        #expect(keepPin.panel != nil)
        #expect(disconnectedStopped)
        #expect(diagnostics.recentEntries(category: "recording").last?.fields["reason"] == "displayRemoved")
        let log = await diagnostics.recentLogsAsync()
        #expect(!log.contains("sleep-rec") && !log.contains("ext-rec") && !log.contains(recFolder.path))
        studio.setRecorderForTest(nil)

        // 4. didWake cleans stale temp dirs/files while preserving current session, fresh files, unrelated dirs, symlinks, and transferring files
        let now = Date()
        let oldDate = now.addingTimeInterval(-8 * 3600)
        let staleDir = tempRoot.appendingPathComponent("modaShot-\(UUID().uuidString)", isDirectory: true)
        let freshDir = tempRoot.appendingPathComponent("modaShot-\(UUID().uuidString)", isDirectory: true)
        let unrelatedDir = tempRoot.appendingPathComponent("other-\(UUID().uuidString)", isDirectory: true)
        let outsideTarget = root.appendingPathComponent("outside-target", isDirectory: true)
        let symlinkDir = tempRoot.appendingPathComponent("modaShot-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        for d in [staleDir, freshDir, unrelatedDir, outsideTarget, studio.sessionURL] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: symlinkDir, withDestinationURL: outsideTarget)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleDir.path)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelatedDir.path)

        let staleTempFile = studio.sessionURL.appendingPathComponent(".modaShot-orphan.tmp")
        let freshTempFile = studio.sessionURL.appendingPathComponent(".modaShot-fresh.tmp")
        let xferTempFile = studio.sessionURL.appendingPathComponent(".modaShot-xfer.tmp")
        for f in [staleTempFile, freshTempFile, xferTempFile] {
            try Data("tmp".utf8).write(to: f)
        }
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTempFile.path)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: xferTempFile.path)
        let xferKey = UUID()
        studio.transferring[xferKey] = xferTempFile
        defer {
            studio.transferring[xferKey] = nil
            try? fm.removeItem(at: studio.sessionURL)
        }

        studio.handleSystemDidWake(activeScreens: [mainSnapshot], tempRoot: tempRoot, now: now, staleTempAge: 6 * 3600)
        #expect(!fm.fileExists(atPath: staleDir.path))
        #expect(fm.fileExists(atPath: freshDir.path))
        #expect(fm.fileExists(atPath: unrelatedDir.path))
        #expect(fm.fileExists(atPath: outsideTarget.path))
        #expect(fm.fileExists(atPath: studio.sessionURL.path))
        #expect(!fm.fileExists(atPath: staleTempFile.path))
        #expect(fm.fileExists(atPath: freshTempFile.path))
        #expect(fm.fileExists(atPath: xferTempFile.path))
    }

    @Test("EN/ZH/JA/HU catalogs cover Slice 2 keys without duplicates and ModaKit 0.9.0 is pinned")
    func localizationParityAndModaKitPin() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let required = ["自动遮挡密钥", "未识别到密钥或敏感令牌", "已遮挡 %ld 处敏感内容，请核对结果", "撤销", "重做"]
        for rel in [
            "Resources/en.lproj/Localizable.strings",
            "Resources/zh-Hans.lproj/Localizable.strings",
            "Resources/ja.lproj/Localizable.strings",
            "Resources/hu.lproj/Localizable.strings",
        ] {
            let url = root.appendingPathComponent(rel)
            let table = try #require(NSDictionary(contentsOf: url) as? [String: String])
            for key in required {
                let value = try #require(table[key], "Missing \(key) in \(rel)")
                #expect(!value.isEmpty)
            }
            let raw = try String(contentsOf: url, encoding: .utf8)
            var seen = Set<String>()
            var dups: [String] = []
            for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("\""), let sep = trimmed.range(of: "\" = \"") else { continue }
                let k = String(trimmed[trimmed.index(after: trimmed.startIndex)..<sep.lowerBound])
                if !seen.insert(k).inserted { dups.append(k) }
            }
            #expect(dups.isEmpty, "Duplicate keys in \(rel): \(dups)")
        }

        let pkg = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(pkg.contains(#"exact: "0.9.0""#))
        let resolved = try String(contentsOf: root.appendingPathComponent("Package.resolved"), encoding: .utf8)
        #expect(resolved.contains(#""version" : "0.9.0""#))
    }

    @Test("Blind review regressions: Unicode UTF-8/UTF-16 spans, maxTimeout race, empty screens, and crop+border round-trip")
    @MainActor func blindReviewRegressions() async throws {
        let ghToken = Self.runtimeGitHubToken()
        let oaiToken = Self.runtimeOpenAIToken()
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 200)

        // 1. Combining marks, variation selectors, decomposed Unicode, CJK + astral scalar, overlapping privacy/keyword/secret spans
        let combiningBearer = SecretRedaction.detectBoxes(
            rows: [[
                RecognizedLine(text: "Bearer", box: CGRect(x: 10, y: 10, width: 70, height: 22)),
                RecognizedLine(text: "\u{0301}tok9X2aB7cD4eF8g", box: CGRect(x: 90, y: 10, width: 180, height: 22)),
            ]],
            mode: .secrets, rules: "", bounds: bounds)
        #expect(combiningBearer.count <= 2)

        let variationSecret = SecretRedaction.detectBoxes(
            rows: [[
                RecognizedLine(text: "token:", box: CGRect(x: 10, y: 10, width: 70, height: 22)),
                RecognizedLine(text: "\u{FE0F}\(ghToken)", box: CGRect(x: 90, y: 10, width: 320, height: 22)),
            ]],
            mode: .secrets, rules: "", bounds: bounds)
        #expect(variationSecret.count == 1 && variationSecret[0].minX >= 86)

        let combiningPlain = SecretRedaction.detectBoxes(
            rows: [[
                RecognizedLine(text: "A", box: CGRect(x: 10, y: 10, width: 20, height: 22)),
                RecognizedLine(text: "\u{0308}B", box: CGRect(x: 36, y: 10, width: 24, height: 22)),
            ]],
            mode: .secrets, rules: "", bounds: bounds)
        #expect(combiningPlain.isEmpty)

        let decomposedEnv = SecretRedaction.detectBoxes(
            rows: [[
                RecognizedLine(text: "token=", box: CGRect(x: 10, y: 10, width: 70, height: 22)),
                RecognizedLine(text: "cafe\u{0301}", box: CGRect(x: 100, y: 10, width: 120, height: 22)),
            ]],
            mode: .secrets, rules: "", bounds: bounds)
        #expect(decomposedEnv.count == 1)
        #expect(decomposedEnv[0].minX <= 100 && decomposedEnv[0].maxX >= 220)

        let cjkText = "\u{4E2D}\u{6587}\u{524D}\u{7F00} \u{1F511} \(oaiToken) \u{5C3E}\u{90E8}"
        let cjkLine = RecognizedLine(text: cjkText, box: CGRect(x: 0, y: 10, width: 900, height: 30))
        let cjkBoxes = SecretRedaction.detectBoxes(rows: [[cjkLine]], mode: .secrets, rules: "", bounds: bounds)
        #expect(cjkBoxes.count == 1)
        #expect(cjkBoxes[0].width < cjkLine.box.width * 0.78 && cjkBoxes[0].minX > 100)

        let overlapText = "Authorization: Bearer \(ghToken) dev@example.com"
        let overlapRules = "Bearer\n\(ghToken.prefix(12))"
        let overlapBoxes = SecretRedaction.detectBoxes(
            rows: [[RecognizedLine(text: overlapText, box: CGRect(x: 0, y: 10, width: 900, height: 24))]],
            mode: .privacy, rules: overlapRules, bounds: bounds)
        #expect(overlapBoxes.count == 2)
        #expect(overlapBoxes[0].maxX <= overlapBoxes[1].minX || overlapBoxes[1].maxX <= overlapBoxes[0].minX)

        let decomp = "cafe\u{0301}"
        let eStart = decomp.utf16.index(decomp.utf16.startIndex, offsetBy: 3)
        let eEnd = decomp.utf16.index(eStart, offsetBy: 1)
        let subBox = RecognizedLine(text: decomp, box: CGRect(x: 0, y: 0, width: 100, height: 20))
            .boundingBox(for: eStart..<eEnd)
        #expect(abs(subBox.minX - 60) < 0.01 && abs(subBox.width - 20) < 0.01)

        // 2. CaptureSegment maxTimeout upper bound & completeForTest racing stallTimeout
        let dir = try Self.makeTempDir("w3b2-review")
        defer { try? FileManager.default.removeItem(at: dir) }
        let maxTick = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let bounded = CaptureSegment(
            directory: dir,
            stallTimeout: .milliseconds(120),
            maxTimeout: .milliseconds(220),
            pollInterval: .milliseconds(25),
            fileProgress: { _ in
                let next = maxTick.withLock { value -> UInt64 in
                    value += 1
                    return value
                }
                return CaptureSegment.FileProgress(size: next * 1024, modified: nil)
            }
        )
        await #expect(throws: ShotError.self) { _ = try await bounded.end() }

        let racing = CaptureSegment(
            directory: dir,
            stallTimeout: .milliseconds(120),
            maxTimeout: .seconds(1),
            pollInterval: .milliseconds(25),
            fileProgress: { _ in CaptureSegment.FileProgress(size: 1024, modified: nil) }
        )
        let raceTask = Task { @MainActor in try await racing.end() }
        try await Task.sleep(for: .milliseconds(50))
        racing.completeForTest(.success(racing.url))
        try await Task.sleep(for: .milliseconds(110))
        racing.completeForTest(.failure(ShotError("late-timeout")))
        #expect(try await raceTask.value == racing.url)

        // 3. convergeOrphanPins(activeScreens: []) preserves live pins & display change cancels pre-selection loading
        let suite = "com.modashot.w3b2.review.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let screen = try #require(NSScreen.main)
        let mainID = try #require(screen.displayID)
        let mainSnapshot = Studio.ScreenSnapshot(displayID: mainID, frame: screen.frame, scale: screen.backingScaleFactor)
        let studio = Studio(defaults: defaults)
        studio.screenLayout = [mainSnapshot.layoutKey]
        let pinImg = try #require(Artwork.bitmap(32, 32)?.makeImage())
        let livePin = studio.showPin(pinImg, on: screen)
        defer { studio.closePins() }
        #expect(studio.convergeOrphanPins(activeScreens: []) == 0)
        #expect(livePin.panel != nil && studio.pins.contains(where: { $0 === livePin }))

        let loadingTask = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        studio.setLoadingForTest(loadingTask)
        studio.handleDisplayReconfiguration(displayID: 88_888, flags: .removeFlag, activeScreens: [mainSnapshot])
        #expect(!studio.hasActiveLoading && loadingTask.isCancelled)

        // 4. EditorModel.applyRedactionBoxes under non-zero edits.crop + non-zero edits.border
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let canvasCtx = try #require(Artwork.bitmap(240, 160, colorSpace: p3))
        canvasCtx.setFillColor(try #require(CGColor(colorSpace: p3, components: [1, 1, 1, 1])))
        canvasCtx.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
        var artwork = Artwork(try #require(canvasCtx.makeImage()))
        artwork.edits.crop = CGRect(x: 40, y: 20, width: 140, height: 100)
        artwork.edits.border = BorderStyle(index: 1, margin: 30, radius: 12, shadow: 0)
        let cropEditor = EditorModel(artwork, name: "CropBorder") { _ in }
        cropEditor.applyRedactionBoxes(
            [CGRect(x: 50, y: 45, width: 60, height: 24), CGRect(x: 4, y: 4, width: 20, height: 16)],
            style: .solid, emptyMessage: "")
        #expect(cropEditor.edits.marks.count == 1)
        let mark = try #require(cropEditor.edits.marks.first)
        #expect(mark.a == CGPoint(x: 60, y: 35) && mark.b == CGPoint(x: 120, y: 59))
        let rendered = try cropEditor.artwork.render()
        #expect(rendered.colorSpace?.name == CGColorSpace.displayP3)
        let maskedPx = try Self.samplePixel(rendered, x: 80, y: 57)
        #expect(abs(maskedPx.0 - 0x25) <= 12 && abs(maskedPx.1 - 0x28) <= 12 && abs(maskedPx.2 - 0x30) <= 12)
        let clearPx = try Self.samplePixel(rendered, x: 35, y: 35)
        #expect(clearPx.0 > 240 && clearPx.1 > 240 && clearPx.2 > 240)
    }
}
