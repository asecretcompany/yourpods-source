import Foundation

enum MacSpeechLocalePolicy {
    /// Resolve only the feed's language against supported Speech locales.
    static func locale(feedLanguage: String?, supported: [Locale]) -> Locale? {
        guard let identifier = feedLanguage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !identifier.isEmpty else { return nil }
        let requested = Locale(identifier: identifier.replacingOccurrences(of: "_", with: "-"))
        if let exact = supported.first(where: {
            $0.identifier.replacingOccurrences(of: "_", with: "-").lowercased() == requested.identifier.lowercased()
        }) { return exact }
        guard let language = requested.language.languageCode else { return nil }
        return supported.first {
            $0.language.languageCode == language && $0.language.script == requested.language.script
        }
    }
}
