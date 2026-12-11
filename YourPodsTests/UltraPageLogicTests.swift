import SwiftData
import XCTest
@testable import YourPods

/// The Ultra page's lists (ported from the web's `UltraPage.tsx` and its test): which
/// requests are being worked on, which were settled, which podcasts the Automatic section draws, and when the page is a first visit.
/// Pure functions of the store's reads; no store, clock or defaults.
final class UltraPageLogicTests: XCTestCase {

    private static let feedUrl = "https://feeds.example.com/show.xml"

    private func fixtureRequests() throws -> [UltraRequest] {
        try JSONDecoder().decode(UltraRequestsAnswer.self, from: UltraFixtures.data("ultra-requests-response")).requests
    }

    private func fixtureFollows() throws -> [UltraFollow] {
        try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
    }

    private func request(_ id: String, _ state: UltraState) -> UltraRequest {
        UltraRequest(id: id, feedUrl: Self.feedUrl, guid: id, enclosureUrl: nil, title: id, state: state, stage: nil,
                     delayed: nil, reason: nil, source: "tap", createdAt: nil, settledAt: nil, charged: nil, cacheHit: nil)
    }

    private func follow(_ feedUrl: String) -> UltraFollow {
        UltraFollow(feedUrl: feedUrl, createdAt: nil, pausedSince: nil)
    }

    private func sections(requests: [UltraRequest] = [], follows: [UltraFollow] = [], drawn: [String] = [],
                          requestsLoaded: Bool = true, followsLoaded: Bool = true) -> UltraPageSections {
        UltraPageSections.build(requests: requests, follows: follows, drawn: drawn,
                                requestsLoaded: requestsLoaded, followsLoaded: followsLoaded)
    }

    // MARK: - The request lists

    func test_sections_overTheRequestsFixture() throws {
        let built = sections(requests: try fixtureRequests(), follows: try fixtureFollows())
        XCTAssertEqual(built.working.map(\.guid), ["ep-411"], "one request is processing")
        XCTAssertEqual(built.working.map(\.id), ["4f1d2c3b-0a9e-4b8d-9c7f-6e5d4c3b2a10"])
        XCTAssertEqual(built.recent.map(\.id), ["8a7b6c5d-4e3f-4a2b-8c1d-0e9f8a7b6c5d", "2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e",
                                                  "6e5d4c3b-2a19-4087-b6a5-94837261f0e1"],
                       "ready and failed rows, in the server's order (412, 410, 409)")
        XCTAssertFalse(built.firstVisit)
    }

    func test_EDGE_unavailableAndUnknownStates_areInNeitherList() {
        let list = [request("a", .unavailable), request("b", .unknown("paused")), request("c", .available),
                    request("d", .processing), request("e", .ready), request("f", .failed)]
        let built = sections(requests: list)
        XCTAssertEqual(built.working.map(\.id), ["d"])
        XCTAssertEqual(built.recent.map(\.id), ["e", "f"], "only a settled request is recent; a state this build does not know is shown nowhere")
    }

    // MARK: - The first visit

    func test_EDGE_firstVisit_needsBothListsAnsweredAndEmpty() {
        let rows: [(why: String, built: UltraPageSections, expected: Bool)] = [
            ("both answered, nothing in either", sections(), true),
            ("the requests read has not arrived", sections(requestsLoaded: false), false),
            ("the follows read has not arrived", sections(followsLoaded: false), false),
            ("a podcast is automatic", sections(follows: [follow(Self.feedUrl)]), false),
            ("a request exists", sections(requests: [request("a", .ready)]), false),
            ("a switched-off row is still drawn on this visit", sections(drawn: [Self.feedUrl]), false),
        ]
        for row in rows {
            XCTAssertEqual(row.built.firstVisit, row.expected, row.why)
        }
    }

    // MARK: - The Automatic rows

