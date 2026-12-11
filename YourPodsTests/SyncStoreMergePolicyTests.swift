import XCTest
import SwiftData
import CoreData
@testable import YourPods

/// TDD tests for the underlyingNSContext / SyncStore merge-policy bugs.
///
/// Bug 1: underlyingNSContext always returns viewContext — wrong for SyncStore.
/// Bug 2: SyncStore's background MOC has no merge policy (consequence of Bug 1).
/// Bug 3: reconcileAfterBackgroundWrites may read stale data.
/// Bug 4: Automatic merge fires per batch save, blocking main thread.
///
/// These tests are written BEFORE the fix. They must FAIL first, then PASS
/// after the fix is applied.
///
/// The test class is `@MainActor` (Swift 6 mode): the main context and the models read from it
/// never leave the main actor. `SyncStore` is an actor, so every `await store.…` call still
/// runs on the actor's own executor, exactly as before.
@MainActor
final class SyncStoreMergePolicyTests: XCTestCase {

    private var container: ModelContainer!

    override func setUp() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
    }

    override func tearDown() async throws {
        container = nil
    }

    // MARK: - Bug 1: underlyingNSContext identity

    /// The main context's underlyingNSContext should be the viewContext.
    func test_mainContext_underlyingNSContext_isViewContext() async {
        let mainContext = container.mainContext
        let viewContext = container.underlyingNSPersistentContainer?.viewContext

        // Skip if we can't get the persistent container (Mirror path broken)
        guard let viewContext else {
            XCTFail("Could not extract NSPersistentContainer — Mirror path broken")
            return
        }

        let underlying = mainContext.underlyingNSContext
        XCTAssertTrue(underlying === viewContext,
                      "Main context's underlyingNSContext SHOULD be the viewContext")
    }

    /// SyncStore's background context's underlyingNSContext must NOT be the viewContext.
    /// This is the core Bug 1 assertion — the current code returns viewContext for ALL
    /// contexts, but SyncStore's context is a separate background context.
    func test_syncStoreContext_underlyingNSContext_isNotViewContext() async {
        let store = SyncStore(container: container)
        let viewContext = container.underlyingNSPersistentContainer?.viewContext

        guard let viewContext else {
            XCTFail("Could not extract NSPersistentContainer — Mirror path broken")
            return
        }

        let storeUnderlying = await store.backgroundNSContext()
        // Bug 1: this will FAIL because underlyingNSContext returns viewContext for ALL
        XCTAssertFalse(storeUnderlying === viewContext,
                       "SyncStore's underlyingNSContext must NOT be the viewContext — it's a different context")
    }

    // MARK: - Bug 4: SyncStore merge policy on correct MOC

    /// After SyncStore init, the viewContext's merge policy should NOT have been
    /// modified by SyncStore (it should only be set by PodcastManager).
    func test_syncStoreInit_doesNotModifyViewContextMergePolicy() async {
        let viewContext = container.underlyingNSPersistentContainer?.viewContext
        guard let viewContext else {
            XCTFail("Could not extract NSPersistentContainer — Mirror path broken")
            return
        }

        // Record viewContext's merge policy BEFORE SyncStore init
        let policyBefore = viewContext.mergePolicy as? NSMergePolicy

        // Create SyncStore — this triggers lazy context init on first access
        let store = SyncStore(container: container)
        // Force context creation
        _ = await store.contextObjectID()

        // ViewContext's merge policy should be unchanged
        let policyAfter = viewContext.mergePolicy as? NSMergePolicy
        XCTAssertEqual(policyBefore?.mergeType, policyAfter?.mergeType,
                       "SyncStore init should NOT modify viewContext's merge policy from a background thread")
    }

    // MARK: - Bug 2: Concurrent save with wrong merge policy → crash

    /// When SyncStore and main context save conflicting changes to the same row,
    /// BOTH saves must succeed without throwing NSMergeConflict.
    /// With Bug 4, the background MOC has no merge policy → throws on conflict.
    func test_concurrentConflictingSaves_bothSucceed() async throws {
        // Seed a podcast
        let mainContext = container.mainContext
        let podcast = Podcast(url: "https://example.com/feed", title: "Seed")
        mainContext.insert(podcast)
        let ep = Episode(guid: "ep-1", title: "Episode 1",
                         audioUrl: "https://example.com/ep1.mp3",
                         durationSeconds: 3600, podcast: podcast)
        ep.listenedSeconds = 0
        mainContext.insert(ep)
        try! mainContext.save()

        let store = SyncStore(container: container)

        // SyncStore modifies listenedSeconds to 500
        let updated = await store.updateEpisodePosition(guid: "ep-1", position: 500)
        XCTAssertTrue(updated, "SyncStore save should succeed")

        // Main context modifies the SAME episode to 600 (simulating progress timer)
        let mainSaved: Bool = {
            mainContext.refreshAllFromStore()
            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.guid == "ep-1" }
            )
            guard let episode = try? mainContext.fetch(descriptor).first else {
                return false
            }
            episode.listenedSeconds = 600
            return mainContext.safeSave()
        }()
        XCTAssertTrue(mainSaved, "Main context save must succeed after conflicting background save")

        // Now SyncStore saves AGAIN (different value) — this is where Bug 4 crashes
        // because the background MOC's default error policy throws NSMergeConflict
        let secondUpdate = await store.updateEpisodePosition(guid: "ep-1", position: 700)
        XCTAssertTrue(secondUpdate,
                      "SyncStore's second save must succeed — merge policy should resolve the conflict")
    }

    // MARK: - Bug 3: reconcileAfterBackgroundWrites sees fresh data

    /// After SyncStore saves, reconcileAfterBackgroundWrites must make the
    /// changes visible on the main context — not return stale data.
    func test_reconcile_seesBackgroundChanges() async throws {
        // Seed on main
        let mainContext = container.mainContext
        mainContext.applyObjectTrumpMergePolicy()
        let podcast = Podcast(url: "https://example.com/feed-reconcile", title: "Reconcile Test")
        mainContext.insert(podcast)
        try! mainContext.save()

        let store = SyncStore(container: container)

        // SyncStore modifies the podcast title
        let updated = await store.updatePodcastTitle(
            url: "https://example.com/feed-reconcile", newTitle: "Updated By SyncStore"
        )
        XCTAssertTrue(updated)

        // Simulate reconcileAfterBackgroundWrites:
        // refreshAllFromStore + refetch (what loadSubscriptions does)
        mainContext.refreshAllFromStore()
        let descriptor = FetchDescriptor<Podcast>(
            predicate: #Predicate { $0.url == "https://example.com/feed-reconcile" }
        )
        let title = try? mainContext.fetch(descriptor).first?.title
        XCTAssertEqual(title, "Updated By SyncStore",
                       "Main context must see SyncStore's changes after reconcile")
    }
}

// MARK: - SyncStore Test Helpers for Merge Policy Tests

extension SyncStore {
    /// Expose the background context's underlying NSManagedObjectContext for testing.
    /// Returns nil if underlyingNSContext returns nil.
    func backgroundNSContext() -> NSManagedObjectContext? {
        return testContext.underlyingNSContext
    }

    /// Update an episode's position on the background context. Returns true on success.
    func updateEpisodePosition(guid: String, position: Int) -> Bool {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.guid == guid }
        )
        guard let episode = try? testContext.fetch(descriptor).first else { return false }
        episode.listenedSeconds = position
        return save()
    }
}
