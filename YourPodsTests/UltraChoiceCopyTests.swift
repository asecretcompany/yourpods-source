import XCTest
@testable import YourPods

/// The words of "Ultra beside your own sync": every key is in the app catalog with an English value and a
/// translated unit in each of the five shipped languages, every `%@` survives, the English keeps the public-language rules, and the Swift
/// members carry the catalogued keys, English and translator comments.
///
/// `LocalizedKeyCatalogGuardTests` scans only `String(localized:)` call sites and `UltraCopyGuardTests` only the `ultra.` prefix, so neither
/// sees these `LocalizedStringResource` members or their `ultraChoice.` / `ultraOnly.` / `ultraAccount.` / `ultraProfile.` / `ultraPlan.` /
/// `privacy.ultraOnly.` keys: this class is what holds them.
final class UltraChoiceCopyTests: XCTestCase {

    private static let shippedLocales = ["de", "es", "fr", "it", "nl"]

    /// Every key of "The strings", with its English and how many `%@` it carries (the listener's server host).
    private static let rows: [(key: String, english: String, hosts: Int)] = [
        ("ultraChoice.title", "How do you want to use YourPods?", 0),
        ("ultraChoice.keep.server", "Keep syncing with %@", 1),
        ("ultraChoice.keep.vault.iPhone", "Keep my library on this iPhone", 0),
        ("ultraChoice.keep.vault.iPad", "Keep my library on this iPad", 0),
        ("ultraChoice.keep.vault.mac", "Keep my library on this Mac", 0),
        ("ultraChoice.keep.detail", "Use YourPods for Ultra only. Only the episodes and podcasts you choose for Ultra are sent to YourPods.", 0),
        ("ultraChoice.move", "Move my library to YourPods", 0),
        ("ultraChoice.move.switchBack", "Switch back to YourPods sync", 0),
        ("ultraChoice.move.detail", "Your podcasts and listening history are copied to your YourPods account, and YourPods becomes your sync.", 0),
        ("ultraChoice.move.vaultWhy", "Recommended: your library is backed up and follows you to your other devices.", 0),
        ("ultraChoice.move.serverUntouched", "Nothing on %@ is changed or deleted.", 1),
        ("ultraChoice.whatThisMeans", "What this means", 0),
        ("ultraChoice.continue", "Continue", 0),
        ("ultraChoice.footer", "You can change this later in Settings.", 0),
        ("ultraChoice.needsUnlock", "Ultra does not include syncing with your own server. To keep syncing with %@, you need Sync Unlock.", 1),
        ("ultraChoice.unlockSync", "Get Sync Unlock", 0),
        ("ultraChoice.onlyMove", "Your sync at %@ already keeps your library with YourPods, so Ultra works once YourPods is your sync.", 1),
        ("ultraChoice.working", "Copying your library…", 0),
        ("ultraChoice.moveFailed", "Your library could not be copied, so nothing was changed. Try again, or keep your current sync.", 0),
        ("ultraChoice.moved.title", "YourPods is now your sync", 0),
        ("ultraChoice.moved.body", "This app no longer updates %@. To keep the two in step, connect it in YourPods on the web, under Settings.", 1),
        ("ultraChoice.selected", "Selected", 0),
        ("ultraChoice.notSelected", "Not selected", 0),
        ("ultraOnly.explain.title", "Ultra beside your own sync", 0),
        ("ultraOnly.explain.library.server", "Your library and your listening stay with %@.", 1),
        ("ultraOnly.explain.library.vault.iPhone", "Your library and your listening stay on this iPhone.", 0),
        ("ultraOnly.explain.library.vault.iPad", "Your library and your listening stay on this iPad.", 0),
        ("ultraOnly.explain.library.vault.mac", "Your library and your listening stay on this Mac.", 0),
        ("ultraOnly.explain.sent", "YourPods receives only the episodes you unlock and the podcasts you set to automatic.", 0),
        ("ultraOnly.explain.twoPlaces", "Ultra and your sync do not talk to each other, so you manage two things: your library where you always have, and your automatic podcasts here.", 0),
        ("ultraOnly.explain.removed", "If you remove a podcast in another app, turn off its automatic processing here. Otherwise it keeps using your allowance until this app next syncs.", 0),
        ("ultraOnly.explain.deviceOnly", "Clips in Up Next and your Ultra settings stay on this device.", 0),
        ("ultraOnly.explain.web", "Your YourPods account also works in the web player, which shows your Ultra episodes and automatic podcasts. It has no library there unless you add podcasts or connect your Nextcloud in its settings.", 0),
        ("ultraOnly.explain.pro", "Pro's sync features (Up Next, settings, groups and playlists) are part of your subscription. They start working if you move your library to YourPods.", 0),
        ("ultraOnly.note.server", "Ultra only: your library stays with %@.", 1),
        ("ultraOnly.note.vault.iPhone", "Ultra only: your library stays on this iPhone.", 0),
        ("ultraOnly.note.vault.iPad", "Ultra only: your library stays on this iPad.", 0),
        ("ultraOnly.note.vault.mac", "Ultra only: your library stays on this Mac.", 0),
        ("ultraOnly.note.learnMore", "Learn more", 0),
        ("ultraOnly.note.learnMore.accessibility", "Learn more about Ultra beside your own sync", 0),
        ("ultraOnly.follow.note", "Automatic processing continues until you turn it off here.", 0),
        ("ultraAccount.header", "YourPods Ultra account", 0),
        ("ultraAccount.status", "Used for Ultra only", 0),
        ("ultraAccount.signInAgain", "Sign in again to use Ultra", 0),
        ("ultraAccount.signInAgain.title", "Sign in again", 0),
        ("ultraAccount.signInAgain.wrongPassword", "That password did not work. Try again.", 0),
        ("ultraAccount.move", "Move my library to YourPods", 0),
        ("ultraAccount.useForUltraOnly", "Use YourPods for Ultra only", 0),
        ("ultraAccount.useForUltraOnly.footer", "Keep your library on your own server or on this device, and use this account for Ultra alone.", 0),
        ("ultraAccount.back.title", "Use YourPods for Ultra only?", 0),
        ("ultraAccount.back.syncWith", "Sync with", 0),
        ("ultraAccount.back.thisDevice.iPhone", "This iPhone (no sync)", 0),
        ("ultraAccount.back.thisDevice.iPad", "This iPad (no sync)", 0),
        ("ultraAccount.back.thisDevice.mac", "This Mac (no sync)", 0),
        ("ultraAccount.back.body", "Podcasts you added while on YourPods are added to %@ at the next sync. Nothing is removed there, so a podcast you removed while on YourPods comes back. What is already in your YourPods account stays there. You can export or delete it in Manage Profiles.", 1),
        ("ultraAccount.back.confirm", "Use for Ultra Only", 0),
        ("ultraProfile.activate.title", "Make YourPods your sync?", 0),
        ("ultraProfile.activate.body", "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on %@ is changed.", 1),
        ("ultraProfile.activate.body.vault.iPhone", "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on this iPhone is lost.", 0),
        ("ultraProfile.activate.body.vault.iPad", "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on this iPad is lost.", 0),
        ("ultraProfile.activate.body.vault.mac", "Your library is copied to your YourPods account and YourPods becomes your sync. Nothing on this Mac is lost.", 0),
        ("ultraProfile.activate.confirm", "Move My Library", 0),
        ("ultraProfile.delete.body", "You will be signed out of this YourPods account, and Ultra stops working on this device. Your subscription is not cancelled.", 0),
        ("ultraPlan.setUp", "Set Up Ultra", 0),
        ("ultraPlan.setUp.line", "You already have a YourPods account on this device. Choose how to use it with Ultra.", 0),
        ("ultraPlan.proNeedsLibrary", "Pro's sync features need your library on YourPods. Move your library in Settings to use them.", 0),
        ("privacy.ultraOnly.header", "YourPods for Ultra only", 0),
        ("privacy.ultraOnly.sent.label", "What is sent", 0),
        ("privacy.ultraOnly.sent.detail", "Your email address, the feed address and the episode of each item you send to Ultra, your automatic podcasts, your ratings and which moments you finished.", 0),
        ("privacy.ultraOnly.notSent.label", "What is not sent", 0),
        ("privacy.ultraOnly.notSent.detail", "Your library, your listening positions, Up Next and your settings stay with your own sync or on this device.", 0),
        ("privacy.purchases.apple", "Apple handles a purchase made in the app and holds your payment and billing details. YourPods never receives them. It receives the purchase record that shows what you bought and whether it is active.", 0),
    ]

