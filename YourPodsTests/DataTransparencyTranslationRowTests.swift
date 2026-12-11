import XCTest

/// Privacy rule: a change to what is collected updates the disclosure screen in the same change.
///
/// A structural scan of the view's source, `TranslationCopy.swift` and the app catalog. The row is drawn for everyone who opens
/// the screen (it is not behind the Ultra gate), and its detail says the sync is for Pro users only, in every language.
final class DataTransparencyTranslationRowTests: XCTestCase {

    private func repoFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func test_theDisclosure_namesTranslations_asProOnly_outsideTheUltraGate() throws {
        let view = try repoFile("YourPods/YourPods/Views/DataTransparencyView.swift")
        let row = try XCTUnwrap(view.range(of: "TranslationCopy.privacyLabel"))
        XCTAssertTrue(view.contains("TranslationCopy.privacyDetail"))
        let notes = try XCTUnwrap(view.range(of: "\"Annotations (notes)\""))
        // The Ultra block opens with its gate, `ultra.rows` (an active YourPods account); this row sits before it, for every account.
        let gate = try XCTUnwrap(view.range(of: "if ultra.rows {"))
        XCTAssertLessThan(notes.lowerBound, row.lowerBound)
        XCTAssertLessThan(row.lowerBound, gate.lowerBound, "Pro, not Ultra")
        let copy = try repoFile("YourPods/YourPods/Views/Translation/TranslationCopy.swift")
        // The sentence must close the `defaultValue` itself (`.",` ends that argument): the doc comment and the translator comment
        // quote it too, so a bare `contains("Synced for Pro users only.")` would pass with the sentence deleted from the string.
        XCTAssertTrue(copy.contains("Synced for Pro users only.\","), "never attributed to the free Sync tier")
    }

    /// Both keys carry all five translations, and each detail still says "Pro": the closing sentence is the part that keeps the row
    /// from reading as free-tier collection, so a translation that dropped it would be a privacy misstatement in that language.
    func test_theCatalog_hasFiveTranslations_andEveryDetailStillNamesPro() throws {
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(try repoFile("YourPods/YourPods/Localizable.xcstrings").utf8)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        func value(_ key: String, _ language: String) -> String? {
            let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
            return ((localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        for key in ["translation.privacy.label", "translation.privacy.detail"] {
            for language in ["en", "de", "es", "fr", "it", "nl"] {
                let text = value(key, language) ?? ""
                XCTAssertFalse(text.isEmpty, "\(key) has no \(language) value")
                if key.hasSuffix(".detail") {
                    XCTAssertTrue(text.contains("Pro"), "\(key) (\(language)) must keep the Pro-only meaning: \(text)")
                }
                if key.hasSuffix(".detail"), language == "en" {
                    XCTAssertTrue(text.hasSuffix("Synced for Pro users only."), "the English closing sentence must stay: \(text)")
                }
            }
        }
    }
}
