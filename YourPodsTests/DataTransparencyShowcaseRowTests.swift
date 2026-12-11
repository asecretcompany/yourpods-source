import XCTest

/// The data-transparency screen names the free Ultra example reads. Any YourPods account asks `GET /ultra/showcase` when its session answers, and reads a showcase podcast's
/// results by sending that podcast's feed address and the episode's identifier, so the screen says so in the same change as the wire.
/// A structural scan of the view's source and the app catalog, like `DataTransparencyFavoritesRowTests`.
///
/// The row sits after Favorites and before the Ultra gate: it is drawn without the flag, because an account without Ultra makes these
/// reads too. Its keys carry the `privacy.` prefix, not `ultra.privacy.`, which keeps them out of the "Ultra accounts only" rows
/// (`DataTransparencyUltraRowsTests`). Its closing sentence is "YourPods accounts only.", since any YourPods account may read a
/// showcase podcast, and the text names Ultra so it never reads as a Sync feature.
final class DataTransparencyShowcaseRowTests: XCTestCase {

    private static let labelKey = "privacy.ultraShowcase.label"
    private static let detailKey = "privacy.ultraShowcase.detail"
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

    // MARK: - Where the row sits

    /// True when `first` is read before `second`, and both are there. Names the order the three markers must come in.
    private static func inOrder(_ source: String, _ markers: [String]) -> Bool {
        var from = source.startIndex
        for marker in markers {
            guard let found = source.range(of: marker, range: from..<source.endIndex) else { return false }
            from = found.upperBound
        }
        return true
    }

    func test_theRow_usesBothKeys_beforeTheUltraGate_afterFavorites() throws {
        let source = try viewSource()
        for key in [Self.labelKey, Self.detailKey] {
            XCTAssertTrue(source.contains("String(localized: \"\(key)\""), "\(key) must be read with String(localized:)")
        }
        // The Ultra block opens with its gate, `ultra.rows` (an active YourPods account); this row sits before it, for
        // every account, as the Favorites, Translation and Playlists rows do.
        let order = ["\"privacy.favorites.detail\"", "\"\(Self.labelKey)\"", "\"\(Self.detailKey)\"", "if ultra.rows {"]
        XCTAssertTrue(Self.inOrder(source, order), "the row comes after Favorites and before the Ultra gate: outside it")
        XCTAssertTrue(source.contains("icon: \"sparkles.rectangle.stack\""), "the row's icon")
        XCTAssertFalse(Self.labelKey.hasPrefix("ultra."), "the `privacy.` prefix keeps the keys out of the Ultra-only rows")

        // Planted negatives: the same order check flags a row inside the gate, and one before Favorites.
        XCTAssertFalse(Self.inOrder("\"privacy.favorites.detail\" if ultra.rows { \"\(Self.labelKey)\" \"\(Self.detailKey)\" }", order),
                       "planted: a row inside the Ultra gate is flagged")
        XCTAssertFalse(Self.inOrder("\"\(Self.labelKey)\" \"\(Self.detailKey)\" \"privacy.favorites.detail\" if ultra.rows {", order),
                       "planted: a row before Favorites is flagged")
    }

    /// The Ratings row still ends the Ultra block (`DataTransparencyUltraRowsTests`), so the new row must not have been put after it.
    func test_theRow_isNotTheLastRowOfTheScreensUltraBlock() throws {
        let source = try viewSource()
        let ratings = try XCTUnwrap(source.range(of: "\"ultra.privacy.ratings.detail\""))
        let row = try XCTUnwrap(source.range(of: "\"\(Self.detailKey)\""))
        XCTAssertLessThan(row.lowerBound, ratings.lowerBound, "the free example row is not part of the gated block")
    }

    // MARK: - The words

    private static let english = (
        label: "Free examples of Ultra",
        detail: "When the app checks your account, it also asks which podcasts are free examples of Ultra. When you open such a podcast or one of its episodes, or play one, the app sends the podcast's feed address and the episode's identifier to fetch the results. Ultra's transcript and chapter files for such a podcast are downloaded from cdn.yourpods.app. YourPods accounts only.")

