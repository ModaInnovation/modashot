import AVFoundation
import CoreVideo
import Foundation
import ModaUpdate
import Testing
@testable import modaShot

@Suite("Recording update block", .serialized)
struct RecordingUpdateBlockTests {
    private static func makeTempRoot(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.resolvingSymlinksInPath()
    }

    private static func makeValidMP4(at url: URL) async throws {
        let width = 64
        let height = 64
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        #expect(writer.canAdd(input))
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<2 {
            var waited = 0
            while !input.isReadyForMoreMediaData && waited < 200 {
                try await Task.sleep(for: .milliseconds(5))
                waited += 1
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer
            )
            #expect(status == kCVReturnSuccess)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, frame == 0 ? 0x20 : 0xA0, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            #expect(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    @Test("markConsumed persists on disk, skips fresh recovery, stays readable, and cleans up safely")
    @MainActor func markConsumedPersistsAndSkipsRecovery() async throws {
        let root = try Self.makeTempRoot("consumed")
        let suite = "com.modashot.consumed.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        var owner: RecordingStore? = RecordingStore(root: root)
        var studio: Studio? = Studio(defaults: defaults, recordings: owner)

        let consumedFolder = try owner!.create(name: "consumed-clip", mode: .video, fps: 30)
        let consumedFile = consumedFolder.appendingPathComponent("000000.mp4")
        try await Self.makeValidMP4(at: consumedFile)
        let consumedClip = Clip(files: [consumedFile], mode: .video, fps: 30, name: "consumed-clip")
        studio!.completeRecording(folder: consumedFolder, clip: consumedClip, error: nil, cancelled: false, screen: nil)

        let unexportedFolder = try owner!.create(name: "unexported-clip", mode: .video, fps: 30)
        let unexportedFile = unexportedFolder.appendingPathComponent("000000.mp4")
        try await Self.makeValidMP4(at: unexportedFile)
        let unexportedClip = Clip(files: [unexportedFile], mode: .video, fps: 30, name: "unexported-clip")
        studio!.completeRecording(folder: unexportedFolder, clip: unexportedClip, error: nil, cancelled: false, screen: nil)

        studio!.markConsumed(consumedClip)

        #expect(FileManager.default.fileExists(atPath: consumedFolder.appendingPathComponent("consumed").path))
        #expect(FileManager.default.fileExists(atPath: consumedFile.path))
        try await MediaExport.validateVideo(consumedFile)
        #expect(owner?.unexportedCount == 1)
        #expect(owner?.cleanableCount == 1)
        #expect(owner?.cleanExported(excluding: [consumedFolder]).isEmpty == true)
        #expect(FileManager.default.fileExists(atPath: consumedFolder.path))

        // Release both studio and owner so flock leases are freed before simulating relaunch.
        studio = nil
        owner = nil
        do {
            let fresh = RecordingStore(root: root)
            let recovered = await fresh.recover()
            #expect(recovered.count == 1)
            #expect(recovered.first?.files.first?.deletingLastPathComponent().resolvingSymlinksInPath() == unexportedFolder.resolvingSymlinksInPath())

            let removed = fresh.cleanExported(excluding: [])
            // Compare parent (still on disk) and folder name because Foundation skips /private stripping on deleted paths.
            #expect(removed.count == 1)
            #expect(removed.first?.lastPathComponent == consumedFolder.lastPathComponent)
            #expect(removed.first?.deletingLastPathComponent().resolvingSymlinksInPath() == root.resolvingSymlinksInPath())
            #expect(!FileManager.default.fileExists(atPath: consumedFolder.path))
            #expect(FileManager.default.fileExists(atPath: unexportedFolder.path))
        }
    }

    @Test("Studio.updateBlocker allows persisted unsaved clips while still blocking active work")
    @MainActor func updateBlockerAllowsUnsavedButBlocksActiveWork() throws {
        let root = try Self.makeTempRoot("blocker")
        let suite = "com.modashot.blocker.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let store = RecordingStore(root: root)
        let studio = Studio(defaults: defaults, recordings: store)
        let center = UpdateCenter()
        studio.configureUpdateCenter(center)

        let folder = try store.create(name: "persisted", mode: .video, fps: 30)
        let file = folder.appendingPathComponent("000000.mp4")
        try Data("clip".utf8).write(to: file)
        let clip = Clip(files: [file], mode: .video, fps: 30, name: "persisted")
        studio.completeRecording(folder: folder, clip: clip, error: nil, cancelled: false, screen: nil)

        #expect(studio.hasUnsavedRecordings)
        #expect(studio.updateBlocker == nil)
        #expect(center.updateBlocker?() == nil)

        store.setRecoveringForTest(true)
        #expect(studio.updateBlocker != nil)
        store.setRecoveringForTest(false)
        #expect(studio.updateBlocker == nil)

        let rec = Recorder(
            .video, source: nil, options: RecordingOptions(.video, defaults: defaults),
            screen: nil, directory: folder, name: "active"
        ) { _, _ in }
        studio.setRecorderForTest(rec)
        #expect(studio.updateBlocker != nil)
        studio.setRecorderForTest(nil)
        #expect(studio.updateBlocker == nil)

        let transferKey = UUID()
        studio.transferring[transferKey] = file
        #expect(studio.updateBlocker != nil)
        studio.transferring[transferKey] = nil
        #expect(studio.updateBlocker == nil)
    }

    @Test("discardUnexportedRecordings removes only inactive unexported cache folders")
    @MainActor func discardUnexportedProtectsActiveAndExternalFolders() throws {
        let root = try Self.makeTempRoot("discard")
        let suite = "com.modashot.discard.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let store = RecordingStore(root: root)
        let otherStore = RecordingStore(root: root)
        let studio = Studio(defaults: defaults, recordings: store)

        let unexportedFolder = try store.create(name: "old", mode: .video, fps: 30)
        let unexportedFile = unexportedFolder.appendingPathComponent("000000.mp4")
        try Data("old".utf8).write(to: unexportedFile)
        let unexportedClip = Clip(files: [unexportedFile], mode: .video, fps: 30, name: "old")
        studio.completeRecording(folder: unexportedFolder, clip: unexportedClip, error: nil, cancelled: false, screen: nil)

        let transferringFolder = try store.create(name: "transferring", mode: .video, fps: 30)
        let transferringFile = transferringFolder.appendingPathComponent("000000.mp4")
        try Data("xfer".utf8).write(to: transferringFile)
        let transferringClip = Clip(files: [transferringFile], mode: .video, fps: 30, name: "transferring")
        studio.completeRecording(folder: transferringFolder, clip: transferringClip, error: nil, cancelled: false, screen: nil)
        let transferKey = UUID()
        studio.transferring[transferKey] = transferringFile

        // Attach the active recorder after completeRecording calls above (completeRecording resets recorder = nil).
        let activeFolder = try store.create(name: "active", mode: .video, fps: 30)
        try Data("active".utf8).write(to: activeFolder.appendingPathComponent("000000.mp4"))
        let rec = Recorder(
            .video, source: nil, options: RecordingOptions(.video, defaults: defaults),
            screen: nil, directory: activeFolder, name: "active"
        ) { _, _ in }
        studio.setRecorderForTest(rec)

        let externalFolder = try otherStore.create(name: "external", mode: .video, fps: 30)
        try Data("ext".utf8).write(to: externalFolder.appendingPathComponent("000000.mp4"))

        let removed = studio.discardUnexportedRecordings()
        #expect(removed == [unexportedFolder])
        #expect(!FileManager.default.fileExists(atPath: unexportedFolder.path))
        #expect(FileManager.default.fileExists(atPath: activeFolder.path))
        #expect(FileManager.default.fileExists(atPath: transferringFolder.path))
        #expect(FileManager.default.fileExists(atPath: externalFolder.path))
        #expect(studio.unexportedRecordings.count == 1)
        #expect(studio.unexportedRecordings.first?.name == "transferring")
        #expect(studio.history.count == 1)

        studio.setRecorderForTest(nil)
        studio.transferring[transferKey] = nil
    }

    @Test("ModaShotDiagnosticContributor reports privacy-safe recordingCache metrics")
    @MainActor func diagnosticContributorReportsRecordingCacheSafely() throws {
        let root = try Self.makeTempRoot("diag")
        let suite = "com.modashot.diag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let store = RecordingStore(root: root)
        let unexportedFolder = try store.create(name: "u", mode: .video, fps: 30)
        try Data(repeating: 1, count: 120).write(to: unexportedFolder.appendingPathComponent("000000.mp4"))

        let consumedFolder = try store.create(name: "c", mode: .video, fps: 30)
        let consumedFile = consumedFolder.appendingPathComponent("000000.mp4")
        try Data(repeating: 2, count: 80).write(to: consumedFile)
        try store.markConsumed(Clip(files: [consumedFile], mode: .video, fps: 30, name: "c"))
        store.refreshSize()

        let settings = ScreenshotSettings(defaults: defaults)
        let keys = GlobalKeys(defaults: defaults)
        let studio = Studio(defaults: defaults, recordings: store)
        let contributor = ModaShotDiagnosticContributor(
            settings: settings,
            keys: keys,
            loginItem: studio.loginItem,
            recordings: store
        )
        let sections = contributor.diagnosticSections()
        #expect(sections.map(\.id) == ["permissions", "preferences"])
        for section in sections {
            #expect(section.sanitized(home: "/Users/alice").items.count == section.items.count)
        }
        let markdown = sections.map { $0.markdown(home: "/Users/alice") }.joined(separator: "\n")
        #expect(markdown.contains("recordingCache: 200B (unexported=1 / 120B, cleanable=1 / 80B, damaged=0)"))
        #expect(!markdown.contains(root.path))
        #expect(!markdown.contains(unexportedFolder.lastPathComponent))
        #expect(!markdown.contains(consumedFolder.lastPathComponent))
    }

    @Test("Recording storage strings exist in both English and Chinese catalogs")
    func localizationCoverage() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let enURL = repo.appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let zhURL = repo.appendingPathComponent("Resources/zh-Hans.lproj/Localizable.strings")
        let en = try #require(NSDictionary(contentsOf: enURL) as? [String: String])
        let zh = try #require(NSDictionary(contentsOf: zhURL) as? [String: String])

        let keys = [
            "已处理 %ld 个可清理",
            "未导出录制",
            "可在「最近捕捉」中重新打开导出。",
            "无",
            "%ld 个 · %@",
            "查看",
            "清空未导出…",
            "清空未导出的录制缓存？",
            "将删除 %ld 个未导出的本地录制片段（%@），此操作无法撤销。正在录制或导出中的片段不会被删除。",
            "清空",
            "缓存文件夹",
        ]
        for key in keys {
            let enValue = try #require(en[key], "Missing en translation for \(key)")
            let zhValue = try #require(zh[key], "Missing zh-Hans translation for \(key)")
            #expect(!enValue.isEmpty)
            #expect(!zhValue.isEmpty)
            #expect(enValue != key, "Untranslated en value for \(key)")
        }
    }
}
