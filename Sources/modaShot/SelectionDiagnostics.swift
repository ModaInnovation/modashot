import AppKit
import ModaDiagnostics
import os

/// 只在选区会话存续时检查主队列，结束或暂存选区即停止。
@MainActor
final class SelectionDiagnostics {
    private let center: DiagnosticCenter
    private let captureID: String
    private let started = DispatchTime.now()
    private let monitor: Task<Void, Error>

    init(center: DiagnosticCenter, captureID: String) {
        self.center = center
        self.captureID = captureID
        monitor = Task.detached(priority: .utility) {
            try await Self.watchMainQueue(center: center, captureID: captureID)
        }
    }

    deinit { monitor.cancel() }

    nonisolated private static func milliseconds(since start: DispatchTime, until end: DispatchTime = .now()) -> String {
        String((end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }

    func record(_ event: String, picker: SelectionSession, window: NSWindow?, notice: NSWindow?) {
        let focus: String
        if NSApp?.modalWindow != nil { focus = "modal" }
        else if window?.attachedSheet != nil { focus = "sheet" }
        else if window?.isKeyWindow == true { focus = "selection" }
        else if NSApp?.keyWindow == nil { focus = "none" }
        else { focus = "other" }

        var fields = [
            "captureID": captureID,
            "elapsedMs": Self.milliseconds(since: started),
            "mode": picker.mode.diagnosticKey,
            "scope": picker.scope.diagnosticKey,
            "focus": focus,
            "panels": String(picker.visiblePanelCount),
            "annotating": String(picker.annotating),
            "hasMarks": String(picker.hasAnnotations)
        ]
        if let window {
            fields["mouseEnabled"] = String(!window.ignoresMouseEvents)
            if let prompt = notice ?? window.attachedSheet ?? NSApp?.modalWindow {
                fields["panelLevel"] = String(window.level.rawValue)
                fields["promptLevel"] = String(prompt.level.rawValue)
                fields["sameDisplay"] = String(window.screen == prompt.screen)
            }
        }
        center.info(category: "selection", event: event, fields: fields)
    }

    // 只保留一个未响应的探测。主队列卡住时，后台仍能写入本地诊断日志。
    nonisolated static func watchMainQueue(
        center: DiagnosticCenter, captureID: String, queue: DispatchQueue = .main, interval: Duration = .seconds(1)
    ) async throws {
        let response = OSAllocatedUnfairLock<DispatchTime?>(initialState: nil)
        while !Task.isCancelled {
            let sent = DispatchTime.now()
            response.withLock { $0 = nil }
            queue.async { response.withLock { $0 = .now() } }
            var missed = 0
            while true {
                try await Task.sleep(for: interval, clock: .suspending)
                if let reply = response.withLock({ $0 }) {
                    if missed >= 3 {
                        center.info(category: "selection", event: "main_queue_resumed", fields: [
                            "captureID": captureID, "delayMs": milliseconds(since: sent, until: reply)
                        ])
                    }
                    break
                }
                missed += 1
                if missed == 3 {
                    center.warning(category: "selection", event: "main_queue_delayed", fields: [
                        "captureID": captureID, "delayMs": milliseconds(since: sent)
                    ])
                }
            }
        }
    }
}
