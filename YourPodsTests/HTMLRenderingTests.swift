import XCTest
@testable import YourPods

/// Tests for HTML rendering utilities (String+HTML.swift).
/// Validates that `htmlAttributedString()` safely produces an `AttributedString`
/// and that `strippingHTML()` correctly removes tags and decodes entities.
final class HTMLRenderingTests: XCTestCase {
    
    // MARK: - strippingHTML
    
    func test_strippingHTML_removesTagsCorrectly() {
        let html = "<p>Hello <b>world</b></p>"
        let result = html.strippingHTML()
        XCTAssertEqual(result, "Hello world")
    }
    
    func test_strippingHTML_handlesEntities() {
        let html = "Tom &amp; Jerry &lt;3 &quot;cartoons&quot;"
        let result = html.strippingHTML()
        XCTAssertEqual(result, "Tom & Jerry <3 \"cartoons\"")
    }
    
    func test_strippingHTML_handlesBrTags() {
        let html = "Line 1<br/>Line 2<br>Line 3"
        let result = html.strippingHTML()
        XCTAssertTrue(result.contains("Line 1"))
        XCTAssertTrue(result.contains("Line 2"))
        XCTAssertTrue(result.contains("Line 3"))
    }
    
    func test_strippingHTML_handlesEmptyString() {
        let html = ""
        let result = html.strippingHTML()
        XCTAssertEqual(result, "")
    }
    
    // MARK: - htmlAttributedString
    
    @MainActor
    func test_htmlAttributedString_returnsValidResult_forSimpleHTML() {
        let html = "<p>Hello <b>world</b></p>"
        let result = html.htmlAttributedString()
        // Should produce a non-empty attributed string containing the text
        let plainText = String(result.characters)
        XCTAssertTrue(plainText.contains("Hello"), "Expected attributed string to contain 'Hello', got: \(plainText)")
        XCTAssertTrue(plainText.contains("world"), "Expected attributed string to contain 'world', got: \(plainText)")
    }
    
