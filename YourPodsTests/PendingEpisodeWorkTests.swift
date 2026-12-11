import XCTest
import SwiftData
@testable import YourPods

private actor DiscoveryReadSizes {
    private(set) var values: [Int] = []
    func record(_ count: Int) { values.append(count) }
}

@MainActor
final class PendingEpisodeWorkTests: XCTestCase {
    private var container: ModelContainer!
    private let feed = "https://discoveries.example.test/feed.xml"
    private let owner = "test-owner-A"

    override func setUp() async throws {
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
        container.mainContext.insert(Podcast(url: feed, title: "Discoveries"))
        try container.mainContext.save()
    }

    override func tearDown() async throws { container = nil }

    private func result(_ guids: [String], url: String? = nil, migration: String? = nil) -> FeedFetchResult {
        var parsed = ParsedPodcast()
        parsed.title = "Discoveries"
        parsed.newFeedUrl = migration
        let episodes = guids.enumerated().map { index, guid in
            var episode = ParsedEpisode()
            episode.guid = guid
            episode.title = guid
            episode.audioUrl = "https://cdn.example.test/\(guid).mp3"
            episode.feedItemIndex = index
            return episode
        }
        return FeedFetchResult(url: url ?? feed, authHeader: nil, parsed: parsed, episodes: episodes)
    }

    private func rows() throws -> [Episode] {
        let fresh = ModelContext(container)
        return try fresh.fetch(FetchDescriptor<Episode>())
    }

    private func acknowledgement(_ snapshot: PendingEpisodeWorkSnapshot,
                                 eventID: UUID? = nil, ownerKey: String? = nil, audioURL: String? = nil,
                                 queue: PendingEpisodeWork.Disposition? = nil,
                                 download: PendingEpisodeWork.Disposition? = nil,
                                 notification: PendingEpisodeWork.Disposition? = nil) -> EpisodeWorkAcknowledgement {
        EpisodeWorkAcknowledgement(episodeID: snapshot.episodeID, eventID: eventID ?? snapshot.eventID,
                                   ownerKey: ownerKey ?? snapshot.ownerKey, feedURL: snapshot.feedURL,
                                   episodeGUID: snapshot.episodeGUID, audioURL: audioURL ?? snapshot.queueItem?.audioUrl,
                                   queue: queue, download: download, notification: notification)
    }

    /// A batch may publish a suppression receipt only for the exact rows it read.
    /// A competing write while its real precommit hook is parked refuses the entire batch.
    func test_listenerSuppressionRevalidatesParkedBatch_beforeAnyCommit() async throws {
        struct PersistedRow: Equatable {
            let id: PersistentIdentifier
            let feed: String?
            let guid: String
            let audio: String?
            let owner: String?
            let payload: Data?
        }
        func persisted(_ local: ModelContainer) throws -> [String: PersistedRow] {
            let reader = ModelContext(local)
            reader.autosaveEnabled = false
            return try reader.fetch(FetchDescriptor<Episode>()).reduce(into: [:]) { values, episode in
                values[episode.guid] = PersistedRow(id: episode.persistentModelID,
                    feed: episode.podcastUrl, guid: episode.guid, audio: episode.audioUrl,
                    owner: episode.pendingDiscoveryOwnerKey, payload: episode.pendingDiscoveryData)
            }
        }
        for mode in ["unchanged", "event-replaced", "source-changed", "owner-changed", "deleted"] {
            let local = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            local.mainContext.autosaveEnabled = false
            local.mainContext.insert(Podcast(url: feed, title: mode))
            try local.mainContext.save()
            let seed = SyncStore(container: local)
            let seeded = await seed.applyFeedResults([result(["batch-neighbor", "changed", "outside-control"])],
                discoveryOwner: owner)
            XCTAssertTrue(seeded.persisted, mode)
            let snapshots = await seed.pendingEpisodeWork(owner: owner, limit: 100)
            XCTAssertEqual(snapshots.count, 3, mode)
            let neighbor = try XCTUnwrap(snapshots.first { $0.episodeGUID == "batch-neighbor" })
            let target = try XCTUnwrap(snapshots.first { $0.episodeGUID == "changed" })
            let initial = try persisted(local)
            let targets = [neighbor, target].map { snapshot in
                EpisodeDiscoveryTarget(episodeID: snapshot.episodeID,
                    feedURL: snapshot.feedURL, episodeGUID: snapshot.episodeGUID,
                    audioURL: "https://cdn.example.test/\(snapshot.episodeGUID).mp3")
            }
            let gate = SnapshotTestGate()
            let entered = expectation(description: "suppression staged: \(mode)")
            let store = SyncStore(container: local, discoverySuppressionWillCommit: {
                entered.fulfill()
                await gate.park()
            })
            let operation = Task {
                await store.suppressPendingEpisodeWork(targets, ownerKey: self.owner)
            }
            let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(reached, .completed, mode)
            guard reached == .completed else {
                operation.cancel()
                await gate.release()
                _ = await operation.value
                continue
            }
            let expectedAfterConcurrentWrite: [String: PersistedRow]
            do {
                // A fresh sibling writer commits AFTER suppression has read both targets.
                let writer = ModelContext(local)
                writer.autosaveEnabled = false
                let changed = try XCTUnwrap(writer.fetch(FetchDescriptor<Episode>()).first {
                    $0.persistentModelID == target.episodeID
                })
                switch mode {
                case "event-replaced":
                    let replacement = PendingEpisodeWork(eventID: UUID(), ownerKey: owner,
                        notificationBatchID: UUID())
                    changed.pendingDiscoveryData = try JSONEncoder().encode(replacement)
                case "source-changed":
                    changed.audioUrl = "https://changed-source.example.test/replacement.mp3"
                case "owner-changed":
                    let replacement = PendingEpisodeWork(eventID: target.eventID,
                        ownerKey: "test-owner-B", notificationBatchID: target.work.notificationBatchID)
                    changed.pendingDiscoveryOwnerKey = "test-owner-B"
                    changed.pendingDiscoveryData = try JSONEncoder().encode(replacement)
                case "deleted":
                    writer.delete(changed)
                default:
                    break
                }
                try writer.save()
                expectedAfterConcurrentWrite = try persisted(local)
            } catch {
                operation.cancel()
                await gate.release()
                _ = await operation.value
                throw error
            }
            await gate.release()
            let receipt = await operation.value
            if mode == "unchanged" {
                let committed = try XCTUnwrap(receipt, mode)
                XCTAssertEqual(Set(committed.rows.map(\.episodeID)), Set(targets.compactMap(\.episodeID)), mode)
                let final = try persisted(local)
                XCTAssertEqual(final["outside-control"], initial["outside-control"], mode)
                for snapshot in [neighbor, target] {
                    let row = try XCTUnwrap(final[snapshot.episodeGUID], mode)
                    let original = try XCTUnwrap(initial[snapshot.episodeGUID], mode)
                    XCTAssertEqual(row.id, original.id, mode)
                    XCTAssertEqual(row.feed, original.feed, mode)
                    XCTAssertEqual(row.audio, original.audio, mode)
                    XCTAssertEqual(row.owner, original.owner, mode)
                    var expected = snapshot.work
                    expected.queue = .suppressed
                    expected.download = .suppressed
                    expected.notificationSuppressedByListener = true
                    expected.automaticQueueIntent = nil
                    let actual = try JSONDecoder().decode(PendingEpisodeWork.self,
                        from: XCTUnwrap(row.payload, mode))
                    XCTAssertEqual(actual, expected, mode)
                    let projected = try XCTUnwrap(committed.rows.first { $0.episodeID == row.id }, mode)
                    XCTAssertEqual(projected.feedURL, row.feed, mode)
                    XCTAssertEqual(projected.episodeGUID, row.guid, mode)
                    XCTAssertEqual(projected.audioURL, row.audio, mode)
                    XCTAssertEqual(projected.ownerKey, row.owner, mode)
                    XCTAssertEqual(projected.data, row.payload, mode)
                }
            } else {
                XCTAssertNil(receipt, "\(mode): a changed target invalidates the entire staged batch")
                XCTAssertEqual(try persisted(local), expectedAfterConcurrentWrite,
                    "\(mode): preserve exact post-change bytes/source/owner, including the untouched target neighbor")
                // No staged first-target suppression may leak through a later unrelated save.
                _ = await store.save()
                XCTAssertEqual(try persisted(local), expectedAfterConcurrentWrite, mode)
            }
        }
    }

