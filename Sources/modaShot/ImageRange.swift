import AppKit
import Combine
import ModaDesign
import SwiftUI

// 只在内存里短暂保留。到时间、内存紧张、睡眠或切换用户时清空。
@MainActor
class BriefHold {
    private var expiry: Task<Void, Never>?
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    fileprivate var observers = Set<AnyCancellable>()

    init() {
        pressure.setEventHandler { [weak self] in self?.clear() }
        pressure.resume()
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.clear() }.store(in: &observers)
        }
    }

    fileprivate func expire(after lifetime: Duration) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            self?.clear()
        }
    }

    func clear() {
        expiry?.cancel()
        expiry = nil
    }
}

// 误按 Esc 放弃的截图。选区或长图原样留着，恢复后接着操作。
final class DiscardedCapture: BriefHold {
    private var held: (restore: () -> Void, drop: () -> Void)?
    var available: Bool { held != nil }

    func keep(lifetime: Duration = .seconds(30), restore: @escaping () -> Void, drop: @escaping () -> Void = {}) {
        clear()
        held = (restore, drop)
        expire(after: lifetime)
    }

    func take() -> (() -> Void)? {
        let restore = held?.restore
        held = nil
        clear()
        return restore
    }

    override func clear() {
        super.clear()
        let old = held
        held = nil
        old?.drop()
    }
}

// 缓存只属于最近一次冻结的区域截图。历史记录和临时文件都只接收裁下的像素。
final class CaptureRecall: BriefHold, ObservableObject {
    @Published private(set) var id: UUID?
    private(set) var frame: FrozenFrame?
    private(set) var origin = CGPoint.zero

    init(settings: ScreenshotSettings) {
        super.init()
        settings.$allowReframe.combineLatest(settings.$freezeScreen).sink { [weak self] allowed, frozen in
            if !allowed || !frozen { self?.clear() }
        }.store(in: &observers)
    }

    func keep(_ frame: FrozenFrame, region: CGRect, for id: UUID, lifetime: Duration = .seconds(30)) {
        clear()
        // 重选只需要这一次实际截取的单屏冻结帧，不保留其他显示器的整屏像素。
        self.frame = frame
        origin = frame.pixelRect(region).origin
        self.id = id
        expire(after: lifetime)
    }

    override func clear() {
        super.clear()
        frame = nil
        origin = .zero
        id = nil
    }
}

enum RangeAction: String, Identifiable {
    case reframe, omit
    var id: Self { self }
}

enum ImageRange {
    static func adjusted(_ art: Artwork, frame: FrozenFrame, origin: CGPoint, to rect: CGRect) throws -> Artwork {
        let bounds = CGRect(x: 0, y: 0, width: frame.image.width, height: frame.image.height)
        let box = rect.integral.intersection(bounds)
        guard box.width >= 2, box.height >= 2 else { throw ShotError(tr("请选择有效范围。")) }
        var result = Artwork(try frame.copyPixels(box))
        result.edits.border = art.edits.border
        result.edits.annotationUnit = art.unit
        result.edits.marks = art.edits.marks.map { $0.moved(origin.x - box.minX, origin.y - box.minY) }
        return result
    }

    static func omitting(_ image: CGImage, band: CGRect, columns: Bool) throws -> CGImage {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let section = band.integral.intersection(full)
        guard !section.isEmpty else { throw ShotError(tr("请选择有效范围。")) }
        let axis: CGRectEdge = columns ? .minXEdge : .minYEdge
        let start = columns ? section.minX : section.minY
        let length = columns ? section.width : section.height
        let (head, rest) = full.divided(atDistance: start, from: axis)
        let tail = rest.divided(atDistance: length, from: axis).remainder
        let gap = min(18, floor(length / 2))
        guard gap >= 2, !head.isEmpty, !tail.isEmpty,
            let first = image.cropping(to: head), let last = image.cropping(to: tail) else {
            throw ShotError(tr("请在要移除的区域两侧保留内容。"))
        }
        let shift = gap - length
        let end = tail.offsetBy(dx: columns ? shift : 0, dy: columns ? 0 : shift)
        guard let g = Artwork.bitmap(Int(end.maxX), Int(end.maxY), colorSpace: image.colorSpace) else { throw ShotError(tr("无法生成图片。")) }
        g.translateBy(x: 0, y: end.maxY)
        g.scaleBy(x: 1, y: -1)
        g.drawUpright(first, in: head)
        g.drawUpright(last, in: end)
        let seam = rest.divided(atDistance: gap, from: axis).slice
        g.setFillColor(NSColor(hex: 0xe6e9f4).cgColor)
        g.fill(seam)
        g.setLineDash(phase: 0, lengths: [6, 4])
        g.setStrokeColor(NSColor(hex: 0x707590).cgColor)
        g.move(to: columns ? CGPoint(x: seam.midX, y: 0) : CGPoint(x: 0, y: seam.midY))
        g.addLine(to: columns ? CGPoint(x: seam.midX, y: end.maxY) : CGPoint(x: end.maxX, y: seam.midY))
        g.strokePath()
        guard let result = g.makeImage() else { throw ShotError(tr("无法生成图片。")) }
        return result
    }
}