    func test_autoFeeds_keepASwitchedOffRowInPlace_andAppendNewFollowsByFeedKey() {
        let a = "https://feeds.example.com/a.xml", b = "https://feeds.example.com/b.xml", c = "https://feeds.example.com/c.xml"
        XCTAssertEqual(UltraPageSections.drawn([a, b], adding: [follow(b)]), [a, b], "a drawn row stays, whether or not it is still followed")
        XCTAssertEqual(UltraPageSections.drawn([a], adding: [follow("HTTP://Feeds.example.com/a.xml/"), follow(c)]), [a, c],
                       "another spelling of a drawn address is the same row")
        XCTAssertEqual(UltraPageSections.drawn([], adding: [follow(b), follow(a)]), [b, a], "follows are appended in the server's order")
        XCTAssertEqual(UltraPageSections.drawn([], adding: [follow(a), follow("https://FEEDS.example.com/a.xml")]), [a],
                       "EDGE: two spellings in one answer draw one row")
        XCTAssertEqual(UltraPageSections.drawn([], adding: [follow("not a feed")]), ["not a feed"], "an address with no key is kept as it is")
        XCTAssertEqual(sections(follows: [follow(c)], drawn: [a, b]).autoFeeds, [a, b, c],
                       "the page draws a follow the state has not recorded yet, after the rows already drawn")
    }

    // MARK: - A podcast with no library title

    /// A podcast is named by the library's title, then the server's `podcastTitle`, then the feed's host. A
    /// blank one is skipped.
    func test_podcastName_isTheLibrarysTitle_thenTheServers_thenTheHost() {
        let feed = "https://feeds.example.com/show.xml?token=abc"
        let rows: [(library: String?, served: String?, want: String?)] = [
            ("Deep Frontier (mine)", "Deep Frontier", "Deep Frontier (mine)"),
            (nil, "Deep Frontier", "Deep Frontier"),
            ("  ", "Deep Frontier", "Deep Frontier"),
            (nil, nil, "feeds.example.com"),
            ("", " ", "feeds.example.com"),
        ]
        for row in rows {
            XCTAssertEqual(UltraPageSections.podcastName(library: row.library, served: row.served, feedUrl: feed), row.want,
                           "\(String(describing: row.library)) / \(String(describing: row.served))")
        }
        XCTAssertNil(UltraPageSections.podcastName(library: nil, served: nil, feedUrl: "not a url"))
    }

    func test_host_namesAFeedByItsHostOnly() {
        XCTAssertEqual(UltraPageSections.host(of: "https://feeds.example.com/show.xml?token=abc"), "feeds.example.com")
        XCTAssertEqual(UltraPageSections.host(of: "https://user:secret@feeds.example.com:8443/private/path"), "feeds.example.com",
                       "never the credentials, the port or the path")
        XCTAssertNil(UltraPageSections.host(of: "not a url"))
        XCTAssertNil(UltraPageSections.host(of: ""))
        XCTAssertNil(UltraPageSections.host(of: "feeds.example.com/show.xml"), "an address with no scheme has no host that can be read")
    }
    // MARK: - The request rows' words

    private func request(_ state: UltraState, title: String? = "412: The Long Road", stage: String? = nil, delayed: Bool? = nil,
                         reason: String? = nil, cacheHit: Bool? = nil) -> UltraRequest {
        UltraRequest(id: "r", feedUrl: Self.feedUrl, guid: "g", enclosureUrl: nil, title: title, state: state, stage: stage,
                     delayed: delayed, reason: reason, source: "tap", createdAt: nil, settledAt: nil, charged: nil, cacheHit: cacheHit)
    }

    func test_rowTitle_isTheEpisodeTitle_orUntitled() {
        XCTAssertEqual(UltraPageCopy.rowTitle(request(.ready)), "412: The Long Road")
        for blank: String? in [nil, "", "  \n"] {
            XCTAssertEqual(UltraPageCopy.rowTitle(request(.ready, title: blank)), "Untitled episode", "[\(blank ?? "nil")]")
        }
    }

    func test_workingLine_isLibraryTitle_stageWord_andTheSlowSentenceWhenDelayed() {
        let slow = UltraCardCopy.slow
        XCTAssertEqual(UltraPageCopy.workingLine(podcast: "Show", request: request(.processing, stage: "transcribing")), "Show · Transcribing")
        XCTAssertEqual(UltraPageCopy.workingLine(podcast: "Show", request: request(.processing, stage: "analysing", delayed: true)),
                       "Show · Analysing · \(slow)")
        XCTAssertEqual(UltraPageCopy.workingLine(podcast: nil, request: request(.processing, stage: nil)), "Queued",
                       "a podcast outside the library is not named, and a request with no stage is queued")
        XCTAssertEqual(UltraPageCopy.workingLine(podcast: nil, request: request(.processing, stage: "someday", delayed: false)), "Queued")
    }