    func test_listenerSuppressionAlsoSettlesPendingNotification() async throws {
        let store = SyncStore(container: container)
        let applied = await store.applyFeedResults([result(["listener"])], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let before = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let row = try XCTUnwrap(before.first)
        let target = EpisodeDiscoveryTarget(episodeID: row.episodeID, feedURL: row.feedURL,
            episodeGUID: row.episodeGUID, audioURL: row.sourceAudioURL)
        let receipt = await store.suppressPendingEpisodeWork([target], ownerKey: owner)
        XCTAssertNotNil(receipt)
        let after = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(after.first?.work.notification, .pending)
        XCTAssertEqual(after.first?.work.notificationSuppressedByListener, true)
    }

    func test_onlyNewRSSRowsReceiveWork_andRetryPreservesIdentity() async throws {
        let podcast = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Podcast>()).first)
        container.mainContext.insert(Episode(guid: "historic", title: "Historic", podcast: podcast))
        try container.mainContext.save()
        let store = SyncStore(container: container)
        let batch = result(["new-first", "historic", "new-second"])
        let applied = await store.applyFeedResults([batch], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let first = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(first.map(\.episodeGUID), ["new-first", "new-second"])
        XCTAssertEqual(Set(first.map(\.eventID)).count, 2)
        for snapshot in first {
            XCTAssertEqual(snapshot.ownerKey, owner)
            XCTAssertEqual(snapshot.work.version, 1)
            XCTAssertEqual(snapshot.work.eventID, snapshot.eventID)
            XCTAssertEqual(snapshot.work.queue, .pending)
            XCTAssertEqual(snapshot.work.download, .pending)
            XCTAssertEqual(snapshot.work.notification, .pending)
            XCTAssertNil(snapshot.work.automaticQueueIntent)
        }
        let historic = try XCTUnwrap(rows().first { $0.guid == "historic" })
        XCTAssertNil(historic.pendingDiscoveryData, "a metadata refresh never replays the historic library")
        _ = await store.applyFeedResults([batch], discoveryOwner: owner)
        let retry = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(retry, first, "refetching cannot mint another discovery event")
        XCTAssertEqual(try rows().count, 3)
    }

    func test_repeatedGUIDWithinOneFeed_createsOnlyOneEpisodeAndEvent() async throws {
        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([result(["duplicate", "duplicate"])], discoveryOwner: owner)
        XCTAssertEqual(try rows().count, 1)
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(pending.count, 1)
    }