struct ImageRangeSheet: View {
    @ObservedObject var model: EditorModel
    let action: RangeAction
    @ObservedObject private var recall = Studio.shared.recall
    @ViewState private var pixels: CGImage?
    @ViewState private var box = CGRect.zero
    @ViewState private var columns = false
    @ViewState private var drag: BoxDrag?
    @ViewState private var error = ""
    @ViewState private var working = false
    private var reframe: Bool { action == .reframe }
    private var image: CGImage? { reframe ? recall.frame?.image : pixels }
    private var valid: Bool {
        guard let image else { return false }
        if reframe { return box.width >= 2 && box.height >= 2 }
        if columns { return box.width >= 4 && box.minX > 0 && box.maxX < CGFloat(image.width) }
        return box.height >= 4 && box.minY > 0 && box.maxY < CGFloat(image.height)
    }
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text(reframe ? tr("调整截图范围") : tr("移除中间区域")).font(.headline)
                Spacer()
                if !reframe {
                    ModaSegmentedPicker(tr("移除"), selection: $columns, options: [false, true]) { $0 ? tr("列") : tr("行") }
                        .onChange(of: columns) { box = .zero }
                }
            }
            if let image {
                GeometryReader { proxy in
                    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                    let scale = min(proxy.size.width / bounds.width, proxy.size.height / bounds.height)
                    let transform = CGAffineTransform(scaleX: scale, y: scale)
                    let area = box.applying(transform)
                    Image(decorative: image, scale: 1).resizable()
                        .frame(width: bounds.width * scale, height: bounds.height * scale)
                        .overlay {
                            if reframe, let pixels {
                                let crop = model.edits.crop.offsetBy(dx: recall.origin.x, dy: recall.origin.y).applying(transform)
                                Image(decorative: pixels, scale: 1).resizable()
                                    .frame(width: crop.width, height: crop.height).position(crop.center)
                            }
                            if !box.isEmpty {
                                if reframe {
                                    Path { path in
                                        path.addRect(bounds.applying(transform))
                                        path.addRect(area)
                                    }.fill(Color.black.opacity(0.27), style: FillStyle(eoFill: true))
                                }
                                Rectangle().fill(reframe ? Color.clear : Color.red.opacity(0.25))
                                    .overlay(Rectangle().stroke(reframe ? Theme.accent : Color.red, lineWidth: 2))
                                    .frame(width: area.width, height: area.height).position(area.center)
                                ForEach(0..<8, id: \.self) { index in
                                    if reframe || (columns ? [3, 7] : [1, 5]).contains(index) {
                                        Circle().fill(.white).overlay(Circle().stroke(Theme.accent, lineWidth: 2))
                                            .frame(width: 9, height: 9).position(area.handles[index])
                                    }
                                }
                            }
                        }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 1).onChanged { event in
                            let start = event.startLocation.applying(transform.inverted())
                            if drag == nil { drag = BoxDrag(start, selection: box, radius: 10 / scale) }
                            guard var r = drag?.updated(event.location.applying(transform.inverted()), in: bounds) else { return }
                            if !reframe {
                                if columns {
                                    r.origin.y = 0
                                    r.size.height = bounds.height
                                } else {
                                    r.origin.x = 0
                                    r.size.width = bounds.width
                                }
                            }
                            box = r.integral.intersection(bounds)
                        }.onEnded { _ in drag = nil })
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }.disabled(working)
            } else {
                Spacer()
                if error.isEmpty { ProgressView() }
                Spacer()
            }
            HStack {
                Text(error.isEmpty ? (reframe ? tr("拖动边界调整范围，标注将随内容保留。") : tr("拖动选择要移除的部分，两侧留出内容。")) : error)
                    .foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Button(tr("取消")) { model.rangeAction = nil }.keyboardShortcut(.cancelAction)
                Button(tr("生成副本"), action: apply).keyboardShortcut(.defaultAction).disabled(!valid || working)
            }
        }.padding(22).frame(width: 760, height: 490).background(Color(nsColor: Theme.workspace))
            .tint(Theme.accent)
            .onChange(of: recall.id) { if reframe { model.rangeAction = nil } }
            .task {
                if reframe {
                    guard recall.id != nil, recall.id == (model.canvas?.window as? MainWindow)?.recentID else {
                        model.rangeAction = nil
                        return
                    }
                    box = model.edits.crop.offsetBy(dx: recall.origin.x, dy: recall.origin.y)
                    if model.edits.marks.isEmpty { return }
                }
                var artwork = model.artwork
                if reframe { artwork.edits.border = BorderStyle() }
                let snapshot = artwork
                do { pixels = try await Task.detached { try snapshot.render() }.value }
                catch { self.error = error.localizedDescription }
            }
    }

    private func apply() {
        guard valid, let image else { return }
        let art = model.artwork
        let frame = reframe ? recall.frame : nil
        let origin = recall.origin
        let region = box
        let removeColumns = columns
        working = true
        Task {
            defer { working = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    if let frame { return try ImageRange.adjusted(art, frame: frame, origin: origin, to: region) }
                    return Artwork(try ImageRange.omitting(image, band: region, columns: removeColumns))
                }.value
                guard model.rangeAction == action, model.canvas?.window != nil else { return }
                model.rangeAction = nil
                Studio.shared.openResult(result, scale: model.sourceScale)
            } catch { self.error = error.localizedDescription }
        }
    }
}
