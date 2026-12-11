import XCTest

/// The data-transparency screen names stars. A star sent to
/// YourPods Pro carries the episode's title, its show's title and its artwork URL, so the screen says so in the same change as
/// the wire. A structural scan of the view's source and the app catalog, like `DataTransparencyUltraRowsTests`.
///
/// The row goes through `String(localized:)` because `dataRow(icon:label:detail:)` takes a `String` and draws it verbatim, so a
/// bare literal would ship in English in every language. It sits in the YourPods Sync account section after "Annotations
/// (notes)", outside the Ultra gate, and its detail ends with "YourPods Pro accounts only." so it does not read as Sync-tier
/// collection.
final class DataTransparencyFavoritesRowTests: XCTestCase {

    private static let labelKey = "privacy.favorites.label"
    private static let detailKey = "privacy.favorites.detail"
    private static let languages = ["de", "es", "fr", "it", "nl"]

    private func repoFile(_ path: String) throws -> Data {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return try Data(contentsOf: url.appendingPathComponent(path))
    }

    private func viewSource() throws -> String {
        try XCTUnwrap(String(data: try repoFile("YourPods/YourPods/Views/DataTransparencyView.swift"), encoding: .utf8))
    }

    private func catalogStrings() throws -> [String: Any] {
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: try repoFile("YourPods/YourPods/Localizable.xcstrings")) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: Any])
    }

    private func value(_ key: String, _ language: String, in strings: [String: Any]) -> String? {
        let entry = strings[key] as? [String: Any]
        let localizations = entry?["localizations"] as? [String: Any]
        let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    func test_theView_readsBothKeys_asStringLocalized_withTheStarIcon() throws {
        let source = try viewSource()
        for key in [Self.labelKey, Self.detailKey] {
            XCTAssertTrue(source.contains("String(localized: \"\(key)\""), "\(key) must be read with String(localized:)")
        }
        let label = try XCTUnwrap(source.range(of: "\"\(Self.labelKey)\""))
        let start = source.index(label.lowerBound, offsetBy: -160, limitedBy: source.startIndex) ?? source.startIndex
        XCTAssertTrue(source[start..<label.lowerBound].contains("icon: \"star\""), "the Favorites row's icon is the star")
    }

    func test_theRow_followsAnnotations_andSitsOutsideTheUltraGate() throws {
        let source = try viewSource()
        let annotations = try XCTUnwrap(source.range(of: "\"privacy.annotations.label\""))
        let label = try XCTUnwrap(source.range(of: "\"\(Self.labelKey)\""), "the Favorites row is missing")
        let detail = try XCTUnwrap(source.range(of: "\"\(Self.detailKey)\""))
        // The Ultra block opens with its gate, `ultra.rows` (an active YourPods account); this row sits before it, for every account.
        let gate = try XCTUnwrap(source.range(of: "if ultra.rows {"))
        XCTAssertLessThan(annotations.lowerBound, label.lowerBound, "after the Annotations row")
        XCTAssertLessThan(label.lowerBound, detail.lowerBound)
        XCTAssertLessThan(detail.lowerBound, gate.lowerBound, "a star is not Ultra: the row is drawn before the Ultra block")
    }

    func test_bothKeys_haveAllFiveTranslations() throws {
        let strings = try catalogStrings()
        for key in [Self.labelKey, Self.detailKey] {
            XCTAssertNotNil(strings[key], "\(key) is not in the app catalog")
            XCTAssertFalse(value(key, "en", in: strings)?.isEmpty ?? true, "\(key): no English")
            for language in Self.languages {
                let translated = value(key, language, in: strings)
                XCTAssertFalse(translated?.isEmpty ?? true, "\(key): no \(language) translation")
                XCTAssertNotEqual(translated, value(key, "en", in: strings), "\(key): \(language) is the English text")
            }
        }
    }

    // MARK: - Every row goes through the catalog

    /// `dataRow(icon:label:detail:)` takes `String`s and draws them verbatim, so a bare literal there has no catalog entry and
    /// ships in English in every language. Six of the Sync section's twelve strings were bare literals. None may be again.
    func test_noDataRow_takesABareLiteral() throws {
        let source = try viewSource()
        let bare = try NSRegularExpression(pattern: #"\b(label|detail):\s*""#)
        let matches = bare.matches(in: source, range: NSRange(source.startIndex..., in: source))
        let lines = matches.map { match -> String in
            let line = source[..<Range(match.range, in: source)!.lowerBound].components(separatedBy: "\n").count
            return "line \(line)"
        }
        XCTAssertEqual(lines, [], "a dataRow label or detail is a bare literal: route it through String(localized:defaultValue:comment:)")
    }

    /// The new keys, with the English each had as a literal (so the screen reads the same in English), in the order the rows
    /// are drawn, and the translations they were given (registers: du, tú, vous, tu, je).
    private static let syncRows: [(key: String, english: String, translations: [String: String])] = [
        ("privacy.email.label", "Email address",
         ["de": "E-Mail-Adresse", "es": "Dirección de correo electrónico", "fr": "Adresse e-mail", "it": "Indirizzo email", "nl": "E-mailadres"]),
        ("privacy.email.detail", "For authentication only",
         ["de": "Nur für die Anmeldung", "es": "Solo para la autenticación", "fr": "Uniquement pour l'authentification",
          "it": "Solo per l'autenticazione", "nl": "Alleen voor verificatie"]),
        ("privacy.subscriptions.label", "Podcast subscriptions",
         ["de": "Podcast-Abos", "es": "Suscripciones a podcasts", "fr": "Abonnements aux podcasts", "it": "Iscrizioni ai podcast",
          "nl": "Podcastabonnementen"]),
        ("privacy.subscriptions.detail", "RSS feed URLs you subscribe to",
         ["de": "Adressen der RSS-Feeds, die du abonniert hast", "es": "Direcciones de los feeds RSS a los que te suscribes",
          "fr": "Adresses des flux RSS auxquels vous êtes abonné", "it": "Indirizzi dei feed RSS a cui sei iscritto",
          "nl": "Adressen van de RSS-feeds waarop je bent geabonneerd"]),
        ("privacy.playbackPositions.label", "Playback positions",
         ["de": "Hörpositionen", "es": "Posiciones de escucha", "fr": "Positions d'écoute", "it": "Posizioni di ascolto", "nl": "Luisterposities"]),
        ("privacy.annotations.label", "Annotations (notes)",
         ["de": "Anmerkungen (Notizen)", "es": "Anotaciones (notas)", "fr": "Annotations (notes)", "it": "Annotazioni (note)",
          "nl": "Annotaties (notities)"]),
        ("privacy.annotations.detail", "Synced for Pro users only",
         ["de": "Wird nur für Pro-Nutzer synchronisiert", "es": "Se sincronizan solo para usuarios Pro",
          "fr": "Synchronisées uniquement pour les utilisateurs Pro", "it": "Sincronizzate solo per gli utenti Pro",
          "nl": "Wordt alleen voor Pro-gebruikers gesynchroniseerd"]),
    ]

    func test_theSyncSectionsRows_readTheirKeys_withStringLocalized_inTheOrderTheyAreDrawn() throws {
        let source = try viewSource()
        var previous = source.startIndex
        for row in Self.syncRows {
            XCTAssertTrue(source.contains("String(localized: \"\(row.key)\", defaultValue: \"\(row.english)\""),
                          "\(row.key) is read with String(localized:) and its English default")
            let range = try XCTUnwrap(source.range(of: "\"\(row.key)\""), "\(row.key) is missing from the view")
            XCTAssertGreaterThan(range.lowerBound, previous, "\(row.key) is drawn in the order: email, subscriptions, playback positions, annotations")
            previous = range.lowerBound
        }
        let favorites = try XCTUnwrap(source.range(of: "\"\(Self.labelKey)\""))
        XCTAssertGreaterThan(favorites.lowerBound, previous, "Favorites still follows Annotations")
    }

    func test_theSyncSectionsKeys_carryTheirEnglish_theirComment_andAllFiveTranslations() throws {
        let strings = try catalogStrings()
        for row in Self.syncRows {
            let entry = try XCTUnwrap(strings[row.key] as? [String: Any], "\(row.key) is not in the app catalog")
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(row.key): a translator comment")
            XCTAssertEqual(value(row.key, "en", in: strings), row.english, "\(row.key): English")
            for language in Self.languages {
                XCTAssertEqual(value(row.key, language, in: strings), row.translations[language], "\(row.key): \(language)")
                // French spells it the same: "annotations" and "notes" are French words, and the catalog's "Notes & annotations"
                // says "Notes et annotations".
                let isCognate = row.key == "privacy.annotations.label" && language == "fr"
                if !isCognate {
                    XCTAssertNotEqual(value(row.key, language, in: strings), row.english, "\(row.key): \(language) is the English text")
                }
            }
        }
    }

    /// The label is the Favorites tab's own title, in every language: the screen must call the list what the app calls it.
    func test_theLabel_isTheFavoritesTabsTitle_inEveryLanguage() throws {
        let strings = try catalogStrings()
        for language in ["en"] + Self.languages {
            XCTAssertEqual(value(Self.labelKey, language, in: strings), value("tab.favorites", language, in: strings),
                           "\(Self.labelKey) (\(language)) reuses tab.favorites")
        }
    }

    /// What the row discloses, pinned: which episodes are starred, sent with the episode title, the show title and the artwork
    /// link (the phrasing of the Playback positions row), for YourPods Pro accounts only (the closing sentence of the Ultra rows).
    func test_theDetail_saysWhatIsSent_andForWhom_inEveryLanguage() throws {
        let strings = try catalogStrings()
        XCTAssertEqual(value(Self.detailKey, "en", in: strings),
                       "Which episodes you star, each sent with the episode title, the show title and the artwork link. YourPods Pro accounts only.")
        let closing = [
            "de": "Nur für YourPods-Pro-Accounts.",
            "es": "Solo para cuentas de YourPods Pro.",
            "fr": "Réservé aux comptes YourPods Pro.",
            "it": "Solo per gli account YourPods Pro.",
            "nl": "Alleen voor YourPods Pro-accounts.",
        ]
        let playbackPositions = try XCTUnwrap(value("privacy.playbackPositions.detail", "en", in: strings))
        XCTAssertTrue(playbackPositions.contains("the episode title, the show title and the artwork link"), "the phrasing this row reuses")
        for (language, sentence) in closing {
            let detail = try XCTUnwrap(value(Self.detailKey, language, in: strings), "no \(language) detail")
            XCTAssertTrue(detail.hasSuffix(sentence), "\(language) ends with \"\(sentence)\": \(detail)")
            // The three things sent, as the Playback positions row words them in this language.
            let positions = try XCTUnwrap(value("privacy.playbackPositions.detail", language, in: strings))
            let sentTogether = try XCTUnwrap(positions.range(of: " mit ") ?? positions.range(of: " con ") ?? positions.range(of: " avec ")
                                             ?? positions.range(of: " met "), "\(language): no 'with' in Playback positions")
            let phrase = String(positions[sentTogether.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            XCTAssertTrue(detail.contains(phrase), "\(language) names the title, the show and the artwork link as Playback positions does: \(phrase)")
        }
    }
}
