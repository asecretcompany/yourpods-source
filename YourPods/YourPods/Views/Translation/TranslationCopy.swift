import Foundation

/// The words of the episode page's Translate bar and of Settings › Translation, through the string catalog. Every member is one
/// `String(localized:)`, so a helper that returns one may feed an accessibility modifier
/// (`LocalizationAccessibilityGuardTests.approvedProducers`, which approves the members the bar and the Settings section pass there
/// by name). Where the web has the string its `en/translation.ts` wording is used, in
/// all five languages; the rest follows the app's translation glossary. Nothing here names the engine that does the translating.
enum TranslationCopy {

    /// The Translate button under an episode's title.
    static var translate: String {
        String(localized: "translation.translate", defaultValue: "Translate",
               comment: "Button on an episode page: translates the episode's title, show notes, chapters and Ultra text on this device. A short verb, a button label.")
    }

    /// The Translate button's VoiceOver hint. `language` is a language name (`languageName(_:)`).
    static func translateHint(_ language: String) -> String {
        String(localized: "translation.translate.hint", defaultValue: "Translates this episode's text into \(language) on this device.",
               comment: "VoiceOver hint for the Translate button. Argument 1 is the name of the language it translates into, e.g. Dutch. 'This device' means the iPhone, iPad or Mac in the listener's hand.")
    }

    /// The caption beside translated text.
    static var label: String {
        String(localized: "translation.label", defaultValue: "Translated on your device",
               comment: "Caption beside text that was translated on the listener's own iPhone, iPad or Mac, shown under the episode title.")
    }

    /// The button that shows the original text.
    static var showOriginal: String {
        String(localized: "translation.showOriginal", defaultValue: "Show original",
               comment: "Button on a translated episode page: shows the publisher's original text instead of the translation.")
    }

    /// The button that shows the translation again.
    static var showTranslation: String {
        String(localized: "translation.showTranslation", defaultValue: "Show translation",
               comment: "Button on a translated episode page that is showing the original: shows the translation again.")
    }

    /// The caption on a translation made from text that has changed since.
    static var outOfDate: String {
        String(localized: "translation.outOfDate", defaultValue: "May be out of date",
               comment: "Caption on a translation: the episode's text changed after it was translated, so the translation may no longer match. Soft wording; the translation stays visible.")
    }

    /// The menu item and button that translate again.
    static var translateAgain: String {
        String(localized: "translation.translateAgain", defaultValue: "Translate again",
               comment: "Menu item and button: translates the episode's text again and replaces the saved translation.")
    }

    /// The progress line while a language is downloaded. `language` is a language name.
    static func downloading(_ language: String) -> String {
        String(localized: "translation.downloading", defaultValue: "Downloading \(language)…",
               comment: "Progress line while a language is downloaded for translating on this device. Argument 1 is the name of the language, e.g. Dutch. The ellipsis means it is in progress.")
    }

    /// The progress line while the text is translated.
    static var translating: String {
        String(localized: "translation.translating", defaultValue: "Translating…",
               comment: "Progress line while an episode's text is being translated on this device. The ellipsis means it is in progress.")
    }

    /// This device cannot translate between the two languages.
    static var unavailable: String {
        String(localized: "translation.unavailable", defaultValue: "Not available for this pair.",
               comment: "Shown when this device cannot translate between the episode's language and the chosen language. 'Pair' means the two languages.")
    }

    /// A translation did not finish.
    static var failed: String {
        String(localized: "translation.failed", defaultValue: "That didn't work. Try again.",
               comment: "Shown when translating an episode failed. The second sentence invites the listener to try again.")
    }

    /// The menu item that deletes the saved translation.
    static var remove: String {
        String(localized: "translation.remove", defaultValue: "Remove translation",
               comment: "Menu item (destructive): deletes the saved translation on this device and, with YourPods Pro, on the listener's other devices.")
    }

    /// The VoiceOver name and Mac tooltip of the translation menu.
    static var options: String {
        String(localized: "translation.options", defaultValue: "Translation options",
               comment: "VoiceOver name and Mac tooltip of the small menu beside a translation that holds Translate again and Remove translation. Not drawn: the menu shows an icon.")
    }

