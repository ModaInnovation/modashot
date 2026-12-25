import Foundation
import ImageIO
import UniformTypeIdentifiers

enum DeepLinkRoute: Equatable {
    case capture(Shortcut)
    case annotate(URL)
}

enum DeepLinkError: LocalizedError, Equatable {
    case unsupportedScheme
    case unknownRoute(String)
    case missingPath
    case invalidPath
    case traversalRejected
    case remoteURLRejected
    case notFound
    case notRegularFile
    case unreadableImage

    var errorDescription: String? {
        switch self {
        case .unsupportedScheme: tr("不支持的链接协议。")
        case .unknownRoute: tr("未知的链接操作。")
        case .missingPath: tr("缺少文件路径。")
        case .invalidPath: tr("文件路径无效。")
        case .traversalRejected: tr("拒绝不安全的路径遍历。")
        case .remoteURLRejected: tr("仅支持本机图片文件。")
        case .notFound: tr("找不到指定的图片文件。")
        case .notRegularFile: tr("指定路径不是有效的图片文件。")
        case .unreadableImage: tr("无法读取该图片文件。")
        }
    }
}

enum SyntacticRoute: Equatable {
    case capture(Shortcut)
    case annotateRawPath(String)
}

enum URLRouter {
    static let scheme = "modashot"
    static let maxImageFileBytes = 100 * 1024 * 1024
    static let maxImageDimension = 16_384
    static let maxImagePixels: Int64 = 100_000_000

    static func parseSyntax(_ url: URL) throws -> SyntacticRoute {
        guard url.scheme?.lowercased() == scheme else {
            throw DeepLinkError.unsupportedScheme
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let pathParts = url.path.split(separator: "/").map { String($0).lowercased() }
        let host = url.host?.lowercased() ?? ""
        let action: String
        if !host.isEmpty {
            guard pathParts.isEmpty else {
                throw DeepLinkError.unknownRoute("\(host)/\(pathParts.joined(separator: "/"))")
            }
            action = host
        } else {
            guard pathParts.count == 1 else {
                throw DeepLinkError.unknownRoute(url.path)
            }
            action = pathParts[0]
        }

        let queryItems = components?.queryItems ?? []
        switch action {
        case "capture":
            let mode = queryItems.first(where: { $0.name == "mode" })?.value?.lowercased() ?? ""
            switch mode {
            case "", "area": return .capture(.screenshot)
            case "window": return .capture(.window)
            case "display": return .capture(.display)
            case "scroll": return .capture(.scroll)
            case "ocr": return .capture(.captureText)
            default: throw DeepLinkError.unknownRoute("capture?mode=\(mode)")
            }
        case "area":
            return .capture(.screenshot)
        case "scroll":
            return .capture(.scroll)
        case "ocr":
            return .capture(.captureText)
        case "annotate":
            guard let rawPath = queryItems.first(where: { $0.name == "path" })?.value else {
                throw DeepLinkError.missingPath
            }
            return .annotateRawPath(rawPath)
        default:
            throw DeepLinkError.unknownRoute(action)
        }
    }

    static func parse(_ url: URL) throws -> DeepLinkRoute {
        switch try parseSyntax(url) {
        case .capture(let shortcut):
            return .capture(shortcut)
        case .annotateRawPath(let rawPath):
            return .annotate(try validateLocalImagePath(rawPath))
        }
    }

    static func validateLocalImagePath(_ raw: String, checkLocalVolume: ((URL) throws -> Bool)? = nil) throws -> URL {
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DeepLinkError.missingPath
        }
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.value == 0 }) else {
            throw DeepLinkError.invalidPath
        }
        if raw.contains("://") || (!raw.hasPrefix("/") && (URL(string: raw)?.scheme?.isEmpty == false)) {
            throw DeepLinkError.remoteURLRejected
        }
        let rawSegments = raw.split(separator: "/")
        let decodedSegments = (raw.removingPercentEncoding ?? raw).split(separator: "/")
        if rawSegments.contains("..") || decodedSegments.contains("..") {
            throw DeepLinkError.traversalRejected
        }
        guard raw.hasPrefix("/") else {
            throw DeepLinkError.invalidPath
        }
        guard let resolved = realpath(raw, nil) else {
            switch errno {
            case ENOENT, ENOTDIR: throw DeepLinkError.notFound
            case EACCES: throw DeepLinkError.unreadableImage
            default: throw DeepLinkError.invalidPath
            }
        }
        defer { free(resolved) }
        let canonical = URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL
        let values: URLResourceValues
        do {
            values = try canonical.resourceValues(forKeys: [
                .isRegularFileKey, .isDirectoryKey, .isPackageKey, .isReadableKey, .fileSizeKey, .volumeIsLocalKey,
            ])
        } catch {
            throw DeepLinkError.unreadableImage
        }
        guard values.isDirectory != true, values.isPackage != true, values.isRegularFile == true else {
            throw DeepLinkError.notRegularFile
        }
        let isLocal: Bool
        if let checkLocalVolume {
            do { isLocal = try checkLocalVolume(canonical) } catch { throw DeepLinkError.unreadableImage }
        } else {
            isLocal = values.volumeIsLocal == true
        }
        guard isLocal else {
            throw DeepLinkError.remoteURLRejected
        }
        guard values.isReadable == true,
              let fileSize = values.fileSize, fileSize > 0, fileSize <= maxImageFileBytes else {
            throw DeepLinkError.unreadableImage
        }
        guard let source = CGImageSourceCreateWithURL(canonical as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let typeID = CGImageSourceGetType(source) as String?,
              let utType = UTType(typeID),
              utType.conforms(to: .image),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = props[kCGImagePropertyPixelHeight] as? Int, height > 0,
              max(width, height) <= maxImageDimension,
              Int64(width) * Int64(height) <= maxImagePixels,
              CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 64,
              ] as CFDictionary) != nil
        else {
            throw DeepLinkError.unreadableImage
        }
        return canonical
    }
}
