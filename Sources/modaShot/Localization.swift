import Foundation
import ModaAppCore
import SwiftUI

typealias AppLanguage = ModaLanguage
typealias AppLocale = ModaLocale

enum ModaShotLocalization {
    static let supportedLanguages: [ModaLanguage] = [.chinese, .english, .japanese, .hungarian]

    static func configureSupportedLanguages(_ locale: ModaLocale = .shared) {
        locale.configureSupportedLanguages(supportedLanguages)
    }

    static let bundle: Bundle = {
        if Bundle.main.url(forResource: "en", withExtension: "lproj") != nil {
            return .main
        }
        let repoResources = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources", isDirectory: true)
        if let local = Bundle(url: repoResources),
           local.url(forResource: "en", withExtension: "lproj") != nil {
            return local
        }
        return .main
    }()
}

extension ModaLocale {
    func string(_ key: String) -> String {
        localized(key, bundle: ModaShotLocalization.bundle)
    }
}

func tr(_ key: String) -> String {
    ModaLocale.shared.localized(key, bundle: ModaShotLocalization.bundle)
}

func tr(_ key: String, _ argument: String) -> String {
    ModaLocale.shared.format(key, bundle: ModaShotLocalization.bundle, arguments: [argument])
}

func tr(_ key: String, _ arguments: CVarArg...) -> String {
    ModaLocale.shared.format(key, bundle: ModaShotLocalization.bundle, arguments: arguments)
}

extension View {
    func appLocale() -> some View {
        appLocale(.shared)
    }
}
