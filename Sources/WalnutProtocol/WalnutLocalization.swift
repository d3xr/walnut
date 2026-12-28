// SPDX-License-Identifier: MIT
import Foundation

/// Keeps the localization key independent of runtime values, including pump data.
public struct WalnutLocalizedString: ExpressibleByStringLiteral, ExpressibleByStringInterpolation {
    public let key: String
    public let arguments: [String]
    public init(stringLiteral value: String) { key = value; arguments = [] }
    public init(stringInterpolation: StringInterpolation) {
        key = stringInterpolation.key; arguments = stringInterpolation.arguments
    }
    public struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var arguments: [String] = []
        public init(literalCapacity: Int, interpolationCount: Int) { arguments.reserveCapacity(interpolationCount) }
        public mutating func appendLiteral(_ literal: String) { key += literal }
        public mutating func appendInterpolation<T>(_ value: T) { key += "%@"; arguments.append(String(describing: value)) }
    }
}

public enum WalnutLocalization {
    public static var language: String {
        // Use the actual localization selected for the host Trio app, including
        // iOS per-app language overrides and test AppleLanguages overrides.
        let prefs = UserDefaults.standard.stringArray(forKey: "AppleLanguages")
        let preferred = prefs.flatMap { Bundle.preferredLocalizations(from: ["en", "ru"], forPreferences: $0).first }
        let selected = preferred ?? Bundle.main.preferredLocalizations.first ?? "en"
        return selected.lowercased().hasPrefix("ru") ? "ru" : "en"
    }
    public static func text(_ value: WalnutLocalizedString, language: String? = nil) -> String {
        let language = language ?? self.language
        let path = Bundle.module.path(forResource: language, ofType: "lproj")
        let bundle = path.flatMap(Bundle.init(path:)) ?? Bundle.module
        let format = bundle.localizedString(forKey: value.key, value: value.key, table: "Localizable")
        guard !value.arguments.isEmpty else { return format }
        return String(format: format, locale: Locale(identifier: language), arguments: value.arguments)
    }
}

public func WalnutLocalized(_ value: WalnutLocalizedString) -> String { WalnutLocalization.text(value) }