    // MARK: - The catalog

    private static func catalogStrings() throws -> [String: Any] {
        LocalizationCatalogFixture.strings(in: try LocalizationCatalogFixture.load("YourPods/YourPods/Localizable.xcstrings"))
    }

    /// One language's plain string unit of an entry: its state and value.
    private static func unit(_ entry: [String: Any], _ language: String) -> (state: String?, value: String?) {
        let localizations = entry["localizations"] as? [String: Any] ?? [:]
        let unit = (localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return (unit?["state"] as? String, unit?["value"] as? String)
    }

    /// Every key is in the app catalog, with a translator comment, the table's English, and a translated, non-empty unit in each of the five
    /// languages that is not the English text.
    func test_everyKey_isInTheCatalog_withFiveTranslations() throws {
        XCTAssertEqual(Self.rows.count, 72, "the table of keys has changed size")
        XCTAssertEqual(Set(Self.rows.map(\.key)).count, Self.rows.count, "a key is listed twice")
        let strings = try Self.catalogStrings()

        for row in Self.rows {
            guard let entry = strings[row.key] as? [String: Any] else {
                XCTFail("\(row.key) is not in the app catalog")
                continue
            }
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(row.key) has no comment for the translator")
            XCTAssertEqual(Self.unit(entry, "en").value, row.english, "\(row.key): the catalog's English is not the table's")
            for language in Self.shippedLocales {
                let translation = Self.unit(entry, language)
                XCTAssertEqual(translation.state, "translated", "\(row.key) is not translated into \(language)")
                XCTAssertFalse(translation.value?.isEmpty ?? true, "\(row.key) has no \(language) value")
                XCTAssertNotEqual(translation.value, row.english, "\(row.key): the \(language) value is the English text")
            }
        }
    }

    /// A key with the listener's server host carries one `%@` in every language, and a key without it carries no format specifier at all
    /// (a dropped or retyped specifier crashes in that language alone).
    func test_everyFormatSpecifier_survivesInEveryLanguage() throws {
        let strings = try Self.catalogStrings()
        let specifier = try NSRegularExpression(pattern: "%[0-9$]*[@dlfsuxXeEgGaAi]|%%")
        func specifiers(_ text: String) -> [String] {
            specifier.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
        }

        var checked = 0
        for row in Self.rows {
            XCTAssertEqual(specifiers(row.english), Array(repeating: "%@", count: row.hosts), "\(row.key): English")
            guard let entry = strings[row.key] as? [String: Any] else { continue }
            for language in Self.shippedLocales {
                let value = Self.unit(entry, language).value ?? ""
                XCTAssertEqual(specifiers(value), Array(repeating: "%@", count: row.hosts), "\(row.key) (\(language)): \(value)")
                checked += 1
            }
        }
        XCTAssertEqual(checked, Self.rows.count * Self.shippedLocales.count, "the catalog check compared fewer values than the table holds")
        XCTAssertEqual(Self.rows.filter { $0.hosts == 1 }.count, 9, "the strings that carry the server host have changed")
    }

    // MARK: - The public language

    /// What no English value of this copy may say (the public-language rules): credits
    /// (Ultra works on an allowance), ads or ad blocking in any form, the free Sync tier, or what becomes of the listener's sync when Ultra
    /// ends. The last is a proxy: that is still undecided, so no string describes that end at all. Case-insensitive, on word boundaries, so "downloads"
    /// and "Upgrade" pass.
    private static func forbiddenWord(in text: String) throws -> String? {
        let forbidden = try NSRegularExpression(
            pattern: #"\b(credit\w*|ads?|ad-free|advert\w*|block(s|ed|ing)?|sync tier|free|expire\w*|lapse\w*|downgrad\w*|ends|ended|ending)\b"#,
            options: [.caseInsensitive])
        return forbidden.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)).flatMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    /// No English value contains a forbidden word, none names "YourPods Sync" (open decision 2; checked in the exact case the product has,
    /// because "Switch back to YourPods sync" means syncing with YourPods, not the free tier), and "allowance" is in the one string that
    /// says what keeps using it. No translation names "YourPods Sync" either.
    func test_theEnglish_keepsThePublicLanguageRules() throws {
        let strings = try Self.catalogStrings()
        for row in Self.rows {
            XCTAssertNil(try Self.forbiddenWord(in: row.english), "\(row.key): \(row.english)")
            XCTAssertFalse(row.english.contains("YourPods Sync"), "\(row.key) names the product 'YourPods Sync': \(row.english)")
            guard let entry = strings[row.key] as? [String: Any] else { continue }
            for language in Self.shippedLocales {
                let value = Self.unit(entry, language).value ?? ""
                XCTAssertFalse(value.contains("YourPods Sync"), "\(row.key) (\(language)) names the product 'YourPods Sync': \(value)")
            }
        }
        let removed = try XCTUnwrap(Self.rows.first { $0.key == "ultraOnly.explain.removed" })
        XCTAssertTrue(removed.english.contains("allowance"), removed.english)
    }

