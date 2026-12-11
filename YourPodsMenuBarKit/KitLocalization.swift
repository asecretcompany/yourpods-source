import Foundation

private final class LocalizationAnchor {}

/// Every lookup resolves against the framework, including dynamic format keys.
nonisolated enum KitLocalization {
    static let bundle = Bundle(for: LocalizationAnchor.self)

    static func text(_ key: String) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: bundle, comment: "")
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
}
