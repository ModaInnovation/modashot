import AVFoundation
import AppKit
import Carbon.HIToolbox
import ImageIO
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaHotKey
import ModaPermissions
import SwiftUI
import UniformTypeIdentifiers

enum ModaShotDiagnostics {
    static let center = DiagnosticCenter(appName: "modaShot", subsystem: "com.modashot.capture")

    static let feedbackConfig = FeedbackConfig(
        appName: "modaShot",
        issueURL: ProductLinks.issues,
        supportEmail: FeedbackConfig.defaultSupportEmail
    )

    static func recordHotKeyFailure(
        center: DiagnosticCenter,
        action: Shortcut?,
        combo: KeyCombo?,
        reason: HotKeyFailureReason
    ) {
        var fields: [String: String] = ["action": action?.rawValue ?? "handler"]
        if let combo { fields["combo"] = combo.display }
        let level: DiagnosticLevel
        switch reason {
        case .handlerInstallFailed(let status):
            level = .error
            fields["reason"] = "handler_install_failed"
            fields["osStatus"] = String(status)
        case .reservedBySystem:
            level = .warning
            fields["reason"] = "reserved_by_system"
        case .registrationFailed(let status):
            level = .error
            fields["reason"] = "registration_failed"
            fields["osStatus"] = String(status)
        }
        center.record(level: level, category: "hotkey", event: "registration_failed", fields: fields)
    }

    static func microphoneStatusLabel(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not_determined"
        @unknown default: "unknown"
        }
    }

    @MainActor
    static func loginItemLabel(_ loginItem: LoginItemController) -> String {
        if loginItem.isEnabled { return "enabled" }
        if loginItem.requiresApproval { return "requires_approval" }
        return loginItem.isAvailable ? "disabled" : "unavailable"
    }

    static func pngData(for artwork: Artwork) -> Data? {
        guard let image = try? artwork.render() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

struct ModaShotDiagnosticContributor: DiagnosticContributor {
    let permissionsPairs: [(String, String)]
    let preferencesPairs: [(String, String)]
    let editorPairs: [(String, String)]?
    private let attachedArtwork: Artwork?

    @MainActor
    init(
        settings: ScreenshotSettings,
        keys: GlobalKeys,
        loginItem: LoginItemController,
        editor: EditorModel? = nil,
        attachScreenshot: Bool = false,
        screenCaptureGranted: Bool = ScreenCaptureAccess.preflight(),
        microphoneStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .audio),
        recordings: RecordingStore? = nil
    ) {
        permissionsPairs = [
            ("screenCapture", screenCaptureGranted ? "granted" : "not_granted"),
            ("micAccess", ModaShotDiagnostics.microphoneStatusLabel(microphoneStatus)),
            ("loginItem", ModaShotDiagnostics.loginItemLabel(loginItem)),
        ]

        let video = RecordingOptions(.video, defaults: settings.defaults)
        let gif = RecordingOptions(.gif, defaults: settings.defaults)
        let recordingPreview = settings.recordingPreview
        let failedHotKeys = keys.failed.map(\.rawValue).sorted().joined(separator: ",")
        let hasPrivateKeywords = !settings.privateKeywords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let cacheBytes = recordings?.bytes ?? 0
        let unexportedCount = recordings?.unexportedCount ?? 0
        let unexportedBytes = recordings?.unexportedBytes ?? 0
        let cleanableCount = recordings?.cleanableCount ?? 0
        let cleanableBytes = recordings?.cleanableBytes ?? 0
        let damagedCount = recordings?.damaged ?? 0

        preferencesPairs = [
            ("instantShot", String(settings.instantShot)),
            ("afterCapture", "\(settings.action.destination.rawValue) (copy=\(settings.action.copies), save=\(settings.action.saves))"),
            ("freezeScreen", String(settings.freezeScreen)),
            ("allowReframe", String(settings.allowReframe)),
            ("includeCursor", String(settings.includeCursor)),
            ("windowShadow", String(settings.windowShadow)),
            ("windowTransparent", String(settings.windowClear)),
            ("hideDesktopIcons", String(settings.hideDesktopIcons)),
            ("format", settings.format.rawValue),
            ("copyAt1x", String(settings.output.copyAtOne)),
            ("saveAt1x", String(settings.output.saveAtOne)),
            ("historyRetention", "\(settings.output.days)d / max \(settings.output.count) / \(settings.output.megabytes)MB"),
            ("draftRetention", "\(settings.drafts.days)d / \(settings.drafts.megabytes)MB"),
            ("privateKeywordsConfigured", String(hasPrivateKeywords)),
            ("recordingPreview", String(recordingPreview)),
            ("videoConfig", "\(video.fps)fps / \(video.maxEdge)px / mic=\(video.mic) / sysAudio=\(video.systemAudio)"),
            ("gifConfig", "\(gif.fps)fps / \(gif.maxEdge)px"),
            ("recordingCursor", "visible=\(video.cursor), clicks=\(video.clicks)"),
            ("failedHotKeys", failedHotKeys.isEmpty ? "none" : failedHotKeys),
            ("recordingCache", "\(cacheBytes)B (unexported=\(unexportedCount) / \(unexportedBytes)B, cleanable=\(cleanableCount) / \(cleanableBytes)B, damaged=\(damagedCount))"),
        ]

        if let editor {
            let fullRect = CGRect(x: 0, y: 0, width: editor.source.width, height: editor.source.height)
            let scaleText = editor.sourceScale.truncatingRemainder(dividingBy: 1) == 0
                ? "\(Int(editor.sourceScale))x"
                : String(format: "%.2gx", editor.sourceScale)
            editorPairs = [
                ("pixelSize", "\(editor.source.width)x\(editor.source.height)"),
                ("sourceScale", scaleText),
                ("outputFormat", (editor.format.preferredFilenameExtension ?? "png").uppercased()),
                ("cropped", String(editor.edits.crop != fullRect)),
                ("annotationCount", String(editor.edits.marks.count)),
                ("hasBorder", String(editor.edits.border.index != 0)),
                ("hasPendingEdits", String(editor.hasPendingEdits)),
            ]
            attachedArtwork = attachScreenshot ? editor.artwork : nil
        } else {
            editorPairs = nil
            attachedArtwork = nil
        }
    }

    func diagnosticSections() -> [DiagnosticSection] {
        var sections: [DiagnosticSection] = [
            DiagnosticSection(id: "permissions", title: "Permissions", pairs: permissionsPairs),
            DiagnosticSection(id: "preferences", title: "Capture & Recording Preferences", pairs: preferencesPairs),
        ]
        if let editorPairs {
            sections.append(DiagnosticSection(id: "editor", title: "Editor Snapshot", pairs: editorPairs))
        }
        return sections
    }

    func diagnosticAttachments() -> [DiagnosticAttachment] {
        guard let attachedArtwork, let data = ModaShotDiagnostics.pngData(for: attachedArtwork) else { return [] }
        return [.binary(fileName: "screenshot.png", data: data)]
    }
}

