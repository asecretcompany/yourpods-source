import XCTest
import SwiftData
@testable import YourPods

/// Hiding an episode reached every list on the phone and neither of the two
/// surfaces that are not the phone.
///
/// CarPlay and the Watch both *exclude* hidden episodes correctly — an early 26.9
/// build put the `isHidden:` closure into each one's `RecentlyUpdatedFilter` call — but
/// nothing ever told either of them a hide had happened. CarPlay rebuilds off
/// `audioManager.onQueueChanged` and the playback handler; the Watch is pushed
/// to on library sync or when it asks. So a hidden episode sat on both until
/// some unrelated event rebuilt them, which is why the next build's release note
/// had to be corrected rather than shipped as written.
///
/// `applyHiddenChanges` is the one choke point worth hanging this on. Every
/// hide path in the app funnels through it — the four in `PodcastManager`, the
/// bulk-action undo, and both `ProSyncOrchestrator` ingest sites — and
/// `setHidden` has no other caller. Hooking the four `PodcastManager` entry
/// points instead would have missed a hide arriving from another device, which
/// is exactly the case where the car is most likely to be the screen in use.
///
/// It fires once per BATCH, not once per change, and that is what makes it safe
/// to hang a network push on: the first-subscribe sweep shelves hundreds of
/// episodes in a single call.
@MainActor
final class HiddenChangePropagationTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var service: EpisodeActionSyncService!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext

        service = EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [] },
            syncClientProvider: { nil },
            profileIdProvider: { nil },
            deviceIdProvider: { "test-device" }
        )
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "hiddenEpisodeGuids")
        // Pending-push records are DURABLE and profile-scoped, and a `.serverDelta`
        // apply skips any guid still pending. A record left by an earlier test class
        // therefore turns this one's applies into silent no-ops — the failure surfaces
        // wherever it lands next, pointing away from the cause. Cleared by PREFIX because
        // the key is scoped by profile id, which differs per test.
        for pendingKey in UserDefaults.standard.dictionaryRepresentation().keys
        where pendingKey.hasPrefix("pendingHiddenPushes_") || pendingKey.hasPrefix("pendingFavoritePushes_") {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
        UserDefaults.standard.removeObject(forKey: "episodeActionMap")
        service = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    func test_hidingAnEpisode_announcesTheChange() {
        var announcements = 0
        service.onHiddenChanged = { announcements += 1 }

        service.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta)

        XCTAssertEqual(announcements, 1,
                       "A hide must announce itself — CarPlay and the Watch have no other way to learn of it")
    }

    func test_unhidingAnEpisode_announcesTheChange() {
        service.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta)

        var announcements = 0
        service.onHiddenChanged = { announcements += 1 }
        service.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: false)], origin: .serverDelta)

        XCTAssertEqual(announcements, 1,
                       "Unhiding is equally a change to what those lists should show")
    }

    func test_aBatchAnnouncesOnce_notOncePerEpisode() {
        var announcements = 0
        service.onHiddenChanged = { announcements += 1 }

        let changes = (0..<300).map { HiddenStateChange(guid: "ep-\($0)", hidden: true) }
        service.applyHiddenChanges(changes, origin: .serverDelta)

        XCTAssertEqual(announcements, 1,
                       "The first-subscribe sweep shelves hundreds at once. Announcing per episode "
                       + "would put a burst of WatchConnectivity sends and CarPlay rebuilds behind one action.")
    }

    func test_EDGE_anEmptyBatchAnnouncesNothing() {
        var announcements = 0
        service.onHiddenChanged = { announcements += 1 }

        service.applyHiddenChanges([], origin: .serverDelta)

        XCTAssertEqual(announcements, 0,
                       "Nothing changed, so there is nothing to tell anyone about")
    }

    func test_theAnnouncementIsOptional() {
        // No handler set — the service must not require one. Sync ingest runs
        // long before YourPodsApp has wired anything up.
        service.applyHiddenChanges([HiddenStateChange(guid: "ep-1", hidden: true)], origin: .serverDelta)

        XCTAssertTrue(service.isHidden(guid: "ep-1"),
                      "The hide itself still applies with no observer attached")
    }
}

/// A hook nothing calls is the failure that cost an early 26.9 build: `loadHiddenGuids()`
/// was written, tested, and never wired, and the behavioural test that called it
/// directly stayed green for the entire outage. Neither `CarPlayService` nor
/// `WatchService` can be driven in this harness — one needs a CarPlay scene, the
/// other a paired watch — so the wiring is checked by reading it.
final class HiddenChangePropagationWiringTests: XCTestCase {

    private static var appSourceURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YourPodsTests/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
    }

    func test_theAppWiresTheAnnouncementToBothSurfaces() throws {
        let source = try String(contentsOf: Self.appSourceURL, encoding: .utf8)

        XCTAssertTrue(
            source.contains("onHiddenChanged"),
            "Nothing subscribes to the hidden-change announcement, so hiding an episode "
            + "still never reaches CarPlay or the Watch."
        )

        // Find the handler body and check both surfaces are poked from it, rather
        // than merely appearing somewhere else in this 900-line file.
        guard let range = source.range(of: "onHiddenChanged") else {
            return XCTFail("precondition: onHiddenChanged not found")
        }
        let body = String(source[range.lowerBound...].prefix(600))

        XCTAssertTrue(
            body.contains("scheduleUpdate(recheckRecent: true)"),
            "CarPlay is not refreshed on a hide. It rebuilds off queue changes and the "
            + "playback handler, so without this the hidden episode stays on the car screen."
        )
        XCTAssertTrue(
            body.contains("sendRecentEpisodes()"),
            "The Watch is not refreshed on a hide. It is only pushed to on library sync "
            + "or when it asks, so without this the hidden episode stays on the wrist."
        )
    }
}