    /// Missing retirement, a GUID-only delete, or success after a declined save each fails this table.
    func test_retirementClearsOnlySelectedPendingMetadata_acrossPagesAndSaveRefusal() async throws {
        for mode in ["commit", "guard-refusal", "probe-refusal"] {
            let local = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let seed = local.mainContext
            seed.autosaveEnabled = false
            let otherFeed = "https://other-discoveries.example.test/feed.xml"
            seed.insert(Podcast(url: feed, title: "Selected"))
            seed.insert(Podcast(url: otherFeed, title: "Other owner"))
            try seed.save()
            let writer = SyncStore(container: local)
            let guids = (0..<105).map { "retire-\($0)" }
            let first = await writer.applyFeedResults([result(guids)], discoveryOwner: owner)
            let second = await writer.applyFeedResults([result(["retire-0"], url: otherFeed)],
                discoveryOwner: "test-owner-B")
            XCTAssertTrue(first.persisted)
            XCTAssertTrue(second.persisted)
            let setup = ModelContext(local)
            setup.autosaveEnabled = false
            for episode in try setup.fetch(FetchDescriptor<Episode>()) {
                episode.listenedSeconds = 321
                episode.durationSeconds = 900
                episode.isPlayed = true
                episode.isInteracted = true
                episode.isStale = true
            }
            try setup.save()
            let initialOther = await writer.pendingEpisodeWork(owner: "test-owner-B", limit: 100)
            XCTAssertEqual(initialOther.count, 1)
            let retiring = SyncStore(container: local, storeHealthCheck: { mode != "probe-refusal" })
            let originalGuard = SuspensionGuard.shared
            if mode == "guard-refusal" {
                SuspensionGuard.shared = SuspensionGuard { @Sendable _ in nil }
            }
            let didRetire = await retiring.retirePendingEpisodeWork(owners: [owner])
            SuspensionGuard.shared = originalGuard
            XCTAssertEqual(didRetire, mode == "commit", mode)
            // A later unrelated save must not flush a declined retirement into the store.
            _ = await retiring.save()
            let persisted = try ModelContext(local).fetch(FetchDescriptor<Episode>())
            XCTAssertEqual(persisted.count, 106, "retirement never deletes local episodes: \(mode)")
            let selected = persisted.filter { $0.podcastUrl == feed }
            XCTAssertEqual(selected.count, 105)
            XCTAssertEqual(selected.filter { $0.pendingDiscoveryOwnerKey != nil }.count,
                mode == "commit" ? 0 : 105, mode)
            XCTAssertEqual(selected.filter { $0.pendingDiscoveryData != nil }.count,
                mode == "commit" ? 0 : 105, mode)
            for episode in persisted {
                XCTAssertEqual(episode.listenedSeconds, 321, mode)
                XCTAssertEqual(episode.durationSeconds, 900, mode)
                XCTAssertTrue(episode.isPlayed, mode)
                XCTAssertTrue(episode.isInteracted, mode)
                XCTAssertTrue(episode.isStale, mode)
            }
            let other = await SyncStore(container: local).pendingEpisodeWork(owner: "test-owner-B", limit: 100)
            XCTAssertEqual(other, initialOther, "shared GUID in another owner is untouched: \(mode)")
            if mode != "commit" {
                let retry = await writer.retirePendingEpisodeWork(owners: [owner])
                XCTAssertTrue(retry)
                let afterRetry = await SyncStore(container: local).pendingEpisodeWork(owner: owner, limit: 100)
                XCTAssertTrue(afterRetry.isEmpty, "a refused retirement remains retryable")
            }
        }
    }

