import XCTest
@testable import YourPods

/// The note's layout, byte for byte.
///
/// `golden-en.md` and `golden-de.md` are the copy of record for the layout. They were written by hand from the
/// spec, never generated from the builder: when the builder and a golden disagree, find out which one the spec
/// supports before touching either.
final class EpisodeExportBuilderTests: XCTestCase {

    private let base = "yourpods://episode?feed=https%3A%2F%2Ffeeds.example.com%2Fhardfork&guid=hf-0042"
    private let everySection = Set(EpisodeNoteSection.allCases)

    // MARK: - Golden notes

    func test_golden_english() throws {
        // The goldens are compared by UTF-8 bytes, because Swift's `==` calls an NFC and an NFD spelling equal.
        XCTAssertTrue(Self.sameBytes("z\u{00FC}", "z\u{00FC}"))
        XCTAssertFalse(Self.sameBytes("z\u{00FC}", "zu\u{0308}"), "the comparison tells NFC from NFD")
        let note = try build(wording: .english)
        assertSameNote(note, try golden("golden-en.md"), "golden-en.md")
        assertWellFormed(note)
    }

    func test_golden_german() throws {
        let note = try build(wording: .germanForTests)
        assertSameNote(note, try golden("golden-de.md"), "golden-de.md")
        assertWellFormed(note)
    }

    // MARK: - Sections

    /// Every section's own lines, for the table tests below.
    private let ownLines: [(section: EpisodeNoteSection, lines: [String])] = [
        (.myNotes, ["## My notes", "tags:"]),
        (.summary, ["## Summary", "**Key points**"]),
        (.topics, ["## Topics"]),
        (.moments, ["## Moments"]),
        (.chapters, ["## Chapters"]),
        (.showNotes, ["## Show notes"]),
        (.transcript, ["## Transcript", "*Source: publisher*"]),
        (.translations, ["## Summary (German)", "## Transcript (German)"]),
    ]

    func test_aSectionThatIsNotTicked_isOmittedWithItsHeading() throws {
        for (section, vanishing) in ownLines {
            let note = try build(sections: everySection.subtracting([section]))
            let present = Set(lines(note))
            for line in vanishing {
                XCTAssertFalse(present.contains(line), "\(section) is unticked but '\(line)' is still in the note")
            }
            for (other, others) in ownLines where other != section {
                for line in others {
                    XCTAssertTrue(present.contains(line), "unticking \(section) removed '\(line)'")
                }
            }
            assertWellFormed(note)
        }
    }

    func test_aSectionWithNoContent_isOmittedWithItsHeading() throws {
        let rows: [(EpisodeNoteSection, (inout EpisodeNoteContent) -> Void)] = [
            (.myNotes, { $0.notes = [] }),
            (.summary, { $0.summary = nil; $0.keyPoints = [] }),
            (.summary, { $0.summary = "  \n "; $0.keyPoints = ["  "] }),
            (.topics, { $0.topics = [] }),
            (.moments, { $0.moments = [] }),
            (.chapters, { $0.chapters = [] }),
            (.showNotes, { $0.showNotesHTML = nil }),
            (.showNotes, { $0.showNotesHTML = " \n " }),
            (.transcript, { $0.transcriptCues = [] }),
            (.translations, { $0.translations = [] }),
            (.translations, { $0.translations = [.init(section: .summary, languageCode: "de", text: " ", cues: nil)] }),
        ]
        for (section, empty) in rows {
            var content = EpisodeNoteContent.hardFork
            empty(&content)
            let note = try build(content)
            let present = Set(lines(note))
            let heading = try XCTUnwrap(ownLines.first { $0.section == section }?.lines.first)
            XCTAssertFalse(present.contains(heading), "\(section) has no content but '\(heading)' is in the note")
            assertWellFormed(note)
        }
    }

    // MARK: - The AI note

    func test_theAINote_appearsOnce_atTheFirstUltraSectionThatIsPresent() throws {
        let aiNote = "> [!info] \(EpisodeNoteWording.english.aiNote)"
        let rows: [(name: String, sections: Set<EpisodeNoteSection>, mutate: (inout EpisodeNoteContent) -> Void, under: String?)] = [
            ("all three present", everySection, { _ in }, "## Summary"),
            ("no summary text or key points", everySection, { $0.summary = nil; $0.keyPoints = [] }, "## Topics"),
            ("summary unticked", everySection.subtracting([.summary]), { _ in }, "## Topics"),
            ("no summary, no topics", everySection, { $0.summary = nil; $0.keyPoints = []; $0.topics = [] }, "## Moments"),
            ("only moments ticked", [.moments], { _ in }, "## Moments"),
            ("no Ultra content at all", everySection, { $0.summary = nil; $0.keyPoints = []; $0.topics = []; $0.moments = [] },
             "## Summary (German)"),   // T11a-M2: the fixture's translated summary carries the note when no original is present
            ("no Ultra section ticked", [.myNotes, .chapters, .transcript], { _ in }, nil),
            ("key points without a summary", everySection, { $0.summary = nil }, "## Summary"),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            row.mutate(&content)
            let note = try build(content, sections: row.sections)
            let all = lines(note)
            let hits = all.indices.filter { all[$0] == aiNote }
            XCTAssertEqual(hits.count, row.under == nil ? 0 : 1, "\(row.name): the AI note count")
            guard let under = row.under, let hit = hits.first else { continue }
            XCTAssertEqual(all[hit - 2], under, "\(row.name): the AI note sits right under its heading")
            XCTAssertEqual(all[hit - 1], "", "\(row.name): one blank line between heading and AI note")
            XCTAssertEqual(all[hit + 1], "", "\(row.name): one blank line after the AI note")
        }
    }

    // MARK: - Links

    func test_aLinkWithoutAGuid_usesTheAudioURL() throws {
        for guid in [nil, ""] as [String?] {
            var content = EpisodeNoteContent.hardFork
            content.guid = guid
            let note = try build(content)
            let audio = "url=https%3A%2F%2Fcdn.example.com%2Fhf-0042.mp3"
            XCTAssertFalse(note.contains("guid="), "guid \(String(describing: guid)): no guid parameter")
            XCTAssertTrue(note.contains("yourpods: \"yourpods://episode?feed=https%3A%2F%2Ffeeds.example.com%2Fhardfork&\(audio)\""))
            XCTAssertTrue(note.contains("[12:34](yourpods://episode?feed=https%3A%2F%2Ffeeds.example.com%2Fhardfork&\(audio)&t=754)"))
        }
    }

    func test_everyTimestampLink_carriesWholeSecondsRoundedDown() throws {
        var content = EpisodeNoteContent.hardFork
        content.chapters = [.init(start: 1800.9, title: "Late", url: nil), .init(start: .nan, title: "Broken", url: nil)]
        let note = try build(content, sections: [.chapters])
        XCTAssertTrue(lines(note).contains("- [0:00](\(base)&t=0) Broken"), "a non-finite position reads as 0")
        XCTAssertTrue(lines(note).contains("- [30:00](\(base)&t=1800) Late"))
    }

    /// One whole-seconds rule for the whole note: a position above 1e12 s (a corrupted synced value) is written as
    /// 1e12 s, `277777777:46:40` and `t=1000000000000`. The ceiling is 1e12 because that is exact in a JavaScript
    /// Number and in an `Int`; `Int.max` is not representable on the web.
    func test_aHugePosition_isClampedToTheSameCeilingForNotesAndChapters() throws {
        let ceiling = "[277777777:46:40](\(base)&t=1000000000000)"
        var content = EpisodeNoteContent.hardFork
        content.notes = [.init(seconds: 1e19, text: "n", chapter: nil, quote: nil, tags: [], createdAt: Date(timeIntervalSince1970: 1_792_058_400))]
        content.chapters = [.init(start: 1e300, title: "Huge", url: nil), .init(start: 1e12, title: "At", url: nil),
                            .init(start: 1e13, title: "Over", url: nil)]
        let all = lines(try build(content, sections: [.myNotes, .chapters]))
        XCTAssertTrue(all.contains("- \(ceiling) n"), "a note at 1e19 s")
        for title in ["Huge", "At", "Over"] {
            XCTAssertTrue(all.contains("- \(ceiling) \(title)"), "a chapter at or above 1e12 s: \(title)")
        }
    }

    // MARK: - Transcript

    func test_anUntimedTranscript_hasOneParagraphPerCueAndNoTimestamps() throws {
        var content = EpisodeNoteContent.hardFork
        content.transcriptCues = ["Line one.", "Line two.", "Line three."].map {
            EpisodeNoteCue(start: 0, duration: 0, text: $0, speaker: nil)
        }
        let all = lines(try build(content, sections: [.transcript]))
        let start = try XCTUnwrap(all.firstIndex(of: "*Source: publisher*"))
        let paragraphs = all[(start + 1)...].filter { !$0.isEmpty }
        XCTAssertEqual(paragraphs, ["Line one.", "Line two.", "Line three."])
    }

