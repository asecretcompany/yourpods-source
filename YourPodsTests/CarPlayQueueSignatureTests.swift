import XCTest
@testable import YourPods

// MARK: - CarPlay Up Next Change Detection Tests
//
// Two independent bugs shared one root cause: CarPlayService's skip-refresh gate
// (updateContent()) and its Up Next tap handler both worked from a snapshot of a
// QueueItem that could go stale between when CarPlay built a row and when the
// driver acted on it.
//
//   1. The gate compared only subscription/queue/recent COUNTS and the current
//      episode id. A queue reorder (same ids, same count) and a synced position
//      update (same ids, same order) change neither, so the gate kept skipping —
//      CarPlay showed a stale Up Next order and stale "time remaining" text.
//   2. The Up Next row's CPListItem.handler captured the QueueItem BY VALUE at
//      build time. Tapping the row minutes later played that frozen snapshot,
//      resuming at a pre-sync position — which the 5s progress timer then wrote
//      back over the newer, synced position. A tap silently rolled back a
//      position synced from another device.
//
// `queueSignature(_:)` and `resolveQueueItemForTap(id:in:fallback:)` are the pure,
// static seams that fix each half and are directly testable without a CarPlay
// scene or interface controller — neither exists in a unit test environment.

@MainActor
final class CarPlayQueueSignatureTests: XCTestCase {

    private static func item(id: String, position: Int) -> QueueItem {
        QueueItem(
            id: id,
            title: "Title \(id)",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: position,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
    }

    private struct SignatureCase {
        let name: String
        let lhs: [QueueItem]
        let rhs: [QueueItem]
        let expectEqual: Bool
        let reason: String
    }

    private static let a0 = item(id: "a", position: 0)
    private static let b0 = item(id: "b", position: 0)
    private static let aAdvanced = item(id: "a", position: 30)

    /// An Up Next clip row of episode "a": `title` is the clip's own (what the row shows), the item's is its episode's.
    private static func clipRow(title: String, start: Int = 110, end: Int = 420) -> QueueItem {
        let clip = QueueClip(id: "ultra-moment:m1", title: title, startSec: start, endSec: end, parts: nil,
                             episodeGuid: "a")!
        return QueueItem.clipRow(clip, source: UltraRunSource(
            episodeGuid: "a", podcastUrl: "https://example.com/feed.xml", audioUrl: "https://example.com/a.mp3",
            episodeTitle: "Title a", podcastTitle: "Podcast", artworkUrl: nil, durationSeconds: 3600))
    }

    private static let cases: [SignatureCase] = [
        SignatureCase(
            name: "identicalQueue",
            lhs: [a0, b0], rhs: [a0, b0],
            expectEqual: true,
            reason: "same ids, same order, same positions — nothing changed"
        ),
        SignatureCase(
            name: "freshlyBuiltButEqualValues",
            lhs: [a0, b0],
            rhs: [item(id: "a", position: 0), item(id: "b", position: 0)],
            expectEqual: true,
            reason: "a freshly-decoded/rebuilt array with equal values must compare equal to the previous one — value equality, not identity"
        ),
        SignatureCase(
            name: "reordered",
            lhs: [a0, b0], rhs: [b0, a0],
            expectEqual: false,
            reason: "same two items, different order — a queue reorder must change the signature; the count-only gate this replaces could not see this at all"
        ),
        SignatureCase(
            name: "positionAdvanced",
            lhs: [a0, b0], rhs: [aAdvanced, b0],
            expectEqual: false,
            reason: "same ids, same order, but a's positionSeconds changed — a synced position update must change the signature; the count-only gate this replaces could not see this at all"
        ),
        SignatureCase(
            name: "itemAdded",
            lhs: [a0], rhs: [a0, b0],
            expectEqual: false,
            reason: "queue grew by one item"
        ),
        SignatureCase(
            name: "itemRemoved",
            lhs: [a0, b0], rhs: [a0],
            expectEqual: false,
            reason: "queue shrank by one item"
        ),
        SignatureCase(
            name: "clipRowTitleChanged",
            lhs: [a0, clipRow(title: "The Dodgy Sponsor")], rhs: [a0, clipRow(title: "The Better Sponsor")],
            expectEqual: false,
            reason: "a clip row shows the clip's title, and a title is not in its id or position: without it CarPlay keeps the old name"
        ),
        SignatureCase(
            name: "identicalClipRows",
            lhs: [a0, clipRow(title: "The Dodgy Sponsor")], rhs: [a0, clipRow(title: "The Dodgy Sponsor")],
            expectEqual: true,
            reason: "a rebuilt but equal clip row must not force a template rebuild"
        ),
        SignatureCase(
            name: "bothEmpty",
            lhs: [], rhs: [],
            expectEqual: true,
            reason: "two empty queues carry no structure to disagree about"
        ),
    ]

    /// Table-driven: verifies RELATIONS between signatures (equal / not equal),
    /// never a specific numeric value. `Hasher`'s seed is randomized per process
    /// (Swift's documented `Hashable` contract), so a hash is only ever meaningful
    /// compared against another hash computed in the SAME process run — exactly
    /// how `updateContent()` uses it (against `lastQueueSignature`, an in-memory
    /// cache reset on every CarPlay connect and never persisted). Asserting a
    /// literal hash value here would pass locally and fail at random in CI.
    func test_queueSignature_reflectsOrderAndPosition_tableDriven() {
        for c in Self.cases {
            let lhsSig = CarPlayService.queueSignature(c.lhs)
            let rhsSig = CarPlayService.queueSignature(c.rhs)
            if c.expectEqual {
                XCTAssertEqual(lhsSig, rhsSig, "[\(c.name)] \(c.reason)")
            } else {
                XCTAssertNotEqual(lhsSig, rhsSig, "[\(c.name)] \(c.reason)")
            }
        }
    }

    // MARK: - Clip rows

    func test_clipRowText_isTheClipTitle_andItsRangeBeforeTheShow() {
        let text = CarPlayService.clipRowText(Self.clipRow(title: "The Dodgy Sponsor"))

        XCTAssertEqual(text?.text, "The Dodgy Sponsor", "not the episode's title")
        XCTAssertEqual(text?.detail, "1:50\u{2013}7:00 \u{00B7} Podcast")
    }

    func test_clipRowText_isNilForAnEpisodeRow() {
        XCTAssertNil(CarPlayService.clipRowText(Self.a0))
    }

    /// EDGE: calling twice on the identical array must be deterministic within a
    /// single run — the gate compares two calls made moments apart in the same
    /// process, not across launches.
    func test_queueSignature_isStableWithinASingleProcessRun() {
        let queue = [Self.a0, Self.b0]
        XCTAssertEqual(CarPlayService.queueSignature(queue), CarPlayService.queueSignature(queue))
    }
}

// MARK: - CarPlay Up Next Tap Resolution Tests

@MainActor
final class CarPlayQueueTapResolutionTests: XCTestCase {

