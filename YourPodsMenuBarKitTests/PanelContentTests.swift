import Foundation
import XCTest

@testable import YourPodsMenuBarKit

/// What the panel draws, derived from state by a pure function so the states that
/// are awkward to reach by hand — `pro_required`, an empty queue, a now-playing row
/// leaking into Up Next — are all reachable in a test.
@MainActor final class PanelContentTests: XCTestCase {

    private func item(_ title: String, show: String = "", guid: String? = nil,
                      url: String? = nil, order: Double? = nil) -> QueueItem {
        QueueItem(title: title, podcastTitle: show, episodeUrl: url,
                  episodeGuid: guid, sortOrder: order)
    }

    // MARK: notices



    func test_everyErrorKindGetsHumanCopy() {
        for kind in ["logged_out", "pro_required", "account_pending",
                     "rate_limited", "offline", "http_error"] {
            let state = PanelState(errorKind: kind)
            let content = PanelContent.make(from: state)

            XCTAssertTrue(content.notice == .error(kind: kind, copy: Model.errorCopy(kind)))
            if case .error(_, let copy) = content.notice {
                XCTAssertTrue(!copy.isEmpty, "\(kind) must not surface a bare status code")
            }
        }
    }

    func test_aWorkingAccountShowsNoNotice() {
        let state = PanelState(queue: [item("One")])
        XCTAssertTrue(PanelContent.make(from: state).notice == nil)
    }

    // MARK: skip

    func test_theCardCarriesTheIntervalsTheButtonsDraw() {
        // The panel does not read `AppSettings` itself, for the same reason the player
        // does not: what it draws is derived from one value, so a card built in a test
        // is the card the user sees.
        let state = PanelState(hasLocalPlayback: true,
                               currentTitle: "Ep", durationSec: 1800)

        let card = PanelContent.make(from: state, skipForwardSec: 45, skipBackwardSec: 10).nowPlaying
        XCTAssertTrue(card?.skipForwardSec == 45)
        XCTAssertTrue(card?.skipBackwardSec == 10)
    }

    func test_theIntervalsAreClampedLikeEverythingElseDrawnFromSettings() {
        let state = PanelState(hasLocalPlayback: true, currentTitle: "Ep")
        XCTAssertTrue(PanelContent.make(from: state, skipForwardSec: 0).nowPlaying?.skipForwardSec == 1)
    }

    func test_skippingIsOfferedOnlyWhenThisMacOwnsTheAudio() {
        // An adopted card describes an episode on another device: nothing has been
        // handed to the player, so `Player.skip(by:)` would return silently. A button
        // that does nothing reads as a bug — the same rule the disabled callbacks
        // elsewhere in the panel follow.
        var state = PanelState(hasLocalPlayback: false,
                               currentTitle: "Ep", positionSec: 300, durationSec: 1800)
        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.canSkip == false)

