import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit
import SwiftUI

enum ScrollAxis: String, CaseIterable, Codable {
    case down = "向下滚动"
    case right = "向右滚动"
    case up = "向上滚动"
    case left = "向左滚动"
    var horizontal: Bool { self == .right || self == .left }
    var backward: Bool { self == .up || self == .left }
    var symbol: String { "arrow." + String(describing: self) + ".to.line" }
    var opposite: Self {
        switch self {
        case .down: .up
        case .up: .down
        case .right: .left
        case .left: .right
        }
    }
    var recoveryHint: String {
        switch self {
        case .down: "往下滚一点"
        case .up: "往上滚一点"
        case .right: "往右滚一点"
        case .left: "往左滚一点"
        }
    }
}

// 仅缩小垂直于滚动方向的一边，沿滚动轴保留逐像素精度。
struct StripSamples {
    static let lanes = 144
    // 两侧边缘常有滚动条，不参与比对。
    private static let inner = lanes / 16..<lanes - lanes / 16
    // 真实网页实测，正确接缝的得分基本在 0.17 以内，版式相似的错误接缝最低 0.196。宁可提示断开，也不错接。
    static let matchTolerance = 0.17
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

    private func value(_ line: Int, _ lane: Int) -> Int { Int(bytes[line * Self.lanes + lane]) }

    // 固定的侧栏、顶栏和底栏不随内容移动，参与比对会拉低真实位移的得分，先剔除。
    private func scrollingArea(_ next: StripSamples) -> (lanes: [Int], lines: Range<Int>) {
        func fixedLines(_ line: (Int) -> Int) -> Int {
            var count = 0
            var detailed = false
            while count < length / 3 {
                let row = line(count)
                guard (0..<Self.lanes).allSatisfy({ abs(value(row, $0) - next.value(row, $0)) < 4 }) else { break }
                if count > 0, !detailed {
                    detailed = (0..<Self.lanes).contains { abs(value(row, $0) - value(line(count - 1), $0)) >= 6 }
                }
                count += 1
            }
            // 带内容的才算固定栏，避免把空白页面误当成顶栏。
            return detailed ? count : 0
        }
        // 半透明顶栏会随内容变色，仍按原比例留出边缘。
        let margin = max(2, length / 12)
        let lines = max(margin, fixedLines { $0 })..<(length - max(margin, fixedLines { length - 1 - $0 }))
        let lanes = Self.inner.filter { lane in
            var moved = 0
            for line in stride(from: lines.lowerBound, to: lines.upperBound, by: 3)
            where abs(value(line, lane) - next.value(line, lane)) >= 6 { moved += 1 }
            return moved * 150 > lines.count
        }
        return (lanes, lines)
    }

    // 弹窗、提示和动画只改变局部，底下的边缘多数仍在原位。
    private func mostlyStill(_ next: StripSamples, _ lanes: [Int], _ lines: Range<Int>) -> Bool {
        func edges(_ lanes: [Int]) -> (total: Int, still: Int) {
            var result = (total: 0, still: 0)
            for line in lines.dropLast() {
                for lane in lanes where abs(value(line, lane) - value(line + 1, lane)) >= 6 {
                    result.total += 1
                    if abs(value(line, lane) - next.value(line, lane)) < 4,
                        abs(value(line + 1, lane) - next.value(line + 1, lane)) < 4 { result.still += 1 }
                }
            }
            return result
        }
        let moving = edges(lanes)
        if moving.total >= lanes.count { return moving.still * 2 > moving.total }
        // 变化处原本是空白，看整幅画面有没有移位。
        let all = edges(Array(Self.inner))
        return all.still * 2 > all.total
    }

    // 返回 next 相对当前帧的位移，内容向下或向右推进为正。
    func shift(to next: StripSamples, tolerance: Double = matchTolerance) -> Int? {
        guard length == next.length, length >= 48 else { return nil }
        if bytes == next.bytes { return 0 }
        let all = Array(Self.inner)
        let margin = max(2, length / 12)
        if Self.score(self, next, 0, lanes: all, lines: margin..<(length - margin), probes: 100) < 0.04 { return 0 }
        let area = scrollingArea(next)
        guard area.lanes.count >= Self.lanes / 24 else { return 0 }
        let ahead = Self.search(self, next, lanes: area.lanes, lines: area.lines, tolerance: tolerance)
        let behind = Self.search(next, self, lanes: area.lanes, lines: area.lines, tolerance: tolerance)
        switch (ahead, behind) {
        case let (a?, b?):
            guard abs(a.score - b.score) > 0.01 else { return nil }
            return a.score < b.score ? a.shift : -b.shift
        case let (a?, nil): return a.shift
        case let (nil, b?): return -b.shift
        // 找不到可靠位移时，再看是不是静止画面上的局部变化。
        case (nil, nil): return mostlyStill(next, area.lanes, area.lines) ? 0 : nil
        }
    }