    func test_recentLine_saysWhatItCost_orWhyItFailedAndThatItWasNotCharged() {
        XCTAssertEqual(UltraPageCopy.recentLine(podcast: "Show", request: request(.ready, cacheHit: true)), "Show · Already processed")
        XCTAssertEqual(UltraPageCopy.recentLine(podcast: "Show", request: request(.ready, cacheHit: false)), "Show · Processed")
        XCTAssertEqual(UltraPageCopy.recentLine(podcast: nil, request: request(.ready)), "Processed")
        XCTAssertEqual(UltraPageCopy.recentLine(podcast: "Show", request: request(.failed, reason: "enclosure_unavailable")),
                       "Show · The podcast's server refused our download. Not charged")
        XCTAssertEqual(UltraPageCopy.recentLine(podcast: nil, request: request(.failed, reason: nil)),
                       "Something went wrong while processing this episode. Not charged", "an absent reason reads as the generic sentence")
        XCTAssertEqual(UltraPageCopy.autoUsed(count: 3), "This period: 3 processed")
        XCTAssertEqual(UltraPageCopy.note.contains("%"), false)
    }

    // MARK: - A row opens its own feed's episode

    func test_EDGE_aRowResolvesOnlyToItsOwnFeedsEpisode() {
        let feed = "http://FEEDS.example.com/show.xml/"
        XCTAssertTrue(UltraPageSections.resolvesToItsOwnFeed(podcastUrl: Self.feedUrl, requestFeedUrl: feed),
                      "one address in two spellings (scheme, host case, trailing slash) is one feed")
        XCTAssertFalse(UltraPageSections.resolvesToItsOwnFeed(podcastUrl: "https://feeds.example.com/other.xml", requestFeedUrl: feed),
                       "another feed's copy of the same guid is not this request's episode")
        XCTAssertFalse(UltraPageSections.resolvesToItsOwnFeed(podcastUrl: "not a url", requestFeedUrl: feed), "no key for the podcast")
        XCTAssertFalse(UltraPageSections.resolvesToItsOwnFeed(podcastUrl: Self.feedUrl, requestFeedUrl: "not a url"), "no key for the request")
        XCTAssertFalse(UltraPageSections.resolvesToItsOwnFeed(podcastUrl: "not a url", requestFeedUrl: "not a url"), "two unreadable addresses are not equal")
    }

    func test_isQueued_matchesTheTrimmedGuid() {
        let padded = UltraRequest(id: "r", feedUrl: Self.feedUrl, guid: " ep-412 ", enclosureUrl: nil, title: nil, state: .ready, stage: nil,
                                  delayed: nil, reason: nil, source: nil, createdAt: nil, settledAt: nil, charged: nil, cacheHit: nil)
        XCTAssertTrue(UltraPageSections.isQueued(padded, queuedGuids: ["ep-412"]))
        XCTAssertFalse(UltraPageSections.isQueued(padded, queuedGuids: ["ep-413"]))
        XCTAssertFalse(UltraPageSections.isQueued(padded, queuedGuids: []))
        let blank = UltraRequest(id: "r", feedUrl: Self.feedUrl, guid: "  ", enclosureUrl: nil, title: nil, state: .ready, stage: nil,
                                 delayed: nil, reason: nil, source: nil, createdAt: nil, settledAt: nil, charged: nil, cacheHit: nil)
        XCTAssertFalse(UltraPageSections.isQueued(blank, queuedGuids: [""]), "a request with no guid is never in Up Next")
        XCTAssertEqual(UltraPageSections.lookupGuid(padded), "ep-412", "the lookup asks for the same trimmed guid")
    }

    /// A library podcast whose stored title is empty is listed, but must not be named, so the line never
    /// opens with a separator.
    func test_EDGE_aLibraryPodcastWithAnEmptyTitle_isNotNamedInTheRowsLine() {
        for blank in ["", "  ", "\n"] {
            XCTAssertEqual(UltraPageCopy.recentLine(podcast: blank, request: request(.ready, cacheHit: false)), "Processed", "[\(blank)]")
            XCTAssertEqual(UltraPageCopy.workingLine(podcast: blank, request: request(.processing, stage: nil)), "Queued", "[\(blank)]")
        }
    }

    func test_theRowFailureLines_areTheCatalogsSentences() {
        XCTAssertEqual(UltraPageCopy.cannotOpen, "Couldn't open that episode. Try again from its podcast.")
        XCTAssertEqual(UltraPageCopy.addFailed, "Couldn't add that episode to Up Next.")
    }
}