    func test_theTranscriptSourceLine_followsTheSource() throws {
        let rows: [(EpisodeNoteTranscriptSource?, String?)] = [
            (.publisher, "*Source: publisher*"), (.device, "*Source: transcribed on device*"),
            (.ultra, "*Source: YourPods Ultra*"), (nil, nil),
        ]
        for (source, expected) in rows {
            var content = EpisodeNoteContent.hardFork
            content.transcriptSource = source
            let all = lines(try build(content, sections: [.transcript]))
            XCTAssertEqual(all.filter { $0.hasPrefix("*Source") }, expected.map { [$0] } ?? [], "source \(String(describing: source))")
        }
    }

    // MARK: - Properties and header

    func test_theTagsProperty_needsMyNotesTickedAndTagsPresent() throws {
        let withTags = try build(sections: [.myNotes])
        XCTAssertTrue(withTags.contains("tags:\n  - follow-up\n  - ai\n  - elections\nexported:"), "distinct, first-seen order")

        XCTAssertFalse(try build(sections: [.chapters]).contains("tags:"), "My notes unticked")

        var untagged = EpisodeNoteContent.hardFork
        untagged.notes = untagged.notes.map {
            .init(seconds: $0.seconds, text: $0.text, chapter: $0.chapter, quote: $0.quote, tags: [], createdAt: $0.createdAt)
        }
        XCTAssertFalse(try build(untagged).contains("tags:"), "no tags")
    }

    func test_propertiesAreOmittedWhenTheyHaveNoValue() throws {
        let rows: [(name: String, key: String, mutate: (inout EpisodeNoteContent) -> Void)] = [
            ("empty podcast", "podcast:", { $0.podcastTitle = "  " }),
            ("empty episode", "episode:", { $0.episodeTitle = "" }),
            ("no date", "published:", { $0.published = nil }),
            ("zero duration", "duration:", { $0.durationSeconds = 0 }),
            ("unknown duration", "duration:", { $0.durationSeconds = nil }),
            ("zero season", "season:", { $0.season = 0 }),
            ("no season", "season:", { $0.season = nil }),
            ("zero number", "episode_number:", { $0.episodeNumber = 0 }),
            ("no number", "episode_number:", { $0.episodeNumber = nil }),
            ("no page", "link:", { $0.link = nil }),
            ("page is not http(s)", "link:", { $0.link = "ftp://example.com/x" }),
            ("no audio", "audio:", { $0.audio = "" }),
            ("no feed", "feed:", { $0.feed = "" }),
            ("no cover", "cover:", { $0.cover = nil }),
            ("cover is not http(s)", "cover:", { $0.cover = "file:///tmp/x.jpg" }),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            row.mutate(&content)
            let frontMatter = lines(try build(content)).prefix { $0 != "tags:" && !$0.hasPrefix("exported:") }
            XCTAssertFalse(frontMatter.contains { $0.hasPrefix(row.key) }, "\(row.name): '\(row.key)' should be absent")
            XCTAssertTrue(frontMatter.contains { $0.hasPrefix("yourpods:") }, "\(row.name): the other keys stay")
        }
    }

    func test_propertyValues() throws {
        let note = lines(try build())
        for line in ["published: 2026-10-14", "duration: \"1:02:13\"", "season: 3", "episode_number: 42", "exported: 2026-10-17",
                     "podcast: \"Hard Fork\"", "episode: \"The AI Election\"", "yourpods: \"\(base)\""] {
            XCTAssertTrue(note.contains(line), "missing '\(line)'")
        }
        let durations: [(Int, String)] = [(59, "0:00:59"), (2530, "0:42:10"), (3600, "1:00:00"), (100_000, "27:46:40")]
        for (seconds, text) in durations {
            var content = EpisodeNoteContent.hardFork
            content.durationSeconds = seconds
            XCTAssertTrue(lines(try build(content)).contains("duration: \"\(text)\""), "\(seconds) s")
        }
    }

    func test_theHeaderLine_dropsAMissingPartWithItsSeparator() throws {
        let open = "[Open in YourPods](\(base))"
        let rows: [(name: String, mutate: (inout EpisodeNoteContent) -> Void, expected: String)] = [
            ("complete", { _ in }, "**Hard Fork** \u{00B7} 2026-10-14 \u{00B7} 1:02:13 \u{00B7} \(open)"),
            ("no duration", { $0.durationSeconds = nil }, "**Hard Fork** \u{00B7} 2026-10-14 \u{00B7} \(open)"),
            ("no date, no duration", { $0.published = nil; $0.durationSeconds = 0 }, "**Hard Fork** \u{00B7} \(open)"),
            ("no podcast", { $0.podcastTitle = "" }, "2026-10-14 \u{00B7} 1:02:13 \u{00B7} \(open)"),
            ("only the link", { $0.podcastTitle = ""; $0.published = nil; $0.durationSeconds = nil }, open),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            row.mutate(&content)
            let all = lines(try build(content))
            let title = try XCTUnwrap(all.firstIndex(of: "# The AI Election"), row.name)
            XCTAssertEqual(all[title + 1], "", row.name)
            XCTAssertEqual(all[title + 2], row.expected, row.name)
        }
    }

    func test_exportedFollowsTheDeviceZone_andPublishedIsAlwaysUTC() throws {
        // 2026-10-14T01:30Z is still the 13th in Los Angeles; 2026-10-14T23:30Z is already the 15th in Auckland.
        // 2026-10-18T02:30Z is the 17th in Los Angeles.
        let rows: [(zone: String, exported: String)] = [
            ("America/Los_Angeles", "2026-10-17"), ("UTC", "2026-10-18"), ("Pacific/Auckland", "2026-10-18"),
        ]
        for row in rows {
            for published in [1_791_941_400.0, 1_792_020_600.0] {
                var content = EpisodeNoteContent.hardFork
                content.published = Date(timeIntervalSince1970: published)
                let all = lines(try build(content, zone: row.zone))
                XCTAssertTrue(all.contains("exported: \(row.exported)"), "\(row.zone): exported")
                XCTAssertTrue(all.contains("published: 2026-10-14"), "\(row.zone): published stays the UTC date")
            }
        }
    }

    func test_feedText_isEscapedWhereItLands() throws {
        var content = EpisodeNoteContent.hardFork
        content.podcastTitle = "Say \"hi\" \\ there"
        content.episodeTitle = "Why #1 *really* matters_\nSecond line"
        let all = lines(try build(content))
        XCTAssertTrue(all.contains("podcast: \"Say \\\"hi\\\" \\\\ there\""), "YAML string escaping")
        XCTAssertTrue(all.contains("episode: \"Why #1 *really* matters_ Second line\""), "a title is one line, and YAML does not escape Markdown")
        XCTAssertTrue(all.contains("# Why \\#1 \\*really\\* matters\\_ Second line"), "the heading escaper")
        XCTAssertTrue(all.contains { $0.hasPrefix("**Say \"hi\" \\\\ there** \u{00B7} ") }, "the body escaper in the header")
    }

    // MARK: - Section formats

    func test_myNotes_formats() throws {
        let t0 = Date(timeIntervalSince1970: 1_792_058_400)
        func note(_ seconds: Double, _ text: String, chapter: String? = nil, quote: String? = nil, tags: [String] = [],
                  at created: Date = t0) -> EpisodeNoteContent.Note {
            .init(seconds: seconds, text: text, chapter: chapter, quote: quote, tags: tags, createdAt: created)
        }
        let rows: [(name: String, note: EpisodeNoteContent.Note, expected: String)] = [
            ("a bookmark", note(61, ""), "- [1:01](\(base)&t=61)"),
            ("a bookmark in a chapter", note(61, "  ", chapter: "Intro"), "- [1:01](\(base)&t=61) \u{00B7} *Intro*"),
            ("plain text", note(3600.9, "Hello"), "- [1:00:00](\(base)&t=3600) Hello"),
            ("the chapter goes on the first line", note(5, "One\nTwo", chapter: "Polls"),
             "- [0:05](\(base)&t=5) One \u{00B7} *Polls*\n  Two"),
            ("a blank line inside the text", note(5, "One\n\n\n\nTwo"), "- [0:05](\(base)&t=5) One\n\n  Two"),
            ("windows line endings", note(5, "One\r\nTwo\r\n"), "- [0:05](\(base)&t=5) One\n  Two"),
            ("a quote", note(5, "Hi", quote: " the\nquote "), "- [0:05](\(base)&t=5) Hi\n  > \"the quote\""),
            ("a quote and tags, no text", note(5, "", quote: "q", tags: ["a", "b"]), "- [0:05](\(base)&t=5)\n  > \"q\"\n  #a #b"),
            ("escaping", note(5, "see #1 and [x] and *y*"), "- [0:05](\(base)&t=5) see \\#1 and \\[x\\] and \\*y\\*"),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            content.notes = [row.note]
            let all = try build(content, sections: [.myNotes])
            XCTAssertTrue(all.contains("## My notes\n\n\(row.expected)\n"), "\(row.name): expected\n\(row.expected)\nin\n\(all)")
        }
    }

