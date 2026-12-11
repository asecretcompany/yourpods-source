import Foundation

extension EpisodeNoteWording {

    /// The languages the note's wording ships in. A UI language outside this list writes English.
    static let noteLanguages = ["en", "de", "es", "fr", "it", "nl"]

    /// The note language for a locale: its language when the wording ships in it, else English.
    static func noteLanguage(for locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? "en"
        return noteLanguages.contains(code) ? code : "en"
    }

    /// The wording in the app's UI language.
    ///
    /// The default is the language the app actually resolved (`TranslationDisclosurePolicy.resolvedLocalization`),
    /// the same source the translation disclosure uses, not the user's region settings.
    static func current(locale: Locale = Locale(identifier: TranslationDisclosurePolicy.resolvedLocalization())) -> EpisodeNoteWording {
        forLanguage(noteLanguage(for: locale))
    }

    /// The wording in one language, read from that language's `.lproj` inside `bundle`.
    ///
    /// `String(localized:locale:)` formats numbers and dates in a locale but does not choose the language of the
    /// string, so the lookup goes through the language's own bundle, as `MacBundleLocalizationTests` does. A
    /// bundle without that `.lproj`, or a key missing from it, falls back to the English `defaultValue`.
    static func forLanguage(_ language: String, bundle: Bundle = .main) -> EpisodeNoteWording {
        let code = noteLanguages.contains(language) ? language : "en"
        let table = bundle.path(forResource: code, ofType: "lproj").flatMap { Bundle(path: $0) } ?? bundle
        let names = Locale(identifier: code)
        return EpisodeNoteWording(
            myNotes: String(localized: "export.note.myNotes", defaultValue: "My notes", bundle: table,
                comment: "Exported note: heading for the listener's own notes"),
            summary: String(localized: "export.note.summary", defaultValue: "Summary", bundle: table,
                comment: "Exported note: heading for the AI summary"),
            keyPoints: String(localized: "export.note.keyPoints", defaultValue: "Key points", bundle: table,
                comment: "Exported note: label above the key points"),
            topics: String(localized: "export.note.topics", defaultValue: "Topics", bundle: table,
                comment: "Exported note: heading for the topics"),
            moments: String(localized: "export.note.moments", defaultValue: "Moments", bundle: table,
                comment: "Exported note: heading for the best moments"),
            chapters: String(localized: "export.note.chapters", defaultValue: "Chapters", bundle: table,
                comment: "Exported note: heading for the chapters"),
            showNotes: String(localized: "export.note.showNotes", defaultValue: "Show notes", bundle: table,
                comment: "Exported note: heading for the episode description"),
            transcript: String(localized: "export.note.transcript", defaultValue: "Transcript", bundle: table,
                comment: "Exported note: heading for the transcript"),
            openIn: String(localized: "export.note.openIn", defaultValue: "Open in YourPods", bundle: table,
                comment: "Exported note: link text that opens the episode in YourPods"),
            aiNote: String(localized: "export.note.aiNote", defaultValue: "Made by YourPods Ultra with AI, not reviewed. Times can drift where ads are inserted.", bundle: table,
                comment: "Exported note: callout saying the AI sections are unreviewed"),
            sourcePublisher: String(localized: "export.note.sourcePublisher", defaultValue: "Source: publisher", bundle: table,
                comment: "Exported note: transcript source line, from the publisher"),
            sourceDevice: String(localized: "export.note.sourceDevice", defaultValue: "Source: transcribed on device", bundle: table,
                comment: "Exported note: transcript source line, made on this device"),
            sourceUltra: String(localized: "export.note.sourceUltra", defaultValue: "Source: YourPods Ultra", bundle: table,
                comment: "Exported note: transcript source line, from YourPods Ultra"),
            languageName: { names.localizedString(forLanguageCode: $0) ?? $0 })
    }
}