    func test_cursorCaptureReadsAtMostOneHundredEpisodesAtATime() async throws {
        let seed = SyncStore(container: container)
        let applied = await seed.applyFeedResults([result((0..<205).map { "episode-\($0)" })], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let sizes = DiscoveryReadSizes()
        let reader = SyncStore(container: container, discoveryCursorDidRead: { count in await sizes.record(count) })

        let captured = await reader.capturePendingEpisodeWorkCursor(owner: owner, indexNotificationEvents: true)
        let cursor = try XCTUnwrap(captured)
        let reads = await sizes.values
        XCTAssertEqual(cursor.episodeIDs.count, 205)
        XCTAssertFalse(reads.isEmpty)
        XCTAssertTrue(reads.allSatisfy { $0 <= 100 }, "Every storage read must be bounded: \(reads)")
    }

    func test_cursorCaptureFreezesMembershipBeforeConcurrentInsertion() async throws {
        let seed = SyncStore(container: container)
        let applied = await seed.applyFeedResults([result((0..<205).map { String(format: "episode-%03d", $0) })], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let initialCapture = await seed.capturePendingEpisodeWorkCursor(owner: owner)
        let initial = try XCTUnwrap(initialCapture)
        let gate = SnapshotTestGate()
        let entered = expectation(description: "first cursor projection read")
        let sizes = DiscoveryReadSizes()
        let reader = SyncStore(container: container, discoveryCursorDidRead: { count in
            await sizes.record(count)
            if await sizes.values.count == 1 {
                entered.fulfill()
                await gate.park()
            }
        })
        let capture = Task { await reader.capturePendingEpisodeWorkCursor(owner: self.owner) }
        let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        guard reached == .completed else {
            capture.cancel()
            await gate.release()
            _ = await capture.value
            return XCTFail("first read did not finish")
        }
        let arrival = await seed.applyFeedResults([result(["!arrival"])], discoveryOwner: owner)
        XCTAssertTrue(arrival.persisted)
        await gate.release()
        let result = await capture.value
        let cursor = try XCTUnwrap(result)
        XCTAssertEqual(cursor.episodeIDs.count, 205)
        XCTAssertEqual(Set(cursor.episodeIDs), Set(initial.episodeIDs),
                       "a later insertion cannot displace or enter the captured membership")
    }

    func test_cursorCaptureCancellationStopsBeforeNextRead() async throws {
        let seed = SyncStore(container: container)
        let applied = await seed.applyFeedResults([result((0..<205).map { "episode-\($0)" })], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let gate = SnapshotTestGate()
        let entered = expectation(description: "first cursor projection read")
        let sizes = DiscoveryReadSizes()
        let reader = SyncStore(container: container, discoveryCursorDidRead: { count in
            await sizes.record(count)
            entered.fulfill()
            await gate.park()
        })
        let capture = Task { await reader.capturePendingEpisodeWorkCursor(owner: self.owner) }
        let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(reached, .completed)
        capture.cancel()
        await gate.release()
        let cancelled = await capture.value
        let reads = await sizes.values
        XCTAssertNil(cancelled)
        XCTAssertEqual(reads.count, 1, "cancellation must prevent a second storage read")
    }

    func test_cursorCaptureDoesNotSkipSurvivorsWhenAnEpisodeIsDeletedDuringProjection() async throws {
        let seed = SyncStore(container: container)
        let applied = await seed.applyFeedResults([result((0..<205).map { String(format: "episode-%03d", $0) })], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)
        let initialCapture = await seed.capturePendingEpisodeWorkCursor(owner: owner)
        let initial = try XCTUnwrap(initialCapture)
        let gate = SnapshotTestGate()
        let entered = expectation(description: "first projection read")
        let sizes = DiscoveryReadSizes()
        let reader = SyncStore(container: container, discoveryCursorDidRead: { count in
            await sizes.record(count)
            if await sizes.values.count == 1 { entered.fulfill(); await gate.park() }
        })
        let capture = Task { await reader.capturePendingEpisodeWorkCursor(owner: self.owner) }
        let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        guard reached == .completed else {
            capture.cancel(); await gate.release(); _ = await capture.value
            return XCTFail("first read did not finish")
        }
        let writer = ModelContext(container)
        let deleted = try XCTUnwrap(writer.fetch(FetchDescriptor<Episode>()).first { $0.guid == "episode-204" })
        let deletedID = deleted.persistentModelID
        writer.delete(deleted)
        try writer.save()
        await gate.release()
        let captured = await capture.value
        let result = try XCTUnwrap(captured)
        let survivors = Set(initial.episodeIDs).subtracting([deletedID])
        XCTAssertTrue(survivors.isSubset(of: Set(result.episodeIDs)))
        XCTAssertTrue(Set(result.episodeIDs).isSubset(of: Set(initial.episodeIDs)))
    }

    func test_olderPendingWorkPayloadDecodesWithoutListenerSuppressionMarker() throws {
        let work = PendingEpisodeWork(eventID: UUID(), ownerKey: owner, notificationBatchID: UUID())
        let encoded = try JSONEncoder().encode(work)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "notificationSuppressedByListener")
        let decoded = try JSONDecoder().decode(PendingEpisodeWork.self,
            from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.notificationSuppressedByListener)
        XCTAssertEqual(decoded.eventID, work.eventID)
    }

    func test_frozenCursorConsumesMalformedAndDeletedPrefix_withoutSkippingLaterRowsOrIncludingArrivals() async throws {
        let store = SyncStore(container: container)
        let guids = (0..<205).map { String(format: "episode-%03d", $0) }
        let applied = await store.applyFeedResults([result(guids)], discoveryOwner: owner)
        XCTAssertTrue(applied.persisted)

        guard let frozen = await store.capturePendingEpisodeWorkCursor(owner: owner),
              let expectedCursor = await store.capturePendingEpisodeWorkCursor(owner: owner) else {
            XCTFail("a successful owner-scoped capture must produce finite cursors")
            return
        }
        func readAll(_ initial: PendingEpisodeWorkCursor) async throws ->
            (rawIDs: [PersistentIdentifier], snapshots: [PendingEpisodeWorkSnapshot], pageSizes: [Int]) {
            var cursor = initial
            var rawIDs: [PersistentIdentifier] = []
            var snapshots: [PendingEpisodeWorkSnapshot] = []
            var pageSizes: [Int] = []
            while !cursor.isExhausted {
                let ids = cursor.nextPage(limit: 10_000)
                XCTAssertFalse(ids.isEmpty, "a non-exhausted cursor must advance")
                XCTAssertLessThanOrEqual(ids.count, 100)
                pageSizes.append(ids.count)
                rawIDs.append(contentsOf: ids)
                guard let page = await store.pendingEpisodeWork(owner: owner, episodeIDs: ids) else {
                    XCTFail("exact frozen-page read should succeed")
                    throw CancellationError()
                }
                snapshots.append(contentsOf: page)
            }
            return (rawIDs, snapshots, pageSizes)
        }

        // An untouched twin cursor records the captured order and event set before concurrent mutation.
        let baseline = try await readAll(expectedCursor)
        XCTAssertEqual(baseline.pageSizes, [100, 100, 5])
        XCTAssertEqual(baseline.rawIDs.count, 205)
        XCTAssertEqual(Set(baseline.rawIDs).count, 205, "each raw identity belongs to exactly one page")
        let malformed = try XCTUnwrap(baseline.snapshots.first { $0.episodeGUID == guids[0] })
        let deleted = try XCTUnwrap(baseline.snapshots.first { $0.episodeGUID == guids[1] })
        let malformedEvent = malformed.eventID
        let deletedEvent = deleted.eventID

        // Corrupt one early payload and delete its next raw neighbor after both cursors captured.
        // Then insert a new matching-owner row whose sort key would otherwise move it to the front.
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let rows = try writer.fetch(FetchDescriptor<Episode>())
        let malformedRow = try XCTUnwrap(rows.first { $0.persistentModelID == malformed.episodeID })
        malformedRow.pendingDiscoveryData = Data([0xff, 0x00])
        let deletedRow = try XCTUnwrap(rows.first { $0.persistentModelID == deleted.episodeID })
        writer.delete(deletedRow)
        try writer.save()
        let arrival = await store.applyFeedResults([result(["late-arrival"])], discoveryOwner: owner)
        XCTAssertTrue(arrival.persisted)

        let traversed = try await readAll(frozen)
        XCTAssertEqual(traversed.rawIDs, baseline.rawIDs,
            "deletion and a newly sorted row cannot shift or expand a frozen cursor")
        XCTAssertEqual(traversed.pageSizes, [100, 100, 5], "raw pages advance by their captured 100-ID boundaries")
        XCTAssertEqual(Set(traversed.snapshots.map(\.eventID)).count, traversed.snapshots.count,
            "a valid event is visited at most once")
        let expectedCapturedEvents = Set(baseline.snapshots.map(\.eventID))
            .subtracting([malformedEvent, deletedEvent])
        XCTAssertEqual(Set(traversed.snapshots.map(\.eventID)), expectedCapturedEvents,
            "malformed/deleted raw rows are consumed without hiding later valid rows")
        XCTAssertFalse(traversed.snapshots.contains { $0.episodeGUID == "late-arrival" },
            "arrivals after capture wait for the next cursor")

        guard let next = await store.capturePendingEpisodeWorkCursor(owner: owner) else {
            XCTFail("a later cycle should capture remaining pending rows")
            return
        }
        let nextPass = try await readAll(next)
        XCTAssertTrue(nextPass.snapshots.contains { $0.episodeGUID == "late-arrival" },
            "the next cycle sees the post-capture arrival")
        XCTAssertFalse(nextPass.snapshots.contains { $0.episodeGUID == guids[0] },
            "a malformed row remains pending for explicit repair rather than being silently acknowledged")
        XCTAssertFalse(nextPass.snapshots.contains { $0.episodeGUID == guids[1] },
            "a deleted raw identity is absent from the next cycle")
        let lateEvent = try XCTUnwrap(nextPass.snapshots.first { $0.episodeGUID == "late-arrival" })
        XCTAssertEqual(Set(nextPass.snapshots.map(\.eventID)), expectedCapturedEvents.union([lateEvent.eventID]),
            "the next cursor contains every prior valid event plus exactly the new arrival")
    }

    func test_pendingReadsAreOwnerScopedAndBoundedAt100() async throws {
        let store = SyncStore(container: container)
        let guids = (0..<105).map { "episode-\($0)" }
        _ = await store.applyFeedResults([result(guids)], discoveryOwner: owner)
        let first = await store.pendingEpisodeWork(owner: owner, limit: 500)
        XCTAssertEqual(first.count, 100, "even a larger caller limit cannot scan the whole library")
        XCTAssertEqual(first.map(\.episodeGUID), Array(guids.prefix(100)))
        let otherOwner = await store.pendingEpisodeWork(owner: "test-owner-B", limit: 100)
        XCTAssertTrue(otherOwner.isEmpty)
        let zero = await store.pendingEpisodeWork(owner: owner, limit: 0)
        XCTAssertTrue(zero.isEmpty)
        let retired = await store.acknowledgeEpisodeWork(first.map {
            acknowledgement($0, queue: .suppressed, download: .suppressed, notification: .suppressed)
        })
        XCTAssertTrue(retired)
        let second = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(second.map(\.episodeGUID), Array(guids.suffix(5)))
    }

    func test_acknowledgementMatchesEpisodeOwnerAndEvent_andRetiresOnlyNamedActions() async throws {
        let otherFeed = "https://other.example.test/feed.xml"
        container.mainContext.insert(Podcast(url: otherFeed, title: "Other"))
        try container.mainContext.save()
        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([result(["shared"]), result(["shared"], url: otherFeed)], discoveryOwner: owner)
        let initial = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(initial.count, 2)
        let target = try XCTUnwrap(initial.first { $0.feedURL == feed })
        for invalid in [acknowledgement(target, eventID: UUID(), queue: .accepted),
                        acknowledgement(target, ownerKey: "test-owner-B", queue: .accepted),
                        acknowledgement(target, audioURL: "https://cdn.example.test/replacement.mp3", queue: .accepted)] {
            _ = await store.acknowledgeEpisodeWork([invalid])
            let unchanged = await store.pendingEpisodeWork(owner: owner, limit: 100)
            XCTAssertEqual(unchanged, initial)
        }
        let accepted = await store.acknowledgeEpisodeWork([acknowledgement(target, queue: .accepted)])
        XCTAssertTrue(accepted)
        let partial = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let changed = try XCTUnwrap(partial.first { $0.eventID == target.eventID })
        XCTAssertEqual(changed.work.queue, .accepted)
        XCTAssertEqual(changed.work.download, .pending)
        XCTAssertEqual(changed.work.notification, .pending)
        XCTAssertEqual(partial.first { $0.feedURL == otherFeed }?.work.queue, .pending)
        let retired = await store.acknowledgeEpisodeWork([
            acknowledgement(target, download: .suppressed, notification: .suppressed)
        ])
        XCTAssertTrue(retired)
        let remaining = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(remaining.map(\.feedURL), [otherFeed])
        let retiredEpisode = try XCTUnwrap(rows().first { $0.podcastUrl == feed })
        XCTAssertNil(retiredEpisode.pendingDiscoveryOwnerKey)
        XCTAssertNil(retiredEpisode.pendingDiscoveryData)
    }

    func test_effectRevalidationRejectsReplacedSourceAndStaleDisposition() async throws {
        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([result(["revalidation"])], discoveryOwner: owner)
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let snapshot = try XCTUnwrap(pending.first)
        let initiallyValid = await store.validatePendingEpisodeWork([snapshot], action: .queue)
        XCTAssertTrue(initiallyValid)
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let episode = try XCTUnwrap(writer.fetch(FetchDescriptor<Episode>()).first { $0.guid == snapshot.episodeGUID })
        episode.audioUrl = "https://cdn.example.test/replacement.mp3"
        try writer.save()
        let stillValid = await SyncStore(container: container).validatePendingEpisodeWork([snapshot], action: .queue)
        XCTAssertFalse(stillValid, "an old event cannot authorize its replaced enclosure")
    }

    func test_declinedFeedSaveRollsBackBothRowsAndEvents_beforeRetry() async throws {
        let store = SyncStore(container: container)
        let original = SuspensionGuard.shared
        SuspensionGuard.shared = SuspensionGuard { @Sendable _ in nil }
        let declined = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        SuspensionGuard.shared = original
        XCTAssertFalse(declined.persisted)
        XCTAssertTrue(try rows().isEmpty)
        let afterDecline = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertTrue(afterDecline.isEmpty)
        let unrelatedSave = await store.save()
        XCTAssertTrue(unrelatedSave)
        XCTAssertTrue(try rows().isEmpty, "a later save must not leak declined insertions")
        let retry = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        XCTAssertTrue(retry.persisted)
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(pending.count, 1)
    }

    func test_failedStoreProbeCreatesNeitherEpisodesNorWork() async throws {
        let store = SyncStore(container: container, storeHealthCheck: { false })
        let failed = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        XCTAssertFalse(failed.persisted)
        let laterSave = await store.save()
        XCTAssertTrue(laterSave)
        XCTAssertTrue(try rows().isEmpty)
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertTrue(pending.isEmpty)
    }

    func test_readOnlyStoreSaveFailureRollsBackInsertedEpisodeAndEvent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DiscoveryReadOnly-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("readonly.store")
        do {
            let writable = try ModelContainer(for: Podcast.self, Episode.self,
                                              configurations: ModelConfiguration(url: url))
            writable.mainContext.insert(Podcast(url: feed, title: "Read-only"))
            try writable.mainContext.save()
        }
        let readOnly = try ModelContainer(for: Podcast.self, Episode.self,
                                         configurations: ModelConfiguration(url: url, allowsSave: false))
        let store = SyncStore(container: readOnly)
        let failed = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        XCTAssertFalse(failed.persisted, "a real persistence failure must not be reported as committed")
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(try ModelContext(readOnly).fetchCount(FetchDescriptor<Episode>()), 0)
        let staged = await store.pendingInsertedEpisodeCountForDiscoveryTest()
        XCTAssertEqual(staged, 0, "the failed write must not remain staged in the long-lived context")
    }

    func test_declinedAcknowledgementRollsBack_toRetryIndependentAction() async throws {
        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        let initial = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let snapshot = try XCTUnwrap(initial.first)
        let original = SuspensionGuard.shared
        SuspensionGuard.shared = SuspensionGuard { @Sendable _ in nil }
        let declined = await store.acknowledgeEpisodeWork([acknowledgement(snapshot, queue: .accepted)])
        SuspensionGuard.shared = original
        XCTAssertFalse(declined)
        _ = await store.save()
        let reloaded = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(reloaded, initial)
        let retry = await store.acknowledgeEpisodeWork([acknowledgement(snapshot, queue: .accepted)])
        XCTAssertTrue(retry)
        let accepted = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(accepted.first?.work.queue, .accepted)
        XCTAssertEqual(accepted.first?.work.download, .pending)
    }

    func test_automaticIntentIsDurable_andDeclinedIntentDoesNotLeak() async throws {
        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        let pending = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let snapshot = try XCTUnwrap(pending.first)
        let original = SuspensionGuard.shared
        SuspensionGuard.shared = SuspensionGuard { @Sendable _ in nil }
        let declined = await store.prepareAutomaticQueueIntents([snapshot])
        SuspensionGuard.shared = original
        XCTAssertFalse(declined)
        _ = await store.save()
        let afterDecline = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertNil(afterDecline.first?.work.automaticQueueIntent)
        let prepared = await store.prepareAutomaticQueueIntents([snapshot])
        XCTAssertTrue(prepared)
        let restored = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(restored.first?.work.automaticQueueIntent, snapshot.eventID)
        XCTAssertEqual(restored.first?.work.queue, .pending, "intent persistence is not effect acceptance")
    }

    func test_feedURLMigrationChangesLookupAddress_withoutReplacingEvent() async throws {
        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([result(["new"])], discoveryOwner: owner)
        let first = await store.pendingEpisodeWork(owner: owner, limit: 100)
        let identity = try XCTUnwrap(first.first)
        let migrated = "https://moved.example.test/feed.xml"
        _ = await store.applyFeedResults([result(["new"], migration: migrated)], discoveryOwner: owner)
        let after = await store.pendingEpisodeWork(owner: owner, limit: 100)
        XCTAssertEqual(after.first?.eventID, identity.eventID)
        XCTAssertEqual(after.first?.episodeID, identity.episodeID)
        XCTAssertEqual(after.first?.feedURL, migrated)
    }

    func test_importedBackCatalogHasNoPendingDiscoveryWork() async throws {
        let store = SyncStore(container: container)
        let importedFeed = "https://import.example.test/feed.xml"
        let imported = result(["historic-import"], url: importedFeed)
        let saved = await store.persistNewPodcasts([
            NewPodcastPayload(url: importedFeed, parsed: imported.parsed, episodes: imported.episodes, sortOrder: 1)
        ])
        XCTAssertEqual(saved, [importedFeed])
        let row = try XCTUnwrap(rows().first)
        XCTAssertNil(row.pendingDiscoveryOwnerKey)
        XCTAssertNil(row.pendingDiscoveryData)
    }
}

// Checks rollback on the actor itself without moving a ModelContext across isolation.
extension SyncStore {
    func pendingInsertedEpisodeCountForDiscoveryTest() -> Int {
        testContext.insertedModelsArray.compactMap { $0 as? Episode }.count
    }
}

@MainActor
final class PendingEpisodeNotificationStoreTests: XCTestCase {
    private let owner = "notification-store-owner"
    private let feed = "https://notifications.example.test/feed.xml"
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
        let podcast = Podcast(url: feed, title: "Frozen Show")
        var settings = podcast.effectiveSettings
        settings.notificationsEnabled = true
        podcast.effectiveSettings = settings
        container.mainContext.insert(podcast)
        XCTAssertTrue(container.mainContext.safeSave())
    }

