import XCTest
@testable import YourPods

@MainActor
final class NavigationStateShareTests: XCTestCase {
    func test_applyOutcome_previewEpisode_setsPendingEpisode() {
        let nav = NavigationState()
        let shared = SharedEpisode(guid: "g1", title: "Ep", podcastTitle: "Show", podcastAuthor: nil,
            audioUrl: "u", feedUrl: "f", artworkUrl: nil, durationSeconds: nil,
            episodeDescription: nil, startSec: nil, pubDate: nil)
        nav.apply(.previewEpisode(shared))
        XCTAssertEqual(nav.pendingSharedEpisode?.guid, "g1")
    }

    func test_applyOutcome_previewPodcast_setsPendingPodcast() {
        let nav = NavigationState()
        nav.apply(.previewPodcast(SharedPodcast(feedUrl: "f", title: "Show", author: nil, artworkUrl: nil, podcastDescription: nil)))
        XCTAssertEqual(nav.pendingSharedPodcast?.title, "Show")
    }

    func test_applyOutcome_knownEpisode_carriesClipAndPlayFromToTheSheetItem() {
        let clip = PlaybackClipRange(startSec: 83, endSec: 165)
        let table: [(why: String, outcome: DeepLinkOutcome, expected: GuidSheetItem)] = [
            ("a timestamp link", .knownEpisode(guid: "g1", playFrom: 342), GuidSheetItem(id: "g1", playFrom: 342)),
            ("a clip", .knownEpisode(guid: "g1", clip: clip), GuidSheetItem(id: "g1", clip: clip)),
            ("a plain link", .knownEpisode(guid: "g1"), GuidSheetItem(id: "g1")),
        ]
        for row in table {
            let nav = NavigationState()
            nav.apply(row.outcome)
            XCTAssertEqual(nav.deepLinkEpisode, row.expected, row.why)
        }
    }

    func test_applyOutcome_failed_setsNothing() {
        let nav = NavigationState()
        nav.apply(.failed)
        XCTAssertNil(nav.pendingSharedEpisode); XCTAssertNil(nav.pendingSharedPodcast)
        XCTAssertTrue(nav.deepLinkFailed)
    }

    // MARK: - Work that waits for the hidden-destination sheet

    func test_performClosingModal_withNoSheetUp_runsAtOnce() {
        let nav = NavigationState()
        var runs = 0
        nav.performClosingModal { runs += 1 }
        XCTAssertEqual(runs, 1)
        XCTAssertNil(nav.modalDestination)
        nav.modalDidDisappear()
        XCTAssertEqual(runs, 1, "nothing was held, so the sheet going runs nothing")
    }

    func test_performClosingModal_withASheetUp_closesIt_andRunsOnceItHasGone() {
        let nav = NavigationState()
        nav.modalDestination = .addPodcasts
        var runs = 0
        nav.performClosingModal { runs += 1 }
        XCTAssertNil(nav.modalDestination, "the sheet closes so the root can present the review")
        XCTAssertEqual(runs, 0, "the review must wait until the sheet has gone")
        nav.modalDidDisappear()
        XCTAssertEqual(runs, 1)
        nav.modalDidDisappear()
        XCTAssertEqual(runs, 1, "held work runs once")
    }

    func test_performClosingModal_heldWork_isDropped_whenAnotherSheetOpens() {
        let nav = NavigationState()
        nav.modalDestination = .addPodcasts
        var runs = 0
        nav.performClosingModal { runs += 1 }
        nav.modalDestination = .settings
        nav.modalDidDisappear()
        XCTAssertEqual(runs, 0, "a sheet that never reported going must not fire work when an unrelated one goes")
    }

    // MARK: - Requests while the sheet is still going

    /// A sheet whose content is on screen, as `ContentView` reports it.
    private func shownSheet(_ destination: TabDestination = .addPodcasts) -> NavigationState {
        let nav = NavigationState()
        nav.modalDestination = destination
        nav.modalDidAppear()
        return nav
    }

    /// The first request closes the sheet; every request that arrives before it has gone waits too, and all of them run once it has,
    /// in the order they came. Nothing is presented while the sheet is still animating out.
    func test_requestsWhileTheSheetIsGoing_areHeld_andRunInArrivalOrder() {
        let nav = shownSheet()
        var order: [String] = []
        nav.performClosingModal { order.append("review") }
        XCTAssertNil(nav.modalDestination, "the first request closes the sheet")
        XCTAssertTrue(nav.isClosingModal, "the sheet is still going")
        nav.applyClosingModal(.knownPodcast(feed: "https://example.com/feed"))
        nav.performClosingModal { order.append("hand-off, podcast opened first: \(nav.knownPodcastFeedToOpen != nil)") }
        XCTAssertEqual(order, [], "nothing runs while the sheet is still going")
        XCTAssertNil(nav.knownPodcastFeedToOpen, "nor is anything presented")

        nav.modalDidDisappear()
        XCTAssertEqual(order, ["review", "hand-off, podcast opened first: true"], "all of them, in the order they came")
        XCTAssertEqual(nav.knownPodcastFeedToOpen, "https://example.com/feed")
        XCTAssertFalse(nav.isClosingModal)
        nav.modalDidDisappear()
        XCTAssertEqual(order.count, 2, "held work runs once")
    }