    private static func score(
        _ first: StripSamples, _ second: StripSamples, _ shift: Int, lanes: [Int], lines: Range<Int>, probes: Int
    ) -> Double {
        let available = lines.count - shift
        var sum = 0
        var firstDetail = 0
        var secondDetail = 0
        for p in 0..<probes {
            // 等距抽样会与文字行距对齐而整批落在空白处，用低差异序列打散。
            let line = lines.lowerBound + ((((p + 1) * 40503) & 0xffff) * (available - 1)) >> 16
            for lane in lanes {
                let a = first.value(line + shift, lane)
                let b = second.value(line, lane)
                firstDetail += abs(a - first.value(line + shift + 1, lane))
                secondDetail += abs(b - second.value(line + 1, lane))
                sum += min(64, abs(a - b))
            }
        }
        // 两帧都有内容才算匹配依据，空白处冒出的弹窗只有一侧有内容。
        let detail = 2 * min(firstDetail, secondDetail)
        return detail > probes ? Double(sum) / Double(detail) : 10000
    }

    private static func search(
        _ first: StripSamples, _ second: StripSamples, lanes: [Int], lines: Range<Int>, tolerance: Double
    ) -> (shift: Int, score: Double)? {
        // 保留足够的重叠区域，避免重复内容在大位移下被误判为有效接缝。
        let maxShift = min(first.length * 7 / 10, lines.count - max(24, first.length / 8))
        guard maxShift >= 1 else { return nil }
        let stride = max(1, lanes.count / 14)
        let coarse = lanes.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        let costs = (0...maxShift).map { shift in
            shift == 0 ? Double.infinity : score(first, second, shift, lanes: coarse, lines: lines, probes: 32)
        }
        // 粗搜抽样较少，可能偏一两个像素或被相似段落抢先，取几个局部最低点逐一复核。
        let valleys = (1...maxShift).filter { shift in
            costs[shift] < 0.48 && costs[shift] <= costs[shift - 1] && (shift == maxShift || costs[shift] <= costs[shift + 1])
        }.sorted { costs[$0] < costs[$1] }.prefix(6)
        var best = (shift: 0, score: Double.infinity)
        var runnerUp = Double.infinity
        for valley in valleys where best.shift == 0 || abs(valley - best.shift) > 3 {
            var local = (shift: 0, score: Double.infinity)
            for shift in max(1, valley - 2)...min(maxShift, valley + 2) {
                let cost = score(first, second, shift, lanes: lanes, lines: lines, probes: 300)
                if cost < local.score { local = (shift, cost) }
            }
            if local.score < best.score { (best, runnerUp) = (local, best.score) } else { runnerUp = min(runnerUp, local.score) }
        }
        // 重复的空白、表格线等可能产生多个相同偏移，等待更有辨识度的下一帧。
        guard best.score < tolerance, runnerUp > best.score + 0.01 else { return nil }
        return best
    }
}