    private static func item(id: String, position: Int) -> QueueItem {
        QueueItem(
            id: id,
            title: "Title \(id)",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            positionSeconds: position,
            podcastUrl: "https://example.com/feed.xml",
            pubDate: nil
        )
    }

    /// The crux regression case: the row was built when the tapped episode sat at
    /// position 60, then a Pro sync advanced it to 900 before the driver tapped.
    /// Resolution must return the LIVE item (900), never the stale build-time
    /// snapshot (60) — that stale read is exactly what let a tap roll back a
    /// synced position.
    func test_resolveQueueItemForTap_prefersLiveItemOverStaleFallback() {
        let staleFallback = Self.item(id: "ep-1", position: 60)
        let liveQueue = [Self.item(id: "ep-1", position: 900), Self.item(id: "ep-2", position: 0)]

        let resolved = CarPlayService.resolveQueueItemForTap(id: "ep-1", in: liveQueue, fallback: staleFallback)

        XCTAssertEqual(resolved.positionSeconds, 900,
                       "resolution must read the live queue's position, not the value captured when the row was built")
    }

    func test_resolveQueueItemForTap_neverSubstitutesTheSameGUIDFromAnotherFeed() {
        let fallback = Self.item(id: "shared", position: 60)
        let other = QueueItem(id: fallback.id, title: "Different show", podcastTitle: "Other",
            audioUrl: fallback.audioUrl, artworkUrl: nil, durationSeconds: 300, positionSeconds: 300,
            podcastUrl: "https://different.example.test/feed", pubDate: nil)
        let live = Self.item(id: "shared", position: 900)
        let missing = CarPlayService.resolveQueueItemForTap(id: fallback.id, in: [other], fallback: fallback)
        XCTAssertEqual(missing, fallback)
        let stillPresent = CarPlayService.resolveQueueItemForTap(id: fallback.id, in: [other, live], fallback: fallback)
        XCTAssertEqual(stillPresent, live)
    }