    /// A tab move asked for while the sheet is going waits its turn too, rather than switching tabs under the sheet; a move to a hidden
    /// destination presents it when its turn comes, and the work behind it still runs.
    func test_aMoveWhileTheSheetIsGoing_waitsItsTurn() {
        let nav = NavigationState()
        nav.publish(visibleDestinations: [.home, .library, .settings])
        nav.selectedTab = .home
        nav.go(to: .addPodcasts)
        XCTAssertEqual(nav.modalDestination, .addPodcasts, "precondition: Add Podcasts is a sheet")
        nav.modalDidAppear()
        var order: [String] = []
        nav.performClosingModal { order.append("first") }
        nav.goClosingModal(to: .library)
        nav.goClosingModal(to: .downloads)
        nav.performClosingModal { order.append("last") }
        XCTAssertEqual(nav.selectedTab, .home, "no tab change behind the sheet while it goes")
        XCTAssertNil(nav.modalDestination, "and no sheet presented over it")

        nav.modalDidDisappear()
        XCTAssertEqual(order, ["first", "last"])
        XCTAssertEqual(nav.selectedTab, .library)
        XCTAssertEqual(nav.modalDestination, .downloads, "the hidden destination is presented in its turn, and nothing behind it is dropped")
    }

    /// Every way the sheet can go ends the closing state, so nothing is held for good: a later request runs at once.
    func test_theClosingState_clears_onEveryWayTheSheetGoes() {
        var held = 0
        let paths: [(name: String, run: @MainActor (NavigationState) -> Void)] = [
            ("swipe-down or Done: the binding clears, then the content goes", { nav in
                nav.modalDestination = nil
                XCTAssertTrue(nav.isClosingModal, "swipe-down: the content is still on screen")
                nav.performClosingModal { held += 1 }
                XCTAssertEqual(held, 0, "swipe-down: a request during the animation waits")
                nav.modalDidDisappear()
                XCTAssertEqual(held, 1, "swipe-down: and runs once the content has gone")
            }),
            ("programmatic: a closing request", { nav in
                nav.performClosingModal {}
                nav.modalDidDisappear()
            }),
            ("replaced by another hidden destination, callbacks in order", { nav in
                nav.performClosingModal {}
                nav.go(to: .downloads)
                XCTAssertFalse(nav.isClosingModal, "replaced: the new sheet is up, nothing is closing")
                nav.modalDidDisappear()
                nav.modalDidAppear()
                nav.modalDestination = nil
                nav.modalDidDisappear()
            }),
            ("replaced, the new content appearing before the old has gone (a Mac sheet window)", { nav in
                nav.go(to: .downloads)
                nav.modalDidAppear()
                nav.modalDidDisappear()
                nav.modalDestination = nil
                nav.modalDidDisappear()
            }),
            ("a second disappear with nothing on screen", { nav in
                nav.modalDestination = nil
                nav.modalDidDisappear()
                nav.modalDidDisappear()
            }),
        ]
        for path in paths {
            let nav = NavigationState()
            nav.publish(visibleDestinations: [.home, .library, .settings])
            nav.go(to: .addPodcasts)
            nav.modalDidAppear()
            path.run(nav)
            XCTAssertFalse(nav.isClosingModal, "\(path.name): the closing state cleared")
            var ran = false
            nav.performClosingModal { ran = true }
            XCTAssertTrue(ran, "\(path.name): a later request runs at once")
        }

        // A sheet that never appeared (presented and closed in one pass) leaves nothing to wait for.
        let never = NavigationState()
        never.modalDestination = .addPodcasts
        never.modalDestination = nil
        XCTAssertFalse(never.isClosingModal, "never shown: nothing is closing")
        var ran = false
        never.performClosingModal { ran = true }
        XCTAssertTrue(ran, "never shown: a request runs at once")
    }

    /// `performClosingModal` says whether the work ran now, so a caller (Add Podcasts' link review) can tell the field.
    func test_performClosingModal_saysWhetherItRanNow() {
        XCTAssertTrue(NavigationState().performClosingModal {})
        let nav = shownSheet()
        XCTAssertFalse(nav.performClosingModal {}, "closing the sheet: later")
        XCTAssertFalse(nav.performClosingModal {}, "the sheet still going: later")
    }
}
