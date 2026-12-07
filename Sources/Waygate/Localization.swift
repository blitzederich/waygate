import Foundation
import SwiftUI

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case en
    case ru
    case zhHans = "zh-Hans"
    case ja = "ja"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return L.app.languageSystem
        case .en: return "English"
        case .ru: return "Русский"
        case .zhHans: return "简体中文"
        case .ja: return "日本語"
        }
    }
}

enum ResolvedLanguage: String, CaseIterable {
    case en = "en"
    case ru = "ru"
    case zhHans = "zh-Hans"
    case ja = "ja"

    static let defaultLanguage: ResolvedLanguage = .en

    var locale: Locale { Locale(identifier: rawValue) }

    static func fromPreferredLanguages(_ languages: [String]) -> ResolvedLanguage {
        for raw in languages {
            let code = raw.lowercased().replacingOccurrences(of: "_", with: "-")
            if code == "zh-hans" || code.hasPrefix("zh-hans-") || code == "zh-cn" || code == "zh-sg" || code == "zh" {
                return .zhHans
            }
            if code == "zh-hant" || code.hasPrefix("zh-hant-") || code == "zh-tw" || code == "zh-hk" || code == "zh-mo" {
                continue
            }
            for candidate in ResolvedLanguage.allCases {
                let id = candidate.rawValue.lowercased()
                if code == id || code.hasPrefix(id + "-") {
                    return candidate
                }
            }
        }
        return defaultLanguage
    }
}

enum LanguageStore {
    static let defaultsKey = "app.language"
    private static let lock = NSLock()
    private static var _resolved: ResolvedLanguage = resolve(loadSaved())
    private static var bundleCache: [ResolvedLanguage: Bundle?] = [:]

    static func loadSaved() -> AppLanguage {
        let raw = UserDefaults.standard.string(forKey: defaultsKey)
        guard let raw, let v = AppLanguage(rawValue: raw) else { return .system }
        return v
    }

    static func resolve(_ lang: AppLanguage) -> ResolvedLanguage {
        switch lang {
        case .en: return .en
        case .ru: return .ru
        case .zhHans: return .zhHans
        case .ja: return .ja
        case .system:
            return ResolvedLanguage.fromPreferredLanguages(Locale.preferredLanguages)
        }
    }

    static var current: ResolvedLanguage {
        lock.lock(); defer { lock.unlock() }
        return _resolved
    }

    static var activeLocale: Locale {
        current.locale
    }

    static func set(_ lang: AppLanguage) {
        UserDefaults.standard.set(lang.rawValue, forKey: defaultsKey)
        lock.lock()
        _resolved = resolve(lang)
        lock.unlock()
    }

    static func forceLanguageForTests(_ lang: ResolvedLanguage) {
        lock.lock()
        _resolved = lang
        lock.unlock()
    }

    static func forceRussianForTests() {
        forceLanguageForTests(.ru)
    }

    static func bundle(for language: ResolvedLanguage) -> Bundle? {
        lock.lock()
        if let cached = bundleCache[language] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let loaded = locateBundle(for: language)

        lock.lock()
        bundleCache[language] = loaded
        lock.unlock()
        return loaded
    }

    private static func locateBundle(for language: ResolvedLanguage) -> Bundle? {
        let code = language.rawValue
        if let url = Bundle.main.url(forResource: code, withExtension: "lproj"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        let fm = FileManager.default
        let lprojName = "\(code).lproj"
        var candidates: [URL] = [
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Resources").appendingPathComponent(lprojName),
        ]
        var cursor = Bundle.main.bundleURL
        for _ in 0..<6 {
            candidates.append(cursor.appendingPathComponent("Resources").appendingPathComponent(lprojName))
            cursor = cursor.deletingLastPathComponent()
        }
        for url in candidates {
            if fm.fileExists(atPath: url.appendingPathComponent("Localizable.strings").path),
               let bundle = Bundle(url: url) {
                return bundle
            }
        }
        return nil
    }
}

enum LocalizationRuntime {
    private static let missingSentinel = "\u{0000}"

    static func string(_ key: String, default fallback: String) -> String {
        let active = LanguageStore.current
        if active != .defaultLanguage,
           let bundle = LanguageStore.bundle(for: active) {
            let localized = bundle.localizedString(forKey: key, value: missingSentinel, table: nil)
            if localized != missingSentinel {
                return localized
            }
        }
        if let defaultBundle = LanguageStore.bundle(for: .defaultLanguage) {
            let localized = defaultBundle.localizedString(forKey: key, value: missingSentinel, table: nil)
            if localized != missingSentinel {
                return localized
            }
        }
        return fallback
    }

    static func format(_ key: String, default fallback: String, _ args: CVarArg...) -> String {
        let pattern = string(key, default: fallback)
        return String(format: pattern, locale: LanguageStore.activeLocale, arguments: args)
    }

