import Foundation

/// Language tags in the settings JSON are independent of their displayed names.
struct WorkbenchLanguage: RawRepresentable, CaseIterable, Hashable, Sendable {
    let rawValue: String

    static let system = Self(tag: "system")
    static let english = Self(tag: "en")
    static let simplifiedChinese = Self(tag: "zh-Hans")

    private init(tag: String) { rawValue = tag }

    init?(rawValue: String) {
        guard rawValue == Self.system.rawValue || Self.supportedTags.contains(rawValue) else { return nil }
        self.init(tag: rawValue)
    }

    static var allCases: [Self] { [.system] + supportedTags.map(Self.init(tag:)) }

    private static let supportedTags: [String] = {
        var tags = [english.rawValue, simplifiedChinese.rawValue]
        // The catalog compiler writes one Localizable.strings file per translated language.
        // Enable bundled languages without requiring another enum case or settings migration.
        for tag in Bundle.main.localizations.sorted() where !tags.contains(tag) && tag != "Base" && tag != system.rawValue {
            if Bundle.main.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil,
                               localization: tag) != nil {
                tags.append(tag)
            }
        }
        return tags
    }()

    var locale: Locale {
        if self != .system { return Locale(identifier: rawValue) }
        let systemDomain = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let preferences = systemDomain?["AppleLanguages"] as? [String] ?? Locale.preferredLanguages
        return Locale(identifier: Self.matchSystemLanguage(preferences))
    }

    static func matchSystemLanguage(_ preferences: [String]) -> String {
        Bundle.preferredLocalizations(from: supportedTags, forPreferences: preferences).first ?? english.rawValue
    }
}

enum WorkbenchLocalization {
    private static let cachedLanguage = "com.fastshell.workbench.language"

    /// The JSON settings store is authoritative. Cache the choice for model strings away from
    /// the main actor and for bundle/system UI that reads AppleLanguages at process start.
    static func publish(_ language: WorkbenchLanguage, to defaults: UserDefaults = .standard) {
        let previous = defaults.string(forKey: cachedLanguage)
        if language == .system {
            if previous != nil { defaults.removeObject(forKey: "AppleLanguages") }
            defaults.removeObject(forKey: cachedLanguage)
        } else {
            defaults.set(language.rawValue, forKey: cachedLanguage)
            defaults.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    /// Pass catalog literals for model/AppKit text and SwiftUI APIs that require a String.
    /// Keep profile names, server text, JSON keys and persisted identifiers verbatim.
    static func string(_ resource: LocalizedStringResource, language: WorkbenchLanguage? = nil) -> String {
        let selection = language ?? UserDefaults.standard.string(forKey: cachedLanguage).flatMap(WorkbenchLanguage.init(rawValue:)) ?? .system
        return string(resource, locale: selection.locale)
    }

    static func string(_ resource: LocalizedStringResource, locale: Locale) -> String {
        var localized = resource
        localized.locale = locale
        return String(localized: localized)
    }
}