    /// The VoiceOver announcement when a translation finishes. `language` is a language name.
    static func done(_ language: String) -> String {
        String(localized: "translation.done", defaultValue: "Translated into \(language).",
               comment: "Spoken by VoiceOver when a translation finishes. Argument 1 is the name of the language it was translated into, e.g. Dutch.")
    }

    /// Shown at the account's translation limit (the sync contract client rule 2, verbatim): how to make room.
    static var syncLimit: String {
        String(localized: "translation.sync.limit", defaultValue: "Remove a translation you no longer need to sync new ones",
               comment: "Shown under a translation that the YourPods Pro server could not keep because the account holds too many translations. Tells the listener how to make room: remove one they no longer need. 'Sync' is the app's word for keeping devices in step.")
    }

    // MARK: - Settings › Translation

    /// The label of the Settings picker for the language Translate makes.
    static var translateInto: String {
        String(localized: "translation.settings.into", defaultValue: "Translate into",
               comment: "Settings label of the picker for the language Translate makes; the chosen language, e.g. Dutch, is shown beside it. A short label for a row, not a button.")
    }

    /// The Settings picker's VoiceOver hint.
    static var translateIntoHint: String {
        String(localized: "translation.settings.into.hint", defaultValue: "The language episodes are translated into.",
               comment: "VoiceOver hint for the 'Translate into' picker in Settings. Spoken, so a complete sentence.")
    }

    /// The label of the Always translate switch.
    static var alwaysTranslate: String {
        String(localized: "translation.settings.always", defaultValue: "Always translate",
               comment: "Settings label of a switch: when on, an episode's text is translated as soon as the listener opens the episode. A short label for a row, not a button.")
    }

    /// The Always translate switch's VoiceOver hint.
    static var alwaysTranslateHint: String {
        String(localized: "translation.settings.always.hint", defaultValue: "Translates an episode's text when you open it, if the language is already on this device.",
               comment: "VoiceOver hint for the 'Always translate' switch in Settings. Spoken, so a complete sentence. 'The language is already on this device' means its translation language pack is already downloaded.")
    }

    /// The footer under the Translation settings.
    static var settingsFooter: String {
        String(localized: "translation.settings.footer", defaultValue: "Translations are made on this device. With YourPods Pro they follow you to your other devices.",
               comment: "Footer under the Translation settings. YourPods Pro is a product name. Never say YourPods Sync here: it does not sync translations.")
    }

    /// A language's name in the listener's language, spelled as Foundation spells it ("Dutch", "néerlandais"), or the tag itself when
    /// the system has no name for it. Every call site sets it inside a sentence, so it is not capitalized here; a caller that
    /// shows it alone (a picker row) capitalizes at its own site. A system string from `Locale`, not the catalog, so it is never
    /// passed to an accessibility modifier directly.
    static func languageName(_ tag: String, locale: Locale = .current) -> String {
        locale.localizedString(forLanguageCode: tag) ?? tag
    }

    // MARK: - Privacy disclosure

    /// The data-transparency row's title. A `String(localized:)` with a stable key because `DataTransparencyView.dataRow` draws a
    /// `String` verbatim: a bare literal would have no catalog entry and ship in English in every language.
    static var privacyLabel: String {
        String(localized: "translation.privacy.label", defaultValue: "Translations you make",
               comment: "Data-transparency row title: the translations the listener makes on their own iPhone, iPad or Mac (the translated text of episodes), which YourPods Pro keeps in step across their devices.")
    }

    /// The data-transparency row's detail. Its closing sentence ("Synced for Pro users only.") must stay: it is what keeps the row from
    /// reading as free-tier collection. Never say YourPods Sync here.
    static var privacyDetail: String {
        String(localized: "translation.privacy.detail", defaultValue: "The text your devices translate, with the podcast's feed address and the episode's identifier, so it shows on your other devices. Synced for Pro users only.",
               comment: "Data-transparency row detail under 'Translations you make': what is stored when a translation syncs for a YourPods Pro account. Besides the translated text, the app sends the web address of the podcast's feed and the episode's identifier, so the translation shows on the listener's other devices. Must keep the closing sentence 'Synced for Pro users only.' (the Annotations row's wording): never attribute it to the free YourPods Sync tier. 'It' is the translated text.")
    }
}
