import AppKit
import Combine
import ModaDesign
import SwiftUI
import UniformTypeIdentifiers

extension NSToolbarItem.Identifier {
    static let newCapture = Self("newCapture")
    static let annotationTools = Self("annotationTools")
    static let shot = Self("capture")
    static let gif = Self("gif")
    static let movie = Self("movie")
    static let scanText = Self("scanText")
    static let liveText = Self("liveText")
    static let pinImage = Self("pinImage")
    static let photoTools = Self("photoTools")
    static let recent = Self("recent")
    static let dragImage = Self("dragImage")
    static let copyImage = Self("copyImage")
    static let saveImage = Self("saveImage")
    static let recordAgain = Self("recordAgain")
    static let exportClip = Self("exportClip")
}

extension MainWindow: NSToolbarDelegate, NSMenuDelegate {
    func configureToolbar() {
        toolbarUpdates.removeAll()
        toolbar = nil
        toolbarStyle = .unified
        titlebarSeparatorStyle = .none
        titlebarAppearsTransparent = true
        titleVisibility = .visible
        let bar = NSToolbar(identifier: editor != nil ? "Photo" : "Clip")
        bar.delegate = self
        bar.displayMode = .iconOnly
        if let editor {
            title = editor.name
            bar.centeredItemIdentifiers = [.annotationTools]
            // 窄窗口使用系统紧凑工具栏，给拖出手柄和保存按钮同时留出位置。
            NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: self)
                .compactMap { ($0.object as? NSWindow)?.frame.width }
                .prepend(frame.width)
                .map { $0 < 960 }
                .removeDuplicates()
                .sink { [weak self] compact in
                    self?.toolbarStyle = compact ? .unifiedCompact : .unified
                }.store(in: &toolbarUpdates)
            editor.$edits.map { $0.output.size }.removeDuplicates().combineLatest(editor.$format)
                .sink { [weak self] size, format in
                    let name = (format.preferredFilenameExtension ?? "png").uppercased()
                    self?.subtitle = "\(Int(size.width)) × \(Int(size.height)) px  ·  \(name)"
                }.store(in: &toolbarUpdates)
        } else if let clip {
            title = clip.clip.name
            let info = "\(clip.clip.fps) fps"
            clip.$resolution.sink { [weak self] pixels in
                self?.subtitle = pixels.isEmpty ? info : pixels + " px  ·  " + info
            }.store(in: &toolbarUpdates)
        }
        toolbar = bar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if editor != nil {
            return [
                .newCapture, .flexibleSpace, .annotationTools, .flexibleSpace,
                .scanText, .liveText, .pinImage, .photoTools, .recent, .space,
                .dragImage, .saveImage, .copyImage,
            ]
        }
        return [.flexibleSpace, .recent, .space, .recordAgain, .exportClip]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        func hostedItem<Content: View>(_ label: String, _ content: Content) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = label
            let host = NSHostingView(rootView: content.appLocale())
            host.setFrameSize(host.fittingSize)
            item.view = host
            item.visibilityPriority = .high
            return item
        }
        if id == .annotationTools, let editor {
            let settings = editor.settings ?? Studio.shared.settings
            let item = hostedItem(tr("标注工具"), EditorToolbarTools(model: editor, settings: settings))
            if let host = item.view {
                settings.$editorHiddenTools
                    .receive(on: RunLoop.main)
                    .sink { [weak host] _ in
                        guard let host else { return }
                        host.layoutSubtreeIfNeeded()
                        host.setFrameSize(host.fittingSize)
                    }.store(in: &toolbarUpdates)
            }
            return item
        }
        if id == .dragImage, let editor {
            return hostedItem(tr("拖出图片"), EditorDragHandle(model: editor))
        }
        let item: NSToolbarItem
        if [.newCapture, .shot, .recent, .copyImage, .saveImage, .photoTools].contains(id) {
            let button = NSMenuToolbarItem(itemIdentifier: id)
            button.menu = NSMenu()
            button.menu.identifier = NSUserInterfaceItemIdentifier(id.rawValue)
            button.menu.delegate = self
            menuNeedsUpdate(button.menu)
            button.showsIndicator = id == .newCapture || id == .shot || id == .saveImage || id == .copyImage
            item = button
        } else {
            item = NSToolbarItem(itemIdentifier: id)
        }
        item.isBordered = true
        item.autovalidates = false
        item.target = self
        if id != .newCapture && id != .recent && id != .photoTools {
            item.action = #selector(performToolbarAction(_:))
        }
        func set(_ name: String, _ symbol: String? = nil, glyph: ActionGlyph? = nil, help: String? = nil) {
            item.label = name
            item.toolTip = help ?? name
            if let glyph {
                item.image = glyph.editorToolbarImage
                item.image?.accessibilityDescription = name
            } else if let symbol {
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
            } else {
                item.title = name
            }
        }
        switch id {
        case .newCapture: set(tr("新建"), "plus.viewfinder", help: tr("新建截图 / GIF / 录视频"))
        case .shot: set(tr("截图"), Mode.shot.symbol)
        case .gif: set("GIF")
        case .movie: set(tr("录视频"), Mode.video.symbol)
        case .scanText: set(tr("识别文字"), glyph: .ocr, help: tr("识别并复制文字"))
        case .liveText: set(tr("划词取字"), glyph: .liveText, help: tr("划词取字　Esc 退出"))
        case .pinImage: set(tr("置顶图片"), glyph: .pin)
        case .photoTools: set(tr("更多工具"), glyph: .moreCircle)
        case .recent: set(tr("最近捕捉与打开图片"), glyph: .recent)
        case .copyImage: set(tr("复制"), help: tr("复制图片　⌘C，点按箭头选择方式"))
        case .saveImage: set(tr("保存"), glyph: .save, help: tr("保存图片　⌘S，点按箭头选择格式"))
        case .recordAgain: set(tr("重录"), "arrow.counterclockwise", help: tr("重新录制"))
        case .exportClip:
            set(tr("导出 MP4"), help: tr("导出选定片段　⌘S"))
            clip?.$format.sink { [weak item] mode in
                let title = mode == .gif ? tr("导出 GIF") : tr("导出 MP4")
                item?.title = title
                item?.label = title
            }.store(in: &toolbarUpdates)
        default: return nil
        }
        if id == .scanText {
            Studio.shared.settings.$ocrCodeMode
                .sink { [weak item] codeMode in
                    item?.toolTip = codeMode ? tr("识别并复制文字（代码模式）") : tr("识别并复制文字")
                }.store(in: &toolbarUpdates)
        }
        let captureKeys: [NSToolbarItem.Identifier: Shortcut] = [.shot: .screenshot, .gif: .gif, .movie: .movie]
        if let key = captureKeys[id] {
            Studio.shared.keys.center.$bindings.combineLatest(Studio.shared.keys.center.$failed)
                .sink { [weak item] bindings, failed in
                    let name = failed.contains(key) ? nil : bindings[key]?.display
                    item?.toolTip = key.title + (name.map { "　" + $0 } ?? "")
                }.store(in: &toolbarUpdates)
        }
        if id == .saveImage {
            item.visibilityPriority = .high
        }
        if id == .copyImage || id == .exportClip {
            item.visibilityPriority = .high
            if #available(macOS 26.0, *) {
                item.style = .prominent
                item.backgroundTintColor = ModaTheme.nsAccentFill
            }
        }
        if let editor, [.copyImage, .saveImage, .scanText, .pinImage].contains(id) {
            editor.$busy.sink { [weak item] busy in item?.isEnabled = !busy }.store(in: &toolbarUpdates)
        }
        if let editor, id == .liveText {
            editor.$liveTextActive.sink { [weak item] active in
                item?.toolTip = active ? tr("退出划词取字　Esc") : tr("划词取字　Esc 退出")
            }.store(in: &toolbarUpdates)
        }
        if let clip, id == .exportClip {
            clip.$duration.combineLatest(clip.$progress).map { $0 > 0 && $1 == nil }.removeDuplicates()
                .sink { [weak item] ready in item?.isEnabled = ready }.store(in: &toolbarUpdates)
        }
        return item
    }

    @objc private func performToolbarAction(_ item: NSToolbarItem) {
        switch item.itemIdentifier {
        case .shot: Studio.shared.begin(.shot)
        case .gif: Studio.shared.begin(.gif)
        case .movie: Studio.shared.begin(.video)
        case .scanText: editor?.scan(redact: false)
        case .liveText: editor?.toggleLiveText()
        case .pinImage: editor?.pin()
        case .copyImage: editor?.copyImage()
        case .saveImage: editor?.save()
        case .recordAgain: if let clip { Studio.shared.begin(clip.clip.mode) }
        case .exportClip: clip?.export()
        default: break
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let key = menu.identifier?.rawValue else { return }
        menu.removeAllItems()
        let studio = Studio.shared
        switch NSToolbarItem.Identifier(key) {
        case .newCapture:
            menu.addItem(.sectionHeader(title: tr("新建捕捉")))
            for scope in Scope.allCases {
                menu.addItem(MenuAction(tr(scope.rawValue + "截图"), scope.symbol) { studio.begin(.shot, scope: scope) })
            }
            menu.addItem(MenuAction(Shortcut.multiArea.title, "rectangle.stack.badge.plus") { studio.handle(.multiArea) })
            for axis in ScrollAxis.allCases {
                menu.addItem(MenuAction(tr(axis.rawValue + "截图"), axis.symbol) { studio.begin(.shot, scroll: axis) })
            }
            menu.addItem(.separator())
            menu.addItem(MenuAction(tr("录制 GIF"), Mode.gif.symbol) { studio.begin(.gif) })
            menu.addItem(MenuAction(tr("录视频"), Mode.video.symbol) { studio.begin(.video) })
        case .shot:
            for scope in Scope.allCases {
                menu.addItem(MenuAction(tr(scope.rawValue + "截图"), scope.symbol) { studio.begin(.shot, scope: scope) })
            }
            menu.addItem(MenuAction(Shortcut.multiArea.title, "rectangle.stack.badge.plus") { studio.handle(.multiArea) })
            for axis in ScrollAxis.allCases {
                menu.addItem(MenuAction(tr(axis.rawValue + "截图"), axis.symbol) { studio.begin(.shot, scroll: axis) })
            }
        case .copyImage:
            guard let editor else { return }
            menu.addItem(MenuAction(tr("复制并关闭　⇧⌘C"), "checkmark.circle") { editor.copyImage(close: true) })
            menu.addItem(MenuAction(tr("复制为文件"), "doc") { editor.copyImage(as: .file) })
            menu.addItem(MenuAction(tr("复制文件路径　⌥⌘C"), "link") { editor.copyFilePath() })
        case .saveImage:
            menu.addItem(.sectionHeader(title: tr("保存格式")))
            for format in [UTType.png, .jpeg, .heic] {
                let name = (format.preferredFilenameExtension ?? "").uppercased()
                let action = MenuAction(name) { [weak self] in self?.editor?.format = format }
                action.state = editor?.format == format ? .on : .off
                menu.addItem(action)
            }
        case .photoTools:
            guard let editor else { return }
            let codeItem = MenuAction(tr("OCR 代码模式"), "chevron.left.forwardslash.chevron.right") {
                studio.settings.ocrCodeMode.toggle()
            }
            codeItem.state = studio.settings.ocrCodeMode ? .on : .off
            menu.addItem(codeItem)
            let liveItem = MenuAction(tr("划词取字"), "character.cursor.ibeam") { editor.toggleLiveText() }
            liveItem.state = editor.liveTextActive ? .on : .off
            menu.addItem(liveItem)
            let secretItem = MenuAction(tr("自动遮挡密钥"), "lock.shield") { editor.scanSecrets() }
            secretItem.isEnabled = !editor.busy
            menu.addItem(secretItem)
            let contactItem = MenuAction(tr("遮挡手机号与邮箱"), "eye.slash") { editor.scan(redact: true) }
            contactItem.isEnabled = !editor.busy
            menu.addItem(contactItem)
            menu.addItem(.separator())
            if let recentID, studio.recall.id == recentID {
                menu.addItem(MenuAction(tr("调整截图范围"), "crop") {
                    editor.canvas?.finishEditing()
                    editor.rangeAction = .reframe
                })
            }
            menu.addItem(MenuAction(tr("移除中间区域"), "rectangle.split.3x1") {
                editor.canvas?.finishEditing()
                editor.rangeAction = .omit
            })
        case .recent:
            menu.addItem(MenuAction(tr("打开图片…"), "folder", action: studio.openFile))
            menu.addItem(MenuAction(tr("从剪贴板打开"), "clipboard", action: studio.paste))
            if studio.history.contains(where: { $0.historyPhoto != nil }) {
                menu.addItem(MenuAction(tr("搜索截图…"), "magnifyingglass", action: studio.showLibrary))
            }
            studio.addDrafts(to: menu)
            if !studio.history.isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: tr("最近捕捉")))
                for entry in studio.history {
                    menu.addItem(MenuAction(entry.name, entry.symbol) { studio.reopen(entry) })
                }
            }
            menu.addItem(.separator())
            menu.addItem(MenuAction(tr("打开示例"), "photo", action: studio.example))
            menu.addItem(MenuAction(tr("设置…"), "gearshape", action: studio.showSettings))
            menu.addItem(MenuAction(tr("快捷键…"), "keyboard", action: studio.showShortcuts))
            menu.addItem(MenuAction(tr("使用帮助"), "questionmark.circle", action: studio.shortcuts))
        default: break
        }
    }
}
