import XCTest
import SwiftData
import os
@testable import YourPods

@MainActor
final class QueueSnapshotStoreTests: XCTestCase {
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("queue-v1.json") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("QueueSnapshots-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    private func item(_ id: String) -> QueueItem {
        QueueItem(id: id, title: id, podcastTitle: "Snapshot podcast", audioUrl: "https://cdn.example.test/\(id).mp3",
                  artworkUrl: "https://cdn.example.test/art.jpg", durationSeconds: 900, positionSeconds: 123,
                  podcastUrl: "https://example.test/feed.xml", pubDate: Date(timeIntervalSince1970: 100))
    }

    private func snapshot(_ revision: UInt64 = 1, queue: [String] = ["next-a", "next-b"], current: String? = "current") -> QueueSnapshot {
        QueueSnapshot(revision: revision, queue: queue.map(item), currentItem: current.map(item), position: 321.5,
                      playbackEventTime: Date(timeIntervalSince1970: 1_700_000_000), heardSinceStart: 45,
                      leftByNext: ["next-b"])
    }

    func test_receiptCarriesExactFeedGUIDAudioAndKeepsLegacyGUIDEvents() async throws {
        var value = snapshot(12)
        let legacy = UUID()
        let first = QueueDiscoveryEventReceipt(feedURL: "https://one.example.test/feed", episodeGUID: "shared",
                                               audioURL: "https://cdn.example.test/one.mp3", eventID: UUID())
        let otherFeed = QueueDiscoveryEventReceipt(feedURL: "https://two.example.test/feed", episodeGUID: "shared",
                                                   audioURL: "https://cdn.example.test/two.mp3", eventID: UUID())
        let changedAudio = QueueDiscoveryEventReceipt(feedURL: first.feedURL, episodeGUID: first.episodeGUID,
                                                      audioURL: "https://cdn.example.test/replacement.mp3", eventID: UUID())
        value.queue = [
            QueueItem(id: first.episodeGUID, title: "First", podcastTitle: "One", audioUrl: first.audioURL,
                artworkUrl: nil, durationSeconds: 900, podcastUrl: first.feedURL, pubDate: nil),
            QueueItem(id: otherFeed.episodeGUID, title: "Other", podcastTitle: "Two", audioUrl: otherFeed.audioURL,
                artworkUrl: nil, durationSeconds: 900, podcastUrl: otherFeed.feedURL, pubDate: nil),
            QueueItem(id: changedAudio.episodeGUID, title: "Replacement", podcastTitle: "One", audioUrl: changedAudio.audioURL,
                artworkUrl: nil, durationSeconds: 900, podcastUrl: changedAudio.feedURL, pubDate: nil)
        ]
        value.discoveryEvents = ["legacy-guid": legacy, first.snapshotKey: first.eventID,
                                 otherFeed.snapshotKey: otherFeed.eventID, changedAudio.snapshotKey: changedAudio.eventID]

        let receipt = try await QueueSnapshotStore(fileURL: file).write(value)
        XCTAssertEqual(receipt.includedDiscoveryEventIDs, [legacy, first.eventID, otherFeed.eventID, changedAudio.eventID])
        XCTAssertEqual(receipt.includedDiscoveryEvents, [first, otherFeed, changedAudio],
                       "source proof distinguishes same GUID across feeds and changed audio at one feed")
        let reloaded = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(reloaded, value, "version-1 snapshots keep their shape while exact source keys are added")
    }

    func test_sameGUIDDifferentFeedNeverReceivesFalseExactQueueReceipt() async throws {
        let defaultsName = "QueueDiscoverySources-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        try await audio.awaitQueueRestoration()
        let existing = QueueItem(id: "shared", title: "Existing", podcastTitle: "One",
            audioUrl: "https://cdn.example.test/one.mp3", artworkUrl: nil, durationSeconds: 900,
            podcastUrl: "https://one.example.test/feed", pubDate: nil)
        let requested = QueueDiscoveryEventReceipt(feedURL: "https://two.example.test/feed", episodeGUID: "shared",
            audioURL: "https://cdn.example.test/two.mp3", eventID: UUID())
        audio.appendToQueue([existing])
        audio.appendToQueue([QueueItem(id: "shared", title: "Requested", podcastTitle: "Two",
            audioUrl: requested.audioURL, artworkUrl: nil, durationSeconds: 900,
            podcastUrl: requested.feedURL, pubDate: nil)])
        XCTAssertEqual(audio.queue.map(\.podcastUrl), [existing.podcastUrl],
                       "the legacy queue identity rule is left unchanged")
        XCTAssertThrowsError(try audio.recordDiscoveryEvents([requested]),
                             "same GUID from another feed cannot satisfy an exact receipt")
        let receipt = try await audio.flushQueuePersistence()
        XCTAssertFalse(receipt.includedDiscoveryEvents.contains(requested))
    }