    override func tearDown() async throws {
        container = nil
        try await super.tearDown()
    }

    private func apply(_ guids: [String]) async -> SyncStore {
        var parsedPodcast = ParsedPodcast()
        parsedPodcast.title = "Frozen Show"
        let episodes = guids.enumerated().map { index, guid -> ParsedEpisode in
            var item = ParsedEpisode()
            item.guid = guid
            item.title = "Episode \(guid)"
            item.audioUrl = "https://cdn.example.test/\(guid).mp3"
            item.feedItemIndex = index
            return item
        }
        let store = SyncStore(container: container)
        let result = await store.applyFeedResults([
            FeedFetchResult(url: feed, authHeader: nil, parsed: parsedPodcast, episodes: episodes)
        ], discoveryOwner: owner)
        XCTAssertTrue(result.persisted)
        return store
    }

    private func page(_ store: SyncStore) async -> [PendingEpisodeWorkSnapshot] {
        guard let cursor = await store.capturePendingEpisodeWorkCursor(owner: owner) else { return [] }
        var result: [PendingEpisodeWorkSnapshot] = []
        for feedURL in cursor.feedURLs {
            for number in 0..<cursor.pageCount(feedURL: feedURL, limit: 100) {
                let ids = cursor.pageIDs(feedURL: feedURL, page: number, limit: 100)
                guard let values = await store.pendingEpisodeWork(owner: owner, episodeIDs: ids) else { return [] }
                result.append(contentsOf: values)
            }
        }
        return result.sorted { ($0.feedItemIndex ?? 0) < ($1.feedItemIndex ?? 0) }
    }

