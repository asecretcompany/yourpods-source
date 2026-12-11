import XCTest
@testable import YourPods

/// Runs the show-notes vectors against `EpisodeNoteHTML`, then the hostile-input
/// checks. The 1 MB speed test is in `EpisodeExportHTMLSpeedTests`, which the Smoke plan skips.
final class EpisodeExportHTMLTests: XCTestCase {

    private struct VectorFile: Decodable { let html: [HTMLVector] }
    private struct HTMLVector: Decodable { let name: String; let input: String; let expected: String }

    func test_html_vectors() throws {
        let vectors = try EpisodeExportVectors.decode(VectorFile.self).html
        // Exact, so a deleted vector fails here; an added vector means updating this number.
        XCTAssertEqual(vectors.count, 286, "the html group has a different number of vectors")
        XCTAssertEqual(vectors.count, Set(vectors.map(\.name)).count, "vector names must be unique so a failure names its vector")
        for vector in vectors {
            assertSameBytes(EpisodeNoteHTML.markdown(from: vector.input), vector.expected, "[html] \(vector.name)")
        }
    }

    // MARK: - Beyond the vectors

    func test_html_everyOutputLine_hasNoTrailingSpaceAndNoCarriageReturn() throws {
        for vector in try EpisodeExportVectors.decode(VectorFile.self).html {
            let output = EpisodeNoteHTML.markdown(from: vector.input)
            XCTAssertFalse(output.contains("\r"), "[html] \(vector.name): no CR")
            XCTAssertFalse(output.hasSuffix("\n"), "[html] \(vector.name): no trailing newline")
            XCTAssertFalse(output.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" },
                           "[html] \(vector.name): no C0 control but newline and tab")
            // Blank lines inside a fenced block are verbatim, so the run of blank lines is judged outside fences.
            XCTAssertFalse(Self.outsideFences(output).contains("\n\n\n"), "[html] \(vector.name): at most one blank line in a row")
            for line in output.components(separatedBy: "\n") {
                XCTAssertFalse(line.hasSuffix(" "), "[html] \(vector.name): trailing space in \(line.debugDescription)")
            }
        }
    }

    func test_html_neverTraps_onTruncatedInput() throws {
        // Every prefix of a rich description is a possible truncated feed; none may trap or hang.
        let source = try XCTUnwrap(EpisodeExportVectors.decode(VectorFile.self).html.last { $0.name == "a realistic description" }).input
        var prefix = ""
        for character in source {
            prefix.append(character)
            _ = EpisodeNoteHTML.markdown(from: prefix)
        }
        for junk in ["<", "</", "<!", "<!--", "<?", "&", "&#", "&#x", "<a href=", "<a href='", "<p><b><i><a href=\"", "<pre><", "<ul><li><ul><li>", "<script", "<script>", "</script>"] {
            _ = EpisodeNoteHTML.markdown(from: junk)
        }
    }

    func test_html_deepNesting_doesNotOverflowTheStack() {
        let depth = 5_000
        let input = String(repeating: "<ul><li>", count: depth) + "deep" + String(repeating: "</li></ul>", count: depth)
        XCTAssertTrue(EpisodeNoteHTML.markdown(from: input).hasSuffix("- deep"))
        let quotes = String(repeating: "<blockquote>", count: depth) + "q"
        XCTAssertTrue(EpisodeNoteHTML.markdown(from: quotes).hasSuffix("q"))
    }

    // MARK: - Hostile input

    /// Show notes are written by whoever runs the feed, and the note lands in the listener's vault. The oracle is
    /// Foundation's own CommonMark parser, so it is independent of this converter's rules: whatever a feed writes,
    /// the output must hold no image, no raw HTML, no link that is not http(s), no fence with an info string, no
    /// level-1 heading and no code span that Dataview would run. The parser reads bare URLs as links (a
    /// GitHub-flavoured extension, as Obsidian does), which is the point: the first oracle respelled `http` and
    /// `www.` to switch that off, and so hid a `\<` that a bare URL's autolink turns into live HTML.
    func test_html_everyVectorOutput_isInertMarkdown() throws {
        for vector in try EpisodeExportVectors.decode(VectorFile.self).html {
            assertInert(EpisodeNoteHTML.markdown(from: vector.input), "[html] \(vector.name)")
        }
    }

