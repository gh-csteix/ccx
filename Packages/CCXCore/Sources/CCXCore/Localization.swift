import Foundation
import os

/// Supported UI languages for CCX.
///
/// CCX follows the user's selected in-app `CCXLanguagePreference` (defaulting to `.system`,
/// which automatically follows macOS System Settings → Language & Region), resolving to
/// Simplified Chinese (`.zhHans`) or English (`.en`, default and fallback).
public enum CCXLanguage: String, CaseIterable, Equatable, Hashable, Sendable {
    case en = "en"
    case zhHans = "zh-Hans"

    /// Localized display name for this resolved language.
    public var localizedDisplayName: String {
        switch self {
        case .en:
            CCXL10n.text("English", zh: "英文")
        case .zhHans:
            CCXL10n.text("Simplified Chinese", zh: "简体中文")
        }
    }
}

/// User-selectable UI language preference persisted in `UserDefaults`.
public enum CCXLanguagePreference: String, CaseIterable, Equatable, Hashable, Sendable, Codable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    /// Display label rendered in Settings pickers (ordered: System / 中文 / English).
    /// Keeps the native endonym `"中文"` so Chinese users can always locate it even
    /// when the UI is currently displayed in English.
    public var localizedTitle: String {
        switch self {
        case .system:
            CCXL10n.text("System", zh: "系统")
        case .zhHans:
            "中文"
        case .en:
            CCXL10n.text("English", zh: "英文")
        }
    }

    /// Resolves this preference into an effective `CCXLanguage`.
    public func resolvedLanguage(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> CCXLanguage {
        switch self {
        case .system:
            CCXL10n.resolveLanguage(preferredLanguages: preferredLanguages)
        case .zhHans:
            .zhHans
        case .en:
            .en
        }
    }
}

/// Lightweight, thread-safe localization helper shared across CCX packages and the app target.
///
/// Resolves language from the user's `CCXLanguagePreference` (`.system`, `.zhHans`, or `.en`),
/// defaulting to automatic resolution from `Locale.preferredLanguages` with Simplified Chinese
/// (`zh-Hans`) and English (`en`) support, falling back to English for any unmatched language
/// (including Traditional Chinese).
public enum CCXL10n {
    public static let languagePreferenceKey = "CCXLanguagePreference"

    private struct LanguageState: Sendable {
        var testOverride: CCXLanguage?
        var userPreference: CCXLanguagePreference
    }

    private static let resolvedSystemLanguage: CCXLanguage = resolveLanguage()
    private static let stateLock = OSAllocatedUnfairLock<LanguageState>(
        initialState: LanguageState(
            testOverride: nil,
            userPreference: loadPreferredLanguage(from: .standard)
        )
    )

    /// Thread-safe per-language cache for resolved `.lproj` bundles so repeated UI renders
    /// do not re-scan bundle URLs on the main thread.
    internal final class LocalizedBundleCache: Sendable {
        private enum Entry: Sendable {
            case found(Bundle)
            case missing
        }

        private let baseBundle: Bundle
        private let entries = OSAllocatedUnfairLock<[CCXLanguage: Entry]>(initialState: [:])

        init(baseBundle: Bundle) {
            self.baseBundle = baseBundle
        }

        func bundle(for language: CCXLanguage) -> Bundle? {
            if let cached = entries.withLock({ $0[language] }) {
                switch cached {
                case .found(let bundle): return bundle
                case .missing: return nil
                }
            }

            let resolved: Bundle? = baseBundle
                .url(forResource: language.rawValue, withExtension: "lproj")
                .flatMap(Bundle.init(url:))
            let entry: Entry = resolved.map(Entry.found) ?? .missing

            return entries.withLock { cache -> Bundle? in
                if let existing = cache[language] {
                    switch existing {
                    case .found(let bundle): return bundle
                    case .missing: return nil
                    }
                }
                cache[language] = entry
                return resolved
            }
        }

        func resource(_ key: String, table: String, language: CCXLanguage) -> String {
            guard let bundle = bundle(for: language) else { return key }
            return bundle.localizedString(forKey: key, value: key, table: table)
        }
    }

    private static let mainBundleCache = LocalizedBundleCache(baseBundle: .main)

    /// Read from the app's localized resources while honoring the in-app language override.
    public static func resource(_ key: String, table: String) -> String {
        mainBundleCache.resource(key, table: table, language: currentLanguage)
    }

    internal static func cachedMainBundleForTesting(for language: CCXLanguage) -> Bundle? {
        mainBundleCache.bundle(for: language)
    }

    /// Reads the persisted language preference from `userDefaults`, falling back to `.system`
    /// when unset or containing an unrecognized value.
    public static func loadPreferredLanguage(
        from userDefaults: UserDefaults = .standard
    ) -> CCXLanguagePreference {
        guard let raw = userDefaults.string(forKey: languagePreferenceKey),
              let preference = CCXLanguagePreference(rawValue: raw)
        else {
            return .system
        }
        return preference
    }

