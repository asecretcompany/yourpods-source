import XCTest
import SwiftData
@testable import YourPods

/// Where `completionRemainingSec` actually reaches, and it is wider than "played-ness".
///
/// `effectiveCompletionThreshold` has six call sites and only three of them are gated off
/// for Pro accounts by `completionIsServerAuthoritative`:
///
/// | Site | What it decides | Gated off for Pro? |
/// |---|---|---|
/// | `positionImpliesCompletion` (three sites) | sets `isPlayed` | **yes** |
/// | `EpisodeActionSyncService` conflict suppression | whether a conflict sheet is raised | **no** |
/// | `EpisodeActionSyncService` `.ask` resolution | which position wins | **no** |
/// | `SyncStore` `.ask` resolution | which position wins | **no** |
///
/// So the new setting changes **played-ness** for gPodder/Nextcloud only, but it changes
/// **conflict suppression and `.ask` position resolution for Pro accounts too.** Both move
/// in the same direction — a lower threshold means more positions read as effectively
/// complete, so *fewer* conflict sheets and more `max(local, server)` resolutions — and
/// neither can mark anything played. That is consistent with what the setting means, and it
/// is written down here rather than discovered as a surprise regression in the conflict UI
/// three builds later.
///
/// Every episode here is **ten minutes long**, deliberately. The new clause only binds below
/// `20 x C` — 20:00 at the shipped default — so an hour-long fixture would exercise none of
/// this and pass whatever the code did. At 600s the two thresholds are 570 (clause off) and
/// 540 (clause at 60), and every test below places a position in that 30-second window so
/// the assertion can only be satisfied by the intended value.
@MainActor
final class CompletionRemainingReachTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!

    private let testProfileId = "test-completion-remaining-reach"

    /// 0.95 x 600 = 570. The answer with the clause switched off.
    private let thresholdWithClauseOff = 570
    /// 600 - 60 = 540. The answer at the shipped default.
    private let thresholdAtDefault = 540
    /// Inside the window the two disagree about — the only positions that prove anything.
    private let positionInsideTheWindow = 550

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        container = try! ModelContainer(for: Podcast.self, Episode.self,
                                        configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
    }

    override func tearDown() async throws {
        clearTestDefaults()
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        for key in ["activeProfileId",
                    "subscriptionUrls_\(testProfileId)",
                    "lastEpisodeActionSync_\(testProfileId)",
                    "episodeActionMap",
                    "syncConflictCounts"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Fixtures

    /// A real `YourPodsProClient` — the apply path decides by type, and no request is made.
    private func makeProClient() -> YourPodsProClient {
        YourPodsProClient(baseUrl: "https://api.yourpods.app",
                          authProvider: StubAuthProvider(),
                          session: URLSession(configuration: .ephemeral))
    }

    @discardableResult
    private func insertPodcast(url: String, localPosition: Int) -> Podcast {
        let podcast = Podcast(url: url, title: "Test Podcast")
        context.insert(podcast)
        let episode = Episode(guid: "ep-guid-1",
                              title: "Episode One",
                              audioUrl: "https://cdn.example.com/ep1.mp3",
                              pubDate: Date(),
                              durationSeconds: 600,
                              podcast: podcast)
        episode.isPlayed = false
        episode.listenedSeconds = localPosition
        context.insert(episode)
        try! context.save()
        manager.associateWithCurrentProfile(url: url)
        manager.loadSubscriptions()
        return podcast
    }

    private func serverAction(_ podcast: Podcast,
                              position: Int,
                              device: String = "yourpods-web-abcd1234",
                              timestamp: Int? = nil) -> EpisodeAction {
        EpisodeAction(podcast: podcast.url,
                      episode: "https://cdn.example.com/ep1.mp3",
                      guid: "ep-guid-1",
                      action: "play",
                      timestamp: timestamp ?? Int(Date().timeIntervalSince1970),
                      position: position,
                      started: 0,
                      total: 600,
                      device: device)
    }

    private func seedActionMap(_ action: EpisodeAction) {
        if let data = try? JSONEncoder().encode(["ep-guid-1": action]) {
            UserDefaults.standard.set(data, forKey: "episodeActionMap")
        }
        manager.loadActionMap()
    }

    /// A settings manager on its own `UserDefaults` suite — `.standard` is written by ~20
    /// other test files, so a shared one would make these assertions depend on run order.
    private func isolatedSettings(completionRemaining: Int) -> SettingsManager {
        let suite = "CompletionRemainingReachTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = SettingsManager(defaults: defaults)
        settings.completionRemainingSeconds = completionRemaining
        return settings
    }

    // MARK: - Ungated site 1: `.ask` position resolution, on the main path

    /// A **Pro** account, so `completionIsServerAuthoritative` is on and played-ness is the
    /// server's. The `.ask` resolution is not gated by it, so this is the setting changing
    /// behaviour for a Pro user — and the change is that a disagreement the app used to ask
    /// about is now resolved silently, because both positions are effectively at the end.
    func test_askResolution_onPro_treatsThePositionAsComplete_atTheShippedDefault() {
        let podcast = insertPodcast(url: "https://example.com/ask-pro",
                                    localPosition: positionInsideTheWindow)
        manager.setSyncClient(makeProClient(), deviceId: "yourpods-iPhone-test")
        seedActionMap(serverAction(podcast, position: 300))

        let conflicts = manager.applyEpisodeActions(strategy: .ask)

        XCTAssertTrue(conflicts.isEmpty,
                      "\(positionInsideTheWindow)s of 600 is past the \(thresholdAtDefault)s bar, so the gap is not a "
                      + "disagreement worth a sheet — with the clause off the bar is \(thresholdWithClauseOff) and this raises one")
        XCTAssertEqual(podcast.episodes.first?.listenedSeconds, positionInsideTheWindow,
                       "effectively complete resolves to max(local, server), keeping the further position")
        XCTAssertEqual(podcast.episodes.first?.isPlayed, false,
                       "and none of this marks it played — that is the gated half, and the account is Pro")
    }

    /// The provider is read on every use, not snapshotted at construction.
    ///
    /// `EpisodeActionSyncService` is built in `PodcastManager.init`, *before* `settingsManager`
    /// is assigned, so a stored `Int` would be captured as the fallback and stay there for the
    /// process lifetime — the setting would appear to work in a fresh install and never
    /// change again. Turning the clause off here has to restore the old bar; if it does not,
    /// the value was frozen.
    func test_theSettingIsReadLive_soTurningTheClauseOffRestoresTheOldBar() {
        let podcast = insertPodcast(url: "https://example.com/ask-live",
                                    localPosition: positionInsideTheWindow)
        manager.setSyncClient(makeProClient(), deviceId: "yourpods-iPhone-test")
        manager.settingsManager = isolatedSettings(completionRemaining: 0)
        seedActionMap(serverAction(podcast, position: 300))

        let conflicts = manager.applyEpisodeActions(strategy: .ask)

        XCTAssertFalse(conflicts.isEmpty,
                       "with the clause off, \(positionInsideTheWindow)s is short of \(thresholdWithClauseOff)s and the "
                       + "gap is a real disagreement again — a frozen provider would have suppressed it")
    }

    /// EDGE: no `settingsManager` at all must fall back to the shipped default, never to `0`.
    ///
    /// `0` is the tempting fallback — it is `Int`'s zero and it makes the clause inert — and
    /// it is wrong in the way that is hardest to notice: the app would behave correctly in
    /// every test that wires a settings manager and switch the feature off for every code
    /// path that does not. This test is the whole suite's stand-in for that path, since no
    /// other test here assigns one either.
    func test_withNoSettingsManager_theFallbackIsTheShippedDefault_notZero() {
        let podcast = insertPodcast(url: "https://example.com/ask-fallback",
                                    localPosition: positionInsideTheWindow)
        manager.setSyncClient(makeProClient(), deviceId: "yourpods-iPhone-test")
        XCTAssertNil(manager.settingsManager, "precondition: nothing supplies the value")
        seedActionMap(serverAction(podcast, position: 300))

        XCTAssertTrue(manager.applyEpisodeActions(strategy: .ask).isEmpty,
                      "a nil settingsManager must answer \(EpisodeCompletionRule.defaultCompletionRemainingSeconds), "
                      + "not 0 — at 0 this raises a conflict")
    }

    // MARK: - Ungated site 2: `.ask` position resolution, on the background actor

    /// `SyncStore` carries its own copy of the `.ask` branch, and it is the one that runs
    /// during a real cooperative sync. A value threaded only through the MainActor path
    /// would leave the branch users actually hit reading the old bar.
    func test_askResolution_inSyncStore_readsTheValueItWasGiven() async {
        let podcast = insertPodcast(url: "https://example.com/ask-store",
                                    localPosition: positionInsideTheWindow)
        let store = SyncStore(container: container)

        for (remaining, expectConflict) in [(60, false), (0, true)] {
            let outcome = await store.applyEpisodeActions(
                actionMap: ["ep-guid-1": serverAction(podcast, position: 300)],
                strategy: .ask,
                deviceId: "yourpods-iPhone-test",
                completionIsServerAuthoritative: true,
                completionRemainingSeconds: remaining
            )
            XCTAssertEqual(outcome.conflicts.isEmpty, !expectConflict,
                           "SyncStore with completionRemaining=\(remaining): bar is "
                           + "\(remaining == 60 ? thresholdAtDefault : thresholdWithClauseOff)s")
        }
    }

    // MARK: - The gated site: played-ness, which moves for gPodder and Vault only

    /// The half that does set `isPlayed`, and the half a Pro account never sees.
    ///
    /// For gPodder, Nextcloud and Vault the position heuristic is the only completion signal
    /// there is, so lowering the bar genuinely completes episodes that used to sit unplayed
    /// forever. Both rows share one fixture and differ only in the setting.
    func test_playedness_movesForANonProProfile_andOnlyBecauseOfTheSetting() {
        for (remaining, expectPlayed) in [(60, true), (0, false)] {
            clearTestDefaults()
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            container = try! ModelContainer(for: Podcast.self, Episode.self,
                                            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            context = container.mainContext
            manager = PodcastManager(modelContext: context)

            // No Pro client — gPodder / Nextcloud / Vault, where the heuristic still runs.
            let podcast = insertPodcast(url: "https://example.com/played-\(remaining)", localPosition: 0)
            manager.settingsManager = isolatedSettings(completionRemaining: remaining)
            seedActionMap(serverAction(podcast, position: 545))

            manager.applyEpisodeActions(strategy: .serverWins)

            XCTAssertEqual(podcast.episodes.first?.isPlayed, expectPlayed,
                           "545s of 600 clears \(thresholdAtDefault)s but not \(thresholdWithClauseOff)s — "
                           + "with completionRemaining=\(remaining) it must be played=\(expectPlayed)")
        }
    }

    // MARK: - Ungated site 3: the conflict sheet itself, on the pull path

    /// The site with the most direct user consequence: whether a sync conflict sheet appears.
    ///
    /// This one runs in `syncEpisodeActions`, before anything is applied, and it is not
    /// gated by `completionIsServerAuthoritative` either — so a Pro user with two devices
    /// sees fewer interruptions after this change. Both rows share one fixture (this device
    /// at 550s, another device at 300s, a real disagreement of 250s) and differ only in the
    /// setting, so the suppression can only be coming from the threshold.
    func test_pullConflictSuppression_readsTheSetting() async throws {
        for (remaining, expectConflict) in [(60, false), (0, true)] {
            clearTestDefaults()
            UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
            container = try! ModelContainer(for: Podcast.self, Episode.self,
                                            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            context = container.mainContext
            manager = PodcastManager(modelContext: context)

            let thisDevice = "yourpods-iPhone-test"
            let podcast = insertPodcast(url: "https://example.com/pull-\(remaining)", localPosition: 0)

            let existing = serverAction(podcast, position: positionInsideTheWindow,
                                        device: thisDevice, timestamp: 1000)
            if let data = try? JSONEncoder().encode(["ep-guid-1": existing]) {
                UserDefaults.standard.set(data, forKey: "episodeActionMap")
            }

            let incoming = serverAction(podcast, position: 300, device: "other-ipad", timestamp: 2000)
            let mockClient = SameDeviceMockSyncClient()
            await mockClient.setActions([incoming])

            let service = EpisodeActionSyncService(
                modelContext: context,
                subscriptionsProvider: { [weak self] in self?.manager.subscriptions ?? [] },
                syncClientProvider: { mockClient },
                profileIdProvider: { self.testProfileId },
                deviceIdProvider: { thisDevice },
                completionRemainingProvider: { remaining }
            )
            service.loadActionMap()

            let conflicts = try await service.syncEpisodeActions(force: true, strategy: .ask)

            XCTAssertEqual(!conflicts.isEmpty, expectConflict,
                           "completionRemaining=\(remaining): the bar is "
                           + "\(remaining == 60 ? thresholdAtDefault : thresholdWithClauseOff)s and this device sits at "
                           + "\(positionInsideTheWindow)s — a sheet must \(expectConflict ? "appear" : "not appear")")
        }
    }
}
