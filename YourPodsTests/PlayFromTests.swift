// YourPodsTests/PlayFromTests.swift
import XCTest
@testable import YourPods

/// "Play from m:ss" on the episode page: the words VoiceOver says, and the wiring from a deep link to
/// the button. Whether the button seeks or starts is not decided here: it is the shared
/// `EpisodeDetailSheetHelper.tapStartsEpisode`, pinned by `test_tapStartsEpisode_table`.
final class PlayFromTests: XCTestCase {

    // MARK: - What VoiceOver says

    func test_spokenPosition_keepsTheSecondsWhenThereIsAMinute() {
        let table: [(seconds: Int, expected: String)] = [
            (754, "12 minutes 34 seconds"),
            (0, "0 seconds"),
            (45, "45 seconds"),
            (60, "1 minute"),
            (61, "1 minute 1 second"),
            (3600, "1 hour"),
            (3605, "1 hour 5 seconds"),
            (3661, "1 hour 1 minute 1 second"),
            (7384, "2 hours 3 minutes 4 seconds"),
            (-5, "0 seconds"),
        ]
        for row in table {
            XCTAssertEqual(PlayFromCopy.spokenPosition(row.seconds), row.expected, "\(row.seconds) s")
        }
    }

    func test_accessibilityLabel_isPlayFromThePosition() {
        XCTAssertEqual(PlayFromCopy.accessibilityLabel(seconds: 754), "Play from 12 minutes 34 seconds")
    }

    // MARK: - Is the button offered

    /// A position at or past the end would finish the episode instead of playing it (completion, sync, archive, Up Next
    /// advance), so such a link behaves like one without `t`, as a negative `t` already does. An unknown duration keeps the button.
    func test_isOffered_table() {
        let table: [(why: String, seconds: Int, duration: Int?, expected: Bool)] = [
            ("t before the end shows the button", 754, 3000, true),
            ("EDGE: one second before the end shows it", 2999, 3000, true),
            ("EDGE: t equal to the duration hides it", 3000, 3000, false),
            ("t past the end hides it", 3730, 3000, false),
            ("t=0 on a known duration shows it", 0, 3000, true),
            ("an unknown duration (nil) shows it", 754, nil, true),
            ("an unknown duration (0) shows it", 754, 0, true),
            ("EDGE: an unknown duration shows even a huge t", 360_000, 0, true),
            ("EDGE: t=0 with an unknown duration shows it", 0, nil, true),
            ("EDGE: a negative duration is unknown", 754, -1, true),
            ("EDGE: a negative t is no position", -5, nil, false),
        ]
        for row in table {
            XCTAssertEqual(PlayFromOffer.isOffered(seconds: row.seconds, durationSeconds: row.duration), row.expected, row.why)
        }
    }

    // MARK: - Wiring

    private func app(_ relative: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/\(relative)"), encoding: .utf8)
    }

    /// The text between the first `start` and the next `end` after it.
    private func slice(from start: String, to end: String, in source: String) throws -> String {
        let from = try XCTUnwrap(source.range(of: start), "missing \(start)")
        let to = try XCTUnwrap(source.range(of: end, range: from.upperBound..<source.endIndex), "missing \(end) after \(start)")
        return String(source[from.lowerBound..<to.lowerBound])
    }

    func test_deepLink_carriesPlayFromFromTheRouterToTheEpisodeSheet() throws {
        let router = try app("Services/DeepLinkRouter.swift")
        XCTAssertTrue(router.contains("return .knownEpisode(guid: guid, clip: clip, playFrom: playFrom)"))
        XCTAssertFalse(router.contains("keeps today's outcome exactly"), "the comment that pinned the old outcome is gone")
        XCTAssertFalse(router.contains("keeps today's shape exactly"), "so is the one on the outcome")
        XCTAssertTrue(try app("State/NavigationState.swift").contains("GuidSheetItem(id: guid, clip: clip, playFrom: playFrom)"))
        XCTAssertTrue(try app("Views/ContentView.swift").contains("EpisodeDetailSheet(episode: ep, clip: item.clip, playFrom: item.playFrom)"))
    }

