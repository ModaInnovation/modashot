import Foundation
import Observation
import SwiftUI
import os

enum AppLanguage: String, CaseIterable {
    case system, chinese = "zh-Hans", english = "en"

    func resolved(preferences: [String] = Locale.preferredLanguages) -> AppLanguage {
        guard self == .system else { return self }
        for identifier in preferences {
            switch Locale(identifier: identifier).language.languageCode?.identifier {
            case "zh": return .chinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }
}

@Observable final class AppLocale {
    static let shared = AppLocale()
    private let defaults: UserDefaults
    private static let key = "appLanguage"
    var preference: AppLanguage {
        didSet {
            guard oldValue != preference else { return }
            defaults.set(preference.rawValue, forKey: Self.key)
            refresh()
        }
    }
    // 导出、拼接等后台任务也会读取当前语言。
    private let current: OSAllocatedUnfairLock<AppLanguage>
    var language: AppLanguage {
        access(keyPath: \.language)
        return current.withLock { $0 }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = AppLanguage(rawValue: defaults.string(forKey: Self.key) ?? "") ?? .system
        preference = saved
        current = OSAllocatedUnfairLock(initialState: saved.resolved())
    }

    func refresh() {
        let next = preference.resolved()
        guard language != next else { return }
        withMutation(keyPath: \.language) {
            current.withLock { $0 = next }
        }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    static let changed = Notification.Name("modaShot.languageChanged")
    private static let english = Bundle.main.url(forResource: "en", withExtension: "lproj").flatMap(Bundle.init(url:))

    func string(_ key: String) -> String {
        guard language == .english else { return key }
        return Self.english?.localizedString(forKey: key, value: key, table: nil) ?? key
    }
}

func tr(_ key: String, _ arguments: CVarArg...) -> String {
    let format = AppLocale.shared.string(key)
    return arguments.isEmpty ? format : String(format: format, arguments: arguments)
}

private struct AppLocaleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.environment(\.locale, Locale(identifier: AppLocale.shared.language.rawValue))
    }
}

extension View {
    func appLocale() -> some View { modifier(AppLocaleModifier()) }
}
