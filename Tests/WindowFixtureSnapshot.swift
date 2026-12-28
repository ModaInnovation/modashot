import AppKit
import ScreenCaptureKit
@testable import modaShot

/// 并行套件共享 WindowServer 和当前进程。保留系统前后顺序，只让本场景创建的窗口参与命中。
@MainActor
struct WindowFixtureSnapshot {
    let content: SCShareableContent
    let order: [CGWindowID]

    init(_ windows: [NSWindow]) async throws {
        let ids = Set(windows.compactMap { CGWindowID(exactly: $0.windowNumber) })
        guard !ids.isEmpty, ids.count == windows.count, !ids.contains(kCGNullWindowID) else {
            throw ShotError("测试窗口编号无效。")
        }
        for window in windows { window.displayIfNeeded() }
        CATransaction.flush()

        // orderFront 返回时两个系统列表可能尚未同步。只等窗口登记，不等待特定的排序或命中结果。
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            try Task.checkCancellation()
            // 并行测试可能让主线程在截止后才处理旧快照。用请求时间判断，超时前再查一次最新列表。
            let requestedAt = ContinuousClock.now
            let current = try await SCShareableContent.currentProcess
            let listed = Set(current.windows.filter(\.isOnScreen).map(\.windowID))
            let visible = SelectionSession.visibleWindowIDs().filter(ids.contains)
            if ids.isSubset(of: listed), ids == Set(visible) {
                content = current
                order = visible
                return
            }
            if requestedAt >= deadline {
                throw ShotError("测试窗口未就绪，SC 缺少 \(ids.subtracting(listed))，CG 缺少 \(ids.subtracting(visible))。")
            }
            try await Task.sleep(for: .milliseconds(16))
        }
    }
}
