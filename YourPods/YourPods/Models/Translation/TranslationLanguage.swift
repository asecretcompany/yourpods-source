import Foundation

/// The six languages translation is offered in, and how a stored or synced value becomes one of them.
enum TranslationLanguage {
    /// The picker order.
    static let offered: [String] = ["en", "de", "fr", "it", "es", "nl"]

    /// The bare language subtag of a BCP 47-ish tag, lower-cased: `en-US`, `en_us` and ` EN ` all read `en`.
    /// Nil when the first part is not 2 or 3 ASCII letters.
    static func bareTag(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "-" || $0 == "_" }).first else {
            return nil
        }
        let tag = first.lowercased()
        guard (2...3).contains(tag.count), tag.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return tag
    }

    /// The first of the device's preferred languages that is offered, else English.
    static func deviceDefault(preferred: [String] = Locale.preferredLanguages) -> String {
        preferred.lazy.compactMap { bareTag($0) }.first { offered.contains($0) } ?? "en"
    }

    /// The listener's chosen language when it is one of the six, else the device default.
    static func target(chosen: String?, preferred: [String] = Locale.preferredLanguages) -> String {
        if let tag = bareTag(chosen), offered.contains(tag) { return tag }
        return deviceDefault(preferred: preferred)
    }
}
