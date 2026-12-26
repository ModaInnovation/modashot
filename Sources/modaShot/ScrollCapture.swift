import AppKit
import Carbon.HIToolbox
import ModaDesign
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
    var chevronSymbol: String { "chevron." + String(describing: self) }
    var circleSymbol: String { "arrow." + String(describing: self) + ".circle" }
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

    enum ShiftResult: Equatable {
        case moved(Int)
        case still
        case ambiguous
        case unmatched
    }
    enum PreferredDirection { case ahead, behind }
    private enum SearchOutcome {
        case matched(shift: Int, score: Double)
        case ambiguous
        case unmatched
    }

    // 两帧间原样不动、且带内容的首尾行数，即固定的顶栏和底栏。
    // 跳过右侧滚动条列，并对半透明毛玻璃顶栏的统一亮度微漂留出容差；
    // 任何内列高对比变化、内列边缘变化或纯平滑行的局部改动都会终止固定栏判定。
    private func fixedBars(_ next: StripSamples) -> (head: Int, tail: Int) {
        let innerCount = Self.inner.count
        let innerEdgeEnd = Self.inner.upperBound - 1
        func count(_ line: (Int) -> Int) -> Int {
            var count = 0
            var detailed = false
            while count < length * 2 / 5 {
                let row = line(count)
                var same = 0
                var edgeCount = 0
                var valid = true
                for lane in Self.inner {
                    let diff = abs(value(row, lane) - next.value(row, lane))
                    if diff >= 16 { valid = false; break }
                    if diff < 6 { same += 1 }
                    if lane < innerEdgeEnd {
                        let e1 = edge(row, lane), e2 = next.edge(row, lane)
                        if abs(e1) >= 6 || abs(e2) >= 6 { edgeCount += 1 }
                        if abs(e1 - e2) >= 6 { valid = false; break }
                    }
                }
                guard valid, same * 100 >= innerCount * 94, edgeCount > 0 || same == innerCount else { break }
                if count > 0, !detailed {
                    detailed = Self.inner.contains { abs(value(row, $0) - value(line(count - 1), $0)) >= 6 }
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
        // 半透明顶栏会随内容变色，仍按原比例留出边缘；短选区不再过度裁切。
        let margin = max(2, length / 12)
        let trimmed = max(margin, bars.head)..<(length - max(margin, bars.tail))
        let lines = trimmed.count >= 32 ? trimmed : bars.head..<(length - bars.tail)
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

    // 返回 next 相对当前帧的位移，内容向下或向右推进为正。
    func shift(
        to next: StripSamples, tolerance: Double = matchTolerance, preferred: PreferredDirection? = nil
    ) -> ShiftResult {
        guard length == next.length, length >= 48 else { return .unmatched }
        if bytes == next.bytes { return .still }
        let bars = fixedBars(next)
        // 上下大半画面原样不动，是中间弹出了内容，不是滚动。
        if (bars.head + bars.tail) * 4 >= length * 3 || length - bars.head - bars.tail < 48 { return .still }
        let area = scrollingArea(next, bars: bars)
        guard !area.lanes.isEmpty else {
            // 变化只在首尾边缘或滚动条上。
            let touched = Self.inner.filter { lane in
                (0..<length).contains { abs(value($0, lane) - next.value($0, lane)) >= 6 }
            }
            if touched.isEmpty || mostlyStill(next, touched, 0..<length) { return .still }
            return detailed.count < 12 || next.detailed.count < 12 ? .ambiguous : .unmatched
        }
        let ahead = Self.search(self, next, lanes: area.lanes, lines: area.lines, tolerance: tolerance)
        let behind = Self.search(next, self, lanes: area.lanes, lines: area.lines, tolerance: tolerance)
        switch (ahead, behind) {
        case let (.matched(aShift, aScore), .matched(bShift, bScore)):
            if preferred == .ahead { return bScore + 0.03 < aScore ? .moved(-bShift) : .moved(aShift) }
            if preferred == .behind { return aScore + 0.03 < bScore ? .moved(aShift) : .moved(-bShift) }
            guard abs(aScore - bScore) > 0.01 else { return .ambiguous }
            return aScore < bScore ? .moved(aShift) : .moved(-bShift)
        case let (.matched(aShift, _), .ambiguous):
            return preferred == .behind ? .ambiguous : .moved(aShift)
        case let (.ambiguous, .matched(bShift, _)):
            return preferred == .ahead ? .ambiguous : .moved(-bShift)
        case let (.matched(aShift, _), .unmatched): return .moved(aShift)
        case let (.unmatched, .matched(bShift, _)): return .moved(-bShift)
        case (.ambiguous, _), (_, .ambiguous):
            return mostlyStill(next, area.lanes, area.lines) ? .still : .ambiguous
        case (.unmatched, .unmatched):
            return mostlyStill(next, area.lanes, area.lines) ? .still : .unmatched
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

    private static func detailCount(_ rows: [Int], in range: Range<Int>) -> Int {
        func index(_ bound: Int) -> Int {
            var low = 0
            var high = rows.count
            while low < high {
                let middle = (low + high) / 2
                if rows[middle] < bound { low = middle + 1 } else { high = middle }
            }
            return low
        }
        return max(0, index(range.upperBound) - index(range.lowerBound))
    }

    // 约 18 条稀疏列、沿滚动方向抽样，只在最佳得分仍明显高于匹配阈值时否定。
    func sparseLanesReject(_ next: StripSamples, lanes: [Int]? = nil, lines: Range<Int>? = nil) -> Bool {
        guard length == next.length, length >= 48 else { return true }
        let useLanes = lanes ?? Array(Self.inner)
        let useLines = lines ?? 0..<length
        guard !useLanes.isEmpty, useLines.count >= 24 else { return false }
        let stride = max(1, useLanes.count / 18)
        let sparse = useLanes.enumerated().compactMap { $0.offset % stride == 0 ? $0.element : nil }
        let maxShift = min(length * 7 / 10, useLines.count - max(24, length / 8))
        guard maxShift >= 1, sparse.count >= 4 else { return false }
        let lineStep = max(1, useLines.count / 40)
        func bestScore(forward: Bool) -> Double {
            var best = Double.infinity
            for shift in 1...maxShift {
                var sum = 0
                var count = 0
                var line = useLines.lowerBound
                while line + shift < useLines.upperBound {
                    let aLine = forward ? line + shift : line
                    let bLine = forward ? line : line + shift
                    if useLines.contains(aLine), useLines.contains(bLine) {
                        for lane in sparse {
                            sum += abs(value(aLine, lane) - next.value(bLine, lane))
                            count += 1
                        }
                    }
                    line += lineStep
                }
                if count >= 24 {
                    best = min(best, Double(sum) / Double(count * 255))
                    if best <= Self.matchTolerance { return best }
                }
            }
            return best
        }
        let ahead = bestScore(forward: true)
        if ahead <= Self.matchTolerance { return false }
        let behind = bestScore(forward: false)
        // 宽松阈值：稀疏比对仍接近可匹配时放行，避免误伤正常失配恢复。
        return min(ahead, behind) > 0.36
    }

    private static func search(
        _ first: StripSamples, _ second: StripSamples, lanes: [Int], lines: Range<Int>, tolerance: Double
    ) -> SearchOutcome {
        // 大段留白或低细节区域暂时保持，不误报断开。
        guard detailCount(first.detailed, in: lines) >= 12,
            detailCount(second.detailed, in: lines) >= 12
        else { return .ambiguous }
        // 保留足够的重叠区域，避免重复内容在大位移下被误判为有效接缝。
        let maxShift = min(first.length * 7 / 10, lines.count - max(24, first.length / 8))
        guard maxShift >= 1 else { return .unmatched }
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
            shift == 0 ? Double.infinity : score(first, second, shift, grids: coarse, lines: lines, probes: 48)
        }
        // 表格每隔一行就有一个相似位置，粗搜选出的局部最低点都要逐级复核，不能只看前几名。
        let valleys = (1...maxShift).filter { shift in
            costs[shift] < 0.9 && costs[shift] <= costs[shift - 1] && (shift == maxShift || costs[shift] <= costs[shift + 1])
        }.sorted { costs[$0] < costs[$1] }.prefix(48)
        guard !valleys.isEmpty else { return .unmatched }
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
        guard best.score < tolerance else { return .unmatched }
        // 重复的空白、聊天行或表格线可能产生多个相同偏移，安静等待更有辨识度的下一帧。
        guard runnerUp > best.score + 0.01 else { return .ambiguous }
        return .matched(shift: best.shift, score: best.score)
    }
}

enum ScrollError: LocalizedError, Equatable {
    case limitReached
    var errorDescription: String? {
        switch self {
        case .limitReached: tr("已达到长图尺寸上限，请完成截图。")
        }
    }
}

// 边滚边把新内容写到长图画布的最终位置，完成时直接引用画布，不需要再合成一遍。
actor ScrollMosaic {
    private struct Step {
        let frame: ScrollPixels
        let sample: StripSamples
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
        // 重复行或大段留白暂时无法区分偏移，安静保持当前状态，不提示往回滚。
        case hold
        // 与已截内容失去重叠，附带能接回去的滚动方向。还没识别出方向时为空。
        case lost(ScrollAxis?)
    }
    private(set) var axis: ScrollAxis
    // 最近一次对上的画面。position 与 offset 同一坐标，可以超前或落后于拼接末端。
    // exact 为假时来自采集流，颜色略有偏差，只用来推算位移。
    private var cursor: (frame: ScrollPixels, sample: StripSamples, position: Int, exact: Bool)?
    private var movedForward: Bool?
    private var isLost = false
    private var anchors: [(sample: StripSamples, offset: Int)] = []
    private var movingCross: [Bool] = []
    private var lastProfile: [UInt8]?
    private var fixedLanes = Array(repeating: false, count: StripSamples.lanes)
    private var bars = (head: 0, tail: 0)
    private var previous: StripSamples?
    private var last: ScrollPixels?
    private var canvas: ScrollPixels?
    // 缩小的长图，与画布同步更新，实时预览只取其中一段。
    private var small: (pixels: ScrollPixels, context: CGContext, scale: CGFloat)?
    // 画布沿滚动方向的上限与当前已分配容量。
    private var limit = 0
    private var capacity = 0
    private var canvasColorSpace: CGColorSpace = ScrollPixels.defaultColorSpace
    private let maxLength: Int?
    private let temporaryDirectory: URL
    private var joins = 0
    private var steps: [Step] = []
    private var offset = 0
    private var start = 0
    // 最多 14 帧桥接链的总搜索预算，避免快速滚动失锁时长时间占满 CPU。
    // Debug 下单帧完整搜索可能超过百毫秒；预算需覆盖正常多帧恢复，同时截断失配长链。
    static let defaultBridgeMatchBudget = Duration.milliseconds(1800)
    private(set) var bridgeMatchBudget = ScrollMosaic.defaultBridgeMatchBudget
    private(set) var lastBridgeSearch = Duration.zero
    init(_ axis: ScrollAxis, maxLength: Int? = nil, temporaryDirectory: URL = FileManager.default.temporaryDirectory) {
        self.axis = axis
        self.maxLength = maxLength
        self.temporaryDirectory = temporaryDirectory
    }
    func setBridgeMatchBudget(_ budget: Duration) { bridgeMatchBudget = budget }
    var allocatedLength: Int { capacity }
    static func initialCapacity(viewport: Int, limit: Int) -> Int {
        min(limit, max(viewport, viewport * 4))
    }
    static func nextCapacity(current: Int, required: Int, limit: Int) -> Int {
        var next = max(current, 1)
        while next < required && next < limit {
            let doubled = next.multipliedReportingOverflow(by: 2)
            next = doubled.overflow ? limit : min(limit, doubled.partialValue)
        }
        return min(limit, max(next, required))
    }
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
        guard total <= limit else { throw ScrollError.limitReached }
    }
    private func canvasPixels(
        cross: Int, length: Int, horizontal: Bool? = nil, colorSpace: CGColorSpace? = nil
    ) throws -> ScrollPixels {
        let isHorizontal = horizontal ?? self.horizontal
        guard let pixels = ScrollPixels(
            width: isHorizontal ? length : cross, height: isHorizontal ? cross : length, onDisk: true,
            colorSpace: colorSpace ?? canvasColorSpace, temporaryDirectory: temporaryDirectory
        ) else { throw ShotError(tr("无法分配长图内存。")) }
        return pixels
    }
    private func makeSmallCanvas(
        cross: Int, length: Int, horizontal: Bool? = nil, colorSpace: CGColorSpace? = nil
    ) throws -> (pixels: ScrollPixels, context: CGContext, scale: CGFloat) {
        let scale = min(1, CGFloat(Self.glimpseCross) / CGFloat(cross))
        let pixels = try canvasPixels(
            cross: max(1, Int(CGFloat(cross) * scale)),
            length: max(1, Int(ceil(CGFloat(length) * scale))),
            horizontal: horizontal, colorSpace: colorSpace)
        guard let g = pixels.context else { throw ShotError(tr("无法分配长图内存。")) }
        g.interpolationQuality = .low
        g.translateBy(x: 0, y: CGFloat(pixels.height))
        g.scaleBy(x: 1, y: -1)
        return (pixels, g, scale)
    }
    // frame 的起点位于长图的 position，写入其中 rows 这一段。
    private func place(_ frame: ScrollPixels, _ rows: Range<Int>, at position: Int) {
        guard let canvas, !rows.isEmpty else { return }
        let width = cross(frame)
        canvas.copy(rect(rows.lowerBound, rows.count, extent: extent(frame), cross: width), from: frame,
            at: rect(position + rows.lowerBound, rows.count, extent: capacity, cross: width).origin)
        sketch(frame, rows, at: position)
    }
    private func sketch(_ frame: ScrollPixels, _ rows: Range<Int>, at position: Int) {
        guard let small, !rows.isEmpty, position + rows.upperBound <= capacity else { return }
        let width = cross(frame)
        let box = rect(position + rows.lowerBound, rows.count, extent: capacity, cross: width)
        // 边界取整像素，片段交界处才不会透出底色。
        let x = (box.minX * small.scale).rounded(), y = (box.minY * small.scale).rounded()
        let target = CGRect(
            x: x, y: y,
            width: horizontal ? (box.maxX * small.scale).rounded() - x : CGFloat(small.pixels.width),
            height: horizontal ? CGFloat(small.pixels.height) : (box.maxY * small.scale).rounded() - y)
        guard let part = frame.image(rect(rows.lowerBound, rows.count, extent: extent(frame), cross: width)) else { return }
        small.context.drawUpright(part, in: target)
    }

    // 方向确定或改变时重建画布，按约 4 倍视口起步，随滚动翻倍扩容。
    private func open(_ frame: ScrollPixels, axis targetAxis: ScrollAxis? = nil) throws {
        let nextAxis = targetAxis ?? axis
        let nextHorizontal = nextAxis.horizontal
        let width = nextHorizontal ? frame.height : frame.width
        let frameExtent = nextHorizontal ? frame.width : frame.height
        let hardLimit = min(60000, 64_000_000 / width)
        let nextLimit = maxLength.map { min(hardLimit, $0) } ?? hardLimit
        guard frameExtent <= nextLimit else { throw ScrollError.limitReached }
        let nextColorSpace = frame.colorSpace
        let initial = Self.initialCapacity(viewport: frameExtent, limit: nextLimit)
        let newCanvas = try canvasPixels(cross: width, length: initial, horizontal: nextHorizontal, colorSpace: nextColorSpace)
        let newSmall = try makeSmallCanvas(cross: width, length: initial, horizontal: nextHorizontal, colorSpace: nextColorSpace)
        axis = nextAxis
        limit = nextLimit
        canvasColorSpace = nextColorSpace
        canvas = newCanvas
        small = newSmall
        capacity = initial
        place(frame, 0..<frameExtent, at: 0)
    }
    private func ensureCapacity(_ required: Int) throws {
        try validate(required)
        guard required > capacity else { return }
        guard let oldCanvas = canvas, let last else { throw ShotError(tr("无法分配长图内存。")) }
        let width = cross(last)
        let newCapacity = Self.nextCapacity(current: capacity, required: required, limit: limit)
        let newCanvas = try canvasPixels(cross: width, length: newCapacity)
        let newSmall = try makeSmallCanvas(cross: width, length: newCapacity)
        let fromBox = rect(0, length, extent: capacity, cross: width)
        let toBox = rect(0, length, extent: newCapacity, cross: width)
        newCanvas.copy(fromBox, from: oldCanvas, at: toBox.origin)
        if let snapshot = newCanvas.image(toBox) {
            let x = (toBox.minX * newSmall.scale).rounded(), y = (toBox.minY * newSmall.scale).rounded()
            let target = CGRect(
                x: x, y: y,
                width: horizontal ? (toBox.maxX * newSmall.scale).rounded() - x : CGFloat(newSmall.pixels.width),
                height: horizontal ? CGFloat(newSmall.pixels.height) : (toBox.maxY * newSmall.scale).rounded() - y)
            newSmall.context.drawUpright(snapshot, in: target)
        }
        canvas = newCanvas
        small = newSmall
        capacity = newCapacity
    }
    private func seamCut(start: Int, shift: Int, lead: Int, trail: Int, extent: Int) throws -> Int {
        // 接缝取重叠区中间，同时避开两帧里固定的顶栏和底栏，否则它们会印进正文。
        let low = max(lead + shift, start + 1)
        let high = extent - trail
        let middle = (extent + shift) / 2
        let cut = low <= high ? min(max(middle, low), high) : middle
        guard cut > start else { throw ShotError(tr("无法拼接图片。")) }
        return cut
    }
    private func seam(_ step: Step, extent: Int) throws -> Int {
        try seamCut(start: step.start, shift: step.shift, lead: step.lead, trail: step.trail, extent: extent)
    }
    private func shift(
        from first: StripSamples, to second: StripSamples, axis targetAxis: ScrollAxis, preferForward: Bool
    ) -> StripSamples.ShiftResult {
        let preferred: StripSamples.PreferredDirection? = preferForward ? (targetAxis.backward ? .behind : .ahead) : nil
        let result = first.shift(to: second, preferred: preferred)
        if case .moved(let delta) = result { return .moved(targetAxis.backward ? -delta : delta) }
        return result
    }
    private func shift(from first: StripSamples, to second: StripSamples, preferForward: Bool) -> StripSamples.ShiftResult {
        shift(from: first, to: second, axis: axis, preferForward: preferForward)
    }
    private func begin(_ frame: ScrollPixels, _ sample: StripSamples) throws {
        try open(frame)
        last = frame
        previous = sample
        cursor = (frame, sample, 0, true)
        isLost = false
        anchors = []
        movingCross = Array(repeating: false, count: cross(frame))
    }
    private func applyCommit(_ frame: ScrollPixels, _ sample: StripSamples, shift: Int, motion: StripSamples.Motion, cut: Int) {
        guard let last, let previous else { return }
        let step = Step(frame: last, sample: previous, start: start, shift: shift,
            lead: axis.backward ? motion.tail : motion.head, trail: axis.backward ? motion.head : motion.tail)
        markMovement(from: last, to: frame)
        steps.append(step)
        let bytes = max(1, last.rowBytes * last.height)
        let capacity = max(1, min(8, 32_000_000 / bytes))
        if steps.count > capacity { steps.removeFirst(steps.count - capacity) }
        anchors.append((previous, offset))
        if anchors.count > 3 { anchors.removeFirst(anchors.count - 3) }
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
    private func commit(_ frame: ScrollPixels, _ sample: StripSamples, shift: Int) throws {
        guard let previous else { return }
        try ensureCapacity(length + shift)
        let motion = previous.motion(to: sample, shift: axis.backward ? -shift : shift)
        let lead = axis.backward ? motion.tail : motion.head
        let trail = axis.backward ? motion.head : motion.tail
        let cut = try seamCut(start: start, shift: shift, lead: lead, trail: trail, extent: sample.length)
        applyCommit(frame, sample, shift: shift, motion: motion, cut: cut)
    }
    // 截图较慢，突然快速滚动时可能已失去重叠。两阶段执行：先只读模拟整条桥接链与最终精确帧，通过后再原子提交。
    func track(_ image: CGImage, through bridge: [CVPixelBuffer] = [], recovering: Bool = false) throws -> Tracking {
        guard let frame = ScrollPixels(image) else { throw ShotError(tr("无法分析截图。")) }
        let direct = try track(frame, recovering: recovering)
        guard case .lost = direct, !bridge.isEmpty, let last, let previous, let initialCursor = cursor else { return direct }
        struct PlannedCommit {
            let frame: ScrollPixels
            let sample: StripSamples
            let shift: Int
            let motion: StripSamples.Motion
            let cut: Int
        }
        struct BridgeState {
            var axis: ScrollAxis
            var flippedAxis: Bool
            var offset: Int
            var start: Int
            var previous: StripSamples
            var cursor: (frame: ScrollPixels, sample: StripSamples, position: Int, exact: Bool)
            var movedForward: Bool?
            var commits: [PlannedCommit]
        }
        func simulateSettle(_ state: inout BridgeState) throws {
            guard state.cursor.position > state.offset else { return }
            var amount = state.cursor.position - state.offset
            if case .moved(let direct) = shift(
                from: state.previous, to: state.cursor.sample, axis: state.axis, preferForward: false),
                abs(direct - amount) <= 3, direct > 0 { amount = direct }
            let extent = state.cursor.sample.length
            try validate(state.offset + state.previous.length + amount)
            let motion = state.previous.motion(to: state.cursor.sample, shift: state.axis.backward ? -amount : amount)
            let lead = state.axis.backward ? motion.tail : motion.head
            let trail = state.axis.backward ? motion.head : motion.tail
            let cut = try seamCut(start: state.start, shift: amount, lead: lead, trail: trail, extent: extent)
            state.commits.append(PlannedCommit(
                frame: state.cursor.frame, sample: state.cursor.sample, shift: amount, motion: motion, cut: cut))
            state.offset += amount
            state.start = cut - amount
            state.previous = state.cursor.sample
            state.cursor = (state.cursor.frame, state.cursor.sample, state.offset, true)
        }
        func simulateStep(
            _ state: inout BridgeState, frame: ScrollPixels, sample: StripSamples, exact: Bool
        ) throws -> (aligned: Bool, matched: Bool) {
            var position: Int
            switch shift(
                from: state.cursor.sample, to: sample, axis: state.axis,
                preferForward: state.offset > 0 && state.movedForward == true)
            {
            case .moved(let moved):
                position = state.cursor.position + moved
                state.movedForward = moved > 0
            case .still:
                position = state.cursor.position
            case .ambiguous, .unmatched:
                return (false, false)
            }
            if state.offset == 0 && position < 0 {
                state.axis = state.axis.opposite
                state.flippedAxis = !state.flippedAxis
                position = -position
                state.movedForward = state.movedForward.map { !$0 }
                state.cursor = (last, previous, 0, true)
            }
            let extent = sample.length
            if state.cursor.position > state.offset,
                position - state.offset > (state.cursor.exact ? extent / 2 : extent * 9 / 10)
            {
                try simulateSettle(&state)
            }
            state.cursor = (frame, sample, position, exact)
            if exact, position - state.offset >= extent / 4 {
                try simulateSettle(&state)
            }
            return (true, true)
        }
        let frameSample = try StripSamples(frame, horizontal: horizontal)
        var sim = BridgeState(
            axis: axis, flippedAxis: false, offset: offset, start: start,
            previous: previous, cursor: initialCursor, movedForward: movedForward, commits: [])
        var validated: BridgeState?
        let searchStarted = ContinuousClock.now
        let deadline = searchStarted + bridgeMatchBudget
        var recoveredBridge = false
        for buffer in bridge {
            // 尚未接上任何桥接帧时遵守总预算；已经恢复重叠后继续走完剩余链路，避免截断正常失配恢复。
            if !recoveredBridge, ContinuousClock.now >= deadline { break }
            guard let step = ScrollPixels(buffer), step.width == last.width, step.height == last.height else { continue }
            // 桥接帧先比尺寸与轻量指纹，静止或重复帧不必进入亮度采样。
            if step.hasSamePixels(as: sim.cursor.frame) { continue }
            let sample = try StripSamples(step, horizontal: horizontal)
            if sim.cursor.sample.sparseLanesReject(sample) { continue }
            guard case .moved = shift(
                from: sim.cursor.sample, to: sample, axis: sim.axis,
                preferForward: sim.offset > 0 && sim.movedForward == true)
            else { continue }
            var nextSim = sim
            guard (try? simulateStep(&nextSim, frame: step, sample: sample, exact: false).aligned) == true else { break }
            sim = nextSim
            recoveredBridge = true
            // 预算只限制是否继续试下一帧；已经接上的桥接步仍要尝试最终精确帧。
            var finalAttempt = sim
            do {
                if try simulateStep(&finalAttempt, frame: frame, sample: frameSample, exact: true).aligned {
                    validated = finalAttempt
                    break
                }
            } catch {
                // 目标精确帧已匹配但超出画布限制：未改动任何状态，直接向上抛出。
                throw error
            }
        }
        lastBridgeSearch = searchStarted.duration(to: .now)
        guard let plan = validated else { return direct }
        let oldAxis = axis
        let oldCanvas = canvas
        let oldSmall = small
        let oldCapacity = capacity
        let oldLimit = limit
        let oldColorSpace = canvasColorSpace
        do {
            if plan.flippedAxis {
                try open(last, axis: plan.axis)
                cursor = (last, previous, 0, true)
            }
            if !plan.commits.isEmpty {
                try ensureCapacity(plan.offset + plan.previous.length)
            }
        } catch {
            axis = oldAxis
            canvas = oldCanvas
            small = oldSmall
            capacity = oldCapacity
            limit = oldLimit
            canvasColorSpace = oldColorSpace
            cursor = initialCursor
            throw error
        }
        for item in plan.commits {
            applyCommit(item.frame, item.sample, shift: item.shift, motion: item.motion, cut: item.cut)
        }
        cursor = plan.cursor
        movedForward = plan.movedForward
        isLost = false
        return .aligned
    }
    // 连续跟踪画面位置。往回看不会报错，超出末端四分之一屏才落一块，避免产生大量细碎接缝。
    func track(_ frame: ScrollPixels, exact: Bool = true, recovering: Bool = false) throws -> Tracking {
        // 画面未变时复用上一帧采样，避免静止阶段重复做全图亮度统计。
        if last != nil, previous != nil, let current = cursor,
            current.frame.hasSamePixels(as: frame)
        {
            let position = current.position
            let extent = current.sample.length
            if current.position > offset, position - offset > (current.exact ? extent / 2 : extent * 9 / 10) {
                try settle()
            }
            cursor = (frame, current.sample, position, exact)
            isLost = false
            if exact, position - offset >= extent / 4 { try settle() }
            return .aligned
        }
        var sample = try StripSamples(frame, horizontal: horizontal)
        guard let last, let previous, let current = cursor else {
            try begin(frame, sample)
            return .aligned
        }
        guard frame.width == last.width, frame.height == last.height else { return .lost(nil) }
        let previousMovedForward = movedForward
        let previousIsLost = isLost
        var resolved: Int?
        switch shift(from: current.sample, to: sample, preferForward: offset > 0 && movedForward == true) {
        case .moved(let moved):
            resolved = current.position + moved
            movedForward = moved > 0
        case .still:
            resolved = current.position
        case .ambiguous:
            return .hold
        case .unmatched:
            break
        }
        if resolved == nil, current.position != offset {
            switch shift(from: previous, to: sample, preferForward: false) {
            case .moved(let moved): resolved = offset + moved
            case .still: resolved = offset
            case .ambiguous: return .hold
            case .unmatched: break
            }
        }
        if resolved == nil, recovering || isLost {
            for anchor in anchors.reversed() {
                switch shift(from: anchor.sample, to: sample, preferForward: false) {
                case .moved(let moved) where anchor.offset + moved >= 0:
                    resolved = anchor.offset + moved
                    if let target = resolved, target != current.position { movedForward = target > current.position }
                case .still:
                    resolved = anchor.offset
                    if anchor.offset != current.position { movedForward = anchor.offset > current.position }
                default:
                    continue
                }
                if resolved != nil { break }
            }
        }
        var position: Int
        if let resolved {
            position = resolved
        } else if offset == 0 {
            let turned: (StripSamples, Int)?
            do {
                turned = try turn(from: last, to: frame)
            } catch {
                movedForward = previousMovedForward
                isLost = previousIsLost
                throw error
            }
            if let turned {
                (sample, position) = turned
                movedForward = true
            } else {
                isLost = true
                return .lost(movedForward.map { $0 ? axis.opposite : axis })
            }
        } else {
            isLost = true
            return .lost(movedForward.map { $0 ? axis.opposite : axis })
        }
        isLost = false
        // 第一块落定前方向仍可变，跟随用户实际滚动的方向。
        if offset == 0 && position < 0 {
            do {
                try open(last, axis: axis.opposite)
            } catch {
                movedForward = previousMovedForward
                isLost = previousIsLost
                throw error
            }
            position = -position
            movedForward = movedForward.map { !$0 }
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
        guard case .moved(let moved) = before.shift(to: after, tolerance: 0.12), moved != 0 else { return nil }
        let nextAxis: ScrollAxis = horizontal ? (moved > 0 ? .down : .up) : (moved > 0 ? .right : .left)
        try open(first, axis: nextAxis)
        previous = before
        cursor = (first, before, 0, true)
        isLost = false
        anchors.removeAll()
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
        if case .moved(let direct) = shift(from: previous, to: cursor.sample, preferForward: false),
            abs(direct - amount) <= 3, direct > 0 { amount = direct }
        try commit(cursor.frame, cursor.sample, shift: amount)
    }

    // 沿滚动轴压缩成 128 行，垂直方向保留逐像素精度，用于找出固定侧栏的边界。
    private static let profileLines = 128
    private func profile(_ frame: ScrollPixels) -> [UInt8] {
        frame.brightness(horizontal: horizontal, lines: Self.profileLines, lanes: nil)
    }
    private func markMovement(from first: ScrollPixels, to second: ScrollPixels) {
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
        let sample = step.sample
        steps.removeLast()
        joins -= 1
        offset -= step.shift
        anchors.removeAll { $0.offset >= offset }
        start = step.start
        place(step.frame, start..<sample.length, at: offset)
        last = step.frame
        previous = sample
        cursor = (step.frame, sample, offset, true)
        isLost = false
        lastProfile = nil
        movedForward = true
        return length
    }
    func adjust(_ delta: Int) throws -> Int {
        try? settle()
        guard var step = steps.last, let previous, let last else { return length }
        step.shift += delta
        guard step.shift > 0, step.shift < previous.length else { return length }
        try ensureCapacity(length + delta)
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
        guard let last, let previous, let cursor, self.small != nil else { throw ShotError(tr("没有可用的截图。")) }
        let width = cross(last)
        let extent = previous.length
        let total = min(limit, max(length, cursor.position + extent))
        if total > capacity { try ensureCapacity(total) }
        // 还没落块的内容从重叠区中间接上，盖住前一帧的固定底栏。
        if cursor.position > offset {
            sketch(cursor.frame, (extent - (cursor.position - offset)) / 2..<extent, at: cursor.position)
        }
        guard let small = self.small else { throw ShotError(tr("没有可用的截图。")) }
        let shown = min(total, max(1, Int(CGFloat(width) * ratio)))
        let end = min(total, max(shown, cursor.position + extent))
        let low = end - shown
        let part = rect(low, shown, extent: capacity, cross: width)
        let whole = CGRect(x: 0, y: 0, width: small.pixels.width, height: small.pixels.height)
        let box = (horizontal
            ? CGRect(x: (part.minX * small.scale).rounded(), y: 0,
                width: max(1, (part.width * small.scale).rounded(.down)), height: whole.height)
            : CGRect(x: 0, y: (part.minY * small.scale).rounded(), width: whole.width,
                height: max(1, (part.height * small.scale).rounded(.down)))).intersection(whole)
        // 画布还会继续更新，显示用的一段单独复制。
        guard let copy = ScrollPixels(
            width: Int(box.width), height: Int(box.height), onDisk: false, colorSpace: small.pixels.colorSpace
        ) else { throw ShotError(tr("长图生成失败。")) }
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
            capacity = 0
            start = 0
            offset = 0
            joins = 0
        }
        steps.removeAll()
        anchors.removeAll()
        isLost = false
        guard let last, let canvas else { throw ShotError(tr("没有可用的截图。")) }
        let content = try contentRange()
        var box = rect(0, length, extent: capacity, cross: cross(last))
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
    static let speedZoneSize = CGSize(width: 148, height: 124)
    static let compactSpeedZoneSize = CGSize(width: 124, height: 96)

    // 速度区固定放在选区内侧下部中央，避开控制条与预览；停下时不随光标位置跳边。
    static func speedZoneFrame(in region: CGRect, avoiding taken: [CGRect]) -> CGRect? {
        guard region.width >= 180, region.height >= 140 else { return nil }
        let sizes = region.width >= 260 && region.height >= 220
            ? [speedZoneSize, compactSpeedZoneSize]
            : [compactSpeedZoneSize]
        let margin: CGFloat = region.height >= 220 ? 22 : 14
        let obstacles = taken.filter { !$0.isEmpty }
        for size in sizes {
            let candidates = [
                CGPoint(x: region.midX - size.width / 2, y: region.minY + margin),
                CGPoint(x: region.midX - size.width / 2, y: region.midY - size.height / 2),
                CGPoint(x: region.midX - size.width / 2, y: region.maxY - margin - size.height),
                CGPoint(x: region.minX + 16, y: region.minY + margin),
                CGPoint(x: region.maxX - 16 - size.width, y: region.minY + margin),
                CGPoint(x: region.minX + 16, y: region.midY - size.height / 2),
                CGPoint(x: region.maxX - 16 - size.width, y: region.midY - size.height / 2),
            ]
            for origin in candidates {
                let frame = CGRect(origin: CGPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: size)
                if region.contains(frame), !obstacles.contains(where: { $0.intersects(frame) }) { return frame }
            }
        }
        return nil
    }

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

// CleanShot X 风格的穿透式速度区：顶部待机，越往下越快，移出即停，不瞬移指针。
struct AutoScroll {
    enum TickResult: Equatable {
        case idle
        case paused(normalizedY: Double)
        case standby(normalizedY: Double)
        case scroll(points: Int, normalizedY: Double, speed: Double)
        case stalled(moved: Bool, normalizedY: Double)
    }
    static let tickHz: Double = 30
    static let tickInterval = Duration.milliseconds(33)
    static let standbyBand: Double = 0.14
    static let minSpeed: Double = 45
    static let maxSpeed: Double = 460
    // 给懒加载留出时间，持续推进超过仍没有新内容才算到头。
    static let patience = Duration.seconds(2)

    private var residual: Double = 0
    private var furthest = 0
    private var moved = false
    private var lastMove: ContinuousClock.Instant?
    private var stalled: Bool?

    mutating func reset(position: Int = 0) {
        residual = 0
        furthest = position
        moved = false
        lastMove = nil
        stalled = nil
    }

    // Cocoa 屏幕坐标 maxY 在顶部、minY 在底部；归一化为顶部 t = 0、底部 t = 1。
    static func normalizedY(for pointer: CGPoint, in frame: CGRect) -> Double? {
        guard frame.height > 0,
            pointer.x >= frame.minX, pointer.x <= frame.maxX,
            pointer.y >= frame.minY, pointer.y <= frame.maxY
        else { return nil }
        return min(max(Double((frame.maxY - pointer.y) / frame.height), 0), 1)
    }

    static func speed(for t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        guard clamped >= standbyBand else { return 0 }
        let u = (clamped - standbyBand) / (1 - standbyBand)
        return minSpeed + (maxSpeed - minSpeed) * u * u
    }

    static func maxTickStep(for extent: CGFloat) -> Int {
        Int(min(24, max(4, (extent * 0.08).rounded())))
    }

    mutating func tick(
        pointer: CGPoint, in zoneFrame: CGRect, extent: CGFloat, position: Int,
        backpressured: Bool, dt: Double = 1.0 / tickHz, now: ContinuousClock.Instant = .now
    ) -> TickResult {
        guard let t = Self.normalizedY(for: pointer, in: zoneFrame) else {
            reset(position: position)
            return .idle
        }
        if backpressured {
            residual = 0
            if lastMove != nil { lastMove = now }
            return .paused(normalizedY: t)
        }
        let rate = Self.speed(for: t)
        guard rate > 0 else {
            residual = 0
            lastMove = nil
            stalled = nil
            return .standby(normalizedY: t)
        }
        if let stalled { return .stalled(moved: stalled, normalizedY: t) }
        if let anchor = lastMove {
            if position > furthest {
                furthest = position
                moved = true
                lastMove = now
            } else if now - anchor >= Self.patience {
                residual = 0
                stalled = moved
                return .stalled(moved: moved, normalizedY: t)
            }
        } else {
            furthest = position
            moved = false
            lastMove = now
        }
        let raw = residual + rate * dt
        let cap = Self.maxTickStep(for: extent)
        let emit = min(cap, Int(raw.rounded(.down)))
        residual = raw >= Double(cap) ? 0 : raw - Double(emit)
        return .scroll(points: emit, normalizedY: t, speed: rate)
    }

    static func wheel(_ axis: ScrollAxis, points: CGFloat) -> (vertical: Int32, horizontal: Int32) {
        let amount = Int32(axis.backward ? points : -points)
        return axis.horizontal ? (0, amount) : (amount, 0)
    }
}

// 采集流告知画面何时变化，静止时不产生任何开销。流的画面有色差，长图像素仍由单张截图取得，最近几帧只在截图对不上时用来推算位移。
final class ScrollFeed: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let framesPerSecond: CMTimeScale = 30
    static let kept = 14
    static let minKept = 4
    static let maxBridgeBytes = 128 * 1024 * 1024
    static let minBridgeIntervalNs: UInt64 = 30_000_000
    static func bridgeLimit(frameBytes: Int) -> Int {
        frameBytes > 0 ? min(kept, max(minKept, maxBridgeBytes / frameBytes)) : kept
    }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "modaShot.scroll", qos: .userInitiated)
    private let arrived: @Sendable () -> Void
    private var stream: SCStream?
    private var changed = false
    private var lastFingerprint: UInt64?
    private var lastBridgeAt: UInt64 = 0
    private var recent: [(time: DispatchTime, buffer: CVPixelBuffer, bytes: Int)] = []
    private var recentBytes = 0
    private var failure: Error?
    // 最早可以再次取图的时间。
    private var due = DispatchTime(uptimeNanoseconds: 0)

    init(arrived: @escaping @Sendable () -> Void) { self.arrived = arrived }

    var hasChange: Bool { lock.withLock { failure != nil || changed && .now() >= due } }
    var bufferedBytes: Int { lock.withLock { recentBytes } }

    func start(_ source: CaptureSource) async throws {
        guard lock.withLock({ stream == nil }) else { return }
        let config = source.configuration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        // ScreenCaptureKit 建议 queueDepth 不超过 8；桥接帧在锁外复制后脱离系统缓冲池。
        config.queueDepth = min(8, Self.kept + 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: Self.framesPerSecond)
        let next = SCStream(filter: source.filter, configuration: config, delegate: self)
        try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock {
            (stream, changed, lastFingerprint, lastBridgeAt, failure, recent, recentBytes) = (next, false, nil, 0, nil, [], 0)
        }
        do { try await next.startCapture() } catch {
            stop()
            throw error
        }
    }

    func stop() {
        let old = lock.withLock {
            defer { (stream, changed, lastFingerprint, lastBridgeAt, failure, recent, recentBytes) = (nil, false, nil, 0, nil, [], 0) }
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
    func forget(before time: DispatchTime) {
        lock.withLock {
            recent.removeAll { $0.time < time }
            recentBytes = recent.reduce(0) { $0 + $1.bytes }
        }
    }

    func rest(until time: DispatchTime) {
        let missed = lock.withLock {
            due = time
            return changed
        }
        // 处理期间到达的变化已经通知过，那时还没开始等，到时间要再叫一次。
        if missed { queue.asyncAfter(deadline: time, execute: arrived) }
    }

    private static func fingerprintLocked(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        @inline(__always) func mix(_ word: UInt64) {
            hash ^= word
            hash &*= 1_099_511_628_211
        }
        mix(UInt64(bitPattern: Int64(width)))
        mix(UInt64(bitPattern: Int64(height)))
        let sampleRows = min(height, 24)
        let sampleCols = min(width, 24)
        for ry in 0..<sampleRows {
            let y = min(height - 1, (ry * height + height / 2) / sampleRows)
            let rowOffset = y * bytesPerRow
            for cx in 0..<sampleCols {
                let x = min(width - 1, (cx * width + width / 2) / sampleCols)
                mix(UInt64(base.loadUnaligned(fromByteOffset: rowOffset + x * 4, as: UInt32.self)))
            }
        }
        return hash
    }

    private static func copyLocked(src: UnsafeRawPointer, width: Int, height: Int, srcStride: Int) -> CVPixelBuffer? {
        var copy: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &copy) == kCVReturnSuccess,
            let target = copy, CVPixelBufferLockBaseAddress(target, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        guard let dst = CVPixelBufferGetBaseAddress(target) else { return nil }
        let dstStride = CVPixelBufferGetBytesPerRow(target)
        let rowLength = min(srcStride, dstStride, width * 4)
        for row in 0..<height { memcpy(dst + row * dstStride, src + row * srcStride, rowLength) }
        return target
    }

    func ingestFrame(_ buffer: CVPixelBuffer, from sourceStream: SCStream? = nil, now: DispatchTime = .now()) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
            CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        let notifyAt: DispatchTime?
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            let srcStride = CVPixelBufferGetBytesPerRow(buffer)
            guard width > 0, height > 0, srcStride >= width * 4,
                let base = CVPixelBufferGetBaseAddress(buffer) else { return }
            let fingerprint = Self.fingerprintLocked(base: base, width: width, height: height, bytesPerRow: srcStride)
            let decision: (shouldCopy: Bool, notify: DispatchTime?) = lock.withLock {
                if let sourceStream, sourceStream !== self.stream { return (false, nil) }
                guard let previous = lastFingerprint else {
                    lastFingerprint = fingerprint
                    guard !changed else { return (false, nil) }
                    changed = true
                    return (false, due)
                }
                if fingerprint == previous {
                    return (false, nil)
                }
                lastFingerprint = fingerprint
                let elapsed = now.uptimeNanoseconds >= lastBridgeAt
                    ? now.uptimeNanoseconds - lastBridgeAt : Self.minBridgeIntervalNs
                if lastBridgeAt == 0 || elapsed >= Self.minBridgeIntervalNs {
                    lastBridgeAt = now.uptimeNanoseconds
                    return (true, nil)
                }
                guard !changed else { return (false, nil) }
                changed = true
                return (false, due)
            }
            if decision.shouldCopy {
                let stored = Self.copyLocked(src: base, width: width, height: height, srcStride: srcStride)
                notifyAt = lock.withLock {
                    if let sourceStream, sourceStream !== self.stream { return nil }
                    if let stored {
                        let storedBytes = CVPixelBufferGetBytesPerRow(stored) * CVPixelBufferGetHeight(stored)
                        recent.append((now, stored, storedBytes))
                        recentBytes += storedBytes
                        let limit = Self.bridgeLimit(frameBytes: storedBytes)
                        while recent.count > limit {
                            recentBytes -= recent.removeFirst().bytes
                        }
                    }
                    guard !changed else { return nil }
                    changed = true
                    return due
                }
            } else {
                notifyAt = decision.notify
            }
        }
        guard let time = notifyAt else { return }
        if time <= now { arrived() } else { queue.asyncAfter(deadline: time, execute: arrived) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let buffer = sampleBuffer.imageBuffer,
            let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
            let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        ingestFrame(buffer, from: stream)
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
    // 预览与失配宽限期靠它定时唤醒；画面静止且无待处理事项时休眠。
    static let refreshInterval = Duration.milliseconds(100)
    // 匀速滚动时每次推进约四分之一屏；加速或高速滚动时不等待，免得跳过太多而失去重叠。
    static func pause(extent: Int, speed: Double, before: Double) -> Double {
        if speed > before * 1.5 || speed > Double(extent) * 0.6 { return 0 }
        return min(0.1, Double(extent) / 4 / max(speed, 1))
    }
    // 连续多帧且持续超过宽限期仍无法对齐，才提示往回滚。
    static let lostFrameLimit = 3
    static let lostGracePeriod = Duration.milliseconds(450)
    static let lostCooldown: Double = 0.04
    static let inFlightBackpressure = Duration.milliseconds(120)
    static func shouldFailMatch(lostFrames: Int, sinceFirstLost elapsed: Duration) -> Bool {
        lostFrames >= lostFrameLimit && elapsed >= lostGracePeriod
    }
    static func shouldSettleOnFinish(lastTracking: ScrollMosaic.Tracking?, hasCommitted: Bool) -> Bool {
        switch lastTracking {
        case .lost: hasCommitted
        case .aligned, .hold, .none: true
        }
    }
    enum Edit { case undo, adjust(Int) }
    enum HotKeyAction: Equatable { case finish, cancel, undo }
    @Published var status = tr("准备中…")
    @Published private(set) var recovery = false
    @Published var ready = false
    @Published private(set) var limitReached = false
    var canTogglePause: Bool { ready && edit == nil && !limitReached }
    @Published var paused = false {
        didSet {
            if limitReached && !paused {
                paused = true
                return
            }
            (borderPanel?.contentView as? ScrollRegionBorderView)?.paused = paused
            if paused { autoScrolling = false } else { pausedForPermission = false }
            wake()
        }
    }
    func togglePause() {
        guard canTogglePause else { return }
        paused.toggle()
        if !paused {
            notice = nil
            if let length = previewed?.progress.length {
                status = "\(length) px"
            }
        }
    }
    @discardableResult
    func handleRuntimeError(_ error: Error) -> Bool {
        guard ready else { return false }
        let isLimit = (error as? ScrollError) == .limitReached
        if isLimit { limitReached = true }
        paused = true
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if isLimit {
            status = tr("已停止，请完成")
            notice = message.isEmpty ? tr("已达到长图尺寸上限，请完成截图。") : message
        } else {
            status = tr("已暂停，可继续或完成")
            notice = message.isEmpty ? nil : message
        }
        return true
    }
    @Published var matchFailed = false {
        didSet {
            (borderPanel?.contentView as? ScrollRegionBorderView)?.matchFailed = matchFailed
            if matchFailed { autoScrolling = false }
        }
    }
    @Published var showSeamTools = false
    @Published var showAutoScrollZone = true { didSet { if showAutoScrollZone != oldValue { syncSpeedZonePanel() } } }
    @Published private(set) var hasAutoScrollAccess = false
    @Published private(set) var speedZoneNormalizedY: Double?
    @Published private(set) var speedZoneStalled: Bool?
    @Published private(set) var speedZoneCompact = false
    @Published private(set) var preview: ScrollMosaic.Glimpse?
    @Published private(set) var recoveryAxis: ScrollAxis?
    @Published private(set) var autoScrolling = false
    @Published private(set) var notice: String? { didSet { noticed = .now } }
    private var noticed = ContinuousClock.now
    @Published var canAutoScroll = false
    @Published var canUndo = false
    @Published private(set) var edit: Edit?
    @Published private(set) var axis: ScrollAxis
    var done = false { didSet { wake() } }
    var cancelled = false
    private(set) var borderPanel: NSPanel?
    private(set) var controlPanel: NSPanel?
    private(set) var previewPanel: NSPanel?
    private(set) var speedZonePanel: NSPanel?
    private var speedZoneFrame: CGRect?
    private var pausedForPermission = false
    private nonisolated(unsafe) var speedTracker: Task<Void, Never>?
    // 放弃后仍留着已拼好的部分，恢复时接着滚动。
    private var mosaic: ScrollMosaic?
    private var placePreview: ((Bool) -> CGRect)?
    private var previewed: (progress: ScrollMosaic.Progress, time: ContinuousClock.Instant)?
    private var auto = AutoScroll()
    // 选区与控制条，屏幕坐标。
    private var scrollTarget: (region: CGRect, bar: CGRect)?
    private var permissionWait: Task<Void, Never>?
    private var lostFrames = 0
    private var firstLostAt: ContinuousClock.Instant?
    private var processingStartedAt: ContinuousClock.Instant?
    private var delay: Task<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    private var feed: ScrollFeed?
    private var previewStale = false
    init(_ axis: ScrollAxis) { self.axis = axis }
    deinit { speedTracker?.cancel() }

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
                guard !paused, previewStale || (lostFrames > 0 && !matchFailed) else { return }
                delay = Task { [weak self] in
                    try? await Task.sleep(for: Self.refreshInterval)
                    if !Task.isCancelled { self?.wake() }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
    }

    func toggleAutoScrollZone() {
        guard canAutoScroll, !limitReached else { return }
        showAutoScrollZone.toggle()
    }

    func requestAutoScrollPermission() {
        guard canAutoScroll, ready, edit == nil, !done, !limitReached else { return }
        if PostEventAccess.preflight() {
            hasAutoScrollAccess = true
            pausedForPermission = false
            paused = false
            syncSpeedZonePanel()
            return
        }
        // 首次点击才申请权限，指针经过不会意外弹出系统弹窗。
        paused = true
        pausedForPermission = true
        notice = tr("请先在系统设置中允许辅助功能")
        permissionWait?.cancel()
        permissionWait = Task { [weak self] in
            while !Task.isCancelled, !PostEventAccess.preflight() {
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, let self else { return }
            self.hasAutoScrollAccess = true
            self.notice = tr("已允许，可以开始自动滚动")
            self.syncSpeedZonePanel()
        }
        PostEventAccess.requestOrOpenSettings()
    }

    private func startSpeedTracker() {
        guard speedTracker == nil else { return }
        speedTracker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tickSpeedZone()
                do { try await Task.sleep(for: AutoScroll.tickInterval) } catch { return }
            }
        }
    }

    private func stopSpeedTracker() {
        speedTracker?.cancel()
        speedTracker = nil
    }

    private func clearSpeedZoneState() {
        autoScrolling = false
        speedZoneNormalizedY = nil
        speedZoneStalled = nil
        auto.reset(position: previewed?.progress.position ?? 0)
    }

    // 速度区保持在选区内固定位置，授权后穿透点击与滚轮，直接驱动指针下方的窗口。
    private func syncSpeedZonePanel() {
        guard let speedZonePanel, let scrollTarget else { return }
        let frame = ScrollOverlayLayout.speedZoneFrame(
            in: scrollTarget.region, avoiding: [scrollTarget.bar, previewPanel?.frame ?? .zero])
        speedZoneFrame = frame
        let available = frame != nil
        if canAutoScroll != available { canAutoScroll = available }
        let compact = (frame?.width ?? ScrollOverlayLayout.speedZoneSize.width) < 140
        if speedZoneCompact != compact { speedZoneCompact = compact }
        if let frame, showAutoScrollZone {
            if speedZonePanel.frame != frame { speedZonePanel.setFrame(frame, display: true) }
            speedZonePanel.alphaValue = 1
            speedZonePanel.ignoresMouseEvents = hasAutoScrollAccess
            if hasAutoScrollAccess { startSpeedTracker() } else { stopSpeedTracker() }
        } else {
            speedZonePanel.alphaValue = 0
            speedZonePanel.ignoresMouseEvents = true
            stopSpeedTracker()
            clearSpeedZoneState()
        }
    }

    private func tickSpeedZone() {
        guard showAutoScrollZone, hasAutoScrollAccess, let zoneFrame = speedZoneFrame,
            let scrollTarget, ready, !done, !limitReached else { return }
        let pointer = NSEvent.mouseLocation
        if pausedForPermission && paused,
            let t = AutoScroll.normalizedY(for: pointer, in: zoneFrame), t >= AutoScroll.standbyBand {
            pausedForPermission = false
            paused = false
        }
        let now = ContinuousClock.now
        let inFlightSlow = processingStartedAt.map { $0.duration(to: now) > Self.inFlightBackpressure } ?? false
        let backpressured = paused || matchFailed || edit != nil || done || lostFrames > 0 || inFlightSlow
        let extent = axis.horizontal ? scrollTarget.region.width : scrollTarget.region.height
        let result = auto.tick(
            pointer: pointer, in: zoneFrame, extent: extent,
            position: previewed?.progress.position ?? 0, backpressured: backpressured, now: now)
        switch result {
        case .idle:
            if autoScrolling { autoScrolling = false }
            if speedZoneNormalizedY != nil { speedZoneNormalizedY = nil }
            if speedZoneStalled != nil { speedZoneStalled = nil }
        case .paused(let t):
            if autoScrolling { autoScrolling = false }
            if speedZoneNormalizedY.map({ abs($0 - t) > 0.008 }) ?? true { speedZoneNormalizedY = t }
        case .standby(let t):
            if autoScrolling { autoScrolling = false }
            if speedZoneNormalizedY.map({ abs($0 - t) > 0.008 }) ?? true { speedZoneNormalizedY = t }
            if speedZoneStalled != nil { speedZoneStalled = nil }
        case .stalled(let moved, let t):
            if autoScrolling { autoScrolling = false }
            if speedZoneNormalizedY.map({ abs($0 - t) > 0.008 }) ?? true { speedZoneNormalizedY = t }
            if speedZoneStalled != moved {
                speedZoneStalled = moved
                notice = moved ? tr("已滚到头 · ↩ 完成") : tr("这里无法自动滚动，请手动滚动")
            }
        case .scroll(let points, let t, _):
            if !autoScrolling {
                autoScrolling = true
                if speedZoneStalled != nil { speedZoneStalled = nil }
                if notice == tr("已滚到头 · ↩ 完成") || notice == tr("这里无法自动滚动，请手动滚动") { notice = nil }
            }
            if speedZoneNormalizedY.map({ abs($0 - t) > 0.008 }) ?? true { speedZoneNormalizedY = t }
            guard points > 0 else { return }
            let wheel = AutoScroll.wheel(axis, points: CGFloat(points))
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: wheel.vertical, wheel2: wheel.horizontal, wheel3: 0) else { return }
            event.post(tap: .cghidEventTap)
        }
    }

    func request(_ action: Edit) {
        guard edit == nil, canUndo else { return }
        recordAligned()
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
        panel.sharingType = .none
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

    private struct OverlayShareableCache {
        let content: SCShareableContent
        let windowIDs: Set<CGWindowID>
        let applicationPIDs: Set<pid_t>
    }
    private static var overlayShareableCache: OverlayShareableCache?
    // 测试探针：启动过滤路径实际向系统请求 SCShareableContent 的次数。
    private(set) static var shareableContentFetchCount = 0
    static func resetOverlayExclusionProbe() {
        shareableContentFetchCount = 0
        overlayShareableCache = nil
    }

    private static func overlayWindowSnapshotIDs() -> Set<CGWindowID> {
        Set(DisplayCaptureCache.windowSnapshot().map(\.id))
    }

    private static func fetchShareableContent() async -> SCShareableContent? {
        shareableContentFetchCount += 1
        return try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    private static func rememberShareableContent(_ content: SCShareableContent) {
        overlayShareableCache = OverlayShareableCache(
            content: content,
            windowIDs: Set(content.windows.map(\.windowID)),
            applicationPIDs: Set(content.applications.map(\.processID)))
    }

    private static func applyOverlayExclusion(
        content: SCShareableContent, source: CaptureSource, displayID: CGDirectDisplayID,
        overlayIDs: Set<CGWindowID>, hideDesktopIcons: Bool, excludeOwnApp: Bool, pid: pid_t
    ) -> (source: CaptureSource?, matched: Int, fallback: CaptureSource?) {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            return (nil, 0, nil)
        }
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
            return (CaptureSource(filter: filter, region: source.region, displayID: displayID), foundIDs.count, nil)
        case .excludeAllWindows:
            let filter = SCContentFilter(display: display, excludingWindows: foundOverlays + finderDesktop)
            filter.includeMenuBar = true
            return (CaptureSource(filter: filter, region: source.region, displayID: displayID), foundIDs.count, nil)
        case .partialWindows(let matched):
            let filter = SCContentFilter(display: display, excludingWindows: foundOverlays + finderDesktop)
            filter.includeMenuBar = true
            return (nil, matched.count, CaptureSource(filter: filter, region: source.region, displayID: displayID))
        case .none:
            return (nil, 0, nil)
        }
    }

    // 滚动截图启动前可能已隐藏全部自有窗口，需在浮条与边框上屏后刷新过滤器以排除本进程窗口或指定浮层。
    static func excludingOwnOverlays(
        from source: CaptureSource, displayID: CGDirectDisplayID, overlayIDs: Set<CGWindowID>,
        hideDesktopIcons: Bool, excludeOwnApp: Bool = true
    ) async -> CaptureSource {
        guard source.filter.style == .display, excludeOwnApp || !overlayIDs.isEmpty else { return source }
        let pid = ProcessInfo.processInfo.processIdentifier
        var snapshotIDs = overlayWindowSnapshotIDs()
        var overlaysVisible = overlayIDs.isEmpty || overlayIDs.isSubset(of: snapshotIDs)
        // 窗口已出现时优先复用上次的 shareable content，避免开流前重复枚举。
        if overlaysVisible, let cached = overlayShareableCache,
            excludeOwnApp ? cached.applicationPIDs.contains(pid) : overlayIDs.isSubset(of: cached.windowIDs)
        {
            let applied = applyOverlayExclusion(
                content: cached.content, source: source, displayID: displayID,
                overlayIDs: overlayIDs, hideDesktopIcons: hideDesktopIcons,
                excludeOwnApp: excludeOwnApp, pid: pid)
            if let excluded = applied.source { return excluded }
        }
        var bestMatchCount = 0
        var bestFallback: CaptureSource?
        // 自身 overlay 已在窗口快照中出现时只取一次列表；尚未出现才短重试。
        let maxAttempts = overlaysVisible ? 1 : 4
        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                try? await Task.sleep(for: .milliseconds(50))
                snapshotIDs = overlayWindowSnapshotIDs()
                overlaysVisible = overlayIDs.isEmpty || overlayIDs.isSubset(of: snapshotIDs)
            }
            guard let content = await fetchShareableContent() else { continue }
            rememberShareableContent(content)
            let applied = applyOverlayExclusion(
                content: content, source: source, displayID: displayID,
                overlayIDs: overlayIDs, hideDesktopIcons: hideDesktopIcons,
                excludeOwnApp: excludeOwnApp, pid: pid)
            if let excluded = applied.source { return excluded }
            if applied.matched > bestMatchCount, let fallback = applied.fallback {
                bestMatchCount = applied.matched
                bestFallback = fallback
            }
            // 快照显示窗口已可见，但系统列表尚未列出时，再给一次短重试，避免把控制条拍进去。
            if overlaysVisible, applied.source == nil, attempt == 0, maxAttempts == 1 {
                try? await Task.sleep(for: .milliseconds(30))
                guard let retry = await fetchShareableContent() else { break }
                rememberShareableContent(retry)
                let retried = applyOverlayExclusion(
                    content: retry, source: source, displayID: displayID,
                    overlayIDs: overlayIDs, hideDesktopIcons: hideDesktopIcons,
                    excludeOwnApp: excludeOwnApp, pid: pid)
                if let excluded = retried.source { return excluded }
                if retried.matched > bestMatchCount, let fallback = retried.fallback {
                    bestMatchCount = retried.matched
                    bestFallback = fallback
                }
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
        (done, cancelled, paused, limitReached, edit, notice) = (false, false, false, false, nil, nil)
        pausedForPermission = false
        hasAutoScrollAccess = PostEventAccess.preflight()
        showAutoScrollZone = true
        auto.reset()
        speedZoneNormalizedY = nil
        speedZoneStalled = nil
        recordAligned()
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
        bar.sharingType = .none
        controlPanel = bar
        if let region = source.region {
            scrollTarget = (ScrollOverlayLayout.screenRect(for: region, on: screen.frame), bar.frame)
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
            panel.sharingType = .none
            previewPanel = panel
            let zone = floatingPanel(
                ScrollSpeedZone(session: self), size: ScrollOverlayLayout.speedZoneSize, origin: .zero, darkHUD: true)
            zone.level = bar.level
            zone.animationBehavior = .none
            zone.isMovableByWindowBackground = false
            zone.hasShadow = false
            zone.sharingType = .none
            speedZonePanel = zone
            syncSpeedZonePanel()
        }
        let hotKeyIDs = keys.map { registerHotKeys(on: $0) } ?? []
        defer {
            showSeamTools = false
            autoScrolling = false
            permissionWait?.cancel()
            stopSpeedTracker()
            speedZonePanel?.orderOut(nil)
            speedZonePanel?.contentView = nil
            speedZonePanel?.close()
            speedZonePanel = nil
            speedZoneFrame = nil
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
        let overlayIDs = Self.validOverlayIDs([
            borderPanel?.windowNumber, bar.windowNumber, previewPanel?.windowNumber, speedZonePanel?.windowNumber,
        ])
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
                        case .undo:
                            _ = try await mosaic.undo()
                            limitReached = false
                            notice = nil
                        case .adjust(let delta):
                            _ = try await mosaic.adjust(delta)
                            if delta < 0 {
                                limitReached = false
                                notice = nil
                            }
                        }
                        try await update(mosaic)
                    } else if !paused {
                        try await feed.start(captureSource)
                        let hasFrame = try feed.take()
                        let needsConfirm = !hasFrame && lostFrames > 0 && !matchFailed
                            && firstLostAt.map { $0.duration(to: .now) >= Self.lostGracePeriod } == true
                        if hasFrame || needsConfirm {
                            let time = DispatchTime.now()
                            processingStartedAt = .now
                            defer { processingStartedAt = nil }
                            let frame = try await captureSource.screenshot()
                            // 取图期间按了暂停、撤销或完成，画面可能已被弹窗盖住，不能再拼进去。
                            if !paused && !done {
                                let result = try await mosaic.track(
                                    frame, through: feed.bridge, recovering: lostFrames > 0 || matchFailed)
                                switch result {
                                case .aligned:
                                    feed.forget(before: time)
                                    recordAligned()
                                    let progress = try await update(mosaic)
                                    let elapsed = max(0.001, Double(time.uptimeNanoseconds - tracked.time.uptimeNanoseconds) / 1e9)
                                    let speed = Double(abs(progress.position - tracked.position)) / elapsed
                                    let extent = progress.axis.horizontal ? frame.width : frame.height
                                    // 自动滚动由速度区平滑驱动，同样不等待。
                                    feed.rest(until: time + (autoScrolling ? 0 : Self.pause(extent: extent, speed: speed, before: tracked.speed)))
                                    tracked = (time, progress.position, speed)
                                case .hold:
                                    feed.rest(until: time + Self.lostCooldown)
                                case .lost(let direction):
                                    recordLost(direction)
                                    feed.rest(until: time + Self.lostCooldown)
                                }
                            }
                        } else if ready {
                            try await update(mosaic)
                        }
                    }
                } catch {
                    if !handleRuntimeError(error) { throw error }
                }
                // 暂停期间不取帧，系统也不必继续采集。
                if paused { feed.stop() }
                await waitForNextFrame()
            }
            try Task.checkCancellation()
            if cancelled { throw CancellationError() }
            // 按下完成时画面可能刚滚动过，补拍确认末尾已接上；已有内容且仅遭遇边缘回弹/重复帧时温和收尾。
            if paused || matchFailed { break }
            let hasCommitted = await mosaic.progress.committed > 0 || canUndo
            var attached = false
            var lastTracking: ScrollMosaic.Tracking?
            for _ in 0..<Self.lostFrameLimit where !attached {
                guard let frame = try? await captureSource.screenshot() else { attached = true; break }
                let result = try? await mosaic.track(
                    frame, through: feed.bridge, recovering: lostFrames > 0)
                lastTracking = result
                switch result {
                case .lost:
                    try? await Task.sleep(for: .milliseconds(40))
                default:
                    attached = true
                }
            }
            if attached || cancelled || Self.shouldSettleOnFinish(lastTracking: lastTracking, hasCommitted: hasCommitted) {
                break
            }
            if case .lost(let direction) = lastTracking {
                let anchor = firstLostAt ?? .now
                firstLostAt = anchor
                lostFrames = max(lostFrames, Self.lostFrameLimit)
                recordLost(direction, now: anchor + Self.lostGracePeriod)
            }
            done = false
        }
        if cancelled { throw CancellationError() }
        return try await mosaic.takeImage()
    }
    func recordAligned(now: ContinuousClock.Instant = .now) {
        lostFrames = 0
        firstLostAt = nil
        if matchFailed { matchFailed = false }
        if recovery { recovery = false }
        if recoveryAxis != nil { recoveryAxis = nil }
    }
    func recordLost(_ direction: ScrollAxis?, now: ContinuousClock.Instant = .now) {
        if lostFrames == 0 { firstLostAt = now }
        lostFrames += 1
        let elapsed = firstLostAt.map { $0.duration(to: now) } ?? .zero
        guard Self.shouldFailMatch(lostFrames: lostFrames, sinceFirstLost: elapsed) else { return }
        let hint = direction.map { tr($0.recoveryHint) } ?? tr("请滚回刚才的位置")
        if status != hint { status = hint }
        if !recovery { recovery = true }
        if recoveryAxis != direction { recoveryAxis = direction }
        if notice != nil { notice = nil }
        if !matchFailed { matchFailed = true }
    }
    @discardableResult
    func update(_ mosaic: ScrollMosaic) async throws -> ScrollMosaic.Progress {
        let progress = await mosaic.progress
        if axis != progress.axis {
            if axis.horizontal != progress.axis.horizontal, let frame = placePreview?(progress.axis.horizontal) {
                previewPanel?.setFrame(frame, display: true)
                syncSpeedZonePanel()
            }
            axis = progress.axis
        }
        if canUndo != progress.canUndo { canUndo = progress.canUndo }
        if !limitReached, let old = previewed?.progress, old.position != progress.position, notice != nil,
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
            let label = limitReached ? tr("已停止，请完成") : "\(progress.length) px"
            if status != label { status = label }
        }
        return progress
    }
}