    /// The queue can also have reordered between build and tap — resolution finds
    /// the tapped id wherever it now sits, not by index.
    func test_resolveQueueItemForTap_findsItemAfterReorder() {
        let staleFallback = Self.item(id: "ep-2", position: 10)
        let liveQueue = [Self.item(id: "ep-1", position: 0), Self.item(id: "ep-2", position: 500)]

        let resolved = CarPlayService.resolveQueueItemForTap(id: "ep-2", in: liveQueue, fallback: staleFallback)

        XCTAssertEqual(resolved.positionSeconds, 500)
        XCTAssertEqual(resolved.id, "ep-2")
    }

    /// EDGE: the tapped item left the queue entirely (played elsewhere, removed)
    /// between build and tap. There is nothing live to resolve to — the fallback
    /// must play rather than the tap silently doing nothing.
    func test_resolveQueueItemForTap_fallsBackWhenItemLeftTheQueue() {
        let fallback = Self.item(id: "ep-1", position: 60)
        let liveQueue = [Self.item(id: "ep-2", position: 0)]

        let resolved = CarPlayService.resolveQueueItemForTap(id: "ep-1", in: liveQueue, fallback: fallback)

        XCTAssertEqual(resolved.id, "ep-1")
        XCTAssertEqual(resolved.positionSeconds, 60)
    }

    /// EDGE: an empty live queue (e.g. everything was cleared) still falls back
    /// rather than crashing or silently no-op'ing.
    func test_resolveQueueItemForTap_fallsBackWhenQueueIsEmpty() {
        let fallback = Self.item(id: "ep-1", position: 60)

        let resolved = CarPlayService.resolveQueueItemForTap(id: "ep-1", in: [], fallback: fallback)

        XCTAssertEqual(resolved.id, "ep-1")
        XCTAssertEqual(resolved.positionSeconds, 60)
    }

    /// The unremarkable case: nothing changed between build and tap. Resolution
    /// still goes through the live queue (not a shortcut back to the fallback),
    /// so the two agree.
    func test_resolveQueueItemForTap_agreesWithFallbackWhenNothingChanged() {
        let fallback = Self.item(id: "ep-1", position: 60)
        let liveQueue = [fallback, Self.item(id: "ep-2", position: 0)]

        let resolved = CarPlayService.resolveQueueItemForTap(id: "ep-1", in: liveQueue, fallback: fallback)

        XCTAssertEqual(resolved.positionSeconds, 60)
    }
}

// MARK: - CarPlay Up Next Tap Wiring Tests
//
// `resolveQueueItemForTap` is exercised directly above. What is NOT testable here
// is whether the real Up Next `CPListItem.handler` actually calls it with a live
// queue read at tap time — CPListTemplate/CPListItem cannot be meaningfully
// constructed or tapped in a unit test (no CarPlay scene, no interface
// controller), and this app's CarPlay surface is not device-verified on this
// branch either. Rather than manufacture a test that appears to exercise tap
// behavior but structurally cannot, this scans the source for the shape the fix
// requires — the same technique CarPlayResumePositionWiringTests already uses
// for the neighboring resume-position fix. It catches a regression where the
// handler goes back to capturing position from the build-time QueueItem; it
// does not, and cannot, prove the tap dispatches correctly at runtime. That
// last mile is verified by inspection only.
final class CarPlayQueueTapWiringTests: XCTestCase {

