import XCTest
import SwiftData
@testable import YourPods

/// The mechanism the leave hook's ordering depends on — and the one a callback test cannot
/// see at all.
///
/// `LeavingAnEpisodeCompletesItTests` asserts the *order*: `onItemWillChange` fires before
/// `onEpisodeCompleted`. That test would still pass if the ordering stopped mattering. This
/// one asserts *why* it matters, and the two together are what cover the invariant:
///
/// 1. `onItemWillChange` → `trackPreviousItem` → `forceSyncProgress()` → `enqueueOutboxAction`
///    files a **progress** action at the live position.
/// 2. `onEpisodeCompleted` → `handleEpisodeCompleted` → `sendEpisodeAction` →
///    `enqueueOutboxAction` files a **completion** at `position = total`.
///
/// `outbox` is `[String: OutboxEntry]` keyed by `canonicalActionKey`, and both actions are
/// built from the same `QueueItem` — so they collide, and the later write replaces the
/// earlier. One action travels, not two. That is how iOS gets the web client's *supersedes*
/// semantics for free: by key collision, not by suppression.
///
/// **Reverse the two and the progress action overwrites the completion.** Silently. No error,
/// nothing in the log, and a completion that was correctly decided and then thrown away by
/// the write that was supposed to precede it. Both directions are asserted below, because a
/// test that only checks the right order passes against a dictionary that does not collide
/// at all — and then the real defect would be two actions, not a lost one.
///
/// > This is also why `forceSyncProgress()` must NOT be suppressed to avoid the double
/// > write. It is not only a push: it flushes the position to `QueueItem`, SwiftData and
/// > disk, cancels the seek debounce, and is where `previousItemObservedAt` is captured.
/// > Four event-time fixes live in that path. The redundancy here is already free.
@MainActor
final class LeaveHookOutboxOrderingTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var testOutboxURL: URL!
    private let testProfileId = "test-leave-hook-outbox"
    private let testDeviceId = "test-device-leave-hook"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        container = try! ModelContainer(for: Podcast.self, Episode.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        testOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("leave-hook-outbox-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        clearTestDefaults()
        try? FileManager.default.removeItem(at: testOutboxURL)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "episodeActionMap",
                    "syncConflictCounts"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func makeService() -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { OutboxMockSyncClient(shouldFail: true) },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.testDeviceId },
            outboxFileURL: self.testOutboxURL
        )
    }

    /// The progress write the hand-over produces: the live position, mid-episode.
    private func progressAction(position: Int) -> EpisodeAction {
        EpisodeAction(podcast: "https://example.com/pod1",
                      episode: "https://example.com/ep-ep-1.mp3",
                      guid: "ep-1", action: "play",
                      timestamp: Int(Date().timeIntervalSince1970),
                      position: position, started: 0, total: 3600, device: testDeviceId)
    }

    /// The completion write: `position = total`, which is the truthful claim once the rule
    /// has said the episode is finished.
    private func completionAction() -> EpisodeAction {
        progressAction(position: 3600)
    }

    @discardableResult
    private func insertPodcast() -> Podcast {
        let podcast = Podcast(url: "https://example.com/pod1", title: "Test Podcast")
        context.insert(podcast)
        context.insert(Episode(guid: "ep-1", title: "Episode 1",
                               audioUrl: "https://example.com/ep-ep-1.mp3",
                               pubDate: Date(), durationSeconds: 3600, podcast: podcast))
        try! context.save()
        manager.associateWithCurrentProfile(url: podcast.url)
        manager.loadSubscriptions()
        return podcast
    }

    // MARK: -

    /// Both directions, because only the pair distinguishes "collides, later wins" from
    /// "does not collide" — and the whole argument rests on the collision being real.
    func test_theSecondWriteWins_soTheOrderDecidesWhatTravels() {
        insertPodcast()

        for (name, writes, expectedPosition) in [
            ("hand-over first, completion second (production order)",
             [progressAction(position: 3540), completionAction()], 3600),
            ("reversed — the silent defect",
             [completionAction(), progressAction(position: 3540)], 3540),
        ] as [(String, [EpisodeAction], Int)] {
            let service = makeService()
            for action in writes { service.enqueueOutboxAction(action) }

            XCTAssertEqual(service.outbox.count, 1,
                           "\(name): both actions are built from the same episode, so they MUST "
                           + "collide on one canonical key — if they do not, two actions travel "
                           + "and the supersede this design relies on does not exist")
            XCTAssertEqual(service.outbox.values.first?.action.position, expectedPosition,
                           "\(name): the surviving entry's position")
        }
    }

    /// Stated as its own assertion because it is the claim the release notes make: once the
    /// rule says finished, the push is a full-duration position, and the 80% floor is what
    /// makes that safe — it is why the old "skip at twelve minutes pushes sixty
    /// minutes" bug cannot come back.
    func test_theSurvivingEntryClaimsTheWholeEpisode_notThePositionItWasLeftAt() {
        insertPodcast()
        let service = makeService()

        service.enqueueOutboxAction(progressAction(position: 3540))
        service.enqueueOutboxAction(completionAction())

        let entry = service.outbox.values.first
        XCTAssertEqual(entry?.action.position, entry?.action.total,
                       "a completion reports the episode's full length as the position reached")
    }
}