    static func runSelfTests() -> Int32 {
        var failures = 0
        func assertEq(_ actual: String, _ expected: String, _ label: String) {
            if actual != expected {
                fputs("FAIL [\(label)]: got \(actual.debugDescription), expected \(expected.debugDescription)\n", stderr)
                failures += 1
            }
        }
        func assertLang(_ actual: ResolvedLanguage, _ expected: ResolvedLanguage, _ label: String) {
            if actual != expected {
                fputs("FAIL [\(label)]: got \(actual.rawValue), expected \(expected.rawValue)\n", stderr)
                failures += 1
            }
        }

        // 1. Default language resolution -> English
        assertLang(ResolvedLanguage.fromPreferredLanguages([]), .en, "empty preferred -> en")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["de-DE", "fr-FR"]), .en, "unsupported preferred -> en")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["en-US", "ru-RU"]), .en, "en first -> en")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["ru-RU", "en-US"]), .ru, "ru first -> ru")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["de-DE", "ru-RU"]), .ru, "fallback to supported ru")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["zh-Hans-CN", "en-US"]), .zhHans, "zh-Hans-CN -> zh-Hans")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["zh_CN"]), .zhHans, "zh_CN -> zh-Hans")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["zh-Hant-TW", "en-US"]), .en, "zh-Hant-TW -> en")
        assertLang(ResolvedLanguage.fromPreferredLanguages(["ja-JP", "en-US"]), .ja, "ja-JP -> ja")

        // 1b. Every supported ResolvedLanguage resolves a .lproj bundle
        for lang in ResolvedLanguage.allCases {
            if LanguageStore.bundle(for: lang) == nil {
                fputs("FAIL [bundle \(lang.rawValue)]: expected non-nil .lproj bundle\n", stderr)
                failures += 1
            }
        }

        // 2. English lookups & formatting
        LanguageStore.forceLanguageForTests(.en)
        assertEq(L.common.cancel, "Cancel", "en common.cancel")
        assertEq(L.app.language, "Language", "en app.language")
        assertEq(L.main.terminalHelp(user: "bob", ip: "192.168.1.20"),
                 "Open SSH terminal: ssh bob@192.168.1.20", "en terminalHelp format")
        assertEq(L.setup.passwordPrompt(user: "bob", ip: "192.168.1.20"),
                 "Password for bob on 192.168.1.20 (not Mac password)", "en positional format")
        assertEq(L.setup.stepApply(timer: 180),
                 "Routing internet through this Mac (auto-reverts in 180 s if connection drops)",
                 "en int format")
        assertEq(L.network.routeNonDefaultRoutes(count: 2, routes: "10.0.0.0/8"),
                 "not the default route; handles 2 route(s): 10.0.0.0/8", "en mixed int+string format")

        // 3. Russian lookups & formatting
        LanguageStore.forceLanguageForTests(.ru)
        assertEq(L.common.cancel, "Отмена", "ru common.cancel")
        assertEq(L.app.language, "Язык", "ru app.language")
        assertEq(L.main.terminalHelp(user: "bob", ip: "192.168.1.20"),
                 "Открыть SSH-терминал: ssh bob@192.168.1.20", "ru terminalHelp format")
        assertEq(L.setup.passwordPrompt(user: "bob", ip: "192.168.1.20"),
                 "Пароль пользователя bob на 192.168.1.20 (не пароль Mac)", "ru positional format")
        assertEq(L.setup.stepApply(timer: 180),
                 "Подключаю интернет через этот Mac (если связь пропадёт, всё вернётся само через 180 с)",
                 "ru int format")
        assertEq(L.network.routeNonDefaultRoutes(count: 2, routes: "10.0.0.0/8"),
                 "маршрут по умолчанию не через неё; в неё ведут маршруты (2): 10.0.0.0/8", "ru mixed int+string format")

        // 4. Simplified Chinese lookups & formatting
        LanguageStore.forceLanguageForTests(.zhHans)
        assertEq(L.common.cancel, "取消", "zh-Hans common.cancel")
        assertEq(L.app.language, "语言", "zh-Hans app.language")
        assertEq(L.main.terminalHelp(user: "bob", ip: "192.168.1.20"),
                 "打开 SSH 终端：ssh bob@192.168.1.20", "zh-Hans terminalHelp format")
        assertEq(L.setup.passwordPrompt(user: "bob", ip: "192.168.1.20"),
                 "192.168.1.20 上用户 bob 的密码（非 Mac 密码）", "zh-Hans reordered positional format")
        assertEq(L.network.routeNonDefaultRoutes(count: 2, routes: "10.0.0.0/8"),
                 "非默认路由；承载 2 条路由：10.0.0.0/8", "zh-Hans mixed int+string format")

        // 5. Japanese lookups & formatting
        LanguageStore.forceLanguageForTests(.ja)
        assertEq(L.common.cancel, "キャンセル", "ja common.cancel")
        assertEq(L.app.language, "言語", "ja app.language")
        assertEq(L.main.terminalHelp(user: "bob", ip: "192.168.1.20"),
                 "SSHターミナルを開く：ssh bob@192.168.1.20", "ja terminalHelp format")
        assertEq(L.setup.passwordPrompt(user: "bob", ip: "192.168.1.20"),
                 "192.168.1.20 のユーザー bob のパスワード（Macのパスワードではありません）", "ja reordered positional format")
        assertEq(L.network.routeNonDefaultRoutes(count: 2, routes: "10.0.0.0/8"),
                 "デフォルト経路ではありません；2 件のルートを処理：10.0.0.0/8", "ja mixed int+string format")

        // 6. Fallback to English default for missing key
        assertEq(LocalizationRuntime.string("nonexistent.key", default: "English Fallback"),
                 "English Fallback", "ru missing key -> en default")

        if failures == 0 {
            print("self-test-l10n: ok")
        }
        return failures == 0 ? 0 : 1
    }
}

@MainActor
final class LanguageManager: ObservableObject {
    static let shared = LanguageManager()

    @Published var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            LanguageStore.set(language)
        }
    }

    private init() {
        self.language = LanguageStore.loadSaved()
        _ = LanguageStore.current
    }
}