    /// A guard that cannot fail is not evidence: the pattern must match the words it exists to catch, in any case, and not the right ones.
    func test_theForbiddenWordPattern_catchesPlantedWords_andNotTheRightOnes() throws {
        for planted in ["Your credits", "Credit", "No Ads", "ads", "Ad-free", "ad free", "AD", "block", "Blocked", "BLOCKING", "blocks ads",
                        "advertising", "the free Sync tier", "free", "expires", "lapsed", "downgrade", "when Ultra ends"] {
            XCTAssertNotNil(try Self.forbiddenWord(in: planted), planted)
        }
        for fine in ["downloads", "Upgrade", "already", "readable", "badge", "padding", "Ultra beside your own sync", "Your allowance",
                     "Switch back to YourPods sync", "Nothing is removed there", "a podcast", "friendly", "tends"] {
            XCTAssertNil(try Self.forbiddenWord(in: fine), fine)
        }
    }

    /// The allowance word in the string that names it is the app's own in each language (as `UltraCopyGuardTests` holds for `ultra.`
    /// keys): Kontingent, asignación, quota, disponibilità, bundel; never the language's word for credits.
    func test_theAllowanceWord_isTheSameAsTheRestOfUltra_inEveryLanguage() throws {
        let strings = try Self.catalogStrings()
        let entry = try XCTUnwrap(strings["ultraOnly.explain.removed"] as? [String: Any])
        let word = ["de": "Kontingent", "es": "asignación", "fr": "quota", "it": "disponibilità", "nl": "bundel"]
        for (language, expected) in word {
            let value = try XCTUnwrap(Self.unit(entry, language).value, language)
            XCTAssertTrue(value.localizedCaseInsensitiveContains(expected), "\(language) should say \(expected): \(value)")
        }
    }

