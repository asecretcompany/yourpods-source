import CryptoKit
import XCTest
@testable import YourPods

// MARK: - TranscriptService Parsing Tests

final class TranscriptServiceTests: XCTestCase {

    /// The speaker of each of the worker fixture's five segments (`ultra-transcript.json`); the third has none.
    private static let workerFixtureSpeakers: [String?] = ["Jack Smith", "Maya Chen", nil, "Speaker 3", "Maya Chen"]

    /// A one-cue Ultra-shaped transcript, for the tests that need a body the immutable path accepts.
    private static let oneCueJSON = #"{"version":"1.0.0","segments":[{"startTime":0,"endTime":2,"body":"Hello."}]}"#

    // MARK: - Cancellation is not a failure

    /// A fetch the reader abandons (its task was re-keyed or closed) surfaces as `URLError(.cancelled)` or a `CancellationError`.
    /// That is the app doing what it meant to, so it logs at debug; anything else stays an error.
    func test_isCancellation_readsOnlyACancellation() {
        let table: [(error: Error, isCancellation: Bool)] = [
            (URLError(.cancelled), true),
            (CancellationError(), true),
            (URLError(.timedOut), false),
            (URLError(.notConnectedToInternet), false)
        ]
        for row in table {
            XCTAssertEqual(TranscriptService.isCancellation(row.error), row.isCancellation, "\(row.error)")
        }
    }

