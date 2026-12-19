import AppKit
import AVFoundation
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

extension Smoke {
    @MainActor static func checkReliability() async throws {
        let suite = "modaShot.reliability." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        try check(!settings.instantShot && settings.action == .copyAndPreview
            && defaults.integer(forKey: ScreenshotSettings.defaultsSchemaVersionKey) == ScreenshotSettings.currentDefaultsSchemaVersion,
            "新安装默认值或迁移版本号错误。")
        try checkDefaultsMigration()
        try checkShortcutDefaultsAndMigration()
        try checkSlimMenuAndStartWindow()
        settings.privateKeywords = "internal.example\nProject Phoenix"
        let rules = ScreenshotSettings(defaults: defaults).privateKeywords
        let samples = ["hello@example.com", "182 0000 0000", "10.2.3.4", "/Users/test/Documents/",
            "Authorization: Bearer sample", "https://INTERNAL.example/", "Project Phoenix", "public heading"]
        let lines = samples.enumerated().map { index, text in
            RecognizedLine(text: text, box: CGRect(x: 10, y: 10 + index * 50, width: 240, height: 26))
        }
        let area = CGRect(x: 0, y: 0, width: 280, height: 400)
        var masks = PrivacyMask.detect(lines, rules: rules, bounds: area)
        try check(masks.count == samples.count - 1, "敏感字段或自定义规则失效。")
        masks[1].enabled = false
        let bitmap = Artwork.bitmap(280, 400)!
        bitmap.setFillColor(NSColor.white.cgColor)
        bitmap.fill(area)
        let original = bitmap.makeImage()!
        bitmap.setFillColor(NSColor(hex: 0x1a75d2).cgColor)
        bitmap.fill(CGRect(x: 0, y: 399, width: 1, height: 1))
        let frame = FrozenFrame(image: bitmap.makeImage()!, size: CGSize(width: 140, height: 200))
        let topLeft = PixelSample(frame, at: .zero)
        try check(topLeft?.hex == "#1A75D2" && topLeft?.rgb == "rgb(26, 117, 210)" && topLeft?.offset == CGPoint(x: 7, y: 7),
            "放大镜边缘像素或颜色值错误。")
        try check(PixelSample(frame, at: CGPoint(x: 0.5, y: 0))?.hex == "#FFFFFF"
            && PixelSample(frame, at: CGPoint(x: 140, y: 200)) == nil, "取色未按屏幕倍率定位或越界。")
        let result = try PrivacyMask.flattened(original, masks: masks)
        let pixels = NSBitmapImageRep(cgImage: result)
        let covered = pixels.colorAt(x: 60, y: 20)!.usingColorSpace(.sRGB)!
        let uncovered = pixels.colorAt(x: 60, y: 70)!.usingColorSpace(.sRGB)!
        try check(covered.alphaComponent == 1 && covered.redComponent < 0.25 && uncovered.redComponent > 0.95,
            "遮挡必须完全不透明，取消遮挡的位置应显示原图。")
        let now = Date()
        let item = HistoryItem(id: UUID(), name: "Screenshot", date: now, application: "Browser", preview: result,
            text: "Local text 本地识别 Cafe\u{301}")
        try check(item.matches("本地", app: "Browser", days: 1) && item.matches("LOCAL", app: "", days: 0)
            && item.matches("CAFÉ", app: "", days: 0) && item.matches("", app: "Browser", days: 0)
            && !item.matches("", app: "Terminal", days: 0)
            && !item.matches("", app: "", days: 1, now: now.addingTimeInterval(90_000)), "历史筛选错误。")
        let old = SavedShot(id: UUID(), name: "older", date: now, size: area.size, scale: 2, bytes: 256)
        let upgraded = try JSONDecoder().decode(SavedShot.self, from: JSONEncoder().encode(old))
        try check(upgraded.sourceApp == nil, "旧历史格式读取失败。")
        let file = url("thumbnail-test.png")
        try Artwork.write(original, to: file)
        let photo = PhotoEntry(saved: upgraded, url: file)
        let initial = try await photo.thumbnail(maxEdge: 400)
        var ink = Ink(.mosaic)
        ink.fill = true
        photo.edits.marks.append(Mark(tool: .mosaic, a: .zero, b: CGPoint(x: 100, y: 90), ink: ink))
        let redacted = try await photo.thumbnail(maxEdge: 400)
        let pixel = NSBitmapImageRep(cgImage: redacted).colorAt(x: 30, y: 30)!.usingColorSpace(.sRGB)!
        try check(initial !== redacted && pixel.redComponent < 0.25, "历史缩略图仍显示遮挡前的内容。")
        photo.edits.crop = CGRect(x: 20, y: 30, width: 100, height: 180)
        let cropped = try await photo.thumbnail(maxEdge: 400)
        try check(cropped.width == 100 && cropped.height == 180, "历史缩略图没有应用裁剪。")
        try await checkSharedPNG(original)
        try await checkStoredPreviews(original)
        var format = AudioStreamBasicDescription()
        format.mFormatFlags = kAudioFormatFlagIsFloat
        format.mBitsPerChannel = 32
        var audio: [Float] = [0.1, -0.8, 0.2, 0.0]
        let peak = audio.withUnsafeMutableBytes { bytes in
            RecordingMeter.peak(AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count),
                mData: bytes.baseAddress), format: format)
        }
        let meter = RecordingMeter()
        meter.add(peak, microphone: true)
        meter.add(0.4, microphone: false)
        let levels = meter.drain()
        try check(abs(levels.microphone - 0.8) < 0.001 && levels.system == 0.4 && meter.drain().microphone == 0,
            "音频电平串线或取峰值错误。")
        var signal = RecordingSignal()
        signal.update(0, elapsed: 7)
        try check(!signal.silent, "过早提示无信号。")
        signal.update(0, elapsed: 9)
        try check(signal.silent, "未提示无信号。")
        signal.update(peak, elapsed: 10)
        try check(!signal.silent && signal.level > 0, "声音恢复后仍显示告警。")
        let previous = url("verified.mp4")
        try Data("original".utf8).write(to: previous)
        do {
            try await MediaExport.write(to: previous, verify: { try await MediaExport.validateVideo($0) }) { temp in
                try Data("invalid".utf8).write(to: temp)
            }
        } catch {}
        try check(try Data(contentsOf: previous) == Data("original".utf8), "损坏的成片覆盖了已有文件。")
        print("逐项遮挡、关键词、历史筛选、音频电平与无信号提示、导出回滚通过")
    }

    @MainActor static func checkDefaultsMigration() throws {
        // 1. 模拟旧版 v0 已写入 instantShot=true 与 action=.preview，首次升级迁移为新默认值。
        let legacySuite = "modaShot.migration.legacy." + UUID().uuidString
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(true, forKey: "instantShot")
        legacyDefaults.set(try JSONEncoder().encode(ScreenshotAction.preview), forKey: "screenshotWorkflow")
        let migrated = ScreenshotSettings(defaults: legacyDefaults)
        try check(!migrated.instantShot && migrated.action == .copyAndPreview
            && legacyDefaults.integer(forKey: ScreenshotSettings.defaultsSchemaVersionKey) == ScreenshotSettings.currentDefaultsSchemaVersion,
            "旧版默认配置未一次性迁移至保留选区与复制并显示浮窗。")
        // 2. 迁移完成后用户手动改回 instantShot=true / action=.preview，重启后必须保留不再被覆盖。
        migrated.instantShot = true
        migrated.action = .preview
        let reloaded = ScreenshotSettings(defaults: legacyDefaults)
        try check(reloaded.instantShot && reloaded.action == .preview, "迁移后用户手动修改的设置被再次覆盖。")
        // 3. 旧版用户若显式选择了非默认交付动作（如仅保存），迁移时保留该交付动作，仅迁移 instantShot。
        let customSuite = "modaShot.migration.custom." + UUID().uuidString
        let customDefaults = UserDefaults(suiteName: customSuite)!
        defer { customDefaults.removePersistentDomain(forName: customSuite) }
        customDefaults.set(true, forKey: "instantShot")
        customDefaults.set(try JSONEncoder().encode(ScreenshotAction.file), forKey: "screenshotWorkflow")
        let customMigrated = ScreenshotSettings(defaults: customDefaults)
        try check(!customMigrated.instantShot && customMigrated.action == .file, "迁移误覆盖了用户自定义交付动作。")
    }

    @MainActor static func checkShortcutDefaultsAndMigration() throws {
        // 1. 断言全部默认全局快捷键符合 ⌃⇧ 统一语义方案且两两零冲突。
        let mods = UInt32(controlKey | shiftKey)
        let expected: [Shortcut: (Int, String)] = [
            .screenshot: (kVK_ANSI_A, "A"),
            .window: (kVK_ANSI_W, "W"),
            .display: (kVK_ANSI_F, "F"),
            .scroll: (kVK_ANSI_L, "L"),
            .captureText: (kVK_ANSI_O, "O"),
            .pinArea: (kVK_ANSI_P, "P"),
            .gif: (kVK_ANSI_G, "G"),
            .movie: (kVK_ANSI_V, "V"),
            .stop: (kVK_ANSI_S, "S"),
            .pause: (kVK_Space, "空格"),
        ]
        var seen = Set<UInt32>()
        for shortcut in Shortcut.allCases {
            if let (code, name) = expected[shortcut] {
                guard let combo = shortcut.standard else {
                    throw ShotError("缺少默认快捷键：\(shortcut.rawValue)")
                }
                try check(combo.code == UInt32(code) && combo.modifiers == mods && combo.name == name,
                    "默认快捷键不符合 ⌃⇧ 统一方案：\(shortcut.rawValue) -> \(combo.display)")
                try check(seen.insert(combo.id).inserted, "默认快捷键存在冲突：\(combo.display)")
            } else {
                try check(shortcut.standard == nil, "低频槽位应默认留空：\(shortcut.rawValue)")
            }
        }
        try check(seen.count == expected.count && GlobalKeys.standard.count == expected.count,
            "默认全局快捷键数量与预期不一致。")

        // 2. 验证 .scroll 编解码兼容、缺失 .scroll / 含未知键的老 JSON 安全解码，以及 CapturePlan.scroll 兼容。
        let roundTrip = try JSONEncoder().encode(GlobalKeys.standard)
        let decoded = GlobalKeys.decodeBindings(from: roundTrip)
        try check(decoded?[.scroll] == Shortcut.scroll.standard && decoded?.count == expected.count,
            ".scroll 快捷键编解码失败。")
        let legacyArrayJSON = Data("""
        ["screenshot",{"code":0,"modifiers":6144,"name":"A"},"removedLegacySlot",{"code":1,"modifiers":6144,"name":"S"}]
        """.utf8)
        let decodedLegacyArray = GlobalKeys.decodeBindings(from: legacyArrayJSON)
        try check(decodedLegacyArray?.count == 1 && decodedLegacyArray?[.screenshot]?.name == "A"
            && decodedLegacyArray?[.scroll] == nil, "缺失 .scroll 或含旧键名数组 JSON 解码失败。")
        let legacyObjectJSON = Data("""
        {"screenshot":{"code":0,"modifiers":6144,"name":"A"},"unknownKey":{"code":2,"modifiers":6144,"name":"D"}}
        """.utf8)
        let decodedLegacyObject = GlobalKeys.decodeBindings(from: legacyObjectJSON)
        try check(decodedLegacyObject?.count == 1 && decodedLegacyObject?[.screenshot]?.name == "A",
            "字典对象格式旧快捷键 JSON 解码失败。")
        let oldPlanJSON = Data("""
        {"name":"Quick","scope":"区域","instant":false}
        """.utf8)
        let decodedOldPlan = try JSONDecoder().decode(CapturePlan.self, from: oldPlanJSON)
        try check(decodedOldPlan.name == "Quick" && decodedOldPlan.scope == .area && decodedOldPlan.scroll == nil,
            "缺少 scroll 字段的旧 CapturePlan 解码失败。")
        let scrollPlan = CapturePlan(name: "Long", scope: .area, scroll: .down)
        let decodedScrollPlan = try JSONDecoder().decode(CapturePlan.self, from: JSONEncoder().encode(scrollPlan))
        try check(decodedScrollPlan == scrollPlan && decodedScrollPlan.symbol == ScrollAxis.down.symbol,
            "带 scroll 的 CapturePlan 编解码失败。")

        // 3. 验证 defaultsSchemaVersion 1 -> 2 一次性迁移：刷新旧热键、不重跑 v0->v1，且升级后用户自定义不再被覆盖。
        let suite = "modaShot.migration.v2." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(1, forKey: ScreenshotSettings.defaultsSchemaVersionKey)
        defaults.set(true, forKey: "instantShot")
        let oldBindings: [Shortcut: KeyCombo] = [
            .screenshot: KeyCombo(code: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey), name: "A"),
            .pause: KeyCombo(code: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), name: "P"),
        ]
        defaults.set(try JSONEncoder().encode(oldBindings), forKey: GlobalKeys.storageKey)
        let migratedKeys = GlobalKeys(defaults: defaults)
        let migratedSettings = ScreenshotSettings(defaults: defaults)
        try check(defaults.integer(forKey: ScreenshotSettings.defaultsSchemaVersionKey) == 2,
            "迁移后 defaultsSchemaVersion 未写回 2。")
        try check(migratedKeys.bindings == GlobalKeys.standard,
            "version 1 -> 2 未刷新为统一 ⌃⇧ 默认热键。")
        try check(migratedSettings.instantShot, "version 1 -> 2 迁移不应重跑 v0 -> v1 覆盖用户偏好。")
        var custom = migratedKeys.bindings
        let customScroll = KeyCombo(code: UInt32(kVK_ANSI_J), modifiers: UInt32(controlKey | optionKey | cmdKey), name: "J")
        custom[.scroll] = customScroll
        custom[.gif] = nil
        defaults.set(try JSONEncoder().encode(custom), forKey: GlobalKeys.storageKey)
        let reloadedKeys = GlobalKeys(defaults: defaults)
        try check(reloadedKeys.bindings[.scroll] == customScroll && reloadedKeys.bindings[.gif] == nil,
            "升级至 version 2 后，用户自定义热键被二次迁移覆盖。")
        print("默认全局快捷键零冲突、.scroll 编解码兼容与 version 1 -> 2 一次性迁移通过")
    }

    @MainActor static func checkSlimMenuAndStartWindow() throws {
        let suite = "modaShot.menu." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let studio = Studio(defaults: defaults)
        let menu = NSMenu()
        studio.menuNeedsUpdate(menu)
        let topLevel = menu.items.filter { !$0.isSeparatorItem }
        try check(topLevel.count <= 15, "一级菜单未瘦身至 15 项以内，当前 \(topLevel.count) 项。")
        guard let scrollItem = topLevel.first(where: { $0.title.hasPrefix(Shortcut.scroll.title) }),
            scrollItem is MenuAction, scrollItem.action != nil, scrollItem.submenu == nil
        else { throw ShotError("顶层「滚动截图」必须直接可点且不得挂载 submenu。") }
        guard let moreMenu = topLevel.first(where: { $0.title == tr("更多捕捉") })?.submenu else {
            throw ShotError("缺少「更多捕捉」子菜单。")
        }
        guard let scrollDirections = moreMenu.item(withTitle: tr("滚动方向")),
            !(scrollDirections is MenuAction),
            let scrollMenu = scrollDirections.submenu,
            scrollMenu.items.count == 4
        else { throw ShotError("「更多捕捉」缺少 4 方向「滚动方向」子菜单。") }
        for axis in ScrollAxis.allCases {
            guard let axisItem = scrollMenu.item(withTitle: tr(axis.rawValue)),
                axisItem is MenuAction, axisItem.action != nil, axisItem.submenu == nil
            else { throw ShotError("滚动方向菜单项缺失或存在 action/submenu 冲突：\(axis.rawValue)") }
        }
        func checkNoActionSubmenuConflict(_ target: NSMenu) throws {
            for entry in target.items {
                if let sub = entry.submenu {
                    try check(!(entry is MenuAction), "MenuAction 挂载 submenu 会被 AppKit 覆盖为 submenuAction 导致点击失效：\(entry.title)")
                    try checkNoActionSubmenuConflict(sub)
                }
            }
        }
        try checkNoActionSubmenuConflict(menu)
        let moreTitles = moreMenu.items.map(\.title)
        for required in [tr("滚动方向"), Shortcut.multiArea.title, tr("隐私截图"), tr("重复上次选区"), tr("捕捉方案"),
            tr("打开图片…"), tr("标注剪贴板图片"), tr("双图对比…"), tr("转换 GIF 或 MP4…")]
        {
            try check(moreTitles.contains(where: { $0.hasPrefix(required) }), "「更多捕捉」缺少项：\(required)")
        }
        guard let helpMenu = topLevel.first(where: { $0.title == tr("帮助") })?.submenu else {
            throw ShotError("缺少「帮助」子菜单。")
        }
        try check(helpMenu.item(withTitle: tr("modaShot 官网")) != nil
            && helpMenu.item(withTitle: tr("GitHub 仓库")) != nil
            && helpMenu.item(withTitle: tr("检测更新")) != nil, "「帮助」子菜单缺少官网、GitHub 或检测更新。")
        print("菜单栏瘦身与滚动/更多捕捉/帮助子菜单结构通过")
    }

    @MainActor static func checkStoredPreviews(_ source: CGImage) async throws {
        let folder = url(UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let file = folder.appendingPathComponent("source.png")
        try Artwork.write(source, to: file)
        let store = ShotStore(directory: folder.appendingPathComponent("History"))
        var limits = OutputPreferences()
        let shot = SavedShot(id: UUID(), name: "Test", date: Date(), size: CGSize(width: source.width, height: source.height),
            scale: 1, bytes: try ExportSize.bytes(file))
        let preview = store.previewPath(shot.id)
        try store.retain(shot, source: file, limits: limits, preview: source)
        try check(!files.fileExists(atPath: preview.path), "仅本次运行时写入了持久缩略图。")
        limits.days = 7
        try store.retain(shot, source: file, limits: limits, preview: source)
        let session = folder.appendingPathComponent("Session")
        try files.createDirectory(at: session, withIntermediateDirectories: true)
        let storage = HistoryStorage(directory: store.directory)
        let saved = try await storage.restore(limits: limits, session: session)
        guard let item = saved.first else { throw ShotError("无法恢复历史。") }
        let original = session.appendingPathComponent(item.id.uuidString + ".png")
        try check(try item.storageBytes == shot.bytes + ExportSize.bytes(preview), "空间限制遗漏预览文件。")
        let photo = PhotoEntry(saved: item, url: original, preview: preview)
        _ = try await photo.thumbnail(maxEdge: 400)
        photo.edits.crop = CGRect(x: 3, y: 3, width: 40, height: 42)
        try check(try await photo.thumbnail(maxEdge: 400).width == 40, "裁剪后仍在使用持久缩略图。")
        try Data("corrupt".utf8).write(to: preview)
        let fallback = PhotoEntry(saved: item, url: original, preview: preview)
        try check(try await fallback.thumbnail(maxEdge: 400).width == source.width, "损坏预览未回退到原图。")
        limits.days = 0
        let kept = try await storage.update(limits)
        try check(kept.isEmpty && !files.fileExists(atPath: preview.path) && files.fileExists(atPath: original.path),
            "关闭历史保留后未清理预览，或误删当前会话文件。")
        limits.days = 7
        let migrated = try await storage.update(limits, adding: shot, source: file)
        try check(migrated.contains(shot.id), "未能保留旧格式记录。")
        let legacy = PhotoEntry(saved: shot, url: original, preview: preview)
        _ = try await legacy.thumbnail(maxEdge: 400, storage: storage, limits: limits)
        try check(files.fileExists(atPath: preview.path), "旧历史浏览后没有补齐缩略图。")
        try files.removeItem(at: store.path(shot.id))
        try store.load()
        try check(store.shots.isEmpty && !files.fileExists(atPath: preview.path), "缺失原图仍保留了缩略图。")
        var artwork = Artwork(source)
        var ink = Ink(.mosaic)
        ink.fill = true
        artwork.edits.marks = [Mark(tool: .mosaic, a: .zero, b: CGPoint(x: 36, y: 36), ink: ink)]
        let output = try await ImageActions.encodePNG(artwork).value
        try store.retain(shot, source: file, limits: limits, rendered: output)
        try check(try Data(contentsOf: store.path(shot.id)) == output && store.shots.first?.bytes == output.count
            && Data(contentsOf: file) != output, "持久历史丢失遮挡，或覆盖了会话原图。")
    }

    @MainActor static func checkDrafts(_ source: CGImage) async throws {
        let suite = "modaShot.drafts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let folder = url(UUID().uuidString)
        let directory = folder.appendingPathComponent("Drafts")
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? files.removeItem(at: folder)
        }
        let settings = ScreenshotSettings(defaults: defaults)
        let library = DraftLibrary(directory: directory)
        library.start(settings)
        let photo = PhotoEntry(name: "Draft", source: source, url: folder.appendingPathComponent("photo.png"), capture: true)
        photo.scale = 2
        let entry = Recent(media: .image(photo))
        let archived = await withCheckedContinuation { continuation in
            photo.archive { continuation.resume(returning: $0) }
        }
        photo.edits.marks = [Mark(tool: .text, a: CGPoint(x: 70, y: 55), b: .zero, ink: Ink(.text), text: "Test")]
        library.save(entry)
        await library.flush()
        try check(archived && library.items.isEmpty && !files.fileExists(atPath: directory.path), "草稿默认开启或关闭后仍写盘。")
        settings.drafts.days = 1
        library.save(entry)
        photo.edits.crop = CGRect(x: 2, y: 5, width: 120, height: 80)
        photo.edits.border.index = 2
        photo.edits.annotationUnit = 2
        library.save(entry)
        await library.flush()
        let restored = DraftLibrary(directory: directory)
        restored.start(ScreenshotSettings(defaults: defaults))
        let reopened = try await restored.reopen(entry.id, in: folder)
        guard let loaded = reopened.screenshot else { throw ShotError("草稿缺少原图。") }
        try check(try loaded.edits == photo.edits && loaded.scale == 2 && Data(contentsOf: photo.file) == Data(contentsOf: loaded.file),
            "跨次恢复丢失矢量标注、背景、裁剪、原图或倍率。")
        let storage = DraftStorage(directory: directory)
        let metadata = try await storage.update(settings.drafts)
        try check(try metadata.count == 1 && metadata[0].bytes > ExportSize.bytes(photo.file), "空间上限没有包含标注。")
        let expired = try await storage.update(settings.drafts, now: Date().addingTimeInterval(86401))
        try check(try expired.isEmpty && files.contentsOfDirectory(atPath: directory.path).isEmpty && files.fileExists(atPath: loaded.file.path),
            "过期清理未删除草稿，或误删了会话原图。")
        let info = SavedShot(id: UUID(), name: "test", date: Date(), size: photo.originalSize, scale: 2, bytes: 0)
        let draft = EditDraft(photo: info, edits: photo.edits)
        _ = try await storage.update(settings.drafts, draft: draft, source: photo.file)
        let pruned = try await storage.update(DraftLimits(days: 1, megabytes: 0))
        try check(pruned.isEmpty, "降低空间上限未清理草稿。")
        library.save(entry)
        settings.drafts.days = 0
        await library.flush()
        try check(try library.items.isEmpty && files.contentsOfDirectory(atPath: directory.path).isEmpty,
            "关闭草稿后未取消延迟保存。")
        print("编辑草稿默认关闭、跨次恢复、配额、过期与关闭清理通过")
    }

    @MainActor static func checkSharedPNG(_ source: CGImage) async throws {
        let board = NSPasteboard.withUniqueName()
        let folder = url(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
        }
        let photo = PhotoEntry(name: "photo", source: source, url: folder.appendingPathComponent("photo.png"), capture: true)
        let png = ImageActions.encodePNG(Artwork(source))
        let archived = await withCheckedContinuation { continuation in
            photo.archive(png: png) { continuation.resume(returning: $0) }
        }
        try check(archived, "共享 PNG 归档失败。")
        try await ImageActions.autoSave(source, name: "output", folder: folder, type: .png, png: png)
        try await ImageActions.copy(Artwork(source), to: board, png: png)
        let data = try Data(contentsOf: photo.file)
        let saved = try Data(contentsOf: folder.appendingPathComponent("output.png"))
        try check(data == saved && saved == board.data(forType: .png), "原尺寸输出与归档数据不一致。")
        try await ImageActions.copy(Artwork(source), to: board, scale: 2, png: png)
        guard let small = board.data(forType: .png), let scaled = NSBitmapImageRep(data: small) else {
            throw ShotError("缺少缩放后的剪贴板数据。")
        }
        try check(scaled.pixelsWide == source.width / 2, "缩放复制意外复用原图。")
        try await ImageActions.autoSave(source, name: "small", folder: folder, type: .jpeg, scale: 2, png: png)
        let file = folder.appendingPathComponent("small").appendingPathExtension(UTType.jpeg.preferredFilenameExtension!)
        guard let output = CGImageSourceCreateWithURL(file as CFURL, nil) else { throw ShotError("缺少 JPEG 文件。") }
        try check(CGImageSourceGetType(output) as String? == UTType.jpeg.identifier, "保存格式被原图缓存覆盖。")
    }

    @MainActor static func checkRecovery(_ segments: [URL]) async throws {
        let root = url(UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        var owner: RecordingStore? = RecordingStore(root: root)
        let directory = try owner!.create(name: "可恢复片段", mode: .video, fps: 30)
        for (index, source) in segments.enumerated() {
            try manager.copyItem(at: source, to: directory.appendingPathComponent("00000\(index)-test.mp4"))
        }
        try Data("partial".utf8).write(to: directory.appendingPathComponent("000002-test.mp4"))
        let other = RecordingStore(root: root)
        try check(await other.recover().isEmpty, "活动录制被其他实例接管。")
        owner = nil
        let recovered = await other.recover()
        guard let clip = recovered.first else { throw ShotError("异常退出后没有找回可用片段。") }
        try check(clip.files.count == segments.count && other.damaged == 1 && other.bytes > 0,
            "恢复片段或缓存统计不正确。")
        try check(await other.recover().isEmpty, "同一片段被重复恢复。")
        try check(other.cleanExported(excluding: []).isEmpty, "清理误删未导出片段。")
        try other.markExported(clip)
        try check(other.cleanExported(excluding: [directory]).isEmpty, "清理误删打开中的片段。")
        try check(other.cleanExported(excluding: []).contains(directory) && !manager.fileExists(atPath: directory.path),
            "导出完成后的缓存未清理。")
        print("录制目录互斥、异常恢复、跳过损坏片段、缓存用量与安全清理通过")
    }

    @MainActor static func checkPrivacyWindows(on screen: NSScreen) async throws {
        let suite = "modaShot.private." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let draftDirectory = url(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: draftDirectory) }
        let studio = Studio(defaults: defaults, drafts: DraftLibrary(directory: draftDirectory))
        studio.settings.drafts.days = 7
        studio.drafts.start(studio.settings)
        let board = NSPasteboard.withUniqueName()
        let manager = FileManager.default
        try manager.createDirectory(at: studio.sessionURL, withIntermediateDirectories: true)
        defer {
            studio.privacyWindow?.close()
            studio.libraryWindow?.close()
            studio.closePreviews()
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: studio.sessionURL)
        }
        let sample = try page(.down).cropping(to: CGRect(x: 0, y: 0, width: 800, height: 450))!
        studio.settings.action = ScreenshotAction(destination: .preview, copies: true, saves: true)
        studio.settings.folder = studio.sessionURL
        studio.settings.privateKeywords = "Section"
        let boardState = NSPasteboard.general.changeCount
        let origin = FrozenFrame(image: sample, size: CGSize(width: 800, height: 450))
        studio.recall.keep(origin, region: CGRect(x: 0, y: 0, width: 200, height: 200), for: UUID())
        var shot = ShotOptions(action: studio.settings.action, includeCursor: false, hideDesktopIcons: true)
        shot.command = .text
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1, pasteboard: board)
        try check(board.string(forType: .string)?.localizedCaseInsensitiveContains("Section") == true,
            "选区没有直接复制识别文字。")
        let payload = "https://example.com/modashot"
        let qr = CIFilter(name: "CIQRCodeGenerator", parameters: ["inputMessage": Data(payload.utf8)])!.outputImage!
            .transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let code = CIContext().createCGImage(qr, from: qr.extent)!
        shot.command = .qr
        try await studio.completeScreenshot(code, shot: shot, screen: screen, scale: 1, pasteboard: board)
        try check(board.string(forType: .string) == payload && studio.history.isEmpty && studio.preview == nil,
            "选区二维码识别错误或触发了默认交付。")
        let previous = board.changeCount
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1, pasteboard: board)
        try check(previous == board.changeCount, "没有二维码时改写了剪贴板。")
        shot.command = nil
        shot.isPrivate = true
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1)
        guard let review = studio.privacy, let panel = studio.privacyWindow else { throw ShotError("未打开隐私核对。") }
        for _ in 0..<160 where review.scanning { try await Task.sleep(for: .milliseconds(50)) }
        try check(!review.scanning && !review.masks.isEmpty, "没有自动检测到遮挡内容。")
        try check(studio.history.isEmpty && studio.recall.frame == nil && studio.preview == nil,
            "隐私截图进入历史、回溯或浮窗。")
        try check(try manager.contentsOfDirectory(atPath: studio.sessionURL.path).isEmpty, "隐私原图被写入临时目录。")
        try check(NSPasteboard.general.changeCount == boardState, "确认前写入了系统剪贴板。")
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(panel).screenshot(), to: url("privacy.png"))
        review.confirm(save: false, pasteboard: board)
        for _ in 0..<100 where review.exporting { try await Task.sleep(for: .milliseconds(40)) }
        try check(board.data(forType: .png) != nil && studio.privacy == nil && studio.history.isEmpty,
            "隐私截图确认后未释放或没有交付图像。")
        shot.isPrivate = false
        shot.sourceApp = "Browser"
        shot.action = .preview
        var annotated = Artwork(sample)
        annotated.edits.marks = [Mark(tool: .rect, a: CGPoint(x: 12, y: 30), b: CGPoint(x: 230, y: 165), ink: Ink(.rect))]
        shot.annotations = annotated.edits
        shot.command = .privacy
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1)
        guard let reviewImage = studio.privacy?.image else { throw ShotError("没有在选区进入隐私核对。") }
        let reviewBytes = try await ImageActions.encodePNG(Artwork(reviewImage)).value
        let expected = try await ImageActions.encodePNG(annotated).value
        try check(reviewBytes == expected && studio.history.isEmpty && studio.preview == nil,
            "隐私核对遗漏选区标注或触发了自动输出。")
        studio.privacyWindow?.close()
        await studio.drafts.flush()
        try check(studio.drafts.items.isEmpty && !manager.fileExists(atPath: draftDirectory.path), "隐私截图写入了编辑草稿。")
        shot.command = nil
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1)
        guard let preview = studio.preview else { throw ShotError("未显示标注结果。") }
        let actual = try await ImageActions.encodePNG(Artwork(preview.image)).value
        try check(expected == actual && studio.lastScreenshot?.screenshot?.edits == annotated.edits,
            "浮窗未显示标注，或重新编辑时丢失矢量图层。")
        let previousPanels = Set(NSApp.windows)
        preview.pin()
        shot.command = .pin
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1)
        func visiblePins() -> [NSWindow] {
            NSApp.windows.filter { !previousPanels.contains($0) && $0.isVisible && $0.title == tr("置顶图片") }
        }
        for _ in 0..<30 where visiblePins().count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pinned = visiblePins()
        try check(pinned.count == 2 && studio.preview == nil && studio.history.count == 1,
            "浮窗或选区没有独立置顶，或置顶导致重复归档。")
        for panel in pinned {
            panel.contentView = nil
            panel.close()
        }
        studio.showLibrary()
        try await Task.sleep(for: .milliseconds(620))
        guard let library = studio.libraryWindow else { throw ShotError("搜索窗口未显示。") }
        try Artwork.write(try await ownSource(library).screenshot(), to: url("history.png"))
        try check(studio.lastScreenshot?.historyPhoto?.sourceApp == "Browser", "历史遗漏来源信息。")
        await studio.drafts.flush()
        try check(studio.drafts.items.count == 1, "普通截图的原位标注未进入已开启的编辑草稿。")
        print("隐私截图绕过原图输出、历史、回溯、浮窗与编辑草稿，核对和历史窗口通过")
    }
}