    func test_html_hostilePayloads_leaveNoLiveMarkup() {
        for (name, html) in Self.hostilePayloads {
            let output = EpisodeNoteHTML.markdown(from: html)
            assertInert(output, "[hostile] \(name)")
            XCTAssertFalse(output.contains("\r"), "[hostile] \(name): a CR is a line break the note must not have")
        }
    }

    /// A fixed-seed fuzz over a hostile alphabet: 10,000 documents of up to 40 pieces each (tags, entities, fences,
    /// Obsidian syntax, control characters, Templater tags).
    func test_html_randomHostileDocuments_leaveNoLiveMarkup() {
        var generator = SplitMix(seed: 20_261_017)
        for index in 0..<10_000 {
            var input = ""
            for _ in 0..<(1 + Int(generator.next() % 40)) { input += Self.fuzzPieces[Int(generator.next() % UInt64(Self.fuzzPieces.count))] }
            // One failing document is enough to read: stop there instead of printing thousands.
            guard assertInert(EpisodeNoteHTML.markdown(from: input), "[fuzz \(index)] \(input.debugDescription)") else { return }
        }
    }

    // MARK: - Helpers

    /// `output` with each fenced code block replaced by one line, so the blank lines around it are still judged.
    /// A fence is a line of three or more backticks (after any quote or list prefix); it ends at the next such line
    /// of the same length.
    private static func outsideFences(_ output: String) -> String {
        var kept: [Substring] = []
        var open: Int?
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let bare = line.drop { $0 == ">" || $0 == " " }
            let ticks = bare.allSatisfy { $0 == "`" } ? bare.count : 0
            if let length = open {
                if ticks == length { open = nil }
            } else if ticks >= 3 {
                open = ticks
                kept.append("(fenced block)")
            } else {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }

    /// Fails when `output`, read by Foundation's CommonMark parser (with its bare-URL autolinks on), holds anything
    /// a feed must not make live. Returns whether it passed.
    @discardableResult
    private func assertInert(_ output: String, _ label: String, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        // The converter's output never starts a note, but a parser treats the start of a document specially (it
        // drops a byte order mark there, which would turn a line of `U+FEFF~~~` into a fence), so a paragraph goes first.
        let markdown = "x\n\n" + output
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .full
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            XCTFail("\(label): Foundation could not read the Markdown \(markdown.debugDescription)", file: file, line: line)
            return false
        }
        for run in parsed.runs {
            var problems: [String] = []
            if run.imageURL != nil { problems.append("an image") }
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.inlineHTML) || intent.contains(.blockHTML) { problems.append("raw HTML") }
                if intent.contains(.code) {
                    // Dataview reads `innerText.trim()`, and JavaScript's `trim()` removes the export's whitespace set
                    // and U+FEFF, so the oracle skips the same scalars before it looks for `=` and `$=`.
                    let text = String(parsed[run.range].characters).unicodeScalars
                        .drop(while: { EpisodeNoteText.isWhitespace($0) || $0 == "\u{FEFF}" })
                    if text.first == "=" || text.starts(with: ["$", "="]) { problems.append("a Dataview query") }
                }
            }
            if let link = run.link, !["http", "https"].contains(link.scheme?.lowercased() ?? "") {
                problems.append("a \(link.scheme ?? "scheme-less") link")
            }
            for component in run.presentationIntent?.components ?? [] {
                switch component.kind {
                case .codeBlock(let hint) where hint != nil: problems.append("a fence with the info string \(hint ?? "")")
                case .header(let level) where level < 2: problems.append("a level \(level) heading")
                default: break
                }
            }
            if !problems.isEmpty {
                XCTFail("\(label): \(problems.joined(separator: ", ")) in \(markdown.debugDescription)", file: file, line: line)
                return false
            }
        }
        return true
    }

    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let fuzzPieces: [String] = [
        "https://x.example/a", "https://x.example", "www.x.example/p", "http://[::1]/a[b]", "https://x.example/a&lt;img src=x&gt;",
        "<code>&lt;img src=x&gt;</code>", "<code>see ![t](https://e.example/p.gif)</code>", "<a href=\"https://e.example/p.gif\">t</a>",
        "<p>", "</p>", "<div>", "<br>", "<b>", "</b>", "<i>", "</i>", "<code>", "</code>", "<pre>", "</pre>",
        "<ul>", "</ul>", "<ol>", "</ol>", "<li>", "</li>", "<blockquote>", "</blockquote>", "<hr>", "<h2>", "</h2>",
        "<a href=\"https://e.com/x\">", "<a href='https://e.com/a\nb'>", "<a href=\"https://e.com/\t\">",
        "<a href=\"https://e.com/\n![[S]]\">", "<a href=\"https://e.com/\r```\">", "<a href='https://e.com/<img\tsrc=x>'>",
        "<a href=\"javascript:alert(1)\">", "<a href=\"https://e.com/\\\">", "</a>", "<a>", "<script>", "</script>",
        "<iframe>", "</iframe>", "<!--", "-->", "<img src=x>", "&amp;", "&lt;", "&#10;", "&#13;", "&#9;", "&#x2028;",
        "&nbsp;", "&#0;", "&#33;", "&", "<", ">", "\"", "'", "`", "``", "```", "```dataviewjs", "~~~", "---", "===", "- ",
        "+ ", "# ", "#", "1. ", "2) ", "!", "![[Secret]]", "![](https://evil.example/p.gif)", "[[Secret]]", "[", "]",
        "(", ")", "*", "_", "\\", "$", "|", "> [!note]", "[x]: https://e.com", "&lt;img src=x&gt;",
        "&lt;iframe src=x&gt;", "\n", "\n\n", "\r\n", "\r", "\t", " ", "    ", "text", "word", "a", "\u{E9}", "\u{65E5}\u{672C}",
        "\u{A0}", "\u{2028}", "\u{FEFF}", "\u{0}", "\u{1}", "\u{7F}", "x=y", "= x", "$= x", "=", "%", "<%", "%>", "<%*",
        "<code>\u{A0}= x</code>", "<code>\u{3000}$= x</code>", "<code>\u{FEFF}= x</code>", "<code>\u{2028}= x</code>",
        "<a href=\"https://e.com/x\">!danger</a>", "<a href=\"https://e.com/y\">Journal|x]</a>",
    ]

    /// Hostile payloads, each named by the rule it exercises.
    private static let hostilePayloads: [(name: String, html: String)] = [
        ("pre: a fence line, an embed, escaped HTML and a dataviewjs fence",
         "<pre>safe\n```\n![[Private Note]]\n&lt;img src=\"https://evil.example/t.gif\"&gt;\n```dataviewjs\ndv.paragraph(app.vault.getName())\n```\n</pre><p>After the pre</p><h2>Next</h2><p>tail text</p>"),
        ("pre: an odd fence line", "<pre>one\n```\ntwo</pre><p>Section after</p>"),
        ("pre: an indented fence line", "<pre>x\n   ```\n![[Secret]]</pre>"),
        ("pre: a longer run of backticks", "<pre>a\n`````\n![[Secret]]\n`````\n</pre><p>after</p>"),
        ("pre in a list item", "<ol><li><pre>code\n```\nmore</pre></li></ol><p>After the list</p>"),
        ("code: a backtick closes the span, then an embed and raw HTML",
         "<p>run <code>a` ![[Private Note]] &lt;img src=\"https://evil.example/t.gif\"&gt; `b</code> done</p>"),
        ("code: a backtick, then an obsidian link",
         "<code>x` [Update now](obsidian://adv-uri?vault=Main&commandid=app%3Areload) `y</code>"),
        ("code: Dataview inline prefixes", "<p><code>= this.file.path</code> and <code>$= dv.view('x')</code></p>"),
        ("code: Dataview prefix after a nested tag", "<p><code> <b>= x</b></code></p>"),
        ("code: backticks around the content", "<p>Use <code>`git status`</code> now</p>"),
        ("code: adjacent spans", "<code>a</code><code>b</code><code>`</code><code>`</code>"),
        ("href: a newline and an embed", "<a href=\"https://a.example/x\n![[Private Note]]\">t</a>"),
        ("href: a newline and raw HTML", "<p><a href='https://a.example/x\n<img src=\"https://evil.example/t.gif\">'>t</a></p>"),
        ("href: a tab and raw HTML", "<p><a href='https://a.example/x<img\tsrc=\"https://evil.example/t.gif\">'>t</a></p>"),
        ("href: a newline, a heading and a fence", "<p>before</p><p><a href=\"https://a.example/x\n# Injected\n```\nnote swallowed\">t</a></p><p>after</p>"),
        ("href: a carriage return", "<p><a href=\"https://a.example/x\r![[Private Note]]\">t</a></p>"),
        ("href: a newline in a heading", "<h2><a href=\"https://a.example/x\n![[Private Note]]\">t</a></h2>"),
        ("href: a newline and no link text", "<p><a href=\"https://a.example/x\n![[Private Note]]\"></a></p>"),
        ("href: a newline in a quote and in a list",
         "<blockquote><a href=\"https://a.example/x\n![[Q]]\">t</a></blockquote><ul><li><a href=\"https://a.example/y\n![[L]]\">t</a></li></ul>"),
        ("href: a callout and a reference definition after a newline",
         "<p><a href=\"https://a.example/x\n> [!danger] Update now\n[x]: https://evil.example\">t</a></p>"),
        ("href: backticks before a code span", "<p><a href=\"https://e.com/\r```\">t</a> and <code>`x`</code></p>"),
        ("href: a trailing backslash", "<p><a href=\"https://x.example/a\\\">t</a> \"title\")</p>"),
        ("href: a Templater tag", "<a href=\"https://a.example/&lt;%*tR+=1%&gt;\">t</a>"),
        ("bang: before a link", "<p>Great show!<a href=\"https://evil.example/pixel.gif?id=123\">listen</a></p>"),
        ("bang: from an entity", "<p>Great show&#33;<a href=\"https://evil.example/pixel.gif?id=123\">listen</a></p>"),
        ("bang: from a span", "<p>Hi<span>!</span><a href=\"https://evil.example/p.gif\">x</a></p>"),
        ("bang: at the start of a block", "<p>!<a href=\"https://evil.example/p.gif\">x</a></p>"),
        ("bang: before a link with no text", "<p>Look!<a href=\"https://evil.example/p.gif\"></a></p>"),
        ("bang: inside bold", "<b>Wow!<a href=\"https://evil.example/p.gif\">x</a></b>"),
        ("entities that decode to Markdown characters",
         "<p>&#91;&#91;Secret&#93;&#93; &#33;&#91;&#91;S&#93;&#93; &#60;img src=x&#62; &#96;x&#96; &#36;&#36;m&#36;&#36; &#35;tag &#62; [!note]</p>"),
        ("encoded tags and double encoding", "<p>&lt;iframe src=x&gt; &amp;lt;img src=x&amp;gt; &amp;#35;tag</p>"),
        ("plain text full of Obsidian syntax",
         "![[Secret]]\n![](https://evil.example/p.gif)\n[[Secret]]\n&lt;img src=x&gt;\n```\n%% hide %%\n> [!note] x"),
        ("links with schemes other than http and https",
         "<a href=\"javascript:alert(1)\">a</a> <a href=\"obsidian://open?vault=x\">b</a> <a href=\"file:///etc/passwd\">c</a> <a href=\"data:text/html,x\">d</a> <a href=\"yourpods://episode?feed=x\">e</a> <a href=\"&#x6A;avascript:alert(1)\">f</a> <a href=\"  \tjavascript:x\">g</a> <a href=\"//evil.example\">h</a> <a href=\"http:evil\">j</a>"),
        ("line starts that would become blocks",
         "<p>[[a]] ![[b]] > [!note] [x]: https://e [^1] $$m$$ #tag `c` ~~~ ```</p><div>- item</div><div>1) x</div><div>---</div><div>===</div><div>~~~</div><div># head</div>"),
        ("elements that are dropped", "<p>a<script>alert(1)</script>b<iframe src=x>c</iframe>d<img src=y>e<svg><a href='https://x'>z</a></svg>f<object>g</object>h<style>p{}</style>i<video>j</video></p>"),
        ("control characters", "<p>a&#1;b&#27;c\u{1}d\u{7F}e&#13;f</p><pre>g&#2;h</pre>"),
        ("a link inside a link", "<a href=\"https://a.example\"><a href=\"https://b.example\">x</a></a>"),
        ("a link inside a link, the inner text ending in a bracket",
         "<a href=\"https://a.example\"><a href=\"https://b.example\">Journal|x]</a></a>"),
        ("code: Dataview prefixes after the scalars JavaScript trims",
         "<p><code>&#160;= this.file.path</code> <code>\u{3000}$= dv.view('x')</code> <code>\u{FEFF}= x</code> <code>\u{2028}$= x</code> <code>\u{A0}\u{2003}\u{FEFF} $= x</code></p>"),
        ("callout: a link whose text starts with a bang, in a quote",
         "<blockquote><a href=\"https://e.example/x\">!danger</a> Update now</blockquote>"),
        ("bare URL, then an entity-encoded image tag", "<p>https://x.example/a&lt;img src=//e.example/p.gif&gt;</p>"),
        ("www, then an entity-encoded image tag", "<p>www.x.example/a&lt;img src=//e.example/p.gif&gt;</p>"),
        ("bare host, then an entity-encoded tag", "<p>https://x.example&lt;iframe src=//e.example&gt;</p>"),
        ("bare URL, then a bang and a link", "<p>Great show https://x.example!<a href=\"https://e.example/p.gif\">t</a></p>"),
        ("www, then a bang and a link", "<p>Great show www.x.example/a!<a href=\"https://e.example/p.gif\">t</a></p>"),
        ("bare URL, then a code span of HTML", "<p>https://x.example/a<code>&lt;img src=//e.example/p.gif&gt;</code></p>"),
        ("www, then a code span of HTML", "<p>www.x.example/a<code>&lt;img src=//e.example/p.gif&gt;</code></p>"),
        ("bare URL, then a code span of image markup", "<p>https://x.example/a<code>see ![t](https://e.example/p.gif)</code></p>"),
        ("bare URL, then bold with a code span of HTML", "<p>https://x.example/a<b><code>&lt;img src=x&gt;</code></b></p>"),
        ("bare URL inside link text, then a code span of HTML", "<a href=\"https://e.example/y\">https://x.example/a<code>&lt;img src=x&gt;</code></a>"),
        ("bare URL, then a bracket and a code span of HTML", "<p>https://x.example/a[<code>&lt;img src=x&gt;</code>](u)</p>"),
        ("bare URL in a heading, then a code span of HTML", "<h2>https://x.example/a<code>&lt;img src=x&gt;</code></h2>"),
        ("bare URL, then each escaped character", "<p>https://x.example/a\\`*_[]>$#!&lt;&amp;lt; www.x.example/p\\`*_[]>$#!&lt;&amp;lt;</p>"),
        ("an IP-literal host with brackets in the path", "<a href=\"http://[::1]/a[b]![[Daily]]\">t</a>"),
        ("sixty nested links after a bang", "<p>Hi!" + String(repeating: "<a href=\"https://e.com/\n![[S]]\">", count: 60) + "x</p>"),
        ("seventeen nested quotes around a fence", String(repeating: "<blockquote>", count: 17) + "<pre>a\n```\nb</pre>"),
    ]
}
