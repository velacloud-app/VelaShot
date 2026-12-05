import Foundation

/// Resolves VelaShot's processed resource bundle safely inside distributed `.app` bundles
/// (`Contents/Resources/VelaShot_VelaShot.bundle`), adjacent to unbundled executables, or
/// during `swift run` development, falling back cleanly to `Bundle.main` without trapping.
public let velaShotResourceBundle: Bundle = {
    let bundleName = "VelaShot_VelaShot.bundle"
    let candidateURLs: [URL] = [
        Bundle.main.resourceURL?.appendingPathComponent(bundleName, isDirectory: true),
        Bundle.main.bundleURL.appendingPathComponent(bundleName, isDirectory: true),
        Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent(bundleName, isDirectory: true),
        Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent(bundleName, isDirectory: true),
        Bundle.main.url(forResource: "VelaShot_VelaShot", withExtension: "bundle")
    ].compactMap { $0 }

    for candidate in candidateURLs {
        if let bundle = Bundle(url: candidate) {
            return bundle
        }
    }

    // Only invoke SwiftPM's generated `Bundle.module` when running inside a SwiftPM build tree;
    // otherwise fall back cleanly to `Bundle.main` to avoid SwiftPM's `fatalError` trap on
    // relocated or incomplete bundles.
    let bundlePath = Bundle.main.bundleURL.path
    let isAppBundle = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    if !isAppBundle && bundlePath.contains("/.build/") {
        return Bundle.module
    }
    return Bundle.main
}()

/// Thread-safe localization helper backed by `zh-Hans.lproj` / `en.lproj` `Localizable.strings`.
public enum L10n {
    public static let languageOverrideDefaultsKey = "app.velacloud.velashot.languageOverride"

    private static let lock = NSLock()
    private static var cachedBundles: [String: Bundle] = [:]
    private static var cachedStrings: [String: String] = [:]
    private static var hasLoadedStoredOverride = false
    private static var cachedStoredOverride: String?
    private static let systemPreferredLanguageCode: String = {
        let preferred = Locale.preferredLanguages.first ?? "zh-Hans"
        return preferred.lowercased().hasPrefix("zh") ? "zh-Hans" : "en"
    }()
    private static let missingSentinel = "__VELASHOT_L10N_MISSING__"

    /// Sets or clears the process-wide language override (`nil` = follow system language).
    public static func setLanguageOverride(_ code: String?) {
        let trimmed = code?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = (trimmed?.isEmpty == false) ? trimmed : nil
        if let normalized {
            UserDefaults.standard.set(normalized, forKey: languageOverrideDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: languageOverrideDefaultsKey)
        }
        lock.lock()
        cachedStoredOverride = normalized
        hasLoadedStoredOverride = true
        lock.unlock()
    }

    /// Resolves the effective localization identifier (`"zh-Hans"` or `"en"`).
    public static func resolvedLanguageCode(override languageOverride: String? = nil) -> String {
        if let overrideRaw = languageOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideRaw.isEmpty
        {
            return overrideRaw.lowercased().hasPrefix("zh") ? "zh-Hans" : "en"
        }

        let stored: String? = {
            lock.lock()
            if hasLoadedStoredOverride {
                let value = cachedStoredOverride
                lock.unlock()
                return value
            }
            lock.unlock()

            let loaded = UserDefaults.standard.string(forKey: languageOverrideDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = (loaded?.isEmpty == false) ? loaded : nil

            lock.lock()
            if !hasLoadedStoredOverride {
                cachedStoredOverride = normalized
                hasLoadedStoredOverride = true
            }
            let value = cachedStoredOverride
            lock.unlock()
            return value
        }()

        if let stored {
            return stored.lowercased().hasPrefix("zh") ? "zh-Hans" : "en"
        }
        return systemPreferredLanguageCode
    }

    public static func isChinese(languageOverride: String? = nil) -> Bool {
        resolvedLanguageCode(override: languageOverride) == "zh-Hans"
    }

    /// Looks up a localization key from `Localizable.strings` in the resolved language bundle.
    public static func tr(_ key: String, languageOverride: String? = nil) -> String {
        let code = resolvedLanguageCode(override: languageOverride)
        let cacheKey = "\(code)\0\(key)"

        lock.lock()
        if let cached = cachedStrings[cacheKey] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved: String
        if let bundle = localizedBundle(for: code),
           case let value = bundle.localizedString(forKey: key, value: missingSentinel, table: nil),
           value != missingSentinel {
            resolved = value
        } else {
            // Fall back to the secondary language bundle before returning the raw key.
            let fallbackCode = (code == "zh-Hans") ? "en" : "zh-Hans"
            if let fallbackBundle = localizedBundle(for: fallbackCode),
               case let value = fallbackBundle.localizedString(forKey: key, value: missingSentinel, table: nil),
               value != missingSentinel {
                resolved = value
            } else {
                resolved = velaShotResourceBundle.localizedString(forKey: key, value: key, table: nil)
            }
        }

        lock.lock()
        cachedStrings[cacheKey] = resolved
        lock.unlock()
        return resolved
    }

    /// Formatted variant of `tr(_:languageOverride:)` for strings containing `%@` / `%d` placeholders.
    public static func format(_ key: String, languageOverride: String? = nil, _ arguments: CVarArg...) -> String {
        let pattern = tr(key, languageOverride: languageOverride)
        return String(format: pattern, locale: Locale.current, arguments: arguments)
    }

    /// Inline bilingual selector for dynamic microcopy without a dedicated `.strings` key.
    public static func pick(zh: String, en: String, languageOverride: String? = nil) -> String {
        isChinese(languageOverride: languageOverride) ? zh : en
    }

    private static func localizedBundle(for code: String) -> Bundle? {
        let key = code.lowercased()

        lock.lock()
        if let cached = cachedBundles[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let candidates: [String]
        if key.hasPrefix("zh") {
            candidates = ["zh-Hans", "zh-hans", "zh-CN", "zh"]
        } else {
            candidates = ["en", "en-US", "en-GB"]
        }

        for candidate in candidates {
            if let path = velaShotResourceBundle.path(forResource: candidate, ofType: "lproj")
                ?? Bundle.main.path(forResource: candidate, ofType: "lproj"),
               let bundle = Bundle(path: path)
            {
                lock.lock()
                cachedBundles[key] = bundle
                lock.unlock()
                return bundle
            }
        }

        return nil
    }
}