    @MainActor
    func test_htmlAttributedString_fallsBackToStripped_forEmptyString() {
        let html = ""
        let result = html.htmlAttributedString()
        // Empty input should return an empty or near-empty attributed string
        let plainText = String(result.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(plainText.isEmpty, "Expected empty result for empty input, got: '\(plainText)'")
    }
    
    // MARK: - ObjC exception safety
    
    @MainActor
    func test_htmlAttributedString_survivesObjCException() {
        // Feed intentionally malformed data that would cause WebKit to assert.
        // With the ObjC exception catcher, this should fall back to strippingHTML()
        // instead of crashing the process.
        //
        // Note: We can't easily trigger the exact snapshot-phase assertion from a test,
        // but we CAN verify the ObjCExceptionCatcher utility itself works.
        let caughtError = ObjCExceptionCatcher.catch {
            NSException(name: .genericException, reason: "test", userInfo: nil).raise()
        }
        XCTAssertNotNil(caughtError, "ObjCExceptionCatcher should convert raised NSExceptions into NSErrors")
        XCTAssertTrue(caughtError!.localizedDescription.contains("test"),
                       "Error should contain the exception reason")
    }
    
    func test_ObjCExceptionCatcher_returnsNil_whenNoException() {
        let caughtError = ObjCExceptionCatcher.catch {
            // No exception — this is fine
            _ = 1 + 1
        }
        XCTAssertNil(caughtError, "No exception means no error")
    }

    // MARK: - Show-notes import sanitizing

    /// The importer only ever sees an allow-listed rewrite. Nothing that names a URL survives except an
    /// http(s)/mailto link's href.
    func test_showNotesImportHTML_keepsTextAndWebLinks_andNothingThatLoads() {
        let cases: [(input: String, banned: String)] = [
            ("<p>Hi</p><img src='https://t.example/pixel.gif'>", "t.example"),
            ("<p style=\"background:url(https://t.example/b.png)\">Hi</p>", "t.example"),
            ("<p background=\"https://t.example/bg.png\">Hi</p>", "t.example"),
            ("<link rel=\"stylesheet\" href=\"https://t.example/s.css\"><p>Hi</p>", "t.example"),
            ("<p>Hi</p><iframe src=\"https://t.example/f\"></iframe>", "t.example"),
            ("<video poster=\"https://t.example/p.jpg\"><source src=\"https://t.example/v.mp4\"></video><p>Hi</p>", "t.example"),
            ("<style>@import url(https://t.example/i.css);</style><p>Hi</p>", "t.example"),
            ("<p>Hi</p><script>fetch('https://t.example/x')</script>", "t.example"),
            ("<p>Hi <a href=\"yourpods://action/togglePlay\">x</a></p>", "yourpods:"),
        ]
        for (input, banned) in cases {
            let out = input.showNotesImportHTML()
            XCTAssertFalse(out.contains(banned), "\(input) -> \(out)")
            XCTAssertTrue(out.contains("Hi"), "the text survives: \(out)")
        }
        XCTAssertEqual("<p>See <a href=\"https://example.com/ep\" onclick=\"x()\"><b>notes</b></a></p>".showNotesImportHTML(),
                       "<p>See <a href=\"https://example.com/ep\"><b>notes</b></a></p>")
    }

    /// Text between tags is escaped, so stray brackets can't assemble a tag the sanitizer didn't write.
    func test_showNotesImportHTML_strayBracketsCannotAssembleATag() {
        let cases = [
            "<<x>img src=https://t.example/p.gif>Hi",
            "<p>Hi<</b>img src='https://t.example/p.gif'></p>",
            "Hi <<x>a href=yourpods://action/togglePlay>tap",
        ]
        for input in cases {
            let out = input.showNotesImportHTML().lowercased()
            XCTAssertFalse(out.contains("<img"), "\(input) -> \(out)")
            XCTAssertFalse(out.contains("<a href=\"yourpods"), "\(input) -> \(out)")
            XCTAssertTrue(out.contains("hi"), "the text survives: \(out)")
        }
        XCTAssertFalse("<!DOCTYPE html><p>Hi</p>".showNotesImportHTML().contains("&lt;!"),
                       "a declaration is not turned into visible text")
    }

    /// Unclosed openers must not make the sanitizer rescan the rest of the notes once per opener: it runs on the
    /// main thread when an episode sheet opens.
    func test_showNotesImportHTML_staysLinear_forManyUnclosedOpeners() {
        let count = String.showNotesImportByteLimit / 10
        let inputs = [
            String(repeating: "<script ", count: count),
            String(repeating: "<script>x", count: count),
            String(repeating: "<a href ", count: count),
            String(repeating: "<!--x", count: count),
        ]
        for input in inputs {
            XCTAssertLessThanOrEqual(input.utf8.count, String.showNotesImportByteLimit)
            let clock = ContinuousClock()
            let elapsed = clock.measure { _ = input.showNotesImportHTML() }
            XCTAssertLessThan(elapsed, .milliseconds(500), "\(input.prefix(9))… took \(elapsed)")
        }
    }

    @MainActor
    func test_htmlAttributedString_rendersPlainText_whenNotesExceedTheImportLimit() {
        let html = "<p><b>" + String(repeating: "word ", count: String.showNotesImportByteLimit / 5 + 1) + "</b></p>"
        XCTAssertGreaterThan(html.utf8.count, String.showNotesImportByteLimit)
        XCTAssertEqual(html.htmlAttributedString(), AttributedString(html.strippingHTML()),
                       "over the limit the notes skip WebKit and render as plain text")
    }

    // MARK: - Show-notes import parity with the unsanitized WebKit import

    /// A `>` inside a quoted attribute value does not end the tag, so none of the attribute leaks as text.
    func test_showNotesImportHTML_quotedGreaterThan_doesNotEndTheTag() {
        let cases: [(input: String, expected: String)] = [
            ("<a href=\"https://x/ep\" title=\"Part 1 > Part 2\">notes</a>", "<a href=\"https://x/ep\">notes</a>"),
            ("<img alt=\"a > b\" src='https://t.example/p.gif'>Hi", "Hi"),
            ("<p title='x > y'>Hi</p>", "<p>Hi</p>"),
            ("<b>don't</b> > 2", "<b>don't</b> &gt; 2"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(input.showNotesImportHTML(), expected, input)
        }
    }

    /// A self-closed or unclosed dropped element loses only its own tag; only script and style take the rest.
    func test_showNotesImportHTML_droppedElements_selfClosedOrUnclosed_keepTheText() {
        let cases: [(input: String, expected: String)] = [
            ("<svg width=\"1\"/><p>Hi</p>", "<p>Hi</p>"),
            ("<iframe src=\"https://t.example/f\"><p>Hi</p>", "<p>Hi</p>"),
            ("<head><header>Hi</header>", "<div>Hi</div>"),
            ("<head><title>T</title></head><p>Hi</p>", "<p>Hi</p>"),
            ("<p>Hi</p><script>x", "<p>Hi</p>"),
            ("<p>Hi</p><style>x", "<p>Hi</p>"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(input.showNotesImportHTML(), expected, input)
        }
    }

    /// Block elements outside the allow-list still separate their text.
    @MainActor
    func test_htmlAttributedString_keepsBlockElementsOnSeparateLines() {
        for tag in ["section", "article", "header", "footer", "dl", "dt", "dd", "figcaption", "caption", "address"] {
            let html = "<\(tag)>Alpha</\(tag)><\(tag)>Beta</\(tag)>"
            let text = String(html.htmlAttributedString().characters)
            XCTAssertFalse(text.contains("AlphaBeta"), "\(tag): \(text.debugDescription)")
            XCTAssertTrue(text.contains("Alpha"), "\(tag): \(text.debugDescription)")
        }
    }

    func test_showNotesImportHTML_staysLinear_forUnclosedDroppedElementsAndQuotes() {
        let count = String.showNotesImportByteLimit / 10
        let inputs = [
            String(repeating: "<svg>x", count: count),
            String(repeating: "<head>x", count: count),
            String(repeating: "<a t=\"x>", count: count),
            String(repeating: "<a t='>", count: count),
        ]
        for input in inputs {
            let clock = ContinuousClock()
            let elapsed = clock.measure { _ = input.showNotesImportHTML() }
            XCTAssertLessThan(elapsed, .milliseconds(500), "\(input.prefix(9))… took \(elapsed)")
        }
    }

    // MARK: - Entity decoding order

    func test_strippingHTML_removesTagsFirst_thenDecodesEntitiesOnce() {
        let cases: [(String, String)] = [
            ("x &lt; y &amp; y &gt; z", "x < y & y > z"),
            ("&amp;lt;", "&lt;"),
            ("Don&#8217;t &hellip; &mdash; ok", "Don\u{2019}t \u{2026} \u{2014} ok"),
            ("&lt;p&gt;Escaped&lt;/p&gt; markup", "Escaped\nmarkup"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(input.strippingHTML(), expected, input)
        }
    }
}
