import AppKit
import CoreImage
import ScreenCaptureKit

extension Smoke {
    @MainActor static func page(_ axis: ScrollAxis) throws -> CGImage {
        let width = axis == .right ? 1800 : 800
        let height = axis == .right ? 550 : 1800
        let g = Artwork.bitmap(width, height)!
        g.setFillColor(NSColor.white.cgColor)
        g.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        g.translateBy(x: 0, y: CGFloat(height))
        g.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        func label(_ string: String, x: Int, y: Int, size: CGFloat) {
            NSAttributedString(
                string: string,
                attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: .medium),
                    .foregroundColor: NSColor(hex: 0x172744),
                ]
            ).draw(at: CGPoint(x: x, y: y))
        }
        if axis == .right {
            for col in 0..<12 {
                for row in 0..<10 {
                    let x = col * 150
                    let y = row * 55
                    g.setFillColor(NSColor(hex: row == 0 ? 0xdceafe : row % 2 == 0 ? 0xf4f7fa : 0xffffff).cgColor)
                    g.fill(CGRect(x: x, y: y, width: 149, height: 54))
                    let value = (col * 14797 + row * 8209 + row * col * 1713) % 100000
                    label(row == 0 ? "第 \(col + 1) 列" : String(value), x: x + 20, y: y + 14, size: 20)
                }
            }
        } else {
            label("本地识别  modaShot", x: 40, y: 40, size: 44)
            label("hello@example.com", x: 40, y: 120, size: 36)
            for i in 1...24 {
                label("第 \(i) 行     Section \(i * 1789)", x: 40 + i * 6, y: 150 + i * 63, size: 24)
            }
        }
        return g.makeImage()!
    }
    @MainActor static func liveScroll(_ axis: ScrollAxis, page: CGImage) async throws {
        guard let screen = NSScreen.main else { throw ShotError("缺少显示器。") }
        let scale = screen.backingScaleFactor
        let pixels =
            axis == .right ? CGSize(width: 800, height: page.height) : CGSize(width: page.width, height: 800)
        let rect = CGRect(x: 40, y: 110, width: pixels.width / scale, height: pixels.height / scale)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        defer { window.close() }
        let view = NSImageView(frame: CGRect(origin: .zero, size: rect.size))
        view.imageScaling = .scaleAxesIndependently
        window.contentView = view
        func display(_ origin: CGFloat) {
            let offset = axis == .right ? CGPoint(x: origin, y: 0) : CGPoint(x: 0, y: origin)
            let frame = page.cropping(to: CGRect(origin: offset, size: pixels))!
            view.image = NSImage(cgImage: frame, size: rect.size)
            window.displayIfNeeded()
        }
        display(0)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(250))
        let source = try await ownSource(window)
        let session = ScrollCapture(axis)
        let run = Task { try await session.run(source: source, screen: screen) }
        defer { run.cancel() }
        for origin in [0, 205, 524, 782, 1000] {
            display(CGFloat(origin))
            let expected = "\(origin + 800) px"
            for _ in 0..<60 where session.status != expected { try await Task.sleep(for: .milliseconds(50)) }
            try check(session.status == expected, "实机\(axis.rawValue)未对齐，期望 \(expected)，得到 \(session.status)。")
        }
        session.done = true
        let image = try await run.value
        try check(image.width == page.width && image.height == page.height, "实机拼接尺寸错误。")
        try Artwork.write(image, to: url(axis == .right ? "live-wide.png" : "live-long.png"))
        print("ScreenCaptureKit 连续采样通过", axis.rawValue, image.width, image.height)
    }
    @MainActor static func professionalChecks(live: Bool = true) async throws {
        for axis in ScrollAxis.allCases {
            let full = try page(axis)
            let mosaic = ScrollMosaic(axis)
            for start in [0, 205, 205, 524, 782, 1000] {
                let box =
                    axis == .right
                    ? CGRect(x: start, y: 0, width: 800, height: full.height)
                    : CGRect(x: 0, y: start, width: full.width, height: 800)
                let length = try await mosaic.append(full.cropping(to: box)!)
                try check(length == start + 800, "\(axis.rawValue)偏移错误，期望 \(start + 800)，得到 \(length ?? -1)。")
            }
            let result = try await mosaic.finish()
            try check(
                result.width == full.width && result.height == full.height
                    && result.dataProvider!.data! as Data == full.dataProvider!.data! as Data,
                "\(axis.rawValue)像素不一致。")
            try Artwork.write(result, to: url(axis == .right ? "wide.png" : "long.png"))
            print(axis.rawValue, result.width, result.height, "逐像素一致")
            if live { try await liveScroll(axis, page: full) }
        }
        let page = try page(.down)
        let lines = try await Task.detached { try TextScan.read(page) }.value
        try check(
            lines.contains { $0.text.contains("本地") } && lines.contains { $0.sensitive && $0.text.contains("@") },
            "中英文文字或邮箱识别失败。")
        let editor = EditorModel(Artwork(page), name: "识别测试") { _ in }
        editor.applyMasks(lines)
        try check(editor.edits.marks.contains { $0.ink.fill && $0.a.y < 150 && $0.b.y > 130 }, "打码位置错误。")
        try Artwork.write(try editor.artwork.render(), to: url("redacted.png"))
        editor.undo()
        try check(editor.edits.marks.isEmpty, "自动打码无法撤销。")
        print("文字识别和敏感信息遮挡通过")
    }
}

