import XCTest
import SwiftData
@testable import YourPods

/// `SyncStore`'s two apply paths, both of which did work proportional to the whole
/// library on every sync cycle regardless of how little the server sent.
///
/// * **`applyEpisodeActions`** fetched every `Podcast` and faulted in every
///   `Episode` even when the action map was empty — the steady-state case, since
///   an incremental pull usually returns nothing. It also counted an episode as
///   dirty for *every action considered* rather than every mutation actually made,
///   so a no-change re-apply still opened a write transaction.
/// * **`applyFeedResult`** re-scanned `podcast.episodes` with `.first(where:)`
///   once per item in the feed — O(feed × library) per podcast, per refresh.
///
/// The test class is `@MainActor` (Swift 6 mode): the main context and the models read from it
/// never leave the main actor. `SyncStore` is an actor, so every `await store.…` call still
/// runs on the actor's own executor, exactly as before.
@MainActor
final class SyncApplyEfficiencyTests: XCTestCase {

    private var container: ModelContainer!

    override func setUp() async throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: config)
    }

    override func tearDown() async throws {
        container = nil
    }

    // MARK: - Helpers

    @discardableResult
    private func seedPodcast(url: String, episodeCount: Int, listenedSeconds: Int = 0) async -> String {
        await MainActor.run {
            let podcast = Podcast(url: url, title: "Pod \(url)")
            container.mainContext.insert(podcast)
            for i in 0..<episodeCount {
                let ep = Episode(
                    guid: "\(url)#ep-\(i)",
                    title: "Episode \(i)",
                    audioUrl: "\(url)/ep-\(i).mp3",
                    pubDate: Date().addingTimeInterval(Double(-i * 3600)),
                    durationSeconds: 3600,
                    podcast: podcast
                )
                ep.listenedSeconds = listenedSeconds
                container.mainContext.insert(ep)
            }
            try! container.mainContext.save()
        }
        return url
    }

    private func episodes(forPodcastUrl url: String) async -> [Episode] {
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.url == url },
            sortBy: [SortDescriptor(\.guid)]
        )
        return (try? container.mainContext.fetch(descriptor)) ?? []
    }

    // MARK: - An empty action map must cost nothing

    /// `currentlyPlayingGuidProvider` is invoked once per podcast, so its call count
    /// is a direct, honest probe of how much of the library the apply walked. With no
    /// actions to apply there is nothing any episode could be changed to — the whole
    /// traversal is dead work, and on a large library it is the bulk of an otherwise
    /// no-op sync cycle.
    func test_applyEpisodeActions_withAnEmptyActionMap_doesNotWalkTheLibrary() async {
        for i in 0..<5 { await seedPodcast(url: "https://empty-map-\(i).example.com/feed", episodeCount: 20) }
        let store = SyncStore(container: container)
        let probe = CallCounter()

        let outcome = await store.applyEpisodeActions(
            actionMap: [:],
            strategy: .serverWins,
            deviceId: "test-device",
            currentlyPlayingGuidProvider: { probe.increment(); return nil }
        )

        XCTAssertEqual(probe.count, 0,
                       "an empty action map must not fault in a single podcast, let alone all 5")
        XCTAssertEqual(outcome.updatedCount, 0)
        XCTAssertEqual(outcome.saveCount, 0)
        XCTAssertTrue(outcome.conflicts.isEmpty)
    }

    // MARK: - Only real mutations are dirty

    /// Re-applying the positions the store already holds changes nothing —
    /// `setListenedSecondsIfChanged` and `markPlayedIfNeeded` are both no-ops. The
    /// dirty counter nevertheless ticked once per action, so a long listening
    /// history re-delivered by the server (a `since=0` pull, or a gpodder.net
    /// append-only feed) opened write transactions that had nothing to write.
    func test_applyEpisodeActions_whenNothingActuallyChanges_doesNotSave() async {
        let url = await seedPodcast(url: "https://no-change.example.com/feed", episodeCount: 4)
        let store = SyncStore(container: container)

        var actionMap: [String: EpisodeAction] = [:]
        for ep in await episodes(forPodcastUrl: url) {
            actionMap[ep.guid] = EpisodeAction(
                podcast: url, episode: ep.audioUrl ?? "", guid: ep.guid,
                action: "play", timestamp: 1_760_000_000,
                position: 450, started: 0, total: 3600, device: "test-device"
            )
        }

        let first = await store.applyEpisodeActions(
            actionMap: actionMap, strategy: .serverWins, deviceId: "test-device"
        )
        XCTAssertEqual(first.updatedCount, 4, "precondition: the first apply is a genuine change")
        XCTAssertGreaterThan(first.saveCount, 0, "precondition: the first apply has to commit")

        let second = await store.applyEpisodeActions(
            actionMap: actionMap, strategy: .serverWins, deviceId: "test-device"
        )

        XCTAssertEqual(second.updatedCount, 0,
                       "re-applying identical positions mutates nothing and must not be counted dirty")
        XCTAssertEqual(second.saveCount, 0,
                       "a write transaction with nothing to write is pure WAL churn — and one more chance to straddle suspension")
    }

    // MARK: - Feed apply must not rescan the library per item

    /// Two local episodes share a GUID — legal today, since `Episode.guid` carries no
    /// uniqueness constraint. The replacement lookup has to resolve exactly as
    /// `podcast.episodes.first(where:)` did, or a duplicate silently changes which
    /// row a feed update lands on.
    func test_applyFeedResults_withDuplicateLocalGuids_updatesTheFirstMatch() async {
        let url = "https://dupe-guid.example.com/feed"
        await MainActor.run {
            let podcast = Podcast(url: url, title: "Dupes")
            container.mainContext.insert(podcast)
            for marker in ["first", "second"] {
                let ep = Episode(
                    guid: "shared-guid",
                    title: "Original \(marker)",
                    audioUrl: "\(url)/\(marker).mp3",
                    pubDate: Date(),
                    durationSeconds: 100,
                    podcast: podcast
                )
                container.mainContext.insert(ep)
            }
            try! container.mainContext.save()
        }

        var parsed = ParsedPodcast()
        parsed.title = "Dupes"
        var incoming = ParsedEpisode()
        incoming.guid = "shared-guid"
        incoming.title = "Updated From Feed"
        // `FeedMetadataMapper` writes the Podcasting 2.0 / iTunes fields, not title or
        // duration — episodeNumber is one it actually applies to an existing episode.
        incoming.episodeNumber = 42

        let store = SyncStore(container: container)
        _ = await store.applyFeedResults([
            FeedFetchResult(url: url, authHeader: nil, parsed: parsed, episodes: [incoming])
        ], discoveryOwner: "test-feed-discoveries")

        let stored = await episodes(forPodcastUrl: url)
        XCTAssertEqual(stored.count, 2, "the duplicate must not be deleted or merged")
        XCTAssertEqual(stored.filter { $0.episodeNumber == 42 }.count, 1,
                       "exactly one of the two duplicates receives the feed update — first match wins, as before")
    }

    /// The quadratic shape only shows up at size: 1 podcast, 1500 existing episodes,
    /// and a feed that re-declares all of them. The old code ran ~1500 linear scans of
    /// a 1500-element relationship for a single feed — and a real library has hundreds
    /// of feeds behind it.
    func test_applyFeedResults_largeFeedOfExistingEpisodes_completesQuickly() async {
        let url = "https://big-feed.example.com/feed"
        let count = 1500
        await seedPodcast(url: url, episodeCount: count)

        var parsed = ParsedPodcast()
        parsed.title = "Big"
        let incoming: [ParsedEpisode] = (0..<count).map { i in
            var ep = ParsedEpisode()
            ep.guid = "\(url)#ep-\(i)"
            ep.title = "Episode \(i) (updated)"
            ep.audioUrl = "\(url)/ep-\(i).mp3"
            ep.durationSeconds = 1800
            return ep
        }

        let store = SyncStore(container: container)
        let started = CFAbsoluteTimeGetCurrent()
        let outcome = await store.applyFeedResults([
            FeedFetchResult(url: url, authHeader: nil, parsed: parsed, episodes: incoming)
        ], discoveryOwner: "test-feed-discoveries")
        let elapsed = CFAbsoluteTimeGetCurrent() - started

        XCTAssertTrue(outcome.newEpisodeGuids.isEmpty, "precondition: every episode already existed")
        XCTAssertLessThan(elapsed, 3.0,
                          "a \(count)-item feed against \(count) local episodes took \(String(format: "%.2f", elapsed))s")
    }
}

// MARK: - Probe

/// Counts calls from an arbitrary isolation domain. Not a spy on behaviour — a
/// measurement of how much of the store the apply touched.
final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return _count
    }

    func increment() {
        lock.lock(); _count += 1; lock.unlock()
    }
}
