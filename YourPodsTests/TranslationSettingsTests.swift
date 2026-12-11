import XCTest
import SwiftUI
@testable import YourPods

/// Settings › Translation: the pane, the target binding, the picker's row names and the six
/// strings. The section's two controls write the two synced keys (`translateTargetLanguage`, `translateAuto`); a read never does.
@MainActor
final class TranslationSettingsTests: XCTestCase {

    private static let section = "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift"

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "TranslationSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func repoFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func squeezed(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
    }

    // MARK: - The binding

    func test_targetBinding_readsTheDefault_andWritesOnlyOnAPick() throws {
        let defaults = try isolatedDefaults()
        let settings = SettingsManager(defaults: defaults)
        let binding = TranslationSettings.targetBinding(settings)
        XCTAssertEqual(binding.wrappedValue, TranslationLanguage.deviceDefault())
        XCTAssertNil(defaults.object(forKey: "translateTargetLanguage"), "reading never writes")
        settings.translateTargetLanguageRaw = "nl-NL"                       // written by another client
        XCTAssertEqual(binding.wrappedValue, "nl", "a stored value is a pick, shown as its bare tag")
        XCTAssertEqual(settings.translateTargetLanguageRaw, "nl-NL", "and never rewritten by a read")
        binding.wrappedValue = "it"
        XCTAssertEqual(settings.translateTargetLanguageRaw, "it")
    }

    /// A target the apps do not offer, or one the web's prompt wrote, reads as the device's language, and the stored value stays.
    func test_targetBinding_aStoredValueTheAppsDoNotOffer_showsTheDeviceDefault_andIsNeverRewritten() throws {
        let rows: [(stored: String, shown: String)] = [
            ("ja", TranslationLanguage.deviceDefault()), ("de-DE", "de"), ("ES_mx", "es"), (" FR ", "fr"),
            ("123", TranslationLanguage.deviceDefault()), ("", TranslationLanguage.deviceDefault()),
        ]
        for row in rows {
            let defaults = try isolatedDefaults()
            let settings = SettingsManager(defaults: defaults)
            settings.translateTargetLanguageRaw = row.stored
            XCTAssertEqual(TranslationSettings.targetBinding(settings).wrappedValue, row.shown, "stored \(row.stored.debugDescription)")
            XCTAssertEqual(settings.translateTargetLanguageRaw, row.stored, "stored \(row.stored.debugDescription) is not rewritten by a read")
        }
    }

    /// Every language the picker offers can be picked, and a pick of the language already shown is still a pick (it is stored).
    func test_targetBinding_everyOfferedLanguage_isStoredAsPicked() throws {
        for tag in TranslationLanguage.offered {
            let defaults = try isolatedDefaults()
            let settings = SettingsManager(defaults: defaults)
            let binding = TranslationSettings.targetBinding(settings)
            binding.wrappedValue = tag
            XCTAssertEqual(settings.translateTargetLanguageRaw, tag, tag)
            XCTAssertEqual(binding.wrappedValue, tag, tag)
            XCTAssertNil(defaults.object(forKey: "translateAuto"), "picking a language never touches Always translate (\(tag))")
        }
    }

    // MARK: - The pane

    func test_translationPane_showsOnlyItsOwnSection_onBothPlatforms_andIsNeverFilteredOut() {
        for onMac in [false, true] {
            for pane in SettingsPane.allCases {
                XCTAssertEqual(pane.shows(.translation, onMac: onMac), pane == .translation || pane == .all, "\(pane) mac=\(onMac)")
            }
        }
        for ultra in [false, true] {
            XCTAssertTrue(SettingsPane.visiblePhoneCategories(ultraEnabled: ultra).contains(.translation))
            for provider in [false, true] {
                XCTAssertTrue(SettingsPane.visibleMacTabs(transcriptProviderAvailable: provider, ultraEnabled: ultra).contains(.translation))
            }
        }
    }

    func test_translationPane_isNamedAndPictured() {
        XCTAssertEqual(SettingsPane.translation.rawValue, "translation")
        XCTAssertEqual(SettingsPane.translation.title, "Translation")
        XCTAssertEqual(SettingsPane.translation.systemImage, "translate")
    }

    func test_settingsView_drawsTheSection_behindItsPaneGate_withNoTierGate() throws {
        let view = try repoFile("YourPods/YourPods/Views/SettingsView.swift")
        let compact = squeezed(view)
        XCTAssertTrue(compact.contains("ifpane.shows(.translation){TranslationSettingsSection()}"), "free on every account; only the pane gates it")
        let gate = try XCTUnwrap(compact.range(of: "ifpane.shows(.translation){"))
        let about = try XCTUnwrap(compact.range(of: "ifpane.shows(.about){"))
        XCTAssertLessThan(gate.lowerBound, about.lowerBound, "just before About")
    }

    // MARK: - The section

    func test_section_hasThePickerAndTheSwitch_eachWithItsHint_andNoTierGate() throws {
        let source = try repoFile(Self.section)
        let compact = squeezed(source)
        for needle in [
            "@Environment(SettingsManager.self)privatevarsettings",
            "@Bindablevarsettings=settings",
            "Picker(TranslationCopy.translateInto,selection:TranslationSettings.targetBinding(settings))",
            "ForEach(TranslationLanguage.offered,id:\\.self)",
            ".tag(tag)",
            ".accessibilityHint(TranslationCopy.translateIntoHint)",
            "Toggle(TranslationCopy.alwaysTranslate,isOn:$settings.translateAuto)",
            ".accessibilityHint(TranslationCopy.alwaysTranslateHint)",
            "Label(SettingsPane.translation.title,systemImage:\"translate\")",
            "Text(TranslationCopy.settingsFooter)",
            "Text(TranslationSettings.rowTitle(tag))",
        ] {
            XCTAssertTrue(compact.contains(needle), "the section no longer contains `\(needle)`")
        }
        // Translate is free: the section never reads a tier, the Ultra flag or an entitlement.
        for tier in ["SubscriptionManager", "EntitlementStore", "isPro", "ultraStore", "UltraStore", "isEnabled"] {
            XCTAssertFalse(source.contains(tier), "Translate is free on every account: the section must not read `\(tier)`")
        }
        // The picker capitalizes the first character only, at its own site.
        for word in [".capitalized", ".localizedCapitalized", "capitalized("] {
            XCTAssertFalse(source.contains(word), "`\(word)` would capitalize every word of a language name")
        }
    }

    // MARK: - The picker's row names

    /// `TranslationCopy.languageName` is Foundation's form, lower case where the language lowers it ("néerlandais"): right inside a
    /// sentence, wrong for a picker row. The row uppercases the first character in the listener's locale and leaves the rest alone.
    func test_firstCharacterUppercased_changesOnlyTheFirstCharacter_inTheGivenLocale() {
        let rows: [(text: String, locale: String, expected: String)] = [
            ("néerlandais", "fr", "Néerlandais"),
            ("Dutch", "en", "Dutch"),
            ("swiss german", "en", "Swiss german"),                    // later words are left as they are
            ("español de méxico", "es", "Español de méxico"),
            ("chinese (simplified)", "en", "Chinese (simplified)"),
            ("éé", "fr", "Éé"),
            ("ingilizce", "tr", "İngilizce"),                          // the locale decides the case mapping
            ("ingilizce", "en", "Ingilizce"),
            ("", "en", ""),
            ("x", "en", "X"),
        ]
        for row in rows {
            XCTAssertEqual(TranslationSettings.firstCharacterUppercased(row.text, locale: Locale(identifier: row.locale)), row.expected,
                           "\(row.text.debugDescription) in \(row.locale)")
        }
    }

    func test_rowTitle_isTheLanguageNameInTheListenersLanguage_withItsFirstLetterUppercased() {
        let fr = Locale(identifier: "fr")
        XCTAssertEqual(TranslationLanguage.offered.map { TranslationSettings.rowTitle($0, locale: fr) },
                       ["Anglais", "Allemand", "Français", "Italien", "Espagnol", "Néerlandais"])
        XCTAssertEqual(TranslationSettings.rowTitle("nl", locale: Locale(identifier: "en")), "Dutch")
        XCTAssertEqual(TranslationSettings.rowTitle("nl", locale: Locale(identifier: "de")), "Niederländisch")
        XCTAssertEqual(TranslationSettings.rowTitle("en", locale: Locale(identifier: "es")), "Inglés")
        for locale in ["en", "de", "es", "fr", "it", "nl"].map({ Locale(identifier: $0) }) {
            let titles = TranslationLanguage.offered.map { TranslationSettings.rowTitle($0, locale: locale) }
            XCTAssertEqual(Set(titles).count, 6, "six distinct rows in \(locale.identifier)")
            for title in titles {
                XCTAssertEqual(title.first.map { String($0) }, title.first.map { String($0).uppercased(with: locale) }, "\(title) in \(locale.identifier)")
            }
        }
    }

    // MARK: - The six strings

    private static let keys: [String: String] = [
        "settings.pane.translation": "Translation",
        "translation.settings.into": "Translate into",
        "translation.settings.into.hint": "The language episodes are translated into.",
        "translation.settings.always": "Always translate",
        "translation.settings.always.hint": "Translates an episode's text when you open it, if the language is already on this device.",
        "translation.settings.footer": "Translations are made on this device. With YourPods Pro they follow you to your other devices.",
    ]

    /// The web's Settings › Translation wording (the web's `settings.heading/target/auto`), kept for the three
    /// labels. They name a row and a switch, not an action button, so the button-mood rule for translations does not apply: the catalog's own Dutch row and switch labels are infinitives ("Altijd vragen", "Notities automatisch
    /// synchroniseren"), its Italian ones imperatives ("Chiedi sempre"), its German, Spanish and French ones infinitives.
    private static let webLabels: [String: [String: String]] = [
        "settings.pane.translation": ["de": "Übersetzung", "es": "Traducción", "fr": "Traduction", "it": "Traduzione", "nl": "Vertaling"],
        "translation.settings.into": ["de": "Übersetzen in", "es": "Traducir a", "fr": "Traduire en", "it": "Traduci in", "nl": "Vertalen naar"],
        "translation.settings.always": ["de": "Immer übersetzen", "es": "Traducir siempre", "fr": "Toujours traduire", "it": "Traduci sempre", "nl": "Altijd vertalen"],
    ]

    func test_theSixKeys_areUsedOnce_translatedIntoAllFiveLanguages_andReadRight() throws {
        let copy = try repoFile("YourPods/YourPods/Views/Translation/TranslationCopy.swift")
        let used = copy.matches(of: /String\(localized: "(translation\.settings\.[A-Za-z.]+)"/).map { String($0.1) }
        XCTAssertEqual(used.sorted(), Self.keys.keys.filter { $0.hasPrefix("translation.settings.") }.sorted(),
                       "TranslationCopy has one String(localized:) per settings key")
        let pane = try repoFile("YourPods/YourPods/Views/Settings/SettingsPane.swift")
        XCTAssertEqual(pane.matches(of: /String\(localized: "settings\.pane\.translation"/).count, 1, "the pane's title is one String(localized:)")

        let data = try XCTUnwrap(try repoFile("YourPods/YourPods/Localizable.xcstrings").data(using: .utf8))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        func value(_ key: String, _ language: String) -> String? {
            let locs = strings[key]?["localizations"] as? [String: [String: Any]]
            return (locs?[language]?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        func comment(_ key: String) -> String { strings[key]?["comment"] as? String ?? "" }

        for (key, english) in Self.keys.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(value(key, "en"), english, "\(key): English")
            XCTAssertFalse(comment(key).isEmpty, "\(key): a comment for the translator")
            for language in ["de", "es", "fr", "it", "nl"] {
                let text = value(key, language)
                XCTAssertFalse((text ?? "").isEmpty, "\(key) in \(language)")
                XCTAssertNil((text ?? "").firstMatch(of: /%/), "\(key) in \(language): no format specifiers in these strings")
                if language == "de" {
                    XCTAssertNil((text ?? "").firstMatch(of: /Episode/), "\(key): German says Folge, never Episode")
                    XCTAssertNil((text ?? "").firstMatch(of: /\b(Sie|Ihr|Ihre|Ihnen|Ihren)\b/), "\(key): German is du")
                }
                if language == "fr" {
                    XCTAssertNil((text ?? "").firstMatch(of: /\b(tu|ton|ta|tes|toi|te)\b|\bt[’']/), "\(key): French is vous, never tu")
                }
                if language == "nl" {
                    XCTAssertNil((text ?? "").firstMatch(of: /\b(u|uw)\b/), "\(key): Dutch is je")
                }
                if language == "es" {
                    XCTAssertNil((text ?? "").firstMatch(of: /\busted(es)?\b/), "\(key): Spanish is tú")
                }
            }
        }
        for (key, byLanguage) in Self.webLabels {
            for (language, expected) in byLanguage { XCTAssertEqual(value(key, language), expected, "\(key) in \(language)") }
        }
        // The footer names the product that syncs translations, and it is not YourPods Sync.
        let footer = "translation.settings.footer"
        XCTAssertTrue(comment(footer).contains("Never say YourPods Sync"), "the comment warns the translator off YourPods Sync")
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            let text = value(footer, language) ?? ""
            XCTAssertTrue(text.contains("YourPods Pro"), "\(footer) in \(language) names YourPods Pro")
            XCTAssertFalse(text.contains("Sync"), "\(footer) in \(language) never says Sync")
        }
        // The picker hint says nothing about other devices: it is spoken on every tier, and only YourPods Pro syncs the pick.
        let intoHint = [
            "de": "Die Sprache, in die Folgen übersetzt werden.", "es": "El idioma al que se traducen los episodios.",
            "fr": "La langue dans laquelle les épisodes sont traduits.", "it": "La lingua in cui vengono tradotti gli episodi.",
            "nl": "De taal waarin afleveringen worden vertaald.",
        ]
        for (language, expected) in intoHint { XCTAssertEqual(value("translation.settings.into.hint", language), expected, "into.hint in \(language)") }
        // French addresses the listener as vous in the two sentences that address them.
        for key in ["translation.settings.always.hint", footer] {
            let text = value(key, "fr") ?? ""
            XCTAssertNotNil(text.firstMatch(of: /\b(vous|vos|votre)\b/), "\(key) in French addresses the listener as vous: \(text)")
        }
    }
}
