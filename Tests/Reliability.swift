import AppKit
import AVFoundation
import Carbon.HIToolbox
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaHotKey
import ModaPermissions
import ModaUpdate
import SwiftUI
import UniformTypeIdentifiers
@testable import modaShot

extension Smoke {
    @MainActor static func checkReliability() async throws {
        let suite = "modaShot.reliability." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenshotSettings(defaults: defaults)
        try check(!settings.instantShot && settings.action == .copyAndPreview
            && defaults.integer(forKey: ScreenshotSettings.defaultsSchemaVersionKey) == ScreenshotSettings.currentDefaultsSchemaVersion,
            "新安装默认值或迁移版本号错误。")
        try check(!SelectionSession.isSelectable(layer: 20, bundleID: "com.apple.dock")
            && SelectionSession.isSelectable(layer: 0, bundleID: "com.apple.Safari")
            && SelectionSession.isSelectable(layer: 20, bundleID: "com.example.panel")
            && SelectionSession.isSelectable(layer: 101, bundleID: nil),
            "窗口命中应只排除程序坞整屏窗口，保留普通窗口与弹窗。")
        try checkDefaultsMigration()
        try checkShortcutDefaultsAndMigration()
        try checkSlimMenuAndStartWindow()
        try await checkEditorToolbarPinAndLoupe()
        try await checkRecordingCancelSettingsAndGuide()
        try checkModaKitIntegration()
        try checkModaDiagnosticsIntegration()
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
        let bitmap = Artwork.bitmap(280, 400, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))!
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
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1, pasteboard: board)
        guard let review = studio.privacy, let panel = studio.privacyWindow else { throw ShotError("未打开隐私核对。") }
        for _ in 0..<160 where review.scanning { try await Task.sleep(for: .milliseconds(50)) }
        try check(!review.scanning && !review.masks.isEmpty, "没有自动检测到遮挡内容。")
        try check(studio.history.isEmpty && studio.recall.frame == nil && studio.preview == nil,
            "隐私截图进入历史、回溯或浮窗。")
        try check(try manager.contentsOfDirectory(atPath: studio.sessionURL.path).isEmpty, "隐私原图被写入临时目录。")
        try check(board.changeCount == previous, "确认前写入了隐私截图的交付目标。")
        try await Task.sleep(for: .milliseconds(350))
        try Artwork.write(try await ownSource(panel).screenshot(), to: url("privacy.png"))
        review.confirm(save: false)
        await review.exportTask?.value
        try check(board.data(forType: .png) != nil && studio.privacy == nil && studio.history.isEmpty,
            "隐私截图确认后未释放或没有交付图像。")
        shot.isPrivate = false
        shot.sourceApp = "Browser"
        shot.action = .preview
        var annotated = Artwork(sample)
        annotated.edits.marks = [Mark(tool: .rect, a: CGPoint(x: 12, y: 30), b: CGPoint(x: 230, y: 165), ink: Ink(.rect))]
        shot.annotations = annotated.edits
        shot.command = .privacy
        let beforeCancel = board.changeCount
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1, pasteboard: board)
        guard let reviewImage = studio.privacy?.image else { throw ShotError("没有在选区进入隐私核对。") }
        let reviewBytes = try await ImageActions.encodePNG(Artwork(reviewImage)).value
        let expected = try await ImageActions.encodePNG(annotated).value
        try check(reviewBytes == expected && studio.history.isEmpty && studio.preview == nil,
            "隐私核对遗漏选区标注或触发了自动输出。")
        studio.privacyWindow?.close()
        try check(board.changeCount == beforeCancel, "取消隐私截图后发生了复制。")
        await studio.drafts.flush()
        try check(studio.drafts.items.isEmpty && !manager.fileExists(atPath: draftDirectory.path), "隐私截图写入了编辑草稿。")
        shot.command = nil
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1, pasteboard: board)
        guard let preview = studio.preview else { throw ShotError("未显示标注结果。") }
        let actual = try await ImageActions.encodePNG(Artwork(try preview.fullResolutionImage())).value
        try check(samePixels(preview.image, PreviewCard.thumbnail(reviewImage, maxEdge: 480))
            && expected == actual && studio.lastScreenshot?.screenshot?.edits == annotated.edits,
            "浮窗未显示标注，或重新编辑时丢失矢量图层。")
        let previousPanels = Set(NSApp.windows)
        preview.pin()
        shot.command = .pin
        try await studio.completeScreenshot(sample, shot: shot, screen: screen, scale: 1, pasteboard: board)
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

    @MainActor static func checkEditorToolbarPinAndLoupe() async throws {
        let board = NSPasteboard.withUniqueName()
        let pinBoard = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            pinBoard.releaseGlobally()
        }
        var writes: [NSPasteboard.Name] = []
        try await ClipboardRequest.$didWrite.withValue({ writes.append($0.name) }) {
            try await checkEditorAndPinActions(board: board, pinBoard: pinBoard)
        }
        try check(writes == [board.name, board.name, board.name, pinBoard.name], "编辑器或贴图的复制次数或目标错误。")
    }

    @MainActor private static func checkEditorAndPinActions(board: NSPasteboard, pinBoard: NSPasteboard) async throws {
        func keyEvent(_ code: Int, _ char: String = "", flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: UInt16(code))!
        }
        let bitmap = Artwork.bitmap(600, 400)!
        bitmap.setFillColor(NSColor(hex: 0x336699).cgColor)
        bitmap.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let image = bitmap.makeImage()!
        let suite = "modaShot.pr3." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite); Studio.shared.dismissScanNotice() }

        // 1. 编辑器 [ / ] 步进限幅、I 切换检查器、⌘D 复制选中标注 + 撤销重做
        let model = EditorModel(Artwork(image), name: "PR3测试", settings: ScreenshotSettings(defaults: defaults)) { _ in }
        model.pasteboard = board
        let win = MainWindow(contentRect: CGRect(x: 80, y: 80, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let canvas = DrawingView(model: model)
        canvas.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        win.contentView = canvas; win.editor = model; win.configureToolbar(); win.makeFirstResponder(canvas)
        defer { win.close() }

        model.choose(.select)
        try check(!model.adjustStyleSize(by: 1), "无选中标注的选择工具不应响应 [ / ]。")
        model.choose(.arrow)
        let arrowStart = model.ink.width
        canvas.keyDown(with: keyEvent(kVK_ANSI_RightBracket, "]"))
        try check(model.ink.width == arrowStart + 1, "] 未步进增大箭头线宽。")
        for _ in 0..<25 { canvas.keyDown(with: keyEvent(kVK_ANSI_RightBracket, "]")) }
        try check(model.ink.width == 14, "箭头线宽超出上限 14。")
        for _ in 0..<25 { canvas.keyDown(with: keyEvent(kVK_ANSI_LeftBracket, "[")) }
        try check(model.ink.width == 1, "箭头线宽低于下限 1。")
        model.choose(.text)
        for _ in 0..<40 { canvas.keyDown(with: keyEvent(kVK_ANSI_RightBracket, "]")) }
        try check(model.ink.fontSize == 64, "文字字号超出上限 64。")
        for _ in 0..<40 { canvas.keyDown(with: keyEvent(kVK_ANSI_LeftBracket, "[")) }
        try check(model.ink.fontSize == 10, "文字字号低于下限 10。")
        model.choose(.mosaic)
        for _ in 0..<30 { canvas.keyDown(with: keyEvent(kVK_ANSI_RightBracket, "]")) }
        try check(model.ink.width == 40, "马赛克大小超出上限 40。")
        for _ in 0..<30 { canvas.keyDown(with: keyEvent(kVK_ANSI_LeftBracket, "[")) }
        try check(model.ink.width == 3, "马赛克大小低于下限 3。")

        let arrowMark = Mark(tool: .arrow, a: CGPoint(x: 60, y: 60), b: CGPoint(x: 180, y: 140), ink: Ink(.arrow))
        model.put(arrowMark)
        canvas.keyDown(with: keyEvent(kVK_ANSI_RightBracket, "]"))
        try check(model.selected?.ink.width == arrowMark.ink.width + 1, "选中标注时 ] 未同步修改线宽。")
        model.undo()
        try check(model.edits.marks.last?.ink.width == arrowMark.ink.width, "撤销未恢复选中标注线宽。")
        model.selection = 0
        canvas.keyDown(with: keyEvent(kVK_ANSI_I, "i"))
        try check(model.inspectorVisible, "按 I 未展开检查器。")
        canvas.keyDown(with: keyEvent(kVK_ANSI_I, "i"))
        try check(!model.inspectorVisible, "再次按 I 未收起检查器。")
        try check(win.performKeyEquivalent(with: keyEvent(kVK_ANSI_D, "d", flags: .command))
            && model.edits.marks.count == 2 && model.selection == 1
            && model.edits.marks[1].a.x > arrowMark.a.x && model.edits.marks[1].a.y > arrowMark.a.y,
            "⌘D 未复制选中标注、偏移或选中新副本。")
        model.undo()
        try check(model.edits.marks.count == 1, "⌘D 未接入撤销栈。")
        model.undo(true)
        try check(model.edits.marks.count == 2, "⌘D 重做失败。")

        // 2. 防误触铁律：inline text / NSTextView / NSTextField 绝不拦截或关闭窗口
        win.orderFront(nil)
        let guardedEvents = [
            keyEvent(kVK_ANSI_LeftBracket, "["), keyEvent(kVK_ANSI_RightBracket, "]"), keyEvent(kVK_ANSI_I, "i"),
            keyEvent(kVK_Return, "\r"), keyEvent(kVK_ANSI_KeypadEnter, "\r"),
            keyEvent(kVK_Return, "\r", flags: .command), keyEvent(kVK_ANSI_D, "d", flags: .command),
        ]
        func assertGuarded(_ label: String) async throws {
            let marksBefore = model.edits.marks.count, widthBefore = model.ink.width
            try check(canvas.isTextInputActive && win.isTextInputActive, label + " 守卫未生效。")
            for event in guardedEvents { canvas.keyDown(with: event); _ = win.performKeyEquivalent(with: event); win.keyDown(with: event) }
            try await Task.sleep(for: .milliseconds(50))
            try check(win.isVisible && model.edits.marks.count == marksBefore && !model.inspectorVisible
                && model.ink.width == widthBefore && board.data(forType: .png) == nil, label + " 误触发快捷键或关闭窗口。")
        }
        canvas.beginText(at: CGPoint(x: 200, y: 200), index: nil)
        try await assertGuarded("行内文字编辑")
        canvas.finishEditing(cancel: true)
        for responderView in [NSTextView(frame: CGRect(x: 0, y: 0, width: 100, height: 24)) as NSView,
                              NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 24))] {
            canvas.addSubview(responderView); win.makeFirstResponder(responderView)
            try await assertGuarded(String(describing: type(of: responderView)))
            responderView.removeFromSuperview()
        }
        win.makeFirstResponder(canvas)

        // 3. 决策点 4-A：裁剪态 Return 应用裁剪；非裁剪态 Return / KeypadEnter / ⌘↩ 复制并关闭
        model.choose(.crop)
        model.cropping = CGRect(x: 20, y: 30, width: 320, height: 220)
        canvas.keyDown(with: keyEvent(kVK_Return, "\r"))
        try await Task.sleep(for: .milliseconds(60))
        try check(win.isVisible && model.edits.crop == CGRect(x: 20, y: 30, width: 320, height: 220)
            && !model.isCropping && board.data(forType: .png) == nil, "裁剪态 Return 应仅应用裁剪。")
        for (label, fire) in [
            ("Return", { canvas.keyDown(with: keyEvent(kVK_Return, "\r")) }),
            ("KeypadEnter", { canvas.keyDown(with: keyEvent(kVK_ANSI_KeypadEnter, "\r")) }),
            ("⌘↩", { _ = win.performKeyEquivalent(with: keyEvent(kVK_Return, "\r", flags: .command)) }),
        ] {
            board.clearContents(); win.orderFront(nil); win.makeFirstResponder(canvas)
            fire()
            for _ in 0..<80 where model.busy || win.isVisible { try await Task.sleep(for: .milliseconds(25)) }
            try check(!win.isVisible && board.data(forType: .png) != nil, "非裁剪态 \(label) 未复制并关闭窗口。")
        }

        // 4. WindowToolbar 独立 OCR / 置顶按钮与无冲突验证
        guard let toolbar = win.toolbar else { throw ShotError("编辑器缺少顶部工具栏。") }
        let nonSpace = win.toolbarDefaultItemIdentifiers(toolbar).filter { $0 != .flexibleSpace && $0 != .space }
        try check(Set(nonSpace).count == nonSpace.count && nonSpace.contains(.scanText) && nonSpace.contains(.pinImage)
            && nonSpace.contains(.photoTools), "工具栏标识符冲突或缺少独立按钮。")
        guard let scanItem = toolbar.items.first(where: { $0.itemIdentifier == .scanText }),
            let pinItem = toolbar.items.first(where: { $0.itemIdentifier == .pinImage }),
            let moreItem = toolbar.items.first(where: { $0.itemIdentifier == .photoTools }) as? NSMenuToolbarItem
        else { throw ShotError("工具栏项类型错误。") }
        try check(!(scanItem is NSMenuToolbarItem) && scanItem.action != nil && scanItem.label == tr("识别文字")
            && !(pinItem is NSMenuToolbarItem) && pinItem.action != nil && pinItem.label == tr("置顶图片")
            && moreItem.action == nil && moreItem.label == tr("更多工具"), "工具栏独立按钮或更多菜单存在冲突。")
        let moreTitles = moreItem.menu.items.map(\.title)
        try check(!moreTitles.contains(tr("识别并复制文字")) && !moreTitles.contains(tr("置顶图片"))
            && moreTitles.contains(tr("遮挡手机号与邮箱")) && moreTitles.contains(tr("移除中间区域")),
            "更多工具下拉菜单未清理高频项或缺少低频编辑项。")
        model.busy = true; try check(!scanItem.isEnabled && !pinItem.isEnabled, "忙碌态未禁用 OCR/置顶按钮。")
        model.busy = false; try check(scanItem.isEnabled && pinItem.isEnabled, "空闲态未恢复 OCR/置顶按钮。")

        // 5. 贴图窗口键盘事件（Esc / ⌘W / ⌘C / ⌘S / + / - / 0）与缩放边界
        let pin = PinnedImage(image: image), savedPinURL = url("pinned-save.png")
        defer { pin.close(); try? FileManager.default.removeItem(at: savedPinURL) }
        pin.pasteboard = pinBoard
        pin.chooseDestination = { _, _ in ExportDestination(url: savedPinURL, byteLimit: nil) }
        if let screen = NSScreen.main {
            pin.show(screen)
            guard let panel = pin.panel else { throw ShotError("贴图面板未创建。") }
            try check(panel.canBecomeKey && panel.level == .floating && panel.isMovableByWindowBackground && !panel.hidesOnDeactivate,
                "贴图面板未支持 key window 或破坏悬浮拖拽属性。")
        }
        try check(pin.handleKeyEvent(keyEvent(kVK_ANSI_Equal, "=")) && pin.zoom > 1
            && pin.handleKeyEvent(keyEvent(kVK_ANSI_Equal, "+", flags: .shift)), "贴图 + / = 放大失败。")
        for _ in 0..<30 { _ = pin.handleKeyEvent(keyEvent(kVK_ANSI_Equal, "=")) }
        try check(pin.zoom == PinnedImage.maxZoom, "贴图放大未限幅。")
        for _ in 0..<40 { _ = pin.handleKeyEvent(keyEvent(kVK_ANSI_Minus, "-")) }
        try check(pin.zoom == PinnedImage.minZoom, "贴图缩小未限幅。")
        try check(pin.handleKeyEvent(keyEvent(kVK_ANSI_0, "0")) && pin.zoom == 1, "贴图按 0 未重置 100%。")
        try check(pin.handleKeyEvent(keyEvent(kVK_ANSI_C, "c", flags: .command)), "贴图 ⌘C 未响应。")
        for _ in 0..<80 where pin.working { try await Task.sleep(for: .milliseconds(25)) }
        try check(pinBoard.data(forType: .png) != nil && pin.notice == tr("已复制到剪贴板"), "贴图 ⌘C 复制或轻提示失败。")
        try check(pin.handleKeyEvent(keyEvent(kVK_ANSI_S, "s", flags: .command)), "贴图 ⌘S 未响应。")
        for _ in 0..<80 where pin.working { try await Task.sleep(for: .milliseconds(25)) }
        try check(FileManager.default.fileExists(atPath: savedPinURL.path)
            && pin.notice == tr("已保存 %@", savedPinURL.lastPathComponent), "贴图 ⌘S 保存或提示失败。")
        try check(pin.handleKeyEvent(keyEvent(kVK_Escape)) && pin.panel == nil, "贴图 Esc 未关闭。")
        if let screen = NSScreen.main {
            let pin2 = PinnedImage(image: image); pin2.show(screen)
            try check(pin2.panel?.performKeyEquivalent(with: keyEvent(kVK_ANSI_W, "w", flags: .command)) == true
                && pin2.panel == nil, "贴图 ⌘W 未关闭。")
        }

        // 6. 取色复制轻提示文案（中/英）与 showScanNotice 展示
        let prevLang = AppLocale.shared.preference
        defer { AppLocale.shared.preference = prevLang }
        AppLocale.shared.preference = .chinese
        try check(SelectionView.colorCopiedNotice("#1A75D2") == "已复制 #1A75D2"
            && SelectionView.colorCopiedNotice("rgb(26, 117, 210)") == "已复制 rgb(26, 117, 210)", "中文取色轻提示错误。")
        AppLocale.shared.preference = .english
        try check(SelectionView.colorCopiedNotice("#1A75D2") == "Copied #1A75D2"
            && SelectionView.colorCopiedNotice("rgb(26, 117, 210)") == "Copied rgb(26, 117, 210)", "英文取色轻提示错误。")
        AppLocale.shared.preference = prevLang
        if let screen = NSScreen.main {
            Studio.shared.showScanNotice(SelectionView.colorCopiedNotice("#1A75D2"), on: screen)
            try check(Studio.shared.scanNotice?.isVisible == true && Studio.shared.scanNoticeText == SelectionView.colorCopiedNotice("#1A75D2")
                && (Studio.shared.scanNotice?.level.rawValue ?? 0) > NSWindow.Level.popUpMenu.rawValue + 1, "取色轻提示未显示或层级过低。")
            Studio.shared.dismissScanNotice()
        }
        print("编辑器快捷键、文本防误触、工具栏分层、贴图键盘操作与取色轻提示通过")
    }

    @MainActor static func checkRecordingCancelSettingsAndGuide() async throws {
        // 1. 录屏取消 >5s 确认阈值与取消后彻底清理临时目录、无历史/无未导出状态
        try check(!Recorder.shouldConfirmCancel(elapsed: 0) && !Recorder.shouldConfirmCancel(elapsed: 5.0)
            && Recorder.shouldConfirmCancel(elapsed: 5.01) && Recorder.shouldConfirmCancel(elapsed: 12),
            "录屏取消 5 秒防误触阈值判断错误。")
        let suite = "modaShot.pr4." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("modaShot-pr4-" + UUID().uuidString, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }
        let store = RecordingStore(root: tempRoot)
        let studio = Studio(defaults: defaults, recordings: store)
        let folder = try store.create(name: "取消测试", mode: .video, fps: 30)
        let part = folder.appendingPathComponent("000000-temp.mp4")
        try Data("partial-recording".utf8).write(to: part)
        store.refreshSize()
        try check(FileManager.default.fileExists(atPath: folder.path) && store.bytes > 0, "录制临时片段未创建。")
        studio.completeRecording(folder: folder, clip: nil, error: nil, cancelled: true, screen: NSScreen.main)
        let recovered = await store.recover()
        try check(!FileManager.default.fileExists(atPath: folder.path) && store.bytes == 0
            && !studio.hasUnsavedRecordings && studio.history.isEmpty && studio.clipPreview == nil && recovered.isEmpty,
            "取消录制后残留临时目录、未导出录制状态、历史项或预览浮窗。")
        // 1b. requestCancel() 确认弹窗期间重入拦截，以及确认期间外部中断进入 .finishing 后 cancel() 仍正确走取消清理
        let opts = RecordingOptions(.video, defaults: defaults)
        var reentryCompletions = 0
        let reentryRec = Recorder(.video, source: nil, options: opts, screen: nil, directory: tempRoot, name: "reentry") { _, _ in
            reentryCompletions += 1
        }
        reentryRec.setStateForTest(.paused, seconds: 6.0)
        var confirmCalls = 0
        var shouldConfirm = false
        reentryRec.confirmCancel = { [weak reentryRec] _ in
            confirmCalls += 1
            reentryRec?.requestCancel()
            return shouldConfirm
        }
        reentryRec.requestCancel()
        try check(confirmCalls == 1 && !reentryRec.cancelled && reentryCompletions == 0,
            "requestCancel() 重入保护失效或取消确认被误提交。")
        shouldConfirm = true
        reentryRec.requestCancel()
        try check(confirmCalls == 2 && reentryRec.cancelled && reentryCompletions == 1,
            "requestCancel() 复位 confirmingCancel 后未能再次确认取消。")
        let raceFolder = try store.create(name: "竞态取消", mode: .video, fps: 30)
        let racePart = raceFolder.appendingPathComponent("000000-race.mp4")
        try Data("race-recording".utf8).write(to: racePart)
        var raceClip: Clip?
        var raceError: Error?
        var raceFinished = false
        var raceRecBox: Recorder?
        let raceRec = Recorder(.video, source: nil, options: opts, screen: nil, directory: raceFolder, name: "竞态取消") { clip, error in
            raceClip = clip
            raceError = error
            raceFinished = true
            let wasCancelled = raceRecBox?.cancelled ?? false
            studio.completeRecording(folder: raceFolder, clip: clip, error: error, cancelled: wasCancelled, screen: NSScreen.main)
        }
        raceRecBox = raceRec
        raceRec.setStateForTest(.paused, seconds: 6.5)
        raceRec.confirmCancel = { [weak raceRec] _ in
            // 模拟弹窗期间发生外部中断，Recorder 进入 .finishing 后用户再点击放弃录制。
            raceRec?.setStateForTest(.finishing, seconds: 6.5)
            return true
        }
        raceRec.requestCancel()
        try check(raceRec.cancelAfterTransition && !raceFinished, ".finishing 态调用 cancel() 未标记 cancelAfterTransition。")
        raceRec.completeSegment(file: racePart, pausing: false, external: nil)
        raceRecBox = nil
        try check(raceFinished && raceRec.cancelled && raceClip == nil && raceError == nil
            && !FileManager.default.fileExists(atPath: raceFolder.path)
            && !studio.hasUnsavedRecordings && studio.history.isEmpty && studio.clipPreview == nil,
            ".finishing 态取消后 endSegment 仍按正常完成写入未导出录制或历史。")

        // 2. 截图设置动态流程摘要 + CapturePlan 折叠摘要标签 + 窗口宽度范围
        let prevLang = AppLocale.shared.preference
        defer { AppLocale.shared.preference = prevLang }
        try check((680...860).contains(SettingsLayout.defaultSize.width)
            && (680...860).contains(ShortcutGuideWindow.defaultSize.width), "设置或速查窗口默认宽度超出 680–860pt 规范。")
        let prefs = studio.settings
        AppLocale.shared.preference = .chinese
        try check(prefs.flowSummary == "当前流程：框选松手 → 保留选区动作栏 → 复制并显示浮窗", "默认中文流程摘要错误。")
        prefs.instantShot = true
        prefs.action = .clipboard
        try check(prefs.flowSummary == "当前流程：框选松手 → 立即截图 → 仅复制到剪贴板", "切换即时截图后流程摘要未更新。")
        prefs.instantShot = false
        prefs.action = .annotate
        AppLocale.shared.preference = .english
        try check(prefs.flowSummary == "Flow: Drag & release → Selection Action Bar → Open in Editor", "英文流程摘要错误。")
        AppLocale.shared.preference = .chinese
        let defaultPlan = prefs.planSummary(.quickCopy)
        try check(defaultPlan?.scope == "区域" && defaultPlan?.workflow == "仅复制到剪贴板", "捕捉方案默认折叠摘要错误。")
        prefs.plans[Shortcut.quickCopy.rawValue] = CapturePlan(name: "长图存档", scope: .area, scroll: .down)
        prefs.workflows[Shortcut.quickCopy.rawValue] = .copyAndPreview
        let customPlan = prefs.planSummary(.quickCopy)
        try check(customPlan?.scope == "向下滚动" && customPlan?.workflow == "复制并显示浮窗", "捕捉方案修改后折叠摘要未同步。")
        prefs.plans[Shortcut.quickCopy.rawValue] = CapturePlan(scope: .window)
        try check(prefs.planSummary(.quickCopy)?.scope == "窗口", "窗口捕捉方案折叠摘要错误。")

        // 3. 快捷键速查分组数据、自定义热键同步、双语校验与单实例 Esc / ⌘W 关闭
        let customDefaults = UserDefaults(suiteName: suite + ".keys")!
        defer { customDefaults.removePersistentDomain(forName: suite + ".keys") }
        var editedBindings = GlobalKeys.standard
        editedBindings[.screenshot] = KeyCombo(code: UInt32(kVK_ANSI_K), modifiers: UInt32(optionKey | cmdKey), name: "K")
        editedBindings[.editLast] = KeyCombo(code: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | shiftKey), name: "E")
        editedBindings[.scroll] = nil
        customDefaults.set(ScreenshotSettings.currentDefaultsSchemaVersion, forKey: ScreenshotSettings.defaultsSchemaVersionKey)
        customDefaults.set(try JSONEncoder().encode(editedBindings), forKey: GlobalKeys.storageKey)
        let customKeys = GlobalKeys(defaults: customDefaults)
        let zhGroups = ShortcutGuide.groups(keys: customKeys, settings: prefs)
        try check(zhGroups.map(\.id) == ["global", "selection", "inlineAnnotate", "scroll", "editor", "pinned"],
            "快捷键速查分组不完整。")
        let globalMap = Dictionary(uniqueKeysWithValues: zhGroups[0].items.map { ($0.id, $0.keys) })
        try check(globalMap[Shortcut.screenshot.rawValue] == ["⌥⌘K"]
            && globalMap[Shortcut.editLast.rawValue] == ["⌃⇧E"]
            && globalMap[Shortcut.scroll.rawValue]?.isEmpty == true,
            "快捷键速查未动态反映用户自定义或清除的热键。")
        let allSelectionKeys = Set(zhGroups[1].items.flatMap(\.keys))
        for required in ["E", "L", "O", "P", "Q", "D", "B", "Z", "Tab", "↩", "⌘C", "⌘S", "Esc"] {
            try check(allSelectionKeys.contains(required), "选区与悬停分组缺少键位：" + required)
        }
        try check(zhGroups[3].items.flatMap(\.keys).contains("↩") && zhGroups[3].items.flatMap(\.keys).contains("⌘Z")
            && zhGroups[4].items.flatMap(\.keys).contains("[") && zhGroups[4].items.flatMap(\.keys).contains("I")
            && zhGroups[4].items.flatMap(\.keys).contains("⌘D") && zhGroups[4].items.flatMap(\.keys).contains("⌘↩")
            && zhGroups[5].items.flatMap(\.keys).contains("⌘W") && zhGroups[5].items.flatMap(\.keys).contains("0"),
            "滚动、编辑器或贴图分组键位不完整。")
        AppLocale.shared.preference = .english
        let enGroups = ShortcutGuide.groups(keys: customKeys, settings: prefs)
        for (zhGroup, enGroup) in zip(zhGroups, enGroups) {
            try check(zhGroup.title != enGroup.title, "速查分组缺少英文翻译：" + zhGroup.title)
            for (zhItem, enItem) in zip(zhGroup.items, enGroup.items) {
                try check(zhItem.title != enItem.title, "速查项缺少英文翻译：" + zhItem.title)
            }
        }
        AppLocale.shared.preference = prevLang
        studio.shortcuts()
        let firstGuide = studio.shortcutGuideWindow
        studio.shortcuts()
        try check(firstGuide != nil && studio.shortcutGuideWindow === firstGuide, "快捷键速查窗口未复用单实例。")
        let escEvent = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
            keyCode: UInt16(kVK_Escape))!
        let cmdWEvent = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false,
            keyCode: UInt16(kVK_ANSI_W))!
        try check(firstGuide?.performKeyEquivalent(with: escEvent) == true && studio.shortcutGuideWindow == nil,
            "快捷键速查窗口按 Esc 未关闭。")
        studio.shortcuts()
        try check(studio.shortcutGuideWindow?.performKeyEquivalent(with: cmdWEvent) == true && studio.shortcutGuideWindow == nil,
            "快捷键速查窗口按 ⌘W 未关闭。")
        print("录屏取消清理、设置页流程摘要与捕捉方案标签、快捷键速查窗口通过")
    }

    @MainActor static func checkModaKitIntegration() throws {
        // 1. 验证 ModaDesign 品牌字体包加载与侧边栏分组（.general 属于 .system，不再位于顶部）
        try check(ModaTheme.brandFontURL != nil && ModaTheme.registerBrandFont(),
            "ModaKit_ModaDesign.bundle 字体未就绪或注册失败。")
        let navItems = SettingsPage.navItems(updateAvailable: true)
        let primaryIDs = navItems.filter { $0.group == .primary }.map(\.id)
        let systemIDs = navItems.filter { $0.group == .system }.map(\.id)
        try check(primaryIDs == [.screenshot, .output, .recording, .shortcuts]
            && systemIDs == [.general, .updates]
            && navItems.first(where: { $0.id == .updates })?.hasBadge == true,
            "设置侧边栏分组或更新提示点不符合规范。")

        // 2. 验证 UpdateCenter.version 动态随语言刷新，以及 updateBlocker 在录制/未导出时拦截安装
        let prevLang = ModaLocale.shared.preference
        defer { ModaLocale.shared.preference = prevLang }
        let suite = "modaShot.modakit." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-modakit-" + UUID().uuidString, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let devBundleURL = tempRoot.appendingPathComponent("Dev.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: devBundleURL, withIntermediateDirectories: true)
        guard let devBundle = Bundle(url: devBundleURL) else {
            throw ShotError("无法创建开发版测试 Bundle。")
        }
        let center = UpdateCenter(bundle: devBundle)
        ModaLocale.shared.preference = .chinese
        let zhVersion = center.version
        let zhFormatted = modaShot.tr("更新至 %@…", "1.0.0")
        ModaLocale.shared.preference = .english
        let enVersion = center.version
        let enFormatted = modaShot.tr("更新至 %@…", "1.0.0")
        try check(zhVersion == "开发版" && enVersion == "Development",
            "UpdateCenter.version 未随语言切换刷新：\(zhVersion) / \(enVersion)")
        try check(zhFormatted == "更新至 1.0.0…" && enFormatted == "Update to 1.0.0…",
            "带单字符串参数的 tr(_:_:) 被 ModaAppCore 重载劫持：\(zhFormatted) / \(enFormatted)")
        ModaLocale.shared.preference = .chinese

        let studio = Studio(defaults: defaults, recordings: RecordingStore(root: tempRoot))
        studio.configureUpdateCenter(center)
        try check(center.updateBlocker?() == nil, "空闲状态不应拦截更新。")
        let reviewBoard = NSPasteboard.withUniqueName()
        defer { reviewBoard.releaseGlobally() }
        let privacyReview = PrivacyReview(image: Artwork.bitmap(16, 16)!.makeImage()!, scale: 1, settings: studio.settings, pasteboard: reviewBoard)
        studio.privacy = privacyReview
        var installChoiceInvoked = false
        center.showReady { _ in installChoiceInvoked = true }
        try check(!installChoiceInvoked && center.phase == .ready,
            "后台就绪态不应静默触发安装。")
        center.install()
        try check(!installChoiceInvoked && center.blocker != nil && center.phase == .ready,
            "存在进行中操作时 updateBlocker 未拦截更新安装。")
        center.cancel()
        studio.privacy = nil
        try check(center.updateBlocker?() == nil, "操作结束后 updateBlocker 未解除拦截。")

        // 3. 验证 AppLaunch 单实例锁与交互/后台重开唤醒语义
        let lockURL = tempRoot.appendingPathComponent("instance.lock")
        guard let firstFD = AppLaunch.interactive.acquireLock(at: lockURL, reopen: {}) else {
            throw ShotError("首次获取单实例锁失败。")
        }
        defer { AppLaunch.releaseLock(firstFD) }
        var interactiveReopened = false
        try check(AppLaunch.interactive.acquireLock(at: lockURL, reopen: { interactiveReopened = true }) == nil
            && interactiveReopened, "交互式二次启动未触发单实例重开唤醒。")
        var backgroundReopened = false
        try check(AppLaunch.background.acquireLock(at: lockURL, reopen: { backgroundReopened = true }) == nil
            && !backgroundReopened, "后台二次启动不应触发交互重开唤醒。")

        // 4. 验证 ScreenCaptureAccess 系统设置深链与 GlobalKeys 保留 ⇧⌘C 拦截
        try check(ScreenCaptureAccess.settingsURL.absoluteString.contains("Privacy_ScreenCapture"),
            "ScreenCaptureAccess 系统设置深链异常。")
        let cmdShiftC = KeyCombo(code: UInt32(kVK_ANSI_C), modifiers: UInt32(cmdKey | shiftKey), name: "C")
        try check(GlobalKeys.validationPolicy.isBlockedForEditing(cmdShiftC),
            "GlobalKeys 未保留 ⇧⌘C 编辑快捷键拦截策略。")
        print("ModaKit 0.3.0 字体/侧边栏/updateBlocker/单实例锁/权限与快捷键策略通过")
    }

    @MainActor static func checkModaDiagnosticsIntegration() throws {
        // 1. 验证 FeedbackConfig 指向 ModaInnovation/modashot 与 support@modainnovation.com
        let config = ModaShotDiagnostics.feedbackConfig
        try check(
            config.appName == "modaShot"
                && config.issueURL.absoluteString == "https://github.com/ModaInnovation/modashot/issues/new"
                && config.supportEmail == "support@modainnovation.com",
            "FeedbackConfig 配置不正确：\(config.issueURL.absoluteString) / \(config.supportEmail ?? "nil")")

        // 2. 验证 DiagnosticCenter 挂接 UpdateCenter.onEvent、HotKeyCenter.onFailure 与关键错误记录
        let suite = "modaShot.diagnostics." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("modaShot-diag-" + UUID().uuidString, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let diagCenter = DiagnosticCenter(directoryURL: tempRoot, appName: "modaShot", homeDirectory: "/Users/alice")
        let studio = Studio(defaults: defaults, recordings: RecordingStore(root: tempRoot), diagnostics: diagCenter)

        let updateCenter = UpdateCenter()
        studio.configureUpdateCenter(updateCenter)
        let reviewBoard = NSPasteboard.withUniqueName()
        defer { reviewBoard.releaseGlobally() }
        let privacyReview = PrivacyReview(image: Artwork.bitmap(16, 16)!.makeImage()!, scale: 1, settings: studio.settings, pasteboard: reviewBoard)
        studio.privacy = privacyReview
        updateCenter.showReady { _ in }
        updateCenter.install()
        updateCenter.cancel()
        studio.privacy = nil
        let updaterEvents = diagCenter.recentEntries(category: "updater")
        try check(updaterEvents.contains(where: { $0.event == "blocked" }),
            "UpdateCenter.onEvent 未转发到 DiagnosticCenter。")

        final class FailingHotKeyBackend: HotKeyRegistrationBackend {
            func installHandler(onHotKey: @escaping @MainActor (UInt32) -> Void) -> OSStatus { noErr }
            func removeHandler() {}
            func isReservedBySystem(_ combo: KeyCombo) -> Bool { false }
            func register(_ combo: KeyCombo) -> Result<HotKeyRegistrationToken, HotKeyFailureReason> {
                .failure(.registrationFailed(-9876))
            }
            func unregister(_ token: HotKeyRegistrationToken) {}
        }
        let failingKeys = GlobalKeys(defaults: defaults, backend: FailingHotKeyBackend(), diagnostics: diagCenter)
        failingKeys.start()
        let unavailable = NSMenuItem()
        failingKeys.applyMenuShortcut(.screenshot, to: unavailable)
        try check(unavailable.keyEquivalent.isEmpty && unavailable.subtitle == failingKeys.hint(.screenshot),
            "已占用的快捷键应保留提示，不能启用菜单快捷键。")
        failingKeys.stop()
        let hotKeyEvents = diagCenter.recentEntries(category: "hotkey")
        try check(
            hotKeyEvents.contains(where: {
                $0.event == "registration_failed" && $0.fields["reason"] == "registration_failed"
                    && $0.fields["osStatus"] == "-9876"
            }),
            "HotKeyCenter.onFailure 未记录到 DiagnosticCenter。")

        // 3. 验证 ModaShotDiagnosticContributor 脱敏上下文与隐私红线（严禁泄漏私有关键词、路径、文件名、OCR 原文或默认附带截图）
        studio.settings.privateKeywords = "secret-corp.internal\nProject-TopSecret"
        studio.settings.folder = URL(fileURLWithPath: "/Users/alice/SecretFolder")
        studio.settings.nameTemplate = "SecretClient-{日期}"

        let bitmap = Artwork.bitmap(120, 80)!
        bitmap.setFillColor(NSColor.systemBlue.cgColor)
        bitmap.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        var artwork = Artwork(bitmap.makeImage()!)
        var textMark = Mark(tool: .text, a: CGPoint(x: 10, y: 10), b: CGPoint(x: 100, y: 30), ink: Ink(.text))
        textMark.text = "OCR_SECRET_TEXT_12345"
        artwork.edits.marks = [textMark]
        let editor = EditorModel(artwork, name: "Confidential-Salary-alice@corp.com", settings: studio.settings) { _ in }
        editor.sourceScale = 2

        let defaultContributor = ModaShotDiagnosticContributor(
            settings: studio.settings,
            keys: failingKeys,
            loginItem: studio.loginItem,
            editor: editor,
            attachScreenshot: false,
            screenCaptureGranted: true,
            microphoneStatus: .denied
        )
        let sections = defaultContributor.diagnosticSections()
        try check(sections.map(\.id) == ["permissions", "preferences", "editor"],
            "DiagnosticContributor 区块缺失：\(sections.map(\.id))")
        for section in sections {
            try check(section.sanitized(home: "/Users/alice").items.count == section.items.count,
                "DiagnosticSection \(section.id) 包含被 Redactor 过滤的敏感键名。")
        }
        try check(defaultContributor.diagnosticAttachments().isEmpty,
            "未经用户显式附加时不应自动附带截图附件。")

        let defaultMarkdown = sections.map { $0.markdown(home: "/Users/alice") }.joined(separator: "\n\n")
        for forbidden in ["secret-corp.internal", "Project-TopSecret", "SecretFolder", "/Users/alice",
                          "SecretClient", "Confidential-Salary", "alice@corp.com", "OCR_SECRET_TEXT_12345"] {
            try check(!defaultMarkdown.contains(forbidden),
                "诊断上下文泄漏敏感内容：\(forbidden)")
        }
        try check(
            defaultMarkdown.contains("screenCapture: granted")
                && defaultMarkdown.contains("micAccess: denied")
                && defaultMarkdown.contains("privateKeywordsConfigured: true")
                && defaultMarkdown.contains("pixelSize: 120x80")
                && defaultMarkdown.contains("annotationCount: 1"),
            "诊断上下文缺少必要脱敏字段。")

        // 验证默认 ZIP 诊断包不含 screenshot.png 且通过敏感信息防泄漏校验
        let defaultZip = tempRoot.appendingPathComponent("default-diag.zip")
        try DiagnosticBundleExporter.exportArchive(
            center: diagCenter,
            extraSectionsProvider: { defaultContributor.diagnosticSections() },
            extraAttachmentsProvider: { defaultContributor.diagnosticAttachments() },
            to: defaultZip,
            homeDirectory: "/Users/alice"
        )
        let listProcess = Process()
        let listPipe = Pipe()
        listProcess.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        listProcess.arguments = ["-Z1", defaultZip.path]
        listProcess.standardOutput = listPipe
        try listProcess.run()
        listProcess.waitUntilExit()
        let defaultEntries = String(decoding: listPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try check(
            listProcess.terminationStatus == 0
                && defaultEntries.contains("environment.json")
                && defaultEntries.contains("sections.json")
                && defaultEntries.contains("runtime.log")
                && defaultEntries.contains("report.md")
                && !defaultEntries.contains("screenshot.png"),
            "默认诊断包结构异常或意外附带了截图：\(defaultEntries)")

        // 验证用户显式开启 attachScreenshot 后，诊断包附带有效 PNG
        let optedInContributor = ModaShotDiagnosticContributor(
            settings: studio.settings,
            keys: failingKeys,
            loginItem: studio.loginItem,
            editor: editor,
            attachScreenshot: true,
            screenCaptureGranted: true,
            microphoneStatus: .denied
        )
        let attachments = optedInContributor.diagnosticAttachments()
        try check(
            attachments.count == 1
                && attachments[0].fileName == "screenshot.png"
                && attachments[0].data.starts(with: [0x89, 0x50, 0x4E, 0x47]),
            "显式附加截图时未生成有效 PNG 附件。")

        // 4. 验证 IssueReport 脱敏 Markdown 与 GitHub Issue URL 长度保护
        let leakyReport = IssueReport(
            title: "Crash for alice@corp.com",
            steps: "Open /Users/alice/Desktop/shot.png",
            expected: "Works",
            actual: String(repeating: "details ", count: 1200)
        )
        let rendered = leakyReport.markdown(attachment: false, homeDirectory: "/Users/alice")
        try check(!rendered.contains("/Users/alice") && !rendered.contains("alice@corp.com")
            && !rendered.contains("screenshot.png"),
            "IssueReport.markdown 未正确脱敏或意外包含附件链接。")
        let launchPlan = IssueReportBuilder.buildGitHubIssuePlan(
            config: config,
            draft: leakyReport.draft,
            fullMarkdown: rendered,
            homeDirectory: "/Users/alice"
        )
        try check(
            launchPlan.wasTruncated
                && launchPlan.url.absoluteString.utf8.count <= config.maxGitHubURLLength
                && launchPlan.url.absoluteString.hasPrefix("https://github.com/ModaInnovation/modashot/issues/new"),
            "GitHub Issue URL 长度保护未生效。")

        // 5. 验证菜单栏反馈/诊断入口与独立反馈窗口关闭行为
        let menu = NSMenu()
        studio.menuNeedsUpdate(menu)
        guard let helpMenu = menu.item(withTitle: modaShot.tr("帮助"))?.submenu else {
            throw ShotError("菜单栏缺少帮助子菜单。")
        }
        try check(
            helpMenu.item(withTitle: modaShot.tr("反馈问题…")) != nil
                && helpMenu.item(withTitle: modaShot.tr("导出诊断包…")) != nil,
            "菜单栏帮助子菜单缺少反馈问题或导出诊断包入口。")
        studio.showFeedback()
        try check(studio.feedbackWindow != nil && studio.feedbackWindow?.isVisible == true,
            "反馈窗口未正常打开。")
        let cmdWEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: studio.feedbackWindow?.windowNumber ?? 0,
            context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false,
            keyCode: UInt16(kVK_ANSI_W))!
        try check(studio.feedbackWindow?.performKeyEquivalent(with: cmdWEvent) == true && studio.feedbackWindow == nil,
            "反馈窗口按 ⌘W 未关闭。")
        print("ModaDiagnostics 0.3.0 诊断日志/脱敏上下文/隐私红线/URL保护与反馈入口通过")
    }
}