actor ScrollMosaic {
    private struct Step {
        let image: CGImage
        let start: Int
        var shift: Int
    }
    private struct Piece {
        let image: CGImage
        let thumbnail: CGImage

        init(_ image: CGImage) {
            self.image = image
            let scale = CGFloat(240) / CGFloat(max(image.width, image.height))
            guard scale < 1,
                let bitmap = Artwork.bitmap(max(1, Int(ceil(CGFloat(image.width) * scale))),
                    max(1, Int(ceil(CGFloat(image.height) * scale)))) else {
                thumbnail = image
                return
            }
            bitmap.interpolationQuality = .low
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
            thumbnail = bitmap.makeImage() ?? image
        }
    }
    struct Progress: Equatable {
        let length: Int
        let committed: Int
        let canUndo: Bool
        let axis: ScrollAxis
    }
    enum Tracking: Equatable {
        case aligned
        // 与已截内容失去重叠，附带能接回去的滚动方向。还没识别出方向时为空。
        case lost(ScrollAxis?)
    }
    private(set) var axis: ScrollAxis
    // 最近一次对上的画面。position 与 offset 同一坐标，可以超前或落后于拼接末端。
    private var cursor: (image: CGImage, sample: StripSamples, position: Int)?
    private var movedForward: Bool?
    private var movingCross: [Bool] = []
    private var lastProfile: [UInt8]?
    private var previous: StripSamples?
    private var last: CGImage?
    private var pieces: [Piece] = []
    private var steps: [Step] = []
    private var offset = 0
    private var start = 0
    init(_ axis: ScrollAxis) { self.axis = axis }
    private var horizontal: Bool { axis.horizontal }
    private var length: Int { offset + (previous?.length ?? 0) }
    private var pending: Int { max(0, (cursor?.position ?? offset) - offset) }
    var canUndo: Bool { !steps.isEmpty }
    var progress: Progress {
        Progress(length: length + pending, committed: offset, canUndo: canUndo || pending > 0, axis: axis)
    }

    // 拼接沿滚动方向累积，上、左方向只反转坐标和片段次序，原始像素始终正向。
    private func rect(_ origin: Int, _ count: Int, extent: Int, cross: Int) -> CGRect {
        let position = axis.backward ? extent - origin - count : origin
        return horizontal ? CGRect(x: position, y: 0, width: count, height: cross)
            : CGRect(x: 0, y: position, width: cross, height: count)
    }
    private func cross(_ image: CGImage) -> Int { horizontal ? image.height : image.width }
    private func validate(_ total: Int, image: CGImage) throws {
        guard total <= 60000, total * cross(image) <= 64_000_000 else {
            throw ShotError(tr("已达到长图尺寸上限，请完成截图。"))
        }
    }
    private func slice(_ step: Step, extent: Int) throws -> (CGImage, Int) {
        let cut = (extent + step.shift) / 2
        let box = rect(step.start, cut - step.start, extent: extent, cross: cross(step.image))
        guard cut > step.start, let part = step.image.cropping(to: box),
            let bitmap = Artwork.bitmap(part.width, part.height) else { throw ShotError(tr("无法拼接图片。")) }
        bitmap.draw(part, in: CGRect(x: 0, y: 0, width: part.width, height: part.height))
        guard let copy = bitmap.makeImage() else { throw ShotError(tr("无法保存图片片段。")) }
        return (copy, cut - step.shift)
    }
    private func shift(from first: StripSamples, to second: StripSamples) -> Int? {
        first.shift(to: second).map { axis.backward ? -$0 : $0 }
    }
    private func begin(_ image: CGImage, _ sample: StripSamples) throws {
        try validate(sample.length, image: image)
        last = image
        previous = sample
        cursor = (image, sample, 0)
        movingCross = Array(repeating: false, count: cross(image))
    }
    private func commit(_ image: CGImage, _ sample: StripSamples, shift: Int) throws {
        guard let last else { return }
        try validate(length + shift, image: image)
        let step = Step(image: last, start: start, shift: shift)
        let (copy, nextStart) = try slice(step, extent: sample.length)
        try markMovement(from: last, to: image)
        pieces.append(Piece(copy))
        steps.append(step)
        let bytes = max(1, last.bytesPerRow * last.height)
        let capacity = max(1, min(8, 32_000_000 / bytes))
        if steps.count > capacity { steps.removeFirst(steps.count - capacity) }
        start = nextStart
        offset += shift
        self.last = image
        previous = sample
        cursor = (image, sample, offset)
    }
    // 连续跟踪画面位置。往回看不会报错，超出末端四分之一屏才落一块，避免产生大量细碎接缝。
    func track(_ image: CGImage) throws -> Tracking {
        var sample = try StripSamples(image, horizontal: horizontal)
        guard let last, let previous, let current = cursor else {
            try begin(image, sample)
            return .aligned
        }
        guard image.width == last.width, image.height == last.height else { return .lost(nil) }
        var position: Int
        if let moved = shift(from: current.sample, to: sample) {
            position = current.position + moved
            if moved != 0 { movedForward = moved > 0 }
        } else if current.position != offset, let moved = shift(from: previous, to: sample) {
            position = offset + moved
        } else if offset == 0, let turned = try turn(from: last, to: image) {
            (sample, position) = turned
            movedForward = true
        } else {
            return .lost(movedForward.map { $0 ? axis.opposite : axis })
        }
        // 第一块落定前方向仍可变，跟随用户实际滚动的方向。
        if offset == 0 && position < 0 {
            axis = axis.opposite
            position = -position
            movedForward = movedForward.map { !$0 }
            cursor = (last, previous, 0)
        }
        let extent = sample.length
        if let ahead = cursor, ahead.position > offset, position - offset > extent / 2 { try settle() }
        cursor = (image, sample, position)
        if position - offset >= extent / 4 { try settle() }
        return .aligned
    }

    // 初始方向与实际滚动不在同一轴时，用更严格的阈值改判，避免把大幅跳动误认成横向滚动。
    private func turn(from first: CGImage, to second: CGImage) throws -> (StripSamples, Int)? {
        let before = try StripSamples(first, horizontal: !horizontal)
        let after = try StripSamples(second, horizontal: !horizontal)
        guard let moved = before.shift(to: after, tolerance: 0.12), moved != 0 else { return nil }
        axis = horizontal ? (moved > 0 ? .down : .up) : (moved > 0 ? .right : .left)
        previous = before
        cursor = (first, before, 0)
        lastProfile = nil
        movingCross = Array(repeating: false, count: cross(first))
        return (after, abs(moved))
    }

    // 把已跟踪到但还没落块的内容接到末端。
    private func settle() throws {
        guard let previous, let cursor, cursor.position > offset else { return }
        var amount = cursor.position - offset
        // 直接比对末端帧可以消除逐帧累计误差。结果相差较大时说明内容重复，以连续跟踪为准。
        if let direct = shift(from: previous, to: cursor.sample), abs(direct - amount) <= 3, direct > 0 { amount = direct }
        try commit(cursor.image, cursor.sample, shift: amount)
    }

    // 沿滚动轴压缩成 128 行，垂直方向保留逐像素精度，用于找出固定侧栏的边界。
    private static let profileLines = 128
    private func profile(_ image: CGImage) throws -> [UInt8] {
        let size = cross(image)
        let w = horizontal ? Self.profileLines : size
        let h = horizontal ? size : Self.profileLines
        guard let g = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue), let data = g.data
        else { throw ShotError(tr("无法分析截图。")) }
        g.interpolationQuality = .medium
        g.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        var result = [UInt8](repeating: 0, count: size * Self.profileLines)
        for column in 0..<size {
            for line in 0..<Self.profileLines {
                result[column * Self.profileLines + line] = pixels[horizontal ? column * w + line : line * w + column]
            }
        }
        return result
    }
    private func markMovement(from first: CGImage, to second: CGImage) throws {
        let a = try lastProfile ?? profile(first)
        let b = try profile(second)
        lastProfile = b
        let lines = Self.profileLines
        for column in movingCross.indices where !movingCross[column] {
            movingCross[column] = (0..<lines).contains { abs(Int(a[column * lines + $0]) - Int(b[column * lines + $0])) >= 6 }
        }
    }
    // 固定侧栏在长图里只会重复同一段内容，输出时裁掉，保留滚动内容自己的页边距。
    private func contentRange() throws -> Range<Int> {
        let full = 0..<movingCross.count
        guard pieces.count >= 2, let last, let low = movingCross.firstIndex(of: true),
            let high = movingCross.lastIndex(of: true), high - low >= full.count / 4 else { return full }
        let data = try profile(last)
        let lines = Self.profileLines
        func level(_ column: Int) -> Int? {
            let middle = data[(column * lines + lines / 4)..<(column * lines + lines * 3 / 4)]
            guard let small = middle.min(), let large = middle.max(), large - small < 4 else { return nil }
            return Int(small)
        }
        func edge(_ start: Int, _ step: Int) -> Int {
            var column = start
            var tone: Int?
            while full.contains(column + step), let next = level(column + step), tone.map({ abs($0 - next) < 3 }) ?? true {
                tone = next
                column += step
            }
            let outside = step < 0 ? full.lowerBound..<column : (column + 1)..<full.upperBound
            // 外侧只有纯色页边距时不裁。
            guard outside.count > full.count / 25, outside.contains(where: { level($0) == nil }) else {
                return step < 0 ? full.lowerBound : full.upperBound - 1
            }
            return column
        }
        return edge(low, -1)..<(edge(high, 1) + 1)
    }
    func undo() throws -> Int {
        try? settle()
        guard let step = steps.last else { return length }
        let sample = try StripSamples(step.image, horizontal: horizontal)
        last = step.image
        previous = sample
        offset -= step.shift
        start = step.start
        steps.removeLast()
        pieces.removeLast()
        cursor = (step.image, sample, offset)
        lastProfile = nil
        movedForward = true
        return length
    }
    func adjust(_ delta: Int) throws -> Int {
        try? settle()
        guard var step = steps.last, let previous, let last else { return length }
        step.shift += delta
        guard step.shift > 0, step.shift < previous.length else { return length }
        try validate(length + delta, image: step.image)
        let (copy, nextStart) = try slice(step, extent: previous.length)
        steps[steps.count - 1] = step
        pieces[pieces.count - 1] = Piece(copy)
        offset += delta
        start = nextStart
        cursor = (last, previous, offset)
        return length
    }
    func finish(maxEdge: Int? = nil) throws -> CGImage {
        try compose(maxEdge: maxEdge, consuming: false)
    }

    // 用户确认后只合成一次。释放撤销帧，并在写入每块像素后立即释放该块。
    func takeImage() throws -> CGImage {
        // 尺寸达到上限时保留已拼好的部分。
        try? settle()
        defer {
            pieces.removeAll()
            cursor = nil
            previous = nil
            last = nil
            start = 0
            offset = 0
        }
        steps.removeAll()
        return try compose(maxEdge: nil, consuming: true)
    }

    private func compose(maxEdge: Int?, consuming: Bool) throws -> CGImage {
        guard let last, let previous else { throw ShotError(tr("没有可用的截图。")) }
        if pieces.isEmpty && maxEdge == nil { return last }
        let content = try contentRange()
        let width = cross(last)
        let bounds = rect(0, length, extent: length, cross: width)
        let ratio = min(1, CGFloat(maxEdge ?? max(length, width)) / CGFloat(max(length, width)))
        let targetWidth = max(1, Int((bounds.width * ratio).rounded()))
        let targetHeight = max(1, Int((bounds.height * ratio).rounded()))
        let tailBox = rect(start, previous.length - start, extent: previous.length, cross: width)
        guard let g = Artwork.bitmap(targetWidth, targetHeight), let tail = last.cropping(to: tailBox)
        else { throw ShotError(tr("无法分配长图内存。")) }
        g.translateBy(x: 0, y: CGFloat(targetHeight))
        g.scaleBy(x: CGFloat(targetWidth) / bounds.width, y: -CGFloat(targetHeight) / bounds.height)
        var position = length - (previous.length - start)
        g.drawUpright(tail, in: rect(position, length - position, extent: length, cross: width))
        let preview = (maxEdge ?? Int.max) <= 240
        // 按下标倒序访问，避免迭代器持有整份数组，导致移除时复制。
        for index in pieces.indices.reversed() {
            try Task.checkCancellation()
            autoreleasepool {
                let piece = consuming ? pieces.removeLast() : pieces[index]
                let image = preview ? piece.thumbnail : piece.image
                let size = horizontal ? piece.image.width : piece.image.height
                position -= size
                g.drawUpright(image, in: rect(position, size, extent: length, cross: width))
            }
        }
        guard let image = g.makeImage() else { throw ShotError(tr("长图生成失败。")) }
        guard content.count < width else { return image }
        let low = (CGFloat(content.lowerBound) * ratio).rounded()
        let count = max(1, (CGFloat(content.count) * ratio).rounded())
        let crop = horizontal ? CGRect(x: 0, y: low, width: CGFloat(targetWidth), height: count)
            : CGRect(x: low, y: 0, width: count, height: CGFloat(targetHeight))
        return image.cropping(to: crop) ?? image
    }
}

