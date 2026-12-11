import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import YourPods

final class TranscriptExportFormatterTests: XCTestCase {
    func test_formatExtensionsAndTypeFallback() {
        XCTAssertEqual(TranscriptExportFormat.srt.fileExtension, "srt")
        XCTAssertEqual(TranscriptExportFormat.vtt.fileExtension, "vtt")
        XCTAssertEqual(TranscriptExportFormat.markdown.fileExtension, "md")
        XCTAssertEqual(TranscriptExportFormat.plainText.fileExtension, "txt")

        XCTAssertEqual(TranscriptExportDocument.contentType(for: .srt), UTType(filenameExtension: "srt") ?? .plainText)
        XCTAssertEqual(TranscriptExportDocument.contentType(for: .vtt), UTType(filenameExtension: "vtt") ?? .plainText)
        XCTAssertEqual(TranscriptExportDocument.contentType(for: .markdown), UTType(filenameExtension: "md") ?? .plainText)
        XCTAssertEqual(TranscriptExportDocument.contentType(for: .plainText), UTType(filenameExtension: "txt") ?? .plainText)
        XCTAssertEqual(TranscriptExportDocument.contentType(forExtension: "no-such-transcript-type-7f3a"), .plainText)
    }

    /// Save Podcast's Transcript File writes whatever the host serves, so the exporter
    /// takes every format the reader parses, under that format's own type.
    func test_theExporterWritesEveryFormatAPodcastServes() {
        for format in TranscriptFormat.allCases {
            let type = TranscriptExportDocument.contentType(forExtension: format.fileExtension)
            XCTAssertTrue(TranscriptExportDocument.writableContentTypes.contains(type), "\(format) as \(type)")
        }
    }

    func test_timingAndInvalidCueTable() {
        let valid = cue("ok", start: 1, duration: 2)
        let collapsedSubmillisecond = cue("tiny", start: 0.0001, duration: 0.0002)
        let cases: [(String, [TranscriptCue], Bool)] = [
            ("empty", [], false),
            ("valid", [valid], true),
            ("negative start", [cue("x", start: -0.001, duration: 1)], false),
            ("zero duration", [cue("x", start: 1, duration: 0)], false),
            ("negative duration", [cue("x", start: 1, duration: -1)], false),
            ("NaN start", [cue("x", start: .nan, duration: 1)], false),
            ("infinite duration", [cue("x", start: 1, duration: .infinity)], false),
            ("overflowing end", [cue("x", start: .greatestFiniteMagnitude, duration: .greatestFiniteMagnitude)], false),
            ("millisecond overflow", [cue("x", start: Double(Int64.max) / 1000, duration: 1)], false),
            ("positive but rounded to zero width", [collapsedSubmillisecond], false),
            ("valid submillisecond rounds to one ms", [cue("x", start: 0.0001, duration: 0.0008)], true),
            ("all cues must be valid", [valid, cue("bad", start: -1, duration: 1)], false)
        ]

        for (label, cues, expected) in cases {
            XCTAssertEqual(TranscriptExportFormatter.canExportTimedFormats(cues), expected, label)
        }
    }

