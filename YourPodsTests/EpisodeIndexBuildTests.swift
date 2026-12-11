import XCTest
import SwiftData
@testable import YourPods

/// `syncEpisodeActions` built the whole-library episode index on every pull, including
/// the common one that returns nothing. The index faults `subscriptions × podcast.episodes` on the main
/// actor, and it is read only inside the loop over the pulled actions, so an empty pull must build none.
///
/// Both pull branches are covered: the gPodder-style `getEpisodeActionsPage` and the Pro-only
/// `/playback/recent` pull on a real `YourPodsProClient`.
@MainActor
final class EpisodeIndexBuildTests: XCTestCase {

    private enum Flavor: String, CaseIterable {
        case gPodder = "gPodder-style client"
        case pro = "Pro client"
    }

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var testOutboxURL: URL!
    private var testCompletionOutboxURL: URL!
    private let testProfileId = "test-episode-index-build"
    private let testDeviceId = "test-device-index-build"
    private let feedUrl = "https://example.com/index-build-pod"
    private let audioUrl = "https://example.com/index-build-ep-1.mp3"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        EpisodeIndexProStub.reset()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        testOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-index-build-outbox-\(UUID().uuidString).json")
        testCompletionOutboxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-index-build-completions-\(UUID().uuidString).json")
        insertPodcastWithOneEpisode()
    }

    override func tearDown() async throws {
        clearTestDefaults()
        EpisodeIndexProStub.reset()
        try? FileManager.default.removeItem(at: testOutboxURL)
        try? FileManager.default.removeItem(at: testCompletionOutboxURL)
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "lastEpisodeActionSyncToken_\(testProfileId)",
            "episodeActionMap",
            "syncConflictCounts",
        ] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Tests

    /// An empty pull has no key to resolve, so the library must not be walked: the count stays where it was.
    func test_applyActions_doesNotBuildIndex_whenEmpty() async throws {
        for flavor in Flavor.allCases {
            clearTestDefaults()
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            let service = makeService(client: makeClient(flavor, withAction: false))
            service.loadActionMap()
            let before = service.episodeIndexBuildCount

            _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

            XCTAssertEqual(service.lastSyncSummary?.pulledCount, 0,
                           "[\(flavor.rawValue)] precondition: the pull ran and returned nothing")
            XCTAssertEqual(service.episodeIndexBuildCount, before,
                           "[\(flavor.rawValue)] an empty pull must not build the library index")
            if flavor == .pro {
                XCTAssertTrue(EpisodeIndexProStub.requestedPaths.contains { $0.hasSuffix("/playback/recent") },
                              "[\(flavor.rawValue)] precondition: the real Pro pull went to /playback/recent")
            }
        }
    }

    /// The other side of the gate: a pull that carries actions still builds the index, once for the whole window.
    func test_applyActions_buildsTheIndexOnce_whenThereAreActions() async throws {
        for flavor in Flavor.allCases {
            clearTestDefaults()
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            let service = makeService(client: makeClient(flavor, withAction: true))
            service.loadActionMap()
            let before = service.episodeIndexBuildCount

            _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

            XCTAssertEqual(service.lastSyncSummary?.pulledCount, 1,
                           "[\(flavor.rawValue)] precondition: the pull returned one action")
            XCTAssertEqual(service.episodeIndexBuildCount, before + 1,
                           "[\(flavor.rawValue)] a pull with actions builds the library index exactly once")
        }
    }

    /// A pull that changed nothing rewrote the whole action map (JSON encode, `.bak` copy, atomic write, on the main actor)
    /// and reloaded the main context even though the store apply saved nothing: at every track change, every sync and
    /// once per drained Pro page (audit 05.6).
    func test_emptyPull_neitherRewritesTheMapNorRefreshesTheMainContext() async throws {
        for flavor in Flavor.allCases {
            clearTestDefaults()
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            // No map left on disk by an earlier test of this profile: this pull must have nothing to apply.
            let mapFile = EpisodeActionSyncService.actionMapFileURL(forProfile: testProfileId)
            for url in [mapFile, mapFile.appendingPathExtension("bak")] { try? FileManager.default.removeItem(at: url) }
            let service = makeService(client: makeClient(flavor, withAction: false))
            service.setSyncStore(SyncStore(container: container))
            service.loadActionMap()
            service.forcePersistActionMap()                 // whatever the load owed is now on disk
            var refreshes = 0
            service.onMainContextRefreshNeeded = { refreshes += 1 }
            let writes = service.actionMapPersistCount

            _ = try await service.syncEpisodeActions(force: false, strategy: .serverWins)

            XCTAssertEqual(service.actionMapPersistCount, writes, "[\(flavor.rawValue)] nothing changed: no rewrite")
            XCTAssertEqual(refreshes, 0, "[\(flavor.rawValue)] the apply saved nothing: no main-context reload")
        }
    }

    // MARK: - Helpers

    private func makeService(client: SyncClient) -> EpisodeActionSyncService {
        EpisodeActionSyncService(
            modelContext: context,
            subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
            syncClientProvider: { client },
            profileIdProvider: { self.testProfileId },
            deviceIdProvider: { self.testDeviceId },
            outboxFileURL: testOutboxURL,
            completionOutboxFileURL: testCompletionOutboxURL
        )
    }

    private func insertPodcastWithOneEpisode() {
        let podcast = Podcast(url: feedUrl, title: "Index Build Podcast")
        context.insert(podcast)
        context.insert(Episode(guid: "ep-1", title: "Episode 1", audioUrl: audioUrl, pubDate: Date(),
                               durationSeconds: 3600, podcast: podcast))
        try! context.save()
        manager.associateWithCurrentProfile(url: feedUrl)
        manager.loadSubscriptions()
    }

    private func makeClient(_ flavor: Flavor, withAction: Bool) -> SyncClient {
        switch flavor {
        case .gPodder:
            let actions = withAction ? [EpisodeAction(
                podcast: feedUrl, episode: audioUrl, guid: "ep-1", action: "play",
                timestamp: Int(Date().timeIntervalSince1970) - 60, position: 100, started: 0, total: 3600,
                device: "other-device")] : []
            return SinceTokenMockSyncClient(actions: actions, serverTimestamp: 12_345)
        case .pro:
            let states = withAction ? """
                {"podcastUrl": "\(feedUrl)", "episodeUrl": "\(audioUrl)", "episodeGuid": "ep-1",
                 "positionSec": 100, "durationSec": 3600, "completed": false, "version": 1,
                 "updatedAt": "2026-10-22T00:00:00Z", "clientUpdatedAt": "2026-10-22T00:00:00Z"}
                """ : ""
            EpisodeIndexProStub.recentBody = Data(
                #"{"states": [\#(states)], "timestamp": "2026-10-22T00:00:01Z"}"#.utf8)
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.protocolClasses = [EpisodeIndexProStub.self]
            return YourPodsProClient(baseUrl: "https://api.yourpods.app",
                                     authProvider: FakeAuthProvider(token: "stub-token"),
                                     session: URLSession(configuration: sessionConfig))
        }
    }
}

// MARK: - Pro transport stub

/// Answers `GET /playback/recent` with `recentBody` and every other path with `{}`. File scope rather than
/// nested: the enclosing test case is `@MainActor`, and a `URLProtocol` subclass has to be callable off it.
private final class EpisodeIndexProStub: URLProtocol {
    nonisolated(unsafe) static var recentBody = Data("{}".utf8)
    /// Every request path the client put on the wire, in order.
    nonisolated(unsafe) static var requestedPaths: [String] = []

    static func reset() {
        recentBody = Data("{}".utf8)
        requestedPaths = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.requestedPaths.append(path)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: path.hasSuffix("/playback/recent") ? Self.recentBody : Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
