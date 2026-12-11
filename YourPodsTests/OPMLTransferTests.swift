// YourPodsTests/OPMLTransferTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// A fake feed fetcher that returns a canned feed and records how many `fetchFeed` calls overlap in flight.
private actor FakeFeedFetcher: FeedFetching {
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var fetchedUrls: [String] = []

    func fetchFeed(
        url feedUrl: String,
        authHeader: String?
    ) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        fetchedUrls.append(feedUrl)
        // Yield so any concurrently-started fetch has a chance to overlap
        // before this one completes — makes a non-sequential impl observable.
        await Task.yield()
        defer { inFlight -= 1 }
        let podcast = ParsedPodcast(title: feedUrl)
        let episodes = [
            ParsedEpisode(guid: feedUrl + "#1", title: "Ep 1", audioUrl: feedUrl + "/1.mp3"),
            ParsedEpisode(guid: feedUrl + "#2", title: "Ep 2", audioUrl: feedUrl + "/2.mp3"),
        ]
        return (podcast, episodes)
    }
}

@MainActor
final class OPMLTransferTests: XCTestCase {
    private var container: ModelContainer!
    private var fetcher: FakeFeedFetcher!
    private var manager: PodcastManager!
    private var settings: SettingsManager!
    private var defaultsSuite: String!
    private var profileId: String!
    private var previousActiveProfileId: String?
    private var tempFiles: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        profileId = "OPMLTransferTests-\(UUID().uuidString)"
        defaultsSuite = "OPMLTransferTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defaults.removePersistentDomain(forName: defaultsSuite)
        settings = SettingsManager(defaults: defaults)
        settings.activeProfileId = profileId
        // `PodcastManager` reads the active profile from `UserDefaults.standard`, not from a
        // `SettingsManager`, so the same id has to be set there. Put the old value back in tearDown.
        previousActiveProfileId = UserDefaults.standard.string(forKey: "activeProfileId")
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        container = try ModelContainer(
            for: Podcast.self, Episode.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        fetcher = FakeFeedFetcher()
        manager = PodcastManager(modelContext: container.mainContext, feedFetcher: fetcher)
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        // Everything the import and export write under this profile id lives in `UserDefaults.standard`.
        for keyPrefix in ["podcastGroups_", "subscriptionUrls_", "pendingSubscriptionAdds_", "pendingSubscriptionFetches_", "lastSubscriptionSync_"] {
            UserDefaults.standard.removeObject(forKey: keyPrefix + profileId)
        }
        if let previousActiveProfileId {
            UserDefaults.standard.set(previousActiveProfileId, forKey: "activeProfileId")
        } else {
            UserDefaults.standard.removeObject(forKey: "activeProfileId")
        }
        for file in tempFiles { try? FileManager.default.removeItem(at: file) }
        tempFiles = []
        manager = nil
        fetcher = nil
        container = nil
        settings = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func subscription(_ url: String) throws -> Podcast {
        try XCTUnwrap(manager.subscriptions.first { $0.url == url }, "subscribed to \(url)")
    }

    // MARK: - Pure rules

    func test_mergedGroups_keepsExisting_andAddsOnlyNewNames() {
        let existing = [PodcastGroup(id: "a", name: "News"), PodcastGroup(id: "b", name: "Tech")]
        let imported = [PodcastGroup(id: "c", name: "Tech"), PodcastGroup(id: "d", name: "Comedy")]
        XCTAssertEqual(OPMLTransfer.mergedGroups(existing: existing, imported: imported).map(\.id), ["a", "b", "d"])
    }

    func test_isOPMLFile_acceptsOPMLAndXMLOnly() throws {
        let rows: [(String, Bool)] = [
            ("subscriptions.opml", true),
            ("SUBSCRIPTIONS.OPML", true),
            ("feeds.xml", true),
            ("cover.png", false),    // EDGE: a dropped image is ignored
            ("notes", false),        // EDGE: no extension
        ]
        for (name, expected) in rows {
            XCTAssertEqual(OPMLTransfer.isOPMLFile(URL(fileURLWithPath: "/tmp/\(name)")), expected, name)
        }
        // EDGE: a web link dragged onto the window is not a file, even with an .xml extension
        XCTAssertFalse(OPMLTransfer.isOPMLFile(try XCTUnwrap(URL(string: "https://example.com/feed.xml"))), "remote .xml")
        XCTAssertFalse(OPMLTransfer.isOPMLFile(try XCTUnwrap(URL(string: "https://example.com/subs.opml"))), "remote .opml")
    }

    /// Settings → Data imports through the one importer and exports through the shared transfer, so its import and the
    /// Mac's can't drift apart.
    func test_settingsView_importsThroughTheImporter_andExportsThroughTheSharedTransfer() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/Views/SettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("ImportSourceView(importer:"), "iOS Settings opens the source screen (P23)")
        XCTAssertTrue(source.contains("podcastImporter?.openFile(at:"), "the Mac's Settings imports through the importer (P23)")
        XCTAssertTrue(source.contains("OPMLTransfer.writeExportFile("), "Settings exports through OPMLTransfer")
        XCTAssertFalse(source.contains("OPMLService.parseWithGroups"), "no second copy of the import in Settings")
    }

    // MARK: - Export

    func test_writeExportFile_roundTripsTheSubscriptions() async throws {
        let news = PodcastGroup(id: "group-news", name: "News", sortOrder: 0)
        PodcastGroup.saveGroups([news], forProfileId: profileId)
        let grouped = "https://a.example.com/feed"
        let ungrouped = "https://b.example.com/feed"
        try await manager.addSubscription(url: grouped)
        try await manager.addSubscription(url: ungrouped)
        try subscription(grouped).groupId = news.id

        let file = try XCTUnwrap(OPMLTransfer.writeExportFile(podcastManager: manager, settings: settings))
        tempFiles.append(file)

        XCTAssertTrue(OPMLTransfer.isOPMLFile(file), "what we export, a drop would accept")
        let parsed = OPMLService.parseWithGroups(from: try Data(contentsOf: file))
        XCTAssertEqual(parsed.groups.map(\.name), ["News"], "the active profile's group is exported")
        XCTAssertEqual(parsed.groupedUrls["News"], [grouped])
        XCTAssertEqual(parsed.ungroupedUrls, [ungrouped])
    }
}
