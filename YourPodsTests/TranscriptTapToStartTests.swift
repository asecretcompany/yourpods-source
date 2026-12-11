import Foundation
import XCTest
@testable import YourPods

/// On an episode's page, a tap on a transcript line or a chapter of an episode that is not playing starts it there.
/// The decision is a pure function (`TranscriptReaderTimingPolicy.tapAction`); the wiring is held by source scans, because the
/// reader and chapter sheets cannot be rendered in a unit test.
@MainActor
final class TranscriptTapToStartTests: XCTestCase {
    // MARK: - Fixtures

    private static func descriptor(guid: String = "g", audio: String = "https://f.example/a.mp3") -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(
            id: TranscriptEpisodeID(feedURL: "https://f.example/feed", guid: guid), episodeTitle: "Episode",
            podcastTitle: "Podcast", feedLanguage: "en", audioURL: audio,
            transcriptURL: nil, transcriptType: nil, durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }

    private static let shown = TranscriptPresentationRequest(descriptor())
    private static let other = TranscriptPresentationRequest(descriptor(guid: "other", audio: "https://f.example/other.mp3"))
    private static let recorded = DownloadSourceIdentity(podcastURL: "https://f.example/feed",
        originalAudioURL: "https://f.example/a.mp3", fileSizeBytes: 9, fileModificationTimeMilliseconds: 3)

    private typealias Row = (name: String, source: TranscriptReaderSource, cue: TranscriptCue,
                             recorded: DownloadSourceIdentity?, playback: TranscriptPresentationRequest?,
                             loading: Bool, canStart: Bool, expected: TranscriptCueTapAction)

    private static func cue(start: TimeInterval = 10, duration: TimeInterval = 5) -> TranscriptCue {
        TranscriptCue(text: "a line", start: start, duration: duration)
    }

    // MARK: - The decision