    /// The log level is the whole point of `isCancellation`, and nothing observes a log line, so the two catches that use it are pinned
    /// by their text: a cancellation logs at debug, and the error level is kept for everything else.
    func test_theUltraFetchCatches_logACancellationAtDebug_andKeepTheErrorLevelForTheRest() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sites = [
            ("YourPods/YourPods/Services/TranscriptService.swift", "ifSelf.isCancellation(error){logger.debug(\"Transcriptfetchcancelled:\\(url)\")}else{logger.error(\"Failedtofetchtranscript:"),
            ("YourPods/YourPods/Services/ChapterService.swift", "ifTranscriptService.isCancellation(error){logger.debug(\"Ultrachaptersfetchcancelled:\\(url)\")}else{logger.error(\"FailedtofetchUltrachaptersfrom"),
            ("YourPods/YourPods/Services/ChapterService.swift", "ifTranscriptService.isCancellation(error){logger.debug(\"Chaptersfetchcancelled:\\(url)\")}else{logger.error(\"Failedtofetchchaptersfrom")
        ]
        for (path, expected) in sites {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8).filter { !$0.isWhitespace }
            XCTAssertTrue(source.contains(expected), "\(path): the catch branches on `isCancellation`")
        }
    }

    // MARK: - parsePlainText: [HH:MM:SS] Speaker format
    
    func test_parsePlainText_withTimestampedSpeakerFormat() {
        let content = """
        [00:00:00] Host: Welcome to the show.

        [00:00:01] Guest: Thanks for having me.

        [00:01:05] Host: Good point about that.
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.txt", type: "text/plain")
        
        XCTAssertEqual(transcript.items.count, 3, "Should parse 3 segments separated by blank lines")
        XCTAssertEqual(transcript.items[0].start, 0, "First item starts at 0:00:00")
        XCTAssertTrue(transcript.items[0].text.contains("Host:"), "Should preserve speaker label")
        XCTAssertTrue(transcript.items[0].text.contains("Welcome to the show"), "Should preserve text content")
        XCTAssertEqual(transcript.items[1].start, 1, "Second item starts at 0:00:01")
        XCTAssertEqual(transcript.items[2].start, 65, "Third item starts at 1:05")
        XCTAssertEqual(transcript.type, "text/plain")
    }
    
    // MARK: - parsePlainText: no timestamps → single item
    
    func test_parsePlainText_noTimestamps_singleItem() {
        let content = """
        This is just a plain text transcript of the episode without any timestamps.
        It has multiple lines but no time markers.
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.txt", type: "text/plain")
        
        XCTAssertEqual(transcript.items.count, 1, "Should produce a single item for plain text without timestamps")
        XCTAssertEqual(transcript.items[0].start, 0, "Single item starts at 0")
        XCTAssertTrue(transcript.items[0].text.contains("plain text transcript"), "Should contain the full text")
        XCTAssertEqual(transcript.type, "text/plain")
    }
    
    // MARK: - parseHTML: strips tags and parses timestamps
    
    func test_parseHTML_stripsTagsAndParsesTimestamps() {
        let content = """
        <p>[00:00:00] <b>Host:</b> Welcome to the show.</p>
        <p></p>
        <p>[00:01:30] <b>Guest:</b> Thanks for having me.</p>
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.html", type: "text/html")
        
        XCTAssertEqual(transcript.items.count, 2, "Should parse 2 segments from HTML")
        XCTAssertEqual(transcript.items[0].start, 0, "First segment at 0:00")
        XCTAssertTrue(transcript.items[0].text.contains("Host:"), "Should preserve speaker after stripping HTML")
        XCTAssertEqual(transcript.items[1].start, 90, "Second segment at 1:30")
        XCTAssertEqual(transcript.type, "text/html")
    }
    
    // MARK: - parseContent routing
    
    func test_parseContent_routesTextPlain() {
        let content = "[00:00:00] Speaker: Hello"
        let transcript = TranscriptService.parseContentSync(content, url: "test.txt", type: "text/plain")
        XCTAssertEqual(transcript.type, "text/plain")
    }
    
    func test_parseContent_routesTextHTML() {
        let content = "<p>[00:00:00] Speaker: Hello</p>"
        let transcript = TranscriptService.parseContentSync(content, url: "test.html", type: "text/html")
        XCTAssertEqual(transcript.type, "text/html")
    }
    
    func test_parseContent_routesJSON() {
        let content = """
        {"segments":[{"body":"Hello","startTime":0,"endTime":5}]}
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.json", type: "application/json")
        XCTAssertEqual(transcript.type, "application/json")
        XCTAssertEqual(transcript.items.count, 1)
    }
    
    func test_parseContent_routesVTT() {
        let content = """
        WEBVTT

        00:00:00.000 --> 00:00:05.000
        Hello world
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.vtt", type: "text/vtt")
        XCTAssertEqual(transcript.type, "text/vtt")
        XCTAssertEqual(transcript.items.count, 1)
    }
    
    func test_parseContent_routesSRT() {
        let content = """
        1
        00:00:00,000 --> 00:00:05,000
        Hello world
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.srt", type: "application/x-subrip")
        XCTAssertEqual(transcript.type, "application/srt")
        XCTAssertEqual(transcript.items.count, 1)
    }
    
    func test_parseContent_unknownType_fallsToSRT() {
        let content = """
        1
        00:00:00,000 --> 00:00:05,000
        Hello world
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.xyz", type: "application/octet-stream")
        // Unknown types fall through to SRT parser
        XCTAssertEqual(transcript.type, "application/srt")
    }

    // MARK: - parseJSON: speakers

    /// The Ultra worker's transcript, byte for byte (`UltraFixtures`): the speaker rides on each segment, an
    /// unresolved one is omitted, and the gap between segments 1 and 2 (21.01 to 30.0) is real silence.
    func test_parseJSON_theWorkerFixture_keepsSpeakersTimesAndGaps() throws {
        let content = String(decoding: try UltraFixtures.data("ultra-transcript"), as: UTF8.self)
        let transcript = TranscriptService.parseContentSync(
            content, url: "https://cdn.yourpods.app/transcripts/x.json", type: "application/json")

        let items = transcript.items
        XCTAssertEqual(items.map(\.speaker), Self.workerFixtureSpeakers)
        // A short parse has already failed the line above; indexing it would trap and kill the runner.
        guard items.count == Self.workerFixtureSpeakers.count else { return }
        XCTAssertEqual(items[1].start, 9.84)
        XCTAssertEqual(items[1].end, 21.01, accuracy: 0.0001)
        XCTAssertEqual(items[2].start, 30.0, "the gap is kept, not closed")
        XCTAssertEqual(items[4].text, "Café au lait, Jack.")
    }

    func test_parseJSON_trimsASpeaker_andReadsBlankAsNone() {
        let rows: [(speaker: String, expected: String?)] = [
            (#""Maya""#, "Maya"),
            (#"" Maya ""#, "Maya"),
            (#""\n\tMaya Chen\r\n""#, "Maya Chen"),
            (#""""#, nil),
            (#""   ""#, nil),
            (#""\n \t""#, nil),
            ("7", nil),
            ("null", nil),
            (#"["Maya"]"#, nil),
        ]
        for row in rows {
            let content = #"{"segments":[{"speaker":\#(row.speaker),"startTime":0,"endTime":1,"body":"Hi"}]}"#
            let transcript = TranscriptService.parseContentSync(content, url: "test.json", type: "application/json")
            XCTAssertEqual(transcript.items.count, 1, "the line is kept whatever its speaker is: \(row.speaker)")
            XCTAssertEqual(transcript.items.first?.speaker, row.expected, "speaker \(row.speaker)")
        }
    }

    /// A segment with no `speaker` key at all is the worker's normal output for an unresolved voice.
    func test_parseJSON_aSegmentWithoutASpeakerKey_hasNoSpeaker() {
        let content = #"{"segments":[{"startTime":0,"endTime":1,"body":"Hi"}]}"#
        let transcript = TranscriptService.parseContentSync(content, url: "test.json", type: "application/json")
        XCTAssertEqual(transcript.items.map(\.speaker), [nil])
    }

    // MARK: - parseVTT: voice tags name the speaker

    private static func vttCues(_ cueBodies: [String]) -> String {
        var vtt = "WEBVTT\n\n"
        for (index, body) in cueBodies.enumerated() {
            // Zero-padded mm:ss, so the 6th cue onward is still a well-formed timestamp.
            let start = index * 2
            let startStamp = String(format: "00:%02d:%02d.000", start / 60, start % 60)
            let endStamp = String(format: "00:%02d:%02d.000", (start + 1) / 60, (start + 1) % 60)
            vtt += "\(startStamp) --> \(endStamp)\n\(body)\n\n"
        }
        return vtt
    }

    /// The web's `parseVTT` voice-tag vectors,
    /// plus the nameless, upper-case and two-line cases. iOS keeps its newline join for a multi-line cue.
    func test_parseVTT_voiceTags_table() {
        let rows: [(cue: String, text: String, speaker: String?)] = [
            ("<v Maya Chen>Hello there</v>", "Hello there", "Maya Chen"),
            ("<v.loud Dr. Lena Ortiz>It means <i>this</i>.", "It means this.", "Dr. Lena Ortiz"),
            ("No voice tag.", "No voice tag.", nil),
            ("<v Ana>Hi.</v> <v Ben>Hello.</v>", "Hi. Hello.", "Ana"),
            ("<v>Nameless.</v>", "Nameless.", nil),
            ("<V Maya>Case</V>", "Case", "Maya"),
            ("<v Ana>One\ntwo</v>", "One\ntwo", "Ana"),
        ]
        for row in rows {
            let transcript = TranscriptService.parseContentSync(
                Self.vttCues([row.cue]), url: "https://host/t.vtt", type: "text/vtt")
            XCTAssertEqual(transcript.items.count, 1, "one cue: \(row.cue)")
            XCTAssertEqual(transcript.items.first?.text, row.text, "text of \(row.cue)")
            XCTAssertEqual(transcript.items.first?.speaker, row.speaker, "speaker of \(row.cue)")
        }
    }

    /// Contract pins for the WebVTT voice rows the Markdown export shares with the web's `transcriptParse.ts`. The web gives the
    /// same speaker for every row and the same text for rows 1-8. On the last row the web joins a cue's lines with a space
    /// (`"Hi Hey"`) and iOS keeps its newline; the export collapses whitespace in cue text, so the notes agree.
    func test_parseVTT_theExportsParityRows() {
        let rows: [(cue: String, speaker: String?, text: String)] = [
            ("<v.first.loud Maya Chen>Hello</v>", "Maya Chen", "Hello"),
            ("<v   Alice  >Hi</v>", "Alice", "Hi"),
            ("<v.loud>Hi</v>", nil, "Hi"),
            ("Hi</v>", nil, "Hi"),
            ("<c.yellow>Hi</c>", nil, "Hi"),
            ("Hel<00:00:01.000>lo", nil, "Hello"),
            ("<video>clip</video>", nil, "clip"),
            ("1 < 2", nil, "1 < 2"),
            ("<v Alice>Hi</v>\n<v Bob>Hey</v>", "Alice", "Hi\nHey"),
        ]
        for row in rows {
            let transcript = TranscriptService.parseContentSync(
                "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\n\(row.cue)\n", url: "t.vtt", type: "text/vtt")
            XCTAssertEqual(transcript.items.count, 1, "one cue: \(row.cue)")
            XCTAssertEqual(transcript.items.first?.speaker, row.speaker, "speaker of \(row.cue)")
            XCTAssertEqual(transcript.items.first?.text, row.text, "text of \(row.cue)")
        }
    }

    /// A cue whose text is nothing but markup has no line to show, so it is dropped (the web does the same).
    func test_parseVTT_dropsACueThatIsOnlyTags() {
        let transcript = TranscriptService.parseContentSync(
            Self.vttCues(["<v Ana>First</v>", "<v Ana></v>", "<v Ana>Third</v>"]), url: "https://host/t.vtt", type: "text/vtt")
        XCTAssertEqual(transcript.items.map(\.text), ["First", "Third"])
        XCTAssertEqual(transcript.items.map(\.start), [0, 4])
    }

    /// Cue settings follow the end time after any whitespace. A tab (or two spaces) used to leave the settings glued
    /// to the end time, which then parsed as 0 and left the cue with a negative length.
    func test_parseVTT_cueSettingsAfterAnyWhitespace_keepTheEndTime() {
        let separators = [" ", "  ", "\t", " \t "]
        for separator in separators {
            let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:04.500\(separator)align:start position:10%\nHello\n\n"
            let transcript = TranscriptService.parseContentSync(vtt, url: "https://host/t.vtt", type: "text/vtt")
            XCTAssertEqual(transcript.items.map(\.start), [1], "start for separator \(separator.debugDescription)")
            XCTAssertEqual(transcript.items.map(\.duration), [3.5], "duration for separator \(separator.debugDescription)")
        }
    }

    /// The helper must emit well-formed timestamps for every cue, so a long list reads back in order.
    func test_parseVTT_vttCuesHelper_staysWellFormedPastTenCues() {
        let bodies = (0..<40).map { "Line \($0)" }
        let vtt = Self.vttCues(bodies)
        // The parser reads even a malformed stamp ("00:00:010.000" reads as 10), so check the emitted lines themselves.
        let timingLines = vtt.components(separatedBy: "\n").filter { $0.contains("-->") }
        XCTAssertEqual(timingLines.count, 40)
        for line in timingLines {
            XCTAssertNotNil(line.range(of: #"^00:[0-5]\d:[0-5]\d\.000 --> 00:[0-5]\d:[0-5]\d\.000$"#, options: .regularExpression),
                            "well-formed timing line: \(line)")
        }
        let transcript = TranscriptService.parseContentSync(vtt, url: "https://host/t.vtt", type: "text/vtt")
        XCTAssertEqual(transcript.items.map(\.text), bodies)
        XCTAssertEqual(transcript.items.map(\.start), (0..<40).map { Double($0 * 2) })
        XCTAssertEqual(transcript.items.map(\.duration), Array(repeating: 1.0, count: 40))
    }

    func test_parseVTT_speakersReachTheSpeakerLabels() {
        let transcript = TranscriptService.parseContentSync(
            Self.vttCues(["<v Ana>One</v>", "<v Ana>Two</v>", "<v Ben>Three</v>"]), url: "https://host/t.vtt", type: "text/vtt")
        let items = transcript.items
        XCTAssertEqual(items.count, 3)
        guard items.count == 3 else { return }
        XCTAssertEqual(TranscriptSpeakerLabels.labels(for: items), [items[0].id: "Ana", items[2].id: "Ben"])
    }

    // MARK: - Speaker labels (the web's speakerLabel)

    /// The web's five `speakerLabel` cases, then the same
    /// rule run down the worker's fixture.
    func test_speakerLabels_nameTheFirstRowAndEachChange_only() throws {
        func said(_ speaker: String?) -> TranscriptItem {
            TranscriptItem(text: "x", start: 0, duration: 1, speaker: speaker)
        }
        let cases: [(name: String, item: TranscriptItem, previous: TranscriptItem?, expected: String?)] = [
            ("names the speaker of the first row", said("Ana"), nil, "Ana"),
            ("is silent when the row above has the same speaker", said("Ana"), said("Ana"), nil),
            ("names the speaker when it changes", said("Ben"), said("Ana"), "Ben"),
            ("names the speaker after a row with none", said("Ana"), said(nil), "Ana"),
            ("is silent for a cue with no speaker", said(nil), said("Ana"), nil),
        ]
        for row in cases {
            XCTAssertEqual(TranscriptSpeakerLabels.label(for: row.item, previous: row.previous), row.expected, row.name)
        }
        XCTAssertNil(TranscriptSpeakerLabels.label(for: said(nil), previous: nil), "a first row with no speaker has no label")
        XCTAssertNil(TranscriptSpeakerLabels.label(for: said(""), previous: said("Ana")), "an empty name is no name")

        let content = String(decoding: try UltraFixtures.data("ultra-transcript"), as: UTF8.self)
        let items = TranscriptService.parseContentSync(content, url: "test.json", type: "application/json").items
        XCTAssertEqual(items.count, 5)
        guard items.count == 5 else { return }   // XCTAssertEqual does not halt, and the next line indexes the array
        XCTAssertEqual(TranscriptSpeakerLabels.labels(for: items), [
            items[0].id: "Jack Smith", items[1].id: "Maya Chen", items[3].id: "Speaker 3", items[4].id: "Maya Chen",
        ], "item 2 has no speaker, and item 4 follows a different one, so it is named again")
        XCTAssertEqual(TranscriptSpeakerLabels.labels(for: []), [:])
    }

    // MARK: - parsePlainText: multi-line segments
    
    func test_parsePlainText_multiLineSegments() {
        let content = """
        [00:00:00] Host: First line of speech.
        And it continues on the next line.

        [00:00:30] Guest: Another segment.
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.txt", type: "text/plain")
        
        XCTAssertEqual(transcript.items.count, 2)
        XCTAssertTrue(transcript.items[0].text.contains("continues on the next line"), "Should include continuation lines in segment")
        XCTAssertEqual(transcript.items[1].start, 30)
    }
    
    // MARK: - parsePlainText: inline timestamps
    
    func test_parsePlainText_inlineTimestamps() {
        // The 3reate format sometimes has inline timestamps mid-sentence
        let content = """
        [00:00:00] Host: Welcome to the show.

        [00:00:01] Guest: Thanks for having me.

        [00:00:04] Host: [00:00:05] And here is a second sentence with an inline marker.
        """
        let transcript = TranscriptService.parseContentSync(content, url: "test.txt", type: "text/plain")
        
        XCTAssertEqual(transcript.items.count, 3, "Should produce 3 segments")
        // Third segment starts at the first timestamp on that segment
        XCTAssertEqual(transcript.items[2].start, 4)
    }

    // MARK: - Line endings (transcripts-1)

    /// Subtitle tools on Windows emit CRLF, and old Mac tools CR. Splitting on `CharacterSet.newlines`
    /// turned each CRLF into two separators, so every cue's text loop stopped at an empty string and the
    /// cue was stored with no text; a plain-text transcript's CRLF paragraph breaks never matched "\n\n" and
    /// the whole transcript collapsed into one item. The parse must not depend on the line ending.
    func test_parsers_giveTheSameCues_whateverTheLineEnding() {
        let srt = "1\n00:00:01,000 --> 00:00:03,000\nHello there.\n\n2\n00:00:03,000 --> 00:00:05,500\nSecond line\nwraps.\n\n3\n00:00:06,000 --> 00:00:08,000\nLast.\n"
        let vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nHello there.\n\n00:00:03.000 --> 00:00:05.500\nSecond line\nwraps.\n\n00:00:06.000 --> 00:00:08.000\nLast.\n"
        let text = "[00:00:01] Hello there.\n\n[00:00:03] Second line\nwraps.\n\n[00:00:06] Last.\n"
        let rows: [(name: String, content: String, url: String, type: String)] = [
            ("SRT", srt, "t.srt", "application/x-subrip"),
            ("VTT", vtt, "t.vtt", "text/vtt"),
            ("timestamped plain text", text, "t.txt", "text/plain"),
        ]
        for row in rows {
            let reference = TranscriptService.parseContentSync(row.content, url: row.url, type: row.type)
            XCTAssertEqual(reference.items.count, 3, "\(row.name): precondition, the LF parse has three cues")
            for (ending, label) in [("\r\n", "CRLF"), ("\r", "CR")] {
                let converted = row.content.replacingOccurrences(of: "\n", with: ending)
                let parsed = TranscriptService.parseContentSync(converted, url: row.url, type: row.type)
                XCTAssertEqual(parsed.items.map(\.text), reference.items.map(\.text), "\(row.name) \(label) text")
                XCTAssertEqual(parsed.items.map(\.start), reference.items.map(\.start), "\(row.name) \(label) start")
                XCTAssertEqual(parsed.items.map(\.duration), reference.items.map(\.duration), "\(row.name) \(label) duration")
            }
        }
    }

    // MARK: - Memory cache (transcripts-7)

    private final class TestClock: @unchecked Sendable {
        // Concurrency-safety: guarded by `lock`; the actor under test reads it from its own executor.
        private let lock = NSLock()
        private var value: Date
        init(_ start: Date) { value = start }
        var now: Date { lock.withLock { value } }
        func advance(by seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    /// A parsed transcript is a UUID per cue plus the full text, 1-3 MB for a long episode, and the cache
    /// kept every one for the life of the process.
    func test_memoryCache_isBounded_andEvictsTheLeastRecentlyUsed() async {
        let session = ScriptedStatusURLProtocol.session()
        let urls = (0..<3).map { "https://transcript-bound.test/\(UUID().uuidString)/\($0).srt" }
        for url in urls {
            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: "1\n00:00:00,000 --> 00:00:02,000\nHello.\n")
        }
        let service = TranscriptService(session: session, memoryCacheLimit: 2)

        _ = await service.fetchTranscript(url: urls[0], type: "application/x-subrip")
        _ = await service.fetchTranscript(url: urls[1], type: "application/x-subrip")
        _ = await service.fetchTranscript(url: urls[0], type: "application/x-subrip")   // touch: urls[1] is now the oldest
        _ = await service.fetchTranscript(url: urls[2], type: "application/x-subrip")

        let held = await service.memoryCachedURLs
        XCTAssertEqual(Set(held), [urls[0], urls[2]], "the cache holds at most 2 and drops the least recently used")
    }

    /// A hit used to skip the 24 hour check the disk cache applies, so a publisher's corrected transcript
    /// (or an error page that came back 200) stayed in memory until relaunch.
    func test_memoryCache_hitsExpireAfterTheSameAgeAsTheDiskCache() async {
        let url = "https://transcript-age.test/\(UUID().uuidString)/transcript.srt"
        let session = ScriptedStatusURLProtocol.session()
        let clock = TestClock(Date())
        let service = TranscriptService(session: session, now: { clock.now })

        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: "1\n00:00:00,000 --> 00:00:02,000\nOld text.\n")
        let first = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(first?.items.map(\.text), ["Old text."])

        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: "1\n00:00:00,000 --> 00:00:02,000\nCorrected text.\n")
        clock.advance(by: 23 * 3600)
        let withinADay = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(withinADay?.items.map(\.text), ["Old text."], "control: a fresh hit is still served from memory")

        clock.advance(by: 2 * 3600)
        let afterADay = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(afterADay?.items.map(\.text), ["Corrected text."], "a day-old memory hit is refetched like a day-old disk file")
    }

    // MARK: - Error responses are never cached

    /// The body of a 404 was parsed as a plain-text transcript ("Not Found") and cached for
    /// 24 hours, so the real transcript stayed hidden after the server recovered. An error
    /// response is not a transcript and is not cached; a good response still caches.
    func test_errorResponse_isNotATranscript_andIsNotCached() async {
        let url = "https://transcript-status.test/\(UUID().uuidString)/transcript.srt"
        let srt = "1\n00:00:00,000 --> 00:00:02,000\nHello.\n\n2\n00:00:02,000 --> 00:00:04,000\nWelcome.\n"
        let session = ScriptedStatusURLProtocol.session()
        let thisLaunch = TranscriptService(session: session)

        ScriptedStatusURLProtocol.respond(to: url, status: 404, body: "Not Found")
        let duringOutage = await thisLaunch.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertNil(duringOutage, "a 404 page is not a transcript — got \(duringOutage?.items.map(\.text) ?? [])")

        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: srt)
        let nextLaunch = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(nextLaunch?.items.map(\.text), ["Hello.", "Welcome."], "the disk cache kept the outage")
        let sameLaunch = await thisLaunch.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(sameLaunch?.items.map(\.text), ["Hello.", "Welcome."], "the memory cache kept the outage")

        // Control: a good response is still cached through a later outage.
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        let cachedOnDisk = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(cachedOnDisk?.items.map(\.text), ["Hello.", "Welcome."], "control: disk cache")
    }

    // MARK: - Ultra's transcript file is immutable

    // Ultra's transcript URL is a content hash, so the file behind it never changes and neither cache may age it out.
    // A publisher's file can be corrected at the same address, so the default keeps the day-long expiry.

    /// The disk copy `TranscriptService` keeps for `url` (mirrors its private `getCacheFile`): Ultra's, fetched with `immutable: true`,
    /// in the `ultra-transcripts` directory of the temporary directory so a sign-out can remove them all; a publisher's beside it,
    /// in the temporary directory itself. The test below takes it away to prove the memory copy alone serves a hit, and asserts it
    /// exists first, so a renamed cache file fails loudly instead of leaving that test vacuous.
    private func diskCopy(for url: String, immutable: Bool = true) -> URL {
        let hash = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
        let temporary = FileManager.default.temporaryDirectory
        let directory = immutable ? temporary.appendingPathComponent("ultra-transcripts", isDirectory: true) : temporary
        return directory.appendingPathComponent("transcript_\(hash).cache")
    }

    func test_fetchTranscript_immutable_servesADayOldMemoryAndDiskCopy_andTheDefaultRefetches() async throws {
        let url = "https://transcript-immutable.test/\(UUID().uuidString)/ultra.json"
        let worker = String(decoding: try UltraFixtures.data("ultra-transcript"), as: UTF8.self)
        let session = ScriptedStatusURLProtocol.session()
        let clock = TestClock(Date())
        func freshService() -> TranscriptService { TranscriptService(session: session, now: { clock.now }, lifetime: { 3600 }) }

        // Fetched the way the reader's Ultra loader will, so the real fetch-and-parse path is under test.
        let original = freshService()
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: worker)
        let first = await original.fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertEqual(first?.items.map(\.speaker), Self.workerFixtureSpeakers, "precondition: the worker file parsed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "precondition: the fetch wrote its disk copy")
        let publisherURL = "https://transcript-immutable.test/\(UUID().uuidString)/publisher.json"
        ScriptedStatusURLProtocol.respond(to: publisherURL, status: 200, body: Self.oneCueJSON)
        _ = await original.fetchTranscript(url: publisherURL, type: "application/json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: publisherURL, immutable: false).path),
                      "precondition: the publisher's fetch wrote its disk copy")

        // Two days on, far past the one-hour lifetime a publisher's copy was given.
        clock.advance(by: 48 * 3600)
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        let correctedJSON = #"{"version":"1.0.0","segments":[{"startTime":0,"endTime":2,"body":"Corrected."}]}"#
        ScriptedStatusURLProtocol.respond(to: publisherURL, status: 200, body: correctedJSON)

        // Disk: a fresh service has no memory copy, and the file is two days old.
        let fromDisk = await freshService().fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertEqual(fromDisk?.items.map(\.speaker), Self.workerFixtureSpeakers, "a two-day-old disk copy is served")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 1, "Ultra's file is not asked for again, whatever the lifetime")
        let defaultFromDisk = await freshService().fetchTranscript(url: url, type: "application/json")
        XCTAssertNil(defaultFromDisk, "control: an Ultra copy is not a publisher's, so a read without immutable never serves it")
        let publisherFromDisk = await freshService().fetchTranscript(url: publisherURL, type: "application/json")
        XCTAssertEqual(publisherFromDisk?.items.map(\.text), ["Corrected."], "control: without immutable, a copy past its lifetime is refetched")

        // Memory: with the disk copy gone, only the original service's memory copy can answer.
        try FileManager.default.removeItem(at: diskCopy(for: url))
        let fromMemory = await original.fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertEqual(fromMemory?.items.map(\.speaker), Self.workerFixtureSpeakers, "a two-day-old memory copy is served")
        let defaultFromMemory = await original.fetchTranscript(url: url, type: "application/json")
        XCTAssertNil(defaultFromMemory, "control: without immutable, a two-day-old memory copy is refetched, and the 503 leaves nothing")
    }

    // MARK: - Cache lifetime (Settings › Advanced › Cache Duration) and the offline fall-back

    // A publisher's transcript is used for the lifetime the listener chose, then fetched again. When that fetch fails (offline, an
    // error status, a body that is not text) the saved copy is served at any age, so the transcript does not vanish offline after a
    // day. Ultra's copies (`immutable`) never expire and never fall back: the tests above and below pin them.

    private final class TestLifetime: @unchecked Sendable {
        // Concurrency-safety: guarded by `lock`; the actor under test reads it from its own executor.
        private let lock = NSLock()
        private var value: TimeInterval
        init(hours: Double) { value = hours * 3600 }
        var seconds: TimeInterval { lock.withLock { value } }
        func set(hours: Double) { lock.withLock { value = hours * 3600 } }
    }

    private static func srt(_ text: String) -> String { "1\n00:00:00,000 --> 00:00:02,000\n\(text)\n" }
    private static func publisherURL(_ host: String) -> String { "https://\(host).test/\(UUID().uuidString)/transcript.srt" }

    /// Fetches `url` once with the saved text scripted, dates its disk copy to `start` (the file system stamps the real time, not the
    /// test clock), then scripts the corrected text, so what a later read returns says whether it asked.
    private func seedTranscript(_ url: String, on service: TranscriptService, at start: Date) async throws {
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.srt("Saved text."))
        let first = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(first?.items.map(\.text), ["Saved text."], "precondition: the first fetch parsed")
        try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: diskCopy(for: url, immutable: false).path)
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.srt("Corrected text."))
    }

    func test_publisherTranscript_withinTheLifetime_isServedWithoutARequest() async throws {
        let url = Self.publisherURL("transcript-within")
        let start = Date()
        let clock = TestClock(start)
        let session = ScriptedStatusURLProtocol.session()
        func service() -> TranscriptService { TranscriptService(session: session, now: { clock.now }, lifetime: { 48 * 3600 }) }
        let original = service()
        try await seedTranscript(url, on: original, at: start)

        clock.advance(by: 48 * 3600 - 1)
        let fromMemory = await original.fetchTranscript(url: url, type: "application/x-subrip")
        let fromDisk = await service().fetchTranscript(url: url, type: "application/x-subrip")

        XCTAssertEqual(fromMemory?.items.map(\.text), ["Saved text."], "the memory copy is served")
        XCTAssertEqual(fromDisk?.items.map(\.text), ["Saved text."], "the disk copy is served")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 1, "no request within the lifetime")
    }

    func test_publisherTranscript_pastTheLifetime_isFetchedOnce_andTheSavedCopyIsReplaced() async throws {
        let url = Self.publisherURL("transcript-past")
        let start = Date()
        let clock = TestClock(start)
        let service = TranscriptService(session: ScriptedStatusURLProtocol.session(), now: { clock.now }, lifetime: { 2 * 3600 })
        try await seedTranscript(url, on: service, at: start)

        clock.advance(by: 2 * 3600 + 1)
        let refetched = await service.fetchTranscript(url: url, type: "application/x-subrip")
        let again = await service.fetchTranscript(url: url, type: "application/x-subrip")

        XCTAssertEqual(refetched?.items.map(\.text), ["Corrected text."], "past the lifetime the transcript is fetched again")
        XCTAssertEqual(again?.items.map(\.text), ["Corrected text."])
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2, "one request, and the new copy starts a new lifetime")
        XCTAssertEqual(try String(contentsOf: diskCopy(for: url, immutable: false), encoding: .utf8), Self.srt("Corrected text."),
                       "the saved copy was replaced")
    }

    func test_EDGE_publisherTranscript_exactlyAtTheLifetime_isFetchedAgain() async throws {
        let url = Self.publisherURL("transcript-edge")
        let start = Date()
        let clock = TestClock(start)
        let session = ScriptedStatusURLProtocol.session()
        func service() -> TranscriptService { TranscriptService(session: session, now: { clock.now }, lifetime: { 3 * 3600 }) }
        let original = service()
        try await seedTranscript(url, on: original, at: start)

        clock.advance(by: 3 * 3600 - 1)
        let oneSecondBefore = await original.fetchTranscript(url: url, type: "application/x-subrip")
        let oneSecondBeforeFromDisk = await service().fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(oneSecondBefore?.items.map(\.text), ["Saved text."], "a second before the lifetime the memory copy is served")
        XCTAssertEqual(oneSecondBeforeFromDisk?.items.map(\.text), ["Saved text."], "a second before the lifetime the disk copy is served")

        clock.advance(by: 1)
        let atTheLifetime = await original.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(atTheLifetime?.items.map(\.text), ["Corrected text."], "a copy exactly as old as the lifetime is fetched again")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2)
    }

    func test_publisherTranscript_aFailedRefetch_servesTheSavedCopyAtAnyAge_untilTheServerAnswers() async throws {
        let failures: [(name: String, fail: (String) -> Void)] = [
            ("offline", { ScriptedStatusURLProtocol.goOffline($0) }),
            ("a 503", { ScriptedStatusURLProtocol.respond(to: $0, status: 503, body: "Service Unavailable") }),
            ("a 404", { ScriptedStatusURLProtocol.respond(to: $0, status: 404, body: "Not Found") }),
            ("a binary body", { ScriptedStatusURLProtocol.respond(to: $0, status: 200, data: Data([0x00, 0x01, 0x02, 0xFF])) }),
            // A hotel or airport sign-in page answers 200 with HTML where the feed declared SubRip: it parsed as plain text and replaced
            // the transcript for its whole lifetime.
            ("a captive portal's page", { ScriptedStatusURLProtocol.respond(to: $0, status: 200, body: "<html><body>Sign in to the network</body></html>") }),
            ("a body with no cues", { ScriptedStatusURLProtocol.respond(to: $0, status: 200, body: "  \n\n  ") }),
        ]
        for row in failures {
            let url = Self.publisherURL("transcript-offline")
            let start = Date()
            let clock = TestClock(start)
            let session = ScriptedStatusURLProtocol.session()
            func service() -> TranscriptService { TranscriptService(session: session, now: { clock.now }, lifetime: { 2 * 3600 }) }
            let original = service()
            try await seedTranscript(url, on: original, at: start)

            clock.advance(by: 30 * 24 * 3600)
            row.fail(url)
            let sameLaunch = await original.fetchTranscript(url: url, type: "application/x-subrip")
            let nextLaunch = await service().fetchTranscript(url: url, type: "application/x-subrip")
            XCTAssertEqual(sameLaunch?.items.map(\.text), ["Saved text."], "\(row.name): the month-old saved copy is served")
            XCTAssertEqual(nextLaunch?.items.map(\.text), ["Saved text."], "\(row.name): the month-old saved copy is served after a relaunch")
            XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 3, "\(row.name): each read past the lifetime still asks")

            // The fall-back is not a fresh copy: the first read once the server answers gets the new transcript.
            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.srt("Corrected text."))
            let recovered = await original.fetchTranscript(url: url, type: "application/x-subrip")
            XCTAssertEqual(recovered?.items.map(\.text), ["Corrected text."], "\(row.name): the server answered again")
        }
    }

    /// Control for the captive-portal row above: a publisher that declares HTML (by its type, or by the URL's extension when it
    /// declares no type) keeps its HTML transcript, parsed and saved.
    func test_publisherTranscript_aDeclaredHTMLTranscript_isParsedAndSaved() async throws {
        let rows: [(name: String, url: String, type: String?)] = [
            ("declared text/html", "https://declared-html.test/\(UUID().uuidString)/transcript", "text/html"),
            ("an .html URL with no type", "https://declared-html.test/\(UUID().uuidString)/transcript.html", nil),
        ]
        let body = "<html><body><p>Hello and welcome.</p><p>Today we talk about bees.</p></body></html>"
        for row in rows {
            let service = TranscriptService(session: ScriptedStatusURLProtocol.session(), lifetime: { 2 * 3600 })
            ScriptedStatusURLProtocol.respond(to: row.url, status: 200, body: body)
            let first = await service.fetchTranscript(url: row.url, type: row.type)
            let again = await service.fetchTranscript(url: row.url, type: row.type)

            XCTAssertEqual(first?.type, "text/html", "\(row.name): parsed as HTML")
            XCTAssertTrue(first?.items.first?.text.contains("Hello and welcome.") == true, "\(row.name): the transcript's text, not its markup")
            XCTAssertFalse(first?.items.first?.text.contains("<p>") ?? true, "\(row.name): no markup left")
            XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: row.url, immutable: false).path), "\(row.name): saved")
            XCTAssertEqual(again?.items.map(\.text), first?.items.map(\.text), "\(row.name): served again")
            XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: row.url), 1, "\(row.name): the saved copy answers the second read")
        }
    }

    func test_publisherTranscript_aChangedLifetime_takesEffectOnTheNextRead() async throws {
        let url = Self.publisherURL("transcript-changed")
        let start = Date()
        let clock = TestClock(start)
        let lifetime = TestLifetime(hours: 24)
        let service = TranscriptService(session: ScriptedStatusURLProtocol.session(), now: { clock.now }, lifetime: { lifetime.seconds })
        try await seedTranscript(url, on: service, at: start)

        clock.advance(by: 3 * 3600)
        let underADay = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(underADay?.items.map(\.text), ["Saved text."], "precondition: three hours into a day-long lifetime")

        lifetime.set(hours: 2)
        let underTwoHours = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(underTwoHours?.items.map(\.text), ["Corrected text."], "a shorter lifetime makes the next read fetch")
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2)

        // The app's setter replaces the source, and a longer lifetime keeps the copy longer.
        service.setLifetime { 48 * 3600 }
        clock.advance(by: 30 * 3600)
        let underTwoDays = await service.fetchTranscript(url: url, type: "application/x-subrip")
        XCTAssertEqual(underTwoDays?.items.map(\.text), ["Corrected text."])
        XCTAssertEqual(ScriptedStatusURLProtocol.requestCount(for: url), 2, "30 hours into a two-day lifetime, no request")
    }

    // MARK: - A copy an earlier build wrote

    /// Before Ultra's copies had their own directory, an earlier build wrote them beside the publishers', at
    /// `transcript_<hash>.cache` in the temporary directory itself. The first read that misses in the directory moves that copy in and
    /// serves it, with no network: offline it is served as it was. Afterwards it lives only in the directory, so a sign-out's
    /// `removeCachedUltraTranscripts()` leaves no copy at either name.
    func test_fetchTranscript_immutable_movesACopyAnEarlierBuildWrote_servesItOffline_andTheRemovalTakesIt() async throws {
        let url = "https://transcript-ultra-legacy.test/\(UUID().uuidString)/ultra.json"
        let legacy = diskCopy(for: url, immutable: false)
        try Self.oneCueJSON.write(to: legacy, atomically: true, encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "precondition: no copy in the directory")
        let session = ScriptedStatusURLProtocol.session()
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")   // the server cannot answer
        let service = TranscriptService(session: session)

        let served = await service.fetchTranscript(url: url, type: "application/json", immutable: true)

        XCTAssertEqual(served?.items.map(\.text), ["Hello."], "the earlier build's copy is served without the network")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "it no longer lives at the old name")
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "it lives in the Ultra directory")
        let nextLaunch = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertEqual(nextLaunch?.items.map(\.text), ["Hello."], "a later launch finds it in the directory")

        await service.removeCachedUltraTranscripts()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "no copy at the old name")
        XCTAssertFalse(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "no copy in the directory")
    }

    /// A copy already in the directory is the one served: a copy at the old name beside it is neither read nor moved.
    func test_fetchTranscript_immutable_aCopyInTheDirectoryWins_andTheOldNameIsLeftAlone() async throws {
        let url = "https://transcript-ultra-legacy.test/\(UUID().uuidString)/ultra.json"
        let session = ScriptedStatusURLProtocol.session()
        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.oneCueJSON)
        _ = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "precondition: a copy in the directory")
        let legacy = diskCopy(for: url, immutable: false)
        let stale = #"{"version":"1.0.0","segments":[{"startTime":0,"endTime":2,"body":"From an earlier build."}]}"#
        try stale.write(to: legacy, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: legacy) }
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")

        let served = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/json", immutable: true)

        XCTAssertEqual(served?.items.map(\.text), ["Hello."], "the directory's copy is served")
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), stale, "the old name is left as it was")
        await TranscriptService(session: session).removeCachedUltraTranscripts()
    }

    /// A publisher's read (no `immutable`) never looks in Ultra's directory and never moves anything into it: its copy at the same
    /// name is its own, served and left where it is.
    func test_fetchTranscript_publisher_neverMovesItsCopy_intoTheUltraDirectory() async throws {
        await TranscriptService(session: ScriptedStatusURLProtocol.session()).removeCachedUltraTranscripts()
        let ultraDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("ultra-transcripts", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ultraDirectory.path), "precondition: no Ultra directory")
        let url = "https://transcript-publisher-legacy.test/\(UUID().uuidString)/publisher.json"
        let publisherCopy = diskCopy(for: url, immutable: false)
        try Self.oneCueJSON.write(to: publisherCopy, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: publisherCopy) }
        let session = ScriptedStatusURLProtocol.session()
        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")

        let served = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/json")

        XCTAssertEqual(served?.items.map(\.text), ["Hello."], "the publisher's copy is served from where it is")
        XCTAssertTrue(FileManager.default.fileExists(atPath: publisherCopy.path), "and stays there")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ultraDirectory.path), "nothing was made or moved in the Ultra directory")
    }

    /// With no expiry, a cached error page would never leave. A non-2xx answer is still never cached.
    func test_fetchTranscript_immutable_anErrorIsStillNotCached() async {
        let url = "https://transcript-immutable-status.test/\(UUID().uuidString)/ultra.json"
        let session = ScriptedStatusURLProtocol.session()
        let thisLaunch = TranscriptService(session: session)

        ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        let duringOutage = await thisLaunch.fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertNil(duringOutage, "a 503 page is not a transcript")

        ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.oneCueJSON)
        let nextLaunch = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertEqual(nextLaunch?.items.map(\.text), ["Hello."], "the disk cache kept the outage")
        let sameLaunch = await thisLaunch.fetchTranscript(url: url, type: "application/json", immutable: true)
        XCTAssertEqual(sameLaunch?.items.map(\.text), ["Hello."], "the memory cache kept the outage")
    }

    /// A 200 that is not the file (a captive portal's HTML, an empty or cut-off body) would be pinned for good, because
    /// an Ultra copy never expires. Ultra's file is JSON, so the immutable path keeps only a body that parses as JSON. A
    /// plain-text parse can't be the test: it turns a portal's HTML into cues. The default path is untouched, because a
    /// publisher's transcript is often SRT, VTT or plain text.
    func test_fetchTranscript_immutable_aBodyThatIsNotJSON_isNotCached_andTheNextCallRefetches() async throws {
        let good = String(decoding: try UltraFixtures.data("ultra-transcript"), as: UTF8.self)
        let rows: [(name: String, body: String)] = [
            ("a captive portal's HTML page", "<html><body><p>Sign in to the network</p></body></html>"),
            ("plain text", "Not Found"),
            ("an empty body", ""),
            ("a JSON file cut off mid-way", #"{"version":"1.0.0","segments":[{"speaker":"Jack Smith","startTime":0"#),
        ]
        let session = ScriptedStatusURLProtocol.session()
        for row in rows {
            let url = "https://transcript-immutable-notjson.test/\(UUID().uuidString)/ultra.json"
            let service = TranscriptService(session: session)

            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: row.body)
            let first = await service.fetchTranscript(url: url, type: "application/json", immutable: true)
            XCTAssertNil(first, "\(row.name) is not a transcript - got \(first?.items.map(\.text) ?? [])")
            XCTAssertFalse(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "\(row.name) was written to disk")

            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: good)
            let second = await service.fetchTranscript(url: url, type: "application/json", immutable: true)
            XCTAssertEqual(second?.items.map(\.speaker), Self.workerFixtureSpeakers, "\(row.name) was pinned: the next call did not refetch")
        }

        // Control: the default path still takes a body that is not JSON.
        let publisherURL = "https://transcript-immutable-notjson.test/\(UUID().uuidString)/publisher.txt"
        ScriptedStatusURLProtocol.respond(to: publisherURL, status: 200, body: "Welcome to the show.")
        let publisher = await TranscriptService(session: session).fetchTranscript(url: publisherURL, type: "text/plain")
        XCTAssertEqual(publisher?.items.map(\.text), ["Welcome to the show."], "control: the default path takes plain text")
    }

    /// An immutable entry is not exempt from the bound: it ages like any other for eviction, and a hit refreshes it.
    func test_fetchTranscript_immutable_entriesStillCountInTheLRU() async {
        let session = ScriptedStatusURLProtocol.session()
        let urls = (0..<3).map { "https://transcript-immutable-lru.test/\(UUID().uuidString)/\($0).json" }
        for url in urls {
            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.oneCueJSON)
        }
        let service = TranscriptService(session: session, memoryCacheLimit: 2)

        _ = await service.fetchTranscript(url: urls[0], type: "application/json", immutable: true)
        _ = await service.fetchTranscript(url: urls[1], type: "application/json", immutable: true)
        _ = await service.fetchTranscript(url: urls[0], type: "application/json", immutable: true)   // touch: urls[1] is now the oldest
        _ = await service.fetchTranscript(url: urls[2], type: "application/json", immutable: true)

        let held = await service.memoryCachedURLs
        XCTAssertEqual(Set(held), [urls[0], urls[2]], "the cache holds at most 2 and drops the least recently used")
    }

    // MARK: - Removing Ultra's copies (a sign-out)

    /// What `UltraDeviceState` asks for when the Ultra account leaves the device: every copy fetched with `immutable: true`, in
    /// memory and on disk, whichever launch fetched it. A publisher's copy is not Ultra's and stays.
    func test_removeCachedUltraTranscripts_removesEveryImmutableCopy_fromMemoryAndDisk_andKeepsThePublishers() async throws {
        let session = ScriptedStatusURLProtocol.session()
        let ultra = "https://transcript-ultra-removal.test/\(UUID().uuidString)/ultra.json"
        let ultraEarlierLaunch = "https://transcript-ultra-removal.test/\(UUID().uuidString)/earlier.json"
        let publisher = "https://transcript-ultra-removal.test/\(UUID().uuidString)/publisher.json"
        for url in [ultra, ultraEarlierLaunch, publisher] {
            ScriptedStatusURLProtocol.respond(to: url, status: 200, body: Self.oneCueJSON)
        }
        let service = TranscriptService(session: session)
        _ = await service.fetchTranscript(url: ultra, type: "application/json", immutable: true)
        _ = await service.fetchTranscript(url: publisher, type: "application/json")
        // Another launch fetched this one; this service never held it.
        _ = await TranscriptService(session: session).fetchTranscript(url: ultraEarlierLaunch, type: "application/json", immutable: true)
        for url in [ultra, ultraEarlierLaunch] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "precondition: a disk copy of \(url)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: publisher, immutable: false).path), "precondition: the publisher's copy")
        let heldBefore = await service.memoryCachedURLs
        XCTAssertEqual(Set(heldBefore), [ultra, publisher], "precondition: the Ultra copy is in memory")

        await service.removeCachedUltraTranscripts()

        for url in [ultra, ultraEarlierLaunch] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: diskCopy(for: url).path), "the disk copy of \(url) is gone")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: publisher, immutable: false).path), "the publisher's disk copy stays")
        let heldAfter = await service.memoryCachedURLs
        XCTAssertEqual(heldAfter, [publisher], "only the publisher's copy is still in memory")

        // Nothing answers for an Ultra file now: the server is down and neither cache has it. The publisher's file still reads.
        for url in [ultra, ultraEarlierLaunch, publisher] {
            ScriptedStatusURLProtocol.respond(to: url, status: 503, body: "Service Unavailable")
        }
        for url in [ultra, ultraEarlierLaunch] {
            let this = await service.fetchTranscript(url: url, type: "application/json", immutable: true)
            let fresh = await TranscriptService(session: session).fetchTranscript(url: url, type: "application/json", immutable: true)
            XCTAssertNil(this, "this launch no longer serves \(url)")
            XCTAssertNil(fresh, "a later launch no longer serves \(url)")
        }
        let kept = await TranscriptService(session: session).fetchTranscript(url: publisher, type: "application/json")
        XCTAssertEqual(kept?.items.map(\.text), ["Hello."], "the publisher's copy is still served")
    }

    /// Nothing to remove is not an error, and a second call is a no-op.
    func test_removeCachedUltraTranscripts_withNothingCached_isANoOp() async {
        let service = TranscriptService(session: ScriptedStatusURLProtocol.session())
        await service.removeCachedUltraTranscripts()
        await service.removeCachedUltraTranscripts()
        let held = await service.memoryCachedURLs
        XCTAssertEqual(held, [])
    }

    /// A fetch that was on the wire when the removal ran must not write its copy afterwards: the account it was fetched for is gone.
    /// A fetch started after the removal is cached again.
    func test_removeCachedUltraTranscripts_whileAFetchIsInFlight_leavesNoCopyBehind() async throws {
        let inFlight = "https://transcript-ultra-removal.test/\(UUID().uuidString)/in-flight.json"
        let later = "https://transcript-ultra-removal.test/\(UUID().uuidString)/later.json"
        let onTheWire = expectation(description: "the request is on the wire")
        let session = HeldResponseURLProtocol.session(onStart: { onTheWire.fulfill() })
        let service = TranscriptService(session: session)

        let fetch = Task { await service.fetchTranscript(url: inFlight, type: "application/json", immutable: true) }
        await fulfillment(of: [onTheWire], timeout: 10)
        await service.removeCachedUltraTranscripts()
        HeldResponseURLProtocol.release(body: Self.oneCueJSON)
        let answered = await fetch.value

        XCTAssertEqual(answered?.items.map(\.text), ["Hello."], "the caller still gets what it asked for")
        XCTAssertFalse(FileManager.default.fileExists(atPath: diskCopy(for: inFlight).path), "no disk copy was written after the removal")
        let heldAfter = await service.memoryCachedURLs
        XCTAssertEqual(heldAfter, [], "and no memory copy")

        // Control: the removal does not stop later fetches from being cached.
        _ = await service.fetchTranscript(url: later, type: "application/json", immutable: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: diskCopy(for: later).path), "control: a later fetch writes its disk copy")
        let heldLater = await service.memoryCachedURLs
        XCTAssertEqual(heldLater, [later], "control: and its memory copy")
        await service.removeCachedUltraTranscripts()
    }

    // MARK: - The podcast's own file

    /// Save Podcast's Transcript File keeps the host's bytes and format, never our parse of them.
    func test_originalFile_isThePodcastsOwnBytes_inItsOwnFormat() async {
        let session = ScriptedStatusURLProtocol.session()
        let vtt = "WEBVTT\n\n00:00.000 --> 00:02.000\nHello.\n"
        let declared = "https://transcript-original.test/\(UUID().uuidString)/t"
        let byExtension = "https://transcript-original.test/\(UUID().uuidString)/t.html"
        ScriptedStatusURLProtocol.respond(to: declared, status: 200, body: vtt)
        ScriptedStatusURLProtocol.respond(to: byExtension, status: 200, body: "<p>Hello.</p>")
        let service = TranscriptService(session: session)

        let typed = await service.originalFile(url: declared, type: "text/vtt")
        XCTAssertEqual(typed?.data, Data(vtt.utf8))
        XCTAssertEqual(typed?.format, .vtt)
        let untyped = await service.originalFile(url: byExtension, type: nil)
        XCTAssertEqual(untyped?.data, Data("<p>Hello.</p>".utf8))
        XCTAssertEqual(untyped?.format, .html, "no declared type: the URL's extension decides")
    }

    func test_originalFile_isNothing_whenTheServerAnswersWithAnError() async {
        let url = "https://transcript-original.test/\(UUID().uuidString)/t.srt"
        ScriptedStatusURLProtocol.respond(to: url, status: 404, body: "Not Found")
        let file = await TranscriptService(session: ScriptedStatusURLProtocol.session()).originalFile(url: url, type: nil)
        XCTAssertNil(file, "an error page is not the podcast's transcript")
    }

    func test_eachFormatSavesUnderItsOwnExtension() {
        let rows: [(TranscriptFormat, String)] = [
            (.plainText, "txt"), (.html, "html"), (.json, "json"), (.vtt, "vtt"),
            (.srt, "srt"), (.markdown, "md"), (.rtf, "rtf"),
        ]
        XCTAssertEqual(rows.count, TranscriptFormat.allCases.count)
        for (format, ext) in rows { XCTAssertEqual(format.fileExtension, ext, "\(format)") }
    }

    // MARK: - Encodings

    func test_fetchTranscript_readsLatin1_butNeverABinaryBody() async {
        let session = ScriptedStatusURLProtocol.session()
        let latin1 = "https://transcript-latin1.test/\(UUID().uuidString)/t.srt"
        let binary = "https://transcript-binary.test/\(UUID().uuidString)/t.srt"
        ScriptedStatusURLProtocol.respond(to: latin1, status: 200,
            data: "1\n00:00:01,000 --> 00:00:02,000\nCaf\u{e9}\n".data(using: .isoLatin1)!)
        ScriptedStatusURLProtocol.respond(to: binary, status: 200, data: Data("%PDF-1.4\n".utf8) + Data([0x00, 0xFF, 0x80, 0x00]))
        let service = TranscriptService(session: session)

        let read = await service.fetchTranscript(url: latin1, type: "application/x-subrip")
        XCTAssertEqual(read?.items.map(\.text), ["Café"], "a Latin-1 SRT was dropped")
        let refused = await service.fetchTranscript(url: binary, type: "application/x-subrip")
        XCTAssertNil(refused, "a binary body became a transcript")
    }

    /// BOM-less ASCII UTF-16 is valid UTF-8 laced with NULs, so a UTF-8-first read must not accept it.
    func test_fetchTranscript_readsUTF16WithAndWithoutBOM_andUTF8WithBOM() async {
        func srt(_ text: String) -> String { "1\n00:00:01,000 --> 00:00:02,000\n\(text)\n" }
        let rows: [(name: String, data: Data, expected: String)] = [
            ("ASCII UTF-16LE, no BOM", srt("Hello").data(using: .utf16LittleEndian)!, "Hello"),
            ("ASCII UTF-16BE, no BOM", srt("Hello").data(using: .utf16BigEndian)!, "Hello"),
            ("UTF-16LE, no BOM", srt("Caf\u{e9}").data(using: .utf16LittleEndian)!, "Café"),
            ("UTF-16 with BOM", Data([0xFF, 0xFE]) + srt("Caf\u{e9}").data(using: .utf16LittleEndian)!, "Café"),
            ("UTF-8 with BOM", Data([0xEF, 0xBB, 0xBF]) + Data(srt("Caf\u{e9}").utf8), "Café"),
        ]
        let service = TranscriptService(session: ScriptedStatusURLProtocol.session())
        for row in rows {
            let url = "https://transcript-encoding.test/\(UUID().uuidString)/t.srt"
            ScriptedStatusURLProtocol.respond(to: url, status: 200, data: row.data)
            let read = await service.fetchTranscript(url: url, type: "application/x-subrip")
            XCTAssertEqual(read?.items.map(\.text), [row.expected], row.name)
        }
        // Even length, every NUL on one side: shaped like big-endian UTF-16, but binary.
        let binary = "https://transcript-encoding.test/\(UUID().uuidString)/t.srt"
        ScriptedStatusURLProtocol.respond(to: binary, status: 200,
                                          data: Data([0x25, 0x50, 0x44, 0x46, 0x00, 0x01, 0x00, 0x02, 0x00, 0x80]))
        let refused = await service.fetchTranscript(url: binary, type: "application/x-subrip")
        XCTAssertNil(refused, "an even-length binary body was read as UTF-16")

        // Valid UTF-8 holding one stray NUL stays UTF-8, whatever its length: a single NUL is not UTF-16's density.
        for wantEven in [true, false] {
            var body = "WEBVTT\n\n00:00.000 --> 00:01.000\nHello\nA"
            if (body.utf8.count + 1).isMultiple(of: 2) != wantEven { body += "B" }
            let data = Data(body.utf8) + Data([0x00])
            XCTAssertEqual(data.count.isMultiple(of: 2), wantEven, "precondition")
            let url = "https://transcript-encoding.test/\(UUID().uuidString)/t.vtt"
            ScriptedStatusURLProtocol.respond(to: url, status: 200, data: data)
            let read = await service.fetchTranscript(url: url, type: "text/vtt")
            let name = wantEven ? "even-length UTF-8 with a NUL" : "odd-length UTF-8 with a NUL"
            XCTAssertEqual(read?.items.first?.text.hasPrefix("Hello"), true, "\(name): \(String(describing: read?.items.map(\.text)))")
        }
    }


    func test_parseSRT_ignoresCueCoordinatesAfterTheEndTime() {
        let srt = "1\n00:00:01,000 --> 00:00:04,000 X1:100 X2:200 Y1:10 Y2:50\nHi\n"
        let transcript = TranscriptService.parseContentSync(srt, url: "a.srt", type: "application/x-subrip")
        XCTAssertEqual(transcript.items.first?.start, 1)
        XCTAssertEqual(transcript.items.first?.duration, 3)
    }

}

/// Holds every request until the test releases it, so a fetch can be removed from under while it is in flight. After `release` it
/// answers at once. One test at a time uses it.
private final class HeldResponseURLProtocol: URLProtocol {
    private static let lock = NSLock()
    // Concurrency-safety: every access holds `lock`.
    nonisolated(unsafe) private static var held: [HeldResponseURLProtocol] = []
    nonisolated(unsafe) private static var released: Data?
    nonisolated(unsafe) private static var onStart: (@Sendable () -> Void)?

    static func session(onStart: @escaping @Sendable () -> Void) -> URLSession {
        lock.withLock {
            held = []
            released = nil
            Self.onStart = onStart
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldResponseURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// Answers every held request 200 with `body`, and every later one at once.
    static func release(body: String) {
        let waiting: [HeldResponseURLProtocol] = lock.withLock {
            released = Data(body.utf8)
            defer { held = [] }
            return held
        }
        for request in waiting { request.answer(Data(body.utf8)) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (body, notify): (Data?, (@Sendable () -> Void)?) = Self.lock.withLock {
            if let body = Self.released { return (body, nil) }
            Self.held.append(self)
            return (nil, Self.onStart)
        }
        if let body { answer(body) } else { notify?() }
    }

    override func stopLoading() {}

    private func answer(_ body: Data) {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