    private func assignment(_ members: [PendingEpisodeWorkSnapshot], requestID: UUID = UUID(),
                            feedURL: String? = nil) -> NotificationEnvelopeAssignment {
        let ordered = members.sorted { ($0.feedItemIndex ?? 0) < ($1.feedItemIndex ?? 0) }
        let first = ordered[0]
        let envelope = FrozenEpisodeNotification(requestID: requestID, memberEventIDs: ordered.map(\.eventID),
            podcastURL: feedURL ?? first.feedURL,
            title: first.podcastTitle,
            body: ordered.count == 1 ? first.episodeTitle : NewEpisodeNotificationCopy.count(ordered.count),
            categoryIdentifier: NewEpisodeNotificationService.categoryIdentifier)
        return NotificationEnvelopeAssignment(envelope: envelope, members: ordered)
    }

    func test_prepareFreezesExactMembersAndLaterDiscoveryCannotExpandEnvelope() async throws {
        let store = await apply(["old-a", "old-b", "old-c"])
        let captured = await page(store)
        let members = Array(captured.prefix(2))
        let frozen = assignment(members)

        let prepared = await store.prepareNotificationEnvelope(frozen)
        XCTAssertTrue(prepared)
        // Leaving the RSS window does not revoke an already-earned alert.
        _ = await apply(["arrived-later"])

        let refreshed = await page(SyncStore(container: container))
        for member in members {
            let current = try XCTUnwrap(refreshed.first { $0.eventID == member.eventID })
            XCTAssertEqual(current.work.notificationEnvelope, frozen.envelope)
            XCTAssertTrue(current.isStale)
        }
        let arrival = try XCTUnwrap(refreshed.first { $0.episodeGUID == "arrived-later" })
        XCTAssertNil(arrival.work.notificationEnvelope)
        XCTAssertEqual(frozen.envelope.memberEventIDs, members.map(\.eventID))
        let validates = await store.validateNotificationEnvelope(frozen.envelope, members: members)
        XCTAssertTrue(validates)

        // Later metadata edits must not rewrite the content of a request that may have been sent.
        let editor = ModelContext(container)
        let podcast = try XCTUnwrap(editor.fetch(FetchDescriptor<Podcast>()).first)
        podcast.title = "Renamed Show"
        XCTAssertTrue(editor.safeSave())
        let afterRename = await page(SyncStore(container: container))
        let renamedMembers = members.compactMap { member in
            afterRename.first { $0.eventID == member.eventID }
        }
        XCTAssertEqual(renamedMembers.map(\.podcastTitle), ["Renamed Show", "Renamed Show"])
        XCTAssertTrue(renamedMembers.allSatisfy { $0.work.notificationEnvelope == frozen.envelope })
        let validatesAfterRename = await store.validateNotificationEnvelope(frozen.envelope, members: renamedMembers)
        XCTAssertTrue(validatesAfterRename, "replay keeps the saved title and body even after RSS metadata changes")
    }

