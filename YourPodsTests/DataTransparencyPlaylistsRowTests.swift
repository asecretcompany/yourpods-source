import XCTest

/// The data-transparency screen names playlists. A playlist sent to
/// YourPods Pro carries its name and its items, and each item carries the episode's title, its show's title and its artwork URL,
/// so the screen says so in the same change as the wire. A structural scan of the view's source and the app catalog, like
/// `DataTransparencyFavoritesRowTests`.
///
/// The row goes through `String(localized:)` because `dataRow(icon:label:detail:)` takes a `String` and draws it verbatim, so a
/// bare literal would ship in English in every language. It sits in the YourPods Sync account section after Favorites, outside
/// the Ultra gate, and its detail ends with "YourPods Pro accounts only." so it does not read as Sync-tier collection (playlists
/// on the device are free for everyone; only syncing them is Pro).
final class DataTransparencyPlaylistsRowTests: XCTestCase {

    private static let labelKey = "privacy.playlists.label"
    private static let detailKey = "privacy.playlists.detail"
    private static let englishLabel = "Playlists"
    private static let englishDetail =
        "Each playlist's name and items, each item sent with the episode title, the show title and the artwork link. YourPods Pro accounts only."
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

    // MARK: - The view

    func test_theView_readsBothKeys_asStringLocalized_withTheEnglishDefault_andTheMusicNoteListIcon() throws {
        let source = try viewSource()
        XCTAssertTrue(source.contains("String(localized: \"\(Self.labelKey)\", defaultValue: \"\(Self.englishLabel)\""),
                      "\(Self.labelKey) is read with String(localized:) and its English default")
        XCTAssertTrue(source.contains("String(localized: \"\(Self.detailKey)\", defaultValue: \"\(Self.englishDetail)\""),
                      "\(Self.detailKey) is read with String(localized:) and its English default")
        let label = try XCTUnwrap(source.range(of: "\"\(Self.labelKey)\""), "the Playlists row is missing")
        let start = source.index(label.lowerBound, offsetBy: -200, limitedBy: source.startIndex) ?? source.startIndex
        XCTAssertTrue(source[start..<label.lowerBound].contains("icon: \"music.note.list\""), "the Playlists row's icon is music.note.list")
    }

    func test_theRow_followsFavorites_andSitsOutsideTheUltraGate() throws {
        let source = try viewSource()
        let favorites = try XCTUnwrap(source.range(of: "\"privacy.favorites.detail\""))
        let label = try XCTUnwrap(source.range(of: "\"\(Self.labelKey)\""), "the Playlists row is missing")
        let detail = try XCTUnwrap(source.range(of: "\"\(Self.detailKey)\""))
        // The Ultra block opens with its gate, `ultra.rows` (an active YourPods account); this row sits before it, for every account.
        let gate = try XCTUnwrap(source.range(of: "if ultra.rows {"))
        XCTAssertLessThan(favorites.lowerBound, label.lowerBound, "after the Favorites row")
        XCTAssertLessThan(label.lowerBound, detail.lowerBound)
        XCTAssertLessThan(detail.lowerBound, gate.lowerBound, "a playlist is not Ultra: the row is drawn before the Ultra block")
    }

    // MARK: - The catalog

    func test_bothKeys_carryTheEnglish_aTranslatorComment_andAllFiveTranslations() throws {
        let strings = try catalogStrings()
        for (key, english) in [(Self.labelKey, Self.englishLabel), (Self.detailKey, Self.englishDetail)] {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "\(key) is not in the app catalog")
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(key): a translator comment")
            XCTAssertEqual(value(key, "en", in: strings), english, "\(key): English matches the view's default")
            for language in Self.languages {
                XCTAssertFalse(value(key, language, in: strings)?.isEmpty ?? true, "\(key): no \(language) translation")
            }
        }
    }

    /// The label is the Playlists screen's own title, in every language: the screen must call the list what the app calls it.
    /// (German and French keep the English word, so this is pinned against the existing key, not against the English text.)
    func test_theLabel_isThePlaylistsScreensTitle_inEveryLanguage() throws {
        let strings = try catalogStrings()
        for language in Self.languages {
            XCTAssertEqual(value(Self.labelKey, language, in: strings), value("Playlists", language, in: strings),
                           "\(Self.labelKey) (\(language)) reuses the \"Playlists\" title")
        }
    }

    /// What the row discloses, pinned: each playlist's name and items, each item sent with the episode title, the show title and
    /// the artwork link (the phrasing of the Playback positions and Favorites rows), for YourPods Pro accounts only (the closing
    /// sentence of the Favorites row). Never credited to the free Sync tier.
    func test_theDetail_saysWhatIsSent_andForWhom_inEveryLanguage() throws {
        let strings = try catalogStrings()
        let closing = [
            "de": "Nur für YourPods-Pro-Accounts.",
            "es": "Solo para cuentas de YourPods Pro.",
            "fr": "Réservé aux comptes YourPods Pro.",
            "it": "Solo per gli account YourPods Pro.",
            "nl": "Alleen voor YourPods Pro-accounts.",
        ]
        for (language, sentence) in closing {
            let detail = try XCTUnwrap(value(Self.detailKey, language, in: strings), "no \(language) detail")
            XCTAssertTrue(detail.hasSuffix(sentence), "\(language) ends with \"\(sentence)\": \(detail)")
            // The three things sent with each item, as the Favorites row words them in this language.
            let favorites = try XCTUnwrap(value("privacy.favorites.detail", language, in: strings))
            let sentTogether = try XCTUnwrap(favorites.range(of: " mit ") ?? favorites.range(of: " con ") ?? favorites.range(of: " avec ")
                                             ?? favorites.range(of: " met "), "\(language): no 'with' in the Favorites detail")
            let phrase = String(favorites[sentTogether.upperBound...])
                .replacingOccurrences(of: sentence, with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
            XCTAssertTrue(detail.contains(phrase), "\(language) names the title, the show and the artwork link as Favorites does: \(phrase)")
            XCTAssertFalse(detail.lowercased().contains("sync"), "\(language): the row never says Sync: it is Pro, not the free Sync tier")
        }
    }
}