    func test_alreadyTaggedExactCurrentItemKeepsReceiptWithoutMintingCurrentTag() async throws {
        let suite = "QueueCurrentDiscoveryReceipt-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let event = QueueDiscoveryEventReceipt(feedURL: "https://current.example.test/feed",
            episodeGUID: "current", audioURL: "https://cdn.example.test/current.mp3", eventID: UUID())
        var initial = snapshot(queue: [], current: nil)
        initial.currentItem = QueueItem(id: event.episodeGUID, title: "Current", podcastTitle: "Show",
            audioUrl: event.audioURL, artworkUrl: nil, durationSeconds: 900, podcastUrl: event.feedURL, pubDate: nil)
        initial.discoveryEvents = [event.snapshotKey: event.eventID]
        _ = try await QueueSnapshotStore(fileURL: file).write(initial)
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        try await audio.awaitQueueRestoration()
        try audio.recordDiscoveryEvents([event])
        let receipt = try await audio.flushQueuePersistence()
        XCTAssertTrue(receipt.includedDiscoveryEvents.contains(event),
                      "a current episode may prove only the exact queue event tag it already carried")
        let untagged = QueueDiscoveryEventReceipt(feedURL: event.feedURL, episodeGUID: event.episodeGUID,
            audioURL: event.audioURL, eventID: UUID())
        XCTAssertThrowsError(try audio.recordDiscoveryEvents([untagged]),
                             "current playback cannot receive a new automatic queue tag")
        let loaded = try await QueueSnapshotStore(fileURL: file).load()
        let saved = try XCTUnwrap(loaded)
        XCTAssertEqual(saved.discoveryEvents, [event.snapshotKey: event.eventID])
    }

    func test_explicitQueueRemovalRequiresDurableSuppressionBeforeRemovingExactSource() async throws {
        for permit in [false, true] {
            let suite = "QueueDiscoveryRemoval-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            let feed = "https://remove.example.test/feed"
            let otherFeed = "https://other-remove.example.test/feed"
            for url in [feed, otherFeed] { context.insert(Podcast(url: url, title: url)) }
            try context.save()
            let health = OSAllocatedUnfairLock(initialState: permit)
            let gate = SnapshotTestGate()
            let manager = PodcastManager(modelContext: context, storeURLProvider: { nil },
                storeHealthCheck: { health.withLock { $0 } }, discoverySuppressionWillCommit: { await gate.park() })
            let settings = SettingsManager(defaults: defaults)
            manager.settingsManager = settings
            let owner = try XCTUnwrap(manager.discoveryOwnerKey)
            let seed = SyncStore(container: container)
            var podcast = ParsedPodcast(); podcast.title = "Discovery"
            var episode = ParsedEpisode(); episode.guid = "shared"; episode.title = "Shared"
            episode.audioUrl = "https://remove.example.test/shared.mp3"
            let applied = await seed.applyFeedResults([feed, otherFeed].map {
                FeedFetchResult(url: $0, authHeader: nil, parsed: podcast, episodes: [episode])
            }, discoveryOwner: owner)
            XCTAssertTrue(applied.persisted)
            let original = await seed.pendingEpisodeWork(owner: owner, limit: 100)
            let target = try XCTUnwrap(original.first { $0.feedURL == feed })
            let neighbor = try XCTUnwrap(original.first { $0.feedURL == otherFeed })
            let heldEpisodes = try context.fetch(FetchDescriptor<Episode>())
            let selected = try XCTUnwrap(heldEpisodes.first { $0.persistentModelID == target.episodeID })
            let other = try XCTUnwrap(heldEpisodes.first { $0.persistentModelID == neighbor.episodeID })
            let row = try XCTUnwrap(QueueItem.from(episode: selected))
            let twin = try XCTUnwrap(QueueItem.from(episode: other))
            let targetFile = directory.appendingPathComponent("remove-\(permit).json")
            var before = snapshot(current: "prior")
            before.queue = [row, twin]
            _ = try await QueueSnapshotStore(fileURL: targetFile).write(before)
            let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: targetFile))
            try await audio.awaitQueueRestoration()
            let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
            player.podcastManager = manager
            manager.playerManager = player
            XCTAssertEqual(audio.queue.map(\.podcastUrl), [feed, otherFeed], "fixture starts with both exact sources")
            let priorCurrent = audio.currentItem

            let removal = player.removeFromQueue(row)
            if permit {
                let entered = await waitForGate(gate)
                XCTAssertTrue(entered, "healthy removal must enter the actual guarded commit")
                XCTAssertEqual(audio.queue.map(\.podcastUrl), [feed, otherFeed])
                let pending = await seed.pendingEpisodeWork(owner: owner, limit: 100)
                XCTAssertEqual(Set(pending.map(\.eventID)), Set(original.map(\.eventID)))
                XCTAssertTrue(pending.allSatisfy { $0.work.queue == .pending && $0.work.download == .pending })
            }
            await gate.release()
            let removed = await removal.value
            XCTAssertEqual(removed, permit)
            let expectedFeeds = permit ? [otherFeed] : [feed, otherFeed]
            XCTAssertEqual(audio.queue.map(\.podcastUrl), expectedFeeds)
            XCTAssertEqual(audio.currentItem?.id, priorCurrent?.id)
            XCTAssertEqual(audio.currentItem?.podcastUrl, priorCurrent?.podcastUrl)
            _ = try await audio.flushQueuePersistence()
            let saved = try await QueueSnapshotStore(fileURL: targetFile).load()
            XCTAssertEqual(saved?.queue.map(\.podcastUrl), expectedFeeds)
            XCTAssertEqual(saved?.position, before.position)
            let after = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
            let exact = try XCTUnwrap(after.first { $0.eventID == target.eventID })
            XCTAssertEqual(exact.work.queue, permit ? .suppressed : .pending)
            XCTAssertEqual(exact.work.download, permit ? .suppressed : .pending)
            XCTAssertEqual(exact.work.notification, .pending)
            XCTAssertEqual(after.first { $0.eventID == neighbor.eventID }, neighbor)
        }
    }

    func test_currentRemovalAndClearsAuthorizeExactlyTheWholeBatchBeforePublishing() async throws {
        enum Action: String, CaseIterable { case current, upNext, all }
        for action in Action.allCases {
            for permit in [false, true] {
                let label = "\(action.rawValue)-\(permit)"
                let suite = "DiscoveryBatchRemoval-\(UUID())"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let container = try ModelContainer(for: Podcast.self, Episode.self,
                    configurations: ModelConfiguration(isStoredInMemoryOnly: true))
                let context = container.mainContext
                context.autosaveEnabled = false
                let feed = "https://batch-removal.example.test/feed"
                context.insert(Podcast(url: feed, title: "Batch"))
                try context.save()
                let gate = SnapshotTestGate()
                let manager = PodcastManager(modelContext: context, storeURLProvider: { nil },
                    storeHealthCheck: { permit }, discoverySuppressionWillCommit: { await gate.park() })
                let settings = SettingsManager(defaults: defaults)
                manager.settingsManager = settings
                let owner = try XCTUnwrap(manager.discoveryOwnerKey)
                let seed = SyncStore(container: container)
                let guids = ["current", "first", "second", "outside"]
                var podcast = ParsedPodcast(); podcast.title = "Batch"
                let episodes = guids.map { guid in
                    var episode = ParsedEpisode(); episode.guid = guid; episode.title = guid
                    episode.audioUrl = "https://batch-removal.example.test/\(guid).mp3"
                    return episode
                }
                let applied = await seed.applyFeedResults([FeedFetchResult(url: feed, authHeader: nil,
                    parsed: podcast, episodes: episodes)], discoveryOwner: owner)
                XCTAssertTrue(applied.persisted, label)
                let originals = await seed.pendingEpisodeWork(owner: owner, limit: 100)
                XCTAssertEqual(originals.count, guids.count, label)
                let items = try context.fetch(FetchDescriptor<Episode>()).compactMap { QueueItem.from(episode: $0) }
                func row(_ guid: String) throws -> QueueItem { try XCTUnwrap(items.first { $0.id == guid }) }
                let targetFile = directory.appendingPathComponent("batch-removal-\(label).json")
                var before = snapshot(current: nil)
                before.currentItem = try row("current")
                before.queue = try [row("first"), row("second")]
                _ = try await QueueSnapshotStore(fileURL: targetFile).write(before)
                let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: targetFile))
                try await audio.awaitQueueRestoration()
                let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
                player.settingsManager = settings
                player.podcastManager = manager
                manager.playerManager = player
                let mutation: Task<Bool, Never>
                switch action {
                case .current: mutation = player.removeCurrentEpisodeFromQueue()
                case .upNext: mutation = player.clearUpNext()
                case .all: mutation = player.clearAllQueue()
                }
                if permit {
                    let entered = await waitForGate(gate)
                    XCTAssertTrue(entered, "\(label): actual suppression must precede mutation")
                    XCTAssertEqual(audio.queue.map(\.id), ["first", "second"], label)
                    XCTAssertEqual(audio.currentItem?.id, "current", label)
                }
                await gate.release()
                let appliedAction = await mutation.value
                XCTAssertEqual(appliedAction, permit, label)
                let clearsCurrent = permit && action != .upNext
                let clearsQueue = permit && action != .current
                let expectedQueue = clearsQueue ? [] : ["first", "second"]
                let expectedCurrent: String? = clearsCurrent ? nil : "current"
                XCTAssertEqual(audio.queue.map(\.id), expectedQueue, label)
                XCTAssertEqual(audio.currentItem?.id, expectedCurrent, label)
                _ = try await audio.flushQueuePersistence()
                let saved = try await QueueSnapshotStore(fileURL: targetFile).load()
                XCTAssertEqual(saved?.queue.map(\.id), expectedQueue, label)
                XCTAssertEqual(saved?.currentItem?.id, expectedCurrent, label)
                let work = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
                for original in originals {
                    let snapshot = try XCTUnwrap(work.first { $0.eventID == original.eventID })
                    let suppress = (clearsCurrent && snapshot.episodeGUID == "current") ||
                        (clearsQueue && ["first", "second"].contains(snapshot.episodeGUID))
                    XCTAssertEqual(snapshot.work.queue, suppress ? .suppressed : .pending, label)
                    XCTAssertEqual(snapshot.work.download, suppress ? .suppressed : .pending, label)
                    XCTAssertEqual(snapshot.work.notification, .pending, label)
                }
            }
        }
    }

    func test_explicitQueueItem_requiresExactSuppressionAndCanPlayAnOrphanSource() async throws {
        enum Mode: String, CaseIterable { case refused, matching, orphan }
        for mode in Mode.allCases {
            let suite = "ExplicitQueueItem-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            let feed = "https://queue-item.example.test/feed"
            context.insert(Podcast(url: feed, title: "Show"))
            try context.save()
            let gate = SnapshotTestGate()
            let manager = PodcastManager(modelContext: context, storeURLProvider: { nil },
                storeHealthCheck: { mode != .refused }, discoverySuppressionWillCommit: { await gate.park() })
            let settings = SettingsManager(defaults: defaults)
            manager.settingsManager = settings
            let owner = try XCTUnwrap(manager.discoveryOwnerKey)
            let seed = SyncStore(container: container)
            var parsed = ParsedPodcast(); parsed.title = "Show"
            var row = ParsedEpisode(); row.title = "Episode"; row.guid = "shared"
            row.audioUrl = "https://queue-item.example.test/episode.mp3"
            let applied = await seed.applyFeedResults([FeedFetchResult(url: feed, authHeader: nil,
                parsed: parsed, episodes: [row])], discoveryOwner: owner)
            XCTAssertTrue(applied.persisted)
            let work = await seed.pendingEpisodeWork(owner: owner, limit: 100)
            let event = try XCTUnwrap(work.first)
            let selected = QueueItem(id: row.guid, title: row.title, podcastTitle: "Show",
                audioUrl: try XCTUnwrap(row.audioUrl), artworkUrl: nil, durationSeconds: 900,
                podcastUrl: mode == .orphan ? "https://orphan.example.test/feed" : feed, pubDate: nil)
            let file = directory.appendingPathComponent("queue-item-\(mode.rawValue).json")
            _ = try await QueueSnapshotStore(fileURL: file).write(snapshot(current: "prior"))
            let resolver = SnapshotInvalidPlaybackResolver()
            let audio = AudioManager(urlResolver: resolver, sessionActivator: SnapshotNoopAudioSession(),
                queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: file))
            try await audio.awaitQueueRestoration()
            let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
            player.podcastManager = manager
            let playback = try XCTUnwrap(player.playExplicitQueueItem(selected))
            if mode != .refused {
                let entered = await waitForGate(gate)
                XCTAssertTrue(entered, "live and orphan addresses need an exact store decision")
                XCTAssertEqual(audio.currentItem?.id, "prior")
                let reads = await resolver.reads
                XCTAssertEqual(reads, 0)
            }
            await gate.release()
            let loaded = await playback.value
            XCTAssertFalse(loaded, "the deliberately invalid resolver cannot report a successful load")
            let reads = await resolver.reads
            XCTAssertEqual(reads, mode == .refused ? 0 : 1, mode.rawValue)
            XCTAssertEqual(audio.currentItem?.id, mode == .refused ? "prior" : selected.id, mode.rawValue)
            if mode != .refused { XCTAssertEqual(audio.currentItem?.podcastUrl, selected.podcastUrl) }
            let after = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
            let current = try XCTUnwrap(after.first { $0.eventID == event.eventID })
            XCTAssertEqual(current.work.queue, mode == .matching ? .suppressed : .pending, mode.rawValue)
            XCTAssertEqual(current.work.download, mode == .matching ? .suppressed : .pending, mode.rawValue)
            XCTAssertEqual(current.work.notification, .pending)
        }
    }

    func test_receiptMeansCompleteSnapshotCanBeReloadedByFreshStore() async throws {
        var original = snapshot(7)
        let event = UUID()
        original.discoveryEvents = ["next-a": event]
        let store = QueueSnapshotStore(fileURL: file)
        let receipt = try await store.write(original)
        XCTAssertEqual(receipt.revision, 7)
        XCTAssertEqual(receipt.includedDiscoveryEventIDs, [event])
        let reloaded = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(reloaded, original, "receipt must follow a real atomic file commit, not an enqueued task")
    }

    func test_legacyMigrationPreservesEveryField_andFreshFileOverridesLaterLegacyValues() async throws {
        let original = snapshot()
        let legacy = QueueLegacyState(queueData: try JSONEncoder().encode(original.queue),
                                      currentItemData: try JSONEncoder().encode(original.currentItem),
                                      position: original.position, playbackEventTime: original.playbackEventTime,
                                      heardItemID: original.currentItem?.id, heardSeconds: original.heardSinceStart,
                                      leftByNext: original.leftByNext)
        let migrated = try await QueueSnapshotStore(fileURL: file, legacy: legacy).load()
        let restored = try XCTUnwrap(migrated)
        XCTAssertEqual(restored.queue, original.queue)
        XCTAssertEqual(restored.currentItem, original.currentItem)
        XCTAssertEqual(restored.position, original.position)
        XCTAssertEqual(restored.playbackEventTime, original.playbackEventTime)
        XCTAssertEqual(restored.heardSinceStart, original.heardSinceStart)
        XCTAssertEqual(restored.leftByNext, original.leftByNext)
        let staleLegacy = QueueLegacyState(queueData: try JSONEncoder().encode([item("stale")]))
        let reopened = try await QueueSnapshotStore(fileURL: file, legacy: staleLegacy).load()
        XCTAssertEqual(reopened, restored, "once migrated the defaults mirror is never a competing restore authority")
    }

    func test_failedAndPartialStagingWritesKeepLastCommittedSnapshot() async throws {
        let original = snapshot()
        _ = try await QueueSnapshotStore(fileURL: file).write(original)
        let previousBytes = try XCTUnwrap(try? Data(contentsOf: file), "precondition: first receipt committed its file")
        for partial in [false, true] {
            let broken = QueueSnapshotStore(fileURL: file, writeStaged: { data, stagedURL in
                if partial { try data.prefix(16).write(to: stagedURL) }
                throw SnapshotTestError.diskFull
            })
            do {
                _ = try await broken.write(snapshot(2, queue: ["replacement"]))
                XCTFail("a failed staging write must not produce a receipt")
            } catch { }
            XCTAssertEqual(try Data(contentsOf: file), previousBytes)
            let reloaded = try await QueueSnapshotStore(fileURL: file).load()
            XCTAssertEqual(reloaded, original)
        }
    }

    func test_anOlderParkedCommitCannotReplaceNewerRemoveClearOrCurrentItemChanges() async throws {
        let variants: [QueueSnapshot] = [
            snapshot(3, queue: ["next-b"]), snapshot(3, queue: []), snapshot(3, current: "user-selected")
        ]
        for (index, latest) in variants.enumerated() {
            let target = directory.appendingPathComponent("order-\(index).json")
            _ = try await QueueSnapshotStore(fileURL: target).write(snapshot())
            let gate = SnapshotTestGate()
            let store = QueueSnapshotStore(fileURL: target, beforeCommit: { value in
                if value.revision == 2 { await gate.park() }
            })
            let old = Task { try await store.write(self.snapshot(2)) }
            let parked = await waitForGate(gate)
            XCTAssertTrue(parked, "the real writer must reach the injected pre-commit boundary")
            guard parked else {
                await gate.release()
                old.cancel()
                _ = try? await old.value
                return
            }
            let newerFinished = expectation(description: "newer commit finishes while old commit is parked")
            var newerDidFinish = false
            let newer = Task { @MainActor in
                defer { newerDidFinish = true; newerFinished.fulfill() }
                return try await store.write(latest)
            }
            await fulfillment(of: [newerFinished], timeout: 5)
            guard newerDidFinish else {
                await gate.release()
                newer.cancel()
                old.cancel()
                _ = try? await newer.value
                _ = try? await old.value
                return
            }
            do {
                let newerReceipt = try await newer.value
                XCTAssertEqual(newerReceipt.revision, latest.revision,
                               "the newer write must commit before the older parked write is released")
                let committed = try await QueueSnapshotStore(fileURL: target).load()
                XCTAssertEqual(committed, latest, "the newer receipt must describe durable bytes before release")
                await gate.release()
                _ = try await old.value
            } catch {
                await gate.release()
                old.cancel()
                _ = try? await old.value
                throw error
            }
            let reloaded = try await QueueSnapshotStore(fileURL: target).load()
            XCTAssertEqual(reloaded, latest, "a stale snapshot must not resurrect removed rows or old playback")
        }
    }

    func test_corruptAuthoritativeFileIsPreserved_withoutLegacyFallback() async throws {
        let corrupt = Data("{incomplete queue snapshot".utf8)
        try corrupt.write(to: file)
        let legacy = QueueLegacyState(queueData: try JSONEncoder().encode([item("stale-legacy")]))
        do {
            _ = try await QueueSnapshotStore(fileURL: file, legacy: legacy).load()
            XCTFail("a corrupt authoritative file must surface recoverable failure rather than revive defaults")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func test_unsupportedAuthoritativeVersionIsPreserved_onLoadAndWrite() async throws {
        var future = snapshot(100)
        future.version = 2
        let bytes = try JSONEncoder().encode(future)
        try bytes.write(to: file)
        let legacy = QueueLegacyState(queueData: try JSONEncoder().encode([item("stale-legacy")]))
        let store = QueueSnapshotStore(fileURL: file, legacy: legacy)
        do { _ = try await store.load(); XCTFail("unsupported authoritative version must fail instead of reviving legacy state") } catch { }
        do { _ = try await store.write(snapshot(101)); XCTFail("an unsupported file cannot be overwritten by an older reader") } catch { }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let emptyTarget = directory.appendingPathComponent("unsupported-write.json")
        do { _ = try await QueueSnapshotStore(fileURL: emptyTarget).write(future); XCTFail("writer accepts version 1 only") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: emptyTarget.path))
    }

    func test_migrationFailureLeavesLegacyValuesAvailableForRetry() async throws {
        let queueData = try JSONEncoder().encode([item("legacy")])
        let legacy = QueueLegacyState(queueData: queueData)
        let failed = QueueSnapshotStore(fileURL: file, legacy: legacy, writeStaged: { _, _ in throw SnapshotTestError.diskFull })
        do { _ = try await failed.load(); XCTFail("failed migration cannot report ready") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(legacy.queueData, queueData)
        let retry = try await QueueSnapshotStore(fileURL: file, legacy: legacy).load()
        XCTAssertEqual(retry?.queue.map(\.id), ["legacy"])
    }

    func test_readOnlyHostedBootstrapNeverCreatesMigrationOrMirrorFiles() async throws {
        let legacy = QueueLegacyState(queueData: try JSONEncoder().encode([item("hosted")]))
        let store = QueueSnapshotStore(fileURL: file, legacy: legacy, readOnly: true)
        let loaded = try await store.load()
        XCTAssertEqual(loaded?.queue.map(\.id), ["hosted"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "hosted Mac launch must not create a writer")
        do { _ = try await store.write(snapshot()); XCTFail("read-only host cannot accept persistence") } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_snapshotRetainsQueueMetadata_butOmitsRuntimeCredentialsAndLocalPaths() async throws {
        var privateItem = item("private")
        privateItem.authHeaders = ["Authorization": "Basic do-not-persist-this-secret"]
        privateItem.localFileUrl = directory.appendingPathComponent("private-audio.mp3")
        privateItem.chaptersJSON = "[{\"startTime\":0,\"title\":\"Chapter\"}]"
        privateItem.transcriptUrl = "https://example.test/transcript.vtt"
        privateItem.episodeDescription = "Notes survive the snapshot"
        var value = snapshot()
        value.queue = [privateItem]
        _ = try await QueueSnapshotStore(fileURL: file).write(value)
        let data = try XCTUnwrap(try? Data(contentsOf: file))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("do-not-persist-this-secret"))
        XCTAssertFalse(text.contains("private-audio.mp3"))
        let restored = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(restored?.queue.first?.chaptersJSON, privateItem.chaptersJSON)
        XCTAssertEqual(restored?.queue.first?.transcriptUrl, privateItem.transcriptUrl)
        XCTAssertEqual(restored?.queue.first?.episodeDescription, privateItem.episodeDescription)
        XCTAssertNil(restored?.queue.first?.authHeaders)
        XCTAssertNil(restored?.queue.first?.localFileUrl)
    }

    func test_cancelledWriteProducesNoReceiptOrReplacement() async throws {
        let original = snapshot()
        _ = try await QueueSnapshotStore(fileURL: file).write(original)
        let gate = SnapshotTestGate()
        let store = QueueSnapshotStore(fileURL: file, beforeCommit: { _ in await gate.park() })
        let writing = Task { try await store.write(self.snapshot(2)) }
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { writing.cancel(); return }
        writing.cancel()
        await gate.release()
        do { _ = try await writing.value; XCTFail("cancellation before commit must not return acceptance") } catch { }
        let reopened = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(reopened, original)
    }

    func test_coalescedParkedRestoreKeepsPublicationAndRehydrationBehindReadiness() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot())
        let gate = SnapshotTestGate()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let store = QueueSnapshotStore(fileURL: file, beforeLoad: {
            reads.withLock { $0 += 1 }
            await gate.park()
        })
        let suite = "RestoreBootstrap-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        var publications: [[String]] = []
        audio.onQueueChanged = { [weak audio] in publications.append(audio?.queue.map(\.id) ?? []) }
        let first = Task { try await audio.awaitQueueRestoration() }
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { first.cancel(); return }
        let second = Task { try await audio.awaitQueueRestoration() }
        var metadataReads: [String] = []
        audio.rehydrateFeedMetadata { id in
            metadataReads.append(id)
            return FeedMetadataSnapshot(episodeDescription: "Rehydrated notes")
        }
        XCTAssertEqual(audio.queueRestorationState, .loading)
        XCTAssertEqual(publications, [], "cold-start emptiness cannot be published as an actual queue")
        XCTAssertTrue(metadataReads.isEmpty, "metadata rehydration must wait for the stored queue")
        await gate.release()
        try await first.value
        try await second.value
        XCTAssertEqual(reads.withLock { $0 }, 1, "restore callers join one owned load")
        XCTAssertEqual(audio.queueRestorationState, .ready)
        XCTAssertEqual(audio.queue.map(\.id), ["next-a", "next-b"])
        XCTAssertEqual(audio.currentItem?.id, "current")
        XCTAssertEqual(audio.currentItem?.episodeDescription, "Rehydrated notes")
        XCTAssertFalse(audio.isPlaying, "restoration never autoplays")
        XCTAssertFalse(publications.contains([]))
    }

    /// A real listener Play must obtain a guarded suppression receipt before interaction,
    /// relisten, or engine selection. A refused health probe is not proof of no work.
    func test_explicitEpisodePlay_requiresDurableSuppression_beforeInteractionOrSelection() async throws {
        let rows: [(name: String, healthy: Bool, cold: Bool, selectionFirst: Bool, later: String?)] = [
            ("probe-refused", false, false, false, nil),
            ("same-current-refused", false, false, false, nil),
            ("committed", true, false, false, nil),
            ("disk-first", true, true, false, nil),
            ("selection-first", true, true, true, nil),
            ("cold-refused", false, true, false, nil),
            ("newer-pause", true, true, false, "pause"),
            ("newer-stop", true, true, false, "stop"),
            ("newer-play", true, true, false, "play")
        ]
        for row in rows {
            let healthy = row.healthy
            let label = row.name
            let oldSelectionWins = healthy && row.later == nil
            let suppressionGate = SnapshotTestGate()
            let readGate = SnapshotTestGate()
            let health = OSAllocatedUnfairLock(initialState: healthy || row.cold)
            let suppressions = OSAllocatedUnfairLock(initialState: 0)
            let suite = "ExplicitDiscoveryPlay-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let profile = ServerProfile(name: "Local regression")
            defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
            defaults.set(profile.id, forKey: "activeProfileId")
            let originalActive = UserDefaults.standard.object(forKey: "activeProfileId")
            UserDefaults.standard.set(profile.id, forKey: "activeProfileId")
            defer {
                UserDefaults.standard.set(originalActive, forKey: "activeProfileId")
                UserDefaults.standard.removeObject(forKey: "subscriptionUrls_\(profile.id)")
                defaults.removePersistentDomain(forName: suite)
            }
            let container = try ModelContainer(for: Podcast.self, Episode.self,
                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            let feed = "https://explicit-discovery.example.test/feed.xml"
            let otherFeed = "https://other-explicit-discovery.example.test/feed.xml"
            for url in [feed, otherFeed] { context.insert(Podcast(url: url, title: label)) }
            try context.save()
            let owner = EpisodeDiscoveryOwner.key(profile: profile, activeProfileID: profile.id)
            let seed = SyncStore(container: container)
            var parsed = ParsedPodcast()
            parsed.title = label
            var episode = ParsedEpisode()
            episode.guid = "shared-choice"
            episode.title = "Chosen"
            episode.audioUrl = "https://explicit-discovery.example.test/chosen.mp3"
            let applied = await seed.applyFeedResults([feed, otherFeed].map {
                FeedFetchResult(url: $0, authHeader: nil, parsed: parsed, episodes: [episode])
            }, discoveryOwner: owner)
            XCTAssertTrue(applied.persisted)
            let original = await seed.pendingEpisodeWork(owner: owner, limit: 100)
            XCTAssertEqual(original.count, 2)
            let target = try XCTUnwrap(original.first { $0.feedURL == feed })
            let twin = try XCTUnwrap(original.first { $0.feedURL == otherFeed })
            let chosen = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first {
                $0.persistentModelID == target.episodeID
            })
            chosen.isPlayed = true
            chosen.isInteracted = false
            try context.save()
            let manager = PodcastManager(modelContext: context, storeURLProvider: { nil },
                storeHealthCheck: { health.withLock { $0 } }, discoverySuppressionWillCommit: {
                    let first = suppressions.withLock { count in count += 1; return count == 1 }
                    if row.cold && first { await suppressionGate.park() }
                })
            let settings = SettingsManager(defaults: defaults)
            manager.settingsManager = settings
            XCTAssertEqual(manager.discoveryOwnerKey, owner, "fixture and listener must own the same saved binding")
            let targetFile = directory.appendingPathComponent("explicit-\(label).json")
            var prior = snapshot(current: row.name == "same-current-refused" ? chosen.guid : "prior")
            if row.name == "same-current-refused" {
                prior.currentItem = try XCTUnwrap(QueueItem.from(episode: chosen))
                prior.currentItem?.isPlayed = true
            }
            _ = try await QueueSnapshotStore(fileURL: targetFile).write(prior)
            let resolver = SnapshotInvalidPlaybackResolver()
            let audio = AudioManager(urlResolver: resolver, sessionActivator: SnapshotNoopAudioSession(),
                queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: targetFile,
                    beforeLoad: { if row.cold { await readGate.park() } }))
            if !row.cold { try await audio.awaitQueueRestoration() }
            let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
            player.podcastManager = manager
            player.settingsManager = settings
            manager.playerManager = player
            if row.cold {
                let entered = await waitForGate(readGate)
                XCTAssertTrue(entered, label)
            }
            let play = Task { await player.playEpisodeAwaitingLoad(chosen) }
            if row.cold {
                let entered = await waitForGate(suppressionGate)
                XCTAssertTrue(entered, "\(label): actual guarded suppression must enter")
                XCTAssertNil(audio.currentItem, "a reserved choice is not a published current item")
                XCTAssertFalse(chosen.isInteracted)
                XCTAssertTrue(chosen.isPlayed)
                let earlyReads = await resolver.reads
                XCTAssertEqual(earlyReads, 0)
                if !row.selectionFirst {
                    await readGate.release()
                    try await audio.awaitQueueRestoration()
                    XCTAssertEqual(audio.currentItem?.id, "prior", "prior saved state restores while authorization waits")
                    XCTAssertFalse(audio.isPlaying)
                    XCTAssertEqual(audio.currentPosition, prior.position, accuracy: 0.001)
                    XCTAssertEqual(audio.playbackEventTime, prior.playbackEventTime)
                }
                if row.later == "pause" { audio.pause() }
                if row.later == "stop" { audio.stop() }
                if row.later == "play" {
                    let other = try XCTUnwrap(context.fetch(FetchDescriptor<Episode>()).first {
                        $0.persistentModelID == twin.episodeID
                    })
                    _ = await player.playEpisodeAwaitingLoad(other)
                    XCTAssertEqual(audio.currentItem?.podcastUrl, otherFeed)
                }
                if !healthy { health.withLock { $0 = false } }
                await suppressionGate.release()
            }
            let didLoad = await play.value
            XCTAssertFalse(didLoad, "\(label): refused authorization or the deliberately invalid resolver cannot report a load")
            if row.selectionFirst {
                XCTAssertEqual(audio.currentItem?.id, chosen.guid, "confirmed selection commits before the disk read")
                await readGate.release()
                try await audio.awaitQueueRestoration()
            }
            let expectedCurrent: String? = row.later == "stop" ? nil :
                ((oldSelectionWins || row.later == "play") ? chosen.guid : prior.currentItem?.id)
            let reads = await resolver.reads
            XCTAssertEqual(reads, oldSelectionWins || row.later == "play" ? 1 : 0,
                "\(label): only the winning authorized decision may load")
            XCTAssertEqual(audio.currentItem?.id, expectedCurrent, label)
            if row.later == "play" {
                XCTAssertEqual(audio.currentItem?.podcastUrl, otherFeed,
                    "a late old completion cannot replace the same GUID from a newer chosen feed")
            }
            XCTAssertEqual(chosen.isInteracted, oldSelectionWins, "\(label): listener interaction follows current authorization")
            XCTAssertEqual(chosen.isPlayed, !oldSelectionWins, "\(label): relisten follows current authorization")
            if !oldSelectionWins && row.later != "stop" && row.later != "play" {
                XCTAssertEqual(audio.currentPosition, prior.position, accuracy: 0.001)
                XCTAssertEqual(audio.playbackEventTime, prior.playbackEventTime)
            }
            let after = await SyncStore(container: container).pendingEpisodeWork(owner: owner, limit: 100)
            let exact = try XCTUnwrap(after.first { $0.episodeID == target.episodeID })
            XCTAssertEqual(exact.eventID, target.eventID)
            XCTAssertEqual(exact.work.queue, oldSelectionWins ? .suppressed : .pending, label)
            XCTAssertEqual(exact.work.download, oldSelectionWins ? .suppressed : .pending, label)
            XCTAssertEqual(exact.work.notification, .pending, "listener play does not acknowledge notification delivery")
            if row.later == "play" {
                let newer = try XCTUnwrap(after.first { $0.episodeID == twin.episodeID })
                XCTAssertEqual(newer.work.queue, .suppressed)
                XCTAssertEqual(newer.work.download, .suppressed)
            } else {
                XCTAssertEqual(after.first { $0.episodeID == twin.episodeID }, twin,
                    "same GUID in another feed is not this listener action")
            }
            _ = try await audio.flushQueuePersistence()
            let reopened = try await QueueSnapshotStore(fileURL: targetFile).load()
            XCTAssertEqual(reopened?.currentItem?.id, expectedCurrent, label)
            player.cancelInFlightPlaybackSync()
            manager.clearProfileData(profileId: profile.id)
            audio.stop()
            _ = try await audio.flushQueuePersistence()
        }
    }

    func test_reservedListenerSelectionDefersRealReconcile_includingAnEmptyPlayerAndLateRead() async throws {
        for savedCurrent in [false, true] {
            for readInFlight in [false, true] {
                for reserved in [false, true] {
                    let label = "\(savedCurrent)-\(readInFlight)-\(reserved)"
                    let suite = "ReservedReconcile-\(UUID())"
                    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                    defer { defaults.removePersistentDomain(forName: suite) }
                    let target = directory.appendingPathComponent("reconcile-\(label).json")
                    let prior = snapshot(current: savedCurrent ? "prior" : nil)
                    _ = try await QueueSnapshotStore(fileURL: target).write(prior)
                    let resolver = SnapshotInvalidPlaybackResolver()
                    let audio = AudioManager(urlResolver: resolver, sessionActivator: SnapshotNoopAudioSession(),
                        queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: target))
                    try await audio.awaitQueueRestoration()
                    let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
                    let baselines = PlaybackBaselineStore(fileURL: directory.appendingPathComponent("baseline-\(label).json"))
                    player.playbackBaselines = baselines
                    let spy = ReconcileSpy()
                    player.setSyncClient(spy, deviceId: "reserved-reconcile")
                    // The fixture owns the explicit reconcile below; cancel the separately owned
                    // login pull synchronously before it can start, so no hidden second read drives it.
                    player.cancelInFlightPlaybackSync()
                    let state = ProPlaybackState(podcastUrl: "https://remote-reconcile.example.test/feed.xml",
                        episodeUrl: "https://remote-reconcile.example.test/server.mp3", episodeGuid: "server",
                        positionSec: 88, durationSec: 900, title: "Server", podcastTitle: "Remote",
                        artUrl: nil, updatedAt: ISO8601DateFormatter().string(from: Date()),
                        nowPlaying: true, completed: false, hidden: false, version: 7)
                    var reservation: UInt64?
                    if readInFlight {
                        await spy.setCurrentPlaybackResponse(state)
                        await spy.holdCurrentPlayback()
                        let reconcile = Task { await player.reconcileNowPlayingWithServer() }
                        var entered = false
                        for _ in 0..<10000 {
                            if await spy.isHoldingCurrentPlayback { entered = true; break }
                            await Task.yield()
                        }
                        XCTAssertTrue(entered, "the actual client read must park: \(label)")
                        if reserved { reservation = audio.reserveListenerEpisodeSelection() }
                        await spy.releaseCurrentPlayback()
                        await reconcile.value
                    } else {
                        if reserved { reservation = audio.reserveListenerEpisodeSelection() }
                        await player.reconcileNowPlayingWithServer(preFetchedState: state)
                    }
                    let reads = await resolver.reads
                    XCTAssertEqual(reads, reserved ? 0 : 1,
                        "\(label): only an unreserved player may load a server handoff")
                    XCTAssertEqual(audio.currentItem?.id, reserved ? prior.currentItem?.id : "server", label)
                    XCTAssertEqual(audio.currentPosition, reserved ? (savedCurrent ? prior.position : 0) : 88, accuracy: 0.001, label)
                    XCTAssertFalse(audio.isPlaying, "server adoption never starts audio")
                    if reserved {
                        XCTAssertNil(baselines.baseline(for: state.episodeUrl),
                            "a deferred adoption cannot acknowledge agreement with the server row")
                    } else {
                        XCTAssertEqual(baselines.baseline(for: state.episodeUrl)?.syncedVersion, 7,
                            "positive control: this exact public reconcile really adopts and acknowledges")
                    }
                    if let reservation { audio.releaseListenerEpisodeSelection(reservation) }
                    player.cancelInFlightPlaybackSync()
                    audio.stop()
                    _ = try await audio.flushQueuePersistence()
                }
            }
        }
    }

    func test_confirmedCanonicalPlayPreservesOtherFeedWithSameGUID_liveQueuedAndColdRestore() async throws {
        for mode in ["loaded", "queued", "cold-queued"] {
            let suite = "ExactSourceSelection-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let sourceA = QueueItem(id: "shared-source", title: "A", podcastTitle: "A",
                audioUrl: "https://source-a.example.test/audio.mp3", artworkUrl: nil,
                durationSeconds: 900, positionSeconds: 123, podcastUrl: "https://source-a.example.test/feed", pubDate: nil)
            let podcastB = Podcast(url: "https://source-b.example.test/feed", title: "B")
            let chosen = Episode(guid: "shared-source", title: "B", audioUrl: "https://source-b.example.test/audio.mp3",
                durationSeconds: 900, podcast: podcastB)
            var saved = snapshot(queue: ["tail"], current: mode == "loaded" ? nil : "prior")
            if mode == "loaded" { saved.currentItem = sourceA }
            else { saved.queue.insert(sourceA, at: 0) }
            let target = directory.appendingPathComponent("exact-source-\(mode).json")
            _ = try await QueueSnapshotStore(fileURL: target).write(saved)
            let gate = SnapshotTestGate()
            let audio = AudioManager(urlResolver: SnapshotInvalidPlaybackResolver(), sessionActivator: SnapshotNoopAudioSession(),
                queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: target,
                    beforeLoad: { if mode == "cold-queued" { await gate.park() } }))
            if mode != "cold-queued" { try await audio.awaitQueueRestoration() }
            else { let entered = await waitForGate(gate); XCTAssertTrue(entered) }
            let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
            let previousHook = audio.onItemWillChange
            var outgoingSources: [String] = []
            audio.onItemWillChange = { outgoing in
                outgoingSources.append(outgoing.podcastUrl)
                previousHook?(outgoing)
            }
            _ = await player.playEpisodeAwaitingLoad(chosen)
            await gate.release()
            try await audio.awaitQueueRestoration()
            XCTAssertEqual(audio.currentItem?.podcastUrl, podcastB.url)
            XCTAssertEqual(audio.currentItem?.id, sourceA.id)
            let keptA = audio.queue.filter { $0.id == sourceA.id && $0.podcastUrl == sourceA.podcastUrl }
            XCTAssertEqual(keptA.count, 1, "\(mode): another feed's episode is neither consumed nor discarded")
            if mode == "loaded" {
                XCTAssertEqual(outgoingSources, [sourceA.podcastUrl], "a different feed is an outgoing episode, never a reload")
                XCTAssertEqual(keptA.first?.positionSeconds, Int(saved.position), "the leave hook preserves the restored live position")
                XCTAssertEqual(audio.heardSinceStart, 0, "new source does not inherit heard time from another feed")
            }
            XCTAssertFalse(audio.queue.contains { $0.id == chosen.guid && $0.podcastUrl == podcastB.url })
            _ = try await audio.flushQueuePersistence()
            let reopened = try await QueueSnapshotStore(fileURL: target).load()
            XCTAssertEqual(reopened?.queue.filter { $0.id == sourceA.id && $0.podcastUrl == sourceA.podcastUrl }.count, 1)
            player.cancelInFlightPlaybackSync()
            audio.stop()
            _ = try await audio.flushQueuePersistence()
        }
    }

    func test_awaitedCanonicalPlayOwnsItsLoad_whenNewerPlaySelectsTheSameExactEpisode() async throws {
        for superseded in [false, true] {
            let suite = "OwnedCanonicalLoad-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let media = try PlayableAudioFixture(seconds: 120, sampleRate: 8000)
            defer { media.cleanUp() }
            let gate = SnapshotTestGate()
            let resolver = SnapshotFirstResolutionGate(gate: gate, answer: media.url.absoluteString)
            let target = directory.appendingPathComponent("owned-canonical-\(superseded).json")
            _ = try await QueueSnapshotStore(fileURL: target).write(snapshot(queue: [], current: nil))
            let audio = AudioManager(urlResolver: resolver, sessionActivator: SnapshotNoopAudioSession(),
                queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: target))
            try await audio.awaitQueueRestoration()
            let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
            let podcast = Podcast(url: "https://same-target.example.test/feed", title: "Same target")
            let episode = Episode(guid: "same-target", title: "Same target", audioUrl: "https://same-target.example.test/audio.mp3",
                durationSeconds: 120, podcast: podcast)
            let first = Task { await player.playEpisodeAwaitingLoad(episode) }
            let entered = await waitForGate(gate)
            XCTAssertTrue(entered, "the older actual engine load must park in URL resolution")
            if superseded {
                let second = await player.playEpisodeAwaitingLoad(episode)
                XCTAssertTrue(second, "positive control: the newer same-target request establishes real playable audio")
                XCTAssertEqual(audio.currentItem?.id, episode.guid)
            }
            await gate.release()
            let firstResult = await first.value
            XCTAssertEqual(firstResult, !superseded, "a cancelled generation cannot borrow the newer request's matching player state")
            let requests = await resolver.requests
            XCTAssertEqual(requests, superseded ? 2 : 1)
            player.cancelInFlightPlaybackSync()
            audio.stop()
            _ = try await audio.flushQueuePersistence()
        }
    }

    func test_userPlayWhileRestoreIsParkedWinsCurrentItem_andIsExcludedFromRestoredQueue() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot(queue: ["next-a", "chosen", "next-b"]))
        let readGate = SnapshotTestGate()
        let playGate = SnapshotTestGate()
        let store = QueueSnapshotStore(fileURL: file, beforeLoad: { await readGate.park() })
        let suite = "PlayDuringRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(urlResolver: SnapshotPlaybackResolver(gate: playGate),
                                 sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
                                 queueSnapshotStore: store)
        let restoring = Task { try await audio.awaitQueueRestoration() }
        let readParked = await waitForGate(readGate)
        XCTAssertTrue(readParked)
        guard readParked else { restoring.cancel(); return }
        let play = Task { await audio.playEpisode(self.item("chosen"), autoPlay: false) }
        let playParked = await waitForGate(playGate)
        XCTAssertTrue(playParked, "a user Play must proceed independently of the cold queue read")
        guard playParked else {
            play.cancel(); await playGate.release(); await readGate.release(); _ = try? await restoring.value
            return
        }
        XCTAssertEqual(audio.currentItem?.id, "chosen")
        await readGate.release()
        try await restoring.value
        XCTAssertEqual(audio.currentItem?.id, "chosen", "late saved playback cannot replace the listener's new selection")
        XCTAssertEqual(audio.queue.map(\.id), ["next-a", "next-b"])
        play.cancel()
        await playGate.release()
        await play.value
    }

    func test_coldPreservingPlayKeepsSavedCurrentAtItsSavedPosition() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot(queue: ["next-a", "next-b"]))
        let readGate = SnapshotTestGate()
        let playGate = SnapshotTestGate()
        let suite = "PreservingPlayDuringRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(urlResolver: SnapshotPlaybackResolver(gate: playGate),
                                 sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { await readGate.park() }))
        let restoring = Task { try await audio.awaitQueueRestoration() }
        let readParked = await waitForGate(readGate)
        XCTAssertTrue(readParked)
        guard readParked else { restoring.cancel(); return }
        let play = Task { await audio.playEpisode(self.item("chosen"), preserveCurrent: true, autoPlay: false) }
        let playParked = await waitForGate(playGate)
        XCTAssertTrue(playParked)
        guard playParked else {
            play.cancel(); await playGate.release(); await readGate.release(); _ = try? await restoring.value
            return
        }
        await readGate.release()
        try await restoring.value
        XCTAssertEqual(audio.currentItem?.id, "chosen")
        XCTAssertEqual(audio.queue.map(\.id), ["current", "next-a", "next-b"])
        XCTAssertEqual(audio.queue.first?.positionSeconds, 321)
        play.cancel()
        await playGate.release()
        await play.value
    }

    func test_coldPreservingPlayRespectsLaterClearStopAndSelection() async throws {
        for action in ["clear", "stop", "select"] {
            let target = directory.appendingPathComponent("supersede-\(action).json")
            _ = try await QueueSnapshotStore(fileURL: target).write(snapshot())
            let readGate = SnapshotTestGate()
            let playGate = SnapshotTestGate()
            let suite = "PreservingPlaySuperseded-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let audio = AudioManager(urlResolver: SnapshotPlaybackResolver(gate: playGate),
                sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
                queueSnapshotStore: QueueSnapshotStore(fileURL: target, beforeLoad: { await readGate.park() }))
            let restoring = Task { try await audio.awaitQueueRestoration() }
            let readParked = await waitForGate(readGate)
            XCTAssertTrue(readParked, action)
            guard readParked else { restoring.cancel(); continue }
            let first = Task { await audio.playEpisode(self.item("chosen"), preserveCurrent: true, autoPlay: false) }
            let playParked = await waitForGate(playGate)
            XCTAssertTrue(playParked, action)
            guard playParked else {
                first.cancel(); await playGate.release(); await readGate.release(); _ = try? await restoring.value
                continue
            }
            var second: Task<Void, Never>?
            switch action {
            case "clear": audio.clearQueue()
            case "stop": audio.stop()
            default:
                second = Task { await audio.playEpisode(self.item("newer"), autoPlay: false) }
                for _ in 0..<10000 {
                    if audio.currentItem?.id == "newer" { break }
                    await Task.yield()
                }
                XCTAssertEqual(audio.currentItem?.id, "newer")
            }
            await readGate.release()
            try await restoring.value
            XCTAssertEqual(audio.currentItem?.id, action == "stop" ? nil : action == "select" ? "newer" : "chosen", action)
            XCTAssertEqual(audio.queue.map(\.id), action == "clear" ? [] : ["next-a", "next-b"], action)
            first.cancel()
            second?.cancel()
            await playGate.release()
            await first.value
            await second?.value
        }
    }

    func test_clearAllStartedDuringRestoreDoesNotClearANewerPlay() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot(queue: [], current: nil))
        let readGate = SnapshotTestGate()
        let playGate = SnapshotTestGate()
        let suite = "ClearAllDuringRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try ModelContainer(for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let manager = PodcastManager(modelContext: context, storeURLProvider: { nil }, storeHealthCheck: { true })
        let settings = SettingsManager(defaults: defaults)
        manager.settingsManager = settings
        let audio = AudioManager(urlResolver: SnapshotPlaybackResolver(gate: playGate),
                                 sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { await readGate.park() }))
        let player = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
        player.podcastManager = manager
        manager.playerManager = player

        let restoring = Task { try await audio.awaitQueueRestoration() }
        let readParked = await waitForGate(readGate)
        XCTAssertTrue(readParked)
        guard readParked else { restoring.cancel(); return }

        // This action owns the empty selection currently visible while cold restore is parked.
        let clear = player.clearAllQueue()
        let play = Task { await audio.playEpisode(self.item("newer"), autoPlay: false) }
        let playParked = await waitForGate(playGate)
        XCTAssertTrue(playParked, "the newer direct Play must establish its selection while disk restore is pending")
        guard playParked else {
            play.cancel(); await playGate.release(); await readGate.release(); _ = try? await restoring.value
            return
        }
        XCTAssertEqual(audio.currentItem?.id, "newer")

        await readGate.release()
        try await restoring.value
        let cleared = await clear.value
        XCTAssertFalse(cleared, "a superseded request must not acknowledge a clear")
        XCTAssertEqual(audio.currentItem?.id, "newer", "clear-all's entry-time empty selection cannot own a later Play")

        await playGate.release()
        await play.value
        _ = try await audio.flushQueuePersistence()
        let saved = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(saved?.currentItem?.id, "newer")
    }

    func test_deferredNextCannotOverrideLaterPauseOrDirectPlay_afterParkedRestore() async throws {
        let rows: [(name: String, nextCount: Int, laterCommand: String?, current: String, queue: [String], loads: Int)] = [
            ("single Next", 1, nil, "next-a", ["current", "next-b"], 1),
            ("two immediate Next taps coalesce", 2, nil, "next-a", ["current", "next-b"], 1),
            ("later Pause wins", 1, "pause", "current", ["next-a", "next-b"], 0),
            ("later Play wins", 1, "play", "chosen", ["next-a", "next-b"], 1)
        ]
        for (index, row) in rows.enumerated() {
            let target = directory.appendingPathComponent("next-ownership-\(index).json")
            _ = try await QueueSnapshotStore(fileURL: target).write(snapshot())
            let gate = SnapshotTestGate()
            let resolver = SnapshotInvalidPlaybackResolver()
            let suite = "DeferredNextOwner-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let audio = AudioManager(urlResolver: resolver,
                                     sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
                                     queueSnapshotStore: QueueSnapshotStore(fileURL: target, beforeLoad: { await gate.park() }))
            let parked = await waitForGate(gate)
            XCTAssertTrue(parked, row.name)
            guard parked else { await gate.release(); continue }
            let transitions = (0..<row.nextCount).compactMap { _ in audio.skipToNext(intent: .byPosition) }
            if row.laterCommand == "play" {
                await audio.playEpisode(item("chosen"), autoPlay: false)
                XCTAssertEqual(audio.currentItem?.id, "chosen", "the later selection happens before disk restore resumes")
            } else if row.laterCommand == "pause" {
                audio.pause()
            }
            await gate.release()
            try await audio.awaitQueueRestoration()
            for transition in transitions { await transition.value }
            XCTAssertEqual(audio.currentItem?.id, row.current, row.name)
            XCTAssertEqual(audio.queue.map(\.id), row.queue, row.name)
            let loadCount = await resolver.reads
            XCTAssertEqual(loadCount, row.loads, "\(row.name): only the authoritative transition may load, exactly once")
            XCTAssertFalse(audio.isPlaying)
            _ = try await audio.flushQueuePersistence()
            let reopened = try await QueueSnapshotStore(fileURL: target).load()
            XCTAssertEqual(reopened?.currentItem?.id, row.current, row.name)
            XCTAssertEqual(reopened?.queue.map(\.id), row.queue, row.name)
        }
    }

    func test_cancellingDeferredPlaybackTaskPreventsReplayOrCancelsItsEnteredChild() async throws {
        for rowPlay in [false, true] {
            for afterEntry in [false, true] {
                let label = "\(rowPlay ? "row play" : "Next"), cancel \(afterEntry ? "after entry" : "before replay")"
                let target = directory.appendingPathComponent("cancel-\(rowPlay)-\(afterEntry).json")
                _ = try await QueueSnapshotStore(fileURL: target).write(snapshot())
                let readGate = SnapshotTestGate()
                let resolveGate = SnapshotTestGate()
                let resolver = SnapshotInvalidPlaybackResolver(gate: afterEntry ? resolveGate : nil)
                let leases = OSAllocatedUnfairLock(initialState: (begins: 0, ends: 0))
                let suite = "DeferredPlaybackCancellation-\(UUID())"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let audio = AudioManager(urlResolver: resolver,
                                         sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
                                         queueSnapshotStore: QueueSnapshotStore(fileURL: target, beforeLoad: { await readGate.park() }),
                                         queueTransitionProtection: { _ in
                    leases.withLock { $0.begins += 1 }
                    return { leases.withLock { $0.ends += 1 } }
                })
                let readParked = await waitForGate(readGate)
                XCTAssertTrue(readParked, label)
                guard readParked else { await readGate.release(); continue }
                let transition: Task<Void, Never>
                if rowPlay {
                    transition = audio.playUpNextRow(item("next-a"), name: "Cancellation regression")
                } else {
                    transition = try XCTUnwrap(audio.skipToNext(intent: .byPosition))
                }
                if afterEntry {
                    await readGate.release()
                    try await audio.awaitQueueRestoration()
                    let entered = await waitForGate(resolveGate)
                    XCTAssertTrue(entered, "\(label): child must actually enter resolution before cancellation")
                    guard entered else {
                        transition.cancel(); await resolveGate.release(); await transition.value
                        continue
                    }
                    XCTAssertEqual(leases.withLock { $0.begins }, 1, label)
                    XCTAssertEqual(audio.currentItem?.id, "next-a", label)
                }
                transition.cancel()
                await readGate.release()
                try await audio.awaitQueueRestoration()
                await resolveGate.release()
                await transition.value
                await waitUntil("\(label): owned transition release") {
                    leases.withLock { $0.ends == $0.begins }
                }
                let expectedLeases = afterEntry ? 1 : 0
                XCTAssertEqual(leases.withLock { $0.begins }, expectedLeases, label)
                XCTAssertEqual(leases.withLock { $0.ends }, expectedLeases, label)
                let loads = await resolver.reads
                XCTAssertEqual(loads, afterEntry ? 1 : 0, label)
                XCTAssertNil(audio.errorMessage, "\(label): cancelled load must not process the resolver result")
                XCTAssertEqual(audio.testableEngineStartCount, 0, label)
                XCTAssertFalse(audio.testableIsAdvancingQueue, label)
                XCTAssertFalse(audio.testableIsLoadingNewEpisode, label)
                let expectedCurrent = afterEntry ? "next-a" : "current"
                let expectedQueue = afterEntry ? (rowPlay ? ["next-b"] : ["current", "next-b"]) : ["next-a", "next-b"]
                XCTAssertEqual(audio.currentItem?.id, expectedCurrent, label)
                XCTAssertEqual(audio.queue.map(\.id), expectedQueue, label)
                _ = try await audio.flushQueuePersistence()
                let reopened = try await QueueSnapshotStore(fileURL: target).load()
                XCTAssertEqual(reopened?.currentItem?.id, expectedCurrent, label)
                XCTAssertEqual(reopened?.queue.map(\.id), expectedQueue, label)
            }
        }
    }

    func test_olderReceiptCannotClearDirtyForNewerMutation() async throws {
        let gate = SnapshotTestGate()
        let newerGate = SnapshotTestGate()
        let armed = OSAllocatedUnfairLock(initialState: false)
        let commits = OSAllocatedUnfairLock(initialState: 0)
        let store = QueueSnapshotStore(fileURL: file, beforeCommit: { _ in
            if armed.withLock({ $0 }) {
                let count = commits.withLock { $0 += 1; return $0 }
                if count == 1 { await gate.park() } else { await newerGate.park() }
            }
        })
        let suite = "DirtyReceipt-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        try await audio.awaitQueueRestoration()
        audio.appendToQueue([item("first"), item("second")])
        _ = try await audio.flushQueuePersistence()
        armed.withLock { $0 = true }
        audio.currentItem = item("playing")
        let old = Task { try await audio.flushQueuePersistence() }
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { old.cancel(); return }
        audio.removeFromQueue(item("first"))
        XCTAssertTrue(audio.testIsQueueDirty(), "the removal must stay dirty while its receipt is outstanding")
        await gate.release()
        _ = try await old.value
        XCTAssertTrue(audio.testIsQueueDirty(), "the old receipt cannot clear the newer removal")
        await newerGate.release()
        _ = try await audio.flushQueuePersistence()
        let reloaded = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(reloaded?.queue.map(\.id), ["second"])
        XCTAssertEqual(reloaded?.currentItem?.id, "playing")
        XCTAssertFalse(audio.testIsQueueDirty(), "only the newest completed receipt may clear dirty state")
    }

    func test_failedAudioFlushRetainsDirtyState_andDoesNotAdvanceLegacyMirror() async throws {
        let failure = OSAllocatedUnfairLock(initialState: false)
        let store = QueueSnapshotStore(fileURL: file, beforeCommit: { _ in
            if failure.withLock({ $0 }) { throw SnapshotTestError.diskFull }
        })
        let suite = "FailedAudioReceipt-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        try await audio.awaitQueueRestoration()
        audio.appendToQueue([item("committed")])
        _ = try await audio.flushQueuePersistence()
        let mirror = defaults.data(forKey: "savedQueue")
        failure.withLock { $0 = true }
        audio.clearQueue()
        do { _ = try await audio.flushQueuePersistence(); XCTFail("failed disk commit cannot return a receipt") } catch { }
        XCTAssertTrue(audio.testIsQueueDirty())
        XCTAssertEqual(defaults.data(forKey: "savedQueue"), mirror, "the compatibility mirror follows committed snapshots only")
        let reopened = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(reopened?.queue.map(\.id), ["committed"])
    }

    func test_watchReplyWaitsForQueueRestore_insteadOfReturningAnEmptyQueue() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot())
        let gate = SnapshotTestGate()
        let suite = "WatchQueueRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { await gate.park() }))
        let player = PlayerManager(audioManager: audio)
        let watch = WatchService.shared
        let previousAudio = watch.audioManager
        let previousSession = watch.session
        let session = MockWatchSession()
        defer { watch.audioManager = previousAudio; watch.session = previousSession }
        watch.audioManager = audio
        watch.session = session
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { return }
        watch.syncQueue(watchPositionSyncInterval: 0)
        XCTAssertNil(session.lastUpdatedContext, "activation must not replace the Watch queue with loading emptiness")
        var replied = false
        var enteredReadiness = false
        let waitID = UUID()
        audio.queueRestorationWaitObserver = {
            if SnapshotWaitContext.id == waitID { enteredReadiness = true }
        }
        let request = Task { @MainActor in
            await SnapshotWaitContext.$id.withValue(waitID) {
                let reply = await watch.refreshQueueReply()
                replied = true
                return (reply["queue"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
            }
        }
        await waitUntil("Watch reply enters queue readiness") { enteredReadiness || replied }
        XCTAssertTrue(enteredReadiness, "the driven Watch request must await bootstrap")
        XCTAssertFalse(replied, "a loading queue is not an empty queue")
        await gate.release()
        let ids = await request.value
        XCTAssertEqual(ids, ["current", "next-a", "next-b"])
        for _ in 0..<10000 {
            if session.lastUpdatedContext != nil { break }
            await Task.yield()
        }
        let publishedIDs = (session.lastUpdatedContext?["queue"] as? [[String: Any]])?.compactMap { $0["id"] as? String }
        XCTAssertEqual(publishedIDs, ["current", "next-a", "next-b"])
        _ = player
    }

    func test_currentOnlySeekPreservesLatestQueueAndLeftByNext() async throws {
        let initial = snapshot()
        _ = try await QueueSnapshotStore(fileURL: file).write(initial)
        let suite = "SeekSnapshot-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        try await audio.awaitQueueRestoration()
        audio.removeFromQueue(item("next-a"))
        audio.appendToQueue([item("new-tail")])
        audio.seek(to: 500)
        _ = try await audio.flushQueuePersistence()
        let restored = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(restored?.queue.map(\.id), ["next-b", "new-tail"])
        XCTAssertEqual(restored?.leftByNext, ["next-b"])
        XCTAssertEqual(restored?.position, 500)
        XCTAssertEqual(restored?.heardSinceStart, 45, "a seek changes position, not heard media seconds")
        XCTAssertEqual(restored?.currentItem?.positionSeconds, 500)
    }

    func test_playlistFlushSavesParkedEpisodeInsteadOfTransientSegment() async throws {
        let original = snapshot()
        _ = try await QueueSnapshotStore(fileURL: file).write(original)
        let suite = "ParkedSnapshot-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        try await audio.awaitQueueRestoration()
        audio.beginSegmentSession()
        audio.currentItem = item(QueueItem.playlistSegmentIdPrefix + "transient")
        audio.testableSetPlaybackState(position: 12, duration: 30)
        _ = try await audio.flushQueuePersistence()
        let restored = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(restored?.currentItem?.id, "current")
        XCTAssertEqual(restored?.position, original.position)
        XCTAssertEqual(restored?.heardSinceStart, original.heardSinceStart)
        XCTAssertEqual(restored?.queue.map(\.id), original.queue.map(\.id))
        XCTAssertFalse(restored?.currentItem?.isPlaylistSegment ?? true)
    }

    func test_proQueueSyncWaitsForRestore_beforePullMergePush() async throws {
        // This is a first-sync scenario. Queue snapshots use private defaults, but
        // PlayerManager's server-removal baseline is existing standard-defaults state.
        let syncKeys = ["proQueueSyncCompleted", PlayerManager.proQueueSyncServerGuidsKey,
                        "proQueueVersion", "hasCompletedInitialQueuePull"]
        let previous = Dictionary(uniqueKeysWithValues: syncKeys.compactMap { key in
            UserDefaults.standard.object(forKey: key).map { (key, $0) }
        })
        for key in syncKeys { UserDefaults.standard.removeObject(forKey: key) }
        defer {
            for key in syncKeys {
                if let value = previous[key] { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot())
        let gate = SnapshotTestGate()
        let suite = "ProQueueRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { await gate.park() }))
        let player = PlayerManager(audioManager: audio)
        let client = QueueFlowSpy()
        player.setSyncClient(client, deviceId: "snapshot-device")
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { player.cancelInFlightPlaybackSync(); return }
        var finished = false
        var enteredReadiness = false
        let waitID = UUID()
        audio.queueRestorationWaitObserver = {
            if SnapshotWaitContext.id == waitID { enteredReadiness = true }
        }
        let sync = Task { @MainActor in
            await SnapshotWaitContext.$id.withValue(waitID) {
                _ = await player.syncQueueWithServer()
                finished = true
            }
        }
        await waitUntil("Pro queue sync enters queue readiness") { enteredReadiness || finished }
        XCTAssertTrue(enteredReadiness, "the driven Pro queue sync must await bootstrap")
        XCTAssertFalse(finished, "sync must await queue readiness rather than treat loading as empty")
        let earlyCalls = await client.callOrder
        XCTAssertFalse(earlyCalls.contains("syncQueue"), "cold start must never publish an empty queue before restore")
        await gate.release()
        await sync.value
        let pushed = await client.syncedQueueItems
        let order = await client.callOrder
        XCTAssertEqual(order, ["getQueue", "syncQueue"], "the driven ready-state merge pulls before its single push")
        XCTAssertEqual(pushed.map(\.episodeGuid), ["next-a", "next-b"])
        XCTAssertFalse(pushed.contains { $0.episodeGuid == "current" }, "current playback remains separate from Up Next")
        player.cancelInFlightPlaybackSync()
    }

    func test_widgetPublicationDoesNotClearPreviousSnapshotWhileRestoreIsLoading() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot())
        let gate = SnapshotTestGate()
        let suite = "WidgetQueueRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = ComplicationDataStore.shared.read()
        defer { ComplicationDataStore.shared.write(previous) }
        var visible = previous
        visible.nowPlayingTitle = "Persisted widget episode"
        ComplicationDataStore.shared.write(visible)
        let audio = AudioManager(queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { await gate.park() }))
        let player = PlayerManager(audioManager: audio)
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { return }
        player.pause()
        XCTAssertEqual(ComplicationDataStore.shared.read().nowPlayingTitle, "Persisted widget episode",
                       "an idle cold-start callback cannot clear the shared widget before queue restoration")
        await gate.release()
        try await audio.awaitQueueRestoration()
        player.pause()
        XCTAssertEqual(ComplicationDataStore.shared.read().nowPlayingTitle, "current")
    }

    func test_lateOlderRevisionReturnsCurrentReceipt_withoutReplacingNewerFile() async throws {
        var newest = snapshot(9, queue: ["survivor"])
        let event = UUID()
        newest.discoveryEvents = ["survivor": event]
        let store = QueueSnapshotStore(fileURL: file)
        _ = try await store.write(newest)
        let lateReceipt = try await store.write(snapshot(3))
        XCTAssertEqual(lateReceipt.revision, 9)
        XCTAssertEqual(lateReceipt.includedDiscoveryEventIDs, [event],
                       "a receipt describes actual durable contents, never a discarded stale request")
        let restartedReceipt = try await QueueSnapshotStore(fileURL: file).write(snapshot(2))
        XCTAssertEqual(restartedReceipt.revision, 9, "fresh writers must establish the persisted high-water revision")
        let reopened = try await QueueSnapshotStore(fileURL: file).load()
        XCTAssertEqual(reopened, newest)
    }

    func test_failedRestoreStaysFailed_andCannotOverwriteCorruptionWithEmptyState() async throws {
        let corrupt = Data("invalid authoritative snapshot".utf8)
        try corrupt.write(to: file)
        let suite = "FailedQueueRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: QueueSnapshotStore(fileURL: file))
        do { try await audio.awaitQueueRestoration(); XCTFail("corruption must surface to bootstrap callers") } catch { }
        XCTAssertEqual(audio.queueRestorationState, .failed)
        do { _ = try await audio.flushQueuePersistence(); XCTFail("failed bootstrap cannot replace the file with loading emptiness") } catch { }
        do { try await audio.retryQueueRestoration(); XCTFail("retry must surface persistent corruption") } catch { }
        XCTAssertEqual(audio.queueRestorationState, .failed)
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func test_retryRestoresSameManagerAfterTransientReadOrMigrationFailure() async throws {
        for mode in ["read", "migration"] {
            let target = directory.appendingPathComponent("retry-\(mode).json")
            let suite = "RetryQueueRestore-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let failing = OSAllocatedUnfairLock(initialState: true)
            let legacy = QueueLegacyState(queueData: try JSONEncoder().encode([item("saved")]))
            let store = QueueSnapshotStore(fileURL: target, legacy: legacy,
                beforeLoad: {
                    if mode == "read", failing.withLock({ $0 }) { throw SnapshotTestError.diskFull }
                }, writeStaged: { data, url in
                    if mode == "migration", failing.withLock({ $0 }) { throw SnapshotTestError.diskFull }
                    try data.write(to: url)
                })
            let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
            do { try await audio.awaitQueueRestoration(); XCTFail("\(mode) failure must surface") } catch { }
            XCTAssertEqual(audio.queueRestorationState, .failed, mode)
            failing.withLock { $0 = false }
            do {
                try await audio.retryQueueRestoration()
            } catch {
                XCTFail("\(mode) retry must restore after storage recovers: \(error)")
            }
            XCTAssertEqual(audio.queueRestorationState, .ready, mode)
            XCTAssertEqual(audio.queue.map(\.id), ["saved"], mode)
        }
    }

    func test_queueReadyActionSurvivesFailuresAndRunsOnceAfterSuccessfulRetry() async throws {
        let failing = OSAllocatedUnfairLock(initialState: true)
        let suite = "QueueReadyAction-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QueueSnapshotStore(fileURL: file, beforeLoad: {
            if failing.withLock({ $0 }) { throw SnapshotTestError.diskFull }
        })
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        var actions: [String] = []
        audio.whenQueueReady { actions.append("registered") }
        do { try await audio.awaitQueueRestoration(); XCTFail("first restore must fail") } catch { }
        do { try await audio.retryQueueRestoration(); XCTFail("still failing retry must fail") } catch { }
        XCTAssertTrue(actions.isEmpty, "setup must not run while the queue is unavailable")
        failing.withLock { $0 = false }
        try await audio.retryQueueRestoration()
        XCTAssertEqual(actions, ["registered"])
        try await audio.retryQueueRestoration()
        XCTAssertEqual(actions, ["registered"], "setup runs only once")
        audio.whenQueueReady { actions.append("already ready") }
        XCTAssertEqual(actions, ["registered", "already ready"])
    }

    /// Two come-forwards in a row each hand `ForegroundUpkeep` a retry `Task`, and both start while the state still reads
    /// `.failed`. Two layers keep it to one load: `beginQueueRestoration`'s `guard queueBootstrap == nil`, and
    /// `QueueSnapshotStore.load()` joining an in-flight load and caching a success. Either alone keeps this green.
    func test_twoBackToBackRetriesFromFailed_loadTheStoreOnce() async throws {
        let failing = OSAllocatedUnfairLock(initialState: true)
        let loads = OSAllocatedUnfairLock(initialState: 0)
        let suite = "BackToBackRetry-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = QueueSnapshotStore(fileURL: file, beforeLoad: {
            loads.withLock { $0 += 1 }
            if failing.withLock({ $0 }) { throw SnapshotTestError.diskFull }
        })
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        do { try await audio.awaitQueueRestoration(); XCTFail("precondition: the first restore fails") } catch { }
        XCTAssertEqual(audio.queueRestorationState, .failed)
        failing.withLock { $0 = false }
        loads.withLock { $0 = 0 }
        let first = Task { try? await audio.retryQueueRestoration() }
        let second = Task { try? await audio.retryQueueRestoration() }
        _ = await (first.value, second.value)
        XCTAssertEqual(loads.withLock { $0 }, 1)
        XCTAssertEqual(audio.queueRestorationState, .ready)
    }

    func test_playSelectionWhileRestoreFailedStillWinsAfterRetry() async throws {
        _ = try await QueueSnapshotStore(fileURL: file).write(snapshot())
        let failing = OSAllocatedUnfairLock(initialState: true)
        let suite = "PlayDuringFailedRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(urlResolver: SnapshotInvalidPlaybackResolver(),
            sessionActivator: SnapshotNoopAudioSession(), queueDefaults: defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: {
                if failing.withLock({ $0 }) { throw SnapshotTestError.diskFull }
            }))
        do { try await audio.awaitQueueRestoration(); XCTFail("first restore must fail") } catch { }
        await audio.playEpisode(item("chosen"), preserveCurrent: true, autoPlay: false)
        failing.withLock { $0 = false }
        try await audio.retryQueueRestoration()
        XCTAssertEqual(audio.currentItem?.id, "chosen")
        XCTAssertEqual(audio.queue.map(\.id), ["current", "next-a", "next-b"])
        XCTAssertEqual(audio.queue.first?.positionSeconds, 321)
    }

    // MARK: - Play while restoration has failed (audit 02.1)

    /// A user-selected Play may proceed independently. A failed restore withholds the saved
    /// queue, never the listener's Play.
    func test_playAfterAFailedRestore_startsTheEngine() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let suite = "PlayAfterFailedRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: SnapshotNoopAudioSession(),
            queueDefaults: defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { throw SnapshotTestError.diskFull }))
        do { try await audio.awaitQueueRestoration(); XCTFail("precondition: restore fails") } catch { }
        XCTAssertEqual(audio.queueRestorationState, .failed)
        var chosen = item("chosen")
        chosen.positionSeconds = 0          // no seek: the tail play() runs in the turn that inserts the item
        chosen.localFileUrl = fixture.url   // local branch: no network

        await audio.playEpisode(chosen, preserveCurrent: true)
        XCTAssertEqual(audio.currentItem?.id, "chosen", "precondition: a library play is not gated on Up Next")
        XCTAssertGreaterThan(audio.testableEngineStartCount, 0, "the load's own play() must reach the engine")

        audio.pause()
        let before = audio.testableEngineStartCount
        audio.play()   // mini player, lock screen, AirPods, CarPlay, Watch
        XCTAssertTrue(audio.intendsPlayback, "Play must not vanish behind a failed Up Next restore")
        XCTAssertGreaterThan(audio.testableEngineStartCount, before)
        audio.pause()
        XCTAssertEqual(audio.queueRestorationState, .failed, "Play does not paper over the unreadable file")
        do { _ = try await audio.flushQueuePersistence(); XCTFail("persistence stays fenced") } catch { }
    }

    /// A load that finished while the restore was still loading deferred its play(); a failed restore must not drop it.
    func test_aPlayDeferredWhileRestoring_stillStarts_whenTheRestoreFails() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let suite = "DeferredPlayFailedRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let readGate = SnapshotTestGate()
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: SnapshotNoopAudioSession(),
            queueDefaults: defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: {
                await readGate.park(); throw SnapshotTestError.diskFull
            }))
        for _ in 0..<10_000 { if await readGate.entered { break }; await Task.yield() }
        var chosen = item("chosen")
        chosen.positionSeconds = 0
        chosen.localFileUrl = fixture.url
        await audio.playEpisode(chosen, preserveCurrent: true)
        XCTAssertEqual(audio.testableEngineStartCount, 0, "precondition: the tail play() waits behind the parked restore")
        await readGate.release()
        do { try await audio.awaitQueueRestoration(); XCTFail("precondition: restore fails") } catch { }
        XCTAssertGreaterThan(audio.testableEngineStartCount, 0, "the listener's Play survives the failed restore")
        audio.pause()
    }

    /// Retry runs on every scene activation and every Retry tap. A failed retry is not a listener's Play: it must not
    /// re-stamp the clock of an episode that is already playing in `.failed`.
    func test_aFailedRetry_doesNotReplayPlayOverAPlayingEpisode() async throws {
        let fixture = try PlayableAudioFixture()
        defer { fixture.cleanUp() }
        let suite = "FailedRetryNoReplay-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(urlResolver: GatedURLResolver(), sessionActivator: SnapshotNoopAudioSession(),
            queueDefaults: defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { throw SnapshotTestError.diskFull }))
        do { try await audio.awaitQueueRestoration(); XCTFail("precondition: restore fails") } catch { }
        var chosen = item("chosen")
        chosen.positionSeconds = 0
        chosen.localFileUrl = fixture.url
        await audio.playEpisode(chosen, preserveCurrent: true)
        let events = audio.localPlaybackEvents
        do { try await audio.retryQueueRestoration(); XCTFail("precondition: the retry fails too") } catch { }
        XCTAssertEqual(audio.localPlaybackEvents, events, "a failed retry is not a listener's Play")
        audio.pause()
    }

    func test_hostedReadOnlyAudioDoesNotWriteCompatibilityDefaultsOrCreateQueueFile() async throws {
        let suite = "HostedQueueRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyBytes = try JSONEncoder().encode([item("hosted-original")])
        defaults.set(legacyBytes, forKey: "savedQueue")
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        let store = QueueSnapshotStore(fileURL: file, legacy: QueueLegacyState(queueData: legacyBytes), readOnly: true)
        let audio = AudioManager(queueDefaults: defaults, queueSnapshotStore: store)
        try await audio.awaitQueueRestoration()
        audio.appendToQueue([item("hosted-mutation")])
        audio.persistQueueToDisk()
        do { _ = try await audio.flushQueuePersistence(); XCTFail("hosted read-only persistence cannot issue a receipt") } catch { }
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before,
                       "migration, timers and compatibility mirrors share the hosted read-only policy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_chapterAttachWaitsForColdQueue_andSeedsWithoutRemoteEmbeddedRead() async throws {
        var saved = snapshot()
        saved.currentItem?.chaptersJSON = "[]"
        _ = try await QueueSnapshotStore(fileURL: file).write(saved)
        let gate = SnapshotTestGate()
        let suite = "ChaptersQueueRestore-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults,
                                 queueSnapshotStore: QueueSnapshotStore(fileURL: file, beforeLoad: { await gate.park() }))
        let player = PlayerManager(audioManager: audio)
        let embedded = SnapshotEmbeddedChapters()
        let feed = SnapshotFeedChapters()
        let chapters = ChapterCoordinator(embedded: embedded, feed: feed)
        chapters.attach(to: audio)
        let parked = await waitForGate(gate)
        XCTAssertTrue(parked)
        guard parked else { return }
        let prematureReads = await feed.reads
        XCTAssertEqual(prematureReads, 0)
        await gate.release()
        try await audio.awaitQueueRestoration()
        for _ in 0..<10000 {
            if chapters.currentChapter?.title == "Saved chapter" { break }
            await Task.yield()
        }
        XCTAssertEqual(chapters.currentChapter?.title, "Saved chapter",
                       "attaching before restore must still seed the restored current episode")
        let remoteReads = await embedded.reads
        XCTAssertEqual(remoteReads, 0, "cold restoration must preserve the no-remote-embedded-read policy")
        _ = player
    }

    func test_queueCommandsDuringParkedRestoreReplayInListenerOrder() async throws {
        for clears in [false, true] {
            let target = directory.appendingPathComponent("commands-\(clears).json")
            _ = try await QueueSnapshotStore(fileURL: target).write(snapshot())
            let gate = SnapshotTestGate()
            let suite = "DeferredQueueCommands-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let audio = AudioManager(queueDefaults: defaults,
                                     queueSnapshotStore: QueueSnapshotStore(fileURL: target, beforeLoad: { await gate.park() }))
            let restoring = Task { try await audio.awaitQueueRestoration() }
            let parked = await waitForGate(gate)
            XCTAssertTrue(parked)
            guard parked else { restoring.cancel(); return }
            var publications: [[String]] = []
            audio.onQueueChanged = { [weak audio] in publications.append(audio?.queue.map(\.id) ?? []) }
            audio.appendToQueue([item("tail")])
            audio.removeFromQueue(item("next-a"))
            if clears {
                audio.clearQueue()
                audio.appendToQueue([item("after-clear")])
            }
            XCTAssertTrue(publications.isEmpty, "queued listener commands must not publish before the saved queue is known")
            await gate.release()
            try await restoring.value
            _ = try await audio.flushQueuePersistence()
            let expected = clears ? ["after-clear"] : ["next-b", "tail"]
            XCTAssertEqual(audio.queue.map(\.id), expected)
            let reopened = try await QueueSnapshotStore(fileURL: target).load()
            XCTAssertEqual(reopened?.queue.map(\.id), expected,
                           "late restore cannot undo ordered append/remove/clear commands")
        }
    }

    private func waitUntil(_ label: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for \(label)"); return }
            await Task.yield()
        }
    }

    private func waitForGate(_ gate: SnapshotTestGate) async -> Bool {
        for _ in 0..<10000 {
            if await gate.entered { return true }
            await Task.yield()
        }
        return false
    }
}