    func test_myNotes_areSortedByPositionThenCreationTime() throws {
        func at(_ minutes: Int) -> Date { Date(timeIntervalSince1970: 1_792_058_400 + Double(minutes) * 60) }
        var content = EpisodeNoteContent.hardFork
        content.notes = [
            .init(seconds: 20, text: "c", chapter: nil, quote: nil, tags: [], createdAt: at(1)),
            .init(seconds: 10, text: "b2", chapter: nil, quote: nil, tags: [], createdAt: at(9)),
            .init(seconds: 10, text: "b1", chapter: nil, quote: nil, tags: [], createdAt: at(2)),
            .init(seconds: 5, text: "a", chapter: nil, quote: nil, tags: [], createdAt: at(5)),
            .init(seconds: 10, text: "b0", chapter: nil, quote: nil, tags: [], createdAt: at(2)),
        ]
        let items = lines(try build(content, sections: [.myNotes])).filter { $0.hasPrefix("- ") }
        XCTAssertEqual(items.compactMap(lastWord), ["a", "b1", "b0", "b2", "c"],
                       "5 s, then 10 s by creation time (ties keep input order), then 20 s")
    }

    func test_topics_useAnEnDashInEachRangeAndACommaBetweenParts() throws {
        let all = lines(try build(sections: [.topics]))
        let heading = try XCTUnwrap(all.first { $0.hasPrefix("### Polling models") })
        XCTAssertEqual(heading.unicodeScalars.filter { $0 == "\u{2013}" }.count, 2)
        XCTAssertFalse(heading.contains("]-["), "never a hyphen-minus between the two times")
        XCTAssertTrue(heading.contains("(\(base)&t=1082), [41:10]"), "parts are joined by a comma and a space")
        XCTAssertTrue(all.contains("### Turnout \u{00B7} [20:00](\(base)&t=1200)\u{2013}[25:30](\(base)&t=1530)"), "a topic without a summary has no body")
    }

    func test_topicsKeepTheServersOrder_momentsAndChaptersAreSortedByStart() throws {
        var content = EpisodeNoteContent.hardFork
        content.topics = [.init(title: "Z", summary: nil, parts: [(10, 20)]), .init(title: "A", summary: nil, parts: [(1, 2)])]
        content.moments = [.init(start: 30, title: "m30b", quote: nil), .init(start: 5, title: "m5", quote: nil), .init(start: 30, title: "m30a", quote: nil)]
        content.chapters = [.init(start: 90, title: "c90", url: nil), .init(start: 0, title: "c0", url: nil), .init(start: 45, title: "c45", url: nil)]
        let all = lines(try build(content, sections: [.topics, .moments, .chapters]))
        XCTAssertEqual(all.filter { $0.hasPrefix("### ") }.map { String($0.dropFirst(4).prefix(1)) }, ["Z", "A"])
        XCTAssertEqual(all.filter { $0.hasPrefix("- ") && $0.contains("**") }.compactMap(lastWord), ["**m5**", "**m30b**", "**m30a**"],
                       "moments sort by start; equal starts keep input order")
        XCTAssertEqual(all.filter { $0.hasPrefix("- ") && !$0.contains("**") }.compactMap(lastWord), ["c0", "c45", "c90"])
    }

    func test_chapterLinks_areHTTPOnly() throws {
        let rows: [(url: String?, expected: String)] = [
            ("https://a.example/x", "[T](https://a.example/x)"),
            ("HTTP://A.example/x", "[T](HTTP://A.example/x)"),
            ("https://a.example/a b(c)", "[T](https://a.example/a%20b%28c%29)"),
            ("https://a.example/x\n![[Daily]]", "[T](https://a.example/x%0A!%5B%5BDaily%5D%5D)"),
            ("http://[::1]/a[b]", "[T](http://[::1]/a%5Bb%5D)"),
            ("https://a.example/`b\\c<d>\te", "[T](https://a.example/%60b%5Cc%3Cd%3E%09e)"),
            ("ftp://a.example/x", "T"),
            ("javascript:alert(1)", "T"),
            ("mailto:a@example.com", "T"),
            ("", "T"),
            (nil, "T"),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            content.chapters = [.init(start: 0, title: "T", url: row.url)]
            let all = lines(try build(content, sections: [.chapters]))
            XCTAssertTrue(all.contains("- [0:00](\(base)&t=0) \(row.expected)"), "url \(String(describing: row.url))")
        }
    }

    /// A chapter with no title and a web link uses the encoded link as its text (escaped as text); with no web link it
    /// is the bare timestamp line.
    func test_aChapterWithNoTitle_usesItsWebLinkAsTheText_orHasNoText() throws {
        let rows: [(title: String, url: String?, expected: String)] = [
            ("", "https://a.example/x_y", "- [0:00](\(base)&t=0) [https://a.example/x\\_y](https://a.example/x_y)"),
            (" \n ", "https://a.example/x_y", "- [0:00](\(base)&t=0) [https://a.example/x\\_y](https://a.example/x_y)"),
            ("", "https://a.example/a b", "- [0:00](\(base)&t=0) [https://a.example/a%20b](https://a.example/a%20b)"),
            ("", "ftp://a.example/x_y", "- [0:00](\(base)&t=0)"),
            ("", "", "- [0:00](\(base)&t=0)"),
            ("", nil, "- [0:00](\(base)&t=0)"),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            content.chapters = [.init(start: 0, title: row.title, url: row.url)]
            let note = try build(content, sections: [.chapters])
            XCTAssertTrue(lines(note).contains(row.expected), "title \(row.title.debugDescription), url \(String(describing: row.url)): expected\n\(row.expected)\nin\n\(note)")
            assertWellFormed(note)
        }
    }

    func test_moments_withAndWithoutAQuote() throws {
        var content = EpisodeNoteContent.hardFork
        content.moments = [.init(start: 61, title: "A_b", quote: "say \"x\""), .init(start: 62, title: "B", quote: nil),
                           .init(start: 63, title: "", quote: "only a quote")]
        let all = lines(try build(content, sections: [.moments]))
        XCTAssertTrue(all.contains("- [1:01](\(base)&t=61) **A\\_b**: \"say \"x\"\""))
        XCTAssertTrue(all.contains("- [1:02](\(base)&t=62) **B**"))
        XCTAssertTrue(all.contains("- [1:03](\(base)&t=63) \"only a quote\""))
    }

    func test_summary_keepsParagraphsAndOmitsAnEmptyKeyPointsBlock() throws {
        var content = EpisodeNoteContent.hardFork
        content.summary = "First  \r\n\r\n\r\n\r\nSecond   "
        content.keyPoints = []
        let note = try build(content, sections: [.summary])
        XCTAssertTrue(note.contains("\n\nFirst\n\nSecond\n"), note)
        XCTAssertFalse(note.contains("Key points"))
        assertWellFormed(note)
    }

    func test_showNotes_goThroughTheConverter() throws {
        var content = EpisodeNoteContent.hardFork
        content.showNotesHTML = "<p>A &amp; B</p>"
        XCTAssertEqual(EpisodeNoteHTML.markdown(from: "<p>A &amp; B</p>"), "A & B")
        XCTAssertTrue(try build(content, sections: [.showNotes]).contains("## Show notes\n\nA & B\n"))
    }

    // MARK: - Translations

    func test_translations_comeAfterEveryOriginal_inSectionOrder_withLanguageHeadings() throws {
        var content = EpisodeNoteContent.hardFork
        let cues = [EpisodeNoteCue(start: 0, duration: 4, text: "Hallo.", speaker: nil)]
        content.translations = [
            .init(section: .transcript, languageCode: "de", text: nil, cues: cues),
            .init(section: .summary, languageCode: "fr", text: "Bonjour.", cues: nil),
            .init(section: .summary, languageCode: "de", text: "Hallo Welt.", cues: nil),
            .init(section: .chapters, languageCode: "de", text: nil, cues: nil),
        ]
        let all = lines(try build(content))
        let headings = all.filter { $0.hasPrefix("## ") }
        XCTAssertEqual(headings, ["## My notes", "## Summary", "## Topics", "## Moments", "## Chapters", "## Show notes", "## Transcript",
                                  "## Summary (French)", "## Summary (German)", "## Transcript (German)"],
                       "originals first; then translations by original section, languages in input order; an empty one is skipped")
        XCTAssertEqual(all.filter { $0.hasPrefix("*Source") }.count, 1, "a translated transcript has no source line")
        XCTAssertEqual(all.filter { $0.hasPrefix("> [!info]") }.count, 1, "the AI note is not repeated under a translation")
    }

    func test_translations_areIncludedWhenTicked_evenIfTheirOriginalIsNot() throws {
        let note = lines(try build(sections: [.translations]))
        XCTAssertTrue(note.contains("## Summary (German)"))
        XCTAssertTrue(note.contains("## Transcript (German)"))
        XCTAssertFalse(note.contains("## Summary"))
    }

