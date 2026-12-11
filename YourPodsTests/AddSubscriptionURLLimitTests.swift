// YourPodsTests/AddSubscriptionURLLimitTests.swift
import XCTest
import SwiftData
@testable import YourPods

/// The single-add path refuses an address the server could never store, before any fetch or pending add.
@MainActor
final class AddSubscriptionURLLimitTests: XCTestCase {

    private actor RecordingFetcher: FeedFetching {
        private(set) var fetched: [String] = []
        func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
            fetched.append(feedUrl)
            return (ParsedPodcast(title: "Show"), [ParsedEpisode(guid: "g1", title: "E1", audioUrl: feedUrl + "/1.mp3")])
        }
    }

    private let profileId = "AddSubscriptionURLLimitTests"
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.set(profileId, forKey: "activeProfileId")
        for key in ["subscriptionUrls_\(profileId)", "pendingSubscriptionAdds_\(profileId)",
                    "pendingSubscriptionFetches_\(profileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    override func tearDown() async throws {
        for key in ["activeProfileId", "subscriptionUrls_\(profileId)", "pendingSubscriptionAdds_\(profileId)",
                    "pendingSubscriptionFetches_\(profileId)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        container = nil
        try await super.tearDown()
    }

    private func address(bytes: Int) -> String {
        let prefix = "https://e.com/"
        return prefix + String(repeating: "a", count: bytes - prefix.utf8.count)
    }

    func test_overLimitAddress_throwsInvalidURL_withNoFetchAndNoPendingAdd() async {
        let fetcher = RecordingFetcher()
        let manager = PodcastManager(modelContext: container.mainContext, feedFetcher: fetcher)
        let over = address(bytes: FeedURLLimit.maxBytes + 1)

        do {
            try await manager.addSubscription(url: over)
            XCTFail("an over-limit address must be refused")
        } catch RSSError.invalidURL {
            // expected
        } catch {
            XCTFail("expected RSSError.invalidURL, got \(error)")
        }

        let fetched = await fetcher.fetched
        XCTAssertEqual(fetched, [], "nothing is fetched")
        XCTAssertEqual(manager.pendingSubscriptionAdds(), [], "nothing is marked pending")
        XCTAssertTrue(manager.subscriptions.isEmpty)
    }

    /// Control: at exactly the limit the subscribe goes ahead, so the guard is the boundary, not a blanket refusal.
    func test_addressAtTheLimit_isFetched() async throws {
        let fetcher = RecordingFetcher()
        let manager = PodcastManager(modelContext: container.mainContext, feedFetcher: fetcher)
        let atLimit = address(bytes: FeedURLLimit.maxBytes)

        try await manager.addSubscription(url: atLimit)

        let fetched = await fetcher.fetched
        XCTAssertEqual(fetched, [atLimit])
    }
}
