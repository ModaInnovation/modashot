import AppIntents

enum CaptureTask: String, AppEnum {
    case area, window, display, scroll, multi, privacy, text, pin, first, second, third

    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Capture Mode"
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .area: "Capture Area", .window: "Capture Window", .display: "Capture Screen",
        .scroll: "Capture Scrolling Area",
        .multi: "Capture Multiple Areas", .privacy: "Private Capture", .text: "Copy Text", .pin: "Pin Area",
        .first: "Capture Plan 1", .second: "Capture Plan 2", .third: "Capture Plan 3",
    ]

    var shortcut: Shortcut {
        switch self {
        case .area: .screenshot
        case .window: .window
        case .display: .display
        case .scroll: .scroll
        case .multi: .multiArea
        case .privacy: .privateShot
        case .text: .captureText
        case .pin: .pinArea
        case .first: .quickCopy
        case .second: .quickEdit
        case .third: .quickSave
        }
    }
}

struct StartCaptureIntent: AppIntent {
    static var title: LocalizedStringResource = "Start modaShot Capture"
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Capture Mode", default: .area)
    var mode: CaptureTask

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let output = try await Studio.shared.runIntent(mode.shortcut)
        return .result(value: output)
    }
}

struct CaptureOCRIntent: AppIntent {
    static var title: LocalizedStringResource = "Capture Text with modaShot"
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "Code Mode", default: false)
    var codeMode: Bool

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let text = try await Studio.shared.runIntent(.captureText, codeMode: codeMode)
        return .result(value: text)
    }
}
