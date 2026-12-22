import AppKit
import Carbon.HIToolbox
import ModaPermissions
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
    // 右侧或底部边缘常有滚动条，不参与比对。
    private static let inner = 0..<lanes - lanes / 16
    // 按真实网页、终端和表格样本标定。宁可提示断开，也不错接。
    static let matchTolerance = 0.17
    let length: Int
    var bytes: [UInt8]
    // 相邻采样列的差值。整行的分隔线和底色在这里为零，匹配只依据真正的内容。
    private var contrast: [Int16] = []
    // 沿滚动方向有内容变化的行，稀疏页面只抽这些行比对。
    private var detailed: [Int] = []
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
        contrast = Array(repeating: 0, count: w * h)
        for line in 0..<length {
            for index in line * Self.lanes..<(line + 1) * Self.lanes - 1 {
                contrast[index] = Int16(bytes[index]) - Int16(bytes[index + 1])
            }
        }
        detailed = (0..<length - 1).filter { line in
            Self.inner.contains { abs(edge(line, $0) - edge(line + 1, $0)) >= 6 }
        }
    }

    private func value(_ line: Int, _ lane: Int) -> Int { Int(bytes[line * Self.lanes + lane]) }
    private func edge(_ line: Int, _ lane: Int) -> Int { Int(contrast[line * Self.lanes + lane]) }

    // 两帧间原样不动、且带内容的首尾行数，即固定的顶栏和底栏。
    private func fixedBars(_ next: StripSamples) -> (head: Int, tail: Int) {
        func count(_ line: (Int) -> Int) -> Int {
            var count = 0
            var detailed = false
            while count < length * 2 / 5 {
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
        return (count { $0 }, count { length - 1 - $0 })
    }

    // 固定的侧栏、顶栏和底栏不随内容移动，参与比对会拉低真实位移的得分，先剔除。
    private func scrollingArea(_ next: StripSamples, bars: (head: Int, tail: Int)) -> (lanes: [Int], lines: Range<Int>) {
        // 半透明顶栏会随内容变色，仍按原比例留出边缘。
        let margin = max(2, length / 12)
        let lines = max(margin, bars.head)..<(length - max(margin, bars.tail))
        func moving(_ share: Int) -> [Int] {
            Self.inner.filter { lane in
                var moved = 0
                for line in lines where abs(value(line, lane) - next.value(line, lane)) >= 6 { moved += 1 }
                return moved * share > lines.count
            }
        }
        let lanes = moving(150)
        // 稀疏页面只有少数列有内容，有变化就全部拿来比对，不能当成没动。
        return (lanes.count >= Self.lanes / 24 ? lanes : moving(lines.count + 1), lines)
    }

    // 弹窗、提示和动画只改变局部，底下的边缘多数仍在原位。原本没有内容可参照时不能认定静止。
    private func mostlyStill(_ next: StripSamples, _ lanes: [Int], _ lines: Range<Int>) -> Bool {
        var total = 0
        var still = 0
        for line in lines.dropLast() {
            for lane in lanes where abs(value(line, lane) - value(line + 1, lane)) >= 6 {
                total += 1
                if abs(value(line, lane) - next.value(line, lane)) < 4,
                    abs(value(line + 1, lane) - next.value(line + 1, lane)) < 4 { still += 1 }
            }
        }
        return still * 2 > total
    }

    // 返回 next 相对当前帧的位移，内容向下或向右推进为正。无法确认时返回空。
    func shift(to next: StripSamples, tolerance: Double = matchTolerance) -> Int? {
        guard length == next.length, length >= 48 else { return nil }
        if bytes == next.bytes { return 0 }
        let bars = fixedBars(next)
        // 上下大半画面原样不动，是中间弹出了内容，不是滚动。
        if (bars.head + bars.tail) * 5 >= length * 3 { return 0 }
        let area = scrollingArea(next, bars: bars)
        guard !area.lanes.isEmpty else {
            // 变化只在首尾边缘或滚动条上。
            let touched = Self.inner.filter { lane in
                (0..<length).contains { abs(value($0, lane) - next.value($0, lane)) >= 6 }
            }
            return touched.isEmpty || mostlyStill(next, touched, 0..<length) ? 0 : nil
        }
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

    struct Motion {
        let head: Int
        let tail: Int
        // 平移后对不上、原位却一致的列，才能确认是固定栏。整齐重复的正文两种都对得上。
        let fixedLanes: [Bool]
    }
    func motion(to next: StripSamples, shift: Int) -> Motion {
        let bars = fixedBars(next)
        let lines = bars.head..<(length - bars.tail)
        let limited = max(bars.head, bars.tail) >= length * 2 / 5
        let fixed = (0..<Self.lanes).map { lane -> Bool in
            guard !limited else { return false }
            var mismatched = 0
            for line in lines {
                if abs(value(line, lane) - next.value(line, lane)) >= 6 { return false }
                if lines.contains(line + shift), abs(value(line + shift, lane) - next.value(line, lane)) >= 6 { mismatched += 1 }
            }
            return mismatched >= 3
        }
        return Motion(head: bars.head, tail: bars.tail, fixedLanes: fixed)
    }

    // first 的第 line + shift 行应与 second 的第 line 行相同。两帧各抽一半有内容的行，任何一侧多出内容都会计入差异。
    private static func score(
        _ first: StripSamples, _ second: StripSamples, _ shift: Int, lanes: [Int], lines: Range<Int>, probes: Int
    ) -> Double {
        func slice(_ rows: [Int], _ range: Range<Int>) -> ArraySlice<Int> {
            func index(_ bound: Int) -> Int {
                var low = 0
                var high = rows.count
                while low < high {
                    let middle = (low + high) / 2
                    if rows[middle] < bound { low = middle + 1 } else { high = middle }
                }
                return low
            }
            return rows[index(range.lowerBound)..<index(max(range.lowerBound, range.upperBound))]
        }
        let end = lines.upperBound - 1
        guard lines.lowerBound + shift < end else { return 10000 }
        let ahead = slice(first.detailed, lines.lowerBound + shift..<end)
        let behind = slice(second.detailed, lines.lowerBound..<end - shift)
        guard ahead.count >= 6, behind.count >= 6 else { return 10000 }
        var sum = 0
        var firstDetail = 0
        var secondDetail = 0
        var count = 0
        func compare(_ line: Int) {
            count += 1
            for lane in lanes {
                let a = first.edge(line + shift, lane)
                let b = second.edge(line, lane)
                firstDetail += abs(a - first.edge(line + shift + 1, lane))
                secondDetail += abs(b - second.edge(line + 1, lane))
                sum += min(64, abs(a - b))
            }
        }
        // 等距抽样会与文字行距对齐，用低差异序列打散。
        func sample(_ rows: ArraySlice<Int>, _ offset: Int) {
            let half = probes / 2
            for p in 0..<min(half, rows.count) {
                let index = rows.count <= half ? p : ((((p + 1) * 40503) & 0xffff) * rows.count) >> 16
                compare(rows[rows.startIndex + index] - offset)
            }
        }
        sample(ahead, shift)
        sample(behind, 0)
        // 两帧都有内容才算匹配依据，空白处冒出的弹窗只有一侧有内容。
        let detail = 2 * min(firstDetail, secondDetail)
        return detail > count * 2 ? Double(sum) / Double(detail) : 10000
    }

    private static func search(
        _ first: StripSamples, _ second: StripSamples, lanes: [Int], lines: Range<Int>, tolerance: Double
    ) -> (shift: Int, score: Double)? {
        // 保留足够的重叠区域，避免重复内容在大位移下被误判为有效接缝。
        let maxShift = min(first.length * 7 / 10, lines.count - max(24, first.length / 8))
        guard maxShift >= 1 else { return nil }
        func thin(_ count: Int) -> [Int] {
            let stride = max(1, lanes.count / count)
            return lanes.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
        }
        func refine(_ shift: Int, _ reach: Int, _ lanes: [Int], _ probes: Int) -> (shift: Int, score: Double) {
            var best = (shift: shift, score: Double.infinity)
            for shift in max(1, shift - reach)...min(maxShift, shift + reach) {
                let cost = score(first, second, shift, lanes: lanes, lines: lines, probes: probes)
                if cost < best.score { best = (shift, cost) }
            }
            return best
        }
        let coarse = thin(14)
        let costs = (0...maxShift).map { shift in
            shift == 0 ? Double.infinity : score(first, second, shift, lanes: coarse, lines: lines, probes: 32)
        }
        // 表格每隔一行就有一个相似位置，粗搜选出的局部最低点都要逐级复核，不能只看前几名。
        let valleys = (1...maxShift).filter { shift in
            costs[shift] < 0.8 && costs[shift] <= costs[shift - 1] && (shift == maxShift || costs[shift] <= costs[shift + 1])
        }.sorted { costs[$0] < costs[$1] }.prefix(48)
        let medium = thin(36)
        let finalists = valleys.map { refine($0, 2, medium, 80) }.sorted { $0.score < $1.score }
        var best = (shift: 0, score: Double.infinity)
        var runnerUp = Double.infinity
        var checked = 0
        for finalist in finalists where best.shift == 0 || abs(finalist.shift - best.shift) > 3 {
            guard checked < 4 else { break }
            checked += 1
            let local = refine(finalist.shift, 1, lanes, 300)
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
        // 沿拼接方向，前端与末端固定栏的长度。
        let lead: Int
        let trail: Int
    }
    private struct Piece {
        let image: CGImage
        let thumbnail: CGImage

        init(_ image: CGImage, cross: Int) {
            self.image = image
            let scale = CGFloat(ScrollMosaic.glimpseCross) / CGFloat(cross)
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
        let position: Int
        let canUndo: Bool
        let axis: ScrollAxis
    }
    // 长图靠近当前画面的一段，供滚动时实时查看。viewport 是当前画面在图中的位置，坐标为 0 到 1。
    struct Glimpse {
        let image: CGImage
        let viewport: CGRect
    }
    static let glimpseCross = 320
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
    private var fixedLanes = Array(repeating: false, count: StripSamples.lanes)
    private var bars = (head: 0, tail: 0)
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
        Progress(length: length + pending, committed: offset, position: cursor?.position ?? offset, canUndo: canUndo || pending > 0, axis: axis)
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
        // 接缝取重叠区中间，同时避开两帧里固定的顶栏和底栏，否则它们会印进正文。
        let low = max(step.lead + step.shift, step.start + 1)
        let high = extent - step.trail
        let middle = (extent + step.shift) / 2
        let cut = low <= high ? min(max(middle, low), high) : middle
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
        guard let previous else { return }
        let motion = previous.motion(to: sample, shift: axis.backward ? -shift : shift)
        let step = Step(image: last, start: start, shift: shift,
            lead: axis.backward ? motion.tail : motion.head, trail: axis.backward ? motion.head : motion.tail)
        let (copy, nextStart) = try slice(step, extent: sample.length)
        try markMovement(from: last, to: image)
        pieces.append(Piece(copy, cross: cross(copy)))
        steps.append(step)
        let bytes = max(1, last.bytesPerRow * last.height)
        let capacity = max(1, min(8, 32_000_000 / bytes))
        if steps.count > capacity { steps.removeFirst(steps.count - capacity) }
        start = nextStart
        offset += shift
        self.last = image
        self.previous = sample
        cursor = (image, sample, offset)
        bars = (motion.head, motion.tail)
        for lane in fixedLanes.indices where motion.fixedLanes[lane] { fixedLanes[lane] = true }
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
        fixedLanes = Array(repeating: false, count: StripSamples.lanes)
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
        let extent = previous?.length ?? lines
        let top = max(lines / 8, bars.head * lines / extent + 2)
        let bottom = lines - max(lines / 8, bars.tail * lines / extent + 2)
        guard bottom - top >= 8 else { return full }
        func level(_ column: Int) -> Int? {
            let middle = data[(column * lines + top)..<(column * lines + bottom)]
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
            // 外侧只有纯色页边距时不裁。有内容的列必须全部确认是固定栏，拿不准就保留。
            let filled = outside.filter { level($0) == nil }
            guard outside.count > full.count / 25, !filled.isEmpty,
                filled.allSatisfy({ fixedLanes[$0 * StripSamples.lanes / full.count] }) else {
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
        pieces[pieces.count - 1] = Piece(copy, cross: cross(copy))
        offset += delta
        start = nextStart
        cursor = (last, previous, offset)
        return length
    }
    func finish() throws -> CGImage {
        try compose(consuming: false)
    }

    // 只画显示得下的一段，耗时不随长图变长。ratio 是显示区域沿滚动方向与垂直方向的长度比。
    func glimpse(ratio: CGFloat) throws -> Glimpse {
        guard let last, let previous, let cursor else { throw ShotError(tr("没有可用的截图。")) }
        let width = cross(last)
        let extent = previous.length
        let total = max(length, cursor.position + extent)
        let shown = min(total, max(1, Int(CGFloat(width) * ratio)))
        let end = min(total, max(shown, cursor.position + extent))
        let low = end - shown
        let scale = min(1, CGFloat(Self.glimpseCross) / CGFloat(width))
        let full = horizontal ? CGSize(width: shown, height: width) : CGSize(width: width, height: shown)
        guard let g = Artwork.bitmap(max(1, Int(full.width * scale)), max(1, Int(full.height * scale)))
        else { throw ShotError(tr("无法分配长图内存。")) }
        g.interpolationQuality = .low
        g.translateBy(x: 0, y: CGFloat(g.height))
        g.scaleBy(x: 1, y: -1)
        let sx = CGFloat(g.width) / full.width
        let sy = CGFloat(g.height) / full.height
        func draw(_ image: CGImage, at origin: Int, count: Int) {
            guard origin < end, origin + count > low else { return }
            // 边界取整像素，片段交界处才不会透出底色。
            let box = rect(origin - low, count, extent: shown, cross: width)
            let x = (box.minX * sx).rounded()
            let y = (box.minY * sy).rounded()
            g.drawUpright(image, in: CGRect(
                x: x, y: y, width: (box.maxX * sx).rounded() - x, height: (box.maxY * sy).rounded() - y))
        }
        var position = length - (extent - start)
        if let tail = last.cropping(to: rect(start, extent - start, extent: extent, cross: width)) {
            draw(tail, at: position, count: extent - start)
        }
        // 还没落块的内容从重叠区中间接上，盖住前一帧的固定底栏。
        if cursor.position > offset {
            let cut = (extent - (cursor.position - offset)) / 2
            if let fresh = cursor.image.cropping(to: rect(cut, extent - cut, extent: extent, cross: width)) {
                draw(fresh, at: cursor.position + cut, count: extent - cut)
            }
        }
        for piece in pieces.reversed() {
            let size = horizontal ? piece.image.width : piece.image.height
            position -= size
            guard position + size > low else { break }
            draw(piece.thumbnail, at: position, count: size)
        }
        guard let image = g.makeImage() else { throw ShotError(tr("长图生成失败。")) }
        let view = rect(cursor.position - low, extent, extent: shown, cross: width)
        return Glimpse(image: image, viewport: CGRect(
            x: view.minX / full.width, y: view.minY / full.height,
            width: view.width / full.width, height: view.height / full.height))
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
        return try compose(consuming: true)
    }

    private func compose(consuming: Bool) throws -> CGImage {
        guard let last, let previous else { throw ShotError(tr("没有可用的截图。")) }
        if pieces.isEmpty { return last }
        let content = try contentRange()
        let width = cross(last)
        let bounds = rect(0, length, extent: length, cross: width)
        let tailBox = rect(start, previous.length - start, extent: previous.length, cross: width)
        guard let g = Artwork.bitmap(Int(bounds.width), Int(bounds.height)), let tail = last.cropping(to: tailBox)
        else { throw ShotError(tr("无法分配长图内存。")) }
        g.translateBy(x: 0, y: bounds.height)
        g.scaleBy(x: 1, y: -1)
        var position = length - (previous.length - start)
        g.drawUpright(tail, in: rect(position, length - position, extent: length, cross: width))
        // 按下标倒序访问，避免迭代器持有整份数组，导致移除时复制。
        for index in pieces.indices.reversed() {
            try Task.checkCancellation()
            autoreleasepool {
                let piece = consuming ? pieces.removeLast() : pieces[index]
                let size = horizontal ? piece.image.width : piece.image.height
                position -= size
                g.drawUpright(piece.image, in: rect(position, size, extent: length, cross: width))
            }
        }
        guard let image = g.makeImage() else { throw ShotError(tr("长图生成失败。")) }
        guard content.count < width else { return image }
        let crop = horizontal ? CGRect(x: 0, y: CGFloat(content.lowerBound), width: bounds.width, height: CGFloat(content.count))
            : CGRect(x: CGFloat(content.lowerBound), y: 0, width: CGFloat(content.count), height: bounds.height)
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

extension ScrollOverlayLayout {
    static let previewCross: CGFloat = 160

    // 实时长图放在选区旁边。纵向滚动放左右，横向滚动放上下，屏幕放不下时贴在选区内侧，鼠标事件照常穿透。
    static func previewFrame(
        for region: CGRect, horizontal: Bool, bar: CGRect, screenFrame: CGRect, visibleFrame: CGRect
    ) -> CGRect {
        let target = screenRect(for: region, on: screenFrame)
        let area = visibleFrame.insetBy(dx: screenInset, dy: screenInset)
        let span = horizontal ? min(max(target.width, 320), area.width) : min(max(target.height, 280), area.height)
        let size = horizontal ? CGSize(width: span, height: previewCross) : CGSize(width: previewCross, height: span)
        func clamped(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(origin: CGPoint(
                x: min(max(x, area.minX), area.maxX - size.width).rounded(),
                y: min(max(y, area.minY), area.maxY - size.height).rounded()), size: size)
        }
        let outside: [CGRect]
        let inside: [CGRect]
        if horizontal {
            let columns = [target.midX - span / 2, target.minX, target.maxX - span]
            outside = [target.maxY + barGap, target.minY - barGap - size.height].flatMap { y in columns.map { clamped($0, y) } }
            inside = [target.maxY - size.height - 8, target.minY + 8].map { clamped(target.midX - span / 2, $0) }
        } else {
            let rows = [target.maxY - span, target.minY]
            outside = [target.maxX + barGap, target.minX - barGap - size.width].flatMap { x in rows.map { clamped(x, $0) } }
            inside = [target.maxX - size.width - 8, target.minX + 8].map { clamped($0, target.midY - span / 2) }
        }
        return outside.first { !$0.intersects(target) && !$0.intersects(bar) }
            ?? inside.first { !$0.intersects(bar) } ?? inside[0]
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

// 自动滚动由画面反馈推进：上一步基本到位才发下一步，页面卡顿时不会越积越多，滚不动就停。
struct AutoScroll {
    enum Step: Equatable { case scroll, wait, stop(moved: Bool) }
    static let retry = Duration.milliseconds(150)
    // 给懒加载留出时间，超过仍没有新内容才算到头。
    static let patience = Duration.seconds(2)
    private var target = 0
    private var furthest = 0
    private var moved = false
    private var lastMove = ContinuousClock.now
    private var lastPost: ContinuousClock.Instant?

    init(from position: Int = 0, now: ContinuousClock.Instant = .now) {
        target = position
        furthest = position
        lastMove = now
    }

    mutating func next(position: Int, step: Int, now: ContinuousClock.Instant = .now) -> Step {
        if position > furthest {
            furthest = position
            moved = true
            lastMove = now
        } else if now - lastMove >= Self.patience {
            return .stop(moved: moved)
        }
        if let lastPost, position < target - step / 4, now - lastPost < Self.retry { return .wait }
        lastPost = now
        target = position + step
        return .scroll
    }

    // 每步约为选区的 15%，相邻两帧始终留有足够重叠。
    static func step(for extent: CGFloat) -> CGFloat { min(120, max(16, (extent * 0.15).rounded())) }

    // 指针放在选区中央，控制条压在中央时让到旁边。
    static func anchor(in region: CGRect, avoiding bar: CGRect) -> CGPoint {
        let spots = [0.5, 0.3, 0.7].map { CGPoint(x: region.midX, y: region.minY + region.height * $0) }
        return spots.first { !bar.contains($0) } ?? spots[0]
    }

    static func wheel(_ axis: ScrollAxis, points: CGFloat) -> (vertical: Int32, horizontal: Int32) {
        let amount = Int32(axis.backward ? points : -points)
        return axis.horizontal ? (0, amount) : (amount, 0)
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
            if paused { autoScrolling = false }
            wake()
        }
    }
    @Published var matchFailed = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.matchFailed = matchFailed
            if matchFailed { autoScrolling = false }
        }
    }
    @Published var showSeamTools = false
    @Published private(set) var preview: ScrollMosaic.Glimpse?
    @Published private(set) var recoveryAxis: ScrollAxis?
    @Published private(set) var autoScrolling = false
    @Published private(set) var notice: String? { didSet { noticed = .now } }
    private var noticed = ContinuousClock.now
    @Published private(set) var canAutoScroll = false
    @Published var canUndo = false
    @Published private(set) var edit: Edit?
    @Published private(set) var axis: ScrollAxis
    var done = false { didSet { wake() } }
    var cancelled = false
    private(set) var borderPanel: NSPanel?
    private(set) var controlPanel: NSPanel?
    private(set) var previewPanel: NSPanel?
    private var placePreview: ((Bool) -> CGRect)?
    private var previewed: (progress: ScrollMosaic.Progress, time: ContinuousClock.Instant)?
    private var auto = AutoScroll()
    // 选区与控制条，屏幕坐标。
    private var scrollTarget: (region: CGRect, bar: CGRect)?
    private var pixelScale: CGFloat = 1
    private var permissionWait: Task<Void, Never>?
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

    func toggleAutoScroll() {
        if autoScrolling {
            autoScrolling = false
            return
        }
        guard canAutoScroll, let scrollTarget, ready, edit == nil, !done else { return }
        guard PostEventAccess.preflight() else {
            // 首次使用时才申请权限。系统弹窗和设置窗口可能盖住选区，先暂停取帧。
            paused = true
            notice = tr("请先在系统设置中允许辅助功能")
            permissionWait?.cancel()
            permissionWait = Task { [weak self] in
                while !Task.isCancelled, !PostEventAccess.preflight() {
                    try? await Task.sleep(for: .seconds(1))
                }
                guard !Task.isCancelled else { return }
                self?.notice = tr("已允许，可以开始自动滚动")
            }
            PostEventAccess.requestOrOpenSettings()
            return
        }
        permissionWait?.cancel()
        found()
        notice = nil
        paused = false
        auto = AutoScroll(from: previewed?.progress.position ?? 0)
        // 滚轮事件由指针所在的窗口接收。只在开始时移动一次指针，之后用户随时可以移开来停止。
        let center = AutoScroll.anchor(in: scrollTarget.region, avoiding: scrollTarget.bar)
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: center.x, y: top - center.y))
        CGAssociateMouseAndMouseCursorPosition(1)
        autoScrolling = true
    }

    private func advanceAutoScroll(_ progress: ScrollMosaic.Progress) {
        guard autoScrolling, !done, let scrollTarget else { return }
        let pointer = NSEvent.mouseLocation
        guard scrollTarget.region.contains(pointer), !scrollTarget.bar.contains(pointer) else {
            autoScrolling = false
            notice = tr("指针移出选区，已停止自动滚动")
            return
        }
        let extent = progress.axis.horizontal ? scrollTarget.region.width : scrollTarget.region.height
        let points = AutoScroll.step(for: extent)
        switch auto.next(position: progress.position, step: Int(points * pixelScale)) {
        case .wait: break
        case .stop(let moved):
            autoScrolling = false
            notice = moved ? tr("已滚到头 · ↩ 完成") : tr("这里无法自动滚动，请手动滚动")
        case .scroll:
            let wheel = AutoScroll.wheel(progress.axis, points: points)
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: wheel.vertical, wheel2: wheel.horizontal, wheel3: 0) else { return }
            event.post(tap: .cghidEventTap)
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
        pixelScale = CGFloat(source.filter.pointPixelScale)
        let size = CGSize(width: 560, height: 72)
        if let region = source.region {
            borderPanel = makeBorderPanel(for: region, on: screen)
        }
        let origin = ScrollOverlayLayout.controlOrigin(
            barSize: size, region: source.region, axis: axis, screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
        let bar = floatingPanel(ScrollControls(session: self), size: size, origin: origin, darkHUD: true)
        bar.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        bar.animationBehavior = .none
        controlPanel = bar
        if let region = source.region {
            scrollTarget = (ScrollOverlayLayout.screenRect(for: region, on: screen.frame), bar.frame)
            canAutoScroll = true
            let place = { [frame = bar.frame] (horizontal: Bool) in
                ScrollOverlayLayout.previewFrame(
                    for: region, horizontal: horizontal, bar: frame,
                    screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
            }
            placePreview = place
            let frame = place(axis.horizontal)
            let panel = floatingPanel(ScrollPreview(session: self), size: frame.size, origin: frame.origin, darkHUD: true)
            panel.level = bar.level
            panel.animationBehavior = .none
            panel.ignoresMouseEvents = true
            previewPanel = panel
        }
        let hotKeyIDs = keys.map { registerHotKeys(on: $0) } ?? []
        defer {
            showSeamTools = false
            autoScrolling = false
            permissionWait?.cancel()
            previewPanel?.orderOut(nil)
            previewPanel?.contentView = nil
            previewPanel?.close()
            previewPanel = nil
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
        let overlayIDs = Self.validOverlayIDs([borderPanel?.windowNumber, bar.windowNumber, previewPanel?.windowNumber])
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
        while true {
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
            // 按下完成时画面可能刚滚动过，补拍确认末尾已接上。接不上就先提示，再按一次完成则保留已截部分。
            if paused || matchFailed { break }
            var attached = false
            for _ in 0..<Self.lostFrameLimit where !attached {
                guard let frame = try? await captureSource.screenshot() else { attached = true; break }
                switch try? await mosaic.track(frame) {
                case .lost(let direction): lost(direction)
                default: attached = true
                }
            }
            if attached || cancelled { break }
            done = false
        }
        if cancelled { throw CancellationError() }
        return try await mosaic.takeImage()
    }
    private func found() {
        lostFrames = 0
        if matchFailed { matchFailed = false }
        if recovery { recovery = false }
        if recoveryAxis != nil { recoveryAxis = nil }
    }
    private func lost(_ direction: ScrollAxis?) {
        lostFrames += 1
        guard lostFrames >= Self.lostFrameLimit else { return }
        let hint = direction.map { tr($0.recoveryHint) } ?? tr("请滚回刚才的位置")
        if status != hint { status = hint }
        if !recovery { recovery = true }
        if recoveryAxis != direction { recoveryAxis = direction }
        if notice != nil { notice = nil }
        if !matchFailed { matchFailed = true }
    }
    private func update(_ mosaic: ScrollMosaic) async throws {
        let progress = await mosaic.progress
        if axis != progress.axis {
            if axis.horizontal != progress.axis.horizontal, let frame = placePreview?(progress.axis.horizontal) {
                previewPanel?.setFrame(frame, display: true)
            }
            axis = progress.axis
        }
        if canUndo != progress.canUndo { canUndo = progress.canUndo }
        if let old = previewed?.progress, old.position != progress.position, notice != nil,
            noticed.duration(to: .now) > .seconds(1) { notice = nil }
        // 预览最多每秒刷新约 10 次，把时间留给取帧。画面停下后仍会补上最后一次。
        if previewed.map({ $0.progress != progress && (paused || $0.time.duration(to: .now) >= .milliseconds(100)) }) ?? true {
            let size = previewPanel?.frame.size ?? CGSize(width: ScrollOverlayLayout.previewCross, height: 400)
            preview = try await mosaic.glimpse(
                ratio: progress.axis.horizontal ? size.width / size.height : size.height / size.width)
            previewed = (progress, .now)
            ready = true
        }
        advanceAutoScroll(progress)
        let label = "\(progress.length) px"
        if status != label { status = label }
    }
}

struct ScrollControls: View {
    @ObservedObject var session: ScrollCapture
    var body: some View {
        HStack(spacing: 7) {
            ToolButton(symbol: "xmark", title: tr("取消　Esc")) {
                session.handleHotKey(.cancel)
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
                Text(session.notice ?? (session.recovery ? tr("对上后自动继续") : tr("↩ 完成 · Esc 取消"))).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Separator()
            ToolButton(symbol: "arrow.uturn.backward", title: tr("撤销上次拼接　⌘Z")) { session.request(.undo) }
                .disabled(!session.canUndo || session.edit != nil)
            if session.canAutoScroll {
                BarPillButton(
                    symbol: "arrow.\(session.axis).circle", label: tr("自动滚动"),
                    title: session.autoScrolling ? tr("停止自动滚动") : tr("自动滚动，可随时停止"),
                    active: session.autoScrolling
                ) { session.toggleAutoScroll() }
                    .disabled(!session.ready || session.edit != nil)
            }
            ToolButton(symbol: "ellipsis", title: tr("接缝微调"), active: session.showSeamTools) {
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
            .darkHUDSurface(RoundedRectangle(cornerRadius: 20, style: .continuous), shadow: false)
            .foregroundStyle(Color.white.opacity(0.95))
            .environment(\.appearsActive, true)
            .environment(\.colorScheme, .dark)
    }
}

struct ScrollPreview: View {
    @ObservedObject var session: ScrollCapture

    private var alignment: Alignment {
        switch session.axis {
        case .down: .top
        case .up: .bottom
        case .right: .leading
        case .left: .trailing
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let tone: Color = session.matchFailed ? .red : (session.paused ? .orange : Theme.accent)
        Group {
            if let preview = session.preview {
                Image(decorative: preview.image, scale: 1).resizable().interpolation(.medium).scaledToFit()
                    .overlay {
                        GeometryReader { proxy in
                            let size = proxy.size
                            let view = preview.viewport.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                            RoundedRectangle(cornerRadius: 4).strokeBorder(tone, lineWidth: 2)
                                .overlay {
                                    // 断开时框住最后对上的位置，并指出往哪边滚。
                                    if session.matchFailed {
                                        Image(systemName: session.recoveryAxis.map { "arrow.\($0)" } ?? "arrow.uturn.backward")
                                            .font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                                            .frame(width: 38, height: 38).background(.red, in: Circle())
                                    }
                                }
                                .frame(width: view.width * size.width, height: view.height * size.height)
                                .offset(x: view.minX * size.width, y: view.minY * size.height)
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .clipShape(shape)
        .darkHUDSurface(shape, shadow: false)
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
    }
}