    func test_srtExactBytesPreserveCueOrderAndNormalizeLineEndings() {
        let transcript = makeTranscript([
            cue("second\r\nline\r\r\nthird", start: 1.2346, duration: 1.0004),
            cue("first in time, later in record", start: 0, duration: 0.5)
        ])

        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .srt, episodeTitle: "Episode", podcastTitle: "Show"),
            "1\n00:00:01,235 --> 00:00:02,235\nsecond\nline\nthird\n\n2\n00:00:00,000 --> 00:00:00,500\nfirst in time, later in record"
        )
    }

    func test_vttExactBytesEscapeReservedTextAndKeepHeader() {
        let transcript = makeTranscript([
            cue("A & B < C > D --> E\r\n\r\nnext", start: 0.0001, duration: 1.2343)
        ])

        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .vtt, episodeTitle: "Ignored", podcastTitle: "Ignored"),
            "WEBVTT\n\n00:00:00.000 --> 00:00:01.234\nA &amp; B &lt; C &gt; D --&gt; E\nnext"
        )
    }

    func test_timestampsRoundToNearestMillisecondAndAllowHoursBeyond24() {
        let transcript = makeTranscript([
            cue("long", start: 90_061.2346, duration: 0.001)
        ])
        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .srt, episodeTitle: "", podcastTitle: ""),
            "1\n25:01:01,235 --> 25:01:01,236\nlong"
        )
    }

    func test_invalidTimedTranscriptCanStillExportMarkdownAndPlainText() {
        let transcript = makeTranscript([
            cue("untimed text\rwith a line", start: .nan, duration: .infinity)
        ])
        XCTAssertNil(TranscriptExportFormatter.format(transcript, as: .srt, episodeTitle: "Episode", podcastTitle: "Show"))
        XCTAssertNil(TranscriptExportFormatter.format(transcript, as: .vtt, episodeTitle: "Episode", podcastTitle: "Show"))
        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .markdown, episodeTitle: "Episode", podcastTitle: "Show"),
            "# Episode\n\n## Show\n\nuntimed text\nwith a line"
        )
        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .plainText, episodeTitle: "Episode", podcastTitle: "Show"),
            "untimed text\nwith a line"
        )
    }

    func test_markdownEscapesHeadingAndNormalizesTitleLineBreaks() {
        let transcript = makeTranscript([cue("spoken *text*", start: 65.8, duration: 1)])
        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .markdown, episodeTitle: "# Morning\r\n## Intrusion", podcastTitle: "A *Show*"),
            "# \\# Morning ## Intrusion\n\n## A \\*Show\\*\n\n[00:01:06] spoken *text*"
        )
    }

    func test_emptyTranscriptTextAndMarkdownKeepTheirExactSeparators() {
        let transcript = makeTranscript([cue("", start: 0, duration: 1), cue("two", start: 1, duration: 1)])
        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .plainText, episodeTitle: "", podcastTitle: ""),
            "\n\ntwo"
        )
        XCTAssertEqual(
            TranscriptExportFormatter.format(transcript, as: .markdown, episodeTitle: "Episode", podcastTitle: "Show"),
            "# Episode\n\n## Show\n\n[00:00:00] \n\n[00:00:01] two"
        )
    }

    func test_documentRetainsImmutableUTF8Payload() throws {
        let payload = Data("WEBVTT\n\nhello".utf8)
        let document = TranscriptExportDocument(payload: payload)
        XCTAssertEqual(document.payload, payload)
    }

    func test_subtitleBoundaryBlankLinesCannotSplitCueBlocks() {
        let cases: [(String, String)] = [
            ("\nspoken", "spoken"),
            ("\n\nspoken", "spoken"),
            ("spoken\n", "spoken"),
            ("spoken\n\n", "spoken"),
            (" \t\nspoken\n \t\n", "spoken"),
            ("\r\nspoken\r\n\r\n", "spoken"),
            ("\n  spoken  \n", "  spoken  ")
        ]
        for (text, payload) in cases {
            let transcript = makeTranscript([cue(text, start: 0, duration: 1), cue("tail", start: 1, duration: 1)])
            XCTAssertEqual(
                TranscriptExportFormatter.format(transcript, as: .srt, episodeTitle: "Episode", podcastTitle: "Show"),
                "1\n00:00:00,000 --> 00:00:01,000\n" + payload + "\n\n2\n00:00:01,000 --> 00:00:02,000\ntail",
                text.debugDescription
            )
            XCTAssertEqual(
                TranscriptExportFormatter.format(transcript, as: .vtt, episodeTitle: "Episode", podcastTitle: "Show"),
                "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\n" + payload + "\n\n00:00:01.000 --> 00:00:02.000\ntail",
                text.debugDescription
            )
            let normalizedText = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            XCTAssertEqual(
                TranscriptExportFormatter.format(transcript, as: .plainText, episodeTitle: "Episode", podcastTitle: "Show"),
                normalizedText + "\n\ntail"
            )
            XCTAssertEqual(
                TranscriptExportFormatter.format(transcript, as: .markdown, episodeTitle: "Episode", podcastTitle: "Show"),
                "# Episode\n\n## Show\n\n[00:00:00] " + normalizedText + "\n\n[00:00:01] tail"
            )
        }
    }

    func test_markdownPreservesLiteralClosingHeadingHashGroups() {
        let transcript = makeTranscript([cue("spoken", start: 0, duration: 1)])
        let cases: [(String, String, String, String)] = [
            ("Episode #", "Show ##", "Episode \\#", "Show \\#\\#"),
            ("Episode ###  ", "Show #\t", "Episode \\#\\#\\#  ", "Show \\#\t"),
            ("Episode#", "Show ## inside", "Episode#", "Show ## inside")
        ]
        for (episode, podcast, escapedEpisode, escapedPodcast) in cases {
            XCTAssertEqual(
                TranscriptExportFormatter.format(transcript, as: .markdown, episodeTitle: episode, podcastTitle: podcast),
                "# " + escapedEpisode + "\n\n## " + escapedPodcast + "\n\n[00:00:00] spoken"
            )
        }
    }

    /// A speaker's name is for reading only (the web does the same): it is in no export and no search hit.
    func test_speakerNames_areNeitherExportedNorSearched() {
        let transcript = Transcript(items: [
            TranscriptItem(text: "Welcome to the show.", start: 0, duration: 2, speaker: "Maya Chen"),
            TranscriptItem(text: "Thanks for having me.", start: 2, duration: 2, speaker: "Jack Smith"),
        ], type: "application/json")
        for format in [TranscriptExportFormat.srt, .vtt, .markdown, .plainText] {
            let exported = TranscriptExportFormatter.format(transcript, as: format, episodeTitle: "Episode", podcastTitle: "Show")
            XCTAssertNotNil(exported, "control: \(format) exports")
            XCTAssertFalse(exported?.contains("Maya") ?? true, "\(format) must not carry a speaker name")
            XCTAssertFalse(exported?.contains("Jack") ?? true, "\(format) must not carry a speaker name")
        }
        XCTAssertEqual(TranscriptSearchHelper.findMatches(query: "Maya", in: transcript, isCancelled: { false }), [])
        XCTAssertEqual(TranscriptSearchHelper.findMatches(query: "Welcome", in: transcript, isCancelled: { false }), [0],
                       "control: the spoken words are searched")
    }

    private func cue(_ text: String, start: TimeInterval, duration: TimeInterval) -> TranscriptCue {
        TranscriptCue(text: text, start: start, duration: duration)
    }

    private func makeTranscript(_ cues: [TranscriptCue]) -> Transcript {
        Transcript(items: cues.map(\.transcriptItem), type: "text/plain")
    }
}

