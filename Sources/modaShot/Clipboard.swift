import AppKit
import UniformTypeIdentifiers

enum CopyFormat: String, Codable, CaseIterable, Hashable {
    case image, file, path

    var title: String {
        switch self {
        case .image: tr("图片")
        case .file: tr("图片文件")
        case .path: tr("文件路径")
        }
    }
}

// 在读取历史文件或开始识别前登记。慢任务不能覆盖后续的复制，包括其他 App 的写入。
@MainActor
struct ClipboardRequest {
    private static var latest: [NSPasteboard.Name: UUID] = [:]
    @TaskLocal static var didWrite: (@MainActor (NSPasteboard) -> Void)?
    private let id = UUID()
    private let board: NSPasteboard
    private let changeCount: Int

    init(_ board: NSPasteboard = .general) {
        self.board = board
        changeCount = board.changeCount
        Self.latest[board.name] = id
    }

    func write(_ objects: [NSPasteboardWriting]) throws {
        try Task.checkCancellation()
        guard Self.latest[board.name] == id, board.changeCount == changeCount else { throw CancellationError() }
        guard !objects.isEmpty else { throw ShotError(tr("没有可用的截图。")) }
        board.clearContents()
        guard board.writeObjects(objects) else { throw ShotError(tr("剪贴板不可用，请重试。")) }
        discard()
        Self.didWrite?(board)
    }

    func discard() {
        if Self.latest[board.name] == id { Self.latest.removeValue(forKey: board.name) }
    }
}

extension ImageActions {
    nonisolated static func transferFile(
        _ art: Artwork, name: String, in directory: URL, type: UTType, scale: CGFloat, cachedBase: CGImage? = nil
    ) throws -> URL {
        try transferFile(name: name, in: directory, type: type) { url in
            try ExportSize.writeImage(art, to: url, type: type, scale: scale, limit: nil, cachedBase: cachedBase)
        }
    }

    nonisolated static func transferFile(
        name: String, in directory: URL, type: UTType, write: (URL) throws -> Void
    ) throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filename = CaptureName.sanitized(name, fallback: "modaShot")
        let url = folder.appendingPathComponent(filename).appendingPathExtension(for: type)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try write(url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    @discardableResult
    static func deliver(_ art: Artwork, name: String, format: CopyFormat, scale: CGFloat,
        request: ClipboardRequest, directory: URL, fileType: UTType = .png, existingFile: URL? = nil,
        png: Task<Data, Error>? = nil, cachedBase: CGImage? = nil) async throws -> URL? {
        if format == .image {
            try await copy(art, scale: scale, request: request, png: png, cachedBase: cachedBase)
            return nil
        }
        let file: URL
        let created: Bool
        if let existingFile, UTType(filenameExtension: existingFile.pathExtension) == fileType,
            FileManager.default.fileExists(atPath: existingFile.path) {
            file = existingFile
            created = false
        } else if fileType == .png, let png, scale == 1 {
            let data = try await png.value
            file = try await Task.detached(priority: .userInitiated) {
                try transferFile(name: name, in: directory, type: .png) { url in
                    try data.write(to: url, options: .atomic)
                }
            }.value
            created = true
        } else {
            file = try await Task.detached(priority: .userInitiated) {
                try transferFile(art, name: name, in: directory, type: fileType, scale: scale, cachedBase: cachedBase)
            }.value
            created = true
        }
        do {
            if format == .file { try request.write([file as NSURL]) }
            else { try request.write([file.path as NSString]) }
            return file
        } catch {
            if created { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            throw error
        }
    }
}
