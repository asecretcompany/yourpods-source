import XCTest
@testable import YourPods

/// Tests for the "Auto-Play Downloaded Episodes Only" setting: auto-advance
/// skips queued episodes that are not downloaded and leaves them in the queue.
@MainActor
final class DownloadedOnlyAutoAdvanceTests: XCTestCase {

    private var tempFiles: [URL] = []

    override func setUp() {
        super.setUp()
        clearAudioPersistenceDefaults()
    }

    override func tearDown() {
        tempFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        tempFiles = []
        clearAudioPersistenceDefaults()
        super.tearDown()
    }

    private func makeItem(id: String, downloaded: Bool = false) -> QueueItem {
        var item = QueueItem(
            id: id,
            title: "Episode \(id)",
            podcastTitle: "Test Podcast",
            audioUrl: "https://example.com/\(id).mp3",
            artworkUrl: nil,
            durationSeconds: 3600,
            podcastUrl: "https://example.com/feed",
            pubDate: nil
        )
        if downloaded {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("downloaded-only-\(id)-\(UUID().uuidString).mp3")
            FileManager.default.createFile(atPath: url.path, contents: Data([0]))
            tempFiles.append(url)
            item.localFileUrl = url
        }
        return item
    }

    private func makeFinishingAudio(queue: [QueueItem]) -> AudioManager {
        let audio = AudioManager()
        audio.currentItem = makeItem(id: "current")
        audio.testableSetPlaybackState(position: 3590, duration: 3600)
        audio.appendToQueue(queue)
        audio.isPlaying = true
        return audio
    }

    func test_enabled_skipsUndownloadedAndKeepsThemQueued() {
        let audio = makeFinishingAudio(queue: [
            makeItem(id: "streamA"),
            makeItem(id: "local", downloaded: true),
            makeItem(id: "streamB"),
        ])
        audio.autoAdvanceDownloadedOnly = true

        let result = audio.testableHandlePlaybackCompleted()

        XCTAssertEqual(result.next?.id, "local")
        XCTAssertEqual(audio.currentItem?.id, "local")
        XCTAssertEqual(audio.queue.map(\.id), ["streamA", "streamB"])
    }

    func test_enabled_noDownloadedEpisode_stopsAndPreservesQueue() {
        let audio = makeFinishingAudio(queue: [makeItem(id: "streamA"), makeItem(id: "streamB")])
        audio.autoAdvanceDownloadedOnly = true

        let result = audio.testableHandlePlaybackCompleted()

        XCTAssertEqual(result.completed?.id, "current")
        XCTAssertNil(result.next)
        XCTAssertNil(audio.currentItem)
        XCTAssertFalse(audio.isPlaying)
        XCTAssertEqual(audio.queue.map(\.id), ["streamA", "streamB"])
    }

    func test_disabled_advancesToQueueHead() {
        let audio = makeFinishingAudio(queue: [
            makeItem(id: "streamA"),
            makeItem(id: "local", downloaded: true),
        ])

        let result = audio.testableHandlePlaybackCompleted()

        XCTAssertEqual(result.next?.id, "streamA")
        XCTAssertEqual(audio.queue.map(\.id), ["local"])
    }
}