    /// The Sync Unlock keeps the glossary form the app already uses for it, in the two strings that name it.
    func test_theSyncUnlock_isTheGlossaryForm_inEveryLanguage() throws {
        let strings = try Self.catalogStrings()
        let form = ["de": "Sync-Freischaltung", "es": "desbloqueo de sincronización", "fr": "déblocage de la synchronisation",
                    "it": "sblocco della sincronizzazione", "nl": "syncontgrendeling"]
        for key in ["ultraChoice.needsUnlock", "ultraChoice.unlockSync"] {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
            for (language, expected) in form {
                let value = try XCTUnwrap(Self.unit(entry, language).value, "\(key) (\(language))")
                XCTAssertTrue(value.localizedCaseInsensitiveContains(expected), "\(key) (\(language)) should say \(expected): \(value)")
            }
        }
    }

    /// What each language's register rules out: German "du" and "Folge" (never "Ihr", never "Episode"), French
    /// "vous" (no tu forms), Dutch "je" (never "u"/"uw"). "d'écoute" must not trip the French pattern.
    private static let registerBreaks: [String: String] = [
        "de": #"\bEpisode(n)?\b|\bIhr(e|en|em|er|es)?\b"#,
        "fr": #"(?i)\b(tu|toi|ton|ta|tes|réessaie|essaie)\b|\bt'"#,
        "nl": #"(?i)\b(u|uw)\b"#,
    ]

