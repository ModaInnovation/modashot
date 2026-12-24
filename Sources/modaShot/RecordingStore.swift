import AVFoundation
import Darwin
import ModaAppCore
import ModaDesign
import SwiftUI

// 每次录制一个独立目录。持有目录锁期间，其余进程跳过恢复和清理。
@MainActor
final class RecordingStore: ObservableObject {
    private struct Metadata: Codable {
        let name: String
        let gif: Bool
        let fps: Int
    }
    private final class Lease {
        let fd: Int32
        init?(_ folder: URL) {
            let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return nil
            }
            fd = descriptor
        }
        deinit { close(fd) }
    }
    nonisolated static let directory = URL.applicationSupportDirectory.appendingPathComponent("modaShot/Recordings", isDirectory: true)
    private let manager = FileManager.default
    let root: URL
    private var leases: [URL: Lease] = [:]
    @Published private(set) var bytes: Int64 = 0
    @Published private(set) var unexportedCount = 0
    @Published private(set) var unexportedBytes: Int64 = 0
    @Published private(set) var cleanableCount = 0
    @Published private(set) var cleanableBytes: Int64 = 0
    @Published private(set) var recovering = false
    @Published private(set) var damaged = 0
    @Published var message = ""

    func setRecoveringForTest(_ value: Bool) {
        recovering = value
    }

    init(root: URL = RecordingStore.directory) {
        self.root = root
    }
    nonisolated static func available(_ directory: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }
    nonisolated static func requireSpace(_ directory: URL) throws {
        if let free = available(directory), free < 128_000_000 { throw ShotError(tr("磁盘空间不足，录制已停止。")) }
    }
    func create(name: String, mode: Mode, fps: Int) throws -> URL {
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.requireSpace(root)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            guard let lease = Lease(folder) else { throw ShotError(tr("无法创建录制缓存。")) }
            let metadata = Metadata(name: name, gif: mode == .gif, fps: fps)
            try JSONEncoder().encode(metadata).write(to: folder.appendingPathComponent("clip.json"), options: .atomic)
            leases[folder] = lease
            return folder
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }
    private func folders() throws -> [URL] {
        guard manager.fileExists(atPath: root.path) else { return [] }
        return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            .filter { url in
                guard UUID(uuidString: url.lastPathComponent) != nil,
                    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
                return values.isDirectory == true && values.isSymbolicLink != true
            }
    }
    private func parts(_ folder: URL) throws -> [URL] {
        try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter { file in
                let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return file.pathExtension == "mp4" && attrs?.isRegularFile == true && attrs?.isSymbolicLink != true
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func exported(_ folder: URL) -> Bool {
        manager.fileExists(atPath: folder.appendingPathComponent("exported").path)
    }
    private func consumed(_ folder: URL) -> Bool {
        manager.fileExists(atPath: folder.appendingPathComponent("consumed").path)
    }
    private func isSettled(_ folder: URL) -> Bool {
        exported(folder) || consumed(folder)
    }
    func markExported(_ clip: Clip) throws {
        guard let folder = clip.files.first?.deletingLastPathComponent(), leases[folder] != nil else { return }
        try Data().write(to: folder.appendingPathComponent("exported"), options: .atomic)
        refreshSize()
    }
    func markConsumed(_ clip: Clip) throws {
        guard let folder = clip.files.first?.deletingLastPathComponent(), leases[folder] != nil else { return }
        try Data().write(to: folder.appendingPathComponent("consumed"), options: .atomic)
        refreshSize()
    }
    func recover() async -> [Clip] {
        guard !recovering else { return [] }
        recovering = true
        defer {
            recovering = false
            refreshSize()
        }
        var clips: [Clip] = []
        do {
            for folder in try folders() {
                guard leases[folder] == nil, let lease = Lease(folder) else { continue }
                leases[folder] = lease
                if isSettled(folder) { continue }
                do {
                    let info = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: folder.appendingPathComponent("clip.json")))
                    guard (1...120).contains(info.fps) else { throw ShotError(tr("录制片段无法读取。")) }
                    let candidates = try parts(folder)
                    if candidates.isEmpty {
                        try removeEmpty(folder)
                        continue
                    }
                    var valid: [URL] = []
                    for part in candidates {
                        if (try? await MediaExport.validateVideo(part)) != nil { valid.append(part) }
                        else { damaged += 1 }
                    }
                    guard !valid.isEmpty else { continue }
                    clips.append(Clip(files: valid, mode: info.gif ? .gif : .video, fps: info.fps,
                        name: tr("已恢复 · %@", info.name)))
                } catch { damaged += 1 }
            }
        } catch { message = error.localizedDescription }
        return clips
    }
    func refreshSize() {
        do {
            var total: Int64 = 0
            var unexportedFolders = 0
            var unexportedSize: Int64 = 0
            var settledFolders = 0
            var settledSize: Int64 = 0
            for folder in try folders() {
                var folderBytes: Int64 = 0
                let clips = try parts(folder)
                for part in clips {
                    let attributes = try manager.attributesOfItem(atPath: part.path)
                    folderBytes += (attributes[.size] as? NSNumber)?.int64Value ?? 0
                }
                total += folderBytes
                if isSettled(folder) {
                    settledFolders += 1
                    settledSize += folderBytes
                } else if !clips.isEmpty {
                    unexportedFolders += 1
                    unexportedSize += folderBytes
                }
            }
            bytes = total
            unexportedCount = unexportedFolders
            unexportedBytes = unexportedSize
            cleanableCount = settledFolders
            cleanableBytes = settledSize
        } catch { message = error.localizedDescription }
    }
    func removeEmpty(_ folder: URL) throws {
        let files = try manager.contentsOfDirectory(atPath: folder.path)
        if files.allSatisfy({ $0 == "clip.json" }) { try remove(folder) }
    }
    func remove(_ folder: URL) throws {
        guard leases[folder] != nil else { return }
        try manager.removeItem(at: folder)
        leases[folder] = nil
    }
    func cleanExported(excluding protected: Set<URL>) -> Set<URL> {
        let protectedNormalized = Set(protected.map { $0.resolvingSymlinksInPath() })
        var removed = Set<URL>()
        message = ""
        for folder in Array(leases.keys) where !protectedNormalized.contains(folder.resolvingSymlinksInPath()) && isSettled(folder) {
            do {
                try remove(folder)
                removed.insert(folder)
            } catch { message = error.localizedDescription }
        }
        refreshSize()
        return removed
    }
    func unexportedFolders(excluding protected: Set<URL>) -> Set<URL> {
        let protectedNormalized = Set(protected.map { $0.resolvingSymlinksInPath() })
        return Set(leases.keys.filter { !protectedNormalized.contains($0.resolvingSymlinksInPath()) && !isSettled($0) })
    }
    func discardUnexported(excluding protected: Set<URL>) -> Set<URL> {
        let protectedNormalized = Set(protected.map { $0.resolvingSymlinksInPath() })
        var removed = Set<URL>()
        message = ""
        for folder in Array(leases.keys) where !protectedNormalized.contains(folder.resolvingSymlinksInPath()) && !isSettled(folder) {
            do {
                try remove(folder)
                removed.insert(folder)
            } catch { message = error.localizedDescription }
        }
        refreshSize()
        if unexportedCount == 0 { damaged = 0 }
        return removed
    }
    func openInFinder() {
        try? manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(root)
    }
}