    private func carPlayServiceSource() throws -> [String] {
        var repoRoot = URL(fileURLWithPath: #filePath)   // …/YourPodsTests/CarPlayQueueSignatureTests.swift
        repoRoot.deleteLastPathComponent()                // …/YourPodsTests
        repoRoot.deleteLastPathComponent()                // repo root
        let file = repoRoot.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift")

        let source = try String(contentsOf: file, encoding: .utf8)
        let lines = source.components(separatedBy: .newlines)
        XCTAssertGreaterThan(lines.count, 300,
                             "CarPlayService.swift scanned as only \(lines.count) lines — the path in carPlayServiceSource() is likely wrong")
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// The Up Next row handler must not read `queueItem.positionSeconds` (or hand
    /// the whole build-time `queueItem` to playback) directly — it must go
    /// through the tappedId + fallback seam so resolution happens against the
    /// live queue at tap time, not the snapshot captured when the row was built.
    func test_upNextHandler_resolvesThroughLiveQueue_notBuildTimeSnapshot() throws {
        let code = try carPlayServiceSource()

        let handlerLine = try XCTUnwrap(
            code.firstIndex { $0.contains("self?.playQueueItem(") },
            "the Up Next row's CPListItem.handler no longer calls playQueueItem — re-point this guard before assuming the fix still holds"
        )
        XCTAssertTrue(code[handlerLine].contains("tappedId:"),
                     "the handler must call playQueueItem(tappedId:fallback:) — passing the id lets playQueueItem resolve the LIVE item at tap time; passing the captured QueueItem directly is the stale-tap bug")

        let signature = try XCTUnwrap(
            code.firstIndex { $0.contains("private func playQueueItem(") },
            "playQueueItem's signature line could not be found"
        )
        XCTAssertTrue(code[signature].contains("tappedId: String") && code[signature].contains("fallback: QueueItem"),
                     "playQueueItem must take (tappedId: String, fallback: QueueItem), not a QueueItem captured at build time")

        XCTAssertTrue(code.contains { $0.contains("resolveQueueItemForTap(id: tappedId") },
                     "playQueueItem must resolve via resolveQueueItemForTap against the live audioManager?.queue, not play the fallback directly")
    }
}

// MARK: - CarPlay refresh plan (which tabs an update touches)

/// Every queue or item change used to read the whole episode table (to build Recently Updated) before
/// the skip gate, and rebuild all three tabs, though only Now Playing had changed. The plan says which
/// tabs a change can actually affect; Recently Updated is read only when something that feeds it moved.
@MainActor
final class CarPlayRefreshPlanTests: XCTestCase {
    private typealias Inputs = CarPlayService.CarPlayContentInputs
    private typealias Plan = CarPlayService.CarPlayRefreshPlan

    private func inputs(subscriptions: Int = 12, queue: [String], current: String?, signature: Int = 1) -> Inputs {
        Inputs(subscriptionCount: subscriptions, queueCount: queue.count, currentId: current,
               queueSignature: signature, playerIDs: Set(queue).union(current.map { [$0] } ?? []))
    }

    func test_refreshPlan_touchesOnlyTheTabsAChangeCanAffect() {
        let before = inputs(queue: ["b", "c"], current: "a")
        let rows: [(name: String, current: Inputs, forced: Bool, expected: Plan)] = [
            ("auto-advance: the head becomes current, nothing new enters",
             inputs(queue: ["c"], current: "b", signature: 2), false,
             Plan(nowPlaying: true, recent: false, podcasts: false, recheckRecentRows: false)),
            ("a synced position moves, same ids",
             inputs(queue: ["b", "c"], current: "a", signature: 9), false,
             Plan(nowPlaying: true, recent: false, podcasts: false, recheckRecentRows: false)),
            ("a reorder",
             inputs(queue: ["c", "b"], current: "a", signature: 5), false,
             Plan(nowPlaying: true, recent: false, podcasts: false, recheckRecentRows: false)),
            ("an episode is queued: it leaves Recently Updated, and a refresh that auto-queued moved the counts",
             inputs(queue: ["b", "c", "z"], current: "a", signature: 3), false,
             Plan(nowPlaying: true, recent: true, podcasts: true, recheckRecentRows: false)),
            ("an episode is played from a list: not in the queue, new as current",
             inputs(queue: ["b", "c"], current: "z", signature: 1), false,
             Plan(nowPlaying: true, recent: true, podcasts: true, recheckRecentRows: false)),
            ("a subscription is added",
             inputs(subscriptions: 13, queue: ["b", "c"], current: "a"), false,
             Plan(nowPlaying: false, recent: true, podcasts: true, recheckRecentRows: false)),
            ("a tap forced Recently Updated (the play itself is what moves the player fields and rebuilds Now Playing)",
             before, true,
             Plan(nowPlaying: false, recent: true, podcasts: false, recheckRecentRows: false)),
            ("nothing the inputs can see moved (a hide): only the cheap recent row check remains",
             before, false,
             Plan(nowPlaying: false, recent: false, podcasts: false, recheckRecentRows: true)),
        ]
        for row in rows {
            XCTAssertEqual(CarPlayService.refreshPlan(previous: before, current: row.current, recentsForced: row.forced),
                           row.expected, row.name)
        }
    }

    func test_recentRowsChanged_detectsSameCountReplacementAndReorder() {
        let first = Episode(guid: "one", title: "One").persistentModelID
        let second = Episode(guid: "two", title: "Two").persistentModelID
        let replacement = Episode(guid: "three", title: "Three").persistentModelID

        XCTAssertTrue(CarPlayService.recentRowsChanged(previous: [first, second], current: [first, replacement]))
        XCTAssertTrue(CarPlayService.recentRowsChanged(previous: [first, second], current: [second, first]))
        XCTAssertFalse(CarPlayService.recentRowsChanged(previous: [first, second], current: [first, second]))
    }

    func test_refreshPlan_revisitsListsForPreferenceProfileAndGroupChanges() {
        var previous = inputs(subscriptions: 2, queue: ["b"], current: "a")
        previous.libraryIdentity = .init(profileID: "profile-a", feedURLs: ["feed-1", "feed-2"], groupRevision: 0)

        var changedLimit = previous
        changedLimit.recentPreferences.perPodcast = 3
        var changedProfile = previous
        changedProfile.libraryIdentity = .init(profileID: "profile-b", feedURLs: ["feed-1", "feed-2"], groupRevision: 0)
        var changedSubscription = previous
        changedSubscription.libraryIdentity = .init(profileID: "profile-a", feedURLs: ["feed-1", "feed-3"], groupRevision: 0)
        var changedGroup = previous
        changedGroup.libraryIdentity = .init(profileID: "profile-a", feedURLs: ["feed-1", "feed-2"], groupRevision: 1)

        for (current, checkRecent, checkPodcasts) in [
            (changedLimit, true, false), (changedProfile, true, true),
            (changedSubscription, true, true), (changedGroup, false, true)
        ] {
            let plan = CarPlayService.refreshPlan(previous: previous, current: current, recentsForced: false)
            XCTAssertFalse(plan.nowPlaying)
            XCTAssertEqual(plan.recent, checkRecent)
            XCTAssertEqual(plan.podcasts, checkPodcasts)
        }
    }

    func test_refreshPlan_buildsEverythingTheFirstTime() {
        let now = inputs(queue: ["b"], current: "a")
        XCTAssertEqual(CarPlayService.refreshPlan(previous: nil, current: now, recentsForced: false),
                       Plan(nowPlaying: true, recent: true, podcasts: true, recheckRecentRows: false))
    }

    func test_refreshPlan_rebuildsNowPlaying_whenOnlyTheSurfaceMoved() {
        let before = inputs(queue: ["b"], current: "a")
        let rows: [(String, CarPlayService.CarPlaySurface)] = [
            ("paused from the wheel", .init(isPlaying: true, isConnected: true, status: .normal)),
            ("a tunnel", .init(isPlaying: false, isConnected: false, status: .normal)),
            ("the stream is buffering", .init(isPlaying: false, isConnected: true, status: .connecting)),
        ]
        for (name, surface) in rows {
            var now = before
            now.surface = surface
            XCTAssertEqual(CarPlayService.refreshPlan(previous: before, current: now, recentsForced: false),
                           Plan(nowPlaying: true, recent: false, podcasts: false, recheckRecentRows: false), name)
        }
    }

    func test_statusProjection_distinguishesBufferingOfflineAndOtherFailures() {
        typealias Status = CarPlayService.CarPlaySurface.Status
        let rows: [(name: String, buffering: Bool, hasError: Bool, connected: Bool?, expected: Status)] = [
            ("normal playback", false, false, true, .normal),
            ("buffering", true, false, true, .connecting),
            ("offline playback failure", false, true, false, .noConnection),
            ("reachable playback failure", false, true, true, .playbackFailed),
            ("failure with unknown reachability", false, true, nil, .playbackFailed),
            ("recovered playback", false, false, true, .normal),
        ]

        for row in rows {
            let status = Status.project(isBuffering: row.buffering,
                                        hasPlaybackError: row.hasError,
                                        isConnected: row.connected)
            XCTAssertEqual(status, row.expected, row.name)

            let expectedSubtitle: String
            switch row.expected {
            case .normal:
                expectedSubtitle = "Test Show"
            case .connecting:
                expectedSubtitle = NowPlayingSubtitleCopy.framed(status: NowPlayingSubtitleCopy.connecting,
                                                                 show: "Test Show")
            case .noConnection:
                expectedSubtitle = NowPlayingSubtitleCopy.framed(status: NowPlayingSubtitleCopy.noConnection,
                                                                 show: "Test Show")
            case .playbackFailed:
                expectedSubtitle = NowPlayingSubtitleCopy.framed(status: NowPlayingSubtitleCopy.playbackFailed,
                                                                 show: "Test Show")
            }
            XCTAssertEqual(status.subtitle(show: "Test Show"), expectedSubtitle, "subtitle for \(row.name)")
        }
    }

    func test_refreshPlan_rebuildsTheCurrentRow_whenItsRenderedStatusChanges() {
        typealias Status = CarPlayService.CarPlaySurface.Status
        let before = inputs(queue: [], current: "same-episode")
        let transitions: [(name: String, from: Status, to: Status, refreshes: Bool)] = [
            ("normal playback starts buffering", .normal, .connecting, true),
            ("buffering fails offline", .connecting, .noConnection, true),
            ("offline failure becomes a reachable failure", .noConnection, .playbackFailed, true),
            ("unknown reachability preserves the same failure copy", .playbackFailed, .playbackFailed, false),
            ("playback recovers", .playbackFailed, .normal, true),
        ]

        for transition in transitions {
            var previous = before
            previous.surface.status = transition.from
            var current = before
            current.surface.status = transition.to
            let plan = CarPlayService.refreshPlan(previous: previous, current: current, recentsForced: false)
            XCTAssertEqual(plan.nowPlaying, transition.refreshes, transition.name)
        }
    }
}

// MARK: - extra-3: an Up Next tap leaves Now Playing to be rebuilt

/// `playQueueItem` seeded the last-built player fields (current id, queue count and signature, player ids)
/// with the live state two seconds after the tap. The refresh plan compares exactly those, so it then saw no
/// player change and the Now Playing list kept the previous episode. `playEpisode(_:from:)` leaves them alone
/// for that reason ("the next update rebuilds Now Playing too"); an Up Next tap must as well, and must also
/// ask for that update, because `suppressUpdates` swallowed every event during the tap.
final class CarPlayQueueTapRefreshTests: XCTestCase {
    private func playQueueItemBody() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent(); root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func playQueueItem("))
        let end = try XCTUnwrap(source.range(of: "// MARK: - Now Playing Buttons", range: start.upperBound..<source.endIndex))
        return String(source[start.lowerBound..<end.lowerBound])
    }

    func test_upNextTap_doesNotSeedTheLastBuiltPlayerFields() throws {
        let body = try playQueueItemBody()
        for field in ["lastMediaItemId =", "lastQueueCount =", "lastQueueSignature =", "lastPlayerIDs ="] {
            XCTAssertFalse(body.contains(field), "playQueueItem must not overwrite \(field) - the next update has to see the player change")
        }
    }

    func test_upNextTap_asksForTheUpdateOnceUpdatesAreAllowedAgain() throws {
        let body = try playQueueItemBody()
        let unsuppress = try XCTUnwrap(body.range(of: "suppressUpdates = false"))
        XCTAssertTrue(body[unsuppress.upperBound...].contains("scheduleUpdate()"),
                      "nothing else triggers a refresh after the suppression window")
    }

    // MARK: - extra-5: an episode tap asks for the same update

    /// The episode-tap handler had the same absence of a trigger: it leaves the last-built player fields alone
    /// (so the plan sees the player change) but, once `suppressUpdates` lifts, nothing asked for the update that
    /// would act on it, because the suppression swallowed every event raised during the tap. The Now Playing
    /// list stayed on the previous episode until some unrelated event came along.
    private func playEpisodeBody() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent(); root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Services/CarPlayService.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func playEpisode(_ episode: Episode, from podcast: Podcast)"))
        let end = try XCTUnwrap(source.range(of: "private func playQueueItem(", range: start.upperBound..<source.endIndex))
        return String(source[start.lowerBound..<end.lowerBound])
    }

    func test_episodeTap_asksForTheUpdateOnceUpdatesAreAllowedAgain() throws {
        let body = try playEpisodeBody()
        let unsuppress = try XCTUnwrap(body.range(of: "suppressUpdates = false"))
        XCTAssertTrue(body[unsuppress.upperBound...].contains("scheduleUpdate()"),
                      "nothing else triggers a refresh after the suppression window")
    }

    func test_episodeTap_doesNotSeedTheLastBuiltPlayerFields() throws {
        // lastPodcastCount / lastRecentRowIDs are seeded there on purpose; only the player fields must be left alone.
        let body = try playEpisodeBody()
        for field in ["lastMediaItemId =", "lastQueueCount =", "lastQueueSignature =", "lastPlayerIDs ="] {
            XCTAssertFalse(body.contains(field), "playEpisode must not overwrite \(field) - the next update has to see the player change")
        }
    }
}
