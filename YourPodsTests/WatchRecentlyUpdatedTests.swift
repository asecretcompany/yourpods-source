import XCTest
import SwiftData
import WatchConnectivity
@testable import YourPods

/// Tests for the Recently Updated watch feature — verifies the iOS→Watch data pipeline
/// sends correct episode data for the watch's Recently Updated section.
@MainActor
final class WatchRecentlyUpdatedTests: XCTestCase {
    
    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var watchService: WatchService!
    private var mockSession: MockWatchSession!
    /// Held here because `WatchService.settingsManager` is weak.
    private var settings: SettingsManager?
    private var settingsSuite: String?
    
    private let testProfileId = "test-profile-watch-recent"
    
    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        
        manager = PodcastManager(modelContext: context)
        
        watchService = WatchService.shared
        mockSession = MockWatchSession()
        watchService.session = mockSession
        watchService.podcastManager = manager
        // The shared service may still hold the app's real settings: the rows read the global P3 setting from it.
        watchService.settingsManager = nil
    }
    
    override func tearDown() async throws {
        clearTestDefaults()
        watchService.settingsManager = nil
        settings = nil
        if let settingsSuite { UserDefaults().removePersistentDomain(forName: settingsSuite) }
        settingsSuite = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }
    
    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
    
    // MARK: - Helpers
    
    @discardableResult
    private func insertPodcast(
        url: String = "https://example.com/feed",
        title: String = "Test Podcast",
        logoUrl: String? = nil,
        episodes: [(guid: String, title: String, pubDate: Date?, isPlayed: Bool, isInteracted: Bool, audioUrl: String?)] = []
    ) -> Podcast {
        let podcast = Podcast(url: url, title: title, logoUrl: logoUrl)
        context.insert(podcast)
        
        for ep in episodes {
            let episode = Episode(
                guid: ep.guid,
                title: ep.title,
                audioUrl: ep.audioUrl ?? "https://example.com/\(ep.guid).mp3",
                pubDate: ep.pubDate,
                durationSeconds: 3600,
                podcast: podcast
            )
            episode.isPlayed = ep.isPlayed
            episode.isInteracted = ep.isInteracted
            context.insert(episode)
        }
        
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        
        return podcast
    }
    
    // MARK: - Tests
    
    func test_openRecentScreenRequestsFreshRowsWhenThePhoneBecomesReachable() throws {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(contentsOf: repoRoot.appendingPathComponent("YourPodsWatch/WatchRecentlyUpdatedView.swift"),
                              encoding: .utf8)
        let start = try XCTUnwrap(view.range(of: ".onChange(of: sessionManager.isPhoneReachable)"),
                                  "An open Recent screen must observe connection changes as well as its first appearance.")
        let end = try XCTUnwrap(view.range(of: "\n        }", range: start.upperBound..<view.endIndex))
        let callback = view[start.upperBound..<end.lowerBound]
        XCTAssertTrue(callback.contains("guard reachable else { return }"))
        XCTAssertTrue(callback.contains("sessionManager.requestRecentEpisodes()"))
    }

    func test_reconnectRequestCanReplacePreviouslyPopulatedRowsWithAnEmptyList() throws {
        let podcast = insertPodcast(episodes: [
            ("recent", "Recent episode", Date(), false, false, nil)
        ])
        watchService.sendRecentEpisodes()
        XCTAssertEqual(recentRows().compactMap { $0["guid"] as? String }, ["recent"])

        mockSession.isReachable = false
        try XCTUnwrap(podcast.episodes.first).isPlayed = true
        try context.save()
        watchService.sendRecentEpisodes()
        XCTAssertEqual(mockSession.sentMessages.count, 1)

        mockSession.isReachable = true
        watchService.sendRecentEpisodes()
        XCTAssertEqual(mockSession.sentMessages.count, 2)
        let replacement = try XCTUnwrap(mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]])
        XCTAssertTrue(replacement.isEmpty, "The phone must send an empty array to clear the Watch's existing rows.")
    }

    func test_recentEpisodesPushReplacesARowWhenAnOverrideChangesAtTheSameCount() async throws {
        let suite = "WatchLiveRecentLimits-\(UUID())"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        let preferences = SettingsManager(defaults: isolatedDefaults)
        preferences.recentlyUpdatedPerPodcastLimit = 1
        let dailyURL = "https://daily.example/feed"
        let weeklyURL = "https://weekly.example/feed"
        preferences.setRecentlyUpdatedLimitOverride(2, for: dailyURL)
        preferences.setRecentlyUpdatedLimitOverride(2, for: weeklyURL)
        watchService.settingsManager = preferences

        let now = Date()
        for (feed, name, daysAgo) in [(dailyURL, "daily", 0), (weeklyURL, "weekly", 7)] {
            insertPodcast(url: feed, episodes: (0..<3).map { index in
                ("\(name)-\(index)", name, now.addingTimeInterval(TimeInterval(-(daysAgo + index) * 86_400)), false, false, nil)
            })
        }
        for index in 0..<7 {
            let feed = "https://syndicated-\(index).example/feed"
            insertPodcast(url: feed, episodes: [
                ("syndicated-\(index)", "Syndicated", now.addingTimeInterval(TimeInterval(-(10 + index) * 86_400)), false, false, nil)
            ])
        }

        watchService.startObservingRecentEpisodeInputs()
        watchService.sendRecentEpisodes()
        let before = recentRows().compactMap { $0["guid"] as? String }
        XCTAssertEqual(before, ["daily-0", "daily-1", "weekly-0"] + (0..<7).map { "syndicated-\($0)" })
        preferences.setRecentlyUpdatedLimitOverride(nil, for: dailyURL)

        let expected = ["daily-0", "weekly-0", "weekly-1"] + (0..<7).map { "syndicated-\($0)" }
        for _ in 0..<1_000 {
            if recentRows().compactMap({ $0["guid"] as? String }) == expected { break }
            await Task.yield()
        }
        XCTAssertEqual(recentRows().compactMap { $0["guid"] as? String }, expected)
    }

    func test_sendRecentEpisodes_appliesThePhoneTotalAndPerFeedCap() throws {
        let suite = "WatchRecentLimits-\(UUID())"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        let preferences = SettingsManager(defaults: isolatedDefaults)
        preferences.recentlyUpdatedLimit = 9
        preferences.recentlyUpdatedPerPodcastLimit = 1
        preferences.setRecentlyUpdatedLimitOverride(2, for: "https://daily.example/feed")
        watchService.settingsManager = preferences
        let now = Date()
        insertPodcast(url: "https://daily.example/feed", episodes: (0..<4).map {
            ("daily-\($0)", "Daily \($0)", now.addingTimeInterval(TimeInterval(-$0 * 3_600)), false, false, nil)
        })
        for number in 0..<8 {
            insertPodcast(url: "https://weekly-\(number).example/feed", episodes: [
                ("weekly-\(number)", "Weekly \(number)", now.addingTimeInterval(TimeInterval(-(number + 4) * 3_600)), false, false, nil)
            ])
        }

        watchService.sendRecentEpisodes()

        XCTAssertEqual(recentRows().compactMap { $0["guid"] as? String },
                       ["daily-0"] + (0..<8).map { "weekly-\($0)" })
    }

    func test_sendRecentEpisodes_sendsMaximum10Episodes() {
        let now = Date()
        for index in 1...15 {
            insertPodcast(url: "https://example.com/feed-\(index)", episodes: [
                ("ep-\(index)", "Episode \(index)", now.addingTimeInterval(TimeInterval(-index * 3_600)), false, false, nil)
            ])
        }

        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN
        guard let recentEpisodes = mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]] else {
            XCTFail("recent_episodes key missing from sent message")
            return
        }
        
        XCTAssertEqual(recentEpisodes.count, 10, "Should limit to 10 episodes for watch resource constraints")
    }
    
    func test_sendRecentEpisodes_sortedByPubDateDescending() {
        // GIVEN: Episodes with known dates
        insertPodcast(episodes: [
            (guid: "old", title: "Old Episode", pubDate: Date().addingTimeInterval(-86400), isPlayed: false, isInteracted: false, audioUrl: nil),
            (guid: "new", title: "New Episode", pubDate: Date().addingTimeInterval(-3600), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        insertPodcast(url: "https://example.com/second-feed", episodes: [
            (guid: "mid", title: "Mid Episode", pubDate: Date().addingTimeInterval(-43200),
             isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN: Newest first
        guard let recentEpisodes = mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]] else {
            XCTFail("recent_episodes key missing from sent message")
            return
        }
        
        XCTAssertEqual(recentEpisodes.count, 3)
        XCTAssertEqual(recentEpisodes[0]["guid"] as? String, "new")
        XCTAssertEqual(recentEpisodes[1]["guid"] as? String, "mid")
        XCTAssertEqual(recentEpisodes[2]["guid"] as? String, "old")
    }
    
    func test_sendRecentEpisodes_excludesPlayedEpisodes() {
        // GIVEN: A mix of played and unplayed episodes
        insertPodcast(episodes: [
            (guid: "played", title: "Played Episode", pubDate: Date(), isPlayed: true, isInteracted: false, audioUrl: nil),
            (guid: "unplayed", title: "Unplayed Episode", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN: Only unplayed episodes
        guard let recentEpisodes = mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]] else {
            XCTFail("recent_episodes key missing from sent message")
            return
        }
        
        XCTAssertEqual(recentEpisodes.count, 1)
        XCTAssertEqual(recentEpisodes[0]["guid"] as? String, "unplayed")
    }
    
    func test_sendRecentEpisodes_excludesInteractedEpisodes() {
        // GIVEN: An interacted episode
        insertPodcast(episodes: [
            (guid: "interacted", title: "Interacted Episode", pubDate: Date(), isPlayed: false, isInteracted: true, audioUrl: nil),
            (guid: "fresh", title: "Fresh Episode", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN
        guard let recentEpisodes = mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]] else {
            XCTFail("recent_episodes key missing from sent message")
            return
        }
        
        XCTAssertEqual(recentEpisodes.count, 1)
        XCTAssertEqual(recentEpisodes[0]["guid"] as? String, "fresh")
    }
    
    func test_sendRecentEpisodes_includesPodcastMetadata() {
        // GIVEN: An episode from a podcast with artwork
        insertPodcast(
            title: "Metadata Pod",
            logoUrl: "https://example.com/podcast-art.jpg",
            episodes: [
                (guid: "meta-ep", title: "Meta Episode", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: "https://example.com/meta.mp3"),
            ]
        )
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN: Contains podcast metadata
        guard let recentEpisodes = mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]],
              let first = recentEpisodes.first else {
            XCTFail("recent_episodes key missing from sent message")
            return
        }
        
        XCTAssertEqual(first["podcastTitle"] as? String, "Metadata Pod")
        XCTAssertEqual(first["podcastArtUri"] as? String, "https://example.com/podcast-art.jpg")
        XCTAssertNotNil(first["pubDate"] as? String, "pubDate should be included as ISO8601 string")
    }
    
    func test_sendRecentEpisodes_crossPodcast() {
        // GIVEN: Episodes from multiple podcasts
        insertPodcast(
            url: "https://example.com/a",
            title: "Podcast A",
            episodes: [
                (guid: "a-ep", title: "Episode from A", pubDate: Date().addingTimeInterval(-3600), isPlayed: false, isInteracted: false, audioUrl: nil),
            ]
        )
        insertPodcast(
            url: "https://example.com/b",
            title: "Podcast B",
            episodes: [
                (guid: "b-ep", title: "Episode from B", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: nil),
            ]
        )
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN: Contains episodes from both podcasts, sorted by date
        guard let recentEpisodes = mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]] else {
            XCTFail("recent_episodes key missing from sent message")
            return
        }
        
        XCTAssertEqual(recentEpisodes.count, 2)
        XCTAssertEqual(recentEpisodes[0]["guid"] as? String, "b-ep", "Newest episode should be first")
        XCTAssertEqual(recentEpisodes[0]["podcastTitle"] as? String, "Podcast B")
        XCTAssertEqual(recentEpisodes[1]["guid"] as? String, "a-ep")
        XCTAssertEqual(recentEpisodes[1]["podcastTitle"] as? String, "Podcast A")
    }
    
    func test_sendRecentEpisodes_notSentWhenUnpaired() {
        // GIVEN: Watch is not paired
        mockSession.isPaired = false
        
        insertPodcast(episodes: [
            (guid: "ep", title: "Episode", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN: No message sent
        XCTAssertNil(mockSession.lastSentMessage, "Should not send when watch is unpaired")
    }
    
    func test_sendRecentEpisodes_notSentWhenUnreachable() {
        // GIVEN: Watch is not reachable
        mockSession.isReachable = false
        
        insertPodcast(episodes: [
            (guid: "ep", title: "Episode", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        
        // WHEN
        watchService.sendRecentEpisodes()
        
        // THEN: No message sent
        XCTAssertNil(mockSession.lastSentMessage, "Should not send when watch is unreachable")
    }

    // MARK: - Library

    private func libraryMessages() -> [[[String: Any]]] {
        mockSession.sentMessages.compactMap { $0["library"] as? [[String: Any]] }
    }

    /// The old dedupe compared serialized JSON and recorded a library as delivered the moment it was
    /// handed to WCSession. Dictionary key order made that comparison a coin toss for a real library
    /// and exact for an empty one, so it saved nothing and could silence a repeat request.
    func test_syncLibrary_answersEveryRequest_evenWhenTheLibraryIsUnchanged() {
        // EDGE: an empty library serializes identically every time, so this half is deterministic.
        watchService.syncLibrary()
        watchService.syncLibrary()
        XCTAssertEqual(libraryMessages().count, 2, "an empty library is still the answer to a second request")

        insertPodcast(url: "https://example.com/library-repeat", title: "Repeat")
        watchService.syncLibrary()
        watchService.syncLibrary()
        XCTAssertEqual(libraryMessages().count, 4,
                       "syncLibrary only runs because the watch asked; an unchanged library is still the answer")
    }

    /// The phone's real reply, read by the decoder the watch runs. Each side's own test cannot
    /// catch the two disagreeing about the shape; this one can.
    func test_libraryReply_isReadByTheWatchDecoder() {
        // EDGE: no subscriptions is a real answer, so the watch clears its copy.
        XCTAssertEqual(WatchWireFormat.decodeLibraryReply(watchService.libraryReply()), .library([]))

        insertPodcast(url: "https://example.com/library-a", title: "Show A", logoUrl: "https://example.com/a.jpg")
        XCTAssertEqual(WatchWireFormat.decodeLibraryReply(watchService.libraryReply()),
                       .library([WatchWireFormat.LibraryItem(
                           feedUrl: "https://example.com/library-a", title: "Show A",
                           artUri: "https://example.com/a.jpg", author: "")]))

        // EDGE: no PodcastManager yet means the phone cannot answer; the watch must not read that as empty.
        watchService.podcastManager = nil
        XCTAssertEqual(WatchWireFormat.decodeLibraryReply(watchService.libraryReply()), .unavailable)
    }

    /// A reply reaches the watch even when the phone's `isReachable` has already dropped, and the watch
    /// learns of a lost reply through its error handler. The library must not also go out as a push.
    func test_requestLibrary_withReplyHandler_repliesWithTheLibrary_andDoesNotAlsoPushIt() async {
        insertPodcast(
            url: "https://example.com/library-reply", title: "Reply Show",
            episodes: [(guid: "reply-ep", title: "Fresh", pubDate: Date().addingTimeInterval(-3600),
                        isPlayed: false, isInteracted: false, audioUrl: nil)])
        mockSession.isReachable = false

        var reply: [String: Any]?
        let replied = expectation(description: "replied")
        watchService.session(WCSession.default, didReceiveMessage: ["command": "request_library"]) { response in
            reply = response
            replied.fulfill()
        }
        await fulfillment(of: [replied], timeout: 5)
        // Anything the request also queued on the main queue has run once this hop returns.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }

        guard case .library(let library) = WatchWireFormat.decodeLibraryReply(reply ?? [:]) else {
            return XCTFail("the reply must carry the library, got \(String(describing: reply))")
        }
        XCTAssertEqual(library.map(\.feedUrl), ["https://example.com/library-reply"])
        XCTAssertTrue(libraryMessages().isEmpty, "the reply is the delivery; a second copy is radio waste")
    }

    /// `request_library` has always refreshed Recently Updated too. The reply path keeps that.
    func test_requestLibrary_withReplyHandler_stillSendsRecentEpisodes() async {
        insertPodcast(
            url: "https://example.com/library-recents", title: "Recents Show",
            episodes: [(guid: "recents-ep", title: "Fresh", pubDate: Date().addingTimeInterval(-3600),
                        isPlayed: false, isInteracted: false, audioUrl: nil)])

        let replied = expectation(description: "replied")
        watchService.session(WCSession.default, didReceiveMessage: ["command": "request_library"]) { _ in
            replied.fulfill()
        }
        await fulfillment(of: [replied], timeout: 5)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }

        let recents = mockSession.sentMessages.compactMap { $0["recent_episodes"] as? [[String: Any]] }
        XCTAssertEqual(recents.last?.compactMap { $0["guid"] as? String }, ["recents-ep"])
    }

    // MARK: - Feed URL and P3-stripped enclosure (watch protected feeds)

    /// The watch's `settingsManager` for this test: an isolated suite, never `.standard`, with the global P3 setting.
    private func useGlobalP3(_ enabled: Bool) throws {
        if settings == nil {
            let suite = "watch-p3-\(UUID().uuidString)"
            settingsSuite = suite
            settings = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        }
        settings?.p3Enabled = enabled
        watchService.settingsManager = settings
    }

    private let trackedEnclosure = "https://dts.podtrac.com/redirect.mp3/cdn.example.com/episodes/ep1.mp3"

    private func recentRows() -> [[String: Any]] {
        mockSession.lastSentMessage?["recent_episodes"] as? [[String: Any]] ?? []
    }

    /// A show's own P3 setting wins; the global setting decides only a show with none. The same decision
    /// reaches all three surfaces that carry it: recent rows and feed rows strip the enclosure, library rows send the flag.
    /// Order is `DownloadRequest.make`'s: show setting, then global.
    func test_episodeRows_sendStrippedURL_perShowSetting_thenGlobal_table() throws {
        let stripped = TrackingURLStripper.strip(trackedEnclosure).url
        XCTAssertNotEqual(stripped, trackedEnclosure, "fixture: the stripper must change this URL, or the table proves nothing")

        let rows: [(showSetting: Bool?, global: Bool, expectStripped: Bool)] = [
            (true, false, true),
            (false, true, false),
            (nil, true, true),
            (nil, false, false),
        ]
        for (index, row) in rows.enumerated() {
            let label = "show \(String(describing: row.showSetting)), global \(row.global)"
            let feed = "https://example.com/p3-feed-\(index)"
            let guid = "p3-ep-\(index)"
            let podcast = insertPodcast(url: feed, episodes: [
                (guid: guid, title: "Ep", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: trackedEnclosure),
            ])
            // Set after the insert: a podcast outside a context reads as having no settings.
            var showSettings = PodcastSettings()
            showSettings.privacyMode = row.showSetting
            podcast.settings = showSettings
            try useGlobalP3(row.global)
            let expectedURL = row.expectStripped ? stripped : trackedEnclosure

            XCTAssertEqual(WatchService.effectivePrivacyMode(for: podcast, p3Default: row.global), row.expectStripped, label)

            watchService.sendRecentEpisodes()
            let recent = recentRows().first { $0["guid"] as? String == guid }
            XCTAssertEqual(recent?["audioUrl"] as? String, expectedURL, "recent row, \(label)")

            let privacyMode = WatchService.effectivePrivacyMode(for: podcast, p3Default: row.global)
            let feedRows = WatchService.episodesForFeedPayload(podcast.episodes, privacyMode: privacyMode)
            XCTAssertEqual(feedRows.first?["audioUrl"] as? String, expectedURL, "feed row, \(label)")

            let library = watchService.libraryReply()["library"] as? [[String: Any]] ?? []
            let libraryRow = library.first { $0["feedUrl"] as? String == feed }
            XCTAssertNotNil(libraryRow, "library row, \(label)")
            XCTAssertEqual(libraryRow?["privacyMode"] as? Bool ?? false, row.expectStripped, "library row, \(label)")
        }

        // EDGE: a row whose podcast is unknown follows the global setting.
        XCTAssertTrue(WatchService.effectivePrivacyMode(for: nil, p3Default: true))
        XCTAssertFalse(WatchService.effectivePrivacyMode(for: nil, p3Default: false))
    }

    /// Recent rows say which feed they belong to. Feed rows do not: `episodes_for_feed` sends up to 100 rows in one
    /// message and the watch stamps the feed it asked for.
    func test_recentRows_carryFeedUrl_feedRowsDoNot() {
        let feed = "https://example.com/feed-url-rows"
        let podcast = insertPodcast(url: feed, logoUrl: "https://example.com/logo.jpg", episodes: [
            (guid: "fu-ep", title: "Ep", pubDate: Date(), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])

        watchService.sendRecentEpisodes()
        XCTAssertEqual(recentRows().first?["feedUrl"] as? String, feed)

        let feedRows = WatchService.episodesForFeedPayload(podcast.episodes, privacyMode: false)
        XCTAssertEqual(feedRows.count, 1)
        XCTAssertNil(feedRows.first?["feedUrl"], "a feed row stays lean")

        let episode = podcast.episodes[0]
        XCTAssertNil(WatchService.episodeListItem(for: episode, podcast: podcast, includingPodcastArt: false).feedUrl,
                     "lean even when the caller passes the podcast")
        XCTAssertEqual(WatchService.episodeListItem(for: episode).feedUrl, feed,
                       "the podcast comes from the episode when the caller has none")
    }

    /// When a library is too big for one message the artwork is dropped from the end. A trimmed row is rebuilt, and the
    /// rebuild must keep the show's P3 flag.
    func test_libraryRows_carryP3Flag_evenWhenArtworkIsTrimmed() {
        let count = 300
        let items = (0..<count).map { index in
            WatchWireFormat.LibraryItem(
                feedUrl: "https://feeds.example.com/show-\(index)/feed.xml", title: "A Show \(index)",
                artUri: "https://images.example-cdn.com/podcasts/\(index)/3000x3000/" + String(repeating: "cover-", count: 20) + ".jpg",
                author: "Network \(index)", privacyMode: index % 3 == 0)
        }

        let rows = WatchService.fittedLibrary(items)

        XCTAssertEqual(rows.count, count, "every show fits once the artwork is trimmed")
        let trimmed = rows.indices.filter { rows[$0]["artUri"] as? String == "" }
        XCTAssertFalse(trimmed.isEmpty, "fixture: the artwork-trim branch must run, or the test proves nothing")
        for index in rows.indices {
            XCTAssertEqual(rows[index]["privacyMode"] as? Bool ?? false, index % 3 == 0,
                           "row \(index), \(trimmed.contains(index) ? "trimmed" : "with artwork")")
        }
    }

    func test_libraryReply_groupsOnlyKnownProfileFoldersAndKeepsEveryShow() {
        let preferences = SettingsManager()
        settings = preferences
        watchService.settingsManager = preferences
        let first = insertPodcast(url: "https://example.com/one", title: "One")
        let second = insertPodcast(url: "https://example.com/two", title: "Two")
        let third = insertPodcast(url: "https://example.com/three", title: "Three")
        let foreign = insertPodcast(url: "https://example.com/four", title: "Four")
        PodcastGroup.saveGroups([.init(id: "a", name: "News", sortOrder: 1),
                                 .init(id: "b", name: "News", sortOrder: 2)], forProfileId: testProfileId)
        defer { UserDefaults.standard.removeObject(forKey: "podcastGroups_\(testProfileId)") }
        first.groupId = "a"
        second.groupId = "b"
        third.groupId = nil
        foreign.groupId = "other-profile"
        let rows = watchService.libraryReply()["library"] as? [[String: Any]] ?? []
        let byURL = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            (row["feedUrl"] as? String).map { ($0, row) }
        })
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(byURL[first.url]?["folderId"] as? String, "a")
        XCTAssertEqual(byURL[second.url]?["folderId"] as? String, "b")
        XCTAssertEqual(byURL[first.url]?["folderName"] as? String, "News")
        XCTAssertEqual(byURL[second.url]?["folderOrder"] as? Int, 2)
        XCTAssertNil(byURL[third.url]?["folderId"])
        XCTAssertNil(byURL[foreign.url]?["folderId"])
    }

    func test_libraryRows_keepFolderMetadataWhenArtworkIsTrimmed() {
        let items = (0..<300).map { index in
            WatchWireFormat.decodeLibraryItem([
                "feedUrl": "https://example.com/\(index)", "title": "Show \(index)",
                "artUri": "https://example.com/" + String(repeating: "artwork", count: 30),
                "folderId": index.isMultiple(of: 2) ? "one" : "two",
                "folderName": "News", "folderOrder": index.isMultiple(of: 2) ? 0 : 1
            ])!
        }
        let rows = WatchService.fittedLibrary(items)
        XCTAssertEqual(rows.count, items.count)
        XCTAssertTrue(rows.contains { $0["artUri"] as? String == "" })
        for (index, row) in rows.enumerated() {
            XCTAssertEqual(row["folderId"] as? String, index.isMultiple(of: 2) ? "one" : "two")
            XCTAssertEqual(row["folderName"] as? String, "News")
            XCTAssertEqual(row["folderOrder"] as? Int, index.isMultiple(of: 2) ? 0 : 1)
        }
    }

    func test_libraryRows_dropOptionalFoldersBeforeDroppingShows() {
        let items = (0..<450).map { index in
            WatchWireFormat.LibraryItem(
                feedUrl: "https://example.com/\(index)", title: "Show \(index)", artUri: nil, author: "",
                folderId: "id-\(index)-" + String(repeating: "x", count: 80),
                folderName: "Folder \(index) " + String(repeating: "y", count: 160), folderOrder: index)
        }
        let rows = WatchService.fittedLibrary(items)
        XCTAssertEqual(rows.count, items.count, "optional folder metadata must not displace shows")
        XCTAssertTrue(rows.allSatisfy { $0["folderId"] == nil }, "fall back consistently to the flat library")
    }

    /// A login never travels in a row. Rows are built for a show whose login is in the Keychain, from a queue item that
    /// holds the Basic header, and neither the login nor its Basic form appears in any of them. (Nothing in the row
    /// builders reads the Keychain: this guards against one starting to.)
    func test_noRowEverCarriesTheLogin() throws {
        let feed = "https://sentinel-\(UUID().uuidString).example.com/feed.xml"
        // Registered before the save: the login goes even when an assertion below fails.
        addTeardownBlock { KeychainHelper.shared.deleteFeedCredentials(forPodcastUrl: feed) }
        XCTAssertTrue(KeychainHelper.shared.saveFeedCredentials(
            username: "u-SENTINEL", password: "p-SENTINEL", forPodcastUrl: feed))
        let stored = KeychainHelper.shared.feedCredentials(forPodcastUrl: feed)
        XCTAssertEqual(stored?.username, "u-SENTINEL")
        XCTAssertEqual(stored?.password, "p-SENTINEL")
        let basic = try XCTUnwrap(KeychainHelper.shared.buildBasicAuthHeader(forPodcastUrl: feed))

        let podcast = insertPodcast(url: feed, title: "Protected", logoUrl: "https://example.com/logo.jpg", episodes: [
            (guid: "sentinel-ep", title: "Ep", pubDate: Date(), isPlayed: false, isInteracted: false,
             audioUrl: trackedEnclosure),
        ])
        podcast.requiresAuth = true
        try useGlobalP3(true)

        var queued = QueueItem(
            id: "sentinel-ep", title: "Ep", podcastTitle: "Protected", audioUrl: trackedEnclosure, artworkUrl: nil,
            durationSeconds: 60, podcastUrl: feed, pubDate: nil, privacyMode: true)
        queued.authHeaders = ["Authorization": basic]
        queued.isPrivateFeed = true
        watchService.sendRecentEpisodes()

        let surfaces: [(name: String, rows: [[String: Any]], carriesFeedUrl: Bool)] = [
            ("queue row", [WatchService.queueItemPayload(queued, autoDownload: true)], true),
            ("feed row", WatchService.episodesForFeedPayload(podcast.episodes, privacyMode: true), false),
            ("recent row", recentRows(), true),
            ("library row", watchService.libraryReply()["library"] as? [[String: Any]] ?? [], true),
        ]
        let secrets = ["u-SENTINEL", "p-SENTINEL", basic, String(basic.dropFirst("Basic ".count))]
        for surface in surfaces {
            XCTAssertEqual(surface.rows.count, 1, "\(surface.name): the row for the protected show was built")
            // `.withoutEscapingSlashes` keeps the feed URL readable, so the check below can fail.
            let data = try JSONSerialization.data(withJSONObject: surface.rows, options: [.withoutEscapingSlashes])
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertEqual(text.contains(feed), surface.carriesFeedUrl, "\(surface.name) carries the feed URL, not the login")
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "\(surface.name) carries a login: \(secret.prefix(6))")
            }
        }
    }

    // MARK: - Message size

    /// WatchConnectivity refuses a message or a reply over about 64 KB, and the watch then hears nothing at all.
    private let watchMessageLimit = 65_536

    private func plistSize(_ message: [String: Any]) throws -> Int {
        try PropertyListSerialization.data(fromPropertyList: message, format: .binary, options: 0).count
    }

    /// Shows `range` in library order, inserted with one save and one reload.
    private func insertLibrary(_ range: Range<Int>) {
        for index in range {
            let url = "https://feeds.example.com/show-\(index)/feed.xml"
            let podcast = Podcast(url: url, title: "A Show With An Ordinary Title \(index)",
                                  logoUrl: "https://images.example-cdn.com/podcasts/\(index)/3000x3000/a-longer-cover-image-file-name-for-show-\(index)-artwork.jpg")
            podcast.author = "Network \(index)"
            podcast.sortOrder = index
            context.insert(podcast)
            manager.associateWithCurrentProfile(url: url)
        }
        try! context.save()
        manager.loadSubscriptions()
    }

    /// Above ~200 shows the library reply went over the limit, so Watch Library failed on every retry. The reply keeps
    /// every show it can in library order, with artwork on as many as fit from the top; only a library too big without
    /// any artwork loses shows, from the end.
    func test_libraryReply_staysUnder64KB_withHundredsOfSubscriptions() throws {
        for (shows, everyShowFits) in [(300, true), (1_000, false)] {
            insertLibrary(manager.subscriptions.count..<shows)
            let reply = watchService.libraryReply()
            let rows = try XCTUnwrap(reply["library"] as? [[String: Any]], "\(shows) shows")
            let urls = rows.compactMap { $0["feedUrl"] as? String }

            XCTAssertLessThan(try plistSize(reply), watchMessageLimit, "\(shows) shows")
            XCTAssertEqual(urls, Array(manager.subscriptions.map(\.url).prefix(urls.count)), "library order, \(shows) shows")
            XCTAssertEqual(urls.count == shows, everyShowFits, "\(shows) shows: \(urls.count) sent")
            XCTAssertGreaterThan(urls.count, 200, "\(shows) shows")
            if everyShowFits {
                XCTAssertNotEqual(rows.first?["artUri"] as? String, "", "the top of the library keeps its artwork")
                XCTAssertEqual(rows.last?["artUri"] as? String, "", "the artwork goes from the end first")
            }
        }
    }

    /// The candidates are one bounded fetch: subscribed, unplayed, un-interacted, recent rows only.
    func test_recentlyUpdatedCandidates_areOnlyTheSubscribedUnplayedRecentRows() {
        let now = Date()
        insertPodcast(episodes: [
            (guid: "fresh", title: "Fresh", pubDate: now.addingTimeInterval(-3600), isPlayed: false, isInteracted: false, audioUrl: nil),
            (guid: "played", title: "Played", pubDate: now.addingTimeInterval(-3600), isPlayed: true, isInteracted: false, audioUrl: nil),
            (guid: "touched", title: "Touched", pubDate: now.addingTimeInterval(-3600), isPlayed: false, isInteracted: true, audioUrl: nil),
            (guid: "old", title: "Old", pubDate: now.addingTimeInterval(-120 * 86_400), isPlayed: false, isInteracted: false, audioUrl: nil),
        ])
        let other = Podcast(url: "https://other.example/feed", title: "Not subscribed")
        context.insert(other)
        context.insert(Episode(guid: "foreign", title: "Foreign", audioUrl: "https://other.example/1.mp3",
                               pubDate: now, durationSeconds: 60, podcast: other))
        try? context.save()

        XCTAssertEqual(Set(manager.recentlyUpdatedCandidates(now: now).map(\.guid)), ["fresh"])
    }

    /// CarPlay's Podcasts tab reads every show's count in one call per build, by show.
    func test_episodeCountsBySubscribedPodcast_countsEachSubscribedShowOnly() {
        let now = Date()
        insertPodcast(url: "https://a.example/feed", episodes: [
            (guid: "a1", title: "A1", pubDate: now, isPlayed: false, isInteracted: false, audioUrl: nil),
            (guid: "a2", title: "A2", pubDate: now, isPlayed: true, isInteracted: false, audioUrl: nil),
        ])
        insertPodcast(url: "https://b.example/feed", episodes: [
            (guid: "b1", title: "B1", pubDate: now, isPlayed: false, isInteracted: true, audioUrl: nil),
        ])
        insertPodcast(url: "https://empty.example/feed")
        let other = Podcast(url: "https://other.example/feed", title: "Not subscribed")
        context.insert(other)
        context.insert(Episode(guid: "foreign", title: "Foreign", audioUrl: "https://other.example/1.mp3",
                               pubDate: now, durationSeconds: 60, podcast: other))
        try? context.save()

        XCTAssertEqual(manager.episodeCountsBySubscribedPodcast(),
                       ["https://a.example/feed": 2, "https://b.example/feed": 1, "https://empty.example/feed": 0])
    }

    /// A feed's `episodes_for_feed` sent every episode in one message, so a 1,000-episode feed never reached the watch.
    /// It sends the newest 100, fewer when their rows are too long to fit.
    func test_episodesForFeedPayload_staysUnderSizeLimit_forThousandEpisodeFeed() throws {
        let tracking = "https://pdst.example.com/p/" + String(repeating: "redirect.example.net/x/", count: 36)
        for (audioPrefix, expectsHundred) in [("https://example.com/audio/", true), (tracking, false)] {
            let url = "https://example.com/feed-\(expectsHundred)"
            let start = Date(timeIntervalSince1970: 1_700_000_000)
            let podcast = insertPodcast(url: url, episodes: (0..<1_000).shuffled().map { index in
                (guid: "\(url)/episodes/\(index)", title: "Episode \(index): A Conversation About Something",
                 pubDate: start.addingTimeInterval(TimeInterval(index * 3600)), isPlayed: false, isInteracted: false,
                 audioUrl: "\(audioPrefix)\(index).mp3")
            })
            let newestFirst = (0..<1_000).reversed().map { "\(url)/episodes/\($0)" }

            let rows = WatchService.episodesForFeedPayload(podcast.episodes, privacyMode: false)
            let guids = rows.compactMap { $0["guid"] as? String }

            XCTAssertLessThan(try plistSize(["episodes_for_feed": ["feedUrl": url, "episodes": rows]]), watchMessageLimit)
            XCTAssertEqual(guids, Array(newestFirst.prefix(guids.count)), "the newest, newest first")
            XCTAssertEqual(guids.count == 100, expectsHundred, "\(guids.count) sent")
            XCTAssertGreaterThan(guids.count, 0)
        }
    }
}
