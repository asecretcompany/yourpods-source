import Foundation
import OSLog

/// Finds this class's bundle, the app's, the way `TrackingURLStripperBundleToken` does.
final class AnnouncementSnapshotBundleToken {}

/// The What's New file bundled in the build: resource `whats-new.snapshot.<code>.json`, where
/// the code is the app's language folded to one of en, de, fr, it, es, nl. A missing or undecodable file falls back to English, then
/// to none. No snapshot ships until its release text is approved; with none the card shows only what a fetch brings.
enum AnnouncementSnapshot {
    private static let log = Logger(subsystem: "com.yourpods", category: "announcements")

    /// The languages a snapshot may be bundled in.
    static let languages: Set<String> = ["en", "de", "fr", "it", "es", "nl"]

    /// The snapshot for the app localization `localization` (e.g. `de-AT`, folded by `TranslationDisclosurePolicy.languageCode(of:)`),
    /// read through `resource`, which returns the bytes of a resource name without its extension, or nil. Returns the first file that
    /// decodes as a usable What's New file: the language's own, then English. Nil, logged, when neither does.
    static func data(forLanguage localization: String, resource: (_ name: String) -> Data?) -> Data? {
        let folded = TranslationDisclosurePolicy.languageCode(of: localization)
        let code = languages.contains(folded) ? folded : "en"
        for candidate in code == "en" ? ["en"] : [code, "en"] {
            if let data = resource("whats-new.snapshot.\(candidate)"), WhatsNewFile.decode(data) != nil { return data }
        }
        log.notice("⟦ANNOUNCE⟧ no usable What's New snapshot in the build for \(code, privacy: .public)")
        return nil
    }

    /// The snapshot for `localization` from `bundle`'s resources.
    static func data(forLanguage localization: String, in bundle: Bundle) -> Data? {
        data(forLanguage: localization) { name in
            bundle.url(forResource: name, withExtension: "json").flatMap { try? Data(contentsOf: $0) }
        }
    }

    /// The snapshot from the app bundle for a site language segment (nil for English), the store's key for the app's language
    /// (`AnnouncementRequests.appLanguageCode`, which is `TranslationDisclosurePolicy.resolvedLocalization()`).
    static func appSnapshot(forSegment segment: String?) -> Data? {
        data(forLanguage: AnnouncementRequests.language(ofSegment: segment), in: Bundle(for: AnnouncementSnapshotBundleToken.self))
    }
}
