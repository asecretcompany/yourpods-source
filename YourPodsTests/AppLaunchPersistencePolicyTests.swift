import XCTest
import SwiftData
import os
@testable import YourPods

@MainActor
final class AppLaunchPersistencePolicyTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("HostIsolation-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func test_onlyNativeMacXCTestSelectsIsolatedPersistence() {
        for platform in SyncPlatform.allCases {
            for testHost in [false, true] {
                let policy = AppLaunchPersistencePolicy(platform: platform, isTestHost: testHost, temporaryRoot: directory)
                let isolated = platform == .mac && testHost
                XCTAssertEqual(policy.isMacTestHost, isolated)
                XCTAssertEqual(policy.allowsLaunchWriters, !isolated)
                XCTAssertEqual(policy.queuePersistenceReadOnly, isolated)
                XCTAssertEqual(policy.defaultsSuiteName != nil, isolated)
                XCTAssertEqual(policy.downloadsDirectory != nil, isolated)
                XCTAssertEqual(policy.queueSnapshotURL != nil, isolated)
            }
        }
    }

    func test_eachHostGetsFreshPrivatePaths_withoutCreatingOrReadingLiveStorage() throws {
        let first = AppLaunchPersistencePolicy(platform: .mac, isTestHost: true, temporaryRoot: directory)
        let second = AppLaunchPersistencePolicy(platform: .mac, isTestHost: true, temporaryRoot: directory)
        let firstDownloads = try XCTUnwrap(first.downloadsDirectory)
        let secondDownloads = try XCTUnwrap(second.downloadsDirectory)
        let queue = try XCTUnwrap(first.queueSnapshotURL)
        XCTAssertNotEqual(firstDownloads, secondDownloads)
        XCTAssertNotEqual(first.defaultsSuiteName, second.defaultsSuiteName)
        XCTAssertTrue(firstDownloads.path.hasPrefix(directory.path + "/"))
        XCTAssertTrue(queue.path.hasPrefix(directory.path + "/"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstDownloads.path), "policy selection is value-only")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.path))
    }

    func test_hostContainerSelectionCannotEnterLivePreflightOpenDeleteOrClear() throws {
        let policy = AppLaunchPersistencePolicy(platform: .mac, isTestHost: true, temporaryRoot: directory)
        var liveCalls: [String] = []
        let selected = try policy.openContainer(inMemory: {
            try ModelContainer(for: Podcast.self, Episode.self, Annotation.self,
                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        }, durable: {
            liveCalls += ["modelStoreURL", "preflight", "open", "delete", "clear-sync"]
            return try ModelContainer(for: Podcast.self, Episode.self, Annotation.self,
                                      configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        })
        XCTAssertTrue(liveCalls.isEmpty, "the host must bypass the entire durable branch, including URL resolution")
        XCTAssertTrue(selected.configurations.allSatisfy(\.isStoredInMemoryOnly))
    }

    func test_normalLaunchRetainsDurableContainerAndLaunchWriters() {
        for platform in SyncPlatform.allCases {
            let policy = AppLaunchPersistencePolicy(platform: platform, isTestHost: false, temporaryRoot: directory)
            var writes = 0
            let selected = policy.openContainer(inMemory: { "memory" }, durable: { "durable" })
            policy.performLaunchWrites { writes += 1 }
            XCTAssertEqual(selected, "durable")
            XCTAssertEqual(writes, 1)
        }
    }

    func test_failedIsolatedDefaultsFactoryNeverInvokesLiveFallback() {
        let policy = AppLaunchPersistencePolicy(platform: .mac, isTestHost: true, temporaryRoot: directory)
        var liveCalls = 0
        var attemptedSuites: [String] = []
        XCTAssertThrowsError(try policy.makeDefaults(isolated: { suite in
            attemptedSuites.append(suite)
            return nil
        }, live: {
            liveCalls += 1
            return .standard
        }))
        XCTAssertEqual(attemptedSuites, [policy.defaultsSuiteName].compactMap { $0 })
        XCTAssertEqual(liveCalls, 0, "failure must refuse test-host startup, never borrow the developer defaults")
    }

    func test_hostDeniesBuildStampSentinelKeychainAndStartupRestoreWrites() {
        let policy = AppLaunchPersistencePolicy(platform: .mac, isTestHost: true, temporaryRoot: directory)
        var writes: [String] = []
        policy.performLaunchWrites {
            writes = ["build-stamp", "sentinel", "keychain", "action-map-migration", "outbox-migration"]
        }
        XCTAssertTrue(writes.isEmpty)
    }

    func test_hostDownloadInitializationUsesOnlyItsFreshDirectory() async throws {
        let live = directory.appendingPathComponent("live-downloads")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        let sentinel = live.appendingPathComponent("sole-recoverable-audio")
        let bytes = Data("do not repair or delete developer downloads".utf8)
        try bytes.write(to: sentinel)
        let policy = AppLaunchPersistencePolicy(platform: .mac, isTestHost: true, temporaryRoot: directory)
        let downloads = try XCTUnwrap(policy.downloadsDirectory)
        XCTAssertNotEqual(downloads, live)
        let manager = DownloadManager(downloadsDirectory: downloads)
        try await manager.waitUntilReady()
        XCTAssertTrue(manager.downloadedFiles.isEmpty)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloads.path))
    }

    func test_playerMigrationUsesInjectedDefaults_andHostCannotRemoveLiveLegacyKey() throws {
        let key = "pendingPlaylistPositions"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set("developer sentinel", forKey: key)
        let suite = "HostPlayerDefaults-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("isolated sentinel", forKey: key)
        let audio = AudioManager(queueDefaults: defaults, queuePersistenceReadOnly: true)
        let host = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: false)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "developer sentinel")
        XCTAssertEqual(defaults.string(forKey: key), "isolated sentinel")
        let ordinary = PlayerManager(audioManager: audio, migrationDefaults: defaults, allowsLaunchMigrations: true)
        XCTAssertNil(defaults.object(forKey: key), "ordinary launch still removes its own obsolete migration key")
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "developer sentinel")
        _ = [host, ordinary]
    }

    func test_hostAudioLegacyTimerAndExplicitSaveCannotWriteEvenBeforeNewStoreIsImplemented() throws {
        let suite = "HostReadOnlyAudio-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unchanged", forKey: "sentinel")
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        let audio = AudioManager(queueDefaults: defaults, queuePersistenceReadOnly: true)
        audio.appendToQueue([QueueItem(id: "host", title: "Host", podcastTitle: "Host",
                                     audioUrl: "https://example.test/host.mp3", artworkUrl: nil,
                                     durationSeconds: 900, positionSeconds: 0,
                                     podcastUrl: "https://example.test/feed", pubDate: nil)])
        audio.persistQueueToDisk()
        XCTAssertEqual(defaults.persistentDomain(forName: suite)! as NSDictionary, before)
    }

    func test_podcastConstructorUsesInjectedStoreLocationAndHealthCheck() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        container.mainContext.autosaveEnabled = false
        let resolved = OSAllocatedUnfairLock(initialState: 0)
        let probed = OSAllocatedUnfairLock(initialState: 0)
        let manager = PodcastManager(modelContext: container.mainContext,
                                     storeURLProvider: { resolved.withLock { $0 += 1 }; return nil },
                                     storeHealthCheck: { probed.withLock { $0 += 1 }; return false })
        XCTAssertEqual(resolved.withLock { $0 }, 1, "constructor must use injected nil instead of resolving the live store")
        var parsed = ParsedPodcast()
        parsed.title = "Host"
        let result = FeedFetchResult(url: "https://example.test/host", authHeader: nil, parsed: parsed, episodes: [])
        let applied = await manager.syncStore.applyFeedResults([result], discoveryOwner: "host-test")
        XCTAssertFalse(applied.persisted, "the injected declined probe must govern this manager's store")
        XCTAssertGreaterThan(probed.withLock { $0 }, 0)
    }

    func test_appCompositionEstablishesHostPolicyBeforeAnyLivePersistence_andUsesEmptyScenes() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent(); root.deleteLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let start = try XCTUnwrap(app.range(of: "    init() {"))
        let initialization = String(app[start.upperBound...])
        let policy = try XCTUnwrap(initialization.range(of: "AppLaunchPersistencePolicy("), "host policy must precede persistence access")
        let buildStamp = try XCTUnwrap(initialization.range(of: "let lastBuild ="))
        XCTAssertLessThan(policy.lowerBound, buildStamp.lowerBound)
        XCTAssertTrue(initialization.contains("launchPersistence.openContainer("))
        XCTAssertTrue(initialization.contains("downloadsDirectory: launchPersistence.downloadsDirectory"))
        XCTAssertTrue(initialization.contains("queuePersistenceReadOnly: launchPersistence.queuePersistenceReadOnly"))
        XCTAssertTrue(initialization.contains("migrationDefaults: launchDefaults"))
        XCTAssertTrue(initialization.contains("storeURLProvider: { nil }"))
        XCTAssertTrue(app.contains("if launchPersistence.isMacTestHost"))
        XCTAssertTrue(app.contains("EmptyView()"), "host scene must not instantiate normal startup tasks and settings windows")
    }
}
