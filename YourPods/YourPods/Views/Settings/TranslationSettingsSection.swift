import SwiftUI

/// The rules behind Settings › Translation.
enum TranslationSettings {

    /// The picker's selection. It reads the language Translate makes (the listener's pick when it is one of the six, else the device's
    /// language) and writes only when the listener picks: a read never stores anything, and a value another client wrote (`nl-NL`,
    /// or a tag the apps do not offer) stays as it is until the listener picks. Any write is a pick, so `translateTargetLanguage` is
    /// pushed from then on (S1, `SettingsManager.omittedUntilPicked`).
    @MainActor
    static func targetBinding(_ settings: SettingsManager) -> Binding<String> {
        Binding(
            get: { TranslationLanguage.target(chosen: settings.translateTargetLanguageRaw) },
            set: { settings.translateTargetLanguageRaw = $0 }
        )
    }

    /// `text` with only its first character uppercased, in `locale`; every later character is left as it is. For a name that stands
    /// alone (a picker row), where `TranslationCopy.languageName` is Foundation's mid-sentence form ("néerlandais"). Never
    /// `capitalized`: it would also capitalize every later word ("Swiss German" is right, "Español De México" is not).
    static func firstCharacterUppercased(_ text: String, locale: Locale = .current) -> String {
        text.first.map { String($0).uppercased(with: locale) + text.dropFirst() } ?? text
    }

    /// A picker row: the language's name in the listener's language, first letter uppercased.
    static func rowTitle(_ tag: String, locale: Locale = .current) -> String {
        firstCharacterUppercased(TranslationCopy.languageName(tag, locale: locale), locale: locale)
    }
}

/// Settings › Translation: the language Translate makes, and Always translate. Free on every account, so nothing here reads a tier. The
/// two controls are the only writers of the two synced keys on this device; a read never writes.
struct TranslationSettingsSection: View {
    @Environment(SettingsManager.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Section {
            Picker(TranslationCopy.translateInto, selection: TranslationSettings.targetBinding(settings)) {
                ForEach(TranslationLanguage.offered, id: \.self) { tag in
                    Text(TranslationSettings.rowTitle(tag)).tag(tag)
                }
            }
            .accessibilityHint(TranslationCopy.translateIntoHint)

            Toggle(TranslationCopy.alwaysTranslate, isOn: $settings.translateAuto)
                .accessibilityHint(TranslationCopy.alwaysTranslateHint)
        } header: {
            Label(SettingsPane.translation.title, systemImage: "translate")
        } footer: {
            Text(TranslationCopy.settingsFooter)
        }
    }
}
