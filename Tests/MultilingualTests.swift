import AppKit
import Foundation
import ModaAppCore
import ModaDiagnostics
import ModaUpdate
import Testing
import Vision
@testable import modaShot

private func repoRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func parseStringsFile(at url: URL) throws -> (entries: [String: String], duplicates: [String]) {
    let raw = try String(contentsOf: url, encoding: .utf8)
    let pattern = #""((?:\\.|[^"\\])*)"\s*=\s*"((?:\\.|[^"\\])*)"\s*;"#
    let regex = try NSRegularExpression(pattern: pattern)
    let range = NSRange(raw.startIndex..., in: raw)
    var entries: [String: String] = [:]
    var duplicates: [String] = []
    for match in regex.matches(in: raw, range: range) {
        guard let kRange = Range(match.range(at: 1), in: raw),
              let vRange = Range(match.range(at: 2), in: raw) else { continue }
        let key = String(raw[kRange])
        let value = String(raw[vRange])
        if entries[key] != nil {
            duplicates.append(key)
        }
        entries[key] = value
    }
    return (entries, duplicates)
}

private func formatSpecifiers(_ text: String) -> [String] {
    let pattern = #"%(?:[0-9]+\$)?(?:%%|ld|lld|lu|d|u|(?:\.[0-9]+)?f|g|@|s)"#
    let regex = try! NSRegularExpression(pattern: pattern)
    let range = NSRange(text.startIndex..., in: text)
    return regex.matches(in: text, range: range).compactMap { match in
        guard let r = Range(match.range, in: text) else { return nil }
        let token = String(text[r])
        if let dollar = token.firstIndex(of: "$") {
            return "%" + token[token.index(after: dollar)...]
        }
        return token
    }.sorted()
}

