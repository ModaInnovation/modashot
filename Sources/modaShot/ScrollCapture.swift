import AppKit
import SwiftUI

enum ScrollAxis: String, CaseIterable {
    case down = "向下滚动"
    case right = "向右滚动"
    var symbol: String { self == .right ? "arrow.right.to.line" : "arrow.down.to.line" }
}

// 仅缩小垂直于滚动方向的一边，沿滚动轴保留逐像素精度。
private struct StripSamples {
    static let lanes = 48
    let length: Int
    var bytes: [UInt8]
    init(_ image: CGImage, horizontal: Bool) throws {
        length = horizontal ? image.width : image.height
        let w = horizontal ? length : Self.lanes
        let h = horizontal ? Self.lanes : length
        guard
            let g = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let buffer = g.data
        else { throw ShotError(tr("无法分析截图。")) }
        g.interpolationQuality = .medium
        g.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = buffer.assumingMemoryBound(to: UInt8.self)
        bytes = Array(repeating: 0, count: w * h)
        for line in 0..<length {
            for lane in 0..<Self.lanes {
                bytes[line * Self.lanes + lane] = pixels[horizontal ? lane * w + line : line * w + lane]
            }
        }
    }

    func offset(to next: StripSamples) -> Int? {
        guard length == next.length, length >= 48 else { return nil }
        let lanes = Self.lanes
        let margin = max(2, length / 12)
        let maxShift = length * 7 / 10
        func score(_ shift: Int, probes: Int) -> Double {
            let available = length - shift - margin * 2
            var sum = 0
            var detail = 0
            for p in 0..<probes {
                let row = margin + p * (available - 2) / probes
                let start = row * lanes
                for column in stride(from: 3, to: lanes - 3, by: probes > 40 ? 1 : 3) {
                    let a = start + shift * lanes + column
                    let b = start + column
                    let edge =
                        abs(Int(bytes[a]) - Int(bytes[a + lanes]))
                        + abs(Int(next.bytes[b]) - Int(next.bytes[b + lanes]))
                    detail += edge
                    sum += min(64, abs(Int(bytes[a]) - Int(next.bytes[b])))
                }
            }
            return detail > probes ? Double(sum) / Double(detail) : 10000
        }
        if bytes == next.bytes || score(0, probes: 100) < 0.04 { return 0 }
        var best = (shift: 0, score: Double.infinity)
        var candidates: [Double] = []
        for shift in 1...maxShift {
            let cost = score(shift, probes: 32)
            candidates.append(cost)
            if cost < best.score { best = (shift, cost) }
        }
        guard best.score < 0.48, score(best.shift, probes: 150) < 0.5 else { return nil }
        // 重复的空白、表格线等可能产生多个相同偏移，等待更有辨识度的下一帧。
        for (i, cost) in candidates.enumerated() where abs(i + 1 - best.shift) > 3 && cost <= best.score + 0.01 {
            if score(i + 1, probes: 150) <= best.score + 0.01 { return nil }
        }
        return best.shift
    }
}

actor ScrollMosaic {
    let axis: ScrollAxis
    private var previous: StripSamples?
    private var last: CGImage?
    private var pieces: [CGImage] = []
    private var offset = 0
    private var start = 0
    init(_ axis: ScrollAxis) { self.axis = axis }
    private var horizontal: Bool { axis == .right }
    private func rect(_ origin: Int, _ length: Int, _ image: CGImage) -> CGRect {
        horizontal
            ? CGRect(x: origin, y: 0, width: length, height: image.height)
            : CGRect(x: 0, y: origin, width: image.width, height: length)
    }
    func append(_ image: CGImage) throws -> Int? {
        let sample = try StripSamples(image, horizontal: horizontal)
        if let previous, let last {
            guard image.width == last.width, image.height == last.height, let shift = previous.offset(to: sample)
            else { return nil }
            guard shift > 0 else { return offset + sample.length }
            let length = offset + shift + sample.length
            let cross = horizontal ? image.height : image.width
            guard length <= 60000, length * cross <= 64_000_000 else { throw ShotError(tr("已达到长图尺寸上限，请完成截图。")) }
            // 在重叠区域中部切换帧，保留开头和结尾各一次，跳过固定标题栏。
            let cut = (sample.length + shift) / 2
            guard let part = last.cropping(to: rect(start, cut - start, last)),
                let bitmap = Artwork.bitmap(part.width, part.height)
            else { throw ShotError(tr("无法拼接图片。")) }
            bitmap.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
            guard let copy = bitmap.makeImage() else { throw ShotError(tr("无法保存图片片段。")) }
            pieces.append(copy)
            start = cut - shift
            offset += shift
        }
        last = image
        previous = sample
        return offset + sample.length
    }
    func finish() throws -> CGImage {
        guard let last, let previous else { throw ShotError(tr("没有可用的截图。")) }
        if pieces.isEmpty { return last }
        let bounds = rect(0, offset + previous.length, last)
        guard let g = Artwork.bitmap(Int(bounds.width), Int(bounds.height)),
            let tail = last.cropping(to: rect(start, previous.length - start, last))
        else { throw ShotError(tr("无法分配长图内存。")) }
        g.translateBy(x: 0, y: bounds.height)
        g.scaleBy(x: 1, y: -1)
        var position = 0
        for image in pieces + [tail] {
            let size = horizontal ? image.width : image.height
            g.drawUpright(image, in: rect(position, size, image))
            position += size
        }
        guard let image = g.makeImage() else { throw ShotError(tr("长图生成失败。")) }
        return image
    }
}

@MainActor
final class ScrollCapture: ObservableObject {
    @Published var status = tr("准备中…")
    @Published var ready = false
    let axis: ScrollAxis
    var done = false
    var cancelled = false
    init(_ axis: ScrollAxis) { self.axis = axis }
    func run(source: CaptureSource, screen: NSScreen) async throws -> CGImage {
        let mosaic = ScrollMosaic(axis)
        let bar = floatingPanel(
            ScrollControls(session: self), size: CGSize(width: 368, height: 56),
            origin: CGPoint(x: screen.visibleFrame.midX - 184, y: screen.visibleFrame.minY + 22))
        bar.isMovableByWindowBackground = true
        defer {
            bar.close()
            bar.contentView = nil
        }
        var paused = false
        while !done {
            try Task.checkCancellation()
            if !paused {
                let frame = try await source.screenshot()
                do {
                    if let length = try await mosaic.append(frame) {
                        status = "\(length) px"
                        ready = true
                    } else {
                        status = tr("未匹配，请稍回滚")
                    }
                } catch {
                    if !ready { throw error }
                    paused = true
                    status = tr("已停止，请完成")
                }
            }
            try await Task.sleep(for: .milliseconds(220))
        }
        if cancelled { throw CancellationError() }
        return try await mosaic.finish()
    }
}

struct ScrollControls: View {
    @ObservedObject var session: ScrollCapture
    var body: some View {
        HStack(spacing: 10) {
            ToolButton(symbol: "xmark", title: tr("取消")) {
                session.cancelled = true
                session.done = true
            }
            Label(tr(session.axis.rawValue), systemImage: session.axis.symbol)
            Text(session.status).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button(tr("完成")) { session.done = true }.primaryAction(Theme.accent).disabled(!session.ready)
        }.padding(9).frame(width: 364).floatingSurface(Capsule()).preferredColorScheme(.light)
    }
}
