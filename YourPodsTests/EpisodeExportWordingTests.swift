import XCTest
@testable import YourPods

/// The note's wording. `vectors.json` (the `wording` group) is the copy of record that the web vendors;
/// these tests pin the catalog, the English constants and the bundle lookup to it.
final class EpisodeExportWordingTests: XCTestCase {

    private static let languages = ["en", "de", "es", "fr", "it", "nl"]

    private static let fields: [(id: String, read: @Sendable (EpisodeNoteWording) -> String)] = [
        ("myNotes", { $0.myNotes }), ("summary", { $0.summary }), ("keyPoints", { $0.keyPoints }),
        ("topics", { $0.topics }), ("moments", { $0.moments }), ("chapters", { $0.chapters }),
        ("showNotes", { $0.showNotes }), ("transcript", { $0.transcript }), ("openIn", { $0.openIn }),
        ("aiNote", { $0.aiNote }), ("sourcePublisher", { $0.sourcePublisher }),
        ("sourceDevice", { $0.sourceDevice }), ("sourceUltra", { $0.sourceUltra }),
    ]

    // MARK: - Vectors

    func test_vectors_holdEveryIdInEveryLanguage() throws {
        let vectors = try wordingVectors()
        XCTAssertEqual(Set(vectors.keys), Set(Self.languages))
        for language in Self.languages {
            XCTAssertEqual(Set(try XCTUnwrap(vectors[language]).keys), Set(Self.fields.map(\.id)), language)
        }
    }

