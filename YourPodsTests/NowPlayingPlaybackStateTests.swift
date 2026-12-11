// YourPodsTests/NowPlayingPlaybackStateTests.swift
import XCTest
import MediaPlayer
@testable import YourPods

/// The Mac reports `MPNowPlayingInfoCenter.playbackState` on every transition,
/// through a hook only the Mac installs. iPhone and iPad never set the property.
@MainActor
final class NowPlayingPlaybackStateTests: XCTestCase {

    override func setUp() async throws {
        try await super.setUp()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    override func tearDown() async throws {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try await super.tearDown()
    }

    private func makeItem(id: String) -> QueueItem {
        QueueItem(
            id: id,
            title: "Ep \(id)",
            podcastTitle: "Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: "https://example.com/\(id).jpg",
            durationSeconds: 3600,
            positionSeconds: 0,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
    }

    // MARK: - The rule

    func test_rule_perState() {
        let rows: [(name: String, hasItem: Bool, isPlaying: Bool, error: String?,
                    expected: MPNowPlayingPlaybackState)] = [
            ("nothing loaded", false, false, nil, .stopped),
            ("nothing loaded, the engine rate still up", false, true, nil, .stopped),
            ("playing", true, true, nil, .playing),
            ("paused", true, false, nil, .paused),
            ("failed while the rate is still up", true, true, "Stream failed", .paused),
        ]
        for row in rows {
            XCTAssertEqual(NowPlayingPlaybackStateRule.state(hasItem: row.hasItem, isPlaying: row.isPlaying,
                                                             errorMessage: row.error),
                           row.expected, row.name)
        }
    }

    // MARK: - The hook

    func test_hook_reportsEachChangeOnce_andNeverFromTheProgressTick() {
        let manager = AudioManager()
        var reports: [MPNowPlayingPlaybackState] = []
        manager.onNowPlayingPlaybackStateChanged = { reports.append($0) }
        let item = makeItem(id: "A")
        manager.currentItem = item
        manager.isPlaying = true
        manager.testableSetPlaybackState(position: 0, duration: 3600)

        manager.testableUpdateNowPlayingInfo(for: item)        // metadata set while playing
        manager.testableUpdateNowPlayingPlaybackState()        // the same state again
        manager.testableUpdateNowPlayingProgress()             // the 0.5 s tick
        XCTAssertEqual(reports, [.playing])

        manager.isPlaying = false                              // a pause, as the rate sink sees it
        manager.testableUpdateNowPlayingProgress()             // the tick never reports, even after a change
        XCTAssertEqual(reports, [.playing])
        manager.testableUpdateNowPlayingPlaybackState()
        XCTAssertEqual(reports, [.playing, .paused])

        manager.testableClearNowPlayingInfo()                  // stop
        XCTAssertEqual(reports, [.playing, .paused, .stopped])
    }

    /// The report sits before `updateNowPlayingPlaybackState()`'s early return, which a first
    /// pause hits when no Now Playing info exists yet.
    func test_aPauseBeforeAnyNowPlayingInfo_stillReports() {
        let manager = AudioManager()
        var reports: [MPNowPlayingPlaybackState] = []
        manager.onNowPlayingPlaybackStateChanged = { reports.append($0) }
        manager.currentItem = makeItem(id: "A")
        manager.isPlaying = false
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)

        manager.testableUpdateNowPlayingPlaybackState()

        XCTAssertEqual(reports, [.paused])
    }

    /// Only the Mac installs the hook, so iPhone and iPad never set `playbackState`.
    func test_onlyTheMacInstallsTheHook() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let app = root.appendingPathComponent("YourPods/YourPods")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 150, "the scan is misrooted")
        let installers = try files.filter {
            try String(contentsOf: $0, encoding: .utf8).contains("onNowPlayingPlaybackStateChanged = ")
        }.map { $0.path.replacingOccurrences(of: app.path + "/", with: "") }
        XCTAssertEqual(installers, ["Mac/MacNowPlaying.swift"])
    }

    func test_placeholderArtwork_isA600PointSquare() {
        XCTAssertEqual(NowPlayingPlaceholderArtwork.image.size, CGSize(width: 600, height: 600))
    }
}
