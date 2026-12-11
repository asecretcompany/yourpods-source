import XCTest

/// A change to what the app does with transcripts updates the disclosure screen in the same change.
///
/// A structural scan of the view's source and the app catalog. One passage says three true things in every sync mode, without
/// naming a tier: a transcript this app generates from a downloaded episode is made and kept on the device and sent nowhere; the
/// publisher's own transcript is fetched from the publisher when the listener opens it and when they download an episode that has
/// one; and the P3 setting skips only the fetch made at download (the open-time fetch has no P3 check). It is
/// drawn once in each of the three account sections, because the screen is read by listeners in every mode.
final class DataTransparencyTranscriptsRowTests: XCTestCase {
    private static let key = "privacy.transcripts.body"

    private func repoFile(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// Offsets (in characters) of every occurrence of `needle` in `text`.
    private func offsets(of needle: String, in text: String) -> [Int] {
        var found: [Int] = []
        var searchFrom = text.startIndex
        while let range = text.range(of: needle, range: searchFrom..<text.endIndex) {
            found.append(text.distance(from: text.startIndex, to: range.lowerBound))
            searchFrom = range.upperBound
        }
        return found
    }

    private func catalogStrings() throws -> [String: Any] {
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: Data(try repoFile("YourPods/YourPods/Localizable.xcstrings").utf8)) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: Any])
    }

    private func value(_ key: String, _ language: String, in strings: [String: Any]) -> String? {
        let localizations = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
        return ((localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }

    /// Headers follow their content in this view, so a section's content lies between the previous header and its own (the first
    /// section's content starts at the top of the file). The headers are matched as the quoted `Text` literals: the bare words also
    /// appear in a doc comment and a MARK.
    func test_theDisclosure_isDrawnOnce_insideEachOfTheThreeAccountSections() throws {
        let view = try repoFile("YourPods/YourPods/Views/DataTransparencyView.swift")
        let occurrences = offsets(of: "\"\(Self.key)\"", in: view)
        XCTAssertEqual(occurrences.count, 3, "one inline String(localized:) in each of the three sections")
        guard occurrences.count == 3 else { return }

        let headers = try ["Without an Account", "Third-Party Sync Services", "With a YourPods Sync Account"].map { title -> Int in
            let range = try XCTUnwrap(view.range(of: "Text(\"\(title)\")"), "the \(title) header")
            return view.distance(from: view.startIndex, to: range.lowerBound)
        }
        XCTAssertEqual(headers, headers.sorted(), "the three sections stay in this order")

        let lowerBounds = [0, headers[0], headers[1]]
        for (index, title) in ["Without an Account", "Third-Party Sync Services", "With a YourPods Sync Account"].enumerated() {
            XCTAssertGreaterThan(occurrences[index], lowerBounds[index], "\(title): the line sits after the previous section's header")
            XCTAssertLessThan(occurrences[index], headers[index], "\(title): the line sits before this section's header")
        }

        // In the YourPods Sync section the line is not one of the collected-data rows: those are one accessibility group, and a
        // sentence inside it would read as something the account collects.
        let combine = try XCTUnwrap(view.range(of: ".accessibilityElement(children: .combine)"), "the data rows' group")
        XCTAssertGreaterThan(occurrences[2], view.distance(from: view.startIndex, to: combine.upperBound),
                             "the Sync-section line follows the data rows' accessibility group")
    }

    /// Six languages, each still naming P3 (a product name, never translated), none naming a tier or describing P3 as blocking ads.
    /// The English default in the view is the catalog's English, word for word, at all three call sites.
    func test_theCatalog_hasSixValues_thatNameP3_andNoTier() throws {
        let strings = try catalogStrings()
        for language in ["en", "de", "es", "fr", "it", "nl"] {
            let text = value(Self.key, language, in: strings) ?? ""
            XCTAssertFalse(text.isEmpty, "\(Self.key) has no \(language) value")
            XCTAssertTrue(text.contains("P3"), "\(Self.key) (\(language)) must keep P3: \(text)")
            for tier in ["Sync", "Pro", "Ultra"] {
                XCTAssertNil(text.range(of: "\\b\(tier)\\b", options: .regularExpression),
                             "\(Self.key) (\(language)) is not tied to a tier: \(text)")
            }
        }
        let english = value(Self.key, "en", in: strings) ?? ""
        for word in ["block", " ads", "advert"] {
            XCTAssertFalse(english.lowercased().contains(word), "P3 is a privacy tool, not an ad blocker: \(english)")
        }
        // The three meanings, and the app's own name for P3 (the catalog says "P3 setting"), not a new "P3 privacy mode".
        for phrase in ["generates a transcript", "kept on your device", "not sent anywhere", "fetched from the publisher",
                       "when you open it", "when you download", "P3 setting", "only the fetch"] {
            XCTAssertTrue(english.contains(phrase), "the English says \"\(phrase)\": \(english)")
        }
        XCTAssertFalse(english.contains("P3 privacy mode"), "the app's name for P3 is the P3 setting")
        let view = try repoFile("YourPods/YourPods/Views/DataTransparencyView.swift")
        XCTAssertEqual(offsets(of: "defaultValue: \"\(english)\"", in: view).count, 3,
                       "all three call sites carry the catalog's English as their default")
    }
}