@Suite("Multilingual")
struct MultilingualTests {
    @Test("All lproj resources exist with exact key parity, specifier match, no duplicates, and clean hu script")
    func resourceParityAndIntegrity() throws {
        let root = repoRoot()
        let resources = root.appendingPathComponent("Resources", isDirectory: true)
        for lang in ["en", "zh-Hans", "ja", "hu"] {
            let dir = resources.appendingPathComponent("\(lang).lproj", isDirectory: true)
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Localizable.strings").path))
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("InfoPlist.strings").path))
        }

        let cjkRegex = try NSRegularExpression(pattern: #"[\u4E00-\u9FFF]"#)
        for fileName in ["Localizable.strings", "InfoPlist.strings"] {
            let enParsed = try parseStringsFile(at: resources.appendingPathComponent("en.lproj/\(fileName)"))
            #expect(enParsed.duplicates.isEmpty, "Duplicate keys in en.lproj/\(fileName): \(enParsed.duplicates)")
            let enKeys = Set(enParsed.entries.keys)

            for lang in ["ja", "hu"] {
                let url = resources.appendingPathComponent("\(lang).lproj/\(fileName)")
                let parsed = try parseStringsFile(at: url)
                #expect(parsed.duplicates.isEmpty, "Duplicate keys in \(lang).lproj/\(fileName): \(parsed.duplicates)")

                let langKeys = Set(parsed.entries.keys)
                let missing = enKeys.subtracting(langKeys).sorted()
                let extra = langKeys.subtracting(enKeys).sorted()
                #expect(missing.isEmpty, "Missing keys in \(lang).lproj/\(fileName): \(missing.prefix(10))")
                #expect(extra.isEmpty, "Extra keys in \(lang).lproj/\(fileName): \(extra.prefix(10))")

                for (key, enValue) in enParsed.entries {
                    guard let value = parsed.entries[key] else { continue }
                    #expect(!value.isEmpty, "Empty value in \(lang).lproj/\(fileName) for '\(key)'")
                    #expect(
                        formatSpecifiers(value) == formatSpecifiers(enValue),
                        "Specifier mismatch in \(lang).lproj/\(fileName) for '\(key)': expected \(formatSpecifiers(enValue)), got \(formatSpecifiers(value))"
                    )
                    if lang == "hu" {
                        let range = NSRange(value.startIndex..., in: value)
                        #expect(
                            cjkRegex.firstMatch(in: value, range: range) == nil,
                            "Unexpected CJK character in hu.lproj/\(fileName) for '\(key)': \(value)"
                        )
                    }
                }
            }
        }

        let plistURL = resources.appendingPathComponent("Info.plist")
        let plist = try #require(NSDictionary(contentsOf: plistURL) as? [String: Any])
        let localizations = try #require(plist["CFBundleLocalizations"] as? [String])
        for code in ["en", "zh-Hans", "ja", "hu"] {
            #expect(localizations.contains(code), "CFBundleLocalizations missing \(code)")
        }
    }

    @Test("ModaShotLocalization enables ja/hu resolution and falls back cleanly across bundle and ModaKit")
    func runtimeLookupAndFallback() {
        let suite = "ModaShotMultilingual.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let locale = ModaLocale(
            defaults: defaults,
            preferredLanguages: { ["ja-JP", "en-US"] },
            observeSystemLocaleChanges: false
        )
        #expect(locale.language == .english)

        ModaShotLocalization.configureSupportedLanguages(locale)
        #expect(locale.supportedLanguages == [.chinese, .english, .japanese, .hungarian])
        #expect(locale.language == .japanese)

        let huSystem = ModaLocale(
            defaults: defaults,
            preferredLanguages: { ["hu-HU", "en-US"] },
            observeSystemLocaleChanges: false
        )
        ModaShotLocalization.configureSupportedLanguages(huSystem)
        #expect(huSystem.language == .hungarian)

        let bundle = ModaShotLocalization.bundle
        ModaUpdateLocalization.register()
        ModaDiagnosticsLocalization.register()

        locale.preference = .japanese
        #expect(locale.localized("区域截图", bundle: bundle) == "範囲をキャプチャ")
        #expect(locale.localized("通用", bundle: bundle) == "一般")
        #expect(locale.localized("检测更新", bundle: bundle) == "アップデートを確認")
        #expect(locale.localized("诊断与反馈", bundle: bundle) == "診断とフィードバック")

        locale.preference = .hungarian
        #expect(locale.localized("区域截图", bundle: bundle) == "Terület rögzítése")
        #expect(locale.localized("通用", bundle: bundle) == "Általános")
        #expect(locale.localized("检测更新", bundle: bundle) == "Frissítések keresése")
        #expect(locale.localized("诊断与反馈", bundle: bundle) == "Diagnosztika és visszajelzés")

        // Keys missing from ja/hu fall back to English or key without crashing.
        let unlocalized = "__modashot_missing_key__"
        #expect(locale.localized(unlocalized, bundle: bundle) == unlocalized)
    }

    @Test("CaptureName.template converts tokens for English, Japanese, and Hungarian and round-trips to Chinese")
    func captureNameTemplateNonChineseTokens() {
        let canonical = CaptureName.standard
        #expect(CaptureName.template(canonical, in: .english) == "{type} {date} {time}")
        #expect(CaptureName.template(canonical, in: .japanese) == "{type} {date} {time}")
        #expect(CaptureName.template(canonical, in: .hungarian) == "{type} {date} {time}")
        #expect(CaptureName.template("{type} {date} {time} {ms}", in: .chinese) == "{类型} {日期} {时间} {毫秒}")
        #expect(CaptureName.template("{type} {date} {time} {ms}", in: .japanese) == "{type} {date} {time} {ms}")
        #expect(CaptureName.template("{type} {date} {time} {ms}", in: .hungarian) == "{type} {date} {time} {ms}")
    }

    @Test("OCR and Live Text adapt recognition languages and auto-detection per interface language")
    @MainActor
    func ocrAndLiveTextLanguages() throws {
        let jaAccurate = TextScan.makeRequest(codeMode: false, recognition: .accurate, language: .japanese)
        #expect(jaAccurate.recognitionLanguages.first == "ja-JP")
        #expect(jaAccurate.automaticallyDetectsLanguage)
        #expect(jaAccurate.usesLanguageCorrection)

        let huAccurate = TextScan.makeRequest(codeMode: false, recognition: .accurate, language: .hungarian)
        #expect(huAccurate.recognitionLanguages.first == "zh-Hans")
        #expect(huAccurate.recognitionLanguages.contains("en-US"))
        #expect(huAccurate.recognitionLanguages.contains("ja-JP"))
        #expect(huAccurate.recognitionLanguages.contains("de-DE"))
        #expect(huAccurate.automaticallyDetectsLanguage)
        #expect(huAccurate.usesLanguageCorrection)

        let enAccurate = TextScan.makeRequest(codeMode: false, recognition: .accurate, language: .english)
        #expect(enAccurate.recognitionLanguages.first == "zh-Hans")
        #expect(enAccurate.recognitionLanguages.contains("ja-JP"))
        #expect(enAccurate.automaticallyDetectsLanguage)

        let zhAccurate = TextScan.makeRequest(codeMode: false, recognition: .accurate, language: .chinese)
        #expect(zhAccurate.recognitionLanguages.first == "zh-Hans")
        #expect(zhAccurate.recognitionLanguages.contains("ja-JP"))

        let fast = TextScan.makeRequest(codeMode: false, recognition: .fast, language: .japanese)
        #expect(!fast.automaticallyDetectsLanguage)

        let code = TextScan.makeRequest(codeMode: true, recognition: .accurate, language: .japanese)
        #expect(code.recognitionLanguages.first == "en-US")
        #expect(!code.usesLanguageCorrection)

        let jaLive = LiveTextAnalyzer.configuration(for: .japanese)
        #expect(jaLive.locales.first == "ja-JP")
        let huLive = LiveTextAnalyzer.configuration(for: .hungarian)
        #expect(huLive.locales.first == "zh-Hans")
        #expect(huLive.locales.contains("en-US"))
        #expect(huLive.locales.contains("ja-JP"))
        #expect(huLive.locales.contains("de-DE"))
        let enLive = LiveTextAnalyzer.configuration(for: .english)
        #expect(enLive.locales.first == "zh-Hans")
        #expect(enLive.locales.contains("ja-JP"))

        // Real Vision regression: mixed CJK + email stays readable under .english and .hungarian.
        let ctx = try #require(Artwork.bitmap(800, 320))
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 320))
        NSGraphicsContext.saveGraphicsState()
        ctx.translateBy(x: 0, y: 320)
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        for (text, y, size) in [("本地识别  modaShot", 40, CGFloat(44)), ("hello@example.com", 140, CGFloat(36))] {
            NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: size, weight: .medium),
                    .foregroundColor: NSColor.black,
                ]
            ).draw(at: CGPoint(x: 40, y: y))
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = try #require(ctx.makeImage())

        for lang in [AppLanguage.english, .hungarian] {
            let req = TextScan.makeRequest(codeMode: false, recognition: .accurate, language: lang)
            try VNImageRequestHandler(cgImage: image).perform([req])
            let recognized = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            #expect(recognized.contains { $0.contains("本地") }, "Expected CJK text recognized for \(lang.rawValue), got \(recognized)")
            #expect(recognized.contains { $0.contains("hello@example.com") }, "Expected email recognized for \(lang.rawValue), got \(recognized)")
        }
    }
}