    func test_replaceAcceptsExactSurvivorSubsetAfterDeleteAndFeedMoveWithNewRequestID() async throws {
        let store = await apply(["move-a", "move-b"])
        let originalMembers = await page(store)
        let original = assignment(originalMembers)
        let prepared = await store.prepareNotificationEnvelope(original)
        XCTAssertTrue(prepared)

        let writer = container.mainContext
        let rows = try writer.fetch(FetchDescriptor<Episode>())
        writer.delete(try XCTUnwrap(rows.first { $0.guid == "move-b" }))
        let podcast = try XCTUnwrap(try writer.fetch(FetchDescriptor<Podcast>()).first)
        podcast.url = "https://notifications.example.test/migrated.xml"
        XCTAssertTrue(writer.safeSave())

        let movedRows = await page(SyncStore(container: container))
        XCTAssertEqual(movedRows.count, 1)
        let replacement = assignment(movedRows, feedURL: "https://notifications.example.test/migrated.xml")
        XCTAssertNotEqual(replacement.envelope.requestID, original.envelope.requestID)
        let replaced = await store.replaceNotificationEnvelopes(old: original.envelope,
            replacements: [replacement], suppressed: [])
        XCTAssertTrue(replaced)

        let final = await page(SyncStore(container: container))
        let survivor = try XCTUnwrap(final.first)
        XCTAssertEqual(survivor.work.notificationEnvelope, replacement.envelope)
        XCTAssertEqual(survivor.feedURL, replacement.envelope.podcastURL)
        let removedEvent = try XCTUnwrap(originalMembers.first { $0.episodeGUID == "move-b" }).eventID
        XCTAssertFalse(replacement.envelope.memberEventIDs.contains(removedEvent))
    }

