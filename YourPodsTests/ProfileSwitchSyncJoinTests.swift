import XCTest
import SwiftData
@testable import YourPods

/// Switching profiles while a sync runs (final review C2, morning-status item 8).
///
/// `refreshAndSync` joined whatever pipeline was in flight, and `setSyncClient` never touched it. The old pipeline keeps the
/// OLD client and orchestrator but reads `activeProfileId`, `subscriptions` and the pending adds live, so after a switch it:
/// filed the old account's new shows under the NEW profile (`associateWithCurrentProfile`), pushed the NEW profile's pending
/// adds to the OLD account (Step 5a), and the new profile's own sync, having joined it, never ran against the new client.
///
/// Two fixes, each pinned here:
/// - (a) a sync is joined only by a caller on the profile it was started for. Any other caller cancels it, waits for it to
///   unwind and starts its own.
/// - (b) `ProfileSelectionView.activateProfile` cancels the active sync before it writes `activeProfileId`.
///
/// Threading the profile id through every step (the full fix) is a recorded follow-up: a step that is already past its last
/// cancellation gate when the switch lands still finishes.
@MainActor
final class ProfileSwitchSyncJoinTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var fetcher: HoldingFeedFetcher!
    private var spyA: GPodderOrchestratorSpy!
    private var spyB: GPodderOrchestratorSpy!

    private let profileA = "g3-profile-a"
    private let profileB = "g3-profile-b"
    /// A show the old account's server lists and this device has never stored: its fetch is the long await the switch lands in.
    private let feedX = "https://g3.example.com/x.xml"
    /// A show the NEW profile added on this device and has not pushed yet.
    private let feedY = "https://g3.example.com/y.xml"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        fetcher = HoldingFeedFetcher()
        fetcher.stubbed[feedX] = (podcast: ParsedPodcast(title: "Show X"), episodes: [])
        spyA = GPodderOrchestratorSpy()
        spyB = GPodderOrchestratorSpy()
        await spyA.setSubscriptionDelta(add: [feedX], remove: [])

        let profiles = [
            ServerProfile(id: profileA, name: "A", baseUrl: "https://a.example.com", username: "a", deviceId: "dev-a", profileType: .gpodder),
            ServerProfile(id: profileB, name: "B", baseUrl: "https://b.example.com", username: "b", deviceId: "dev-b", profileType: .gpodder),
        ]
        UserDefaults.standard.set(try JSONEncoder().encode(profiles), forKey: "serverProfiles")
        UserDefaults.standard.set(profileA, forKey: "activeProfileId")
        // Both profiles have synced before, so each pull is a delta and neither is a full list.
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(profileA)")
        UserDefaults.standard.set(1, forKey: "lastSubscriptionSync_\(profileB)")
        UserDefaults.standard.set([feedY], forKey: "pendingSubscriptionAdds_\(profileB)")

        container = try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        manager = PodcastManager(modelContext: context, feedFetcher: fetcher)
        audioManager = AudioManager()
        settingsManager = SettingsManager()
        downloadManager = DownloadManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager
        playerManager.settingsManager = settingsManager
        manager.playerManager = playerManager
        manager.settingsManager = settingsManager
        manager.downloadManager = downloadManager

        // The new profile's library: the show it added and has not pushed.
        let podcastY = Podcast(url: feedY, title: "Show Y")
        context.insert(podcastY)
        try context.save()
        UserDefaults.standard.set(try JSONEncoder().encode([feedY]), forKey: "subscriptionUrls_\(profileB)")

        manager.setSyncClient(spyA, deviceId: "dev-a")
        manager.loadSubscriptions()
    }

    override func tearDown() async throws {
        fetcher?.release()
        playerManager?.cancelInFlightPlaybackSync()
        manager?.clearProfileData(profileId: profileA)
        manager?.clearProfileData(profileId: profileB)
        spyA = nil; spyB = nil; fetcher = nil
        downloadManager = nil; settingsManager = nil; playerManager = nil; audioManager = nil
        manager = nil; context = nil; container = nil
        clearTestDefaults()
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for id in [profileA, profileB] {
            for prefix in ["subscriptionUrls_", "lastSubscriptionSync_", "lastEpisodeActionSync_", "pendingSubscriptionAdds_",
                           "pendingSubscriptionRemovals_", "pendingSubscriptionFetches_"] {
                UserDefaults.standard.removeObject(forKey: prefix + id)
            }
        }
        for key in ["activeProfileId", "serverProfiles", "episodeActionMap", "syncConflictCounts"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        clearAudioPersistenceDefaults()
    }

    // MARK: - Helpers

    private func storedUrls(_ profileId: String) -> Set<String> {
        guard let data = UserDefaults.standard.data(forKey: "subscriptionUrls_\(profileId)"),
              let urls = try? JSONDecoder().decode(Set<String>.self, from: data) else { return [] }
        return urls
    }

    /// Yields until `condition` holds or the bound runs out. Polling, never a sleep: the held fetch runs off the main actor.
    private func waitUntil(_ bound: Int = 100_000, _ condition: () -> Bool) async {
        for _ in 0..<bound where !condition() { await Task.yield() }
    }

    private func sync() async -> PodcastManager.SyncRunOutcome {
        await manager.refreshAndSyncReportingOutcome(playerManager: playerManager, downloadManager: downloadManager,
                                                     settingsManager: settingsManager, strategy: .serverWins, isBackground: false)
    }

    /// What the app does on a switch: new active id, new episode-action scope, new client, new library.
    private func switchToProfileB() async throws {
        let target = try XCTUnwrap(ServerProfile.loadSaved().first { $0.id == profileB })
        try await manager.withDiscoveryBindingPublication(profile: target, activeProfileID: target.id, client: spyB) {
            UserDefaults.standard.set(profileB, forKey: "activeProfileId")
            manager.switchActiveProfile(to: profileB)
            manager.setSyncClient(spyB, deviceId: "dev-b")
            manager.loadSubscriptions()
        }
    }

    /// Starts profile A's sync and returns once it is parked inside the fetch of the show its server listed.
    private func startAndParkProfileASync() async -> Task<PodcastManager.SyncRunOutcome, Never> {
        fetcher.hold(feedX)
        let first = Task { await self.sync() }
        await waitUntil { self.fetcher.isHolding }
        XCTAssertTrue(fetcher.isHolding, "precondition: profile A's sync is parked in the fetch of its new show")
        return first
    }

    // MARK: - (a) The join

    /// The profile-B sync must not join profile A's. Joined, it would return A's outcome and never run against B's client; the
    /// old pipeline, released, then files A's new show under B and pushes B's pending add to A's account.
    func test_aSyncStartedAfterAProfileSwitch_doesNotJoinTheOldProfilesSync() async throws {
        let first = await startAndParkProfileASync()
        try await switchToProfileB()

        let second = Task { await self.sync() }
        // Cancelling the old pipeline releases its held fetch. Unfixed, nothing cancels it: release after the bound instead,
        // which is what lets the test fail on an assertion rather than hang.
        await waitUntil { self.fetcher.releasedByCancellation }
        fetcher.release()
        _ = await first.value
        let secondOutcome = await second.value

        XCTAssertTrue(fetcher.releasedByCancellation, "the new profile's sync cancelled the old profile's instead of joining it")
        let pulledByB = await spyB.pullSubscriptionsCalled
        XCTAssertTrue(pulledByB, "the new profile's sync ran its own pipeline, against its own client")
        XCTAssertTrue(secondOutcome.completed, "and that pipeline ran to the end")
        let pushedToB = await spyB.pushedAdds
        XCTAssertEqual(pushedToB, [[feedY]], "the new profile's pending add reaches the new profile's account")
    }

    /// What the old pipeline must not do once the switch has happened.
    func test_theOldPipeline_doesNotFileItsShowsUnderTheNewProfile_orPushTheNewProfilesAddsToTheOldAccount() async throws {
        let first = await startAndParkProfileASync()
        try await switchToProfileB()

        let second = Task { await self.sync() }
        await waitUntil { self.fetcher.releasedByCancellation }
        fetcher.release()
        _ = await first.value
        _ = await second.value

        XCTAssertFalse(storedUrls(profileB).contains(feedX), "profile A's new show is never filed under profile B")
        let pushedToA = await spyA.pushedAdds
        XCTAssertEqual(pushedToA, [], "profile B's pending add is never pushed to profile A's account (Step 5a)")
        XCTAssertTrue(storedUrls(profileA).contains(feedX), "control: profile A's show was associated with A before the switch")
    }

    /// Control: the same profile still joins its own in-flight sync. The fix must not turn every second call into a restart.
    func test_aSecondSyncOnTheSameProfile_stillJoinsTheInFlightSync() async {
        let first = await startAndParkProfileASync()

        let second = Task { await self.sync() }
        await waitUntil { self.fetcher.releasedByCancellation }
        XCTAssertFalse(fetcher.releasedByCancellation, "nothing cancels a sync the same profile joins")
        fetcher.release()
        _ = await first.value
        _ = await second.value

        let pulls = await spyA.pullSubscriptionsCallCount
        XCTAssertEqual(pulls, 1, "one pipeline served both callers")
    }

    /// Private view routes cannot be driven by XCTest; pin their ownership boundary and ordering, with real
    /// promotion/undo/shared-publication behavior covered by the corresponding runtime tables.
    func test_allProfileMutationRoutesAwaitTheSharedBoundary_beforeVisibleWritesOrAcknowledgement() throws {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/" + path), encoding: .utf8)
        }
        func body(_ source: String, after marker: String) throws -> String {
            let start = try XCTUnwrap(source.range(of: marker), "missing route \(marker)").upperBound
            let opening = try XCTUnwrap(source[start...].firstIndex(of: "{"))
            var depth = 0
            for index in source[opening...].indices {
                if source[index] == "{" { depth += 1 }
                if source[index] == "}" { depth -= 1 }
                if depth == 0 { return String(source[source.index(after: opening)..<index]) }
            }
            throw NSError(domain: "UnclosedProfileRoute", code: 1)
        }
        let selection = try source("Views/ProfileSelectionView.swift")
        let onboarding = try source("Views/OnboardingView.swift")
        let connector = try source("Services/Sync/SyncSetupConnector.swift")
        let routes: [(String, String, [String])] = [
            (selection, "private func activateProfile(", ["await podcastManager.withDiscoveryBindingPublication("]),
            (selection, "private func wireActiveProfile(", ["await podcastManager.withDiscoveryBindingPublication(", "await activateProfile("]),
            (selection, "private func loadProfiles(", ["await podcastManager.withDiscoveryBindingPublication(", "await commitProfile("]),
            (selection, "private func addLocalProfile(", ["await podcastManager.withDiscoveryBindingPublication(", "await commitProfile("]),
            (selection, "private func deleteProfiles(", ["await removeProfiles("]),
            (selection, "private func commitProfile(", ["await podcastManager.withDiscoveryBindingPublication("]),
            (selection, "private func removeProfiles(", ["await podcastManager.withDiscoveryBindingPublication("]),
            (selection, "private func commitSave(", ["await onCommit("]),
            (selection, "private func deleteProfile(", ["await onRemove("]),
            (selection, "private func performAccountDeletion(", ["await onRemove("]),
            (selection, "ChangePasswordView(profile: profile)", ["await onRemove("]),
            (onboarding, "private func createVaultProfile(", ["await podcastManager.withDiscoveryBindingPublication("]),
            (onboarding, "static func removeProfile(", ["await podcastManager.withDiscoveryBindingPublication("]),
            (onboarding, "private func backToSetupChoice(", ["await OnboardingSetupUndo.removeProfile("])
        ]
        for (text, marker, boundaries) in routes {
            let route = try body(text, after: marker)
            let boundary = boundaries.compactMap { route.range(of: $0)?.lowerBound }.min()
            XCTAssertNotNil(boundary, "\(marker) must await the tested publication/removal owner")
            guard let boundary else { continue }
            for write in ["settings.activeProfileId =", "settingsManager.activeProfileId =",
                          "profiles.removeAll", "profiles[idx].", "UserDefaults.standard.set(",
                          "KeychainHelper.shared.deletePassword(", "dismiss()", "showSavedConfirmation = true",
                          "setupProfileID = nil"] {
                if let location = route.range(of: write)?.lowerBound {
                    XCTAssertLessThan(boundary, location, "\(marker) must finish its boundary before \(write)")
                }
            }
        }
        let appear = try body(selection, after: ".onAppear")
        XCTAssertTrue(appear.contains("await loadProfiles("), "appearance must await a binding migration")
        XCTAssertTrue(appear.contains("await wireActiveProfile("), "appearance cannot bypass activation ownership")
        XCTAssertFalse(appear.contains("settings.activeProfileId ="), "appearance delegates first-profile selection")
        let connectAccount = try body(connector, after: "func connectAccount(")
        let promoteStart = try XCTUnwrap(connectAccount.range(of: "case .promote(let vaultID):")).upperBound
        let promote = String(connectAccount[promoteStart...])
        XCTAssertFalse(promote.contains("settings.activeProfileId ="),
            "promotion's source-history selection must use the existing awaited activation boundary")
        XCTAssertTrue(promote.contains("try await podcastManager.promoteVaultToPro("),
            "the promotion manager owns the coherent source activation")
        XCTAssertTrue(promote.contains("capturedSource: source"),
            "promotion must carry its original binding lifetime across the server wait")
        let managerSource = try source("State/PodcastManager.swift")
        let promotionBody = try body(managerSource, after: "func promoteVaultToPro(")
        let publication = try body(promotionBody, after: "try await withDiscoveryBindingPublication(")
        XCTAssertTrue(publication.contains("try validatePromotionSource(source,"),
            "the fenced publisher rechecks the original visible source before activation")
        XCTAssertTrue(publication.contains("activatePromotedProfile(converted, client: client)"),
            "an explicitly selected inactive source is activated inside the publication fence")
        let activation = try body(managerSource, after: "private func activatePromotedProfile(")
        let activeID = try XCTUnwrap(activation.range(of: "settingsManager.activeProfileId = profile.id"))
        let actionScope = try XCTUnwrap(activation.range(of: "switchActiveProfile(to: profile.id)"))
        let client = try XCTUnwrap(activation.range(of: "setSyncClient(client, deviceId: profile.deviceId)"))
        XCTAssertLessThan(activeID.lowerBound, actionScope.lowerBound)
        XCTAssertLessThan(actionScope.lowerBound, client.lowerBound,
            "promotion publishes active ID and source history scope before installing its client")
    }

    // MARK: - (b) The switch cancels

    /// `activateProfile` calls `cancelActiveSync()` before it writes the new id. This pins what that call does to the old
    /// pipeline: it stops before it writes anything under the new profile.
    func test_cancelActiveSync_beforeTheSwitch_stopsTheOldPipelineBeforeItWritesUnderTheNewProfile() async throws {
        let first = await startAndParkProfileASync()

        manager.cancelActiveSync()
        try await switchToProfileB()
        await waitUntil { self.fetcher.releasedByCancellation }
        fetcher.release()
        let outcome = await first.value

        XCTAssertFalse(outcome.completed, "the cancelled pipeline reports that it did not finish")
        XCTAssertFalse(storedUrls(profileB).contains(feedX))
        let pushedToA = await spyA.pushedAdds
        XCTAssertEqual(pushedToA, [])
    }

    /// The view cannot be driven from a unit test, so the call order in `activateProfile` is pinned from its source: the
    /// cancel comes before the write of `activeProfileId`.
    func test_activateProfile_cancelsTheActiveSync_beforeItWritesTheActiveProfileId() throws {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        url.appendPathComponent("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)

        let start = try XCTUnwrap(source.range(of: "private func activateProfile(_ profile: ServerProfile) async throws -> Bool {"),
                                  "activateProfile moved: update this guard")
        let body = String(source[start.upperBound...])
        let cancel = try XCTUnwrap(body.range(of: "podcastManager.cancelActiveSync()"), "activateProfile must cancel the active sync")
        let write = try XCTUnwrap(body.range(of: "settings.activeProfileId = profile.id"), "activateProfile writes the new id")
        XCTAssertLessThan(cancel.lowerBound, write.lowerBound,
                          "the old sync is cancelled before the new id is written, or it reads the new profile live")
        // M-2: activating the profile that is already active must not cancel and restart its own sync.
        let guardRange = try XCTUnwrap(body.range(of: "if settings.activeProfileId != profile.id {"),
                                       "the cancel is conditional on the profile changing")
        XCTAssertLessThan(guardRange.lowerBound, cancel.lowerBound, "the cancel sits inside the profile-changed check")
        XCTAssertLessThan(cancel.lowerBound, write.lowerBound)
    }
}

// MARK: - Test doubles

/// Parks the fetch of one URL until released, or until the fetching task is cancelled, and answers the rest from `stubbed`.
private final class HoldingFeedFetcher: FeedFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var heldUrl: String?
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    private var cancelled = false
    var stubbed: [String: (podcast: ParsedPodcast, episodes: [ParsedEpisode])] = [:]

    func hold(_ url: String) { lock.withLock { heldUrl = url; released = false; cancelled = false } }
    var isHolding: Bool { lock.withLock { waiting != nil } }
    var releasedByCancellation: Bool { lock.withLock { cancelled } }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume()
    }

    func invalidateValidators(for urls: [String]) async {}

    func fetchFeed(url feedUrl: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? {
        let parks = lock.withLock { feedUrl == heldUrl && !released }
        if parks {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let resumeNow = lock.withLock { () -> Bool in
                        if released { return true }
                        waiting = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                lock.withLock { cancelled = true }
                release()
            }
        }
        return stubbed[feedUrl]
    }
}