extension Smoke {
    @MainActor static func checkDelivery(_ input: CGImage) async throws {
        let folder = url(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        let suite = "modaShot.delivery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let prefs = ScreenshotSettings(defaults: defaults)
        let recall = CaptureRecall(settings: prefs)
        let frame = FrozenFrame(image: input, size: CGSize(width: 887, height: 443.5))
        let region = CGRect(x: 50, y: 40, width: 250, height: 150)
        recall.keep(frame, region: region, for: UUID())
        try check(recall.origin == CGPoint(x: 100, y: 80), "冻结画面原点没有转换到像素。")
        var art = Artwork(try frame.cropped(to: region))
        var mark = Mark(tool: .pen, a: CGPoint(x: 20, y: 60), b: CGPoint(x: 40, y: 90), ink: Ink(.pen))
        mark.trail = [CGPoint(x: 30, y: 72)]
        art.edits.marks = [mark]
        let revised = try ImageRange.adjusted(art, frame: frame, origin: recall.origin,
            to: CGRect(x: 10, y: 15, width: 1400, height: 800))
        try check(revised.source.width == 1400 && revised.source.height == 800 && revised.unit == art.unit
            && revised.edits.marks == [mark.moved(90, 65)], "扩大截图后标注错位或粗细改变。")
        prefs.allowReframe = false
        try check(recall.frame == nil && recall.id == nil && !ScreenshotSettings(defaults: defaults).allowReframe,
            "关闭选区调整后缓存或偏好未更新。")
        prefs.allowReframe = true
        recall.keep(frame, region: region, for: UUID(), lifetime: .milliseconds(15))
        try await Task.sleep(for: .milliseconds(65))
        try check(recall.frame == nil && recall.id == nil, "冻结画面超时未释放。")

        let band = CGRect(x: 50, y: 40, width: 140, height: 90)
        let rows = try ImageRange.omitting(art.source, band: band, columns: false)
        let columns = try ImageRange.omitting(art.source, band: band, columns: true)
        try check(rows.height == 228 && rows.width == 500 && columns.width == 378 && columns.height == 300,
            "移除行列时尺寸错误。")
        do {
            _ = try ImageRange.omitting(art.source, band: art.edits.crop, columns: true)
            throw ShotError("误删了整张图。")
        } catch let failure as ShotError where failure.errorDescription == tr("请在要移除的区域两侧保留内容。") {}
        let first = try BatchImage.prepare(id: UUID(), art: Artwork(rows), name: "1", scale: 1,
            folder: folder, selected: true)
        let second = try BatchImage.prepare(id: UUID(), art: Artwork(columns), name: "2", scale: 1,
            folder: folder, selected: true)
        let wide = try BatchImage.join([first, second], horizontal: true)
        let tall = try BatchImage.join([second, first], horizontal: false)
        try check(wide.width == 878 && wide.height == 300 && tall.width == 500 && tall.height == 528, "多图拼接尺寸错误。")
        try ClipboardRequest(board).write([first.url as NSURL, second.url as NSURL])
        try check(board.pasteboardItems?.count == 2, "批量复制丢失文件。")
        let stale = ClipboardRequest(board)
        try await ImageActions.deliver(art, name: "截图", format: .path, scale: 2, request: ClipboardRequest(board), directory: folder)
        guard let path = board.string(forType: .string) else { throw ShotError("缺少文件路径。") }
        let exported = try Artwork.load(URL(fileURLWithPath: path))
        try check(exported.width == 250 && exported.height == 150, "复制路径没有应用输出倍率。")
        do {
            try stale.write(["old" as NSString])
            throw ShotError("过期复制覆盖了新内容。")
        } catch is CancellationError {}
        try await ImageActions.deliver(art, name: "截图", format: .file, scale: 1, request: ClipboardRequest(board), directory: folder)
        try check(board.string(forType: .fileURL) != nil, "复制为文件缺少文件地址。")
        let otherApp = ClipboardRequest(board)
        board.clearContents()
        board.setString("new", forType: .string)
        do {
            try otherApp.write(["old" as NSString])
            throw ShotError("覆盖了其他应用的剪贴板。")
        } catch is CancellationError {}
        let destination = folder.appendingPathComponent("compressed.png")
        let limit = 150_000
        try await ImageActions.save(Artwork(input), to: ExportDestination(url: destination, byteLimit: limit), type: .png)
        let kept = try Data(contentsOf: destination)
        try check(kept.count <= limit && NSImage(data: kept) != nil, "压缩图片无效或超过上限。")
        do {
            try await ImageActions.save(art, to: ExportDestination(url: destination, byteLimit: 1), type: .png)
            throw ShotError("无法满足大小限制时误报成功。")
        } catch let failure as ShotError where failure.errorDescription == ExportSize.tooLarge.errorDescription {}
        try check(try Data(contentsOf: destination) == kept, "压缩失败破坏了已有文件。")
        let payload = "https://example.com/modashot"
        let code = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(payload.utf8)])!.outputImage!
        let large = code.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let image = CIContext().createCGImage(large, from: large.extent)!
        try check(try TextScan.content(image, qr: true) == payload, "未正确读取二维码。")
        print("冻结选区调整、标注对齐、移除行列、批量拼接、剪贴板、二维码和目标体积导出通过")
    }
}