/// The page's Add to Up Next reports what happened to the queue, not what it asked for: `PlayerManager.addToQueue` returns Void and does
/// nothing for an episode with no audio address.
@MainActor
final class UltraPageAddToUpNextTests: XCTestCase {
    private var container: ModelContainer!
    private var player: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] { UserDefaults.standard.removeObject(forKey: key) }
        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        player = PlayerManager(audioManager: AudioManager())
    }

    override func tearDown() async throws {
        player = nil
        container = nil
        for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] { UserDefaults.standard.removeObject(forKey: key) }
        try await super.tearDown()
    }

    private func episode(guid: String, audioUrl: String?) -> Episode {
        let podcast = Podcast(url: "https://feeds.example.com/show.xml", title: "Show")
        container.mainContext.insert(podcast)
        let episode = Episode(guid: guid, title: guid, audioUrl: audioUrl, pubDate: Date(), durationSeconds: 600, podcast: podcast)
        container.mainContext.insert(episode)
        return episode
    }

    func test_addOutcomeWaitsForParkedRestore_andReportsTheAppliedQueue() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let gate = SnapshotTestGate()
        let audio = AudioManager(queueDefaults: fixture.defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL, beforeLoad: { await gate.park() }))
        player = PlayerManager(audioManager: audio)
        let playable = episode(guid: "parked-ultra", audioUrl: "https://example.com/parked-ultra.mp3")
        let commandID = UUID()
        var waited = false, finished = false
        var added: Bool?
        audio.queueRestorationWaitObserver = { if UltraQueueCommand.id == commandID { waited = true } }
        let adding = Task {
            await UltraQueueCommand.$id.withValue(commandID) {
                do { added = try await UltraPageSections.addToUpNext(playable, player: self.player) }
                catch { XCTFail("valid parked queue must eventually add: \(error)") }
                finished = true
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !waited && !finished && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(waited || finished, "operation must reach an observable boundary")
        XCTAssertFalse(finished, "the page must not announce failure while its deferred add is still pending")
        XCTAssertTrue(audio.queue.isEmpty)
        await gate.release()
        await adding.value
        XCTAssertEqual(added, true, "the outcome describes the actual applied add")
        XCTAssertTrue(player.queuedEpisodeGuids.contains(playable.guid))
        _ = try await audio.flushQueuePersistence()
    }

    func test_addThrowsAfterFailedRestore_withoutApplyingOrOverwritingTheQueue() async throws {
        let fixture = try AudioPersistenceFixture()
        defer { try? fixture.cleanUp() }
        let corrupt = Data("unreadable authoritative queue".utf8)
        try corrupt.write(to: fixture.fileURL)
        let audio = AudioManager(queueDefaults: fixture.defaults,
            queueSnapshotStore: QueueSnapshotStore(fileURL: fixture.fileURL))
        player = PlayerManager(audioManager: audio)
        do { try await audio.awaitQueueRestoration(); XCTFail("corrupt fixture must fail") } catch { }
        let playable = episode(guid: "failed-ultra", audioUrl: "https://example.com/failed-ultra.mp3")
        do {
            _ = try await UltraPageSections.addToUpNext(playable, player: player)
            XCTFail("a failed restore must propagate failure, not return a queue membership guess")
        } catch { }
        XCTAssertTrue(audio.queue.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.fileURL), corrupt)
    }

    func test_EDGE_anEpisodeWithNoAudioAddress_isNotAdded_andTheOutcomeSaysSo() async throws {
        let silent = episode(guid: "ep-silent", audioUrl: nil)
        let added = try await UltraPageSections.addToUpNext(silent, player: player)
        XCTAssertFalse(added)
        XCTAssertFalse(player.queuedEpisodeGuids.contains("ep-silent"))
    }

    func test_anEpisodeWithAudio_isAppended_andTheOutcomeSaysSo() async throws {
        let playable = episode(guid: "ep-412", audioUrl: "https://example.com/ep412.mp3")
        let added = try await UltraPageSections.addToUpNext(playable, player: player)
        XCTAssertTrue(added)
        XCTAssertTrue(player.queuedEpisodeGuids.contains("ep-412"))
    }
}

private enum UltraQueueCommand { @TaskLocal static var id: UUID? }
