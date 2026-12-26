import AppKit
import UniformTypeIdentifiers

struct ExportDestination {
    let url: URL
    let byteLimit: Int?

    @MainActor static func choose(name: String, type: UTType) -> Self? {
        let save = NSSavePanel()
        save.allowedContentTypes = [type]
        save.canCreateDirectories = true
        save.nameFieldStringValue = name + "." + (type.preferredFilenameExtension ?? "png")
        let choice = NSPopUpButton()
        choice.addItem(withTitle: tr("不限大小"))
        for mb in [1, 2, 5, 10, 20, 50, 100] {
            choice.addItem(withTitle: "\(mb) MB")
            choice.lastItem?.tag = mb * 1_000_000
        }
        let label = NSTextField(labelWithString: tr("文件大小上限"))
        let stack = NSStackView(views: [label, choice])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 16, bottom: 10, right: 16)
        stack.setFrameSize(stack.fittingSize)
        save.accessoryView = stack
        NSApp.activate(ignoringOtherApps: true)
        guard save.runModal() == .OK, let url = save.url else { return nil }
        let limit = choice.selectedTag()
        return Self(url: url, byteLimit: limit > 0 ? limit : nil)
    }
}

enum ExportSize {
    static var tooLarge: ShotError { ShotError(tr("无法在此大小内导出，请调高上限或缩短内容。")) }

    static func bytes(_ file: URL) throws -> Int {
        // 重试会用同一路径重建文件，URL 的资源属性可能仍是第一次编码的大小。
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = attributes[.size] as? NSNumber, size.intValue > 0 else {
            throw ShotError(tr("无法验证导出文件。"))
        }
        return size.intValue
    }

    static func shrinkFactor(limit: Int, bytes: Int) -> CGFloat {
        min(0.9, max(0.1, sqrt(CGFloat(limit) / CGFloat(bytes)) * 0.94))
    }

    static func writeImage(
        _ art: Artwork, to file: URL, type: UTType, scale: CGFloat, limit: Int?, cachedBase: CGImage? = nil
    ) throws {
        var factor = scale
        var quality = 0.96
        for _ in 0..<6 {
            try Task.checkCancellation()
            try autoreleasepool {
                let image = try art.renderForExport(scale: factor, cachedBase: factor == 1 ? cachedBase : nil)
                try Artwork.write(image, to: file, type: type, quality: quality)
            }
            guard let limit else { return }
            let size = try bytes(file)
            if size <= limit { return }
            // 有损格式先调质量，缩放时始终从原图绘制，避免反复压缩文字。
            if type != .png && quality > 0.8 { quality = 0.78 }
            else { factor /= shrinkFactor(limit: limit, bytes: size) }
            try FileManager.default.removeItem(at: file)
        }
        throw tooLarge
    }
}