struct ScrollControls: View {
    @ObservedObject var session: ScrollCapture
    private var hint: String {
        if session.limitReached { return tr("已达到长图尺寸上限，请完成截图。") }
        if session.recovery { return tr("对上后自动继续") }
        return session.autoScrolling ? tr("上慢下快 · 移出即停") : tr("↩ 完成 · Esc 取消")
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
                    symbol: session.axis.circleSymbol, label: tr("自动滚动"),
                    title: session.showAutoScrollZone ? tr("隐藏自动滚动区") : tr("显示自动滚动区"),
                    active: session.showAutoScrollZone
                ) { session.toggleAutoScrollZone() }
                    .disabled(!session.ready || session.edit != nil || session.limitReached)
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
                session.togglePause()
            }.disabled(!session.canTogglePause)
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

struct ScrollSpeedZoneState: Equatable {
    var axis: ScrollAxis = .down
    var hasAccess = true
    var normalizedY: Double?
    var stalled: Bool?
    var paused = false
    var matchFailed = false
    var compact = false
}

struct ScrollSpeedZoneView: View {
    let state: ScrollSpeedZoneState
    var onRequestPermission: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var hovered = false

    private var active: Bool {
        guard state.hasAccess, !state.paused, !state.matchFailed, state.stalled == nil,
            let t = state.normalizedY else { return false }
        return t >= AutoScroll.standbyBand
    }

