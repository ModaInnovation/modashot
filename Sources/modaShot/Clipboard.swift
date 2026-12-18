import AppKit
import UniformTypeIdentifiers

enum CopyFormat { case image, file, path }

// 在读取历史文件或开始识别前登记。慢任务不能覆盖后续的复制，包括其他 App 的写入。
@MainActor
struct ClipboardRequest {
    private static var latest: UUID?
    private let id = UUID()
    private let board: NSPasteboard
    private let changeCount: Int

    init(_ board: NSPasteboard = .general) {
        self.board = board
        changeCount = board.changeCount
        Self.latest = id
    }

    func write(_ objects: [NSPasteboardWriting]) throws {
        try Task.checkCancellation()
        guard Self.latest == id, board.changeCount == changeCount else { throw CancellationError() }
        guard !objects.isEmpty else { throw ShotError(tr("没有可用的截图。")) }
        board.clearContents()
        guard board.writeObjects(objects) else { throw ShotError(tr("剪贴板不可用，请重试。")) }
    }
}

extension ImageActions {
    nonisolated static func transferFile(_ art: Artwork, name: String, in directory: URL, scale: CGFloat) throws -> URL {
        try transferFile(name: name, in: directory) { url in
            try Artwork.write(try art.render(scale: scale), to: url)
        }
    }

    nonisolated static func transferFile(name: String, in directory: URL, write: (URL) throws -> Void) throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filename = CaptureName.sanitized(name, fallback: "modaShot")
        let url = folder.appendingPathComponent(filename).appendingPathExtension("png")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try write(url)
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func deliver(_ art: Artwork, name: String, format: CopyFormat, scale: CGFloat,
        request: ClipboardRequest, directory: URL) async throws {
        if format == .image {
            try await copy(art, scale: scale, request: request)
            return
        }
        let file = try await Task.detached(priority: .userInitiated) {
            try transferFile(art, name: name, in: directory, scale: scale)
        }.value
        do {
            if format == .file { try request.write([file as NSURL]) }
            else { try request.write([file.path as NSString]) }
        } catch {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            throw error
        }
    }
}
