import UIKit
import XCTest
@testable import YourPods

/// `AttributedString.linkingBareAddresses()`: a bare web or mail address in show notes or a show description becomes a link,
/// while a link the feed already wrote in `<a>` stays exactly as it was.
final class ShowNotesLinkifyTests: XCTestCase {

    struct FoundLink: Equatable {
        let text: String
        let url: String
    }

    /// Each run whose `.link` is set, in order, with its text and its address.
    private func links(in text: AttributedString) -> [FoundLink] {
        text.runs.compactMap { run in
            guard let url = run.link else { return nil }
            return FoundLink(text: String(text[run.range].characters), url: url.absoluteString)
        }
    }

    // MARK: - Linking

    func test_linkify_bareHTTPS_getsExactlyThatLink() {
        let out = AttributedString("Notes at https://example.com/ep1 today").linkingBareAddresses()
        XCTAssertEqual(links(in: out), [FoundLink(text: "https://example.com/ep1", url: "https://example.com/ep1")])
    }

    func test_linkify_wwwAndEmail_getWebAndMailto() throws {
        let found = links(in: AttributedString("Visit www.example.org or write hi@example.org").linkingBareAddresses())
        XCTAssertEqual(found.map(\.text), ["www.example.org", "hi@example.org"])
        // The system's detector picks the web scheme for a bare `www.` (https on iOS 27, http on older systems); either opens.
        let web = try XCTUnwrap(found.first.flatMap { URL(string: $0.url) })
        XCTAssertTrue(["http", "https"].contains(web.scheme), web.absoluteString)
        XCTAssertEqual(web.host, "www.example.org")
        XCTAssertEqual(found.last?.url, "mailto:hi@example.org")
    }

    func test_linkify_trailingPunctuation_isNotPartOfTheLink() {
        let out = AttributedString("See https://example.com.").linkingBareAddresses()
        XCTAssertEqual(links(in: out).map(\.text), ["https://example.com"])
    }

    func test_linkify_nonASCIIPrefix_linksExactlyTheAddress() {
        let out = AttributedString("Café 🎙️ naïve — https://example.com/a").linkingBareAddresses()
        XCTAssertEqual(links(in: out).map(\.text), ["https://example.com/a"])
    }

    /// The notes' CSS paints only `<a>` runs in the link color and every other run in the body color, so a bare address that only
    /// gained `.link` read as plain text on the iOS 27.2 simulator (2026-12-06): it opened on a tap, but nothing showed it was a link.
    @MainActor
    func test_linkify_bareAddress_looksLikeTheNotesOwnLinks() throws {
        let notes = "<p>Read <a href=\"https://feed.example.com/a\">the essay</a> or https://bare.example.com/b today.</p>"
            .htmlAttributedString().linkingBareAddresses()
        let linkRuns = notes.runs.filter { $0.link != nil }
        XCTAssertEqual(linkRuns.count, 2, "the written link and the bare address are both links")
        let written = try XCTUnwrap(linkRuns.first?.uiKit.foregroundColor, "the notes' CSS colors a written link")
        let bare = try XCTUnwrap(linkRuns.last?.uiKit.foregroundColor, "a bare address gets a color of its own, not the body's")
        XCTAssertEqual(Self.rgba(bare), Self.rgba(written))
        XCTAssertNotNil(linkRuns.first?.uiKit.underlineStyle, "the importer underlines a written link")
        XCTAssertEqual(linkRuns.last?.uiKit.underlineStyle, linkRuns.first?.uiKit.underlineStyle, "and a bare one the same way")
    }

    private static func rgba(_ color: UIColor) -> [Int] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { Int(($0 * 255).rounded()) }
    }

    // MARK: - What it leaves alone

    func test_linkify_existingLink_isLeftAlone() throws {
        var input = AttributedString("Show https://bare.example.com here")
        let range = try XCTUnwrap(input.range(of: "https://bare.example.com"))
        input[range].link = URL(string: "https://original.example.com")
        XCTAssertEqual(links(in: input.linkingBareAddresses()).map(\.url), ["https://original.example.com"])
    }

    func test_linkify_disallowedScheme_isNotLinked() {
        XCTAssertTrue(links(in: AttributedString("ftp://files.example.com/x").linkingBareAddresses()).isEmpty)
    }

    func test_linkify_noAddresses_returnsEqualValue() {
        let input = AttributedString("Just words.")
        XCTAssertEqual(input.linkingBareAddresses(), input)
    }

    func test_linkify_overImportLimit_returnsInputUnchanged() {
        let input = AttributedString(String(repeating: "a", count: String.showNotesImportByteLimit) + " https://example.com")
        XCTAssertEqual(input.linkingBareAddresses(), input)
    }
}