struct RecordingStorageSettings: View {
    @ObservedObject var store = Studio.shared.recordings
    @ObservedObject var studio = Studio.shared
    var embedded = false
    @ViewState private var confirmingDiscard = false

    private func formattedBytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .file, spellsOutZero: false).locale(ModaLocale.shared.locale))
    }

    @ViewBuilder private var rows: some View {
        ModaSettingRow(
            tr("临时片段"),
            "film",
            detail: store.cleanableCount > 0 ? tr("已处理 %ld 个可清理", store.cleanableCount) : nil
        ) {
            HStack(spacing: 10) {
                Text(formattedBytes(store.bytes))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(ModaTheme.quiet)
                Button(tr("清理已导出片段")) { studio.cleanRecordings() }
                    .buttonStyle(ActionStyle())
                    .disabled(store.recovering || store.cleanableCount == 0)
            }
        }
        ModaSettingsDivider()
        ModaSettingRow(
            tr("未导出录制"),
            "tray.full",
            detail: store.unexportedCount > 0 ? tr("可在「最近捕捉」中重新打开导出。") : nil
        ) {
            HStack(spacing: 8) {
                Text(store.unexportedCount == 0 ? tr("无") : tr("%ld 个 · %@", store.unexportedCount, formattedBytes(store.unexportedBytes)))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(ModaTheme.quiet)
                if !studio.unexportedRecordings.isEmpty {
                    Menu(tr("查看")) {
                        ForEach(studio.unexportedRecordings, id: \.id) { entry in
                            Button(entry.name) { studio.reopen(entry) }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                Button(tr("清空未导出…")) { confirmingDiscard = true }
                    .buttonStyle(ActionStyle(destructive: true))
                    .disabled(store.recovering || store.unexportedCount == 0)
            }
        }
        .alert(tr("清空未导出的录制缓存？"), isPresented: $confirmingDiscard) {
            Button(tr("取消"), role: .cancel) {}
            Button(tr("清空"), role: .destructive) { _ = studio.discardUnexportedRecordings() }
        } message: {
            Text(tr("将删除 %ld 个未导出的本地录制片段（%@），此操作无法撤销。正在录制或导出中的片段不会被删除。", store.unexportedCount, formattedBytes(store.unexportedBytes)))
        }
        ModaSettingsDivider()
        ModaSettingRow(tr("缓存文件夹"), "folder") {
            Button(tr("在访达中查看缓存")) { store.openInFinder() }
                .buttonStyle(ActionStyle())
        }
        if store.damaged > 0 {
            ModaSettingsDivider()
            ModaSettingRow(tr("%ld 个片段无法读取", store.damaged), "exclamationmark.triangle") {
                Button(tr("在访达中查看缓存")) { store.openInFinder() }
                    .buttonStyle(ActionStyle())
            }
        }
        if !store.message.isEmpty {
            Text(store.message)
                .font(.system(size: 12))
                .foregroundStyle(ModaTheme.quiet)
                .padding(.leading, 35)
                .padding(.vertical, 8)
        }
    }

    var body: some View {
        Group {
            if embedded {
                VStack(spacing: 0) { rows }
            } else {
                ModaSettingsSection(tr("录制缓存"), subtitle: tr("后台安全保留未导出片段，按需清理已导出文件。")) {
                    rows
                }
            }
        }
        .onAppear { store.refreshSize() }
    }
}
