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
        guard let pixels = ScrollPixels(image) else { throw ShotError(tr("无法分析截图。")) }
        try self.init(pixels, horizontal: horizontal)
    }
    init(_ pixels: ScrollPixels, horizontal: Bool) throws {
        length = horizontal ? pixels.width : pixels.height
        bytes = pixels.brightness(horizontal: horizontal, lines: nil, lanes: Self.lanes)
        let lanes = Self.lanes, length = length
        contrast = Array(unsafeUninitializedCapacity: bytes.count) { out, count in
            bytes.withUnsafeBufferPointer { bytes in
                for line in 0..<length {
                    let row = line * lanes
                    for lane in 0..<lanes - 1 { out[row + lane] = Int16(bytes[row + lane]) &- Int16(bytes[row + lane + 1]) }
                    out[row + lanes - 1] = 0
                }
            }
            count = bytes.count
        }
        detailed = contrast.withUnsafeBufferPointer { edges in
            (0..<length - 1).filter { line in
                var most: Int16 = 0
                for index in line * lanes..<line * lanes + Self.inner.upperBound {
                    let change = edges[index] &- edges[index + lanes]
                    most = max(most, change < 0 ? 0 &- change : change)
                }
                return most >= 6
            }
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
        var moved = [Int32](repeating: 0, count: Self.lanes)
        bytes.withUnsafeBufferPointer { a in
            next.bytes.withUnsafeBufferPointer { b in
                moved.withUnsafeMutableBufferPointer { moved in
                    for line in lines {
                        for lane in 0..<Self.lanes {
                            let change = Int16(a[line * Self.lanes + lane]) &- Int16(b[line * Self.lanes + lane])
                            moved[lane] &+= change >= 6 || change <= -6 ? 1 : 0
                        }
                    }
                }
            }
        }
        func moving(_ share: Int) -> [Int] { Self.inner.filter { Int(moved[$0]) * share > lines.count } }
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

    // 只留参与比对的列，每 16 列一组连续存放，末尾补零，不影响差值求和。
    private struct Grid {
        let stride: Int
        let edges: [Int16]
        init(_ sample: StripSamples, _ lanes: [Int]) {
            let stride = (lanes.count + 15) / 16 * 16
            self.stride = stride
            edges = Array(unsafeUninitializedCapacity: sample.length * stride) { out, count in
                out.initialize(repeating: 0)
                sample.contrast.withUnsafeBufferPointer { edges in
                    lanes.withUnsafeBufferPointer { lanes in
                        for line in 0..<sample.length {
                            let from = edges.baseAddress! + line * StripSamples.lanes
                            let to = out.baseAddress! + line * stride
                            for index in 0..<lanes.count { to[index] = from[lanes[index]] }
                        }
                    }
                }
                count = sample.length * stride
            }
        }
    }

    // first 的第 line + shift 行应与 second 的第 line 行相同。两帧各抽一半有内容的行，任何一侧多出内容都会计入差异。
    private static func score(
        _ first: StripSamples, _ second: StripSamples, _ shift: Int, grids: (Grid, Grid), lines: Range<Int>, probes: Int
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
        let stride = grids.0.stride
        @inline(__always) func size(_ value: Int16) -> Int16 { max(value, 0 &- value) }
        grids.0.edges.withUnsafeBufferPointer { first in
            grids.1.edges.withUnsafeBufferPointer { second in
                func compare(_ line: Int) {
                    count += 1
                    let a = first.baseAddress! + (line + shift) * stride
                    let b = second.baseAddress! + line * stride
                    var group = 0
                    while group < stride {
                        // 每组 16 列，和不超过 8160，十六位足够。
                        var difference: Int16 = 0, one: Int16 = 0, two: Int16 = 0
                        for index in group..<group &+ 16 {
                            let x = a[index], y = b[index]
                            difference &+= min(64, size(x &- y))
                            one &+= size(x &- a[index &+ stride])
                            two &+= size(y &- b[index &+ stride])
                        }
                        sum &+= Int(difference)
                        firstDetail &+= Int(one)
                        secondDetail &+= Int(two)
                        group &+= 16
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
            }
        }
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
        func thin(_ count: Int) -> (Grid, Grid) {
            let stride = max(1, lanes.count / count)
            let some = lanes.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
            return (Grid(first, some), Grid(second, some))
        }
        func refine(_ shift: Int, _ reach: Int, _ grids: (Grid, Grid), _ probes: Int) -> (shift: Int, score: Double) {
            var best = (shift: shift, score: Double.infinity)
            for shift in max(1, shift - reach)...min(maxShift, shift + reach) {
                let cost = score(first, second, shift, grids: grids, lines: lines, probes: probes)
                if cost < best.score { best = (shift, cost) }
            }
            return best
        }
        let coarse = thin(14)
        let costs = (0...maxShift).map { shift in
            shift == 0 ? Double.infinity : score(first, second, shift, grids: coarse, lines: lines, probes: 32)
        }
        // 表格每隔一行就有一个相似位置，粗搜选出的局部最低点都要逐级复核，不能只看前几名。
        let valleys = (1...maxShift).filter { shift in
            costs[shift] < 0.8 && costs[shift] <= costs[shift - 1] && (shift == maxShift || costs[shift] <= costs[shift + 1])
        }.sorted { costs[$0] < costs[$1] }.prefix(48)
        guard !valleys.isEmpty else { return nil }
        let medium = thin(36)
        let finalists = valleys.map { refine($0, 2, medium, 80) }.sorted { $0.score < $1.score }
        var best = (shift: 0, score: Double.infinity)
        var runnerUp = Double.infinity
        var checked = 0
        let full = thin(lanes.count)
        for finalist in finalists where best.shift == 0 || abs(finalist.shift - best.shift) > 3 {
            guard checked < 4 else { break }
            checked += 1
            let local = refine(finalist.shift, 1, full, 300)
            if local.score < best.score { (best, runnerUp) = (local, best.score) } else { runnerUp = min(runnerUp, local.score) }
        }
        // 重复的空白、表格线等可能产生多个相同偏移，等待更有辨识度的下一帧。
        guard best.score < tolerance, runnerUp > best.score + 0.01 else { return nil }
        return best
    }
}

// 边滚边把新内容写到长图画布的最终位置，完成时直接引用画布，不需要再合成一遍。
actor ScrollMosaic {
    private struct Step {
        let frame: ScrollPixels
        let start: Int
        var shift: Int
        // 沿拼接方向，前端与末端固定栏的长度。
        let lead: Int
        let trail: Int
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
    // exact 为假时来自采集流，颜色略有偏差，只用来推算位移。
    private var cursor: (frame: ScrollPixels, sample: StripSamples, position: Int, exact: Bool)?
    private var movedForward: Bool?
    private var movingCross: [Bool] = []
    private var lastProfile: [UInt8]?
    private var fixedLanes = Array(repeating: false, count: StripSamples.lanes)
    private var bars = (head: 0, tail: 0)
    private var previous: StripSamples?
    private var last: ScrollPixels?
    private var canvas: ScrollPixels?
    // 缩小的长图，与画布同步更新，实时预览只取其中一段。
    private var small: (pixels: ScrollPixels, context: CGContext, scale: CGFloat)?
    // 画布沿滚动方向的上限。
    private var limit = 0
    private var joins = 0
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

    // 拼接沿滚动方向累积，上、左方向只反转坐标，原始像素始终正向。
    private func rect(_ origin: Int, _ count: Int, extent: Int, cross: Int) -> CGRect {
        let position = axis.backward ? extent - origin - count : origin
        return horizontal ? CGRect(x: position, y: 0, width: count, height: cross)
            : CGRect(x: 0, y: position, width: cross, height: count)
    }
    private func cross(_ frame: ScrollPixels) -> Int { horizontal ? frame.height : frame.width }
    private func extent(_ frame: ScrollPixels) -> Int { horizontal ? frame.width : frame.height }
    private func validate(_ total: Int) throws {
        guard total <= limit else { throw ShotError(tr("已达到长图尺寸上限，请完成截图。")) }
    }
    private func canvasPixels(cross: Int, length: Int) throws -> ScrollPixels {
        guard let pixels = ScrollPixels(width: horizontal ? length : cross, height: horizontal ? cross : length, onDisk: true)
        else { throw ShotError(tr("无法分配长图内存。")) }
        return pixels
    }
    // frame 的起点位于长图的 position，写入其中 rows 这一段。
    private func place(_ frame: ScrollPixels, _ rows: Range<Int>, at position: Int) {
        guard let canvas, !rows.isEmpty else { return }
        let width = cross(frame)
        canvas.copy(rect(rows.lowerBound, rows.count, extent: extent(frame), cross: width), from: frame,
            at: rect(position + rows.lowerBound, rows.count, extent: limit, cross: width).origin)
        sketch(frame, rows, at: position)
    }
    private func sketch(_ frame: ScrollPixels, _ rows: Range<Int>, at position: Int) {
        guard let small, !rows.isEmpty, position + rows.upperBound <= limit else { return }
        let width = cross(frame)
        let box = rect(position + rows.lowerBound, rows.count, extent: limit, cross: width)
        // 边界取整像素，片段交界处才不会透出底色。
        let x = (box.minX * small.scale).rounded(), y = (box.minY * small.scale).rounded()
        let target = CGRect(
            x: x, y: y,
            width: horizontal ? (box.maxX * small.scale).rounded() - x : CGFloat(small.pixels.width),
            height: horizontal ? CGFloat(small.pixels.height) : (box.maxY * small.scale).rounded() - y)
        guard let part = frame.image(rect(rows.lowerBound, rows.count, extent: extent(frame), cross: width)) else { return }
        small.context.drawUpright(part, in: target)
    }

    // 方向确定或改变时重建画布，写入第一帧。
    private func open(_ frame: ScrollPixels) throws {
        let width = cross(frame)
        limit = min(60000, 64_000_000 / width)
        try validate(extent(frame))
        canvas = try canvasPixels(cross: width, length: limit)
        let scale = min(1, CGFloat(Self.glimpseCross) / CGFloat(width))
        let pixels = try canvasPixels(cross: max(1, Int(CGFloat(width) * scale)), length: max(1, Int(ceil(CGFloat(limit) * scale))))
        guard let g = pixels.context else { throw ShotError(tr("无法分配长图内存。")) }
        g.interpolationQuality = .low
        g.translateBy(x: 0, y: CGFloat(pixels.height))
        g.scaleBy(x: 1, y: -1)
        small = (pixels, g, scale)
        place(frame, 0..<extent(frame), at: 0)
    }
    private func seam(_ step: Step, extent: Int) throws -> Int {
        // 接缝取重叠区中间，同时避开两帧里固定的顶栏和底栏，否则它们会印进正文。
        let low = max(step.lead + step.shift, step.start + 1)
        let high = extent - step.trail
        let middle = (extent + step.shift) / 2
        let cut = low <= high ? min(max(middle, low), high) : middle
        guard cut > step.start else { throw ShotError(tr("无法拼接图片。")) }
        return cut
    }
    private func shift(from first: StripSamples, to second: StripSamples) -> Int? {
        first.shift(to: second).map { axis.backward ? -$0 : $0 }
    }
    private func begin(_ frame: ScrollPixels, _ sample: StripSamples) throws {
        try open(frame)
        last = frame
        previous = sample
        cursor = (frame, sample, 0, true)
        movingCross = Array(repeating: false, count: cross(frame))
    }
    private func commit(_ frame: ScrollPixels, _ sample: StripSamples, shift: Int) throws {
        guard let last, let previous else { return }
        try validate(length + shift)
        let motion = previous.motion(to: sample, shift: axis.backward ? -shift : shift)
        let step = Step(frame: last, start: start, shift: shift,
            lead: axis.backward ? motion.tail : motion.head, trail: axis.backward ? motion.head : motion.tail)
        let cut = try seam(step, extent: sample.length)
        try markMovement(from: last, to: frame)
        steps.append(step)
        let bytes = max(1, last.rowBytes * last.height)
        let capacity = max(1, min(8, 32_000_000 / bytes))
        if steps.count > capacity { steps.removeFirst(steps.count - capacity) }
        // 预览里还没落块的部分可能已盖住末端，连同上一帧的尾部一起重画。
        sketch(last, start..<cut, at: offset)
        joins += 1
        offset += shift
        start = cut - shift
        place(frame, start..<sample.length, at: offset)
        self.last = frame
        self.previous = sample
        cursor = (frame, sample, offset, true)
        bars = (motion.head, motion.tail)
        for lane in fixedLanes.indices where motion.fixedLanes[lane] { fixedLanes[lane] = true }
    }
    // 截图较慢，突然快速滚动时可能已失去重叠。这时沿途中的采集流画面逐段推算位移，再接上截图。
    func track(_ image: CGImage, through bridge: [CVPixelBuffer] = []) throws -> Tracking {
        guard let frame = ScrollPixels(image) else { throw ShotError(tr("无法分析截图。")) }
        let result = try track(frame)
        guard result != .aligned, !bridge.isEmpty else { return result }
        for buffer in bridge { if let step = ScrollPixels(buffer) { _ = try track(step, exact: false) } }
        return try track(frame)
    }
    // 连续跟踪画面位置。往回看不会报错，超出末端四分之一屏才落一块，避免产生大量细碎接缝。
    func track(_ frame: ScrollPixels, exact: Bool = true) throws -> Tracking {
        var sample = try StripSamples(frame, horizontal: horizontal)
        guard let last, let previous, let current = cursor else {
            try begin(frame, sample)
            return .aligned
        }
        guard frame.width == last.width, frame.height == last.height else { return .lost(nil) }
        var position: Int
        if let moved = shift(from: current.sample, to: sample) {
            position = current.position + moved
            if moved != 0 { movedForward = moved > 0 }
        } else if current.position != offset, let moved = shift(from: previous, to: sample) {
            position = offset + moved
        } else if offset == 0, let turned = try turn(from: last, to: frame) {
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
            try open(last)
            cursor = (last, previous, 0, true)
        }
        let extent = sample.length
        // 采集流的画面不进长图，除非前后两张截图之间已没有足够的重叠。
        if let ahead = cursor, ahead.position > offset, position - offset > (ahead.exact ? extent / 2 : extent * 9 / 10) { try settle() }
        cursor = (frame, sample, position, exact)
        if exact, position - offset >= extent / 4 { try settle() }
        return .aligned
    }

    // 初始方向与实际滚动不在同一轴时，用更严格的阈值改判，避免把大幅跳动误认成横向滚动。
    private func turn(from first: ScrollPixels, to second: ScrollPixels) throws -> (StripSamples, Int)? {
        let before = try StripSamples(first, horizontal: !horizontal)
        let after = try StripSamples(second, horizontal: !horizontal)
        guard let moved = before.shift(to: after, tolerance: 0.12), moved != 0 else { return nil }
        axis = horizontal ? (moved > 0 ? .down : .up) : (moved > 0 ? .right : .left)
        try open(first)
        previous = before
        cursor = (first, before, 0, true)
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
        try commit(cursor.frame, cursor.sample, shift: amount)
    }

    // 沿滚动轴压缩成 128 行，垂直方向保留逐像素精度，用于找出固定侧栏的边界。
    private static let profileLines = 128
    private func profile(_ frame: ScrollPixels) -> [UInt8] {
        frame.brightness(horizontal: horizontal, lines: Self.profileLines, lanes: nil)
    }
    private func markMovement(from first: ScrollPixels, to second: ScrollPixels) throws {
        let a = lastProfile ?? profile(first)
        let b = profile(second)
        lastProfile = b
        let count = movingCross.count
        for line in 0..<Self.profileLines {
            for column in 0..<count where abs(Int(a[line * count + column]) - Int(b[line * count + column])) >= 6 {
                movingCross[column] = true
            }
        }
    }
    // 固定侧栏在长图里只会重复同一段内容，输出时裁掉，保留滚动内容自己的页边距。
    private func contentRange() throws -> Range<Int> {
        let full = 0..<movingCross.count
        guard joins >= 2, let last, let low = movingCross.firstIndex(of: true),
            let high = movingCross.lastIndex(of: true), high - low >= full.count / 4 else { return full }
        let data = profile(last)
        let lines = Self.profileLines
        let extent = previous?.length ?? lines
        let top = max(lines / 8, bars.head * lines / extent + 2)
        let bottom = lines - max(lines / 8, bars.tail * lines / extent + 2)
        guard bottom - top >= 8 else { return full }
        func level(_ column: Int) -> Int? {
            let middle = (top..<bottom).map { data[$0 * full.count + column] }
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
                filled.allSatisfy({ fixedLanes[(($0 + 1) * StripSamples.lanes - 1) / full.count] }) else {
                return step < 0 ? full.lowerBound : full.upperBound - 1
            }
            return column
        }
        return edge(low, -1)..<(edge(high, 1) + 1)
    }
    func undo() throws -> Int {
        try? settle()
        guard let step = steps.last else { return length }
        let sample = try StripSamples(step.frame, horizontal: horizontal)
        steps.removeLast()
        joins -= 1
        offset -= step.shift
        start = step.start
        place(step.frame, start..<sample.length, at: offset)
        last = step.frame
        previous = sample
        cursor = (step.frame, sample, offset, true)
        lastProfile = nil
        movedForward = true
        return length
    }
    func adjust(_ delta: Int) throws -> Int {
        try? settle()
        guard var step = steps.last, let previous, let last else { return length }
        step.shift += delta
        guard step.shift > 0, step.shift < previous.length else { return length }
        try validate(length + delta)
        let cut = try seam(step, extent: previous.length)
        steps[steps.count - 1] = step
        let base = offset + delta - step.shift
        place(step.frame, step.start..<cut, at: base)
        offset += delta
        start = cut - step.shift
        place(last, start..<previous.length, at: offset)
        cursor = (last, previous, offset, true)
        return length
    }

    // 只取显示得下的一段，耗时不随长图变长。ratio 是显示区域沿滚动方向与垂直方向的长度比。
    func glimpse(ratio: CGFloat) throws -> Glimpse {
        guard let last, let previous, let cursor, let small else { throw ShotError(tr("没有可用的截图。")) }
        let width = cross(last)
        let extent = previous.length
        // 还没落块的内容从重叠区中间接上，盖住前一帧的固定底栏。
        if cursor.position > offset {
            sketch(cursor.frame, (extent - (cursor.position - offset)) / 2..<extent, at: cursor.position)
        }
        let total = min(limit, max(length, cursor.position + extent))
        let shown = min(total, max(1, Int(CGFloat(width) * ratio)))
        let end = min(total, max(shown, cursor.position + extent))
        let low = end - shown
        let part = rect(low, shown, extent: limit, cross: width)
        let whole = CGRect(x: 0, y: 0, width: small.pixels.width, height: small.pixels.height)
        let box = (horizontal
            ? CGRect(x: (part.minX * small.scale).rounded(), y: 0,
                width: max(1, (part.width * small.scale).rounded(.down)), height: whole.height)
            : CGRect(x: 0, y: (part.minY * small.scale).rounded(), width: whole.width,
                height: max(1, (part.height * small.scale).rounded(.down)))).intersection(whole)
        // 画布还会继续更新，显示用的一段单独复制。
        guard let copy = ScrollPixels(width: Int(box.width), height: Int(box.height), onDisk: false)
        else { throw ShotError(tr("长图生成失败。")) }
        copy.copy(box, from: small.pixels, at: .zero)
        guard let image = copy.image() else { throw ShotError(tr("长图生成失败。")) }
        let view = rect(cursor.position - low, extent, extent: shown, cross: width)
        let full = horizontal ? CGSize(width: shown, height: width) : CGSize(width: width, height: shown)
        return Glimpse(image: image, viewport: CGRect(
            x: view.minX / full.width, y: view.minY / full.height,
            width: view.width / full.width, height: view.height / full.height))
    }

    // 结果直接引用画布，之后不能再写入，因此同时释放全部状态。
    func takeImage() throws -> CGImage {
        // 尺寸达到上限时保留已拼好的部分。
        try? settle()
        defer {
            canvas = nil
            small = nil
            cursor = nil
            previous = nil
            last = nil
            start = 0
            offset = 0
            joins = 0
        }
        steps.removeAll()
        guard let last, let canvas else { throw ShotError(tr("没有可用的截图。")) }
        let content = try contentRange()
        var box = rect(0, length, extent: limit, cross: cross(last))
        if horizontal {
            box.origin.y = CGFloat(content.lowerBound)
            box.size.height = CGFloat(content.count)
        } else {
            box.origin.x = CGFloat(content.lowerBound)
            box.size.width = CGFloat(content.count)
        }
        guard let image = canvas.image(box) else { throw ShotError(tr("长图生成失败。")) }
        return image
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
    static let dwell = Duration.milliseconds(350)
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

    // 浮动按钮放在选区底部或顶部，避开控制条和预览。指针已经在的地方不放，免得挡住手动滚动或立刻触发。
    static func button(_ size: CGSize, in region: CGRect, avoiding taken: [CGRect], pointer: CGPoint) -> CGPoint? {
        guard region.width >= size.width + 40, region.height >= size.height * 4 else { return nil }
        let x = (region.midX - size.width / 2).rounded()
        return [region.minY + 24, region.maxY - 24 - size.height].map { CGPoint(x: x, y: $0.rounded()) }.first { origin in
            let frame = CGRect(origin: origin, size: size)
            return !frame.insetBy(dx: -12, dy: -12).contains(pointer) && !taken.contains { $0.intersects(frame) }
        }
    }

    static func wheel(_ axis: ScrollAxis, points: CGFloat) -> (vertical: Int32, horizontal: Int32) {
        let amount = Int32(axis.backward ? points : -points)
        return axis.horizontal ? (0, amount) : (amount, 0)
    }
}

// 采集流告知画面何时变化，静止时不产生任何开销。流的画面有色差，长图像素仍由单张截图取得，最近几帧只在截图对不上时用来推算位移。
final class ScrollFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let framesPerSecond: CMTimeScale = 30
    static let kept = 4
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "modaShot.scroll", qos: .userInitiated)
    private let arrived: @Sendable () -> Void
    private var stream: SCStream?
    private var changed = false
    private var recent: [(time: DispatchTime, buffer: CVPixelBuffer)] = []
    private var failure: Error?
    // 最早可以再次取图的时间。
    private var due = DispatchTime(uptimeNanoseconds: 0)

    init(arrived: @escaping @Sendable () -> Void) { self.arrived = arrived }

    var hasChange: Bool { lock.withLock { failure != nil || changed && .now() >= due } }

    func start(_ source: CaptureSource) async throws {
        guard lock.withLock({ stream == nil }) else { return }
        let config = source.configuration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = Self.kept + 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        let next = SCStream(filter: source.filter, configuration: config, delegate: self)
        try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock { (stream, changed, failure, recent) = (next, false, nil, []) }
        do { try await next.startCapture() } catch {
            stop()
            throw error
        }
    }

    func stop() {
        let old = lock.withLock {
            defer { (stream, changed, failure, recent) = (nil, false, nil, []) }
            return stream
        }
        old?.stopCapture { _ in }
    }

    // 有新变化且到了时间才返回真。之后的变化重新计。
    func take() throws -> Bool {
        let (ready, error) = lock.withLock {
            let ready = changed && .now() >= due
            if ready { changed = false }
            return (ready, failure)
        }
        if let error {
            stop()
            throw error
        }
        return ready
    }

    var bridge: [CVPixelBuffer] { lock.withLock { recent.map(\.buffer) } }

    // 截图已经接上，之前的画面不再需要。
    func forget(before time: DispatchTime) { lock.withLock { recent.removeAll { $0.time < time } } }

    func rest(until time: DispatchTime) {
        let missed = lock.withLock {
            due = time
            return changed
        }
        // 处理期间到达的变化已经通知过，那时还没开始等，到时间要再叫一次。
        if missed { queue.asyncAfter(deadline: time, execute: arrived) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sampleBuffer.imageBuffer,
            let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
            let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        let time: DispatchTime? = lock.withLock {
            guard stream === self.stream else { return nil }
            recent.append((.now(), buffer))
            if recent.count > Self.kept { recent.removeFirst() }
            guard !changed else { return nil }
            changed = true
            return due
        }
        guard let time else { return }
        if time <= .now() { arrived() } else { queue.asyncAfter(deadline: time, execute: arrived) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let current = lock.withLock {
            guard stream === self.stream else { return false }
            failure = error
            return true
        }
        if current { arrived() }
    }
}

@MainActor
final class ScrollCapture: ObservableObject {
    // 自动滚动靠它定时判断是否滚到头，预览也靠它补上最后一次刷新。画面静止且没有这些事时一直休眠。
    static let refreshInterval = Duration.milliseconds(100)
    // 匀速滚动时每次推进约四分之一屏，最慢与预览的刷新频率一致。加速时不等待，免得跳过太多而失去重叠。
    static func pause(extent: Int, speed: Double, before: Double) -> Double {
        speed > before * 1.5 ? 0 : min(0.1, Double(extent) / 4 / max(speed, 1))
    }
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
            syncAutoButton()
            wake()
        }
    }
    @Published var matchFailed = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.matchFailed = matchFailed
            if matchFailed { autoScrolling = false }
            syncAutoButton()
        }
    }
    @Published var showSeamTools = false
    @Published private(set) var preview: ScrollMosaic.Glimpse?
    @Published private(set) var recoveryAxis: ScrollAxis?
    @Published private(set) var autoScrolling = false { didSet { if autoScrolling != oldValue { syncAutoButton() } } }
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
    private(set) var autoButton: NSPanel?
    private var hoverWait: Task<Void, Never>?
    private lazy var hoverTarget: HoverTarget = {
        let target = HoverTarget()
        target.changed = { [weak self] in self?.hoverAutoButton($0) }
        return target
    }()
    // 放弃后仍留着已拼好的部分，恢复时接着滚动。
    private var mosaic: ScrollMosaic?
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
    private var feed: ScrollFeed?
    private var previewStale = false
    init(_ axis: ScrollAxis) { self.axis = axis }

    private func wake() {
        delay?.cancel()
        delay = nil
        waiting?.resume()
        waiting = nil
    }

    // 等到新画面、用户操作或定时刷新。检查与挂起都在主线程上连续完成，不会漏掉中间到达的唤醒。
    private func waitForNextFrame() async {
        guard !done, edit == nil, !Task.isCancelled, paused || feed?.hasChange != true else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting = continuation
                guard !paused, autoScrolling || previewStale else { return }
                delay = Task { [weak self] in
                    try? await Task.sleep(for: Self.refreshInterval)
                    if !Task.isCancelled { self?.wake() }
                }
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

    // 选区里的浮动按钮。滚动时必须让开，否则滚轮会落在按钮上而不是页面上。
    private func syncAutoButton() {
        guard let autoButton, let scrollTarget else { return }
        hoverWait?.cancel()
        let avoid = [scrollTarget.bar, previewPanel?.frame ?? .zero]
        let spot = autoScrolling || matchFailed ? nil : AutoScroll.button(
            autoButton.frame.size, in: scrollTarget.region, avoiding: avoid, pointer: NSEvent.mouseLocation)
        if let spot { autoButton.setFrameOrigin(spot) }
        // 始终留在屏幕上，只调透明度，否则会从截图的排除名单里漏掉。
        autoButton.alphaValue = spot == nil ? 0 : 1
        autoButton.ignoresMouseEvents = spot == nil
    }

    // 停留片刻才开始，指针路过不会误触。还没授权时要点一下，不能因为路过就弹系统窗口。
    func hoverAutoButton(_ inside: Bool) {
        hoverWait?.cancel()
        guard inside, !paused, PostEventAccess.preflight() else { return }
        hoverWait = Task { [weak self] in
            do { try await Task.sleep(for: AutoScroll.dwell) } catch { return }
            guard let self, !autoScrolling, !paused, !matchFailed else { return }
            toggleAutoScroll()
        }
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
        let mosaic = mosaic ?? ScrollMosaic(axis)
        self.mosaic = mosaic
        // 恢复时接着上次的长图，状态从头开始。
        (done, cancelled, paused, edit, notice) = (false, false, false, nil, nil)
        found()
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
        // 窗口阴影即使已从画面中排除，仍会让系统在静止时不停送来相同的帧。
        bar.hasShadow = false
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
            panel.hasShadow = false
            previewPanel = panel
            let button = floatingPanel(ScrollAutoButton(session: self), size: ScrollAutoButton.size, origin: .zero, darkHUD: true)
            button.contentView?.addTrackingArea(NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: hoverTarget))
            button.level = bar.level
            button.animationBehavior = .none
            button.isMovableByWindowBackground = false
            button.hasShadow = false
            autoButton = button
            syncAutoButton()
        }
        let hotKeyIDs = keys.map { registerHotKeys(on: $0) } ?? []
        defer {
            showSeamTools = false
            autoScrolling = false
            permissionWait?.cancel()
            hoverWait?.cancel()
            autoButton?.orderOut(nil)
            autoButton?.contentView = nil
            autoButton?.close()
            autoButton = nil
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
        let overlayIDs = Self.validOverlayIDs([borderPanel?.windowNumber, bar.windowNumber, previewPanel?.windowNumber, autoButton?.windowNumber])
        let captureSource: CaptureSource
        if source.filter.style == .display, let displayID = screen.displayID {
            captureSource = await Self.excludingOwnOverlays(
                from: source, displayID: displayID, overlayIDs: overlayIDs,
                hideDesktopIcons: hideDesktopIcons, excludeOwnApp: excludeOwnApp)
        } else {
            captureSource = source
        }
        let feed = ScrollFeed { [weak self] in
            Task { @MainActor in self?.wake() }
        }
        self.feed = feed
        var tracked = (time: DispatchTime.now(), position: 0, speed: 0.0)
        defer {
            self.feed = nil
            feed.stop()
        }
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
                        try await feed.start(captureSource)
                        if try feed.take() {
                            let time = DispatchTime.now()
                            let frame = try await captureSource.screenshot()
                            // 取图期间按了暂停、撤销或完成，画面可能已被弹窗盖住，不能再拼进去。
                            if !paused && !done {
                                switch try await mosaic.track(frame, through: lostFrames == 0 ? feed.bridge : []) {
                                case .aligned:
                                    feed.forget(before: time)
                                    found()
                                    let progress = try await update(mosaic)
                                    let elapsed = max(0.001, Double(time.uptimeNanoseconds - tracked.time.uptimeNanoseconds) / 1e9)
                                    let speed = Double(abs(progress.position - tracked.position)) / elapsed
                                    let extent = progress.axis.horizontal ? frame.width : frame.height
                                    // 自动滚动靠画面反馈推进，同样不等待。
                                    feed.rest(until: time + (autoScrolling ? 0 : Self.pause(extent: extent, speed: speed, before: tracked.speed)))
                                    tracked = (time, progress.position, speed)
                                case .lost(let direction):
                                    lost(direction)
                                    feed.rest(until: time)
                                }
                            }
                        } else if ready {
                            try await update(mosaic)
                        }
                    }
                } catch {
                    if !ready { throw error }
                    paused = true
                    status = tr("已暂停，可继续或完成")
                }
                // 暂停期间不取帧，系统也不必继续采集。
                if paused { feed.stop() }
                await waitForNextFrame()
            }
            try Task.checkCancellation()
            if cancelled { throw CancellationError() }
            // 按下完成时画面可能刚滚动过，补拍确认末尾已接上。接不上就先提示，再按一次完成则保留已截部分。
            if paused || matchFailed { break }
            var attached = false
            for _ in 0..<Self.lostFrameLimit where !attached {
                guard let frame = try? await captureSource.screenshot() else { attached = true; break }
                switch try? await mosaic.track(frame, through: lostFrames == 0 ? feed.bridge : []) {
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
    @discardableResult
    private func update(_ mosaic: ScrollMosaic) async throws -> ScrollMosaic.Progress {
        let progress = await mosaic.progress
        if axis != progress.axis {
            if axis.horizontal != progress.axis.horizontal, let frame = placePreview?(progress.axis.horizontal) {
                previewPanel?.setFrame(frame, display: true)
                syncAutoButton()
            }
            axis = progress.axis
        }
        if canUndo != progress.canUndo { canUndo = progress.canUndo }
        if let old = previewed?.progress, old.position != progress.position, notice != nil,
            noticed.duration(to: .now) > .seconds(1) { notice = nil }
        // 预览最多每秒刷新约 10 次，把时间留给取帧。画面停下后仍会补上最后一次。
        let stale = previewed.map { $0.progress != progress } ?? true
        previewStale = stale
        if previewed.map({ stale && (paused || $0.time.duration(to: .now) >= .milliseconds(90)) }) ?? true {
            let size = previewPanel?.frame.size ?? CGSize(width: ScrollOverlayLayout.previewCross, height: 400)
            preview = try await mosaic.glimpse(
                ratio: progress.axis.horizontal ? size.width / size.height : size.height / size.width)
            previewed = (progress, .now)
            previewStale = false
            ready = true
            // 长度与预览同步刷新，避免每帧都重画控制条。
            let label = "\(progress.length) px"
            if status != label { status = label }
        }
        advanceAutoScroll(progress)
        return progress
    }
}

struct ScrollControls: View {
    @ObservedObject var session: ScrollCapture
    private var hint: String {
        if session.recovery { return tr("对上后自动继续") }
        return session.autoScrolling ? tr("指针移出选区即停止") : tr("↩ 完成 · Esc 取消")
    }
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
                Text(session.notice ?? hint).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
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

final class HoverTarget: NSResponder {
    var changed: ((Bool) -> Void)?
    override func mouseEntered(with event: NSEvent) { changed?(true) }
    override func mouseExited(with event: NSEvent) { changed?(false) }
}

struct ScrollAutoButton: View {
    static let size = CGSize(width: 150, height: 44)
    @ObservedObject var session: ScrollCapture
    var body: some View {
        BarPillButton(
            symbol: "arrow.\(session.axis).circle", label: tr("自动滚动"), title: tr("停留或点按开始自动滚动")
        ) { session.toggleAutoScroll() }
            .disabled(!session.ready || session.edit != nil)
            .padding(4)
            .darkHUDSurface(Capsule(), shadow: false)
            .foregroundStyle(Color.white.opacity(0.95))
            .environment(\.appearsActive, true)
            .environment(\.colorScheme, .dark)
            .frame(width: Self.size.width, height: Self.size.height)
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