    /// A guard that cannot fail is not evidence: each register pattern matches what it exists to catch and not the right words.
    func test_theRegisterPatterns_catchPlantedWords_andNotTheRightOnes() {
        let planted = ["de": ["Ihre Mediathek", "Eine Episode", "Ihr Konto"], "fr": ["Tu peux réessayer", "ton compte", "Réessaie"],
                       "nl": ["Uw bibliotheek", "kunt u dit", "Probeer het opnieuw, u"]]
        let fine = ["de": ["Deine Mediathek", "Eine Folge", "Sie funktionieren, sobald du"],
                    "fr": ["Réessayez", "votre historique d'écoute", "Votre compte"], "nl": ["Je bibliotheek", "Ultra-account", "Verplaats"]]
        for (language, texts) in planted {
            for text in texts {
                XCTAssertNotNil(text.range(of: Self.registerBreaks[language] ?? "", options: .regularExpression), "\(language): \(text)")
            }
        }
        for (language, texts) in fine {
            for text in texts {
                XCTAssertNil(text.range(of: Self.registerBreaks[language] ?? "", options: .regularExpression), "\(language): \(text)")
            }
        }
    }

    /// Product names survive in every language, and each language keeps its own register: German du and
    /// Folge, French vous, Dutch je.
    func test_everyTranslation_keepsTheProductNamesAndItsRegister() throws {
        let strings = try Self.catalogStrings()
        let names = try ["YourPods", "Ultra", "Nextcloud", "Pro"].map { (text: $0, regex: try NSRegularExpression(pattern: "\\b\($0)\\b")) }
        var compared = 0
        for row in Self.rows {
            guard let entry = strings[row.key] as? [String: Any] else { continue }
            for language in Self.shippedLocales {
                let value = try XCTUnwrap(Self.unit(entry, language).value, "\(row.key) (\(language))")
                for name in names where name.regex.firstMatch(in: row.english, range: NSRange(row.english.startIndex..., in: row.english)) != nil {
                    XCTAssertTrue(value.contains(name.text), "\(row.key) (\(language)) lost the product name \(name.text): \(value)")
                    compared += 1
                }
                if let pattern = Self.registerBreaks[language] {
                    XCTAssertNil(value.range(of: pattern, options: .regularExpression), "\(row.key) (\(language)) breaks the register: \(value)")
                }
            }
        }
        XCTAssertGreaterThan(compared, 200, "only \(compared) product names were compared: the scan has stopped matching")
    }

    // MARK: - The Swift members