// MARK: - The timed-format verdict is computed once per record (transcripts-5)

@MainActor
final class TranscriptExportAvailabilityMemoTests: XCTestCase {
    private func record(cues: Int) -> TranscriptRecord {
        TranscriptRecord(source: .publisher, episode: .init(id: .init(feedURL: "https://fixture.example/feed", guid: "one"),
            episodeTitle: "Episode", podcastTitle: "Show", feedLanguage: nil, audioURL: "https://fixture.example/audio.mp3",
            transcriptURL: nil, transcriptType: nil, durationSeconds: nil, publishedAt: nil, artworkURL: nil),
            createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: nil,
            cues: (0..<cues).map { .init(text: "cue \($0)", start: Double($0), duration: 1) })
    }

    /// The export controls ask for availability about ten times per render, and the reader renders twice a
    /// second while playing. SRT and WebVTT availability validated every cue each time.
    func test_timedFormatVerdict_isComputedOncePerSelection_notOncePerRead() {
        var checks = 0
        var ownership = TranscriptExportOwnership(windowID: UUID())
        let held = record(cues: 5_000)
        let controller = TranscriptExportController(
            currentContext: { .init(ownership: ownership, isVisible: true, isUnlocked: true, record: held) },
            format: { _, _ in nil },
            timedFormatCheck: { checks += 1; return TranscriptExportFormatter.canExportTimedFormats($0) })

        for _ in 0..<10 {
            XCTAssertEqual(controller.availability(for: .srt), .available)
            XCTAssertEqual(controller.availability(for: .vtt), .available)
            XCTAssertEqual(controller.availability(for: .markdown), .available)
        }
        XCTAssertEqual(checks, 1)

        ownership.selectionRevision &+= 1   // a different transcript was selected
        XCTAssertEqual(controller.availability(for: .srt), .available)
        XCTAssertEqual(checks, 2, "a new selection is validated again")
    }

    func test_timedFormatVerdict_stillReportsInvalidTiming() {
        let untimed = TranscriptRecord(source: .publisher, episode: record(cues: 1).episode, createdAt: Date(timeIntervalSince1970: 1),
            languageIdentifier: nil, cues: [.init(text: "no timing", start: 0, duration: 0)])
        let controller = TranscriptExportController(
            currentContext: { .init(ownership: .init(windowID: UUID()), isVisible: true, isUnlocked: true, record: untimed) },
            format: { _, _ in nil })
        XCTAssertEqual(controller.availability(for: .srt), .invalidTiming)
        XCTAssertEqual(controller.availability(for: .vtt), .invalidTiming)
        XCTAssertEqual(controller.availability(for: .plainText), .available)
    }
}
