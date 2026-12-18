import AppKit
import Combine

struct DraftLimits: Codable, Equatable {
    var days = 0
    var megabytes = 256
    var bytes: Int { min(1024, max(0, megabytes)) * 1_048_576 }
    var lifetime: TimeInterval { Double(min(30, max(0, days))) * 86400 }
}

struct EditDraft: Codable {
    let photo: SavedShot
    let edits: Edits

    var isValid: Bool {
        let size = photo.size
        let bounds = CGRect(origin: .zero, size: size)
        return size.width > 0 && size.height > 0 && !edits.crop.isEmpty && bounds.contains(edits.crop)
            && BorderStyle.themes.indices.contains(edits.border.index) && (edits.annotationUnit ?? 1) > 0
            && edits.marks.allSatisfy { $0.ink.width > 0 && $0.ink.fontSize > 0 }
    }
}

// 会话原图只读，首次保存用硬链接。后续编辑只原子替换标注，历史目录始终独立。
actor DraftStorage {
    let directory: URL
    private let manager = FileManager.default
    private var index: [UUID: SavedShot] = [:]
    private var loaded = false

    init(directory: URL) { self.directory = directory }

    private func file(_ id: UUID, _ ext: String) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
    }
    private func remove(_ id: UUID) throws {
        for ext in ["png", "json"] {
            let path = file(id, ext)
            if manager.fileExists(atPath: path.path) { try manager.removeItem(at: path) }
        }
        index[id] = nil
    }
    private func read(_ id: UUID) throws -> EditDraft {
        let draft = try JSONDecoder().decode(EditDraft.self, from: Data(contentsOf: file(id, "json")))
        guard draft.photo.id == id, draft.isValid else { throw ShotError(tr("无法读取编辑草稿。")) }
        return draft
    }
    private func load() throws {
        guard !loaded else { return }
        if manager.fileExists(atPath: directory.path) {
            let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let ids = Set(files.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) })
            for id in ids {
                guard let draft = try? read(id), let sourceBytes = try? ExportSize.bytes(file(id, "png")),
                    let metadataBytes = try? ExportSize.bytes(file(id, "json")) else {
                    try remove(id)
                    continue
                }
                index[id] = draft.photo.withBytes(sourceBytes + metadataBytes)
            }
        }
        loaded = true
    }
    func update(_ limits: DraftLimits, draft: EditDraft? = nil, source: URL? = nil, now: Date = Date()) throws -> [SavedShot] {
        try load()
        if let draft, let source, limits.days > 0 {
            let id = draft.photo.id
            let edits = draft.edits
            if edits.marks.isEmpty && edits.border.index == 0 && edits.crop == CGRect(origin: .zero, size: draft.photo.size) {
                try remove(id)
            } else {
                guard draft.isValid else { throw ShotError(tr("无法读取编辑草稿。")) }
                let data = try JSONEncoder().encode(draft)
                let size = try ExportSize.bytes(source) + data.count
                guard size <= limits.bytes else {
                    throw ShotError(tr("这份草稿超过空间上限，请在输出设置中调高上限。"))
                }
                try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let original = file(id, "png")
                let first = !manager.fileExists(atPath: original.path)
                if first { try manager.linkItem(at: source, to: original) }
                do { try data.write(to: file(id, "json"), options: .atomic) }
                catch {
                    if first { try? manager.removeItem(at: original) }
                    throw error
                }
                index[id] = draft.photo.withBytes(size)
            }
        }
        var available = limits.bytes
        var kept: [SavedShot] = []
        for item in index.values.sorted(by: { $0.date > $1.date }) {
            if limits.days > 0, item.date.addingTimeInterval(limits.lifetime) > now, item.bytes <= available {
                kept.append(item)
                available -= item.bytes
            } else { try remove(item.id) }
        }
        return kept
    }
    func open(_ id: UUID, in session: URL) throws -> (EditDraft, URL) {
        guard index[id] != nil else { throw ShotError(tr("无法读取编辑草稿。")) }
        let draft = try read(id)
        let destination = session.appendingPathComponent(id.uuidString + ".draft.png")
        if !manager.fileExists(atPath: destination.path) { try manager.linkItem(at: file(id, "png"), to: destination) }
        return (draft, destination)
    }
}

private extension SavedShot {
    func withBytes(_ bytes: Int) -> SavedShot {
        SavedShot(id: id, name: name, date: date, size: size, scale: scale, bytes: bytes, sourceApp: sourceApp)
    }
}

@MainActor
final class DraftLibrary {
    private let storage: DraftStorage
    private var limits = DraftLimits()
    private var changes: AnyCancellable?
    private var expiry: Task<Void, Never>?
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var writing: Task<Void, Never>?
    private var operations = 0
    private(set) var items: [SavedShot] = []
    var busy: Bool { !pending.isEmpty || operations > 0 }

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("modaShot/Drafts")) {
        storage = DraftStorage(directory: directory)
    }
    func start(_ settings: ScreenshotSettings) {
        changes = settings.$drafts.removeDuplicates().sink { [weak self] limits in
            guard let self else { return }
            self.limits = limits
            if limits.days == 0 {
                pending.values.forEach { $0.cancel() }
                pending.removeAll()
                items.removeAll()
            }
            enqueue()
        }
    }
    func save(_ entry: Recent) {
        guard limits.days > 0, let photo = entry.screenshot, photo.archived else { return }
        let id = entry.id
        pending[id]?.cancel()
        pending[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self else { return }
            pending[id] = nil
            let info = SavedShot(id: id, name: photo.name, date: Date(), size: photo.originalSize,
                scale: photo.scale, bytes: 0, sourceApp: photo.sourceApp)
            enqueue(EditDraft(photo: info, edits: photo.edits), source: photo.file)
        }
    }
    private func enqueue(_ draft: EditDraft? = nil, source: URL? = nil) {
        let preceding = writing
        operations += 1
        writing = Task { [self, limits] in
            defer { operations -= 1 }
            await preceding?.value
            do {
                let current = try await storage.update(limits, draft: draft, source: source)
                guard limits == self.limits else { return }
                items = current
                expiry?.cancel()
                if let oldest = current.last {
                    let wait = min(limits.lifetime, max(1, oldest.date.timeIntervalSinceNow + limits.lifetime))
                    expiry = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                        self?.enqueue()
                    }
                }
            } catch { Studio.shared.error(error) }
        }
    }
    func flush() async {
        for task in pending.values { await task.value }
        await writing?.value
    }
    func reopen(_ id: UUID, in session: URL) async throws -> Recent {
        await flush()
        guard items.contains(where: { $0.id == id && $0.date.addingTimeInterval(limits.lifetime) > Date() }) else {
            throw ShotError(tr("无法读取编辑草稿。"))
        }
        let (draft, file) = try await storage.open(id, in: session)
        let photo = PhotoEntry(saved: draft.photo, url: file, capture: true)
        photo.edits = draft.edits
        return Recent(id: id, media: .image(photo))
    }
}
