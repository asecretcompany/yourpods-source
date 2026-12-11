import XCTest
import SwiftData
@testable import YourPods

// Concurrency-safety: every access to values is protected by the lock.
private final class RefreshCompletions: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func append(_ value: Bool) { lock.lock(); values.append(value); lock.unlock() }
    var all: [Bool] { lock.lock(); defer { lock.unlock() }; return values }
}

private actor RefreshGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func park() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor
final class BackgroundRefreshRunTests: XCTestCase {
    private func makeRun(_ completions: RefreshCompletions) -> BackgroundRefreshRun {
        BackgroundRefreshRun(completer: BGTaskCompleter { completions.append($0) })
    }

    func test_outcomes_areReportedTruthfully() async {
        let rows: [(BackgroundRefreshOutcome, Bool)] = [
            (.completed, true), (.disabled, true), (.incomplete, false), (.cancelled, false),
        ]
        for (outcome, expected) in rows {
            let completions = RefreshCompletions()
            let run = makeRun(completions)
            run.start { outcome }
            await run.wait()
            XCTAssertEqual(completions.all, [expected], "outcome: \(outcome)")
        }
    }

    func test_expirationBeforeInstallation_cancelsOwnedWork_andReportsFailure() async {
        let completions = RefreshCompletions()
        let run = makeRun(completions)
        run.expire()
        run.start { Task.isCancelled ? .cancelled : .completed }
        await run.wait()
        XCTAssertEqual(completions.all, [false])
    }

    func test_expiration_waitsForWorkToUnwind_beforeCompletingOnce() async {
        let completions = RefreshCompletions()
        let gate = RefreshGate()
        let run = makeRun(completions)
        run.start { await gate.park(); return .completed }
        for _ in 0..<10000 where await !gate.entered { await Task.yield() }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        run.expire()
        run.expire()
        XCTAssertEqual(completions.all, [], "must not complete while work is still mutating")
        await gate.release()
        await run.wait()
        XCTAssertEqual(completions.all, [false])
    }

    func test_expirationAfterFinish_doesNotChangeCompletion() async {
        let completions = RefreshCompletions()
        let run = makeRun(completions)
        run.start { .completed }
        await run.wait()
        run.expire()
        XCTAssertEqual(completions.all, [true])
    }

    func test_finishAndExpire_raceCompletesOnlyOnce() async {
        for _ in 0..<10 {
            let completions = RefreshCompletions()
            let gate = RefreshGate()
            let run = makeRun(completions)
            run.start { await gate.park(); return .completed }
            for _ in 0..<10000 where await !gate.entered { await Task.yield() }
            let expiration = Task.detached { run.expire() }
            await gate.release()
            await expiration.value
            await run.wait()
            XCTAssertEqual(completions.all.count, 1)
        }
    }

    func test_serviceDependencies_disabled_andServerFailure_flowThroughRunner() async throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let defaultsName = "BackgroundRefreshRunTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let settings = SettingsManager(defaults: defaults)
        let manager = PodcastManager(modelContext: container.mainContext)
        manager.settingsManager = settings
        let player = PlayerManager(audioManager: AudioManager())
        let download = DownloadManager()
        let service = BackgroundRefreshService()
        service.settingsManager = settings
        service.podcastManager = manager
        service.playerManager = player
        service.downloadManager = download

        func result() async -> [Bool] {
            let completions = RefreshCompletions()
            let run = makeRun(completions)
            run.start { await service.performSync() }
            await run.wait()
            return completions.all
        }

        let cancelledTask = Task { await service.performSync() }
        cancelledTask.cancel()
        let cancelled = await cancelledTask.value
        XCTAssertEqual(cancelled, .cancelled)

        settings.backgroundRefreshEnabled = false
        let disabled = await result()
        XCTAssertEqual(disabled, [true])
        XCTAssertNil(service.lastForegroundSyncDate, "disabled must not run a sync")
        // Missing managers are failures even when the toggle is off.
        service.settingsManager = nil
        let missingSettings = await result()
        XCTAssertEqual(missingSettings, [false])
        service.settingsManager = settings
        service.podcastManager = nil
        let missingPodcast = await result()
        XCTAssertEqual(missingPodcast, [false])
        service.podcastManager = manager
        service.playerManager = nil
        let missingPlayer = await result()
        XCTAssertEqual(missingPlayer, [false])
        service.playerManager = player
        service.downloadManager = nil
        let missingDownload = await result()
        XCTAssertEqual(missingDownload, [false])
        service.downloadManager = download

        settings.backgroundRefreshEnabled = true
        let completed = await result()
        XCTAssertEqual(completed, [true])
        let profile = ServerProfile(id: "background-refresh-run-profile", name: "Test account",
                                    baseUrl: "https://gpodder.example.test", username: "listener")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        let spy = GPodderOrchestratorSpy()
        await spy.setPullSubscriptionsError(YourPodsProError.unauthorized)
        try await manager.withDiscoveryBindingPublication(profile: profile, activeProfileID: profile.id, client: spy) {
            settings.activeProfileId = profile.id
            manager.setSyncClient(spy, deviceId: "background-refresh-test")
        }
        await player.playbackSyncTask?.value
        let serverFailure = await result()
        XCTAssertEqual(serverFailure, [false])
        let reachedServer = await spy.pullSubscriptionsCalled
        XCTAssertTrue(reachedServer, "the failure must come from the server response, not an unresolved binding")
    }
}
