// YourPodsTests/EpisodeListObservationTests.swift
import XCTest
import os
@testable import YourPods

/// The episode-list screens must not re-run their whole list build on the ~5 s position tick
/// (`PlayerManager.updateLocalProgress` reassigns `audioManager.currentItem`). Only the cheap row
/// bodies may read the current item (audit 11.3).
@MainActor
final class EpisodeListObservationTests: XCTestCase {

    private static let persistedKeys = ["savedQueue", "savedCurrentItem", "savedCurrentPosition", "savedPlaybackEventTime"]

    override func setUp() async throws {
        try await super.setUp()
        Self.persistedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        Self.persistedKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try await super.tearDown()
    }

    /// A file under YourPods/YourPods, read from disk.
    private func appSource(_ relative: String) throws -> String {
        try String(contentsOf: SourceScanning.repoRoot().appendingPathComponent("YourPods/YourPods/\(relative)"),
                   encoding: .utf8)
    }

    /// `favoriteLibraryEpisodes()` is a main-actor SwiftData fetch; in `body` it ran on every pass of the Favorites
    /// list (audit 11.9). It runs once per change, inside a `.task(id:)`.
    func test_favoritesFetch_runsInATask_notInTheViewBuildingScope() throws {
        let text = SourceScanning.prepared(try appSource("Views/LibraryEpisodeListView.swift"))
        let calls = SourceScanning.indices(of: "favoriteLibraryEpisodes(", in: text)
        XCTAssertEqual(calls.count, 1)
        let tasks = SourceScanning.indices(of: ".task(id:", in: text)
        let insideATask = calls.allSatisfy { call in
            tasks.contains { start in
                guard let open = text[start...].firstIndex(of: "{"),
                      let close = SourceScanning.matching(text, open: open) else { return false }
                return open < call && call < close
            }
        }
        XCTAssertTrue(insideATask, "the SwiftData fetch must run once per change, not on every body pass")
    }

    func test_upNextEpisodeGuids_readersAreNotToldOfPositionTicks() async throws {
        let audio = AudioManager()
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        func row(_ id: String) -> QueueItem {
            QueueItem(id: id, title: id, podcastTitle: "S", audioUrl: "https://e.example/\(id).mp3",
                      artworkUrl: nil, durationSeconds: 600, podcastUrl: "https://e.example/feed", pubDate: nil)
        }
        let now = row("now")
        audio.currentItem = now
        audio.replaceQueue([row("next")])
        let told = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = player.upNextEpisodeGuids } onChange: { told.withLock { $0 += 1 } }

        var ticked = now
        ticked.positionSeconds = 30
        audio.currentItem = ticked                     // what updateLocalProgress does every 5 s
        XCTAssertEqual(told.withLock { $0 }, 0, "a position tick is not a queue change")
        XCTAssertEqual(player.upNextEpisodeGuids, ["next"])
    }

    func test_episodeListParents_readNeitherTheCurrentItemNorTheQueueSet() throws {
        let screens: [(path: String, type: String, helpers: [String])] = [
            ("Views/AllRecentEpisodesView.swift", "AllRecentEpisodesView", []),
            ("Views/LibraryEpisodeListView.swift", "LibraryEpisodeListView", []),
            ("Views/PodcastDetailView.swift", "PodcastDetailView", []),
            ("Views/DownloadsView.swift", "DownloadsView", ["episodeRow"]),   // a plain func called from body
        ]
        for screen in screens {
            let source = try appSource(screen.path)
            var scope = try EpisodeDownloadAffordanceParityTests.viewBuildingScope(ofType: screen.type, in: source)
            for helper in screen.helpers {
                scope += MainActorLibraryTraversalGuardTests.functionBody(named: helper, in: source) ?? ""
            }
            let code = scope.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            for read in ["currentEpisodeGuid", "currentItem", "queuedEpisodeGuids"] {
                XCTAssertFalse(code.contains(read), "\(screen.type) reads \(read) while building its list")
            }
        }
    }
}
