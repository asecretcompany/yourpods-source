import XCTest

/// The data-transparency screen says what the What's New and News download sends: with a YourPods
/// account or News from YourPods on, two public files from the site about once a day while the app is open (a failed try is retried
/// after an hour, so never "at most"), with no account identifier, device identifier or cookie; the site sees the IP address and the
/// app's name and platform. A standalone section, outside every `if`, read by everyone, since a listener with no
/// account can turn it on. A structural scan of the view's source and the app catalog, like `DataTransparencyShowcaseRowTests`.
/// The English is provisional: the meaning is fixed, the wording may be replaced by the site's approved sentence.
final class DataTransparencyWhatsNewRowTests: XCTestCase {

    private static let labelKey = "privacy.whatsNew.label"
    private static let detailKey = "privacy.whatsNew.detail"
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

    private func value(_ key: String, _ language: String) throws -> String? {
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: try repoFile("YourPods/YourPods/Localizable.xcstrings")) as? [String: Any])
        let entry = (catalog["strings"] as? [String: Any])?[key] as? [String: Any]
        let unit = ((entry?["localizations"] as? [String: Any])?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    /// Its own section, after Importing podcasts and before Authentication, at the screen's top level (no `if` around it).
    func test_theSection_standsAlone_forEveryone() throws {
        let source = try viewSource()
        for key in [Self.labelKey, Self.detailKey] {
            XCTAssertTrue(source.contains("String(localized: \"\(key)\""), "\(key) is read with String(localized:)")
        }
        let imports = try XCTUnwrap(source.range(of: "\"privacy.import.title\""))
        let detail = try XCTUnwrap(source.range(of: "\"\(Self.detailKey)\""))
        let label = try XCTUnwrap(source.range(of: "\"\(Self.labelKey)\""))
        let authentication = try XCTUnwrap(source.range(of: "Text(\"Authentication\")"))
        XCTAssertTrue(imports.upperBound < detail.lowerBound && detail.upperBound < label.lowerBound
                      && label.upperBound < authentication.lowerBound, "between Importing podcasts and Authentication")
        let between = String(source[imports.upperBound..<authentication.lowerBound])
        XCTAssertFalse(between.contains("if "), "no condition: every listener reads it")
    }

    /// The meaning that may not drift, in English and in all five languages.
    func test_theWords_keepTheirMeaning_inEveryLanguage() throws {
        let english = try XCTUnwrap(try value(Self.detailKey, "en"))
        for part in ["YourPods account", "News from YourPods", "two public files", "yourpods.app", "about once a day",
                     "while it is open", "no account identifier, device identifier or cookie", "IP address", "the app's name and platform"] {
            XCTAssertTrue(english.contains(part), "English names \(part)")
        }
        for banned in ["anonymous", "nothing that identifies", "Ultra", "Pro", "at most"] {
            XCTAssertFalse(english.localizedCaseInsensitiveContains(banned), "English says \(banned)")
        }
        XCTAssertEqual(try value(Self.labelKey, "en"), "What's New and news")
        for language in Self.languages {
            let detail = try XCTUnwrap(try value(Self.detailKey, language), "\(language) detail")
            XCTAssertNotEqual(detail, english, language)
            XCTAssertTrue(detail.contains("yourpods.app"), "\(language): the address verbatim")
            XCTAssertTrue(detail.localizedCaseInsensitiveContains("cookie"), "\(language): the cookie")
            XCTAssertTrue(detail.contains("IP"), "\(language): the IP address")
            let label = try XCTUnwrap(try value(Self.labelKey, language), "\(language) label")
            XCTAssertFalse(label.isEmpty, language)
            // The switch's name is quoted with the switch's own translation.
            let switchName = try XCTUnwrap(try value("whatsNew.settings.news", language), "\(language) switch")
            XCTAssertTrue(detail.contains(switchName), "\(language): names the switch as Settings does")
        }
    }

    /// A failed try is retried after an hour, so neither promise says "at most once a day": the News switch's footer and the
    /// data-transparency text both say "about once a day", in English and in all five languages.
    func test_bothPromises_sayAboutOnceADay_inEveryLanguage() throws {
        let phrases = ["en": "about once a day", "de": "etwa einmal täglich", "es": "aproximadamente una vez al día",
                       "fr": "environ une fois par jour", "it": "circa una volta al giorno", "nl": "ongeveer één keer per dag"]
        let footerKey = "whatsNew.settings.news.footer"
        for key in [Self.detailKey, footerKey] {
            for (language, phrase) in phrases {
                let text = try XCTUnwrap(try value(key, language), "\(key) \(language)")
                XCTAssertTrue(text.contains(phrase), "\(key) \(language): \(phrase)")
            }
        }
        let footer = try XCTUnwrap(try value(footerKey, "en"))
        XCTAssertFalse(footer.contains("at most"), "the footer does not promise at most once a day")
    }
}
