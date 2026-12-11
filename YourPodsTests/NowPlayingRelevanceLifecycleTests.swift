import XCTest
@testable import YourPods

@MainActor
final class NowPlayingRelevanceLifecycleTests: XCTestCase {
    private func item(id: String = "episode-1", feed: String = "https://example.test/show") -> QueueItem {
        var item = QueueItem(id: id, title: "Episode One", podcastTitle: "Public Show",
                             audioUrl: "https://media.example.test/secret-token.mp3",
                             artworkUrl: "https://media.example.test/private-art.jpg",
                             durationSeconds: 420, podcastUrl: feed,
                             pubDate: Date(timeIntervalSince1970: 1_700_000_000))
        item.isPrivateFeed = false
        return item
    }

    func test_publicWholeEpisode_projectsOnlySafeCurrentFields() throws {
        let projection = try XCTUnwrap(NowPlayingRelevanceSnapshot(item: item()))
        XCTAssertEqual(projection.feedURL, "https://example.test/show")
        XCTAssertEqual(projection.episodeID, "https://example.test/show|episode-1")
        XCTAssertEqual(projection.episodeTitle, "Episode One")
        XCTAssertEqual(projection.showTitle, "Public Show")
        XCTAssertEqual(projection.durationSeconds, 420)
        XCTAssertEqual(projection.releaseDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertFalse(String(describing: projection).contains("secret-token"))
        XCTAssertFalse(String(describing: projection).contains("private-art"))
    }

    func test_privateUnknownCredentialsAndSegments_neverProject() {
        var privateFeed = item(); privateFeed.isPrivateFeed = true
        var unknownFeed = item(); unknownFeed.isPrivateFeed = nil
        var credentialed = item(); credentialed.authHeaders = ["Authorization": "secret"]
        var segment = item(); segment.startSec = 10; segment.endSec = 20
        let blocked = [privateFeed, unknownFeed, credentialed, segment,
                       item(feed: "https://user:pass@example.test/show"),
                       item(feed: "https://example.test/show?token=secret")]
        for candidate in blocked {
            XCTAssertNil(NowPlayingRelevanceSnapshot(item: candidate), "Blocked feed \(candidate.podcastUrl)")
        }
    }

    func test_selectionChangesSynchronouslyBeforeSinkWork() {
        let sink = RecordingRelevanceSink()
        let lifecycle = NowPlayingRelevanceLifecycle(sink: sink)
        lifecycle.setCurrent(item(id: "first"))
        XCTAssertEqual(lifecycle.selected?.episodeID, "https://example.test/show|first")
        lifecycle.setCurrent(item(id: "second"))
        XCTAssertEqual(lifecycle.selected?.episodeID, "https://example.test/show|second")
        lifecycle.clear()
        XCTAssertNil(lifecycle.selected)
    }

    func test_inFlightOlderUpdateCannotRepublishAfterClear() async {
        let sink = RecordingRelevanceSink(blockFirstUpdate: true)
        let lifecycle = NowPlayingRelevanceLifecycle(sink: sink)
        lifecycle.setCurrent(item(id: "first"))
        guard await sink.waitForFirstUpdate() else {
            XCTFail("The first relevance update never started")
            return
        }
        lifecycle.setCurrent(item(id: "second"))
        lifecycle.clear()
        XCTAssertNil(lifecycle.selected)
        await sink.releaseFirstUpdate()
        let events = await sink.waitForEventCount(3)
        XCTAssertEqual(events, [.clear, .update("https://example.test/show|first"), .clear])
    }

    func test_episodeSwitchClearsOldContextBeforeNewUpdate() async {
        let sink = RecordingRelevanceSink()
        let lifecycle = NowPlayingRelevanceLifecycle(sink: sink)
        lifecycle.setCurrent(item(id: "first"))
        _ = await sink.waitForEventCount(2)
        lifecycle.setCurrent(item(id: "second"))
        let events = await sink.waitForEventCount(4)
        XCTAssertEqual(events, [.clear, .update("https://example.test/show|first"),
                                .clear, .update("https://example.test/show|second")])
    }

    func test_failedClearWithNewerSelection_retriesClearBeforePublishingNewEpisode() async {
        let sink = FailingClearRelevanceSink()
        let lifecycle = NowPlayingRelevanceLifecycle(sink: sink)
        lifecycle.setCurrent(item(id: "first"))
        guard await sink.waitForFirstClear() else {
            XCTFail("The first relevance clear never started")
            return
        }
        lifecycle.setCurrent(item(id: "second"))
        XCTAssertEqual(lifecycle.selected?.episodeID, "https://example.test/show|second")
        await sink.releaseFirstClear()
        let events = await sink.waitForEventCount(3)
        XCTAssertEqual(events, [.clear, .clear, .update("https://example.test/show|second")])
    }
}

private actor RecordingRelevanceSink: NowPlayingRelevanceSink {
    enum Event: Equatable {
        case clear
        case update(String)
    }

    private var events: [Event] = []
    private let blockFirstUpdate: Bool
    private var firstUpdateStarted = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    init(blockFirstUpdate: Bool = false) { self.blockFirstUpdate = blockFirstUpdate }

    func update(_ snapshot: NowPlayingRelevanceSnapshot) async throws {
        append(.update(snapshot.episodeID))
        if blockFirstUpdate && !firstUpdateStarted {
            firstUpdateStarted = true
            await withCheckedContinuation { releaseWaiter = $0 }
        }
    }

    func clear() async throws { append(.clear) }

    func waitForFirstUpdate() async -> Bool {
        for _ in 0..<10_000 {
            if firstUpdateStarted { return true }
            await Task.yield()
        }
        return false
    }

    func releaseFirstUpdate() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func waitForEventCount(_ count: Int) async -> [Event] {
        for _ in 0..<10_000 {
            if events.count >= count { return events }
            await Task.yield()
        }
        return events
    }

    private func append(_ event: Event) {
        events.append(event)
    }
}

private actor FailingClearRelevanceSink: NowPlayingRelevanceSink {
    enum Event: Equatable {
        case clear
        case update(String)
    }

    private enum TestError: Error { case firstClear }
    private var events: [Event] = []
    private var firstClearStarted = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func clear() async throws {
        events.append(.clear)
        if !firstClearStarted {
            firstClearStarted = true
            await withCheckedContinuation { releaseWaiter = $0 }
            throw TestError.firstClear
        }
    }

    func update(_ snapshot: NowPlayingRelevanceSnapshot) async throws {
        events.append(.update(snapshot.episodeID))
    }

    func waitForFirstClear() async -> Bool {
        for _ in 0..<10_000 {
            if firstClearStarted { return true }
            await Task.yield()
        }
        return false
    }

    func releaseFirstClear() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func waitForEventCount(_ count: Int) async -> [Event] {
        for _ in 0..<10_000 {
            if events.count >= count { return events }
            await Task.yield()
        }
        return events
    }
}