    private var intensity: Int {
        guard active, let t = state.normalizedY else { return 0 }
        let u = (t - AutoScroll.standbyBand) / (1 - AutoScroll.standbyBand)
        return u < 0.36 ? 1 : (u < 0.72 ? 2 : 3)
    }

    private var caption: String {
        if state.paused || state.matchFailed { return tr("已暂停") }
        if let stalled = state.stalled { return stalled ? tr("已滚到头") : tr("请手动滚动") }
        return active ? tr("自动滚动中") : tr("上慢下快 · 移出即停")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Group {
            if state.hasAccess {
                speedContent
            } else {
                permissionContent(shape)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .darkHUDSurface(shape, shadow: false)
        .opacity(state.hasAccess && (state.paused || state.matchFailed) ? 0.65 : 1)
        .foregroundStyle(Color.white.opacity(0.95))
        .environment(\.appearsActive, true)
        .environment(\.colorScheme, .dark)
        .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: active)
        .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: intensity)
    }

    private func permissionContent(_ shape: RoundedRectangle) -> some View {
        Button(action: onRequestPermission) {
            VStack(spacing: state.compact ? 6 : 8) {
                Image(systemName: state.axis.circleSymbol)
                    .font(.system(size: state.compact ? 17 : 20, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: state.compact ? 30 : 34, height: state.compact ? 30 : 34)
                    .background(Theme.accent.opacity(0.18), in: Circle())
                VStack(spacing: 2) {
                    Text(tr("点按开启自动滚动"))
                        .font(.system(size: state.compact ? 11 : 12, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(tr("需要辅助功能权限"))
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.62))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.white.opacity(hovered ? 0.08 : 0), in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(tr("点按开启自动滚动"))
        .accessibilityLabel(tr("点按开启自动滚动"))
        .onHover { hovered = $0 }
    }

    private var speedContent: some View {
        let trackHeight: CGFloat = state.compact ? 54 : 74
        let thumbRatio = state.normalizedY ?? 0.07
        let clampedY = max(0, min(1, thumbRatio)) * trackHeight
        let standbyY = AutoScroll.standbyBand * trackHeight
        let fillHeight = active ? max(0, clampedY - standbyY) : 0
        return VStack(spacing: state.compact ? 7 : 10) {
            HStack(spacing: state.compact ? 12 : 16) {
                // 左侧阶梯标尺：提示上慢下快的速度梯度。
                VStack(alignment: .trailing, spacing: state.compact ? 9 : 13) {
                    ForEach([6.0, 11.0, 16.0], id: \.self) { width in
                        Capsule()
                            .fill(Color.white.opacity(active ? 0.34 : 0.20))
                            .frame(width: state.compact ? width * 0.8 : width, height: 2)
                    }
                }
                .frame(width: state.compact ? 14 : 18)

                // 中央速度轨：顶部待机刻线 + 品牌紫填充进度 + 跟随光标的胶囊滑块。
                ZStack(alignment: .top) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 4, height: trackHeight)
                    if fillHeight > 0 {
                        Capsule()
                            .fill(LinearGradient(
                                colors: [Theme.accent.opacity(0.55), Theme.accentFill],
                                startPoint: .top, endPoint: .bottom))
                            .frame(width: 4, height: fillHeight)
                            .offset(y: standbyY)
                    }
                    Capsule()
                        .fill(Color.white.opacity(0.40))
                        .frame(width: 16, height: 1.5)
                        .offset(y: standbyY - 0.75)
                    Capsule()
                        .fill(active ? Theme.accentFill : Color.white.opacity(0.55))
                        .frame(width: active ? (state.compact ? 28 : 34) : (state.compact ? 20 : 24), height: active ? 8 : 6)
                        .overlay {
                            Capsule()
                                .fill(Color.white.opacity(active ? 0.72 : 0.28))
                                .frame(width: active ? (state.compact ? 14 : 18) : 10, height: 1.5)
                        }
                        .offset(y: max(0, min(trackHeight - (active ? 8 : 6), clampedY - (active ? 4 : 3))))
                        .animation(ModaMotion.animation(ModaMotion.hover, reducedMotion: reduceMotion), value: clampedY)
                }
                .frame(width: state.compact ? 28 : 34, height: trackHeight)

                // 右侧自适应方向箭头：随速度档位点亮 1~3 枚。
                let chevronLayout = state.axis.horizontal
                    ? AnyLayout(HStackLayout(spacing: -2))
                    : AnyLayout(VStackLayout(spacing: -2))
                chevronLayout {
                    ForEach(0..<3, id: \.self) { index in
                        let lit = active && index < intensity
                        let showIdle = !active && index == 1
                        Image(systemName: state.axis.chevronSymbol)
                            .font(.system(size: state.compact ? 9 : 10, weight: .bold))
                            .foregroundStyle(lit ? Theme.accent : Color.white.opacity(showIdle ? 0.45 : 0.14))
                            .opacity(lit ? (0.55 + Double(index) * 0.22) : 1)
                    }
                }
                .frame(width: state.compact ? 18 : 22)
            }
            Text(caption)
                .font(.system(size: state.compact ? 9.5 : 10.5, weight: .medium))
                .foregroundStyle(active ? Color.white.opacity(0.92) : Color.white.opacity(0.68))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, state.compact ? 8 : 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tr("自动滚动速度控制区"))
        .accessibilityValue(caption)
    }
}

struct ScrollSpeedZone: View {
    @ObservedObject var session: ScrollCapture
    var body: some View {
        ScrollSpeedZoneView(
            state: ScrollSpeedZoneState(
                axis: session.axis,
                hasAccess: session.hasAutoScrollAccess,
                normalizedY: session.speedZoneNormalizedY,
                stalled: session.speedZoneStalled,
                paused: session.paused,
                matchFailed: session.matchFailed,
                compact: session.speedZoneCompact),
            onRequestPermission: { session.requestAutoScrollPermission() })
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