    /// T11a-M2: AI disclosure does not depend on the original rows. With no original Ultra block in the note, the callout goes
    /// under the first translated Ultra heading (summary, topics, moments), once.
    func test_translations_carryTheAINote_whenNoOriginalUltraBlockIsEmitted() throws {
        let callout = "> [!info] " + EpisodeNoteWording.english.aiNote
        func translated(_ sections: [EpisodeNoteSection]) -> EpisodeNoteContent {
            var content = EpisodeNoteContent.hardFork
            content.translations = sections.map { .init(section: $0, languageCode: "de", text: "Text \($0.rawValue).", cues: nil) }
            return content
        }
        // Only translations are ticked: the callout sits under the first translated Ultra heading, with the heading first.
        let first = lines(try build(translated([.moments, .summary, .topics, .showNotes]), sections: [.translations]))
        XCTAssertEqual(first.filter { $0 == callout }.count, 1)
        let summary = try XCTUnwrap(first.firstIndex(of: "## Summary (German)"))
        XCTAssertEqual(Array(first[summary...].prefix(5)), ["## Summary (German)", "", callout, "", "Text summary."],
                       "the heading, then the callout, then the translated text")

        // No translated summary: the first translated Ultra heading in note order is the topics one.
        let topics = lines(try build(translated([.moments, .topics]), sections: [.translations]))
        XCTAssertEqual(topics.filter { $0 == callout }.count, 1)
        XCTAssertEqual(topics[try XCTUnwrap(topics.firstIndex(of: "## Topics (German)")) + 2], callout)

        // Translated chapters and show notes are not AI text: no callout.
        let plain = lines(try build(translated([.chapters, .showNotes]), sections: [.translations]))
        XCTAssertFalse(plain.contains(callout))

        // An original Ultra block is in the note: the callout stays under it, and none is added under a translation.
        let withOriginal = lines(try build(translated([.summary, .topics]), sections: [.summary, .translations]))
        XCTAssertEqual(withOriginal.filter { $0 == callout }.count, 1)
        XCTAssertEqual(withOriginal[try XCTUnwrap(withOriginal.firstIndex(of: "## Summary")) + 2], callout)
    }

    // MARK: - Wording

    func test_everyWordingField_isUsedWhereItBelongs() throws {
        let marked = EpisodeNoteWording(
            myNotes: "W-myNotes", summary: "W-summary", keyPoints: "W-keyPoints", topics: "W-topics", moments: "W-moments",
            chapters: "W-chapters", showNotes: "W-showNotes", transcript: "W-transcript", openIn: "W-openIn", aiNote: "W-aiNote",
            sourcePublisher: "W-publisher", sourceDevice: "W-device", sourceUltra: "W-ultra",
            languageName: { "L-\($0)" })
        let note = Set(lines(try build(wording: marked)))
        for line in ["## W-myNotes", "## W-summary", "**W-keyPoints**", "## W-topics", "## W-moments", "## W-chapters",
                     "## W-showNotes", "## W-transcript", "> [!info] W-aiNote", "*W-publisher*",
                     "## W-summary (L-de)", "## W-transcript (L-de)"] {
            XCTAssertTrue(note.contains(line), "missing '\(line)'")
        }
        XCTAssertTrue(try build(wording: marked).contains("\u{00B7} [W-openIn](\(base))\n"))
        for (source, text) in [(EpisodeNoteTranscriptSource.device, "*W-device*"), (.ultra, "*W-ultra*")] {
            var content = EpisodeNoteContent.hardFork
            content.transcriptSource = source
            XCTAssertTrue(lines(try build(content, wording: marked)).contains(text))
        }
    }

    func test_spacesAtTheEndOfALine_neverReachTheOutput() throws {
        let padded = EpisodeNoteWording(
            myNotes: "My notes \t", summary: "Summary  ", keyPoints: "Key points", topics: "Topics ", moments: "Moments",
            chapters: "Chapters", showNotes: "Show notes", transcript: "Transcript", openIn: "Open in YourPods ",
            aiNote: "AI note.  ", sourcePublisher: "Source: publisher  ", sourceDevice: "d", sourceUltra: "u",
            languageName: { $0 + " " })
        let note = try build(wording: padded)
        assertWellFormed(note)
        XCTAssertTrue(lines(note).contains("## My notes"))
        XCTAssertTrue(lines(note).contains("*Source: publisher*"))
    }

    func test_aNoBreakSpaceInTheWording_isKept() throws {
        // French puts U+00A0 before a colon. It is text, not whitespace to collapse or trim.
        var french = EpisodeNoteWording.english
        french = EpisodeNoteWording(
            myNotes: french.myNotes, summary: french.summary, keyPoints: french.keyPoints, topics: french.topics,
            moments: french.moments, chapters: french.chapters, showNotes: french.showNotes, transcript: french.transcript,
            openIn: french.openIn, aiNote: french.aiNote, sourcePublisher: "Source\u{00A0}: \u{00E9}diteur",
            sourceDevice: french.sourceDevice, sourceUltra: french.sourceUltra, languageName: french.languageName)
        let line = try XCTUnwrap(lines(try build(wording: french)).first { $0.hasPrefix("*Source") })
        XCTAssertEqual(Array(line.unicodeScalars), Array("*Source\u{00A0}: \u{00E9}diteur*".unicodeScalars))
    }

    func test_englishWording_namesLanguagesInEnglish() {
        XCTAssertEqual(EpisodeNoteWording.english.languageName("de"), "German")
        XCTAssertEqual(EpisodeNoteWording.english.languageName("fr"), "French")
        XCTAssertEqual(EpisodeNoteWording.english.languageName("zz-not-a-language"), "zz-not-a-language", "an unknown code is returned as it came")
    }

    func test_wordingEquality_coversTheStringsAndIgnoresTheClosure() {
        XCTAssertEqual(EpisodeNoteWording.english, .english)
        XCTAssertNotEqual(EpisodeNoteWording.english, .germanForTests)
        let renamed = EpisodeNoteWording(
            myNotes: "My notes", summary: "Summary", keyPoints: "Key points", topics: "Topics", moments: "Moments",
            chapters: "Chapters", showNotes: "Show notes", transcript: "Transcript", openIn: "Open in YourPods",
            aiNote: EpisodeNoteWording.english.aiNote, sourcePublisher: "Source: publisher",
            sourceDevice: "Source: transcribed on device", sourceUltra: "Source: YourPods Ultra", languageName: { _ in "?" })
        XCTAssertEqual(renamed, .english, "only languageName differs")
    }

    func test_contentEquality_comparesTopicParts() {
        let a = EpisodeNoteContent.Topic(title: "T", summary: nil, parts: [(1, 2), (3, 4)])
        XCTAssertEqual(a, .init(title: "T", summary: nil, parts: [(1, 2), (3, 4)]))
        XCTAssertNotEqual(a, .init(title: "T", summary: nil, parts: [(1, 2), (3, 5)]))
        XCTAssertNotEqual(a, .init(title: "T", summary: nil, parts: [(1, 2)]))
        XCTAssertEqual(EpisodeNoteContent.hardFork, .hardFork)
    }

    // MARK: - Templater

    /// Templater, with "Trigger Templater on new file creation" on, runs `<% … %>` in every new file as
    /// JavaScript, and the exported note is a new file. Prose never holds `<%` any more, because its `<` is the
    /// entity `&lt;`. The builder's last step breaks every `<%` that is left with a zero-width space,
    /// wherever the text came from: the properties, a code span, a fenced block, and a `<%` followed by a combining
    /// mark.
    func test_aTemplaterTag_isBrokenInEveryPlaceTheNoteHoldsText() throws {
        var content = EpisodeNoteContent.hardFork
        content.podcastTitle = "Show <% tp.show %>"
        content.episodeTitle = "Title <%* tR += 1 %>"
        content.summary = "Summary <% tp.summary %> text"
        content.notes = [.init(seconds: 5, text: "my <% tp.note %> note\nsecond <%\u{0301} line", chapter: nil, quote: nil, tags: [],
                               createdAt: Date(timeIntervalSince1970: 1_792_058_400))]
        content.showNotesHTML = "<p>Run <code>&lt;% tp.code %&gt;</code> and <code>&lt;%\u{0301} x</code></p><pre>&lt;%* tp.pre %&gt;</pre>"
        let note = try build(content)
        // A literal search by UTF-16 code unit: `contains` compares characters, and `%` plus a combining mark is one.
        XCTAssertNil(note.range(of: "<%", options: .literal), "a Templater opening tag is left in the note")
        let broken = "<\u{200B}%"
        let all = lines(note)
        let expected = [
            "podcast: \"Show \(broken) tp.show %>\"",
            "episode: \"Title \(broken)* tR += 1 %>\"",
            "# Title &lt;%\\* tR += 1 %\\>",
            "**Show &lt;% tp.show %\\>** \u{00B7} 2026-10-14 \u{00B7} 1:02:13 \u{00B7} [Open in YourPods](\(base))",
            "Summary &lt;% tp.summary %\\> text",
            "- [0:05](\(base)&t=5) my &lt;% tp.note %\\> note",
            "  second &lt;%\u{0301} line",
            "Run `\(broken) tp.code %>` and `\(broken)\u{0301} x`",
            "\(broken)* tp.pre %>",
        ]
        for line in expected {
            XCTAssertTrue(all.contains { $0.contains(line) }, "missing '\(line)'")
        }
        assertSameNote(EpisodeNoteBuilder.build(.hardFork, sections: everySection, wording: .english, linkBase: .app,
                                                exportedOn: Self.exportInstant, timeZone: try XCTUnwrap(TimeZone(identifier: Self.exportZone))),
                       try golden("golden-en.md"), "golden-en.md, a note with no `<%` is untouched")
    }

