import AVFoundation
import AVKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
func floatingPanel<Content: View>(_ content: Content, size: CGSize, origin: CGPoint, darkHUD: Bool = false) -> NSPanel {
    let panel = NSPanel(
        contentRect: CGRect(origin: origin, size: size), styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: false)
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.hasShadow = true
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.level = .floating
    panel.isMovableByWindowBackground = true
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    if darkHUD {
        panel.appearance = NSAppearance(named: .darkAqua)
    }
    let view = NSHostingView(rootView: content.appLocale())
    if darkHUD {
        view.appearance = NSAppearance(named: .darkAqua)
    }
    view.sizingOptions = []
    panel.contentView = view
    panel.setFrame(CGRect(origin: origin, size: size), display: true)
    panel.orderFrontRegardless()
    return panel
}

@MainActor
final class Recorder: ObservableObject {
    enum State { case starting, recording, pausing, paused, finishing }
    let source: CaptureSource?
    @Published private(set) var options: RecordingOptions
    let mode: Mode
    let screen: NSScreen?
    let directory: URL
    let completion: (Clip?, Error?) -> Void
    @Published private(set) var state: State = .starting
    @Published private(set) var seconds: Double = 0
    @Published private(set) var microphone = RecordingSignal()
    @Published private(set) var system = RecordingSignal()
    @Published private(set) var inputs: [AVCaptureDevice] = []
    @Published private(set) var microphoneName = ""
    @Published private(set) var outputName = ""
    @Published private(set) var switching = false
    @Published private var diskWarning = ""
    @Published private var deviceNotice = ""
    private var noticeUntil: TimeInterval = 0
    private var nextCheck: TimeInterval = 0
    private var deviceCheck: Task<Void, Never>?
    var warning: String {
        if !diskWarning.isEmpty { return diskWarning }
        if !deviceNotice.isEmpty { return deviceNotice }
        if state == .recording {
            if options.mic && microphone.silent { return tr("麦克风暂无信号") }
            if options.systemAudio && system.silent { return tr("系统声音暂无信号") }
        }
        return ""
    }
    private(set) var panel: NSPanel?
    private var files: [URL] = []
    private var current: CaptureSegment?
    private var timer: Timer?
    private var started: TimeInterval = 0
    private var previous: Double = 0
    static let cancelConfirmThreshold: TimeInterval = 5
    static func shouldConfirmCancel(elapsed: TimeInterval) -> Bool { elapsed > cancelConfirmThreshold }
    private var done = false
    private(set) var cancelled = false
    private var stopAfterTransition = false
    private(set) var cancelAfterTransition = false
    private var confirmingCancel = false
    var confirmCancel: ((Double) -> Bool)?
    private let name: String
    var changing: Bool { state != .recording && state != .paused }
    var elapsed: TimeInterval {
        state == .recording && started > 0 ? previous + ProcessInfo.processInfo.systemUptime - started : seconds
    }
    init(
        _ mode: Mode, source: CaptureSource?, options: RecordingOptions, screen: NSScreen?, directory: URL,
        name: String, completion: @escaping (Clip?, Error?) -> Void
    ) {
        self.mode = mode
        self.source = source
        self.options = options
        self.screen = screen
        self.directory = directory
        self.completion = completion
        self.name = name
    }
    func start() {
        guard let screen else { return }
        let visible = screen.visibleFrame
        let width: CGFloat = mode == .gif ? 388 : 554
        let origin = CGPoint(x: visible.midX - width / 2, y: visible.minY + 28)
        panel = floatingPanel(RecordBar(recorder: self), size: CGSize(width: width, height: 86), origin: origin, darkHUD: true)
        resume()
    }
    private func resume() {
        guard let source else { return }
        state = .starting
        let segment = CaptureSegment(directory: directory, index: files.count)
        current = segment
        Task {
            do {
                let directory = directory
                let id = options.microphoneID
                let disconnected = try await Task.detached(priority: .userInitiated) {
                    try RecordingStore.requireSpace(directory)
                    guard let id else { return false }
                    return !AudioDevices.microphones.contains { $0.uniqueID == id }
                }.value
                if disconnected {
                    options.microphoneID = nil
                    announce(tr("已切换至系统默认麦克风"))
                }
                try await segment.begin(source: source, options: options)
                guard !done else { return }
                if cancelAfterTransition {
                    _ = try? await segment.end()
                    finish(cancelled: true)
                    return
                }
                segment.interrupted = { [weak owner = self] error in owner?.interruption(error) }
                state = .recording
                started = ProcessInfo.processInfo.systemUptime
                microphone = RecordingSignal(lastSound: previous)
                system = RecordingSignal(lastSound: previous)
                nextCheck = 0
                let interval = options.systemAudio || options.mic ? 0.15 : 0.5
                timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak owner = self] _ in
                    MainActor.assumeIsolated { owner?.tick() }
                }
                if stopAfterTransition { stop() }
            } catch { finish(error: cancelAfterTransition ? nil : error, cancelled: cancelAfterTransition) }
        }
    }
    private func tick() {
        seconds = previous + ProcessInfo.processInfo.systemUptime - started
        if let levels = current?.meter.drain() {
            if options.mic { microphone.update(levels.microphone, elapsed: seconds) }
            if options.systemAudio { system.update(levels.system, elapsed: seconds) }
        }
        guard seconds >= nextCheck, deviceCheck == nil else { return }
        nextCheck = seconds + 2
        let directory = directory
        let requested = options
        deviceCheck = Task { [weak self] in
            let snapshot = await AudioDevices.snapshot(for: requested, directory: directory)
            guard let self, !Task.isCancelled else { return }
            deviceCheck = nil
            guard state == .recording else { return }
            if let space = snapshot.space {
                let text = space < 1_000_000_000 ? tr("磁盘剩余 %@", ByteCountFormatter.string(fromByteCount: space, countStyle: .file)) : ""
                if diskWarning != text { diskWarning = text }
                if space < 128_000_000 {
                    interruption(ShotError(tr("磁盘空间不足，录制已停止。")))
                    return
                }
            }
            if requested.microphoneID == options.microphoneID { checkDevices(snapshot) }
        }
    }
    private func announce(_ text: String) {
        noticeUntil = seconds + 5
        deviceNotice = text
    }
    private func checkDevices(_ snapshot: AudioDevices.Snapshot) {
        if !deviceNotice.isEmpty && seconds >= noticeUntil { deviceNotice = "" }
        if options.mic {
            if inputs != snapshot.inputs { inputs = snapshot.inputs }
            let selected = inputs.first { $0.uniqueID == options.microphoneID }
            if options.microphoneID != nil && selected == nil {
                changeMicrophone(nil)
                return
            }
            let name = selected?.localizedName ?? snapshot.defaultName ?? tr("未找到麦克风")
            if !microphoneName.isEmpty && name != microphoneName { announce(tr("麦克风已切换至 %@", name)) }
            if microphoneName != name { microphoneName = name }
        }
        if options.systemAudio {
            let name = snapshot.outputName ?? tr("系统声音")
            if !outputName.isEmpty && name != outputName { announce(tr("音频输出已切换至 %@", name)) }
            if outputName != name { outputName = name }
        }
    }
    func changeMicrophone(_ id: String?) {
        guard !switching, options.mic, id != options.microphoneID else { return }
        var updated = options
        updated.microphoneID = id
        if state == .paused {
            options = updated
            return
        }
        guard state == .recording, let current, let source else { return }
        switching = true
        Task {
            defer { switching = false }
            do {
                try await current.changeInput(updated, source: source)
                guard self.current === current else { return }
                options = updated
                if id == nil { announce(tr("已切换至系统默认麦克风")) }
                microphone = RecordingSignal(lastSound: seconds)
                nextCheck = 0
            } catch { announce(tr("麦克风切换失败，请检查设备。")) }
        }
    }
    private func interruption(_ error: Error?) {
        guard state == .recording else { return }
        endSegment(pausing: false, external: error)
    }
    func toggle() {
        if state == .recording { endSegment(pausing: true) } else if state == .paused { resume() }
    }
    func stop() {
        switch state {
        case .paused: finish()
        case .recording: endSegment(pausing: false)
        default: stopAfterTransition = true
        }
    }
    func requestCancel() {
        guard !done, !changing, !confirmingCancel else { return }
        let currentElapsed = elapsed
        if Self.shouldConfirmCancel(elapsed: currentElapsed) {
            confirmingCancel = true
            defer { confirmingCancel = false }
            let confirmed = confirmCancel?(currentElapsed) ?? Self.presentCancelConfirmation()
            guard confirmed, !done else { return }
        }
        cancel()
    }
    func cancel() {
        guard !done else { return }
        switch state {
        case .paused:
            finish(cancelled: true)
        case .recording:
            guard let current else { finish(cancelled: true); return }
            deviceCheck?.cancel()
            deviceCheck = nil
            timer?.invalidate()
            timer = nil
            current.interrupted = nil
            state = .finishing
            Task {
                _ = try? await current.end()
                self.current = nil
                self.finish(cancelled: true)
            }
        case .starting, .pausing, .finishing:
            cancelAfterTransition = true
        }
    }
    func setStateForTest(_ newState: State, seconds: Double = 0) {
        state = newState
        self.seconds = seconds
        previous = seconds
        started = 0
    }
    func completeSegment(file: URL?, pausing: Bool, external: Error?) {
        if cancelAfterTransition {
            finish(cancelled: true)
            return
        }
        if let file { files.append(file) }
        if pausing && !stopAfterTransition && external == nil {
            state = .paused
        } else {
            finish(error: external)
        }
    }
    private static func presentCancelConfirmation() -> Bool {
        let alert = NSAlert()
        alert.messageText = tr("放弃本次录制？")
        alert.informativeText = tr("已录制内容会被直接删除，且无法恢复。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: tr("放弃录制"))
        alert.addButton(withTitle: tr("继续录制"))
        alert.buttons.first?.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
    private func endSegment(pausing: Bool, external: Error? = nil) {
        guard let current else { return }
        deviceCheck?.cancel()
        deviceCheck = nil
        timer?.invalidate()
        timer = nil
        seconds = previous + ProcessInfo.processInfo.systemUptime - started
        previous = seconds
        state = pausing ? .pausing : .finishing
        Task {
            do {
                let url = try await current.end()
                self.current = nil
                if cancelAfterTransition {
                    finish(cancelled: true)
                    return
                }
                let asset = AVURLAsset(url: url)
                let duration = try await asset.load(.duration)
                guard duration.isNumeric, duration.seconds > 0,
                    try await !asset.loadTracks(withMediaType: .video).isEmpty
                else {
                    throw ShotError(tr("这段录制时间太短，未收到有效画面。"))
                }
                completeSegment(file: url, pausing: pausing, external: external)
            } catch {
                if cancelAfterTransition {
                    self.current = nil
                    finish(cancelled: true)
                    return
                }
                // 中断回调与文件写完的顺序可能相反，先尝试读取磁盘上已经完整的片段。
                let recovered = (try? await MediaExport.validateVideo(current.url)) != nil ? current.url : nil
                self.current = nil
                completeSegment(file: recovered, pausing: false, external: error)
            }
        }
    }
    private func finish(error: Error? = nil, cancelled: Bool = false) {
        guard !done else { return }
        let discarded = cancelled || cancelAfterTransition
        done = true
        self.cancelled = discarded
        state = .finishing
        deviceCheck?.cancel()
        deviceCheck = nil
        timer?.invalidate()
        timer = nil
        current?.interrupted = nil
        current = nil
        panel?.close()
        panel?.contentView = nil
        panel = nil
        let clip = (discarded || files.isEmpty) ? nil : Clip(files: files, mode: mode, fps: options.fps, name: name)
        if discarded { files.removeAll() }
        completion(clip, discarded ? nil : error)
    }
}

struct RecordBar: View {
    @ObservedObject var recorder: Recorder
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(recorder.state == .paused ? Color.orange : Color.red).frame(width: 9, height: 9)
            Text(durationText(recorder.seconds)).font(.system(size: 15, weight: .semibold).monospacedDigit())
            if recorder.mode == .video {
                RecordingLevels(recorder: recorder)
            } else {
                Text("GIF").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Separator()
            ToolButton(symbol: "xmark", title: tr("放弃录制"), size: 13) {
                recorder.requestCancel()
            }.disabled(recorder.changing)
            Button {
                recorder.toggle()
            } label: {
                Label(
                    recorder.state == .paused ? tr("继续") : tr("暂停"),
                    systemImage: recorder.state == .paused ? "play.fill" : "pause.fill"
                ).frame(height: 34)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(recorder.changing).help(tr("暂停或继续　") + Studio.shared.keys.hint(.pause))
            Button {
                recorder.stop()
            } label: {
                Label(tr("停止"), systemImage: "stop.fill")
            }.primaryAction(.red).disabled(recorder.changing).help(tr("停止　") + Studio.shared.keys.hint(.stop))
        }.padding(.leading, 20).padding(.trailing, 10).frame(maxWidth: .infinity).frame(height: 56)
            .darkHUDSurface(Capsule())
            .foregroundStyle(Color.white.opacity(0.95))
            .environment(\.appearsActive, true)
            .environment(\.colorScheme, .dark)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .overlay(alignment: .top) {
                if !recorder.warning.isEmpty {
                    Label(recorder.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).lineLimit(1).padding(.horizontal, 12).padding(.vertical, 4)
                        .darkHUDSurface(Capsule())
                        .foregroundStyle(Color.white.opacity(0.95))
                        .environment(\.colorScheme, .dark)
                }
            }
    }
}

@MainActor
final class ClipModel: ObservableObject {
    let clip: Clip
    let player = AVPlayer()
    @Published var format: Mode
    @Published var duration: Double = 0
    @Published var start: Double = 0
    @Published var end: Double = 0
    @Published var position: Double = 0
    @Published var playing = false
    @Published var thumbnails: [CGImage] = []
    @Published var resolution = ""
    @Published var ratio: CGFloat = 1.78
    @Published var progress: Double?
    @Published var note = ""
    private var observer: Any?
    private var loading: Task<Void, Never>?
    private var exporting: Task<Void, Never>?
    private var generator: AVAssetImageGenerator?
    init(_ clip: Clip) {
        self.clip = clip
        format = clip.mode
        player.actionAtItemEnd = .pause
    }
    func prepare(preview: Bool = false) {
        loading = Task {
            do {
                let asset = try await clip.asset()
                let time = try await asset.load(.duration)
                guard time.isNumeric, time.seconds > 0,
                    let track = try await asset.loadTracks(withMediaType: .video).first
                else { throw ShotError(tr("无法读取这段录制。")) }
                let natural = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let size = CGRect(origin: .zero, size: natural).applying(transform).size
                try Task.checkCancellation()
                if size.height > 0 { ratio = size.width / size.height }
                resolution = "\(Int(size.width)) × \(Int(size.height))"
                duration = time.seconds
                end = duration
                if preview { previewAsset = asset }
                else { player.replaceCurrentItem(with: AVPlayerItem(asset: asset)) }
                let thumb = AVAssetImageGenerator(asset: asset)
                generator = thumb
                thumb.appliesPreferredTrackTransform = true
                thumb.maximumSize = preview ? CGSize(width: 544, height: 296) : CGSize(width: 240, height: 130)
                thumb.requestedTimeToleranceBefore = CMTime(seconds: 0.2, preferredTimescale: 600)
                thumb.requestedTimeToleranceAfter = CMTime(seconds: 0.2, preferredTimescale: 600)
                for i in 0..<(preview ? 1 : 12) {
                    try Task.checkCancellation()
                    let t = CMTime(seconds: duration * Double(i) / 12, preferredTimescale: 600)
                    if let image = try? await thumb.image(at: t).image { thumbnails.append(image) }
                }
                generator = nil
            } catch { if !Task.isCancelled { note = error.localizedDescription } }
        }
    }
    func seek(_ seconds: Double) {
        position = min(end, max(start, seconds))
        player.seek(
            to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func pause() {
        player.pause()
        playing = false
        if let observer {
            player.removeTimeObserver(observer)
            self.observer = nil
        }
    }
    private var previewAsset: AVAsset?
    func play() {
        guard duration > 0 else { return }
        if let previewAsset {
            player.replaceCurrentItem(with: AVPlayerItem(asset: previewAsset))
            self.previewAsset = nil
        }
        if playing {
            pause()
            return
        }
        if position >= end - 0.02 || position < start { seek(start) }
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
        playing = true
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) {
            [weak self] t in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.position = min(self.end, max(self.start, t.seconds))
                if self.position >= self.end - 0.015 {
                    if self.format == .gif {
                        self.seek(self.start)
                        self.player.play()
                    } else {
                        self.pause()
                    }
                }
            }
        }
        player.play()
    }
    var transfer: ClipTransfer {
        ClipTransfer(clip: clip.converted(to: format), start: start, end: end, directory: Studio.shared.sessionURL)
    }
    func export(copy: Bool = false, pasteboard: NSPasteboard = .general) {
        guard duration > 0, progress == nil else { return }
        pause()
        let transfer = transfer
        progress = 0
        let request = copy ? ClipboardRequest(pasteboard) : nil
        let destination = copy ? nil : ExportDestination.choose(name: clip.name, type: transfer.clip.type)
        guard request != nil || destination != nil else {
            progress = nil
            return
        }
        note = ""
        exporting = Task { [self] in
            defer {
                progress = nil
                exporting = nil
            }
            let report: @Sendable (Double) -> Void = { [weak self] n in
                Task { @MainActor [weak self] in if self?.progress != nil { self?.progress = n } }
            }
            do {
                if let request {
                    let url = try await transfer.file(progress: report)
                    do { try request.write([url as NSURL]) }
                    catch {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                        throw error
                    }
                    note = tr("已复制，临时文件保留至退出")
                } else if let destination {
                    try await MediaExport.export(transfer.clip, from: transfer.start, to: transfer.end,
                        url: destination.url, byteLimit: destination.byteLimit, progress: report)
                    note = tr("已导出 %@", destination.url.lastPathComponent)
                    Studio.shared.markExported(clip)
                }
            } catch is CancellationError {
                if !Task.isCancelled { note = tr("剪贴板已更改，请重新复制。") }
            } catch { if !Task.isCancelled { note = error.localizedDescription } }
        }
    }
    func cancelExport() { exporting?.cancel() }
    func close() {
        pause()
        loading?.cancel()
        loading = nil
        generator?.cancelAllCGImageGeneration()
        generator = nil
        cancelExport()
        previewAsset = nil
        player.replaceCurrentItem(with: nil)
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        v.player = player
        v.wantsLayer = true
        v.layer?.backgroundColor = Theme.workspace.cgColor
        return v
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}
struct TrimBar: View {
    @ObservedObject var model: ClipModel
    @ViewState private var handle: Int?
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let d = max(model.duration, 0.001)
            let x0 = w * model.start / d
            let x1 = w * model.end / d
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(0..<12, id: \.self) { index in
                        if model.thumbnails.indices.contains(index) {
                            Image(decorative: model.thumbnails[index], scale: 1).resizable().scaledToFill().frame(
                                width: w / 12, height: 56
                            ).clipped()
                        } else {
                            Rectangle().fill(Color.gray.opacity(0.13)).frame(width: w / 12, height: 56)
                        }
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 7))
                Rectangle().fill(.white.opacity(0.6)).frame(width: x0)
                Rectangle().fill(.white.opacity(0.6)).frame(width: max(0, w - x1)).offset(x: x1)
                RoundedRectangle(cornerRadius: 6).stroke(Theme.accent, lineWidth: 2).frame(width: max(0, x1 - x0))
                    .offset(x: x0)
                grip.offset(x: x0 - 6)
                grip.offset(x: x1 - 6)
                Rectangle().fill(.white).shadow(radius: 1).frame(width: 2, height: 62).offset(
                    x: w * model.position / d)
            }.frame(height: 56).contentShape(Rectangle()).gesture(
                DragGesture(minimumDistance: 0).onChanged { gesture in
                    let x = gesture.startLocation.x
                    if handle == nil {
                        model.pause()
                        handle = abs(x - x0) < 13 ? 0 : abs(x - x1) < 13 ? 1 : 2
                    }
                    let t = min(d, max(0, d * gesture.location.x / w))
                    let gap = min(d, 0.12)
                    if handle == 0 { model.start = min(t, model.end - gap) }
                    if handle == 1 { model.end = max(t, model.start + gap) }
                    model.seek(t)
                }.onEnded { _ in handle = nil })
        }.frame(height: 56).padding(.horizontal, 7)
    }
    private var grip: some View {
        RoundedRectangle(cornerRadius: 6).fill(Theme.accent).frame(width: 13, height: 58).overlay(
            Capsule().fill(.white).frame(width: 2, height: 17))
    }
}
struct ClipView: View {
    @ObservedObject var model: ClipModel
    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if model.duration > 0 {
                    PlayerSurface(player: model.player).aspectRatio(model.ratio, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                        .shadow(color: .black.opacity(0.13), radius: 9, y: 4).padding(18)
                        .onTapGesture { model.play() }
                } else if model.note.isEmpty {
                    ProgressView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 16) {
                Button {
                    model.play()
                } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 18)).frame(width: 39, height: 39)
                        .background(Color.primary.opacity(0.06), in: Circle()).contentShape(Circle())
                }.buttonStyle(.plain).disabled(model.duration == 0).keyboardShortcut(.space, modifiers: [])
                    .help(model.playing ? tr("暂停　空格") : tr("播放　空格"))
                TrimBar(model: model).disabled(model.duration == 0 || model.progress != nil)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(durationText(model.position - model.start, fine: true)).font(.body.weight(.medium))
                    Text(durationText(model.end - model.start, fine: true)).font(.callout).foregroundStyle(
                        .secondary)
                }.monospacedDigit()
                Button {
                    model.pause()
                    model.start = 0
                    model.end = model.duration
                    model.seek(0)
                } label: {
                    Image(systemName: "arrow.uturn.backward").frame(width: 25, height: 34).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(
                    (model.start == 0 && model.end == model.duration) || model.progress != nil
                )
                .help(tr("还原裁剪")).accessibilityLabel(tr("还原裁剪"))
                ClipActions(model: model)
            }.padding(.horizontal, 19).padding(.vertical, 13).floatingSurface(RoundedRectangle(cornerRadius: 26))
                .padding(.horizontal, 20).padding(.bottom, 18)
        }.overlay(alignment: .bottom) {
            if let progress = model.progress {
                HStack {
                    ProgressView(value: progress).frame(width: 150)
                    Button(tr("取消导出"), action: model.cancelExport)
                }.padding(12).floatingSurface(Capsule()).padding(.bottom, 118)
            } else if !model.note.isEmpty {
                Text(model.note).lineLimit(2).padding(14).floatingSurface(Capsule()).padding(.bottom, 118)
                    .allowsHitTesting(false)
            }
        }.background(Color(nsColor: Theme.workspace).ignoresSafeArea()).tint(Theme.accent)
    }
}
