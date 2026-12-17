import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class UpdateCenter: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = UpdateCenter()
    private var controller: SPUStandardUpdaterController?
    @Published private(set) var canCheck = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var automatic = false
    private var startupError: Error?
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"

    func start() {
        guard controller == nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        let updater = controller.updater
        do {
            try updater.start()
            self.controller = controller
            updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
            updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
            updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        } catch { startupError = error }
    }

    func check() {
        NSApp.activate(ignoringOtherApps: true)
        if let startupError {
            Studio.shared.error(startupError)
            return
        }
        guard let controller, controller.updater.canCheckForUpdates else {
            Studio.shared.error(ShotError("更新器当前忙碌，请稍后再试。"))
            return
        }
        controller.checkForUpdates(nil)
    }
    func setAutomatic(_ value: Bool) {
        controller?.updater.automaticallyChecksForUpdates = value
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        if let reason = Studio.shared.updateBlocker {
            Studio.shared.error(ShotError(reason))
            return false
        }
        return true
    }
}

struct UpdatePreferences: View {
    @ObservedObject var center = UpdateCenter.shared
    var body: some View {
        Section("软件更新") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("modaShot \(center.version)")
                    if let lastCheck = center.lastCheck {
                        Text("上次检测　\(lastCheck.formatted(date: .abbreviated, time: .shortened))").font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("检测更新", action: center.check).disabled(!center.canCheck)
            }
            Toggle("每天自动检测更新", isOn: Binding(get: { center.automatic }, set: center.setAutomatic))
        }
    }
}