    /// The members carry the keys the catalog test above checks, in the table's order, once per device where a string names the device.
    func test_members_carryTheCataloguedKeys() {
        let members: [LocalizedStringResource] = [
            UltraChoiceCopy.choiceTitle,
            UltraChoiceCopy.keepServer(host: "cloud.example.com"),
            UltraChoiceCopy.keepVault(.iPhone),
            UltraChoiceCopy.keepVault(.iPad),
            UltraChoiceCopy.keepVault(.mac),
            UltraChoiceCopy.keepDetail,
            UltraChoiceCopy.choiceMove,
            UltraChoiceCopy.moveSwitchBack,
            UltraChoiceCopy.moveDetail,
            UltraChoiceCopy.moveVaultWhy,
            UltraChoiceCopy.moveServerUntouched(host: "cloud.example.com"),
            UltraChoiceCopy.whatThisMeans,
            UltraChoiceCopy.continueLabel,
            UltraChoiceCopy.choiceFooter,
            UltraChoiceCopy.needsUnlock(host: "cloud.example.com"),
            UltraChoiceCopy.unlockSync,
            UltraChoiceCopy.onlyMove(host: "cloud.example.com"),
            UltraChoiceCopy.working,
            UltraChoiceCopy.moveFailed,
            UltraChoiceCopy.movedTitle,
            UltraChoiceCopy.movedBody(host: "cloud.example.com"),
            UltraChoiceCopy.selected,
            UltraChoiceCopy.notSelected,
            UltraChoiceCopy.explainTitle,
            UltraChoiceCopy.explainLibraryServer(host: "cloud.example.com"),
            UltraChoiceCopy.explainLibraryVault(.iPhone),
            UltraChoiceCopy.explainLibraryVault(.iPad),
            UltraChoiceCopy.explainLibraryVault(.mac),
            UltraChoiceCopy.explainSent,
            UltraChoiceCopy.explainTwoPlaces,
            UltraChoiceCopy.explainRemoved,
            UltraChoiceCopy.explainDeviceOnly,
            UltraChoiceCopy.explainWeb,
            UltraChoiceCopy.explainPro,
            UltraChoiceCopy.noteServer(host: "cloud.example.com"),
            UltraChoiceCopy.noteVault(.iPhone),
            UltraChoiceCopy.noteVault(.iPad),
            UltraChoiceCopy.noteVault(.mac),
            UltraChoiceCopy.noteLearnMore,
            UltraChoiceCopy.noteLearnMoreAccessibility,
            UltraChoiceCopy.followNote,
            UltraChoiceCopy.accountHeader,
            UltraChoiceCopy.status,
            UltraChoiceCopy.signInAgain,
            UltraChoiceCopy.signInAgainTitle,
            UltraChoiceCopy.wrongPassword,
            UltraChoiceCopy.accountMove,
            UltraChoiceCopy.useForUltraOnly,
            UltraChoiceCopy.useForUltraOnlyFooter,
            UltraChoiceCopy.backTitle,
            UltraChoiceCopy.backSyncWith,
            UltraChoiceCopy.backThisDevice(.iPhone),
            UltraChoiceCopy.backThisDevice(.iPad),
            UltraChoiceCopy.backThisDevice(.mac),
            UltraChoiceCopy.backBody(host: "cloud.example.com"),
            UltraChoiceCopy.backConfirm,
            UltraChoiceCopy.activateTitle,
            UltraChoiceCopy.activateBody(host: "cloud.example.com"),
            UltraChoiceCopy.activateBodyVault(.iPhone),
            UltraChoiceCopy.activateBodyVault(.iPad),
            UltraChoiceCopy.activateBodyVault(.mac),
            UltraChoiceCopy.activateConfirm,
            UltraChoiceCopy.deleteBody,
            UltraChoiceCopy.setUp,
            UltraChoiceCopy.setUpLine,
            UltraChoiceCopy.proNeedsLibrary,
            UltraChoiceCopy.privacyHeader,
            UltraChoiceCopy.privacySentLabel,
            UltraChoiceCopy.privacySentDetail,
            UltraChoiceCopy.privacyNotSentLabel,
            UltraChoiceCopy.privacyNotSentDetail,
            UltraChoiceCopy.privacyPurchasesApple,
        ]
        XCTAssertEqual(members.map(\.key), Self.rows.map(\.key))
    }

    /// The English and the translator comment in `UltraChoiceCopy.swift` are the catalog's: a resource's `defaultValue` is what ships
    /// when a translation is missing, and Xcode's extraction would write the comment back. Read from the source, because a
    /// `LocalizedStringResource` does not expose either.
    func test_theSwiftDefaultsAndComments_areTheCatalogs() throws {
        let source = try String(contentsOf: LocalizationCatalogFixture.repositoryRoot
            .appendingPathComponent("YourPods/YourPods/Views/Ultra/UltraChoiceCopy.swift"), encoding: .utf8)
        let literal = #"((?:[^"\\]|\\.)*)"#
        let call = try NSRegularExpression(pattern: #"LocalizedStringResource\("([^"]+)", defaultValue: ""# + literal + #"",\s*comment: ""# + literal + #""\)"#)
        func unescaped(_ text: String) -> String {
            text.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }

        var found: [String: (english: String, comment: String)] = [:]
        for match in call.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            func group(_ index: Int) -> String { Range(match.range(at: index), in: source).map { unescaped(String(source[$0])) } ?? "" }
            found[group(1)] = (group(2).replacingOccurrences(of: "\\(host)", with: "%@"), group(3))
        }
        XCTAssertEqual(Set(found.keys), Set(Self.rows.map(\.key)), "the source and the table name different keys")

        let strings = try Self.catalogStrings()
        for row in Self.rows {
            XCTAssertEqual(found[row.key]?.english, row.english, "\(row.key): the Swift defaultValue is not the English")
            let entry = strings[row.key] as? [String: Any]
            XCTAssertEqual(found[row.key]?.comment, entry?["comment"] as? String, "\(row.key): the Swift comment is not the catalog's")
        }
    }
}