enum SnapshotTestError: Error { case diskFull }

actor SnapshotTestGate {
    private(set) var entered = false
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func park() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func release() {
        released = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

private struct SnapshotPlaybackResolver: EpisodeURLResolving {
    let gate: SnapshotTestGate
    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        await gate.park()
        return originalUrl
    }
    func invalidate(_ url: String) async {}
}

private struct SnapshotNoopAudioSession: AudioSessionActivating {
    nonisolated func activate() async {}
}

private actor SnapshotEmbeddedChapters: EmbeddedChapterProviding {
    private(set) var reads = 0
    func chapters(for item: QueueItem) async -> [Chapter] { reads += 1; return [] }
}

private actor SnapshotFeedChapters: FeedChapterProviding {
    private(set) var reads = 0
    func chapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) async -> [Chapter] {
        reads += 1
        return [Chapter(startTime: 0, title: "Saved chapter")]
    }
}

private enum SnapshotWaitContext {
    @TaskLocal static var id: UUID?
}

private actor SnapshotInvalidPlaybackResolver: EpisodeURLResolving {
    private(set) var reads = 0
    let gate: SnapshotTestGate?
    init(gate: SnapshotTestGate? = nil) { self.gate = gate }
    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        reads += 1
        if let gate { await gate.park() }
        return "http://["
    }
    func invalidate(_ url: String) async {}
}

private actor SnapshotFirstResolutionGate: EpisodeURLResolving {
    let gate: SnapshotTestGate
    let answer: String
    private(set) var requests = 0
    init(gate: SnapshotTestGate, answer: String) { self.gate = gate; self.answer = answer }
    func resolveUrl(_ originalUrl: String, headers: [String: String]?) async -> String {
        requests += 1
        if requests == 1 { await gate.park() }
        return answer
    }
    func invalidate(_ url: String) async {}
}