enum ScrollOverlayLayout {
    static let borderOutset: CGFloat = 4
    static let barGap: CGFloat = 14
    static let screenInset: CGFloat = 14

    // 将显示器左上角坐标系的选区矩形转换为 AppKit 全局屏幕坐标（左下角原点）。
    static func screenRect(for region: CGRect, on screenFrame: CGRect) -> CGRect {
        CGRect(
            x: screenFrame.minX + region.minX,
            y: screenFrame.maxY - region.maxY,
            width: region.width,
            height: region.height)
    }

    static func borderPanelFrame(for region: CGRect, on screenFrame: CGRect, outset: CGFloat = borderOutset) -> CGRect {
        screenRect(for: region, on: screenFrame)
            .insetBy(dx: -outset, dy: -outset)
            .intersection(screenFrame)
            .integral
    }

    // 优先将悬浮控制条摆放在选区外侧；贴边占满屏幕时避开新内容进入的滚动边缘。
    static func controlOrigin(
        barSize: CGSize, region: CGRect?, axis: ScrollAxis, screenFrame: CGRect, visibleFrame: CGRect
    ) -> CGPoint {
        func clampX(_ preferred: CGFloat) -> CGFloat {
            let low = visibleFrame.minX + screenInset
            let high = max(low, visibleFrame.maxX - barSize.width - screenInset)
            return min(max(preferred, low), high).rounded()
        }
        func clampY(_ preferred: CGFloat) -> CGFloat {
            let low = visibleFrame.minY + screenInset
            let high = max(low, visibleFrame.maxY - barSize.height - screenInset)
            return min(max(preferred, low), high).rounded()
        }
        guard let region else {
            return CGPoint(x: clampX(visibleFrame.midX - barSize.width / 2), y: clampY(visibleFrame.minY + 22))
        }
        let target = screenRect(for: region, on: screenFrame)
        let belowY = target.minY - barGap - barSize.height
        if belowY >= visibleFrame.minY + screenInset {
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: belowY.rounded())
        }
        let aboveY = target.maxY + barGap
        if aboveY + barSize.height <= visibleFrame.maxY - screenInset {
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: aboveY.rounded())
        }
        let rightX = target.maxX + barGap
        if rightX + barSize.width <= visibleFrame.maxX - screenInset {
            return CGPoint(x: rightX.rounded(), y: clampY(target.midY - barSize.height / 2))
        }
        let leftX = target.minX - barGap - barSize.width
        if leftX >= visibleFrame.minX + screenInset {
            return CGPoint(x: leftX.rounded(), y: clampY(target.midY - barSize.height / 2))
        }
        switch axis {
        case .down:
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: clampY(visibleFrame.maxY - barSize.height - screenInset))
        case .up:
            return CGPoint(x: clampX(target.midX - barSize.width / 2), y: clampY(visibleFrame.minY + screenInset))
        case .right:
            return CGPoint(x: clampX(visibleFrame.minX + screenInset), y: clampY(visibleFrame.minY + screenInset))
        case .left:
            return CGPoint(x: clampX(visibleFrame.maxX - barSize.width - screenInset), y: clampY(visibleFrame.minY + screenInset))
        }
    }
}

