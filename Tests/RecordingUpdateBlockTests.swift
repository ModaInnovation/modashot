import AVFoundation
import CoreVideo
import Foundation
import ModaUpdate
import Testing
@testable import modaShot

@Suite("Recording update block", .serialized)
struct RecordingUpdateBlockTests {
    // Deliberately return the unresolved temporary URL (e.g. /var/...) so tests exercise RecordingStore canonicalization.
    private static func makeTempRoot(_ prefix: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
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
            #expect(recovered.first?.files.first?.deletingLastPathComponent() == unexportedFolder)

            let removed = fresh.cleanExported(excluding: [])
            #expect(removed == [consumedFolder])
            #expect(!FileManager.default.fileExists(atPath: consumedFolder.path))
            #expect(FileManager.default.fileExists(atPath: unexportedFolder.path))
        }
    }

    @Test("Canonicalization handles symlinked roots while rejecting symlink escapes inside Recordings")
    @MainActor func symlinkedRootAndSymlinkEscapeRejection() async throws {
        let base = try Self.makeTempRoot("symlink")
        let fm = FileManager.default
        let realRoot = base.appendingPathComponent("real", isDirectory: true)
        let symlinkRoot = base.appendingPathComponent("link", isDirectory: true)
        let outsideDir = base.appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        let outsideMP4 = base.appendingPathComponent("outside.mp4")
        defer { try? fm.removeItem(at: base) }

        try fm.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlinkRoot, withDestinationURL: realRoot)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideDirMP4 = outsideDir.appendingPathComponent("000000.mp4")
        try await Self.makeValidMP4(at: outsideDirMP4)
        try Data("{\"name\":\"outside\",\"gif\":false,\"fps\":30}".utf8)
            .write(to: outsideDir.appendingPathComponent("clip.json"))
        try await Self.makeValidMP4(at: outsideMP4)

        // (a) Unresolved symlinked root + trailing-slash-free URL matching
        var store: RecordingStore? = RecordingStore(root: symlinkRoot)
        let createdFolder = try store!.create(name: "via-link", mode: .video, fps: 30)
        let realCreatedFolder = realRoot.appendingPathComponent(createdFolder.lastPathComponent, isDirectory: true)
        let unresolvedFile = symlinkRoot
            .appendingPathComponent(createdFolder.lastPathComponent, isDirectory: true)
            .appendingPathComponent("000000.mp4")
        try await Self.makeValidMP4(at: unresolvedFile)
        let clipViaLink = Clip(files: [unresolvedFile], mode: .video, fps: 30, name: "via-link")

        try store!.markConsumed(clipViaLink)
        #expect(fm.fileExists(atPath: realCreatedFolder.appendingPathComponent("consumed").path))

        let noTrailingSlash = URL(fileURLWithPath: symlinkRoot.appendingPathComponent(createdFolder.lastPathComponent).path, isDirectory: false)
        #expect(store!.cleanExported(excluding: [noTrailingSlash]).isEmpty)
        #expect(fm.fileExists(atPath: realCreatedFolder.path))
        store = nil

        do {
            let fresh = RecordingStore(root: symlinkRoot)
            #expect(await fresh.recover().isEmpty)
            let removed = fresh.cleanExported(excluding: [])
            #expect(removed == [createdFolder])
            #expect(!fm.fileExists(atPath: realCreatedFolder.path))
        }

        // (b) Symlinked directory and symlinked .mp4 inside realRoot must be ignored and never modified/deleted.
        let escapeDirUUID = UUID().uuidString
        let escapeDirLink = realRoot.appendingPathComponent(escapeDirUUID, isDirectory: true)
        try fm.createSymbolicLink(at: escapeDirLink, withDestinationURL: outsideDir)

        let legitWithLinkedMP4 = realRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: legitWithLinkedMP4, withIntermediateDirectories: true)
        try Data("{\"name\":\"linked-mp4\",\"gif\":false,\"fps\":30}".utf8)
            .write(to: legitWithLinkedMP4.appendingPathComponent("clip.json"))
        let linkedMP4 = legitWithLinkedMP4.appendingPathComponent("000000.mp4")
        try fm.createSymbolicLink(at: linkedMP4, withDestinationURL: outsideMP4)

        let checker = RecordingStore(root: symlinkRoot)
        let recovered = await checker.recover()
        #expect(recovered.isEmpty)
        #expect(checker.bytes == 0)
        #expect(checker.unexportedCount == 0)

        let escapeClip = Clip(files: [escapeDirLink.appendingPathComponent("000000.mp4")], mode: .video, fps: 30, name: "escape")
        try checker.markExported(escapeClip)
        try checker.markConsumed(escapeClip)
        try checker.remove(escapeDirLink)
        _ = checker.cleanExported(excluding: [])
        _ = checker.discardUnexported(excluding: [])

        #expect(fm.fileExists(atPath: outsideDir.path))
        #expect(fm.fileExists(atPath: outsideDirMP4.path))
        #expect(!fm.fileExists(atPath: outsideDir.appendingPathComponent("exported").path))
        #expect(!fm.fileExists(atPath: outsideDir.appendingPathComponent("consumed").path))
        #expect(fm.fileExists(atPath: outsideMP4.path))
    }

    @Test("autoSaveRecording is protected from discard, clean, and history eviction while transferring")
    @MainActor func autoSaveRecordingProtectedFromDiscardCleanAndEviction() async throws {
        let base = try Self.makeTempRoot("autosave")
        let root = base.appendingPathComponent("cache", isDirectory: true)
        let exportDir = base.appendingPathComponent("exports", isDirectory: true)
        let suite = "com.modashot.autosave.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }

        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let store = RecordingStore(root: root)
        let studio = Studio(defaults: defaults, recordings: store)
        studio.settings.autoSaveRecordings = true
        studio.settings.folder = exportDir
        studio.settings.output.count = 1

        let clipFolder = try store.create(name: "auto-save-clip", mode: .video, fps: 30)
        let clipFile = clipFolder.appendingPathComponent("000000.mp4")
        try await Self.makeValidMP4(at: clipFile)
        let clip = Clip(files: [clipFile], mode: .video, fps: 30, name: "auto-save-clip")

        // Pre-build the second MP4 outside `store` so `store` only owns `clipFolder` during discard checks,
        // and no `await` yields the MainActor between starting auto-save and verifying protection.
        let newerTemplate = base.appendingPathComponent("newer.mp4")
        try await Self.makeValidMP4(at: newerTemplate)

        studio.completeRecording(folder: clipFolder, clip: clip, error: nil, cancelled: false, screen: nil)
        #expect(!studio.transferring.isEmpty)

        // 1) While still unexported, `transferring` must protect `clipFolder` from explicit discard.
        #expect(studio.discardUnexportedRecordings().isEmpty)
        #expect(FileManager.default.fileExists(atPath: clipFolder.path))

        // 2) Even after `markConsumed` (clearing `unsaved`), `transferring` must protect `clipFolder`
        //    from both `cleanRecordings()` and `remember(_:)` history eviction.
        studio.markConsumed(clip)
        studio.cleanRecordings()
        #expect(FileManager.default.fileExists(atPath: clipFolder.path))

        studio.settings.autoSaveRecordings = false
        let newerFolder = try store.create(name: "newer-clip", mode: .video, fps: 30)
        let newerFile = newerFolder.appendingPathComponent("000000.mp4")
        try FileManager.default.copyItem(at: newerTemplate, to: newerFile)
        let newerClip = Clip(files: [newerFile], mode: .video, fps: 30, name: "newer-clip")
        studio.completeRecording(folder: newerFolder, clip: newerClip, error: nil, cancelled: false, screen: nil)
        #expect(FileManager.default.fileExists(atPath: clipFolder.path))

        for _ in 0..<250 where !studio.transferring.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(studio.transferring.isEmpty)
        #expect(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent("auto-save-clip.mp4").path))
        #expect(FileManager.default.fileExists(atPath: clipFolder.appendingPathComponent("exported").path))

        studio.cleanRecordings()
        #expect(!FileManager.default.fileExists(atPath: clipFolder.path))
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
        #expect(studio.updateBlocker == tr("正在恢复录制缓存，请稍后再安装更新。"))
        #expect(studio.updateBlocker != tr("请先导出录制，再安装更新。"))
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

    @Test("discardUnexportedRecordings protects active, open, transferring, external, and recovering recordings")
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

        let openFolder = try store.create(name: "open-editor", mode: .video, fps: 30)
        let openFile = openFolder.appendingPathComponent("000000.mp4")
        try Data("open".utf8).write(to: openFile)
        let openClip = Clip(files: [openFile], mode: .video, fps: 30, name: "open-editor")
        studio.completeRecording(folder: openFolder, clip: openClip, error: nil, cancelled: false, screen: nil)
        let openWindow = MainWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        openWindow.clip = ClipModel(openClip)
        studio.setWindowsForTest([openWindow])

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

        // While recovering, clean/discard are strictly blocked.
        store.setRecoveringForTest(true)
        #expect(store.cleanExported(excluding: []).isEmpty)
        #expect(store.discardUnexported(excluding: []).isEmpty)
        #expect(studio.discardUnexportedRecordings().isEmpty)
        #expect(FileManager.default.fileExists(atPath: unexportedFolder.path))
        store.setRecoveringForTest(false)

        let removed = studio.discardUnexportedRecordings()
        #expect(removed == [unexportedFolder])
        #expect(!FileManager.default.fileExists(atPath: unexportedFolder.path))
        #expect(FileManager.default.fileExists(atPath: openFolder.path))
        #expect(FileManager.default.fileExists(atPath: activeFolder.path))
        #expect(FileManager.default.fileExists(atPath: transferringFolder.path))
        #expect(FileManager.default.fileExists(atPath: externalFolder.path))
        #expect(Set(studio.unexportedRecordings.map(\.name)) == ["open-editor", "transferring"])
        #expect(studio.history.count == 2)

        studio.setWindowsForTest([])
        let removedAfterClose = studio.discardUnexportedRecordings()
        #expect(removedAfterClose == [openFolder])
        #expect(!FileManager.default.fileExists(atPath: openFolder.path))
        #expect(studio.unexportedRecordings.map(\.name) == ["transferring"])

        studio.setRecorderForTest(nil)
        studio.transferring[transferKey] = nil
    }

    @Test("damaged folders are tracked by canonical key without double counting")
    @MainActor func damagedFoldersTrackedByCanonicalKey() async throws {
        let root = try Self.makeTempRoot("damaged")
        defer { try? FileManager.default.removeItem(at: root) }

        var owner: RecordingStore? = RecordingStore(root: root)
        let folder = try owner!.create(name: "corrupt", mode: .video, fps: 30)
        try Data("not-a-video".utf8).write(to: folder.appendingPathComponent("000000.mp4"))
        owner = nil

        let fresh = RecordingStore(root: root)
        #expect(await fresh.recover().isEmpty)
        #expect(fresh.damaged == 1)
        #expect(await fresh.recover().isEmpty)
        #expect(fresh.damaged == 1)
        let removed = fresh.discardUnexported(excluding: [])
        #expect(removed.count == 1)
        #expect(fresh.damaged == 0)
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
            "将删除 1 个未导出的本地录制片段（%@），此操作无法撤销。正在录制、导出或已打开的录制窗口不会被删除。",
            "将删除 %ld 个未导出的本地录制片段（%@），此操作无法撤销。正在录制、导出或已打开的录制窗口不会被删除。",
            "正在恢复录制缓存，请稍后再安装更新。",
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
