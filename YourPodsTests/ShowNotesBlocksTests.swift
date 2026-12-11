// YourPodsTests/ShowNotesBlocksTests.swift
import XCTest
@testable import YourPods

/// The rule for `text.descriptionHtml`. Each row: the HTML, the strings it sends, and the HTML those strings come back as when each
/// is translated to "<n>" (its 1-based position).
final class ShowNotesBlocksTests: XCTestCase {
    private func numbered(_ count: Int) -> [String] { (0..<count).map { "<\($0 + 1)>" } }

    func test_blocks_followTheSpecRule() {
        let cases: [(name: String, html: String, strings: [String], rendered: String)] = [
            ("paragraphs", "<p>Hello world</p><p>Second</p>", ["Hello world", "Second"], "<p>&lt;1&gt;</p><p>&lt;2&gt;</p>"),
            ("br splits a block and is kept", "<p>One<br>Two</p>", ["One", "Two"], "<p>&lt;1&gt;<br>&lt;2&gt;</p>"),
            ("inline markup is dropped, its text kept", "<p>Some <b>bold</b> and <em>em</em> <span>text</span></p>",
             ["Some bold and em text"], "<p>&lt;1&gt;</p>"),
            ("an anchor splits its block and keeps href target rel",
             #"<p>Read <a href="https://x.example/a?b=1&amp;c=2" target="_blank" rel="noopener" class="c">the post</a> today.</p>"#,
             ["Read", "the post", "today."],
             #"<p>&lt;1&gt; <a href="https://x.example/a?b=1&amp;c=2" target="_blank" rel="noopener">&lt;2&gt;</a> &lt;3&gt;</p>"#),
            ("entities are decoded before and escaped after", "<p>Tom &amp; Jerry&#39;s &lt;b&gt; show</p>",
             ["Tom & Jerry's <b> show"], "<p>&lt;1&gt;</p>"),
            ("a run with no letters, or a bare URL, is kept as is", "<p>12:30</p><p>https://example.com/x</p><p>Hi</p>",
             ["Hi"], "<p>12:30</p><p>https://example.com/x</p><p>&lt;1&gt;</p>"),
            ("EDGE: a slash before the first attribute still gives the link its href", #"<p><a/href="https://x.example/">Go</a></p>"#,
             ["Go"], #"<p><a href="https://x.example/">&lt;1&gt;</a></p>"#),
            ("EDGE: two quoted attributes with no space between them are both read",
             #"<p><a href="https://x.example/"target="_blank">Go</a></p>"#, ["Go"],
             #"<p><a href="https://x.example/" target="_blank">&lt;1&gt;</a></p>"#),
            ("plain text is one bare run", "Plain notes without tags.", ["Plain notes without tags."], "&lt;1&gt;"),
            ("lists keep their containers", "<ul><li>One</li><li>Two</li></ul>", ["One", "Two"], "<ul><li>&lt;1&gt;</li><li>&lt;2&gt;</li></ul>"),
            ("EDGE: an unclosed li still ends at the next one", "<ol><li>One<li>Two</ol>", ["One", "Two"], "<ol><li>&lt;1&gt;</li><li>&lt;2&gt;</li></ol>"),
            ("EDGE: a nested block is its own; the empty outer one is dropped", "<div><p>In</p></div><blockquote>Q</blockquote>",
             ["In", "Q"], "<p>&lt;1&gt;</p><blockquote>&lt;2&gt;</blockquote>"),
            ("headings h1 to h4", "<h2>Title</h2><h4>Sub</h4>", ["Title", "Sub"], "<h2>&lt;1&gt;</h2><h4>&lt;2&gt;</h4>"),
            ("EDGE: script, style and comments are dropped whole", "<p>a</p><!-- x --><script>alert('no')</script><style>p{color:red}</style>",
             ["a"], "<p>&lt;1&gt;</p>"),
            ("EDGE: whitespace collapses and the ends are trimmed", "<p>  a\n   b  </p>", ["a b"], "<p>&lt;1&gt;</p>"),
            ("EDGE: an anchor with no text is dropped", #"<p><a href="x"><img src="y"></a>Text</p>"#, ["Text"], "<p>&lt;1&gt;</p>"),
            ("EDGE: an unclosed p ends at the next p", "<p>One<p>Two", ["One", "Two"], "<p>&lt;1&gt;</p><p>&lt;2&gt;</p>"),
            ("EDGE: a quote in an href is escaped", #"<p><a href='a"b'>link</a></p>"#, ["link"], #"<p><a href="a&quot;b">&lt;1&gt;</a></p>"#),
            ("EDGE: breaks at a block's ends are dropped", "<p><br>Mid<br></p>", ["Mid"], "<p>&lt;1&gt;</p>"),
            ("EDGE: empty notes send nothing", "  ", [], ""),
            ("EDGE: a > inside a quoted href does not end the tag", #"<p>a <a href="x?a>b">link</a> c</p>"#, ["a", "link", "c"],
             #"<p>&lt;1&gt; <a href="x?a&gt;b">&lt;2&gt;</a> &lt;3&gt;</p>"#),
            ("EDGE: a comment holding a > is dropped whole", "<p>a</p><!-- b > c --><p>d</p>", ["a", "d"], "<p>&lt;1&gt;</p><p>&lt;2&gt;</p>"),
            ("EDGE: a br ends the open link", #"<p><a href="x">one<br>two</a></p>"#, ["one", "two"],
             #"<p><a href="x">&lt;1&gt;</a><br>&lt;2&gt;</p>"#),
            // I-1: spaces at a link's edges go outside it, so words never fuse.
            ("a link's edge spaces move outside it", #"<p>Read<a href="x"> the post </a>today.</p>"#, ["Read", "the post", "today."],
             #"<p>&lt;1&gt; <a href="x">&lt;2&gt;</a> &lt;3&gt;</p>"#),
            ("EDGE: a space already outside the link is not doubled", #"<p>Read <a href="x"> the post </a> today.</p>"#,
             ["Read", "the post", "today."], #"<p>&lt;1&gt; <a href="x">&lt;2&gt;</a> &lt;3&gt;</p>"#),
            ("EDGE: a link of only spaces is one space", #"<p>a<a href="x"> </a>b</p>"#, ["a b"], "<p>&lt;1&gt;</p>"),
            ("EDGE: a link's edge spaces at a block's ends are trimmed", #"<p><a href="x"> Only </a></p>"#, ["Only"],
             #"<p><a href="x">&lt;1&gt;</a></p>"#),
            // I-2: HTML 4 named entities (the full table is checked in test_everyHTML4NamedEntityDecodes).
            ("a named entity: eacute", "<p>Caf&eacute;</p>", ["Café"], "<p>&lt;1&gt;</p>"),
            ("a named entity: euro", "<p>&euro;5 off</p>", ["€5 off"], "<p>&lt;1&gt;</p>"),
            ("a named entity: mdash", "<p>a &mdash; b</p>", ["a \u{2014} b"], "<p>&lt;1&gt;</p>"),
            ("nbsp and &#160; read as spaces", "<p>a&nbsp;b&#160;c</p>", ["a b c"], "<p>&lt;1&gt;</p>"),
            ("EDGE: a block of only nbsp is dropped", "<p>&nbsp;</p><p>&#160;</p><p>Hi</p>", ["Hi"], "<p>&lt;1&gt;</p>"),
            ("EDGE: an unknown named entity stays as written", "<p>x &foo; y</p>", ["x &foo; y"], "<p>&lt;1&gt;</p>"),
            ("EDGE: an escaped ampersand is decoded once", "<p>&amp;lt; &amp;eacute; &amp;amp;</p>", ["&lt; &eacute; &amp;"], "<p>&lt;1&gt;</p>"),
            ("a named entity in an href", #"<p><a href="x?q=caf&eacute;&amp;n=1">go</a></p>"#, ["go"],
             #"<p><a href="x?q=café&amp;n=1">&lt;1&gt;</a></p>"#),
            // What counts as a link.
            ("an anchor without an href is inline text", #"<p>See <a name="top">Top</a> now</p>"#, ["See Top now"], "<p>&lt;1&gt;</p>"),
            ("an attribute name must start at a boundary: :href", #"<p><a :href="bad" href="https://good.example/x">go</a></p>"#, ["go"],
             #"<p><a href="https://good.example/x">&lt;1&gt;</a></p>"#),
            ("an attribute name must start at a boundary: _href alone is no href", #"<p>See <a _href="bad">go</a></p>"#, ["See go"],
             "<p>&lt;1&gt;</p>"),
            // Pins for output the current rules already give (a regression would be a behaviour change).
            ("uppercase tags and attributes", #"<P>See <A HREF="https://e.example/a" TARGET="_blank">it</A><BR>Two</P>"#, ["See", "it", "Two"],
             #"<p>&lt;1&gt; <a href="https://e.example/a" target="_blank">&lt;2&gt;</a><br>&lt;3&gt;</p>"#),
            ("a nested list: the inner list is a sibling of the li", "<ul><li>a<ul><li>b</li></ul></li></ul>", ["a", "b"],
             "<ul><li>&lt;1&gt;</li><ul><li>&lt;2&gt;</li></ul></ul>"),
            ("the server fixture's notes", #"<p>Deze week: waarom <a href="https://example.com/notes">de notities</a> het risico niet wegnemen.</p>"#,
             ["Deze week: waarom", "de notities", "het risico niet wegnemen."],
             #"<p>&lt;1&gt; <a href="https://example.com/notes">&lt;2&gt;</a> &lt;3&gt;</p>"#),
        ]
        for c in cases {
            let blocks = ShowNotesBlocks(html: c.html)
            XCTAssertEqual(blocks.strings, c.strings, c.name)
            XCTAssertEqual(blocks.render(numbered(c.strings.count)), c.rendered, c.name)
        }
    }

    /// The 252 names of HTML 4.01 (Latin-1, symbols, special) with their code points, from Python's
    /// `html.entities.name2codepoint`, an oracle independent of the production table.
    private static let html4Entities = """
        quot:22 amp:26 lt:3C gt:3E nbsp:A0 iexcl:A1 cent:A2 pound:A3 curren:A4 yen:A5 brvbar:A6 sect:A7 uml:A8 copy:A9 ordf:AA
        laquo:AB not:AC shy:AD reg:AE macr:AF deg:B0 plusmn:B1 sup2:B2 sup3:B3 acute:B4 micro:B5 para:B6 middot:B7 cedil:B8
        sup1:B9 ordm:BA raquo:BB frac14:BC frac12:BD frac34:BE iquest:BF Agrave:C0 Aacute:C1 Acirc:C2 Atilde:C3 Auml:C4
        Aring:C5 AElig:C6 Ccedil:C7 Egrave:C8 Eacute:C9 Ecirc:CA Euml:CB Igrave:CC Iacute:CD Icirc:CE Iuml:CF ETH:D0 Ntilde:D1
        Ograve:D2 Oacute:D3 Ocirc:D4 Otilde:D5 Ouml:D6 times:D7 Oslash:D8 Ugrave:D9 Uacute:DA Ucirc:DB Uuml:DC Yacute:DD
        THORN:DE szlig:DF agrave:E0 aacute:E1 acirc:E2 atilde:E3 auml:E4 aring:E5 aelig:E6 ccedil:E7 egrave:E8 eacute:E9
        ecirc:EA euml:EB igrave:EC iacute:ED icirc:EE iuml:EF eth:F0 ntilde:F1 ograve:F2 oacute:F3 ocirc:F4 otilde:F5 ouml:F6
        divide:F7 oslash:F8 ugrave:F9 uacute:FA ucirc:FB uuml:FC yacute:FD thorn:FE yuml:FF OElig:152 oelig:153 Scaron:160
        scaron:161 Yuml:178 fnof:192 circ:2C6 tilde:2DC Alpha:391 Beta:392 Gamma:393 Delta:394 Epsilon:395 Zeta:396 Eta:397
        Theta:398 Iota:399 Kappa:39A Lambda:39B Mu:39C Nu:39D Xi:39E Omicron:39F Pi:3A0 Rho:3A1 Sigma:3A3 Tau:3A4 Upsilon:3A5
        Phi:3A6 Chi:3A7 Psi:3A8 Omega:3A9 alpha:3B1 beta:3B2 gamma:3B3 delta:3B4 epsilon:3B5 zeta:3B6 eta:3B7 theta:3B8
        iota:3B9 kappa:3BA lambda:3BB mu:3BC nu:3BD xi:3BE omicron:3BF pi:3C0 rho:3C1 sigmaf:3C2 sigma:3C3 tau:3C4 upsilon:3C5
        phi:3C6 chi:3C7 psi:3C8 omega:3C9 thetasym:3D1 upsih:3D2 piv:3D6 ensp:2002 emsp:2003 thinsp:2009 zwnj:200C zwj:200D
        lrm:200E rlm:200F ndash:2013 mdash:2014 lsquo:2018 rsquo:2019 sbquo:201A ldquo:201C rdquo:201D bdquo:201E dagger:2020
        Dagger:2021 bull:2022 hellip:2026 permil:2030 prime:2032 Prime:2033 lsaquo:2039 rsaquo:203A oline:203E frasl:2044
        euro:20AC image:2111 weierp:2118 real:211C trade:2122 alefsym:2135 larr:2190 uarr:2191 rarr:2192 darr:2193 harr:2194
        crarr:21B5 lArr:21D0 uArr:21D1 rArr:21D2 dArr:21D3 hArr:21D4 forall:2200 part:2202 exist:2203 empty:2205 nabla:2207
        isin:2208 notin:2209 ni:220B prod:220F sum:2211 minus:2212 lowast:2217 radic:221A prop:221D infin:221E ang:2220
        and:2227 or:2228 cap:2229 cup:222A int:222B there4:2234 sim:223C cong:2245 asymp:2248 ne:2260 equiv:2261 le:2264
        ge:2265 sub:2282 sup:2283 nsub:2284 sube:2286 supe:2287 oplus:2295 otimes:2297 perp:22A5 sdot:22C5 lceil:2308
        rceil:2309 lfloor:230A rfloor:230B lang:2329 rang:232A loz:25CA spades:2660 clubs:2663 hearts:2665 diams:2666
        """

    func test_everyHTML4NamedEntityDecodes() throws {
        let pairs = Self.html4Entities.split(whereSeparator: \.isWhitespace).map { $0.split(separator: ":") }
        XCTAssertEqual(pairs.count, 252)
        for pair in pairs {
            let name = String(pair[0])
            let scalar = try XCTUnwrap(UInt32(pair[1], radix: 16).flatMap { Unicode.Scalar($0) }, name)
            let decoded = String(Character(scalar))
            // A Unicode space reads as a space after the whitespace rule (nbsp, ensp, emsp, thinsp).
            let expected = decoded.allSatisfy(\.isWhitespace) ? " " : decoded
            XCTAssertEqual(ShowNotesBlocks(html: "<p>a&\(name);b</p>").strings, ["a\(expected)b"], "&\(name);")
        }
    }

    /// A document of stray "<" is one text run, found in linear time. The second document has a ">" at the very end, so a
    /// scan for the end of each "<" tag would run to it every time: quadratic. A "<" that a letter, "/", "!" or "?" does not follow
    /// opens no tag, so nothing is scanned. Quadratic rescans take seconds at this size; linear takes milliseconds.
    func test_strayAngleBrackets_areTextInLinearTime() {
        let documents: [(name: String, html: String)] = [
            ("no > anywhere", String(repeating: "a <", count: 20_000)),
            ("a > at the very end", String(repeating: "a < ", count: 20_000) + ">"),
        ]
        for (name, html) in documents {
            var strings: [String] = []
            let elapsed = ContinuousClock().measure { strings = ShowNotesBlocks(html: html).strings }
            XCTAssertEqual(strings, [html], name)
            XCTAssertLessThan(elapsed, .seconds(1), "\(name): a stray < must not rescan the rest of the document")
        }
    }

    func test_render_isNil_whenTheCountDiffers() {
        let blocks = ShowNotesBlocks(html: "<p>One</p><p>Two</p>")
        XCTAssertNil(blocks.render(["1"]))
        XCTAssertNil(blocks.render(["1", "2", "3"]))
    }

    func test_render_ofTheOriginals_keepsEveryLink() throws {
        let blocks = ShowNotesBlocks(html: #"<p>See <a href="https://example.com/show?x=1&amp;y=2">our site</a>.</p>"#)
        let rendered = try XCTUnwrap(blocks.render(blocks.strings))
        XCTAssertTrue(rendered.contains(#"<a href="https://example.com/show?x=1&amp;y=2">our site</a>"#), rendered)
    }
}