    /// The system language resolved from macOS Language & Region (`Locale.preferredLanguages`).
    public static var systemLanguage: CCXLanguage {
        resolvedSystemLanguage
    }

    /// The active user language preference (`.system`, `.zhHans`, or `.en`), persisted in `UserDefaults.standard`.
    public static var preferredLanguage: CCXLanguagePreference {
        get {
            stateLock.withLock { $0.userPreference }
        }
        set {
            setPreferredLanguage(newValue, userDefaults: .standard)
        }
    }

    /// Updates the active language preference and persists it to `userDefaults`.
    /// Passing `.system` removes the stored override key so fresh defaults remain clean.
    public static func setPreferredLanguage(
        _ preference: CCXLanguagePreference,
        userDefaults: UserDefaults = .standard
    ) {
        if preference == .system {
            userDefaults.removeObject(forKey: languagePreferenceKey)
        } else {
            userDefaults.set(preference.rawValue, forKey: languagePreferenceKey)
        }
        stateLock.withLock { $0.userPreference = preference }
    }

    /// Resolves the best supported `CCXLanguage` from an ordered list of BCP-47 / macOS
    /// language identifiers (such as `Locale.preferredLanguages`).
    ///
    /// Entries are scanned in priority order and the first matching supported language wins:
    /// - Simplified Chinese (`zh`, `zh-Hans`, `zh-Hans-*`, `zh-CN`, `zh-SG`) resolves to `.zhHans`.
    /// - Traditional Chinese (`zh-Hant*`, `zh-TW`, `zh-HK`, `zh-MO`) and other unsupported
    ///   languages are skipped so subsequent preferences can match.
    /// - English (`en`, `en-*`) resolves to `.en`.
    /// - If no entry matches (or the list is empty), falls back to `.en`.
    public static func resolveLanguage(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> CCXLanguage {
        for rawEntry in preferredLanguages {
            let trimmed = rawEntry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Strip optional locale keyword suffix (e.g. "@calendar=gregorian").
            let base = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first
                .map(String.init) ?? trimmed
            let tag = base.lowercased().replacingOccurrences(of: "_", with: "-")
            guard !tag.isEmpty else { continue }

            if tag == "zh"
                || tag == "zh-hans"
                || tag.hasPrefix("zh-hans-")
                || tag == "zh-cn"
                || tag.hasPrefix("zh-cn-")
                || tag == "zh-sg"
                || tag.hasPrefix("zh-sg-")
            {
                return .zhHans
            }

            if tag == "en" || tag.hasPrefix("en-") {
                return .en
            }
        }
        return .en
    }

    /// The active language, honoring any thread-safe test override first, then the user's
    /// explicit language preference (`.zhHans` / `.en`), and finally the cached system
    /// resolution from `resolveLanguage()`.
    public static var currentLanguage: CCXLanguage {
        let state = stateLock.withLock { $0 }
        if let override = state.testOverride {
            return override
        }
        switch state.userPreference {
        case .system:
            return resolvedSystemLanguage
        case .zhHans:
            return .zhHans
        case .en:
            return .en
        }
    }

    /// Sets or clears a process-wide language override for deterministic unit tests.
    public static func setLanguageOverrideForTesting(_ language: CCXLanguage?) {
        stateLock.withLock { $0.testOverride = language }
    }

    /// Runs `body` with `currentLanguage` overridden to `language`, restoring the previous
    /// override state when `body` returns or throws.
    public static func withLanguageForTesting<T>(
        _ language: CCXLanguage,
        _ body: () throws -> T
    ) rethrows -> T {
        let previous = stateLock.withLock { state -> CCXLanguage? in
            let prior = state.testOverride
            state.testOverride = language
            return prior
        }
        defer {
            stateLock.withLock { $0.testOverride = previous }
        }
        return try body()
    }

    /// Returns `simplifiedChinese` when `currentLanguage == .zhHans`, otherwise `english`.
    public static func text(_ english: String, zh simplifiedChinese: String) -> String {
        switch currentLanguage {
        case .zhHans:
            return simplifiedChinese
        case .en:
            return english
        }
    }

    /// Formats a compact, localized relative age label (e.g. `"Just now"`, `"3m ago"`, `"2h ago"`),
    /// evaluated purely on demand without background timers.
    public static func relativeAge(from date: Date, now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        guard elapsed.isFinite else {
            return text("Just now", zh: "刚刚")
        }
        if elapsed < 60 {
            return text("Just now", zh: "刚刚")
        }
        let minutes = Int(elapsed / 60)
        if minutes < 60 {
            return text("\(minutes)m ago", zh: "\(minutes) 分钟前")
        }
        let hours = Int(elapsed / 3_600)
        if hours < 24 {
            return text("\(hours)h ago", zh: "\(hours) 小时前")
        }
        let days = Int(elapsed / 86_400)
        if days == 1 {
            return text("Yesterday", zh: "昨天")
        }
        return text("\(days)d ago", zh: "\(days) 天前")
    }
}
