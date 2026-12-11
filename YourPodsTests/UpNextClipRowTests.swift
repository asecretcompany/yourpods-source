import SwiftUI
import UIKit
import XCTest
@testable import YourPods

/// The Up Next clip row: what it says, what it offers, what its
/// VoiceOver element reads, and how an Up Next run owns the player.
///
/// The row's wiring (the list draws it, the menu and the VoiceOver actions come from the shared action list, the
/// removal dialog never offers "Remove & Mark as Played" for it) is read from `QueueView.swift` with `SourceScanning`,
/// because nothing else would notice a row that a helper describes and the list never draws.
@MainActor
final class UpNextClipRowTests: XCTestCase {

    // MARK: - Fixtures

    private static let episodeTitle = "The Episode"
    private static let podcastTitle = "The Show"
    private static let dot = " \u{00B7} "

    private func clipRow(_ clip: QueueClip) -> QueueItem {
        QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss",
            audioUrl: "https://cdn.example.com/ep.mp3", episodeTitle: Self.episodeTitle,
            podcastTitle: Self.podcastTitle, artworkUrl: nil, durationSeconds: 7200))
    }

    private func moment() throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: "ultra-moment:m1", title: "A moment", startSec: 110, endSec: 2100,
                                parts: nil, episodeGuid: "ep-guid"))
    }

    private func topic() throws -> QueueClip {
        try XCTUnwrap(QueueClip(id: "ultra-topic:t1", title: "The whole topic", startSec: 100, endSec: 420,
                                parts: [QueueClipPart(startSec: 100, endSec: 160), QueueClipPart(startSec: 300, endSec: 420)],
                                episodeGuid: "ep-guid"))
    }

    fileprivate static func episodeItem(id: String, title: String, podcast: String) -> QueueItem {
        QueueItem(id: id, title: title, podcastTitle: podcast, audioUrl: "https://x/\(id).mp3", artworkUrl: nil,
                  durationSeconds: nil, podcastUrl: "https://x/feed", pubDate: nil)
    }

    // MARK: - The detail line

    /// "{start}–{end} · {length} · {episode} · {podcast}". The length is the locale's own spelling, so it is read from
    /// `QueueClipText` (pinned in `QueueClipModelTests`); the range, the order and the separator are literal here.
    func test_clipRowDetail() throws {
        let momentClip = try moment()
        let topicClip = try topic()
        let rows: [(name: String, item: QueueItem, expected: String)] = [
            ("a moment: its own range and length",
             clipRow(momentClip),
             "1:50\u{2013}35:00" + Self.dot + QueueClipText.length(momentClip) + Self.dot + "The Episode" + Self.dot + "The Show"),
            ("a topic: the outer span, the parts added up",
             clipRow(topicClip),
             "1:40\u{2013}7:00" + Self.dot + QueueClipText.length(topicClip) + Self.dot + "The Episode" + Self.dot + "The Show"),
        ]
        for row in rows {
            XCTAssertEqual(UpNextClipRowText.detail(row.item), row.expected, row.name)
        }
        XCTAssertNotEqual(QueueClipText.length(momentClip), QueueClipText.length(topicClip),
                          "the two rows differ in length, so a detail that ignored the clip would fail one of them")
    }

    func test_EDGE_aTopicRowReadsItsPartsAddedUp_notItsOuterSpan() throws {
        let item = clipRow(try topic())
        // 60 s + 120 s = 3 min; the outer span 1:40 to 7:00 is 5 min 20 s.
        XCTAssertTrue(UpNextClipRowText.detail(item).contains("3"), UpNextClipRowText.detail(item))
        XCTAssertFalse(UpNextClipRowText.detail(item).contains("20 sec"), "the outer span's 5 min 20 s must not show")
    }

    func test_EDGE_anEpisodeRowHasNoClipDetail() {
        let episode = Self.episodeItem(id: "e", title: "E", podcast: "P")
        XCTAssertEqual(UpNextClipRowText.detail(episode), "")
    }

    // MARK: - VoiceOver

    /// The row's VoiceOver label leads with the clip's kind, the word the pill shows, so a listener who hears "Topic" or "Moment"
    /// knows what a tap plays. The Watch compiles `EpisodeAccessibility` without `QueueClip`, so it takes a Bool, not the kind.
    func test_clipRowLabel_namesTheKind_table() {
        let table: [(isTopic: Bool, title: String, expected: String)] = [
            (true, "The whole topic", "Topic: The whole topic, 5 min, from The Episode, The Show"),
            (false, "A moment", "Moment: A moment, 5 min, from The Episode, The Show"),
        ]
        for row in table {
            let label = EpisodeAccessibility.clipRowLabel(isTopic: row.isTopic, clipTitle: row.title, length: "5 min",
                                                          episodeTitle: "The Episode", podcastTitle: "The Show")
            XCTAssertEqual(label, row.expected, "isTopic: \(row.isTopic)")
        }
    }

    // MARK: - The pill's word

    func test_theBadge_readsTopicOrMoment_byTheRowsKind() {
        XCTAssertEqual(UpNextClipRowText.badge(.topic), "Topic")
        XCTAssertEqual(UpNextClipRowText.badge(.moment), "Moment")
    }

    func test_clipRowActions_haveNoDownloadHideOrMarkAsPlayed() {
        let names = EpisodeAccessibility.clipRowActionNames()
        XCTAssertEqual(names, ["Play", "Play Next", "Mark Done", "Remove from Queue", "Share", "Details"])
        let forbidden: Set<String> = ["Download", "Remove Download", "Retry Download", "Hide", "Unhide",
                                      "Mark as Played", "Mark as Unplayed"]
        XCTAssertTrue(forbidden.isDisjoint(with: names), "a clip row offers \(forbidden.intersection(names))")
    }

    /// The playing clip row's context menu and rotor do what the playing episode row does, which has no
    /// Play. `perform(.play)` restarts the clip from part 1 with `initialPosition: 0`, even when it is paused, so a row that
    /// is playing never lists it; every other row lists all six, in `ClipRowAction`'s order.
    func test_clipRowActions_dropPlayOnlyWhileTheRowPlays() {
        let table: [(name: String, isPlaying: Bool, expected: [EpisodeAccessibility.ClipRowAction])] = [
            ("a row that is not playing offers all six", false,
             [.play, .playNext, .markDone, .removeFromQueue, .share, .details]),
            ("the playing row offers all but Play", true,
             [.playNext, .markDone, .removeFromQueue, .share, .details]),
        ]
        for row in table {
            XCTAssertEqual(EpisodeAccessibility.clipRowActions(isPlaying: row.isPlaying), row.expected, row.name)
        }
        XCTAssertEqual(EpisodeAccessibility.clipRowActions(isPlaying: false).map(\.name), EpisodeAccessibility.clipRowActionNames(),
                       "an idle row's actions are the names `clipRowActionNames()` lists")
        XCTAssertFalse(EpisodeAccessibility.clipRowActions(isPlaying: true).map(\.name).contains("Play"),
                       "the playing row's rotor never reads Play")
    }

    // MARK: - The view, read from source

    private func queueViewSource() throws -> [Character] {
        let url = SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/QueueView.swift")
        return SourceScanning.prepared(try String(contentsOf: url, encoding: .utf8), keepStrings: true)
    }

    /// The braces of the declaration that starts with `marker`, which must appear exactly once.
    private func region(of marker: String, in chars: [Character], file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let starts = SourceScanning.indices(of: marker, in: chars)
        XCTAssertEqual(starts.count, 1, "`\(marker)` found \(starts.count) times", file: file, line: line)
        let start = try XCTUnwrap(starts.first, "no `\(marker)` in QueueView.swift", file: file, line: line)
        let open = try XCTUnwrap(chars[start...].firstIndex(of: "{"), "no body after `\(marker)`", file: file, line: line)
        let close = try XCTUnwrap(SourceScanning.matching(chars, open: open), "unbalanced body after `\(marker)`", file: file, line: line)
        return String(chars[open...close])
    }

    func test_theClipRowView_offersNoDownloadHideOrMarkAsPlayed() throws {
        let row = try region(of: "private struct UpNextClipRow: View", in: try queueViewSource())
        for forbidden in ["Download", "downloadManager", "onDownloadTap", "\"Hide\"", "\"Unhide\"", "toggleHidden",
                          "Mark as Played", "markQueuedEpisodeAsPlayed", "markCurrentEpisodeAsPlayed"] {
            XCTAssertFalse(row.contains(forbidden), "the clip row mentions `\(forbidden)`")
        }
    }

    /// Share is offered by the menu and by VoiceOver only while Ultra is on, and runs the row's clip through the clip presenter.
    func test_theClipRowView_offersShareOnlyWhileUltraIsOn() throws {
        let row = try region(of: "private struct UpNextClipRow: View", in: try queueViewSource())
        let squeezed = row.filter { !$0.isWhitespace }
        XCTAssertTrue(squeezed.contains("@Environment(\\.ultraStore)privatevarultraStore"))
        XCTAssertTrue(squeezed.contains("privatevarcanShare:Bool{ultraStore?.isEnabled==true}"))
        XCTAssertTrue(squeezed.contains("ifcanShare{Button{perform(.share)}"), "the context menu's Share")
        XCTAssertTrue(squeezed.contains("ifaction!=.share||canShare{"), "and the VoiceOver action")
        XCTAssertTrue(squeezed.contains("EpisodeDetailSheetHelper.resolveEpisodeForDisplay(guid:item.queueClip?.episodeGuid??item.audioUrl,subscriptions:podcastManager.subscriptions,fallbackQueueItem:item.episodeOfClip)?.link"),
                      "the share link is the episode's page, resolved from the subscriptions like Details")
        XCTAssertTrue(squeezed.contains("ClipSharePresenter.share(run:run,source:source,episodeLink:link)"))
    }

    func test_theClipRowView_takesItsActionsFromTheSharedList() throws {
        let row = try region(of: "private struct UpNextClipRow: View", in: try queueViewSource())
        XCTAssertTrue(row.filter { !$0.isWhitespace }.contains("ForEach(EpisodeAccessibility.clipRowActions(isPlaying:marks.isPlaying),id:\\.self)"),
                      "the VoiceOver actions are the shared list (EpisodeAccessibility.clipRowActions(isPlaying:), built from ClipRowAction.allCases, which clipRowActionNames() names), not a second copy")
        XCTAssertFalse(row.contains("ClipRowAction.allCases"), "the row never walks the full list: the playing row drops Play")
        XCTAssertTrue(row.contains("EpisodeAccessibility.clipRowLabel("), "the one element reads EpisodeAccessibility.clipRowLabel")
        XCTAssertTrue(row.contains("UpNextClipBadge(text: UpNextClipRowText.badge(kind))"), "the pill names the row's kind")
        XCTAssertTrue(row.contains("isTopic: kind == .topic"), "and so does the VoiceOver label")
        XCTAssertTrue(row.contains("accessibilityElement(children: .ignore)"), "one element")
        XCTAssertTrue(row.contains("preserveCurrent: true"), "a tap is a tapped entry (ClipRowEntryTests pins the site)")
    }

    /// The playing clip row's context menu and rotor leave Play out, as the playing episode row's do (`NowPlayingQueueRow` has no
    /// Play). Only the tap path was changed before: `perform(.play)` calls `playClip()`, which restarts the clip from part 1 with
    /// `initialPosition: 0`, paused or not. So the menu's Play button sits inside `if !marks.isPlaying`, the rotor walks the helper
    /// that drops it, and the one other way to a restart (`activate`) is reached only for a row that is not playing.
    func test_thePlayingClipRow_offersNoPlayInItsContextMenuOrRotor() throws {
        let row = try region(of: "private struct UpNextClipRow: View", in: try queueViewSource()).filter { !$0.isWhitespace }
        XCTAssertEqual(row.components(separatedBy: "perform(.play)").count - 1, 1, "the menu's Play is the only `perform(.play)`")
        XCTAssertTrue(row.contains("if!marks.isPlaying{Button{perform(.play)}"), "the menu's Play button is gated on the row not playing")
        XCTAssertTrue(row.contains("ForEach(EpisodeAccessibility.clipRowActions(isPlaying:marks.isPlaying),id:\\.self)"),
                      "the rotor walks the actions that drop Play for the playing row")
        XCTAssertTrue(row.contains("Button{activate(isPlaying:marks.isPlaying)}"), "the tap decides by the same `marks.isPlaying`")
        // The NowPlayingQueueRow the clip row mirrors: no Play, in its menu or its actions.
        let nowPlaying = try region(of: "private struct NowPlayingQueueRow: View", in: try queueViewSource())
        XCTAssertFalse(nowPlaying.contains("\"Play\""), "the playing episode row has no Play, which is what the clip row mirrors")
    }

    /// The row's own Play Next (the context menu, the VoiceOver action, the keyboard) goes through the player, which lets a
    /// clip that failed earlier in the session play again. `AudioManager.moveToTop` alone would leave it passed over.
    func test_theClipRowsPlayNext_goesThroughThePlayer_neverStraightToTheQueue() throws {
        let row = try region(of: "private struct UpNextClipRow: View", in: try queueViewSource()).filter { !$0.isWhitespace }
        XCTAssertTrue(row.contains("case.playNext:playerManager.playNextClipRow(item)"), "Play Next is the player's playNextClipRow")
        XCTAssertFalse(row.contains("moveToTop("), "the row never moves itself with the queue's moveToTop")
    }

    /// Details names the clip's episode by its episode fields. The clip id is not an episode guid, so `guid: item.id` (or the
    /// queue's own `resolveEpisode`, which keys on `item.id`) would show a transient "episode" titled for the clip, or nothing.
    func test_theClipRowsDetails_resolveByTheEpisodeFields_neverTheClipId() throws {
        let row = try region(of: "private struct UpNextClipRow: View", in: try queueViewSource()).filter { !$0.isWhitespace }
        XCTAssertTrue(row.contains("EpisodeDetailSheetHelper.resolveEpisodeForDisplay(guid:item.queueClip?.episodeGuid??item.audioUrl,"),
                      "the guid is the clip's episode guid, else the audio URL")
        XCTAssertTrue(row.contains("fallbackQueueItem:item.episodeOfClip"), "the fallback is the episode row of the clip")
        XCTAssertFalse(row.contains("guid:item.id"), "the clip id is never the episode guid")
        XCTAssertFalse(row.contains("resolveEpisode("), "QueueView.resolveEpisode keys on item.id, which is the clip id for this row")
    }

    func test_theUpNextList_drawsAClipRowWithUpNextClipRow() throws {
        let chars = try queueViewSource()
        let list = try region(of: "ForEach(upcoming)", in: chars)
        let squeezed = list.filter { !$0.isWhitespace }
        guard let clipBranch = squeezed.range(of: "UpNextClipRow(") else { return XCTFail("the Up Next list never draws UpNextClipRow") }
        XCTAssertTrue(squeezed[..<clipBranch.lowerBound].hasSuffix("ifitem.isClipRow{"),
                      "the clip branch is `if item.isClipRow {` immediately before UpNextClipRow(: an inverted or other condition fails this")
        XCTAssertTrue(squeezed[clipBranch.upperBound...].contains("}else{UpNextQueueRow("),
                      "an episode row is the else branch and still draws UpNextQueueRow")
    }

    func test_theDriverIsReadInTheRowsBody_neverInQueueViewBody() throws {
        let chars = try queueViewSource()
        let queueView = try region(of: "struct QueueView: View", in: chars)
        XCTAssertFalse(queueView.contains("upNextDriver"), "QueueView.body would re-render the whole list on every driver change")
        let row = try region(of: "private struct UpNextClipRow: View", in: chars)
        XCTAssertTrue(row.contains("upNextDriver"), "the row reads the driver's playingRowId and failedRowIds itself")
    }

    func test_theRemovalPath_routesAClipRowAwayFromMarkAsPlayed() throws {
        let chars = try queueViewSource()
        let handle = try region(of: "private func handleRemoveItem(", in: chars)
        XCTAssertTrue(handle.contains("UpNextClipRowText.removal(under:"), "swipe-delete and the Delete key go through the removal table")
        XCTAssertTrue(handle.contains("markClipRowDone("), "the Mark Done outcome reaches PlayerManager.markClipRowDone")
        XCTAssertTrue(handle.contains("removeClipRow("), "the Remove outcome reaches PlayerManager.removeClipRow")

        // The dialog, read from its own anchor so the list's `if item.isClipRow` in `body` cannot stand in for its gate: the slice runs
        // from `isPresented: $showRemovalDialog` to the "Remove & Mark as Played" literal. It must hold the dialog's gate, with Mark Done
        // inside the clip branch, and the literal must open the `else` of that gate.
        let anchors = SourceScanning.indices(of: "isPresented: $showRemovalDialog", in: chars)
        XCTAssertEqual(anchors.count, 1, "the removal dialog's anchor was found \(anchors.count) times")
        let queueView = String(chars)
        let anchor = try XCTUnwrap(queueView.range(of: "isPresented: $showRemovalDialog"), "the removal dialog moved")
        let literal = try XCTUnwrap(queueView.range(of: "\"Remove & Mark as Played\"", range: anchor.upperBound..<queueView.endIndex),
                                    "the dialog lost its Remove & Mark as Played button")
        let slice = queueView[anchor.lowerBound..<literal.lowerBound].filter { !$0.isWhitespace }
        let gate = "ifitemToRemove?.isClipRow==true{"
        let gateRange = try XCTUnwrap(slice.range(of: gate), "the dialog never asks whether the row to remove is a clip")
        XCTAssertEqual(slice.components(separatedBy: gate).count - 1, 1, "one gate")
        XCTAssertTrue(slice.hasSuffix("}else{Button("), "Remove & Mark as Played is the `else` of the dialog's clip gate")
        let clipBranch = slice[gateRange.upperBound...].dropLast("}else{Button(".count)
        XCTAssertTrue(clipBranch.contains("markClipRowDone("), "the clip branch's button files the done mark and takes the row out")
        XCTAssertTrue(clipBranch.contains("EpisodeAccessibility.Action.markDone"), "and is named Mark Done")
        XCTAssertFalse(clipBranch.contains("markQueuedEpisodeAsPlayed") || clipBranch.contains("markCurrentEpisodeAsPlayed"),
                       "the clip branch never calls the Mark as Played routes, which refuse a clip row")
    }

    // MARK: - What the driver says about a row

    func test_marks_followTheDriver() {
        let rows: [(name: String, playing: String?, failed: Set<String>, expected: UpNextClipRowText.Marks)] = [
            ("no driver", nil, [], .init(isPlaying: false, cannotPlay: false)),
            ("this row plays", "r", [], .init(isPlaying: true, cannotPlay: false)),
            ("another row plays", "other", [], .init(isPlaying: false, cannotPlay: false)),
            ("this row failed", nil, ["r"], .init(isPlaying: false, cannotPlay: true)),
            ("another row failed", "r", ["other"], .init(isPlaying: true, cannotPlay: false)),
            ("one of two failed rows", nil, ["other", "r"], .init(isPlaying: false, cannotPlay: true)),
        ]
        for row in rows {
            XCTAssertEqual(UpNextClipRowText.marks(rowId: "r", playingRowId: row.playing, failedRowIds: row.failed), row.expected, row.name)
        }
    }

    // MARK: - Removal under the listener's preference

    func test_removal_underEachPreference() {
        let table: [(QueueRemovalAction, UpNextClipRowText.Removal?)] = [
            (.removeOnly, .remove),
            // Mark as Played refuses a clip row (PlayerManager.markQueuedEpisodeAsPlayed); the clip's own "consumed" is Mark Done,
            // as clearAllQueue already treats it.
            (.removeAndMarkPlayed, .markDone),
            (.ask, nil),
        ]
        for (action, expected) in table {
            XCTAssertEqual(UpNextClipRowText.removal(under: action), expected, "\(action)")
        }
    }

    // MARK: - The badge grows

    /// "Tema" is 4 letters; Italian "Argomento" and Dutch "Onderwerp" are longer, and Dynamic Type grows all of them. The pill
    /// takes its ideal width: it neither truncates in a narrow proposal nor stays the size of "Tema".
    func test_theBadge_growsWithTheWordAndTheTextSize_andNeverTruncates() {
        func width(_ text: String, _ size: DynamicTypeSize, proposal: CGFloat = 1000) -> CGFloat {
            let host = UIHostingController(rootView: UpNextClipBadge(text: text).environment(\.dynamicTypeSize, size))
            return host.sizeThatFits(in: CGSize(width: proposal, height: 1000)).width
        }
        XCTAssertGreaterThan(width("Tema", .large), 0, "the badge draws")
        XCTAssertGreaterThan(width("Argomento", .large), width("Tema", .large), "it is wider than es")
        XCTAssertGreaterThan(width("Onderwerp", .accessibility5), width("Onderwerp", .large), "AX5 is wider than the default size")
        for word in ["Topic", "Moment", "Argomento", "Onderwerp"] {
            XCTAssertEqual(width(word, .accessibility5, proposal: 40), width(word, .accessibility5),
                           "\(word) at AX5 keeps its ideal width inside a 40 pt proposal: it is not squeezed or truncated")
        }
    }

    // MARK: - The player

    @MainActor
    private final class FakeEngine: PlaylistSegmentEngine {
        var isInSegmentSession = false
        var enginePosition: TimeInterval = 0
        var engineIsPlaying = false
        var engineIntendsPlayback: Bool { engineIsPlaying }
        var currentItem: QueueItem? = UpNextClipRowTests.episodeItem(id: "listener-episode", title: "A", podcast: "P")

        func beginSegmentSession() { isInSegmentSession = true; engineIsPlaying = false }
        func loadSegment(_ item: QueueItem, autoPlay: Bool, keepingRate: Bool) async {
            currentItem = item
            enginePosition = TimeInterval(item.positionSeconds)
            engineIsPlaying = autoPlay
        }
        func seekSegment(to seconds: TimeInterval) { enginePosition = seconds }
        func pauseSegment() { engineIsPlaying = false }
        func resumeSegment() { engineIsPlaying = true }
        func endSegmentSession() { isInSegmentSession = false; engineIsPlaying = false }
    }

    @MainActor
    private final class SilentCue: UltraCuePlaying {
        func playCue() async {}
        func stopCue() {}
    }

    @MainActor
    private final class SilentAnnouncer: UltraJumpAnnouncing {
        func announce(_ text: String, limit: Duration) async {}
    }

    private let source = UltraRunSource(
        episodeGuid: "ep-guid", podcastUrl: "https://feed.example.com/rss", audioUrl: "https://cdn.example.com/ep.mp3",
        episodeTitle: "The Episode", podcastTitle: "The Show", artworkUrl: nil, durationSeconds: 7200)

    private func playing(_ run: UltraRun, origin: UltraRunOrigin) async -> (player: UltraRunPlayer, part: QueueItem?) {
        let engine = FakeEngine()
        let player = UltraRunPlayer(
            engine: engine, cue: SilentCue(), announcer: SilentAnnouncer(),
            settings: { UltraRunSettings(jumpNote: false, jumpSound: false, nextLeavesTopic: false) },
            resumeListener: {}, currentItemId: { engine.currentItem?.id }, localFile: { _ in nil },
            account: { "listener@example.com" }, onFinished: { _, _ in }, sleep: { _ in })
        player.play(run, source: source, origin: origin)
        for _ in 0..<1_000 where player.status != .playing { await Task.yield() }
        return (player, engine.currentItem)
    }

    private func runs() throws -> [(name: String, run: UltraRun)] {
        [("a moment", try XCTUnwrap(UltraRun(moment: UltraMoment(id: "ultra-moment:m1", startSec: 100, endSec: 160,
                                                                  title: "A moment", quote: nil)))),
         ("a topic", try XCTUnwrap(UltraRun(topic: UltraTopic(id: "ultra-topic:t1", title: "The whole topic", summary: nil,
                                                               parts: [UltraPart(startSec: 754, endSec: 1201), UltraPart(startSec: 6020, endSec: 6262)],
                                                               totalSec: nil, played: false))))]
    }

    func test_anUpNextRun_ownsThePlayer_andNamesItsSourceEpisode() async throws {
        for (name, run) in try runs() {
            let (player, part) = await playing(run, origin: .upNext(rowId: "r"))
            let current = try XCTUnwrap(part, "[\(name)] a part is current")
            XCTAssertEqual(player.status, .playing, name)
            XCTAssertTrue(current.isUltraRunPart, name)

            let owns = UltraResultsLayout.ownsPlayer(status: player.status, itemIsRunPart: current.isUltraRunPart)
            XCTAssertTrue(owns, "[\(name)] an Up Next run owns the player exactly as a screen run does")
            let episode = UltraResultsLayout.playerEpisode(for: current, runSource: player.source, ownsPlayer: owns)
            XCTAssertEqual(episode.guid, "ep-guid", "[\(name)] Note, Share, Details and Hide name the source episode, not the part")
            XCTAssertTrue(episode.isRunSource, name)
            XCTAssertEqual(episode.title, "The Episode", name)
        }
    }

    // MARK: - The line under the clip's title (Player)

    /// The helper decides the line; the two players have to ask it, and the mini player's spoken label with the list separator.
    func test_bothPlayers_drawTheirSubtitleFromTheLayoutHelper() throws {
        for (path, minimum) in [("YourPods/YourPods/Views/PlayerView.swift", 1), ("YourPods/YourPods/Views/Components/NowPlayingBar.swift", 2)] {
            let url = SourceScanning.repoRoot().appendingPathComponent(path)
            let text = String(SourceScanning.prepared(try String(contentsOf: url, encoding: .utf8), keepStrings: true))
            let calls = text.components(separatedBy: "UltraResultsLayout.playerSubtitle(").count - 1
            XCTAssertGreaterThanOrEqual(calls, minimum, "\(path) asks the helper \(calls) time(s)")
        }
        let bar = try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/Views/Components/NowPlayingBar.swift"),
                             encoding: .utf8)
        XCTAssertTrue(bar.contains("separator: EpisodeAccessibility.listSeparator"), "the spoken label joins with the pause marker, not a middle dot")
    }

    func test_anUpNextClipShowsItsEpisodeAndPodcastUnderItsTitle_aScreenRunDoesNot() async throws {
        let run = try XCTUnwrap(runs().first).run
        let (upNextPlayer, upNextPart) = await playing(run, origin: .upNext(rowId: "r"))
        let (screenPlayer, screenPart) = await playing(run, origin: .screen)
        let upNext = try XCTUnwrap(upNextPart)
        let screen = try XCTUnwrap(screenPart)
        let engineEpisode = Self.episodeItem(id: "e", title: "Whole", podcast: "Other Show")
        let up = UltraRunOrigin.upNext(rowId: "r")

        let rows: [(name: String, item: QueueItem, source: UltraRunSource?, origin: UltraRunOrigin, owns: Bool, expected: String)] = [
            ("an Up Next run that owns the player", upNext, upNextPlayer.source, upNextPlayer.origin, true, "The Episode\(Self.dot)The Show"),
            ("a screen run that owns the player: unchanged", screen, screenPlayer.source, screenPlayer.origin, true, "The Show"),
            ("an Up Next run that no longer owns the player", upNext, upNextPlayer.source, up, false, "The Show"),
            ("an ordinary episode while an Up Next run is on", engineEpisode, upNextPlayer.source, up, true, "Other Show"),
            ("no source", upNext, nil, up, true, "The Show"),
        ]
        for row in rows {
            XCTAssertEqual(UltraResultsLayout.playerSubtitle(for: row.item, runSource: row.source, origin: row.origin, ownsPlayer: row.owns),
                           row.expected, row.name)
        }
        XCTAssertEqual(upNextPlayer.origin, up)
        XCTAssertEqual(screenPlayer.origin, .screen)
        XCTAssertEqual(UltraResultsLayout.playerSubtitle(for: upNext, runSource: upNextPlayer.source, origin: up, ownsPlayer: true,
                                                         separator: ", "),
                       "The Episode, The Show", "a spoken label joins with the list separator")
    }

    // MARK: - The mini player's progress line

    func test_theMiniPlayersProgressLine_isTheClipsOwnLength_onlyForAnUpNextRun() {
        let progress: (elapsed: TimeInterval, total: TimeInterval) = (30, 180)
        let up = UltraResultsLayout.upNextTimeline(origin: .upNext(rowId: "r"), progress: progress)
        XCTAssertEqual(up?.elapsed, 30)
        XCTAssertEqual(up?.total, 180)
        XCTAssertNil(UltraResultsLayout.upNextTimeline(origin: .screen, progress: progress), "a screen run's bar stays in file time")
        XCTAssertNil(UltraResultsLayout.upNextTimeline(origin: .upNext(rowId: "r"), progress: nil), "no live run, no time line")
        XCTAssertNil(UltraResultsLayout.upNextTimeline(origin: .screen, progress: nil))
    }

    /// What the bar's VoiceOver value and step do on a clip: "{elapsed} of {clip length}", and 15 s inside the clip.
    func test_aClipsBar_readsElapsedOfClipLength_andStepsInsideTheClip() throws {
        let timeline = try XCTUnwrap(UltraResultsLayout.upNextTimeline(origin: .upNext(rowId: "r"), progress: (30, 180)))
        XCTAssertEqual(EpisodeAccessibility.progressValue(position: Int(timeline.elapsed), duration: Int(timeline.total)),
                       "30 seconds of 3 minutes")
        let steps: [(elapsed: TimeInterval, direction: UltraAdjustDirection, expected: TimeInterval)] = [
            (30, .increment, 45), (30, .decrement, 15), (175, .increment, 180), (5, .decrement, 0),
        ]
        for step in steps {
            XCTAssertEqual(UltraResultsLayout.adjustedSeek(elapsed: step.elapsed, total: timeline.total, direction: step.direction),
                           step.expected, "\(step.direction) from \(step.elapsed)")
        }
    }
}
