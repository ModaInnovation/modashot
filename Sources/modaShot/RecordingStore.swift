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
    private struct LeaseEntry {
        let url: URL
        let lease: Lease
    }
    nonisolated static let directory = URL.applicationSupportDirectory.appendingPathComponent("modaShot/Recordings", isDirectory: true)
    private let manager = FileManager.default
    let root: URL
    private let rootKey: String
    private var leases: [String: LeaseEntry] = [:]
    private var damagedFolderKeys = Set<String>()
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

    nonisolated static func canonicalURL(_ url: URL, isDirectory: Bool? = nil) -> URL {
        let standardized = url.standardizedFileURL
        let fm = FileManager.default
        var current = standardized
        var missing: [String] = []
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            missing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for (index, component) in missing.reversed().enumerated() {
            let isLast = index == missing.count - 1
            if isLast, let isDirectory {
                resolved.appendPathComponent(component, isDirectory: isDirectory)
            } else {
                resolved.appendPathComponent(component, isDirectory: true)
            }
        }
        if missing.isEmpty, let isDirectory {
            return URL(fileURLWithPath: resolved.path, isDirectory: isDirectory)
        }
        return resolved.standardizedFileURL
    }

    nonisolated static func folderKey(_ url: URL) -> String {
        var path = canonicalURL(url).path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private nonisolated static func lstatMode(_ url: URL) -> mode_t? {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & S_IFMT
    }

    private func isOwnedFolderURL(_ url: URL) -> Bool {
        Self.lstatMode(url) == S_IFDIR
            && Self.folderKey(url.deletingLastPathComponent()) == rootKey
    }

    init(root: URL = RecordingStore.directory) {
        let canonicalRoot = Self.canonicalURL(root, isDirectory: true)
        self.root = canonicalRoot
        self.rootKey = Self.folderKey(canonicalRoot)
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
            leases[Self.folderKey(folder)] = LeaseEntry(url: folder, lease: lease)
            return folder
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }
    private func folders() throws -> [URL] {
        guard manager.fileExists(atPath: root.path) else { return [] }
        return try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            .compactMap { url in
                guard UUID(uuidString: url.lastPathComponent) != nil,
                    Self.lstatMode(url) == S_IFDIR,
                    let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                    values.isDirectory == true && values.isSymbolicLink != true
                else { return nil }
                return root.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            }
    }
    private func parts(_ folder: URL) throws -> [URL] {
        try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .compactMap { file in
                let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard file.pathExtension == "mp4",
                    Self.lstatMode(file) == S_IFREG,
                    attrs?.isRegularFile == true && attrs?.isSymbolicLink != true
                else { return nil }
                return folder.appendingPathComponent(file.lastPathComponent, isDirectory: false)
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func exported(_ folder: URL) -> Bool {
        Self.lstatMode(folder.appendingPathComponent("exported")) == S_IFREG
    }
    private func consumed(_ folder: URL) -> Bool {
        Self.lstatMode(folder.appendingPathComponent("consumed")) == S_IFREG
    }
    private func isSettled(_ folder: URL) -> Bool {
        exported(folder) || consumed(folder)
    }
    func markExported(_ clip: Clip) throws {
        guard let rawFolder = clip.files.first?.deletingLastPathComponent(),
            isOwnedFolderURL(rawFolder),
            let entry = leases[Self.folderKey(rawFolder)]
        else { return }
        let marker = entry.url.appendingPathComponent("exported")
        guard Self.lstatMode(marker) != S_IFLNK else { return }
        try Data().write(to: marker, options: .atomic)
        refreshSize()
    }
    func markConsumed(_ clip: Clip) throws {
        guard let rawFolder = clip.files.first?.deletingLastPathComponent(),
            isOwnedFolderURL(rawFolder),
            let entry = leases[Self.folderKey(rawFolder)]
        else { return }
        let marker = entry.url.appendingPathComponent("consumed")
        guard Self.lstatMode(marker) != S_IFLNK else { return }
        try Data().write(to: marker, options: .atomic)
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
                let key = Self.folderKey(folder)
                guard leases[key] == nil, let lease = Lease(folder) else { continue }
                leases[key] = LeaseEntry(url: folder, lease: lease)
                if isSettled(folder) { continue }
                do {
                    let metadataURL = folder.appendingPathComponent("clip.json")
                    guard Self.lstatMode(metadataURL) == S_IFREG else {
                        throw ShotError(tr("录制片段无法读取。"))
                    }
                    let info = try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: metadataURL))
                    guard (1...120).contains(info.fps) else { throw ShotError(tr("录制片段无法读取。")) }
                    let candidates = try parts(folder)
                    if candidates.isEmpty {
                        try removeEmpty(folder)
                        continue
                    }
                    var valid: [URL] = []
                    for part in candidates {
                        if (try? await MediaExport.validateVideo(part)) != nil { valid.append(part) }
                        else {
                            damagedFolderKeys.insert(key)
                            damaged = damagedFolderKeys.count
                        }
                    }
                    guard !valid.isEmpty else { continue }
                    clips.append(Clip(files: valid, mode: info.gif ? .gif : .video, fps: info.fps,
                        name: tr("已恢复 · %@", info.name)))
                } catch {
                    damagedFolderKeys.insert(key)
                    damaged = damagedFolderKeys.count
                }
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
            var existingKeys = Set<String>()
            for folder in try folders() {
                existingKeys.insert(Self.folderKey(folder))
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
            damagedFolderKeys.formIntersection(existingKeys)
            damaged = damagedFolderKeys.count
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
        let key = Self.folderKey(folder)
        guard isOwnedFolderURL(folder), let entry = leases[key] else { return }
        try manager.removeItem(at: entry.url)
        leases[key] = nil
        damagedFolderKeys.remove(key)
        damaged = damagedFolderKeys.count
    }
    func cleanExported(excluding protected: Set<URL>) -> Set<URL> {
        guard !recovering else { return [] }
        let protectedKeys = Set(protected.map(Self.folderKey))
        var removed = Set<URL>()
        message = ""
        for (key, entry) in Array(leases) where !protectedKeys.contains(key) && isSettled(entry.url) {
            do {
                try remove(entry.url)
                removed.insert(entry.url)
            } catch { message = error.localizedDescription }
        }
        refreshSize()
        return removed
    }
    func unexportedFolders(excluding protected: Set<URL>) -> Set<URL> {
        guard !recovering else { return [] }
        let protectedKeys = Set(protected.map(Self.folderKey))
        return Set(leases.compactMap { key, entry in
            (!protectedKeys.contains(key) && !isSettled(entry.url)) ? entry.url : nil
        })
    }
    func discardUnexported(excluding protected: Set<URL>) -> Set<URL> {
        guard !recovering else { return [] }
        let protectedKeys = Set(protected.map(Self.folderKey))
        var removed = Set<URL>()
        message = ""
        for (key, entry) in Array(leases) where !protectedKeys.contains(key) && !isSettled(entry.url) {
            do {
                try remove(entry.url)
                removed.insert(entry.url)
            } catch { message = error.localizedDescription }
        }
        refreshSize()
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

    private var discardMessage: String {
        let size = formattedBytes(store.unexportedBytes)
        if store.unexportedCount == 1 {
            return tr("将删除 1 个未导出的本地录制片段（%@），此操作无法撤销。正在录制、导出或已打开的录制窗口不会被删除。", size)
        }
        return tr("将删除 %ld 个未导出的本地录制片段（%@），此操作无法撤销。正在录制、导出或已打开的录制窗口不会被删除。", store.unexportedCount, size)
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
            detail: !studio.unexportedRecordings.isEmpty ? tr("可在「最近捕捉」中重新打开导出。") : nil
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
            Text(discardMessage)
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