    func test_prepareRejectsPolicyFlipAndCurrentContentMismatch() async throws {
        let store = await apply(["policy-flip"])
        let rows = await page(store)
        let staleAssignment = assignment(Array(rows.prefix(1)))

        let podcast = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<Podcast>()).first)
        var settings = podcast.effectiveSettings
        settings.notificationsEnabled = false
        podcast.effectiveSettings = settings
        XCTAssertTrue(container.mainContext.safeSave())

        let prepared = await store.prepareNotificationEnvelope(staleAssignment)
        XCTAssertFalse(prepared)
        let reread = await page(SyncStore(container: container))
        let row = try XCTUnwrap(reread.first { $0.eventID == staleAssignment.members[0].eventID })
        XCTAssertEqual(row.work.notification, .pending)
        XCTAssertNil(row.work.notificationEnvelope)
    }

    func test_notificationAckRequiresExactEnvelopeAndPreservesOtherActions() async throws {
        let store = await apply(["ack-me"])
        let firstRows = await page(store)
        let snapshot = try XCTUnwrap(firstRows.first)
        let frozen = assignment([snapshot])
        let prepared = await store.prepareNotificationEnvelope(frozen)
        XCTAssertTrue(prepared)

        func acknowledgement(requestID: UUID) -> EpisodeWorkAcknowledgement {
            EpisodeWorkAcknowledgement(episodeID: snapshot.episodeID, eventID: snapshot.eventID,
                ownerKey: snapshot.ownerKey, feedURL: snapshot.feedURL, episodeGUID: snapshot.episodeGUID,
                audioURL: snapshot.sourceAudioURL, queue: nil, download: nil,
                notification: .accepted, notificationEnvelopeID: requestID)
        }
        let wrongAck = await store.acknowledgeEpisodeWork([acknowledgement(requestID: UUID())])
        XCTAssertTrue(wrongAck)
        var currentRows = await page(SyncStore(container: container))
        var current = try XCTUnwrap(currentRows.first)
        XCTAssertEqual(current.work.notification, .pending, "foreign request evidence cannot ack this event")
        XCTAssertEqual(current.work.notificationEnvelope, frozen.envelope)

        let rightAck = await store.acknowledgeEpisodeWork([acknowledgement(requestID: frozen.envelope.requestID)])
        XCTAssertTrue(rightAck)
        currentRows = await page(SyncStore(container: container))
        current = try XCTUnwrap(currentRows.first)
        XCTAssertEqual(current.work.notification, .accepted)
        XCTAssertNil(current.work.notificationEnvelope)
        XCTAssertEqual(current.work.queue, .pending)
        XCTAssertEqual(current.work.download, .pending)
    }
}
