import AppKit
import Combine
import Sparkle
import SwiftUI

@MainActor
final class UpdateCenter: NSObject, ObservableObject, SPUUpdaterDelegate, SPUUserDriver {
    static let shared = UpdateCenter()
    enum Phase: Equatable {
        case idle, checking, current, available(String), downloading, extracting, ready, installing, installed, failed(String)
    }

    private var updater: SPUUpdater?
    private var cancellation: (() -> Void)?
    private var choice: ((SPUUserUpdateChoice) -> Void)?
    private var expected: UInt64 = 0
    private var received: UInt64 = 0
    @Published private(set) var phase = Phase.idle
    @Published private(set) var progress: Double?
    @Published private(set) var blocker: String?
    @Published private(set) var canCheck = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var automatic = false
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? tr("开发版")

    var availableVersion: String? {
        if case .available(let version) = phase { return version }
        return nil
    }

    func start() {
        guard updater == nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        do {
            try updater.start()
            self.updater = updater
            updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
            updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
            updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        } catch { phase = .failed(error.localizedDescription) }
    }

    func check() {
        guard let updater, updater.canCheckForUpdates, choice == nil, cancellation == nil else { return }
        blocker = nil
        updater.checkForUpdates()
    }

    func setAutomatic(_ value: Bool) {
        updater?.automaticallyChecksForUpdates = value
    }

    func install() {
        guard let choice else { return }
        blocker = Studio.shared.updateBlocker
        guard blocker == nil else { return }
        self.choice = nil
        phase = .installing
        choice(.install)
    }

    func cancel() {
        let cancelAction = cancellation
        let reply = choice
        dismissUpdateInstallation()
        cancelAction?()
        reply?(.dismiss)
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard let reason = Studio.shared.updateBlocker else { return true }
        phase = .failed(reason)
        return false
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: automatic, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        phase = .checking
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancellation = nil
        guard !item.isInformationOnlyUpdate else {
            phase = .failed(tr("请前往 GitHub 发布页查看此版本。"))
            reply(.dismiss)
            return
        }
        choice = reply
        phase = .available(item.displayVersionString)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let info = (error as NSError).userInfo
        let code = info[SPUNoUpdateFoundReasonKey] as? Int32
        switch code.flatMap(SPUNoUpdateFoundReason.init(rawValue:)) {
        case .onLatestVersion, .onNewerThanLatestVersion: phase = .current
        default: phase = .failed((error as NSError).localizedRecoverySuggestion ?? error.localizedDescription)
        }
        acknowledgement()
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        phase = .failed(error.localizedDescription)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        self.cancellation = cancellation
        expected = 0
        received = 0
        progress = nil
        phase = .downloading
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) { expected = length }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += length
        if expected > 0 { progress = min(1, Double(received) / Double(expected)) }
    }

    func showDownloadDidStartExtractingUpdate() {
        cancellation = nil
        progress = nil
        phase = .extracting
    }

    func showExtractionReceivedProgress(_ progress: Double) { self.progress = progress }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        progress = nil
        choice = reply
        phase = .ready
        install()
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {
        phase = .installing
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        phase = .installed
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        choice = nil
        cancellation = nil
        progress = nil
        blocker = nil
        switch phase {
        case .current, .failed, .installed: break
        default: phase = .idle
        }
    }
}

struct UpdatePreferences: View {
    @ObservedObject var center = UpdateCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            BrandName(size: 16)
                            Text(center.version).foregroundStyle(.secondary).monospacedDigit()
                        }
                        status.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    controls
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            if let progress = center.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            if let reason = center.blocker {
                Text(reason)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            SettingsDivider()
            SettingsRow(tr("每天自动检测更新"), "arrow.triangle.2.circlepath") {
                Toggle(tr("每天自动检测更新"), isOn: Binding(get: { center.automatic }, set: center.setAutomatic))
                    .labelsHidden()
            }
            .padding(.horizontal, 12)
            ProductLinks()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
    }

    @ViewBuilder private var status: some View {
        switch center.phase {
        case .idle:
            if let lastCheck = center.lastCheck {
                Text(tr("上次检测　%@", lastCheck.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: AppLocale.shared.language.rawValue)))))
            }
        case .checking: Text(tr("正在检测更新…"))
        case .current: Label(tr("已是最新版本"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .available(let version): Text(tr("发现新版本 %@", version)).foregroundStyle(Theme.accent)
        case .downloading: Text(tr("正在下载更新…"))
        case .extracting: Text(tr("正在准备安装…"))
        case .ready: Text(tr("更新已就绪"))
        case .installing: Text(tr("正在安装更新…"))
        case .installed: Text(tr("更新已安装"))
        case .failed(let message): Text(message)
        }
    }

    @ViewBuilder private var controls: some View {
        switch center.phase {
        case .checking, .downloading:
            if center.progress == nil { ProgressView().controlSize(.small) }
            Button(tr("取消"), action: center.cancel)
        case .available, .ready:
            Button(tr("稍后"), action: center.cancel).buttonStyle(.borderless)
            Button(tr("安装并重启"), action: center.install).buttonStyle(.borderedProminent)
        case .extracting, .installing:
            if center.progress == nil { ProgressView().controlSize(.small) }
        case .failed:
            Button(tr("重试"), action: center.check).disabled(!center.canCheck)
        case .idle, .current, .installed:
            Button(tr("检测更新"), action: center.check).disabled(!center.canCheck)
        }
    }
}