struct IssueReport {
    var draft: IssueReportDraft

    init(
        title: String = "",
        steps: String = "",
        expected: String = "",
        actual: String = "",
        category: IssueCategory = .bug,
        includeEnvironment: Bool = true,
        includeRecentErrors: Bool = false,
        includeExtraSections: Bool = true
    ) {
        draft = IssueReportDraft(
            title: title,
            category: category,
            steps: steps,
            expected: expected,
            actual: actual,
            includeEnvironment: includeEnvironment,
            includeRecentErrors: includeRecentErrors,
            includeExtraSections: includeExtraSections
        )
    }

    func markdown(
        attachment: Bool,
        environment: DiagnosticEnvironment = .current(appName: "modaShot"),
        recentErrors: [DiagnosticLogEntry] = [],
        extraSections: [DiagnosticSection] = [],
        locale: ModaLocale = .shared,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        var sections = extraSections
        if attachment {
            sections.append(DiagnosticSection(title: tr("附件"), markdownBody: "![\(tr("截图"))](screenshot.png)"))
        }
        var effectiveDraft = draft
        if attachment { effectiveDraft.includeExtraSections = true }
        return IssueReportBuilder.buildMarkdown(
            draft: effectiveDraft,
            environment: environment,
            recentErrors: recentErrors,
            extraSections: sections,
            locale: locale,
            homeDirectory: homeDirectory
        )
    }

    func export(_ artwork: Artwork, in directory: URL) async throws -> URL {
        let name = CaptureName.sanitized(draft.title, fallback: tr("问题报告"))
        let text = markdown(attachment: true)
        return try ExportFolder.write(in: directory, name: name) { folder in
            try Artwork.write(try artwork.render(), to: folder.appendingPathComponent("screenshot.png"))
            try Data(text.utf8).write(to: folder.appendingPathComponent("report.md"))
        }
    }
}

struct ReportSheet: View {
    @ObservedObject var model: EditorModel
    var studio: Studio = .shared
    @Bindable private var appLocale = ModaLocale.shared
    @ViewState private var attachScreenshot = false

    var body: some View {
        let _ = appLocale.language
        VStack(spacing: 0) {
            ModaFeedbackView(
                config: ModaShotDiagnostics.feedbackConfig,
                center: studio.diagnostics,
                locale: .shared,
                extraSectionsProvider: {
                    studio.makeDiagnosticContributor(editor: model, settingsOverride: model.settings)
                        .diagnosticSections()
                },
                extraAttachmentsProvider: {
                    studio.makeDiagnosticContributor(
                        editor: model,
                        settingsOverride: model.settings,
                        attachScreenshot: attachScreenshot
                    ).diagnosticAttachments()
                },
                onDismiss: { model.reporting = false }
            )
            Divider()
            ModaSettingRow(
                tr("导出诊断包时附加当前标注截图"),
                "photo",
                detail: tr("默认不附带截图图像或 OCR 原文，开启后仅在手动导出诊断包时附带当前标注图。")
            ) {
                Toggle(tr("导出诊断包时附加当前标注截图"), isOn: $attachScreenshot)
                    .labelsHidden()
                    .accessibilityLabel(tr("导出诊断包时附加当前标注截图"))
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 6)
            .background(ModaTheme.canvas)
        }
        .background(ModaTheme.canvas)
        .foregroundStyle(ModaTheme.ink)
        .tint(ModaTheme.accent)
    }
}

final class FeedbackWindow: NSWindow {
    init(studio: Studio) {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        title = tr("反馈与问题报告")
        backgroundColor = NSColor(ModaTheme.canvas)
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 560, height: 500)
        let view = ModaFeedbackView(
            config: ModaShotDiagnostics.feedbackConfig,
            center: studio.diagnostics,
            locale: .shared,
            extraSectionsProvider: { studio.makeDiagnosticContributor().diagnosticSections() },
            onDismiss: { [weak self] in self?.performClose(nil) }
        ).appLocale()
        contentView = NSHostingView(rootView: view)
        center()
    }

    override func cancelOperation(_ sender: Any?) { performClose(nil) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == .command, event.keyCode == kVK_ANSI_W {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