    /// The pass is one search over the finished note, so no field can miss it, and this pins that: `<%` is seeded into
    /// every text the builder writes (the properties and links, the tags, every note field, the summary and key points,
    /// topics, moments, chapters (title and link), the show notes (text, link, code and pre), the transcript (cues and
    /// speakers), every translated text and every wording string), and the whole note holds none, for each transcript source.
    func test_aTemplaterTag_seededInEveryTextTheBuilderWrites_isBrokenInTheWholeNote() throws {
        let seed = "<% tp.x %>"
        func seeded(_ name: String) -> String { "\(name) \(seed)" }
        func broken(_ text: String) -> String { text.replacingOccurrences(of: "<%", with: "<\u{200B}%", options: .literal) }
        let html = "<p>\(seeded("html").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")) "
            + "<a href=\"https://s.example/&lt;%x\">link &lt;% t</a> <code>&lt;% c</code></p><pre>&lt;% p</pre>"
        var content = EpisodeNoteContent(podcastTitle: seeded("podcast"), episodeTitle: seeded("episode"), feed: "https://feeds.example/\(seed)")
        content.published = Date(timeIntervalSince1970: 1_791_941_400)
        content.durationSeconds = 100
        content.link = "https://example.com/\(seed)"
        content.audio = "https://cdn.example/\(seed).mp3"
        content.guid = seeded("guid")
        content.cover = "https://cdn.example/\(seed).jpg"
        content.notes = [.init(seconds: 5, text: seeded("note"), chapter: seeded("note chapter"), quote: seeded("note quote"),
                               tags: [seeded("tag"), "<%x"], createdAt: Date(timeIntervalSince1970: 1_792_058_400))]
        content.summary = seeded("summary")
        content.keyPoints = [seeded("key point")]
        content.topics = [.init(title: seeded("topic"), summary: seeded("topic summary"), parts: [(1, 2)])]
        content.moments = [.init(start: 3, title: seeded("moment"), quote: seeded("moment quote"))]
        content.chapters = [.init(start: 4, title: seeded("chapter"), url: "https://chapter.example/\(seed)"),
                            .init(start: 5, title: "", url: "https://chapter.example/\(seed)")]
        content.showNotesHTML = html
        content.transcriptCues = [.init(start: 0, duration: 5, text: seeded("cue"), speaker: seeded("speaker"))]
        content.translations = [
            .init(section: .summary, languageCode: "de", text: seeded("translated summary"), cues: nil),
            .init(section: .chapters, languageCode: "de", text: seeded("translated chapters"), cues: nil),
            .init(section: .showNotes, languageCode: "de", text: html, cues: nil),
            .init(section: .transcript, languageCode: "de", text: nil,
                  cues: [.init(start: 0, duration: 5, text: seeded("translated cue"), speaker: seeded("translated speaker"))]),
        ]
        let wording = EpisodeNoteWording(
            myNotes: seeded("W-myNotes"), summary: seeded("W-summary"), keyPoints: seeded("W-keyPoints"), topics: seeded("W-topics"),
            moments: seeded("W-moments"), chapters: seeded("W-chapters"), showNotes: seeded("W-showNotes"),
            transcript: seeded("W-transcript"), openIn: seeded("W-openIn"), aiNote: seeded("W-aiNote"),
            sourcePublisher: seeded("W-publisher"), sourceDevice: seeded("W-device"), sourceUltra: seeded("W-ultra"),
            languageName: { "L-\($0) <% tp.x %>" })
        let sources: [(EpisodeNoteTranscriptSource, String)] = [(.publisher, wording.sourcePublisher), (.device, wording.sourceDevice), (.ultra, wording.sourceUltra)]
        for (source, sourceLine) in sources {
            content.transcriptSource = source
            let note = try build(content, wording: wording)
            XCTAssertNil(note.range(of: "<%", options: .literal), "a Templater opening tag is left in the note (source \(source))")
            let all = Set(lines(note))
            let expected = ["## " + broken(wording.myNotes), "## " + broken(wording.summary), "**" + broken(wording.keyPoints) + "**",
                            "## " + broken(wording.topics), "## " + broken(wording.moments), "## " + broken(wording.chapters),
                            "## " + broken(wording.showNotes), "## " + broken(wording.transcript), "> [!info] " + broken(wording.aiNote),
                            "*" + broken(sourceLine) + "*", "## " + broken(wording.summary) + " (" + broken(seeded("L-de")) + ")"]
            for line in expected {
                XCTAssertTrue(all.contains(line), "missing '\(escapedScalars(line))' (source \(source))")
            }
            XCTAssertNotNil(note.range(of: "tags:\n  - \"tag \(broken(seed))\"\n  - \"\(broken("<%x"))\"\n", options: .literal), "the tags in the YAML (source \(source))")
            assertWellFormed(note)
        }
    }

    // MARK: - Tags

    /// A stored tag is not trusted to be a plain YAML scalar or an Obsidian tag, because a synced note can carry any
    /// string. A tag is plain when it is non-empty, does not start with `-`, and every scalar is a letter, a mark or
    /// a number (general category L, M or N) or `_`, `-` or `/`. A plain tag is `#tag` in the body. In the YAML it is
    /// written bare only when YAML reads it as the same string: its first scalar is a letter and it is not one of
    /// `y n yes no on off true false null` (ASCII letters in any case). Every other plain tag is quoted in the YAML.
    /// Any other tag is quoted in the YAML and is escaped text with no `#` in the body.
    func test_tags_plainOnesStayTags_andEveryOtherOneIsQuotedAndEscaped() throws {
        let nfd = "cafe\u{0301}"
        let rows: [(tag: String, yaml: String, body: String)] = [
            ("ai", "  - ai", "#ai"),
            ("follow-up", "  - follow-up", "#follow-up"),
            ("snake_case", "  - snake_case", "#snake_case"),
            ("x/y", "  - x/y", "#x/y"),
            ("nope", "  - nope", "#nope"),
            (nfd, "  - " + nfd, "#" + nfd),                       // a combining mark is allowed, and the bytes stay as they are
            ("true", "  - \"true\"", "#true"),                    // YAML reads these bare as a boolean, null, number or date
            ("Yes", "  - \"Yes\"", "#Yes"),
            ("NULL", "  - \"NULL\"", "#NULL"),
            ("n", "  - \"n\"", "#n"),
            ("2026", "  - \"2026\"", "#2026"),
            ("2026-10-14", "  - \"2026-10-14\"", "#2026-10-14"),
            ("0x1f", "  - \"0x1f\"", "#0x1f"),
            ("1e3", "  - \"1e3\"", "#1e3"),
            ("_x", "  - \"_x\"", "#_x"),
            ("note:", "  - \"note:\"", "note:"),
            ("#x", "  - \"#x\"", "\\#x"),
            ("a[b]", "  - \"a[b]\"", "a\\[b\\]"),
            ("-", "  - \"-\"", "\\-"),
            ("-x", "  - \"-x\"", "-x"),
            ("<img src=x>", "  - \"<img src=x>\"", "&lt;img src=x\\>"),
            ("two words", "  - \"two words\"", "two words"),
            ("a\nb", "  - \"a\\nb\"", "a b"),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            content.notes = [.init(seconds: 5, text: "n", chapter: nil, quote: nil, tags: [row.tag], createdAt: Date(timeIntervalSince1970: 1_792_058_400))]
            let note = try build(content, sections: [.myNotes])
            let all = lines(note)
            // Byte for byte: Swift's `==` treats an NFC and an NFD spelling as equal.
            XCTAssertTrue(all.contains { $0.unicodeScalars.elementsEqual(row.yaml.unicodeScalars) }, "YAML line for \(row.tag.debugDescription)")
            XCTAssertTrue(all.contains { $0.unicodeScalars.elementsEqual(("  " + row.body).unicodeScalars) }, "body line for \(row.tag.debugDescription)")
            assertWellFormed(note)
        }
        var mixed = EpisodeNoteContent.hardFork
        mixed.notes = [.init(seconds: 5, text: "n", chapter: nil, quote: nil, tags: ["ai", "note:", "#x"], createdAt: Date(timeIntervalSince1970: 1_792_058_400))]
        XCTAssertTrue(lines(try build(mixed, sections: [.myNotes])).contains("  #ai note: \\#x"), "plain and other tags share one body line")
    }

    /// YAML 1.1 and 1.2 resolve some bare scalars to a boolean, null, number or date, and a synced string must come
    /// back as the same string. In the YAML only, a plain tag is quoted unless its first scalar is a letter and it is
    /// not one of `y n yes no on off true false null`, compared with ASCII letters case-insensitively. The body keeps
    /// `#tag`. A fold of non-ASCII letters would quote `yeſ` (its upper case is `YES`), which is not a reserved word.
    func test_tags_aPlainTagThatYAMLWouldReadAsAnotherType_isQuotedInTheYAMLOnly() throws {
        func cased(_ word: String) -> [String] {
            let swapped = String(word.enumerated().map { $0.offset % 2 == 0 ? Character($0.element.uppercased()) : $0.element })
            return [word, word.uppercased(), word.prefix(1).uppercased() + word.dropFirst(), swapped]
        }
        let reserved = ["y", "n", "yes", "no", "on", "off", "true", "false", "null"].flatMap(cased)
        let bare = ["yess", "nul", "nullable", "no-op", "onward", "offer", "trueish", "falsey", "yeah", "ai", "x/y", "\u{FF34}rue", "ye\u{017F}"]
        let quotedByShape = ["2026", "2026-10-14", "0x1f", "1e3", "_x", "-", "9lives", "\u{0301}x"]
        let created = Date(timeIntervalSince1970: 1_792_058_400)
        for (tag, isBare) in reserved.map({ ($0, false) }) + bare.map({ ($0, true) }) + quotedByShape.map({ ($0, false) }) {
            var content = EpisodeNoteContent.hardFork
            content.notes = [.init(seconds: 5, text: "n", chapter: nil, quote: nil, tags: [tag], createdAt: created)]
            let all = lines(try build(content, sections: [.myNotes]))
            let yaml = isBare ? "  - " + tag : "  - " + EpisodeNoteText.yamlString(tag)
            XCTAssertTrue(all.contains { $0.unicodeScalars.elementsEqual(yaml.unicodeScalars) }, "YAML line for \(tag.debugDescription): expected \(escapedScalars(yaml))")
            if tag != "-" {   // "-" is not a plain tag: the body writes it escaped, with no hash
                XCTAssertTrue(all.contains { $0.unicodeScalars.elementsEqual(("  #" + tag).unicodeScalars) }, "body line for \(tag.debugDescription)")
            }
        }
    }

    /// An empty tag is left out of both the YAML list and the body line. A whitespace-only tag is not plain: it is quoted
    /// in the YAML and left out of the body line, so it never becomes a blank line or a `#`.
    func test_tags_anEmptyOrBlankTag_neverBecomesABlankLineOrAHash() throws {
        let created = Date(timeIntervalSince1970: 1_792_058_400)
        let rows: [(tag: String, yaml: [String])] = [("", []), (" ", ["  - \" \""]), ("\t", ["  - \"\\t\""]), ("\n", ["  - \"\\n\""])]
        for row in rows {
            for nextToAPlainTag in [false, true] {
                var content = EpisodeNoteContent.hardFork
                content.notes = [.init(seconds: 5, text: "n", chapter: nil, quote: nil, tags: nextToAPlainTag ? [row.tag, "ai"] : [row.tag], createdAt: created)]
                let note = try build(content, sections: [.myNotes])
                let all = lines(note)
                let items = row.yaml + (nextToAPlainTag ? ["  - ai"] : [])
                let name = "tag \(row.tag.debugDescription)\(nextToAPlainTag ? " next to ai" : " alone")"
                XCTAssertEqual(Array(all.drop { $0 != "tags:" }.dropFirst().prefix { $0.hasPrefix("  - ") }), items, "\(name): the YAML list")
                XCTAssertEqual(all.contains("tags:"), !items.isEmpty, "\(name): the tags property")
                XCTAssertEqual(all.filter { $0.hasPrefix("  #") }, nextToAPlainTag ? ["  #ai"] : [], "\(name): the body tags")
                XCTAssertTrue(note.hasSuffix("&t=5) n\n" + (nextToAPlainTag ? "  #ai\n" : "")), "\(name): the note item ends with its text or its plain tag")
                assertWellFormed(note)
            }
        }
    }

    /// Swift's `String` equality, `Set<String>` and `Dictionary` keys use canonical equivalence, so "caf\u{00E9}" (NFC)
    /// and "cafe\u{0301}" (NFD) are one tag there. The web compares code units, so they are two tags on both clients:
    /// tags are distinct by their Unicode scalars, each keeps its own bytes, and a repeat of the same bytes is still one
    /// tag. `XCTAssertEqual` on `String` cannot tell the two apart, so this test compares scalars.
    func test_tags_areDistinctByUnicodeScalars_soAnNFCAndAnNFDSpellingAreTwoTags() throws {
        let nfc = "caf\u{00E9}", nfd = "cafe\u{0301}"
        XCTAssertEqual(nfc, nfd, "precondition: Swift calls these two strings equal")
        XCTAssertNotEqual(nfc.unicodeScalars.map(\.value), nfd.unicodeScalars.map(\.value), "precondition: their scalars differ")
        let created = Date(timeIntervalSince1970: 1_792_058_400)
        var content = EpisodeNoteContent.hardFork
        content.notes = [
            .init(seconds: 5, text: "a", chapter: nil, quote: nil, tags: [nfc], createdAt: created),
            .init(seconds: 6, text: "b", chapter: nil, quote: nil, tags: [nfd, nfc, nfd], createdAt: created),
        ]
        func scalars(_ lines: [String]) -> [[UInt32]] { lines.map { $0.unicodeScalars.map(\.value) } }
        let all = lines(try build(content, sections: [.myNotes]))
        let yaml = all.drop { $0 != "tags:" }.dropFirst().prefix { $0.hasPrefix("  - ") }
        XCTAssertEqual(scalars(Array(yaml)), scalars(["  - " + nfc, "  - " + nfd]), "two YAML items in first-seen order, each with its own scalars")
        let body = all.filter { $0.hasPrefix("  #") }
        XCTAssertEqual(scalars(body), scalars(["  #" + nfc, "  #" + nfd + " #" + nfc + " #" + nfd]), "each note keeps its own tags and their scalars")
    }

    // MARK: - Whitespace

    /// The show notes are trimmed with `EpisodeNoteText`'s whitespace set, the one the web copies. A trailing U+0085
    /// and a leading U+FEFF are text there, so they are kept; a no-break space is whitespace, so it goes.
    func test_showNotes_areTrimmedWithTheExportWhitespaceSet() throws {
        let rows: [(html: String, written: String)] = [
            ("<p>x&#133;</p>", "x\u{0085}"),
            ("<p>&#xFEFF;x</p>", "\u{FEFF}x"),
            ("<p>x\u{00A0}</p>", "x"),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            content.showNotesHTML = row.html
            let note = try build(content, sections: [.showNotes])
            XCTAssertNotNil(note.range(of: "## Show notes\n\n" + row.written + "\n", options: .literal), "\(row.html.debugDescription) is written as \(row.written.debugDescription)")
        }
    }

    // MARK: - Scalars, not characters

    /// The web reads code units. Swift's `Character` fuses a space or a CR with a combining mark that follows it and
    /// a prepend scalar (U+0600) with a space that follows it, Foundation's non-literal search does the same, and
    /// `hasPrefix` compares characters, so a rule written on characters disagrees with the web exactly there. Every
    /// rule the note shares with the web reads Unicode scalars. Each row puts U+0301 (or U+0600) where a character
    /// would swallow the scalar the rule is about, and the lines are compared by scalars.
    func test_sharedRules_readUnicodeScalars_notCharacters() throws {
        let mark = "\u{0301}"
        let rows: [(name: String, mutate: (inout EpisodeNoteContent) -> Void, expected: [String])] = [
            ("a space run before a mark is one space", { $0.episodeTitle = "A  \(mark)B" }, ["episode: \"A \(mark)B\""]),
            ("a space before a mark is trimmed at the start", { $0.episodeTitle = " \(mark)B" }, ["episode: \"\(mark)B\""]),
            ("a CR before a mark is a line break", { $0.episodeTitle = "A\r\(mark)B" }, ["episode: \"A \(mark)B\""]),
            ("a CRLF before a mark is one line break",
             { $0.notes = [.init(seconds: 5, text: "x\r\n\(mark)y", chapter: nil, quote: nil, tags: [], createdAt: Date(timeIntervalSince1970: 1_792_058_400))] },
             ["- [0:05](\(base)&t=5) x", "  \(mark)y"]),
            ("a space before a mark is trimmed in a multi-line field", { $0.summary = " \(mark)x" }, ["\(mark)x"]),
            ("a space after a prepend scalar is trimmed in a multi-line field", { $0.summary = "x\u{0600} " }, ["x\u{0600}"]),
            ("a line break before a mark is a line break in a multi-line field", { $0.summary = "a\n\(mark)b" }, ["a", "\(mark)b"]),
            ("a page link whose slashes are followed by a mark is http", { $0.link = "http://\(mark)x" }, ["link: \"http://\(mark)x\""]),
            ("a chapter link whose slashes are followed by a mark is http", { $0.chapters = [.init(start: 0, title: "T", url: "https://\(mark)x")] },
             ["- [0:00](\(base)&t=0) [T](https://\(mark)x)"]),
        ]
        for row in rows {
            var content = EpisodeNoteContent.hardFork
            row.mutate(&content)
            let note = try build(content)
            XCTAssertTrue(containsRun(row.expected, in: lines(note)), "\(row.name): expected \(row.expected.map(escapedScalars))")
            assertWellFormed(note)
        }

        // A prepend scalar and the space after it are one character, and that character is not a space.
        let e = EpisodeNoteWording.english
        let padded = EpisodeNoteWording(
            myNotes: "My notes\u{0600} ", summary: e.summary, keyPoints: e.keyPoints, topics: e.topics, moments: e.moments,
            chapters: e.chapters, showNotes: e.showNotes, transcript: e.transcript, openIn: e.openIn, aiNote: e.aiNote,
            sourcePublisher: e.sourcePublisher, sourceDevice: e.sourceDevice, sourceUltra: e.sourceUltra, languageName: e.languageName)
        let note = try build(wording: padded)
        XCTAssertTrue(containsRun(["## My notes\u{0600}"], in: lines(note)), "the space after a prepend scalar is a trailing space")
        assertWellFormed(note)
    }

    // MARK: - The golden input

    /// `golden-input.json` is what the web feeds its own builder to compare with the goldens. It is written by
    /// hand, and this test decodes it through a mirror of the model and compares the result with the fixture
    /// behind the goldens, so the two cannot drift apart without a red test here.
    func test_goldenInputJSON_saysWhatTheHardForkFixtureSays() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/episode-export/golden-input.json")
        let input = try JSONDecoder().decode(GoldenInput.self, from: Data(contentsOf: url))
        XCTAssertEqual(input.version, 1)
        XCTAssertEqual(try input.content.value(), EpisodeNoteContent.hardFork)
        // Synthesized `==` calls an NFC and an NFD spelling equal; the German texts must have the same scalars.
        func translatedTexts(_ content: EpisodeNoteContent) -> [[UInt32]] {
            content.translations.flatMap { ([$0.text].compactMap { $0 } + ($0.cues ?? []).map(\.text)) }.map { $0.unicodeScalars.map(\.value) }
        }
        XCTAssertEqual(translatedTexts(try input.content.value()), translatedTexts(.hardFork), "the translated texts have the same scalars")
        XCTAssertEqual(input.exportedOn, Self.exportInstant.timeIntervalSince1970, "exportedOn is the build helper's instant")
        XCTAssertEqual(input.timeZone, Self.exportZone, "timeZone is the build helper's zone")
        XCTAssertEqual(input.linkBase, EpisodeNoteLinkBase.app.prefix)
        XCTAssertEqual(input.sections, EpisodeNoteSection.allCases.map(\.rawValue), "every section, in note order")
        XCTAssertEqual(input.goldens, ["golden-en.md": "en", "golden-de.md": "de"])
    }

    // MARK: - Source guard: the converter stays inside the builder

    /// `EpisodeNoteHTML.markdown(from:)` leaves `<%` as it finds it in code spans and fenced blocks, and the Templater
    /// pass is the builder's last step, over the whole note. A production caller outside the builder
    /// would write that text into a vault with nothing between it and Templater, so no production file but the
    /// builder may name the converter. Tests are exempt. The allowlist is one file: the builder runs the pass in
    /// `build`, which is where it calls the converter.
    func test_theHTMLConverter_isNamedByNoProductionFileButTheBuilder() throws {
        // The scanner's own rows: a guard whose pattern cannot fire is not evidence.
        let rows: [(source: String, named: Bool)] = [
            ("let md = EpisodeNoteHTML.markdown(from: html)", true),
            ("let md = EpisodeNoteHTML\n    .markdown(from: html)", true),
            ("descriptions.map(EpisodeNoteHTML.markdown)", true),
            ("EpisodeNoteHTML . markdown (from: html)", true),
            ("EpisodeNoteHTML.encodedDestination(url)", false),
            ("EpisodeNoteHTML.markdownExtra(from: html)", false),
            ("let markdown = description", false),
        ]
        for row in rows {
            XCTAssertEqual(Self.namesTheConverter(row.source), row.named, row.source.debugDescription)
        }

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var scanned = 0
        var naming: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            scanned += 1
            if Self.namesTheConverter(try String(contentsOf: url, encoding: .utf8)) {
                naming.append(String(url.path.dropFirst(root.path.count + 1)))
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the scan found \(scanned) Swift files: wrong root?")
        XCTAssertEqual(naming.sorted(), ["Services/EpisodeExport/EpisodeNoteBuilder.swift"],
                       "only the builder may name EpisodeNoteHTML.markdown(from:), because only it ends with the Templater pass")
    }

    /// The call, a call broken over lines, and a reference to the function (`.map(EpisodeNoteHTML.markdown)`).
    private static func namesTheConverter(_ source: String) -> Bool {
        source.range(of: #"EpisodeNoteHTML\s*\.\s*markdown\b"#, options: .regularExpression) != nil
    }

    // MARK: - Helpers

    /// The export instant and the zone of every build in this class. `golden-input.json` repeats both.
    private static let exportInstant = Date(timeIntervalSince1970: 1_792_290_600)   // 2026-10-18T02:30:00Z
    private static let exportZone = "America/Los_Angeles"

    private func build(_ content: EpisodeNoteContent = .hardFork, sections: Set<EpisodeNoteSection>? = nil,
                       wording: EpisodeNoteWording = .english, zone: String = EpisodeExportBuilderTests.exportZone) throws -> String {
        EpisodeNoteBuilder.build(content, sections: sections ?? everySection, wording: wording, linkBase: .app,
                                 exportedOn: Self.exportInstant, timeZone: try XCTUnwrap(TimeZone(identifier: zone)))
    }

    private func lines(_ note: String) -> [String] { note.components(separatedBy: "\n") }

    private func lastWord(_ line: String) -> String? { line.split(separator: " ").last.map(String.init) }

    /// A line with every non-ASCII scalar written as `\u{…}`, so a failure message shows a combining mark.
    private func escapedScalars(_ line: String) -> String {
        line.unicodeScalars.map { $0.escaped(asASCII: true) }.joined()
    }

    /// Whether `run` appears in `all` as consecutive lines, compared by Unicode scalars: Swift's `==` on `String`
    /// cannot tell an NFC spelling from an NFD one.
    private func containsRun(_ run: [String], in all: [String]) -> Bool {
        guard !run.isEmpty, all.count >= run.count else { return false }
        return (0...(all.count - run.count)).contains { start in
            run.indices.allSatisfy { all[start + $0].unicodeScalars.elementsEqual(run[$0].unicodeScalars) }
        }
    }

    private func golden(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/episode-export/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Equal UTF-8 bytes. Swift's `==` on `String` is canonical equivalence, so it cannot tell an NFC spelling from an
    /// NFD one, and the notes are compared byte for byte.
    private static func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// The first differing line, because a 90-line assertion message is unreadable.
    private func assertSameNote(_ actual: String, _ expected: String, _ name: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        guard !Self.sameBytes(actual, expected) else { return }
        let a = lines(actual), e = lines(expected)
        let i = (0..<max(a.count, e.count)).first { k in
            guard a.indices.contains(k), e.indices.contains(k) else { return true }
            return !Self.sameBytes(a[k], e[k])
        } ?? 0
        let (want, got) = (e.indices.contains(i) ? e[i] : "<end of file>", a.indices.contains(i) ? a[i] : "<end of file>")
        let bytes = want == got ? "\n  (the same text with different scalars)\n  expected: \(escapedScalars(want))\n  actual:   \(escapedScalars(got))" : ""
        XCTFail("\(name) differs at line \(i + 1)\n  expected: \(want)\n  actual:   \(got)\(bytes)", file: file, line: line)
    }

    /// `\n` only, no BOM, no trailing spaces, one blank line at most, one final newline. (A show-notes
    /// `pre` is verbatim and may hold more blank lines in a row; no fixture here has one. A test that adds one must
    /// judge the blank lines outside the fence, as `EpisodeExportHTMLTests.outsideFences` does.)
    private func assertWellFormed(_ note: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(note.unicodeScalars.contains("\r"), "carriage return", file: file, line: line)
        XCTAssertFalse(note.hasPrefix("\u{FEFF}"), "byte order mark", file: file, line: line)
        XCTAssertTrue(note.hasPrefix("---\n"), "front matter first", file: file, line: line)
        XCTAssertTrue(note.hasSuffix("\n") && !note.hasSuffix("\n\n"), "exactly one final newline", file: file, line: line)
        XCTAssertFalse(note.contains("\n\n\n"), "two blank lines in a row", file: file, line: line)
        // The last scalar, not the last character: a space after a prepend scalar is part of a longer character.
        XCTAssertFalse(lines(note).contains { $0.unicodeScalars.last == " " || $0.unicodeScalars.last == "\t" }, "trailing space", file: file, line: line)
    }
}

// MARK: - Fixtures

extension EpisodeNoteContent {
    /// The fixture behind both golden notes. Notes, moments and chapters are deliberately out of order.
    static let hardFork = EpisodeNoteContent(
        podcastTitle: "Hard Fork",
        episodeTitle: "The AI Election",
        published: Date(timeIntervalSince1970: 1_791_941_400),   // 2026-10-14T01:30:00Z: the 13th in Los Angeles
        durationSeconds: 3733,
        season: 3,
        episodeNumber: 42,
        link: "https://example.com/episodes/ai-election",
        audio: "https://cdn.example.com/hf-0042.mp3",
        feed: "https://feeds.example.com/hardfork",
        guid: "hf-0042",
        cover: "https://cdn.example.com/hf-0042.jpg",
        notes: [
            .init(seconds: 754, text: "Great point about polling", chapter: "Polls",
                  quote: "the highlighted transcript line", tags: ["ai", "elections"],
                  createdAt: Date(timeIntervalSince1970: 1_792_058_820)),   // 2026-10-15T10:07:00Z
            .init(seconds: 61, text: "", chapter: "Intro", quote: nil, tags: [],
                  createdAt: Date(timeIntervalSince1970: 1_792_058_400)),   // 10:00
            .init(seconds: 754, text: "Check the [poll] numbers\nAsk Kim about the *sample* size", chapter: nil, quote: nil,
                  tags: ["follow-up", "ai"], createdAt: Date(timeIntervalSince1970: 1_792_058_700)),   // 10:05
        ],
        summary: "The hosts compare two polling models and ask why forecasts disagree.\n\nThey also discuss turnout.",
        keyPoints: ["Models weight turnout differently.", "Error bars are wider than headlines suggest."],
        topics: [
            .init(title: "Polling models", summary: "Why the models disagree.", parts: [(754, 1082), (2470, 2640)]),
            .init(title: "Turnout", summary: nil, parts: [(1200, 1530)]),
        ],
        moments: [
            .init(start: 2470, title: "Error bars", quote: nil),
            .init(start: 754, title: "The big miss", quote: "we were all wrong in 2016"),
        ],
        chapters: [
            .init(start: 312, title: "Sponsor", url: "https://sponsor.example"),
            .init(start: 0, title: "Intro", url: nil),
            .init(start: 1800.5, title: "Deep dive", url: "ftp://files.example/notes"),
        ],
        showNotesHTML: "<p>We talk polling with <a href=\"https://example.com/polls\">the pollster</a> &amp; friends.</p>"
            + "<ul><li>Read the <b>memo</b></li><li>Listen &mdash; then vote</li></ul>",
        transcriptSource: .publisher,
        transcriptCues: [
            // 0 s to 20 s: one paragraph.
            .init(start: 0, duration: 8, text: "Welcome back to the show.", speaker: nil),
            .init(start: 8, duration: 12, text: "Today we talk about polling", speaker: nil),
            .init(start: 20, duration: 10, text: "and the [sic] models behind it.", speaker: nil),
            // 65 s after a full stop: the 60 s break.
            .init(start: 65, duration: 20, text: "Here is the thing about polls,", speaker: nil),
            .init(start: 100, duration: 20, text: "they are only a snapshot,", speaker: nil),
            // 91 s into the paragraph and no full stop: the 90 s break.
            .init(start: 156, duration: 4, text: "and a snapshot can mislead", speaker: nil),
            // A speaker joins an unspeakered paragraph: it differs, so it breaks. Then Kevin to Kara breaks again.
            .init(start: 160, duration: 10, text: "Right, the error bars matter.", speaker: "Kevin"),
            .init(start: 170, duration: 5, text: "Always read the *methodology*.", speaker: "Kevin"),
            .init(start: 175, duration: 3, text: "Exactly.", speaker: "Kara"),
        ],
        translations: [
            .init(section: .transcript, languageCode: "de", text: nil, cues: [
                .init(start: 0, duration: 30, text: "Willkommen zurück zur Sendung. Heute sprechen wir über Umfragen.", speaker: nil),
                .init(start: 65, duration: 20, text: "Eine Umfrage ist nur eine Momentaufnahme.", speaker: nil),
            ]),
            .init(section: .summary, languageCode: "de",
                  text: "Die Moderatoren vergleichen zwei Umfragemodelle und fragen, warum die Prognosen abweichen.", cues: nil),
        ])
}

extension EpisodeNoteWording {
    /// The German wording, written out here so the German golden does not depend on the catalog. A strings
    /// test pins this to the conformance vectors.
    static let germanForTests = EpisodeNoteWording(
        myNotes: "Meine Notizen",
        summary: "Zusammenfassung",
        keyPoints: "Kernpunkte",
        topics: "Themen",
        moments: "Momente",
        chapters: "Kapitel",
        showNotes: "Shownotes",
        transcript: "Transkript",
        openIn: "In YourPods \u{00F6}ffnen",
        aiNote: "Von YourPods Ultra mit KI erstellt, nicht gepr\u{00FC}ft. Zeiten k\u{00F6}nnen sich verschieben, wo Werbung eingef\u{00FC}gt wird.",
        sourcePublisher: "Quelle: Anbieter",
        sourceDevice: "Quelle: auf dem Ger\u{00E4}t transkribiert",
        sourceUltra: "Quelle: YourPods Ultra",
        languageName: { code in code == "de" ? "Deutsch" : code })
}

// MARK: - golden-input.json

/// A test-only mirror of `golden-input.json`: keys are the Swift labels of `EpisodeNoteContent`, a `Date` is
/// epoch seconds, a topic part is `[start, end]`, an enum is its raw string, and `nil` is `null`.
private struct GoldenInput: Decodable {
    let version: Int
    let exportedOn: Double
    let timeZone: String
    let linkBase: String
    let sections: [String]
    let goldens: [String: String]
    let content: Content

    struct Content: Decodable {
        struct Note: Decodable {
            let seconds: Double; let text: String; let chapter: String?; let quote: String?; let tags: [String]; let createdAt: Double
        }
        struct Topic: Decodable { let title: String; let summary: String?; let parts: [[Int]] }
        struct Moment: Decodable { let start: Int; let title: String; let quote: String? }
        struct Chapter: Decodable { let start: Double; let title: String; let url: String? }
        struct Cue: Decodable { let start: Double; let duration: Double; let text: String; let speaker: String? }
        struct Translation: Decodable { let section: String; let languageCode: String; let text: String?; let cues: [Cue]? }

        let podcastTitle: String
        let episodeTitle: String
        let published: Double?
        let durationSeconds: Int?
        let season: Int?
        let episodeNumber: Int?
        let link: String?
        let audio: String?
        let feed: String
        let guid: String?
        let cover: String?
        let notes: [Note]
        let summary: String?
        let keyPoints: [String]
        let topics: [Topic]
        let moments: [Moment]
        let chapters: [Chapter]
        let showNotesHTML: String?
        let transcriptSource: String?
        let transcriptCues: [Cue]
        let translations: [Translation]

        func value() throws -> EpisodeNoteContent {
            func cue(_ c: Cue) -> EpisodeNoteCue { EpisodeNoteCue(start: c.start, duration: c.duration, text: c.text, speaker: c.speaker) }
            return EpisodeNoteContent(
                podcastTitle: podcastTitle, episodeTitle: episodeTitle,
                published: published.map { Date(timeIntervalSince1970: $0) },
                durationSeconds: durationSeconds, season: season, episodeNumber: episodeNumber,
                link: link, audio: audio, feed: feed, guid: guid, cover: cover,
                notes: notes.map {
                    .init(seconds: $0.seconds, text: $0.text, chapter: $0.chapter, quote: $0.quote, tags: $0.tags,
                          createdAt: Date(timeIntervalSince1970: $0.createdAt))
                },
                summary: summary, keyPoints: keyPoints,
                topics: try topics.map { topic in
                    .init(title: topic.title, summary: topic.summary,
                          parts: try topic.parts.map { part in
                              guard part.count == 2 else { throw GoldenInputError.badPart }
                              return (start: part[0], end: part[1])
                          })
                },
                moments: moments.map { .init(start: $0.start, title: $0.title, quote: $0.quote) },
                chapters: chapters.map { .init(start: $0.start, title: $0.title, url: $0.url) },
                showNotesHTML: showNotesHTML,
                transcriptSource: try transcriptSource.map {
                    guard let source = EpisodeNoteTranscriptSource(rawValue: $0) else { throw GoldenInputError.unknownName($0) }
                    return source
                },
                transcriptCues: transcriptCues.map(cue),
                translations: try translations.map { translation in
                    guard let section = EpisodeNoteSection(rawValue: translation.section) else {
                        throw GoldenInputError.unknownName(translation.section)
                    }
                    return .init(section: section, languageCode: translation.languageCode, text: translation.text,
                                 cues: translation.cues.map { $0.map(cue) })
                })
        }
    }
}

private enum GoldenInputError: Error { case badPart, unknownName(String) }
