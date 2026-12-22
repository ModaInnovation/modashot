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
    @Published private(set) var recovering = false
    @Published private(set) var damaged = 0
    @Published var message = ""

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
    func markExported(_ clip: Clip) throws {
        guard let folder = clip.files.first?.deletingLastPathComponent(), leases[folder] != nil else { return }
        try Data().write(to: folder.appendingPathComponent("exported"), options: .atomic)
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
                if exported(folder) { continue }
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
            for folder in try folders() {
                for part in try parts(folder) {
                    let attributes = try manager.attributesOfItem(atPath: part.path)
                    total += (attributes[.size] as? NSNumber)?.int64Value ?? 0
                }
            }
            bytes = total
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
        var removed = Set<URL>()
        message = ""
        for folder in Array(leases.keys) where !protected.contains(folder) && exported(folder) {
            do {
                try remove(folder)
                removed.insert(folder)
            } catch { message = error.localizedDescription }
        }
        refreshSize()
        return removed
    }
}

struct RecordingStorageSettings: View {
    @ObservedObject var store = Studio.shared.recordings
    var embedded = false

    @ViewBuilder private var rows: some View {
        ModaSettingRow(tr("临时片段"), "film") {
            HStack(spacing: 10) {
                Text(store.bytes.formatted(.byteCount(style: .file, spellsOutZero: false).locale(ModaLocale.shared.locale)))
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(ModaTheme.quiet)
                Button(tr("清理已导出片段")) { Studio.shared.cleanRecordings() }
                    .buttonStyle(ActionStyle())
                    .disabled(store.recovering || store.bytes == 0)
            }
        }
        if store.damaged > 0 {
            ModaSettingsDivider()
            ModaSettingRow(tr("%ld 个片段无法读取", store.damaged), "exclamationmark.triangle") {
                Button(tr("在访达中查看缓存")) { NSWorkspace.shared.open(store.root) }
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