extension Smoke {
    @MainActor static func checkDeliveryWindows(_ input: CGImage, screen: NSScreen) async throws {
        let studio = Studio.shared
        let board = NSPasteboard.withUniqueName()
        let directory = studio.sessionURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            board.releaseGlobally()
            studio.recall.clear()
            studio.batchWindow?.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let frame = FrozenFrame(image: input, size: CGSize(width: input.width, height: input.height))
        let region = CGRect(x: 302, y: 117, width: 996, height: 581)
        let art = Artwork(try frame.cropped(to: region))
        studio.openResult(art, scale: 1)
        guard let entry = studio.lastScreenshot else { throw ShotError("未记录最新截图。") }
        func window() -> MainWindow? {
            NSApp.windows.compactMap { $0 as? MainWindow }.first { $0.recentID == entry.id && $0.isVisible }
        }
        for _ in 0..<60 where window() == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let original = window(), let model = original.editor else { throw ShotError("无法打开截图。") }
        let mark = Mark(tool: .arrow, a: CGPoint(x: 200, y: 150), b: CGPoint(x: 100, y: 200), ink: Ink(.arrow))
        model.put(mark)
        model.copyImage(close: true, pasteboard: board)
        model.put(mark.moved(0, 42))
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(40)) }
        try check(original.isVisible && board.data(forType: .png) != nil, "复制时的新标注导致窗口误关。")
        model.copyImage(close: true, pasteboard: board)
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(40)) }
        try check(!original.isVisible, "复制成功后未关闭窗口。")
        let edited = board.data(forType: .png)
        board.clearContents()
        studio.handle(.copyLast, pasteboard: board)
        for _ in 0..<100 where board.data(forType: .png) == nil { try await Task.sleep(for: .milliseconds(40)) }
        try check(edited != nil && board.data(forType: .png) == edited, "复制上一张截图没有保留标注。")
        studio.handle(.editLast)
        for _ in 0..<60 where window() == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let reopened = window(), let editor = reopened.editor else { throw ShotError("没有重新打开编辑器。") }
        try check(editor.edits.marks.count == 2, "重新打开后丢失了矢量标注。")
        studio.recall.keep(frame, region: region, for: entry.id)
        studio.handle(.reframeLast)
        try await Task.sleep(for: .milliseconds(600))
        guard let sheet = reopened.attachedSheet else { throw ShotError("调整范围面板未显示。") }
        try Artwork.write(try await ownSource(sheet).screenshot(), to: url("reframe.png"))
        studio.recall.clear()
        try await Task.sleep(for: .milliseconds(420))
        try check(editor.rangeAction == nil && reopened.attachedSheet == nil, "缓存过期后仍显示冻结画面。")
        reopened.close()
        studio.openResult(Artwork(input), scale: 1)
        try await Task.sleep(for: .milliseconds(340))
        studio.showBatch()
        guard let batch = studio.batchWindow else { throw ShotError("批量处理窗口未打开。") }
        try await Task.sleep(for: .milliseconds(950))
        try Artwork.write(try await ownSource(batch).screenshot(), to: url("batch.png"))
        batch.close()
        NSApp.windows.compactMap { $0 as? MainWindow }.filter { $0.recentID == studio.lastScreenshot?.id }.forEach { $0.close() }
        let text = try page(.down)
        let sample = PhotoEntry(name: "识别", source: text, url: url("scan.png"))
        let card = PreviewCard(Recent(media: .image(sample)), image: text, settings: studio.settings)
        card.show(screen)
        defer { card.close() }
        card.scan(qr: false, pasteboard: board)
        for _ in 0..<200 where card.working { try await Task.sleep(for: .milliseconds(50)) }
        try check(board.string(forType: .string)?.contains("@") == true, "浮窗没有复制识别结果。")
        print("复制并关闭、继续编辑、调整冻结画面、批量窗口与浮窗识别通过")
    }
}
