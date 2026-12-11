import XCTest
import YourPodsMenuBarKit
@testable import YourPods

@MainActor final class MacMenuBarAdapterTests: XCTestCase {
    private final class Snapshot: MenuBarSnapshotProviding {
        var barState = BarState()
        var panelContent = PanelContent()
    }
    private func actions(_ record: @escaping (String) -> Void) -> MenuBarActions {
        MenuBarActions(play: { record("play:" + ($0.episodeGuid ?? "")) },
            togglePlayPause: { record("toggle") }, skipBy: { record("seek:\($0)") },
            seek: { episode, seconds in record("seek:\(episode.guid ?? ""):\(seconds)") },
            skipEpisode: { record("next") }, retry: { record("retry") },
            openYourPods: { record("open") }, openSettings: { record("settings") },
            quit: { record("quit") }, close: { record("close") })
    }
    func test_updateMapsSnapshotsAndChangesWithoutOwningState() throws {
        let snapshot = Snapshot()
        var input = PanelState(hasLocalPlayback: true, isPlaying: true, currentTitle: "Title", currentShow: "Show", positionSec: 25, durationSec: 100,
            queue: [YourPodsMenuBarKit.QueueItem(title: "B", episodeGuid: "b", sortOrder: 2), YourPodsMenuBarKit.QueueItem(title: "A", episodeGuid: "a", sortOrder: 1)])
        input.artworkData = Data([1, 2, 3])
        snapshot.barState = BarState(status: .playing, title: "Title", positionSec: 25, durationSec: 100)
        snapshot.panelContent = PanelContent.make(from: input, skipForwardSec: 45, skipBackwardSec: 10)
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        let adapter = MenuBarAdapter(snapshot: snapshot, actions: actions { _ in }, controller: controller)
        adapter.update()
        XCTAssertEqual(controller.state, snapshot.barState)
        XCTAssertEqual(controller.content, snapshot.panelContent)
        XCTAssertEqual(model.content.rows.map(\.title), ["A", "B"])
        let card = try XCTUnwrap(model.content.nowPlaying)
        XCTAssertEqual(card.title, "Title"); XCTAssertEqual(card.showName, "Show")
        XCTAssertEqual(card.artworkData, Data([1, 2, 3])); XCTAssertEqual(card.progress, 0.25)
        XCTAssertTrue(card.isPlaying); XCTAssertEqual(card.skipForwardSec, 45)
        snapshot.barState.status = .paused
        adapter.update()
        XCTAssertEqual(controller.state.status, .paused)
    }
    func test_allActionsUseOnlyInjectedSinks() {
        let snapshot = Snapshot()
        let episode = NowPlaying(url: "enclosure", guid: "current")
        snapshot.panelContent = PanelContent.make(from: PanelState(hasLocalPlayback: true, currentTitle: "Current",
            positionSec: 20, durationSec: 120, queue: [YourPodsMenuBarKit.QueueItem(title: "Row", episodeGuid: "row")],
            nowPlaying: episode, canSeekCurrentEpisode: true))
        let model = PanelModel()
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: model, settings: AppSettings())
        var events: [String] = []
        let adapter = MenuBarAdapter(snapshot: snapshot, actions: actions { events.append($0) }, controller: controller)
        adapter.update()
        model.handle(.togglePlayPause); model.skip(15, .backward); model.skip(30, .forward)
        model.seek(to: 80, for: episode)
        model.retry(); model.skipEpisode(); model.handle(.down); model.handle(.activate)
        model.onOpenYourPods?(); model.onOpenSettings?(); model.onQuit?(); model.handle(.escape)
        XCTAssertEqual(events, ["toggle", "seek:-15.0", "seek:30.0", "seek:current:80.0", "retry", "next", "play:row", "close", "open", "settings", "quit", "close"])
    }
    func test_syncNoticeDoesNotReplaceActivePlaybackGlyph() {
        let snapshot = Snapshot()
        snapshot.barState = BarState(status: Playback.status(hasItem: true, isPlaying: true, isBuffering: false, hasError: false, hasSyncError: true))
        snapshot.panelContent = PanelContent.make(from: PanelState(errorKind: "offline", hasLocalPlayback: true, isPlaying: true, currentTitle: "Title", queue: [YourPodsMenuBarKit.QueueItem(title: "Row")]))
        let controller = MenuBarController(state: BarState(), content: PanelContent(), model: PanelModel(), settings: AppSettings())
        let adapter = MenuBarAdapter(snapshot: snapshot, actions: actions { _ in }, controller: controller)
        adapter.update()
        XCTAssertEqual(controller.state.status, .playing)
        XCTAssertNotNil(controller.content.notice); XCTAssertNotNil(controller.content.nowPlaying)
        XCTAssertEqual(controller.content.rows.count, 1)
    }
    func test_refreshAndSignInAreAbsentAndKeysRemainBounded() {
        let labels = Mirror(reflecting: PanelModel()).children.compactMap(\.label)
        XCTAssertFalse(labels.contains("onRefresh")); XCTAssertFalse(labels.contains("onSignIn"))
        for key in ["r", "R"] { XCTAssertNil(PanelKey.from(keyCode: 15, characters: key)) }
        XCTAssertEqual(PanelKey.from(keyCode: 49, characters: " "), .togglePlayPause)
    }
    // Pins extra-mac-1: PanelContent.make sorts the Up Next queue, so it must not run on every playback tick.
    func test_panelContentIsRebuiltOnlyWhenItWouldShowSomethingNew() {
        func queue(_ count: Int) -> [YourPodsMenuBarKit.QueueItem] {
            (0..<count).map { YourPodsMenuBarKit.QueueItem(title: "Episode \($0)", episodeGuid: "g\($0)", sortOrder: Double($0)) }
        }
        let playing = PanelState(isLoading: false, hasLocalPlayback: true, isPlaying: true, currentTitle: "Title",
            currentShow: "Show", positionSec: 0, durationSec: 3_600, queue: queue(40), nowPlaying: NowPlaying(url: "u", guid: "now"))
        func builds(_ gate: inout MacMenuBarPanelContentGate, _ input: PanelState, open: Bool, forced: Bool = false,
                    forward: Int = 30, backward: Int = 15) -> Bool {
            gate.shouldRebuild(input: input, skipForward: forward, skipBackward: backward, panelOpen: open, forced: forced)
        }

        // Closed: 600 half-second ticks (five minutes of playback) build nothing, queue edits included.
        var gate = MacMenuBarPanelContentGate()
        var state = playing
        var closedBuilds = 0
        for tick in 0..<600 {
            state.positionSec = Double(tick) / 2
            if tick == 300 { state.queue.reverse() }
            if builds(&gate, state, open: false) { closedBuilds += 1 }
        }
        XCTAssertEqual(closedBuilds, 0)

        // Opening forces exactly one rebuild, and the ticks that follow in the same second build nothing.
        XCTAssertTrue(builds(&gate, state, open: false, forced: true))
        XCTAssertFalse(builds(&gate, state, open: true))

        // Open: 600 half-second ticks cross 300 whole seconds, so at most 300 rebuilds and not 600.
        var openBuilds = 0
        for tick in 0..<600 {
            state.positionSec = 400 + Double(tick) / 2
            if builds(&gate, state, open: true) { openBuilds += 1 }
        }
        XCTAssertEqual(openBuilds, 300)

        // Anything the panel shows other than the clock rebuilds at once.
        let changes: [(String, (inout PanelState) -> Void)] = [
            ("queue order", { $0.queue.swapAt(0, 1) }), ("queue length", { $0.queue.removeLast() }),
            ("current episode", { $0.currentTitle = "Next"; $0.nowPlaying = NowPlaying(url: "u2", guid: "next") }),
            ("play state", { $0.isPlaying.toggle() }), ("buffering", { $0.isLoading.toggle() }),
            ("error", { $0.playbackError = "Network" }), ("sync error", { $0.errorKind = "sync" }),
            ("artwork", { $0.artworkData = Data([1]) }), ("duration", { $0.durationSec += 60 }),
            ("precise duration", { $0.durationSec += 0.1 }),
            ("seek readiness", { $0.canSeekCurrentEpisode.toggle() })
        ]
        for (name, change) in changes {
            var g = MacMenuBarPanelContentGate()
            XCTAssertTrue(builds(&g, playing, open: true), "first open build \(name)")
            XCTAssertFalse(builds(&g, playing, open: true), name)
            var changed = playing
            change(&changed)
            XCTAssertTrue(builds(&g, changed, open: true), name)
            XCTAssertFalse(builds(&g, changed, open: true), "\(name) settles")
        }
        var skip = MacMenuBarPanelContentGate()
        XCTAssertTrue(builds(&skip, playing, open: true))
        XCTAssertTrue(builds(&skip, playing, open: true, forward: 45), "a new skip interval")
        XCTAssertTrue(builds(&skip, playing, open: true, forward: 45, backward: 10))
        XCTAssertFalse(builds(&skip, playing, open: true, forward: 45, backward: 10))
    }

    func test_liveStatusProjectionKeepsPlaybackAboveSyncAttention() {
        let cases: [(Bool, Bool, Bool, Bool, Bool, BarStatus)] = [
            (false, false, false, false, false, .idle),
            (false, false, false, false, true, .needsAttention),
            (true, false, false, false, true, .paused),
            (true, true, false, false, true, .playing),
            (true, true, true, false, true, .buffering),
            (true, false, false, true, true, .error)]
        for (current, playing, buffering, error, attention, expected) in cases {
            XCTAssertEqual(MacMenuBarSnapshot.status(hasCurrent: current, playing: playing,
                buffering: buffering, playbackError: error, syncAttention: attention), expected)
        }
    }
}