        state.hasLocalPlayback = true
        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.canSkip == true)
    }

    func test_aFailedEpisodeOffersNoSkipEither() {
        // The card is showing Retry and Skip-this-episode instead; seeking inside audio
        // that never loaded is not one of the choices.
        var state = PanelState(hasLocalPlayback: true,
                               currentTitle: "Ep", durationSec: 1800)
        state.playbackError = "This episode could not be played."
        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.canSkip == false)
    }

    func test_anEpisodeWithNoKnownDurationCanStillBeSkippedThrough() {
        // A progressive MP3 reports no duration until it has buffered enough. The
        // progress rule is hidden in that state; the transport is not, because seeking
        // forward 30 seconds needs no duration at all.
        let state = PanelState(hasLocalPlayback: true,
                               currentTitle: "Ep", positionSec: 12, durationSec: 0)
        let card = PanelContent.make(from: state).nowPlaying
        XCTAssertTrue(card?.hasDuration == false)
        XCTAssertTrue(card?.canSkip == true)
    }

    // MARK: Scrubbing

    func test_onlyLoadedOrdinaryEpisodesWithFiniteDurationAndIdentityOfferASlider() {
        let episode = NowPlaying(url: "enclosure", guid: "episode", podcastURL: "feed", selectionRevision: 5)
        let playable = PanelState(hasLocalPlayback: true, currentTitle: "Ep", positionSec: 30,
                                  durationSec: 120, nowPlaying: episode, canSeekCurrentEpisode: true)
        let timeline = PanelContent.make(from: playable).nowPlaying?.seekTimeline
        XCTAssertEqual(timeline?.episode, episode)
        XCTAssertEqual(timeline?.position, 30)
        XCTAssertEqual(timeline?.duration, 120)

        let unavailable: [(String, (inout PanelState) -> Void, Bool)] = [
            ("retained playback", { $0.canSeekCurrentEpisode = false }, true),
            ("other-device playback", { $0.hasLocalPlayback = false }, true),
            ("Ultra run part", { $0.nowPlaying?.isClip = true }, true),
            ("failed playback", { $0.playbackError = "Failed" }, true),
            ("missing identity", { $0.nowPlaying = nil }, true),
            ("empty identity", { $0.nowPlaying = NowPlaying(url: "", guid: "") }, true),
            ("unknown duration", { $0.durationSec = 0 }, false),
            ("non-finite duration", { $0.durationSec = .infinity }, false)
        ]
        for (name, change, hasDuration) in unavailable {
            var state = playable
            change(&state)
            let card = PanelContent.make(from: state).nowPlaying
            XCTAssertNil(card?.seekTimeline, name)
            XCTAssertEqual(card?.hasDuration, hasDuration, name)
        }
    }

    // MARK: the now-playing header

    func test_localPlaybackAndARemotePositionReadDifferently() {
        var state = PanelState(currentTitle: "412. Constantinople",
                               durationSec: 3310)
        state.hasLocalPlayback = true
        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.heading == "Now Playing")

        state.hasLocalPlayback = false
        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.heading == "Pick up where you left off")
    }

    func test_theHeaderUsesTheSharedModelArithmetic() {
        let state = PanelState(hasLocalPlayback: true,
                               currentTitle: "412. Constantinople", currentShow: "The Rest Is History",
                               positionSec: 942, durationSec: 3310)
        let header = PanelContent.make(from: state).nowPlaying

        XCTAssertTrue(header?.progress == Model.progressFraction(position: 942, duration: 3310))
        XCTAssertTrue(header?.elapsed == "15:42 / 55:10")
        XCTAssertTrue(header?.remaining == Model.remainingLabel(position: 942, duration: 3310))
        XCTAssertTrue(header?.showName == "The Rest Is History")
    }

    func test_noDurationYetHidesTheProgressRuleRatherThanShowingABareZero() {
        let state = PanelState(currentTitle: "Just started")
        let header = PanelContent.make(from: state).nowPlaying

        XCTAssertTrue(header != nil)
        XCTAssertTrue(header?.hasDuration == false)
        XCTAssertTrue(header?.remaining == "")
    }

    func test_nothingPlayingMeansNoHeaderAtAll() {
        let state = PanelState(queue: [item("One")])
        XCTAssertTrue(PanelContent.make(from: state).nowPlaying == nil)
    }

    // MARK: up next

    func test_theQueueIsSortedBySortOrder() {
        let state = PanelState(queue: [
            item("third", order: 3), item("first", order: 1), item("second", order: 2),
        ])
        XCTAssertTrue(PanelContent.make(from: state).rows.map(\.title) == ["first", "second", "third"])
    }

    func test_theNowPlayingEpisodeNeverAppearsInUpNext() {
        let state = PanelState(
                        currentTitle: "Playing now",
            queue: [item("Playing now", url: "https://cdn/a.mp3"), item("Next up", url: "https://cdn/b.mp3")],
            nowPlaying: NowPlaying(url: "https://cdn/a.mp3"))

        XCTAssertTrue(PanelContent.make(from: state).rows.map(\.title) == ["Next up"])
    }

    // MARK: up next: clip rows

    /// An Up Next clip row: a moment or topic of an episode. Its `episodeUrl` is the episode's audio and its
    /// `episodeGuid` is the clip's own id.
    private func clip(_ title: String, id: String, url: String) -> QueueItem {
        QueueItem(title: title, episodeUrl: url, episodeGuid: id, isClip: true)
    }

    func test_aClipOfThePlayingEpisode_staysListed() {
        // (a) A clip shares its episode's audio address without being the episode that is playing.
        let queue = [clip("A clip", id: "ultra-moment:m1", url: "https://cdn/a.mp3"),
                     item("Next up", guid: "ep-b", url: "https://cdn/b.mp3")]

        let rows = Model.selectUpNext(queue, current: NowPlaying(url: "https://cdn/a.mp3", guid: "ep-a"))

        XCTAssertEqual(rows.map(\.title), ["A clip", "Next up"])
    }

    func test_whileAClipPartPlays_theEpisodesOwnRowStaysListed() {
        // (b) The part that is playing carries the episode's audio address and its own id.
        let queue = [item("The episode", guid: "ep-a", url: "https://cdn/a.mp3"),
                     clip("The clip", id: "ultra-moment:m1", url: "https://cdn/a.mp3")]
        let playing = NowPlaying(url: "https://cdn/a.mp3", guid: "ultra-moment:m1#1", isClip: true)

        let rows = Model.selectUpNext(queue, current: playing)

        XCTAssertEqual(rows.map(\.title), ["The episode", "The clip"])
    }

    func test_anEpisodeRowWithThePlayingAddress_isStillHidden() {
        // (c) The rule for an episode row is unchanged: its address or its guid is the playing episode's.
        let queue = [item("Same address", guid: "other-guid", url: "https://cdn/a.mp3"),
                     item("Same guid", guid: "ep-a", url: "https://cdn/elsewhere.mp3"),
                     item("Next up", guid: "ep-b", url: "https://cdn/b.mp3")]

        let rows = Model.selectUpNext(queue, current: NowPlaying(url: "https://cdn/a.mp3", guid: "ep-a"))

        XCTAssertEqual(rows.map(\.title), ["Next up"])
    }

    func test_theGuidRuleStillAppliesToAClipRow() {
        // A clip row is compared by guid only, never by address: a guid match still hides it.
        let queue = [clip("The clip", id: "ultra-moment:m1", url: "https://cdn/a.mp3"),
                     clip("Another clip", id: "ultra-moment:m2", url: "https://cdn/a.mp3")]

        let rows = Model.selectUpNext(queue, current: NowPlaying(url: "https://cdn/a.mp3", guid: "ultra-moment:m1"))

        XCTAssertEqual(rows.map(\.title), ["Another clip"])
    }

    func test_anUntitledEpisodeStillGetsALabel() {
        let state = PanelState(                               queue: [item("", url: "https://cdn/shows/ep-401.mp3?token=x")])
        XCTAssertTrue(PanelContent.make(from: state).rows.first?.title == "ep-401.mp3")
    }

    func test_rowIdentitiesRemainUniqueWhenGeneratedIdsCollideWithOpaqueFeedIds() {
        let cases: [(String, [QueueItem])] = [
            ("ordinary duplicates and fallback", [item("A", guid: "same"), item("B", guid: "same"), item("C")]),
            ("review regression", [item("A", guid: "same#2"), item("B", guid: "same"), item("C", guid: "same")]),
            ("later original GUID", [item("A", guid: "same"), item("B", guid: "same"), item("C", guid: "same#1")]),
            ("URL collides with generated GUID", [item("A", url: "same#2"), item("B", guid: "same"), item("C", guid: "same")]),
            ("fallback collides with GUID", [item("A", guid: "row-1"), item("B"), item("C", guid: "row-1#1")]),
            ("multiple opaque suffixes", [item("A", guid: "same#3"), item("B", guid: "same#3#1"), item("C", guid: "same"), item("D", guid: "same")])
        ]
        for (name, queue) in cases {
            let content = PanelContent.make(from: PanelState(queue: queue))
            let ids = content.rows.map(\.id)
            XCTAssertEqual(ids.count, queue.count, name)
            XCTAssertEqual(Set(ids).count, queue.count, name)
            XCTAssertEqual(content.rows.map(\.item), queue, "Original queue item/order correspondence: \(name)")
            for index in queue.indices {
                XCTAssertEqual(content.item(at: index), queue[index], "\(name):\(index)")
            }
            XCTAssertEqual(PanelContent.make(from: PanelState(queue: queue)).rows.map(\.id), ids, "Stable identity for repeated snapshots: \(name)")
        }
    }

    func test_anEmptyQueueSaysSo() {
        let state = PanelState()
        XCTAssertTrue(PanelContent.make(from: state).emptyQueueMessage == "Up Next is empty")
    }

    func test_anErrorSuppressesTheEmptyQueueLine() {
        // "Your queue is empty" is a lie when the fetch is what failed.
        let state = PanelState(errorKind: "offline")
        XCTAssertTrue(PanelContent.make(from: state).emptyQueueMessage == nil)
    }

    func test_theSelectionIndexesTheSameRowsThePanelDraws() {
        // The cursor counts rows *after* sorting and after the now-playing filter, or
        // Enter plays a different episode than the one highlighted.
        let state = PanelState(
                        queue: [item("b", url: "u2", order: 2), item("playing", url: "u0", order: 0),
                    item("a", url: "u1", order: 1)],
            nowPlaying: NowPlaying(url: "u0"))
        let content = PanelContent.make(from: state)

        var selection = PanelSelection()
        selection.move(by: 1, count: content.rows.count)   // reveal at 0
        selection.move(by: 1, count: content.rows.count)   // -> 1

        let index = selection.activatableIndex(count: content.rows.count)
        XCTAssertTrue(index == 1)
        guard let index, content.rows.indices.contains(index) else { return }
        XCTAssertTrue(content.rows[index].title == "b")
        XCTAssertTrue(content.item(at: index)?.episodeUrl == "u2")
    }

    // MARK: - Playback failure

    func test_aFailedEpisodeIsNamedOnTheCardRatherThanShownAsANotice() {
        // The panel names the episode and offers Retry and Skip. Routing this
        // through the notice would put "something went wrong" at the top of the panel
        // with no indication of *which* episode, and no way to act on it.
        var state = PanelState(hasLocalPlayback: true,
                               currentTitle: "412. The Fall of Constantinople")
        state.playbackError = "This episode could not be played."

        let content = PanelContent.make(from: state)
        XCTAssertTrue(content.notice == nil)
        XCTAssertTrue(content.nowPlaying?.errorMessage == "This episode could not be played.")
        XCTAssertTrue(content.nowPlaying?.title == "412. The Fall of Constantinople")
    }

    func test_aFailedEpisodeIsNotAlsoDrawnAsPlaying() {
        // Playback does not auto-advance on a hard failure, so the card stays — but a
        // pause glyph on an episode that is not playing is the wrong offer.
        var state = PanelState(hasLocalPlayback: true, isPlaying: true,
                               currentTitle: "Broken")
        state.playbackError = "This episode could not be played."

        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.isPlaying == false)
    }

    func test_aWorkingEpisodeCarriesNoError() {
        let state = PanelState(hasLocalPlayback: true, isPlaying: true,
                               currentTitle: "Fine")

        XCTAssertTrue(PanelContent.make(from: state).nowPlaying?.errorMessage == nil)
    }
}