    func test_episodeSheet_leadsWithPlayFrom_aboveThePlayButton_andDecidesThroughTheSharedHelper() throws {
        let sheet = try app("Views/EpisodeDetailSheet.swift")
        XCTAssertTrue(sheet.contains("let playFrom: Int?"))
        XCTAssertTrue(sheet.contains("playFrom: Int? = nil, upNextClip: QueueItem? = nil) {"),
                      "every existing caller keeps compiling: playFrom and the Up Next clip (C1) that follows it both default")
        let button = try XCTUnwrap(sheet.range(of: "if let playFrom, clip == nil, PlayFromOffer.isOffered(seconds: playFrom, durationSeconds: episode.durationSeconds) {"),
                                   "a clip share leads with its clip instead, and a t at or past the end offers nothing")
        let primary = try XCTUnwrap(sheet.range(of: "// Primary play button"))
        XCTAssertLessThan(button.lowerBound, primary.lowerBound, "Play from sits above Play Episode")
        XCTAssertTrue(sheet.contains(".accessibilityLabel(PlayFromCopy.accessibilityLabel(seconds: playFrom))"))

        // Between the function and `isCurrentlyPlaying`, so it holds nothing of `startEpisode(at:)`, whose
        // `performEpisodeAction`/`playEpisode(` would otherwise satisfy the order assertions below.
        let action = try slice(from: "private func playFromTimestamp", to: "private var isCurrentlyPlaying", in: sheet)
        XCTAssertFalse(action.contains("startEpisode(at"), "this slice must not be the episode-start path, which never dismisses")
        // The whole condition line through its opening brace: a `!`, an `== false` or a changed argument all fail it.
        XCTAssertTrue(action.contains("if EpisodeDetailSheetHelper.tapStartsEpisode(isShownEpisodeCurrent: isCurrentlyPlaying, isInEpisodeTransition: playerManager.audioManager.isInEpisodeTransition) {"),
                      "the decision is the shared helper, used as it answers")
        let offered = try XCTUnwrap(action.range(of: "guard PlayFromOffer.isOffered(seconds: seconds, durationSeconds: episode.durationSeconds) else"),
                                    "the action cannot be reached with a t the button would not offer")
        XCTAssertLessThan(offered.lowerBound, try XCTUnwrap(action.range(of: "tapStartsEpisode(")).lowerBound, "the guard comes first")
        // A `true` answer plays from the target and the `else` seeks: a swapped `if`/`else` passes a `contains` alone.
        let decide = try XCTUnwrap(action.range(of: "tapStartsEpisode("))
        let play = try XCTUnwrap(action.range(of: "performEpisodeAction"))
        let seek = try XCTUnwrap(action.range(of: "playerManager.seek(to:"))
        XCTAssertLessThan(decide.lowerBound, play.lowerBound, "the decision comes first")
        XCTAssertLessThan(play.lowerBound, seek.lowerBound, "true starts the episode; the else branch seeks")
        XCTAssertTrue(action.contains("playerManager.playEpisode(episode, position: target, settingsOverride: settings)"),
                      "any other episode starts through the normal play path")
        XCTAssertTrue(action.contains("playerManager.seek(to: target)"), "the playing episode is moved, not restarted")
        XCTAssertTrue(action.contains("if !playerManager.isPlaying { playerManager.play() }"), "a paused current episode resumes")
        XCTAssertEqual(action.components(separatedBy: "dismiss()").count - 1, 2, "both branches close the sheet")
        let beforeElse = try XCTUnwrap(action.range(of: "} else {"))
        XCTAssertTrue(action[..<beforeElse.lowerBound].contains("dismiss()"), "the start branch closes the sheet")
        XCTAssertTrue(action[beforeElse.upperBound...].contains("dismiss()"), "so does the seek branch")
    }

    func test_playFromWording_isTheSharedEpisodePreviewsOwnKey() throws {
        let literal = #"Label("Play from \(PlayerManager.formatTimestamp(TimeInterval("#
        for path in ["Views/EpisodeDetailSheet.swift", "Views/SharedEpisodePreviewSheet.swift"] {
            XCTAssertTrue(try app(path).contains(literal), "\(path) words Play from the way the preview sheet does")
        }
    }
}