    private static let closing: [String: String] = [
        "en": "YourPods accounts only.",
        "de": "Nur für YourPods-Accounts.",
        "es": "Solo para cuentas de YourPods.",
        "fr": "Réservé aux comptes YourPods.",
        "it": "Solo per gli account YourPods.",
        "nl": "Alleen voor YourPods-accounts.",
    ]

    private static let labels: [String: String] = [
        "de": "Kostenlose Ultra-Beispiele",
        "es": "Ejemplos gratuitos de Ultra",
        "fr": "Exemples gratuits d'Ultra",
        "it": "Esempi gratuiti di Ultra",
        "nl": "Gratis Ultra-voorbeelden",
    ]

    func test_theRow_hasFiveTranslations_andEndsWithItsClosingSentence() throws {
        let strings = try catalogStrings()
        for key in [Self.labelKey, Self.detailKey] {
            XCTAssertNotNil(strings[key], "\(key) is not in the app catalog")
            for language in Self.languages {
                let translated = value(key, language, in: strings)
                XCTAssertFalse(translated?.isEmpty ?? true, "\(key): no \(language) translation")
                XCTAssertNotEqual(translated, value(key, "en", in: strings), "\(key): \(language) is the English text")
            }
        }
        XCTAssertEqual(value(Self.labelKey, "en", in: strings), Self.english.label)
        XCTAssertEqual(value(Self.detailKey, "en", in: strings), Self.english.detail)
        for (language, label) in Self.labels {
            XCTAssertEqual(value(Self.labelKey, language, in: strings), label, "\(Self.labelKey) (\(language))")
        }
        for (language, closing) in Self.closing {
            let detail = try XCTUnwrap(value(Self.detailKey, language, in: strings), "\(Self.detailKey): no \(language)")
            XCTAssertTrue(detail.hasSuffix(closing), "\(Self.detailKey) (\(language)) must end with \"\(closing)\"")
        }
    }

    /// An account without Ultra downloads a showcase podcast's Ultra transcript and chapter files from `cdn.yourpods.app` (`UltraStore.showsResults`),
    /// so the row says so in every language, ahead of its closing sentence, in the words of the Ultra "files" row (`DataTransparencyUltraRowsTests`).
    func test_theRow_namesTheCDNHostForItsUltraFiles_inEveryLanguage() throws {
        let strings = try catalogStrings()
        for language in ["en"] + Self.languages {
            let detail = try XCTUnwrap(value(Self.detailKey, language, in: strings), "\(Self.detailKey): no \(language)")
            let host = try XCTUnwrap(detail.range(of: "cdn.yourpods.app"), "\(Self.detailKey) (\(language)) must name cdn.yourpods.app as written")
            let closing = try XCTUnwrap(Self.closing[language])
            XCTAssertTrue(detail.hasSuffix(closing), "\(Self.detailKey) (\(language)) still ends with its closing sentence")
            XCTAssertLessThan(host.upperBound, try XCTUnwrap(detail.range(of: closing, options: .backwards)).lowerBound,
                              "\(Self.detailKey) (\(language)): the CDN clause comes before the closing sentence")
        }
    }

    func test_theRow_namesUltra_andNeverSync() throws {
        let strings = try catalogStrings()
        for language in ["en"] + Self.languages {
            for key in [Self.labelKey, Self.detailKey] {
                let text = try XCTUnwrap(value(key, language, in: strings), "\(key): no \(language)")
                XCTAssertTrue(text.contains("Ultra"), "\(key) (\(language)) must name Ultra")
                XCTAssertFalse(text.lowercased().contains("sync"), "\(key) (\(language)) must never read as a Sync feature")
            }
        }
    }

    /// The `defaultValue` in the view is the catalog's English, so the screen reads the same before and after the catalog is read.
    func test_theViewsDefaults_areTheCatalogsEnglish() throws {
        let source = try viewSource()
        let strings = try catalogStrings()
        for (key, english) in [(Self.labelKey, Self.english.label), (Self.detailKey, Self.english.detail)] {
            XCTAssertEqual(value(key, "en", in: strings), english)
            XCTAssertTrue(source.contains("String(localized: \"\(key)\", defaultValue: \"\(english)\""),
                          "\(key) is read with its English default, exactly as the catalog has it")
        }
    }
}