@MainActor
private final class ScrollRegionBorderView: NSView {
    let targetRect: CGRect
    var paused = false { didSet { if paused != oldValue { needsDisplay = true } } }
    var matchFailed = false {
        didSet {
            guard matchFailed != oldValue else { return }
            needsDisplay = true
            updatePulseAnimation()
        }
    }

    init(frame: CGRect, targetRect: CGRect) {
        self.targetRect = targetRect
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { nil }

    private func updatePulseAnimation() {
        layer?.removeAnimation(forKey: "mismatchPulse")
        guard matchFailed, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.45
        pulse.duration = 0.28
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        layer?.add(pulse, forKey: "mismatchPulse")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        let strokeRect = targetRect.insetBy(dx: -2, dy: -2).intersection(bounds.insetBy(dx: 1.5, dy: 1.5))
        guard strokeRect.width > 1, strokeRect.height > 1 else { return }
        let path = NSBezierPath(roundedRect: strokeRect, xRadius: 3, yRadius: 3)
        NSColor.white.withAlphaComponent(0.9).setStroke()
        path.lineWidth = matchFailed ? 3.8 : 3.2
        path.stroke()
        let borderColor: NSColor = matchFailed ? .systemRed : (paused ? .systemOrange : Theme.tint)
        borderColor.setStroke()
        path.lineWidth = matchFailed ? 2.6 : 2
        if paused || matchFailed {
            let dash: [CGFloat] = [6, 4]
            path.setLineDash(dash, count: dash.count, phase: 0)
        }
        path.stroke()
    }
}

@MainActor
final class ScrollCapture: ObservableObject {
    // ponytail: 单次取帧约 50 毫秒，600 点高的选区实测可跟上每秒 3000 点。仍跟不上时改用 SCStream。
    static let samplingInterval = Duration.milliseconds(8)
    // 快速滑动的单帧模糊或重复内容很快会恢复，连续多帧对不上才提示。
    static let lostFrameLimit = 3
    enum Edit { case undo, adjust(Int) }
    enum HotKeyAction: Equatable { case finish, cancel, undo }
    @Published var status = tr("准备中…")
    @Published private(set) var recovery = false
    @Published var ready = false
    @Published var paused = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.paused = paused
            wake()
        }
    }
    @Published var matchFailed = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.matchFailed = matchFailed
        }
    }
    @Published var showSeamTools = false
    @Published var preview: CGImage?
    @Published var canUndo = false
    @Published private(set) var edit: Edit?
    @Published private(set) var axis: ScrollAxis
    var done = false { didSet { wake() } }
    var cancelled = false
    private(set) var borderPanel: NSPanel?
    private(set) var controlPanel: NSPanel?
    private var lastCommitted: Int?
    private var lostFrames = 0
    private var delay: Task<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    init(_ axis: ScrollAxis) { self.axis = axis }

    private func wake() {
        delay?.cancel()
        waiting?.resume()
        waiting = nil
    }

    private func waitForNextFrame() async {
        guard !done, edit == nil, !Task.isCancelled else { return }
        await withTaskCancellationHandler {
            if paused {
                await withCheckedContinuation { waiting = $0 }
            } else {
                let timer = Task<Void, Never> { try? await Task.sleep(for: Self.samplingInterval) }
                delay = timer
                await timer.value
                delay = nil
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
    }

    func request(_ action: Edit) {
        guard edit == nil, canUndo else { return }
        found()
        paused = true
        edit = action
    }

    @discardableResult
    func handleHotKey(_ action: HotKeyAction) -> Bool {
        switch action {
        case .finish:
            guard ready, edit == nil, !done else { return false }
            done = true
            return true
        case .cancel:
            guard !done else { return false }
            cancelled = true
            done = true
            return true
        case .undo:
            guard canUndo, edit == nil, !done else { return false }
            request(.undo)
            return true
        }
    }

    func registerHotKeys(on keys: GlobalKeys) -> [UInt32] {
        keys.registerTemporary([
            .init(code: UInt32(kVK_Return), modifiers: 0) { [weak self] in self?.handleHotKey(.finish) },
            .init(code: UInt32(kVK_ANSI_KeypadEnter), modifiers: 0) { [weak self] in self?.handleHotKey(.finish) },
            .init(code: UInt32(kVK_Escape), modifiers: 0) { [weak self] in self?.handleHotKey(.cancel) },
            .init(code: UInt32(kVK_ANSI_Z), modifiers: UInt32(cmdKey)) { [weak self] in self?.handleHotKey(.undo) },
        ])
    }

    private func makeBorderPanel(for region: CGRect, on screen: NSScreen) -> NSPanel {
        let frame = ScrollOverlayLayout.borderPanelFrame(for: region, on: screen.frame)
        let target = ScrollOverlayLayout.screenRect(for: region, on: screen.frame)
        let panel = NSPanel(
            contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = ScrollRegionBorderView(
            frame: CGRect(origin: .zero, size: frame.size),
            targetRect: target.offsetBy(dx: -frame.minX, dy: -frame.minY))
        view.paused = paused
        panel.contentView = view
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        return panel
    }

    enum OverlayExclusionDecision: Equatable {
        case excludeApp
        case excludeAllWindows(Set<CGWindowID>)
        case partialWindows(Set<CGWindowID>)
        case none
    }

    static func validOverlayIDs(_ windowNumbers: [Int?]) -> Set<CGWindowID> {
        Set(windowNumbers.compactMap { number -> CGWindowID? in
            guard let number, number > 0 else { return nil }
            return CGWindowID(number)
        })
    }

    static func overlayExclusionDecision(
        overlayIDs: Set<CGWindowID>, foundWindowIDs: Set<CGWindowID>, hasOwnApp: Bool, excludeOwnApp: Bool
    ) -> OverlayExclusionDecision {
        if excludeOwnApp && hasOwnApp { return .excludeApp }
        let matched = overlayIDs.intersection(foundWindowIDs)
        if !overlayIDs.isEmpty && overlayIDs.isSubset(of: matched) {
            return excludeOwnApp ? .partialWindows(matched) : .excludeAllWindows(matched)
        }
        return matched.isEmpty ? .none : .partialWindows(matched)
    }

    // 滚动截图启动前可能已隐藏全部自有窗口，需在浮条与边框上屏后刷新过滤器以排除本进程窗口或指定浮层。
    static func excludingOwnOverlays(
        from source: CaptureSource, displayID: CGDirectDisplayID, overlayIDs: Set<CGWindowID>,
        hideDesktopIcons: Bool, excludeOwnApp: Bool = true
    ) async -> CaptureSource {
        guard source.filter.style == .display, excludeOwnApp || !overlayIDs.isEmpty else { return source }
        let pid = ProcessInfo.processInfo.processIdentifier
        var bestMatchCount = 0
        var bestFallback: CaptureSource?
        for attempt in 0..<4 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                let display = content.displays.first(where: { $0.displayID == displayID })
            else { continue }
            let finderDesktop = hideDesktopIcons ? content.windows.filter { window in
                window.windowLayer == CGWindowLevelForKey(.desktopIconWindow)
                    && window.owningApplication?.bundleIdentifier == "com.apple.finder"
            } : []
            let own = excludeOwnApp ? content.applications.filter { $0.processID == pid } : []
            let foundOverlays = content.windows.filter { overlayIDs.contains($0.windowID) }
            let foundIDs = Set(foundOverlays.map(\.windowID))
            switch overlayExclusionDecision(
                overlayIDs: overlayIDs, foundWindowIDs: foundIDs,
                hasOwnApp: !own.isEmpty, excludeOwnApp: excludeOwnApp
            ) {
            case .excludeApp:
                let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: finderDesktop)
                filter.includeMenuBar = true
                return CaptureSource(filter: filter, region: source.region)
            case .excludeAllWindows:
                let filter = SCContentFilter(display: display, excludingWindows: foundOverlays + finderDesktop)
                filter.includeMenuBar = true
                return CaptureSource(filter: filter, region: source.region)
            case .partialWindows(let matched):
                if matched.count > bestMatchCount {
                    bestMatchCount = matched.count
                    let filter = SCContentFilter(display: display, excludingWindows: foundOverlays + finderDesktop)
                    filter.includeMenuBar = true
                    bestFallback = CaptureSource(filter: filter, region: source.region)
                }
            case .none:
                break
            }
        }
        return bestFallback ?? source
    }

    func run(
        source: CaptureSource, screen: NSScreen, hideDesktopIcons: Bool = false, excludeOwnApp: Bool = true,
        keys: GlobalKeys? = nil
    ) async throws -> CGImage {
        let mosaic = ScrollMosaic(axis)
        let size = CGSize(width: 516, height: 84)
        if let region = source.region {
            borderPanel = makeBorderPanel(for: region, on: screen)
        }
        let origin = ScrollOverlayLayout.controlOrigin(
            barSize: size, region: source.region, axis: axis, screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
        let bar = floatingPanel(ScrollControls(session: self), size: size, origin: origin, darkHUD: true)
        bar.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        bar.animationBehavior = .none
        controlPanel = bar
        let hotKeyIDs = keys.map { registerHotKeys(on: $0) } ?? []
        defer {
            showSeamTools = false
            if let keys { keys.unregisterTemporary(hotKeyIDs) }
            borderPanel?.orderOut(nil)
            borderPanel?.contentView = nil
            borderPanel?.close()
            borderPanel = nil
            bar.orderOut(nil)
            bar.contentView = nil
            bar.close()
            controlPanel = nil
        }
        let overlayIDs = Self.validOverlayIDs([borderPanel?.windowNumber, bar.windowNumber])
        let captureSource: CaptureSource
        if source.filter.style == .display, let displayID = screen.displayID {
            captureSource = await Self.excludingOwnOverlays(
                from: source, displayID: displayID, overlayIDs: overlayIDs,
                hideDesktopIcons: hideDesktopIcons, excludeOwnApp: excludeOwnApp)
        } else {
            captureSource = source
        }
        // 分析当前帧时就开始取下一帧，缩短两帧间隔，容许更快的滚动。
        var upcoming: Task<CGImage, Error>?
        defer { upcoming?.cancel() }
        func capture() -> Task<CGImage, Error> { Task { try await captureSource.screenshot() } }
        while !done {
            try Task.checkCancellation()
            do {
                if let edit {
                    defer { self.edit = nil }
                    switch edit {
                    case .undo: _ = try await mosaic.undo()
                    case .adjust(let delta): _ = try await mosaic.adjust(delta)
                    }
                    try await update(mosaic)
                } else if !paused {
                    let request = upcoming ?? capture()
                    upcoming = nil
                    let frame = try await request.value
                    if !paused && !done {
                        upcoming = capture()
                        switch try await mosaic.track(frame) {
                        case .aligned:
                            found()
                            try await update(mosaic)
                        case .lost(let direction):
                            lost(direction)
                        }
                    }
                }
            } catch {
                if !ready { throw error }
                paused = true
                status = tr("已暂停，可继续或完成")
            }
            // 暂停期间画面可能已移动，预取的旧帧不能留到继续之后。
            if paused {
                upcoming?.cancel()
                upcoming = nil
            }
            await waitForNextFrame()
        }
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
        // 按下完成时画面可能刚滚动过，补拍一帧再收尾。补拍失败不影响已截内容。
        if !paused, let frame = try? await captureSource.screenshot() { _ = try? await mosaic.track(frame) }
        return try await mosaic.takeImage()
    }
    private func found() {
        lostFrames = 0
        if matchFailed { matchFailed = false }
        if recovery { recovery = false }
    }
    private func lost(_ direction: ScrollAxis?) {
        lostFrames += 1
        guard lostFrames >= Self.lostFrameLimit else { return }
        let hint = direction.map { tr($0.recoveryHint) } ?? tr("请滚回刚才的位置")
        if status != hint { status = hint }
        if !recovery { recovery = true }
        if !matchFailed { matchFailed = true }
    }
    private func update(_ mosaic: ScrollMosaic) async throws {
        let progress = await mosaic.progress
        if axis != progress.axis { axis = progress.axis }
        if canUndo != progress.canUndo { canUndo = progress.canUndo }
        if lastCommitted != progress.committed {
            preview = try await mosaic.finish(maxEdge: 240)
            lastCommitted = progress.committed
            ready = true
        }
        let label = "\(progress.length) px"
        if status != label { status = label }
    }
}

struct ScrollControls: View {
    @ObservedObject var session: ScrollCapture
    private var previewAlignment: Alignment {
        switch session.axis {
        case .down: .bottom
        case .up: .top
        case .right: .trailing
        case .left: .leading
        }
    }
    var body: some View {
        HStack(spacing: 7) {
            ToolButton(symbol: "xmark", title: tr("取消　Esc")) {
                session.handleHotKey(.cancel)
            }
            if let preview = session.preview {
                Image(decorative: preview, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 68, height: 60, alignment: previewAlignment)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8).stroke(
                            session.matchFailed ? Color.red.opacity(0.9) : Color.white.opacity(0.22),
                            lineWidth: session.matchFailed ? 1.5 : 0.75
                        )
                    )
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(session.matchFailed ? Color.red : (session.paused ? Color.orange : Theme.accent))
                        .frame(width: 7, height: 7)
                    Label(tr(session.axis.rawValue), systemImage: session.axis.symbol).fontWeight(.medium)
                }
                Text(session.status)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(session.matchFailed ? Color.orange : .secondary)
                    .lineLimit(1)
                Text(session.recovery ? tr("对上后自动继续") : tr("↩ 完成 · Esc 取消")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Separator()
            ToolButton(symbol: "arrow.uturn.backward", title: tr("撤销上次拼接　⌘Z")) { session.request(.undo) }
                .disabled(!session.canUndo || session.edit != nil)
            ToolButton(symbol: "plusminus.circle", title: tr("接缝微调"), active: session.showSeamTools) {
                session.showSeamTools.toggle()
            }
            .disabled(!session.canUndo || session.edit != nil)
            .popover(isPresented: $session.showSeamTools, arrowEdge: .top) {
                HStack(spacing: 8) {
                    Text(tr("接缝微调")).font(.callout.weight(.medium))
                    Button { session.request(.adjust(-1)) } label: {
                        Label("−1 px", systemImage: "minus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(tr("接缝缩短 1 像素"))
                    Button { session.request(.adjust(1)) } label: {
                        Label("+1 px", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(tr("接缝延长 1 像素"))
                }
                .padding(10)
                .disabled(!session.canUndo || session.edit != nil)
                .foregroundStyle(Color.white.opacity(0.95))
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
            }
            ToolButton(symbol: session.paused ? "play.fill" : "pause.fill", title: session.paused ? tr("继续") : tr("暂停")) {
                session.paused.toggle()
            }.disabled(!session.ready || session.edit != nil)
            Button { session.handleHotKey(.finish) } label: {
                HStack(spacing: 4) {
                    Text(tr("完成"))
                    Text("↩").font(.caption.weight(.semibold)).opacity(0.85)
                }
            }.primaryAction().disabled(!session.ready || session.edit != nil)
                .help(tr("完成　↩"))
        }.padding(.horizontal, 10).padding(.vertical, 8)
            .darkHUDSurface(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .foregroundStyle(Color.white.opacity(0.95))
            .environment(\.appearsActive, true)
            .environment(\.colorScheme, .dark)
    }
}
