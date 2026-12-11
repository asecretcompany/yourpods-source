import UIKit
import XCTest
@testable import YourPods

/// A show's description on its page: selectable, with links, and still drawn in the view's caption style (spec
/// 2026-12-06-selectable-text-design.md; whole-branch review, 2026-12-06).
final class ShowDescriptionRenderingTests: XCTestCase {

    /// The HTML import pins a 12 pt font and the label color to every run. Those would beat the view's `.font(.caption)` and
    /// `.foregroundStyle(.secondary)`: the description would stop following Dynamic Type and turn from gray to the label color.
    @MainActor
    func test_htmlDescription_keepsItsLinks_butNotTheImportsFontOrTextColor() {
        let out = "<p>Hear <a href=\"https://a.example/x\">the archive</a> or https://b.example/y today.</p>"
            .showDescriptionAttributedString()
        let runs = Array(out.runs)
        XCTAssertTrue(runs.allSatisfy { $0.uiKit.font == nil }, "the view's caption font applies, with Dynamic Type")
        XCTAssertTrue(runs.filter { $0.link == nil }.allSatisfy { $0.uiKit.foregroundColor == nil },
                      "the view's secondary style colors the text")
        let links = runs.filter { $0.link != nil }
        XCTAssertEqual(links.map { $0.link?.absoluteString }, ["https://a.example/x", "https://b.example/y"])
        XCTAssertTrue(links.allSatisfy { $0.uiKit.foregroundColor != nil }, "links keep their link color")
    }

    /// Many feeds write a plain-text description. WebKit would join its lines into one paragraph; the stripped text keeps them.
    @MainActor
    func test_plainTextDescription_keepsItsLineBreaks_andLinksBareAddresses() {
        let out = "First line.\nSecond line at https://example.com/a".showDescriptionAttributedString()
        XCTAssertEqual(String(out.characters), "First line.\nSecond line at https://example.com/a")
        XCTAssertEqual(out.runs.compactMap { $0.link?.absoluteString }, ["https://example.com/a"])
    }
}