    func test_catalog_matchesTheVectors() throws {
        let vectors = try wordingVectors()
        let strings = try catalogStrings()
        var checked = 0
        for language in Self.languages {
            for (id, _) in Self.fields {
                let entry = try XCTUnwrap(strings["export.note.\(id)"] as? [String: Any], "export.note.\(id) is not in the catalog")
                let unit = ((entry["localizations"] as? [String: Any])?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
                let actual = try XCTUnwrap(unit?["value"] as? String, "export.note.\(id) has no \(language) value")
                assertSameBytes(actual, try XCTUnwrap(vectors[language]?[id]), "catalog export.note.\(id) [\(language)]")
                checked += 1
            }
        }
        XCTAssertEqual(checked, 6 * 13, "compared every id in every language")
    }

    func test_bundleLookup_matchesTheVectors() throws {
        let vectors = try wordingVectors()
        for language in Self.languages {
            let wording = EpisodeNoteWording.forLanguage(language)
            for (id, read) in Self.fields {
                assertSameBytes(read(wording), try XCTUnwrap(vectors[language]?[id]), "bundle \(language) \(id)")
            }
        }
        XCTAssertNotEqual(EpisodeNoteWording.forLanguage("de"), EpisodeNoteWording.forLanguage("en"),
                          "the lookup follows the requested language, not the language this test runs in")
    }

    func test_theEnglishConstant_andTheGermanTestWording_matchTheVectors() throws {
        let vectors = try wordingVectors()
        for (language, wording) in [("en", EpisodeNoteWording.english), ("de", .germanForTests)] {
            for (id, read) in Self.fields {
                assertSameBytes(read(wording), try XCTUnwrap(vectors[language]?[id]), "\(language) \(id)")
            }
        }
    }

    func test_theDefaultValuesInCode_areTheEnglish() throws {
        // A bundle with no .lproj folders: every lookup misses, so each field is its defaultValue.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bare = try XCTUnwrap(Bundle(path: folder.path), "an empty folder is a bundle with no localizations")
        for language in Self.languages {
            XCTAssertEqual(EpisodeNoteWording.forLanguage(language, bundle: bare), EpisodeNoteWording.english, language)
        }
    }

    // MARK: - What the values must look like

    func test_everyValue_isOneLine_andSafeToWriteVerbatim() throws {
        // The builder writes the wording unescaped, so escaping it must change nothing.
        for (language, table) in try wordingVectors() {
            for (id, value) in table {
                XCTAssertFalse(value.contains("\n"), "\(language) \(id): one line")
                XCTAssertEqual(value, value.trimmingCharacters(in: .whitespaces), "\(language) \(id): no outer spaces")
                XCTAssertFalse(value.isEmpty, "\(language) \(id)")
                assertSameBytes(EpisodeNoteText.escapeBody(value), value, "\(language) \(id) is changed by the body escaper")
            }
        }
    }

    func test_punctuation_followsSpec310() throws {
        let vectors = try wordingVectors()
        for (language, table) in vectors {
            for (id, value) in table {
                XCTAssertFalse(value.contains("'"), "\(language) \(id): apostrophes are U+2019")
            }
        }
        let french = try XCTUnwrap(vectors["fr"])
        for id in ["sourcePublisher", "sourceDevice", "sourceUltra"] {
            let value = try XCTUnwrap(french[id])
            XCTAssertTrue(value.contains("\u{00A0}:"), "fr \(id): a no-break space before the colon")
            XCTAssertFalse(value.contains(" :"), "fr \(id): never an ordinary space before the colon")
        }
        for language in ["en", "de", "es", "it", "nl"] {
            for id in ["sourcePublisher", "sourceDevice", "sourceUltra"] {
                XCTAssertFalse(try XCTUnwrap(vectors[language]?[id]).contains("\u{00A0}"), "\(language) \(id): no-break space is French only")
            }
        }
        XCTAssertTrue(try XCTUnwrap(french["showNotes"]).contains("\u{2019}"))
    }

    // MARK: - Language names and the choice of language

    func test_languageNames_areTheCLDRNamesInTheNoteLanguage() {
        let rows: [(note: String, code: String, expected: String)] = [
            ("en", "de", "German"), ("en", "fr", "French"), ("de", "de", "Deutsch"), ("de", "fr", "Französisch"),
            ("es", "de", "alemán"), ("fr", "de", "allemand"), ("fr", "fr", "français"), ("it", "de", "tedesco"),
            ("nl", "de", "Duits"), ("en", "zz", "zz"),
        ]
        for row in rows {
            XCTAssertEqual(EpisodeNoteWording.forLanguage(row.note).languageName(row.code), row.expected, "\(row.note) names \(row.code)")
        }
    }

    func test_current_choosesTheNoteLanguageFromTheLocale() {
        let rows: [(locale: String, expected: String)] = [
            ("de", "de"), ("de_AT", "de"), ("fr-CA", "fr"), ("es_MX", "es"), ("it", "it"), ("nl_BE", "nl"),
            ("en_GB", "en"), ("pt_BR", "en"), ("zh-Hans", "en"), ("ja", "en"), ("", "en"),
        ]
        for row in rows {
            XCTAssertEqual(EpisodeNoteWording.noteLanguage(for: Locale(identifier: row.locale)), row.expected, row.locale)
        }
        XCTAssertEqual(EpisodeNoteWording.current(locale: Locale(identifier: "de_AT")), EpisodeNoteWording.forLanguage("de"))
        XCTAssertEqual(EpisodeNoteWording.current(locale: Locale(identifier: "pt_BR")), EpisodeNoteWording.forLanguage("en"),
                       "a language outside the six writes English")
    }

    func test_current_defaultsToTheLanguageTheAppResolved() {
        let resolved = TranslationDisclosurePolicy.resolvedLocalization()
        XCTAssertEqual(EpisodeNoteWording.current(),
                       EpisodeNoteWording.forLanguage(EpisodeNoteWording.noteLanguage(for: Locale(identifier: resolved))))
    }

    // MARK: - Helpers

    private struct WordingFile: Decodable { let wording: [String: [String: String]] }

    /// The shared loader reads `vectors.json` from the test bundle; this class decodes only its own group.
    private func wordingVectors() throws -> [String: [String: String]] {
        try EpisodeExportVectors.decode(WordingFile.self).wording
    }

    private func catalogStrings() throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("YourPods/YourPods/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: Any])
    }
}