    func test_tapAction_table() {
        let valid = Self.cue()
        let rows: [Row] = [
            ("same episode, loaded: seek", .publisher, valid, nil, Self.shown, false, true, .seek),
            ("nothing loaded: start", .publisher, valid, nil, nil, false, true, .start),
            ("another episode loaded: start", .publisher, valid, nil, Self.other, false, true, .start),
            ("same episode, still loading: re-aim by starting", .publisher, valid, nil, Self.shown, true, true, .start),
            ("the players, another episode: nothing", .publisher, valid, nil, Self.other, false, false, .none),
            ("the players, same episode loading: seek, as before", .publisher, valid, nil, Self.shown, true, false, .seek),
            ("Ultra, another episode: start", .ultra, valid, nil, Self.other, false, true, .start),
            ("this device's transcript, another episode: nothing", .generatedOnThisMac, valid, Self.recorded, Self.other, false, true, .none),
            ("this device's transcript, nothing loaded: nothing", .generatedOnThisMac, valid, Self.recorded, nil, false, true, .none),
            ("this device's transcript, same episode, matching input: seek", .generatedOnThisMac, valid, Self.recorded, Self.shown, false, true, .seek),
            ("EDGE: duration 0, another episode: nothing", .publisher, Self.cue(duration: 0), nil, Self.other, false, true, .none),
            ("EDGE: start NaN, another episode: nothing", .publisher, Self.cue(start: .nan), nil, Self.other, false, true, .none),
            ("EDGE: duration infinite, another episode: nothing", .publisher, Self.cue(duration: .infinity), nil, Self.other, false, true, .none),
            ("EDGE: negative start, nothing loaded: nothing", .publisher, Self.cue(start: -1), nil, nil, false, true, .none),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptReaderTimingPolicy.tapAction(cue: row.cue, source: row.source,
                recordedInput: row.recorded, currentInput: Self.recorded, presentation: Self.shown, playback: row.playback,
                playbackIsLoading: row.loading, canStart: row.canStart), row.expected, row.name)
        }
    }

    /// The wrapper builds the presentation from the load key, so a reader with nothing loaded has nothing to tap.
    func test_accessTapAction_usesTheLoadedSource_andIsNoneWithoutOne() async {
        let episode = Self.descriptor()
        let access = TranscriptSourceAccess(generator: nil, publisherLoader: { _, _ in
            Transcript(items: [TranscriptItem(text: "a line", start: 10, duration: 5)], type: "text/plain")
        })
        let cue = Self.cue()
        XCTAssertEqual(access.tapAction(cue: cue, playback: nil, currentInput: nil, playbackIsLoading: false, canStart: true),
                       .none, "nothing loaded yet")
        _ = await access.load(TranscriptEpisodeDescriptor(
            id: episode.id, episodeTitle: "", podcastTitle: "", feedLanguage: nil, audioURL: episode.audioURL,
            transcriptURL: "https://f.example/t.txt", transcriptType: "text/plain", durationSeconds: nil,
            publishedAt: nil, artworkURL: nil), preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        XCTAssertEqual(access.loadedSource, .publisher)
        let loadedKey = TranscriptPresentationRequest(TranscriptEpisodeDescriptor(
            id: episode.id, episodeTitle: "", podcastTitle: "", feedLanguage: nil, audioURL: episode.audioURL,
            transcriptURL: nil, transcriptType: nil, durationSeconds: nil, publishedAt: nil, artworkURL: nil))
        XCTAssertEqual(access.tapAction(cue: cue, playback: nil, currentInput: nil, playbackIsLoading: false, canStart: true), .start)
        XCTAssertEqual(access.tapAction(cue: cue, playback: Self.other, currentInput: nil, playbackIsLoading: false, canStart: true), .start)
        XCTAssertEqual(access.tapAction(cue: cue, playback: loadedKey, currentInput: nil, playbackIsLoading: false, canStart: true), .seek)
        XCTAssertEqual(access.tapAction(cue: cue, playback: loadedKey, currentInput: nil, playbackIsLoading: true, canStart: true), .start)
        XCTAssertEqual(access.tapAction(cue: cue, playback: Self.other, currentInput: nil, playbackIsLoading: false, canStart: false), .none)
    }

    func test_tapStartsEpisode_table() {
        let rows: [(current: Bool, transition: Bool, expected: Bool)] = [
            (true, false, false), (true, true, true), (false, false, true), (false, true, true),
        ]
        for row in rows {
            XCTAssertEqual(EpisodeDetailSheetHelper.tapStartsEpisode(
                isShownEpisodeCurrent: row.current, isInEpisodeTransition: row.transition), row.expected,
                "current \(row.current), transition \(row.transition)")
        }
    }

    // MARK: - Wiring

    func test_theReaderRow_decidesThroughTapAction_andStartsOnlyThroughOnStart() throws {
        let row = try Self.body(of: "private func transcriptRow(", in: "YourPods/YourPods/Views/Components/TranscriptListSheet.swift")
        XCTAssertTrue(row.contains("access.tapAction("), "the tap asks the one decision")
        XCTAssertTrue(row.contains("onStart?(request, item)"), "starting goes through the sheet's onStart")
        XCTAssertFalse(row.contains("access.canSeek("), "the row no longer decides on canSeek alone")
        XCTAssertTrue(row.contains("canStart: onStart != nil"), "a reader without onStart never starts")
        XCTAssertTrue(row.contains("playbackIsLoading: playerManager.audioManager.isInEpisodeTransition"))
    }

    /// The sheet re-renders twice a second while playing: the hint is decided once per `body`, and the row's own modifiers read none
    /// of the playback state (the Button action does, at tap time).
    func test_theReaderHint_isDecidedOncePerBody_notPerRow() throws {
        let path = "YourPods/YourPods/Views/Components/TranscriptListSheet.swift"
        let source = try Self.read(path)
        let row = try Self.body(of: "private func transcriptRow(", in: path)
        let afterAction = try XCTUnwrap(row.range(of: ".buttonStyle(.plain)")).upperBound
        let modifiers = String(row[afterAction...])
        for forbidden in ["currentPlaybackPresentationRequest", "isInEpisodeTransition", "checkedInputSource", "access.tapAction("] {
            XCTAssertFalse(modifiers.contains(forbidden), "the row's modifiers must not read \(forbidden) per row")
        }
        XCTAssertTrue(modifiers.contains("startsOnTap"), "the hint reads the precomputed value")
        let squeezed = source.filter { !$0.isWhitespace }
        XCTAssertEqual(squeezed.components(separatedBy: "letstartsOnTap=").count - 1, 1, "computed once, in body")
        for key in ["a11y.transcript.cue.start.hint", "a11y.transcript.cue.start.matchHint", "a11y.transcript.cue.start.currentMatchHint"] {
            XCTAssertTrue(modifiers.contains("\"\(key)\""), "the start hint \(key) is a bare literal in the hint ternary")
        }
        let hintLines = modifiers.split(separator: "\n").filter { $0.contains(".accessibilityHint(") && $0.contains("startsOnTap") }
        XCTAssertFalse(hintLines.isEmpty, "the hint is one bare-literal ternary on startsOnTap")
        XCTAssertFalse(hintLines.contains { $0.contains("String(localized") || $0.contains("Text(") },
                       "LocalizationAccessibilityGuardTests: the hint stays a bare-literal ternary")
    }

    func test_thePlayersReaders_passNoOnStart() throws {
        for path in ["YourPods/YourPods/Views/PlayerView.swift", "YourPods/YourPods/Views/Components/NowPlayingBar.swift"] {
            let source = try Self.read(path)
            XCTAssertTrue(source.contains("TranscriptListSheet("), path)
            let args = try XCTUnwrap(Self.arguments(ofCall: "TranscriptListSheet(", in: source), path)
            XCTAssertFalse(args.contains("onStart:"), "\(path): the players' readers only seek")
            for chapterCall in Self.allArguments(ofCall: "ChapterListSheet(", in: source) {
                XCTAssertFalse(chapterCall.contains("tapStartsEpisode:") || chapterCall.contains("noteEpisode:"),
                               "\(path): the players' chapter sheets are unchanged")
            }
        }
        let home = try Self.read("YourPods/YourPods/Views/Home/NowPlayingSection.swift")
        for chapterCall in Self.allArguments(ofCall: "ChapterListSheet(", in: home) {
            XCTAssertFalse(chapterCall.contains("tapStartsEpisode:") || chapterCall.contains("noteEpisode:"))
        }
    }

    func test_theEpisodeSheet_startsThroughTheSnapshotPath_withoutDismissing() throws {
        let path = "YourPods/YourPods/Views/EpisodeDetailSheet.swift"
        let source = try Self.read(path)
        let start = try Self.body(of: "private func startEpisode(at", in: path)
        XCTAssertTrue(start.contains("performEpisodeAction"), "a start resolves the episode like Play does")
        XCTAssertTrue(start.contains("playEpisode("), "and plays it")
        XCTAssertTrue(start.contains("position:"), "from the tapped point")
        XCTAssertFalse(start.contains("dismiss()"), "the reader stays open under the listener's finger")
        let transcript = try XCTUnwrap(Self.arguments(ofCall: "TranscriptListSheet(", in: source))
        let onStart = try XCTUnwrap(transcript.range(of: "onStart:"), "the episode page passes onStart")
        let afterOnStart = String(transcript[onStart.upperBound...].prefix(400))
        XCTAssertTrue(afterOnStart.contains("isCurrentTranscriptRequest(request)"), "only for the request the page is showing")
        XCTAssertTrue(afterOnStart.contains("startEpisode(at: item.start)"))
        let chapters = try XCTUnwrap(Self.arguments(ofCall: "ChapterListSheet(", in: source))
        XCTAssertTrue(chapters.contains("tapStartsEpisode: EpisodeDetailSheetHelper.tapStartsEpisode("))
        XCTAssertTrue(source.contains("startEpisode(at: chapter.startTime)"), "the chapter closure starts the episode")
        XCTAssertTrue(source.contains("playerManager.seek(to: chapter.startTime)"), "and still seeks when the episode is the loaded one")
        // The transcript's seek keeps its guard.
        XCTAssertTrue(transcript.contains("isCurrentlyPlaying else { return }"))
    }

    func test_theChapterSheetNote_prefersTheShownEpisode() throws {
        let path = "YourPods/YourPods/Views/Components/ChapterListSheet.swift"
        let sheet = try XCTUnwrap(Self.sheetBody(item: "$noteChapter", in: try Self.read(path)))
        let shown = try XCTUnwrap(sheet.range(of: "noteEpisode"))
        let playing = try XCTUnwrap(sheet.range(of: "audioManager.currentItem"))
        XCTAssertLessThan(shown.lowerBound, playing.lowerBound, "the shown episode wins over the playing one")
        XCTAssertTrue(sheet.contains("!tapStartsEpisode"), "an episode that is not the loaded one never falls back to the playing item")
        // A race can leave neither episode to note on. The sheet then logs and closes itself instead of showing empty
        // (on the Mac an empty sheet is a window with no Done button).
        XCTAssertTrue(sheet.contains("} else {"), "the sheet has an else branch for the race")
        XCTAssertTrue(sheet.contains("logger.debug("), "the race is logged")
        XCTAssertTrue(sheet.contains("noteChapter = nil"), "and the empty sheet clears its own item")
        let source = try Self.read(path)
        XCTAssertTrue(source.contains("Logger(subsystem: \"com.yourpods\", category: \"player\")"))
        let note = try Self.body(of: "private func addNote(for", in: path)
        XCTAssertTrue(note.contains("noteEpisode == nil && tapStartsEpisode"), "no descriptor and a start-on-tap sheet presents nothing")
        XCTAssertTrue(note.contains("logger.debug("), "and the guard logs")
        let detail = try XCTUnwrap(Self.arguments(ofCall: "ChapterListSheet(", in: try Self.read("YourPods/YourPods/Views/EpisodeDetailSheet.swift")))
        XCTAssertTrue(detail.contains("noteEpisode: TranscriptEpisodeDescriptor(episode: episode)"))
    }

    // MARK: - Source reading

    /// A source scan that cannot read its target fails the test. A skip would report as a pass.
    private struct ScanFailure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func read(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text from the declaration to its matching closing brace.
    private static func body(of declaration: String, in path: String) throws -> String {
        let source = try read(path)
        let start = try XCTUnwrap(source.range(of: declaration), "\(declaration) in \(path)")
        guard let open = source[start.upperBound...].firstIndex(of: "{") else { throw ScanFailure("\(declaration) in \(path) has no body") }
        var depth = 0
        var index = open
        while index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" { depth -= 1; if depth == 0 { return String(source[start.lowerBound...index]) } }
            index = source.index(after: index)
        }
        throw ScanFailure("\(declaration) in \(path): braces do not balance")
    }

    private static func sheetBody(item binding: String, in source: String) -> String? {
        guard let start = source.range(of: ".sheet(item: \(binding))") else { return nil }
        return balanced(in: source, from: start.upperBound, open: "{", close: "}")
    }

    private static func arguments(ofCall call: String, in source: String) -> String? {
        allArguments(ofCall: call, in: source).first
    }

    private static func allArguments(ofCall call: String, in source: String) -> [String] {
        var out: [String] = []
        var from = source.startIndex
        while let range = source.range(of: call, range: from..<source.endIndex) {
            // The call's parenthesis, then whatever trailing closure follows it.
            if let args = balanced(in: source, from: source.index(before: range.upperBound), open: "(", close: ")") {
                out.append(args)
            }
            from = range.upperBound
        }
        return out
    }

    private static func balanced(in source: String, from: String.Index, open: Character, close: Character) -> String? {
        guard let first = source[from...].firstIndex(of: open) else { return nil }
        var depth = 0
        var index = first
        while index < source.endIndex {
            if source[index] == open { depth += 1 }
            if source[index] == close { depth -= 1; if depth == 0 { return String(source[first...index]) } }
            index = source.index(after: index)
        }
        return nil
    }
}
