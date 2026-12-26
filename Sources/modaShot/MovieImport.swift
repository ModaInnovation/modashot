import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension Studio {
    func convertMovie() {
        guard conversion == nil else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.gif, .mpeg4Movie]
        NSApp.activate(ignoringOtherApps: true)
        guard picker.runModal() == .OK, let source = picker.url else { return }
        let view = HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text(tr("正在准备片段…"))
            Button(tr("取消")) { [weak self] in self?.conversion?.cancel() }
        }.frame(width: 270, height: 56).floatingSurface(Capsule())
        let center = NSScreen.pointerDisplay?.visibleFrame.center ?? .zero
        let panel = floatingPanel(view, size: CGSize(width: 270, height: 56), origin: center.offset(-135, -28))
        conversion = Task {
            defer {
                panel.close()
                panel.contentView = nil
                conversion = nil
            }
            do {
                let clip = try await MovieImport.open(source, in: sessionURL)
                try Task.checkCancellation()
                reopen(Recent(media: .recording(clip)), clipFormat: clip.mode == .gif ? .video : .gif)
            } catch { if !Task.isCancelled { self.error(error) } }
        }
    }
}

enum MovieImport {
    static func open(_ source: URL, in directory: URL) async throws -> Clip {
        let isGIF = source.pathExtension.lowercased() == "gif"
        let movie = isGIF ? directory.appendingPathComponent(UUID().uuidString + ".mp4") : source
        if isGIF {
            try await MediaExport.write(to: movie, verify: { try await MediaExport.validateVideo($0) }) { destination in
                try await transcodeGIF(source, to: destination)
            }
        }
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
            try await asset.load(.isPlayable) else { throw ShotError(tr("无法读取这段录制。")) }
        let rate = try await track.load(.nominalFrameRate)
        let fps = rate.isFinite && rate > 0 ? Int(min(120, max(1, rate.rounded()))) : 30
        return Clip(files: [movie], mode: isGIF ? .gif : .video, fps: fps,
            name: source.deletingPathExtension().lastPathComponent, importedFrom: source)
    }

    // 保留每一帧的原始停留时间，逐帧解码并交给系统 H.264 编码器。
    private static func transcodeGIF(_ url: URL, to destination: URL) async throws {
        let failure = ShotError(tr("无法转换这份 GIF。"))
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
            CGImageSourceGetType(source) as String? == UTType.gif.identifier,
            CGImageSourceGetCount(source) > 0,
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
            w > 0, h > 0, w * h <= 64_000_000 else { throw failure }
        let factor = min(1, 3840 / CGFloat(max(w, h)))
        let width = max(2, Int(ceil(CGFloat(w) * factor / 2)) * 2)
        let height = max(2, Int(ceil(CGFloat(h) * factor / 2)) * 2)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        guard writer.canAdd(input) else { throw failure }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        var time = CMTime.zero
        for i in 0..<CGImageSourceGetCount(source) {
            try Task.checkCancellation()
            var wait = 4
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? failure }
                try await Task.sleep(for: .milliseconds(wait))
                wait = min(32, wait * 2)
            }
            try autoreleasepool {
                var pixel: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool,
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel,
                    let frame = CGImageSourceCreateImageAtIndex(source, i, options) else { throw failure }
                guard CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else { throw failure }
                do {
                    defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
                    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height,
                        bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                        space: Artwork.outputColorSpace(for: frame),
                        bitmapInfo: bitmapInfo)
                        ?? CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height,
                            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                            space: Artwork.defaultColorSpace,
                            bitmapInfo: bitmapInfo)
                    else { throw failure }
                    let rect = CGRect(x: 0, y: 0, width: width, height: height)
                    context.setFillColor(CGColor(gray: 1, alpha: 1))
                    context.fill(rect)
                    context.draw(frame, in: rect)
                }
                guard adaptor.append(pixel, withPresentationTime: time) else { throw writer.error ?? failure }
                let info = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
                let gif = info?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
                    ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1
                time = time + CMTime(seconds: delay > 0 ? delay : 0.1, preferredTimescale: 60000)
            }
        }
        writer.endSession(atSourceTime: time)
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? failure }
    }
}
