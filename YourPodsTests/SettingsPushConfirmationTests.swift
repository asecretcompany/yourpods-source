import XCTest
import SwiftData
@testable import YourPods

/// Tests for the settings-sync push-confirmation fix.
///
/// `SettingsManager.applyFromProfile` used to advance the merge base (`proSettingsBase_*`)
/// the instant it computed a push payload — before `ProSyncOrchestrator` ever attempted the
/// `PATCH`. A failed, offline, or cancelled push left the base claiming the server had a
/// value it was never told, so `resolveSettingKey` read the key as clean forever: never
/// retried, and silently overwritten by the server's stale value on the next pull. See
/// `commitProfilePush` and the widened rollback in `applyFromProfile`'s four return sites.
///
/// Follows `SettingsSyncLayoutTests`'s setup pattern: an injected `UserDefaults` suite for
/// the `SettingsManager`-level tests, never the real app preference domain.
final class SettingsPushConfirmationTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "SettingsPushConfirmationTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func manager() -> SettingsManager { SettingsManager.withTestAccounts(defaults: defaults) }

    // MARK: - The bug itself

    /// This is the regression test that would have caught the shipped defect: a push that
    /// is queued but never confirmed (offline / 5xx / timeout / BGTask expiry / cancellation)
    /// must be retried, and the local value it was protecting must NOT be silently replaced
    /// by the server's older value on the next cycle.
    func test_unconfirmedPush_isRetried_andDoesNotLoseTheLocalChange() {
        let m = manager()
        // Establish a clean base at the platform defaults — nothing to push here, so this
        // step behaves identically whether or not the fix is present.
        _ = m.applyFromProfile(nil, profileName: "p")
        let original = m.playbackSpeed

        m.playbackSpeed = 1.7
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(original)], updatedAt: nil)

        let push1 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertEqual(push1["playbackSpeed"], .double(1.7), "the local change must be queued for push")
        // Deliberately no confirmation call — simulates a PATCH that was attempted but failed.

        let push2 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertEqual(push2["playbackSpeed"], .double(1.7),
                       "an unconfirmed push must go out again next cycle")
        XCTAssertEqual(m.playbackSpeed, 1.7,
                       "the server's older value must not silently overwrite a still-unconfirmed local change")
    }

    // MARK: - A confirmed push settles

    /// The positive twin of the regression test above: once `commitProfilePush` sees the
    /// payload that actually went out, the key must stop being retried.
    func test_confirmedPush_isNotPushedAgain() {
        let m = manager()
        _ = m.applyFromProfile(nil, profileName: "p")
        let original = m.playbackSpeed

        m.playbackSpeed = 1.7
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(original)], updatedAt: nil)

        let push1 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertEqual(push1["playbackSpeed"], .double(1.7))
        m.commitProfilePush(push1, profileName: "p")

        let push2 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertNil(push2["playbackSpeed"], "a confirmed push must not be retried")
    }

    // MARK: - Confirmation is per-key, not per-cycle

    /// A key the server changed must be adopted — and stay adopted — even while some OTHER
    /// key's push is still unconfirmed. Confirmation state is per-key; one key's failed PATCH
    /// must not make an unrelated, already-adopted key read as dirty.
    func test_adoptedKey_commitsImmediately_evenWhileAnotherKeysPushIsUnconfirmed() {
        let m = manager()
        _ = m.applyFromProfile(nil, profileName: "p")
        let originalSpeed = m.playbackSpeed

        m.playbackSpeed = 1.7   // local edit — will be pushed, and will go unconfirmed
        let remote = ProProfileSettings(profileName: "p", payload: [
            "playbackSpeed": .double(originalSpeed),   // unchanged on the server -> local wins, pushed
            "skipForwardSec": .int(45)                  // changed on the server -> adopted, not pushed
        ], updatedAt: nil)

        let push = m.applyFromProfile(remote, profileName: "p")
        XCTAssertEqual(push["playbackSpeed"], .double(1.7))
        XCTAssertNil(push["skipForwardSec"], "an adopted key is never pushed")
        XCTAssertEqual(m.skipForwardSeconds, 45, "the server's change must be adopted locally")
        // No commit — the playbackSpeed push simulates a failed PATCH.

        let push2 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertNil(push2["skipForwardSec"],
                     "the adopted key must not read dirty just because a DIFFERENT key's push failed")
        XCTAssertEqual(push2["playbackSpeed"], .double(1.7), "the unconfirmed key is still retried")
    }

    // MARK: - commitProfilePush commits the captured payload

    /// `commitProfilePush` must record the payload it was HANDED, not a fresh read of
    /// current local state — a value edited while the PATCH was in flight must stay dirty.
    func test_commitProfilePush_commitsTheCapturedPayload_notCurrentLocalState() {
        let m = manager()
        _ = m.applyFromProfile(nil, profileName: "p")
        let original = m.playbackSpeed

        m.playbackSpeed = 1.7
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(original)], updatedAt: nil)
        let push = m.applyFromProfile(remote, profileName: "p")
        XCTAssertEqual(push["playbackSpeed"], .double(1.7))

        // Edited again AFTER the payload was captured but BEFORE the PATCH's response lands.
        m.playbackSpeed = 2.0
        m.commitProfilePush(push, profileName: "p")   // commits the OLD captured value (1.7)

        // The next cycle's pull must reflect what the server ACCEPTED (1.7), not the
        // pre-push value: re-using the first cycle's `remote` here would advertise the
        // old value against a base of 1.7, which is a genuine both-sides conflict that
        // `.ask` (the default strategy) resolves server-canonically — testing conflict
        // resolution rather than the commit-the-captured-payload invariant this covers.
        let remoteAfterPush = ProProfileSettings(profileName: "p",
                                                 payload: ["playbackSpeed": .double(1.7)],
                                                 updatedAt: nil)
        let push2 = m.applyFromProfile(remoteAfterPush, profileName: "p")
        XCTAssertEqual(push2["playbackSpeed"], .double(2.0),
                       "the value edited while the request was in flight must stay dirty and go out next cycle")
    }

    // MARK: - EDGE: commitProfilePush is idempotent

    func test_EDGE_emptyPayloadCommit_isNoOp() {
        let m = manager()
        _ = m.applyFromProfile(nil, profileName: "p")
        let original = m.playbackSpeed
        m.playbackSpeed = 1.7
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(original)], updatedAt: nil)
        _ = m.applyFromProfile(remote, profileName: "p")

        m.commitProfilePush([:], profileName: "p")

        let push2 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertEqual(push2["playbackSpeed"], .double(1.7), "an empty commit must not confirm anything")
    }

    func test_EDGE_doubleCommit_isNoOp() {
        let m = manager()
        _ = m.applyFromProfile(nil, profileName: "p")
        let original = m.playbackSpeed
        m.playbackSpeed = 1.7
        let remote = ProProfileSettings(profileName: "p", payload: ["playbackSpeed": .double(original)], updatedAt: nil)
        let push = m.applyFromProfile(remote, profileName: "p")

        m.commitProfilePush(push, profileName: "p")
        m.commitProfilePush(push, profileName: "p")   // second commit must be harmless

        let push2 = m.applyFromProfile(remote, profileName: "p")
        XCTAssertNil(push2["playbackSpeed"], "double commit must remain confirmed, not reopen or corrupt the base")
    }

    // MARK: - Free tier: the merge still computes the push set while reads are gated

    /// `applyFromProfile` still computes a free-tier push set and a confirmed push still
    /// settles it. Whether the PATCH is SENT is the orchestrator's call, and a free account's
    /// never is (`FreeTierSettingsWriteGateTests`).
    /// `SettingsSyncLayoutTests.test_upgradingToProPushesTheAccumulatedLayout` and
    /// `test_freeTierWithAServerView_keepsTheLayoutDirty` pin the layout-key half of this;
    /// this pins it for an ordinary (non-layout) key.
    func test_freeTier_successfulPushOfANonLayoutKey_stillAdvancesTheBase() {
        let m = manager()
        m.proSettingsReadGated = true
        _ = m.applyFromProfile(nil, profileName: "p")

        m.playbackSpeed = 1.7
        let push = m.applyFromProfile(nil, profileName: "p")
        XCTAssertEqual(push["playbackSpeed"], .double(1.7), "free tier still pushes non-layout customizations")
        m.commitProfilePush(push, profileName: "p")

        let push2 = m.applyFromProfile(nil, profileName: "p")
        XCTAssertNil(push2["playbackSpeed"], "a confirmed free-tier push must not repeat")
    }

    // MARK: - Every applyFromProfile branch defers confirmation

    /// Each of `applyFromProfile`'s four return sites must leave a pushed key OUT of the base
    /// until `commitProfilePush` runs. Table-driven over the four branches rather than four
    /// near-identical test methods.
    func test_everyApplyFromProfileBranch_leavesAPushedKeyUnconfirmedUntilCommitted() {
        struct Row {
            let name: String
            /// Prepares local/gate state for `m` (a fresh manager, `profile`'s namespace is
            /// otherwise untouched) and returns the `remote` to pass to BOTH cycles.
            let prepare: (SettingsManager, String) -> ProProfileSettings?
        }

        let rows: [Row] = [
            Row(name: "migration (legacy first-sync guard already set)") { m, profile in
                m.markProFirstSyncCompleted(profileName: profile)
                m.playbackSpeed = 1.7
                return nil
            },
            Row(name: "fresh device, no server view") { m, _ in
                m.playbackSpeed = 1.7
                return nil
            },
            Row(name: "fresh device, server reachable") { m, profile in
                var payload = m.asProfilePayload()
                m.playbackSpeed = 1.7                           // set here (a default is never seeded)
                payload.removeValue(forKey: "playbackSpeed")   // absent from remote -> seeded & pushed
                return ProProfileSettings(profileName: profile, payload: payload, updatedAt: nil)
            },
            Row(name: "steady state") { m, profile in
                let original = m.playbackSpeed
                _ = m.applyFromProfile(nil, profileName: profile)   // establish a base first
                m.playbackSpeed = 1.7
                return ProProfileSettings(profileName: profile, payload: ["playbackSpeed": .double(original)], updatedAt: nil)
            },
        ]

        for row in rows {
            // Each row needs its own UserDefaults store: the branches are told apart by
            // `playbackSpeed` relative to its platform default, and reusing `self.defaults`
            // across rows would leak that value from one row's setup into the next.
            let rowSuiteName = "SettingsPushConfirmationTests.branch.\(UUID().uuidString)"
            let rowDefaults = UserDefaults(suiteName: rowSuiteName)!
            defer { rowDefaults.removePersistentDomain(forName: rowSuiteName) }

            let m = SettingsManager.withTestAccounts(defaults: rowDefaults)
            let profile = "p"
            let remote = row.prepare(m, profile)

            let push1 = m.applyFromProfile(remote, profileName: profile)
            XCTAssertNotNil(push1["playbackSpeed"],
                            "[\(row.name)] expected playbackSpeed to be pushed on the first cycle")

            // No commit — simulates an unconfirmed / failed PATCH.
            let push2 = m.applyFromProfile(remote, profileName: profile)
            XCTAssertNotNil(push2["playbackSpeed"],
                            "[\(row.name)] a pushed key must not appear in the base until confirmed")
        }
    }
}

// MARK: - Orchestrator-level

/// Drives `ProSyncOrchestrator` with a stub `SyncClient`, following the harness shape in
/// `ProSyncOrchestratorTests.swift` (in-memory `ModelContainer`, real `PodcastManager` /
/// `PlayerManager`, an isolated playback-baseline file). `proProfileName` and
/// `testProfileId` are unique to this file so `UserDefaults.standard` state can never
/// collide with `ProSyncOrchestratorTests`'s "testpro" profile.
@MainActor
final class SettingsPushConfirmationOrchestratorTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var manager: PodcastManager!
    private var playerManager: PlayerManager!
    private var audioManager: AudioManager!
    private var settingsManager: SettingsManager!
    private var downloadManager: DownloadManager!
    private var baselineDir: URL!
    private let testProfileId = "test-profile-push-confirm"
    private let proProfileName = "pushconfirm-pro"

    override func setUp() async throws {
        try await super.setUp()
        clearTestDefaults()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        context = container.mainContext
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        manager = PodcastManager(modelContext: context)
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        playerManager.podcastManager = manager

        let proProfile = ServerProfile(
            id: testProfileId,
            name: "Push Confirm Test",
            baseUrl: "https://api.yourpods.app",
            username: "test",
            deviceId: "test-device",
            profileType: .yourpodsPro,
            proProfileName: proProfileName
        )
        let profiles = try! JSONEncoder().encode([proProfile])
        UserDefaults.standard.set(profiles, forKey: "serverProfiles")
        UserDefaults.standard.set(testProfileId, forKey: "activeProfileId")
        settingsManager = SettingsManager.withTestAccounts()
        downloadManager = DownloadManager()
        manager.downloadManager = downloadManager
        manager.settingsManager = settingsManager

        baselineDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-confirm-baselines-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: baselineDir, withIntermediateDirectories: true)
        playerManager.playbackBaselines = PlaybackBaselineStore(
            fileURL: baselineDir.appendingPathComponent("baselines.json")
        )
    }

    override func tearDown() async throws {
        clearTestDefaults()
        try? FileManager.default.removeItem(at: baselineDir)
        baselineDir = nil
        downloadManager = nil
        settingsManager = nil
        playerManager = nil
        audioManager = nil
        manager = nil
        context = nil
        container = nil
        try await super.tearDown()
    }

    private func clearTestDefaults() {
        let keys = [
            "activeProfileId",
            "subscriptionUrls_\(testProfileId)",
            "lastSubscriptionSync_\(testProfileId)",
            "lastEpisodeActionSync_\(testProfileId)",
            "pendingSubscriptionAdds_\(testProfileId)",
            "pendingSubscriptionFetches_\(testProfileId)",
            "pendingSubscriptionRemovals_\(testProfileId)",
            "episodeActionMap",
            "savedQueue",
            "savedCurrentItem",
            "savedCurrentPosition",
            "serverProfiles",
            "proFirstSyncCompleted_\(proProfileName)",
            "proSettingsBase_\(proProfileName)",
            "proSettingsBaseAccount_\(proProfileName)",
            "proFirstReconcileOwedAfterSwitch_\(proProfileName)",
            "proPodcastSettingsAccountChanged_\(proProfileName)",
            "proSettingsCarriedFromAnotherAccount_\(proProfileName)",
            "proFirstSyncGuardBeforeThisBuild_\(proProfileName)",
            "proPodcastSettingsBaseAccount_\(proProfileName)",
            "proPodcastSettingsFirstPullOwed_\(proProfileName)",
            "proPodcastSettingsFirstPullAfterSwitch_\(proProfileName)",
            "proPodcastSettingsCarriedFromAnotherAccount_\(proProfileName)",
        ]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func runSync(_ stub: SettingsPushStubClient) async {
        manager.setSyncClient(stub, deviceId: "test-device")
        playerManager.setSyncClient(stub, deviceId: "test-device")
        let orchestrator = ProSyncOrchestrator(client: stub)
        _ = await orchestrator.sync(
            podcastManager: manager,
            playerManager: playerManager,
            downloadManager: downloadManager,
            settingsManager: settingsManager,
            conflictStrategy: .serverWins
        )
    }

    /// The second defect: `applyFromProfile` persists the base BEFORE the `PATCH` is
    /// attempted. A failed push must leave the key dirty so it goes out again — not read as
    /// clean because the (already-advanced) base says it was sent.
    func test_failedPatch_leavesTheKeyDirtyForTheNextCycle() async {
        settingsManager.playbackSpeed = 1.7

        let stub = SettingsPushStubClient()
        await stub.setPatchProfileSettingsError(YourPodsProError.serverError(500))
        await runSync(stub)

        let attempts = await stub.patchCallCount
        XCTAssertEqual(attempts, 1, "the orchestrator must attempt the push")

        // A fresh local merge (bypassing the orchestrator) must still see the key as dirty —
        // the failed PATCH must not have advanced the base.
        let stillDirty = settingsManager.applyFromProfile(nil, profileName: proProfileName)
        XCTAssertEqual(stillDirty["playbackSpeed"], .double(1.7),
                       "a failed PATCH must leave the key dirty for the next cycle")
    }

    /// The positive twin of the test above: once the PATCH actually succeeds, the base
    /// must advance so the key is NOT retried forever.
    func test_successfulPatch_commitsTheBase_soTheKeyIsNotRetried() async {
        settingsManager.playbackSpeed = 1.7

        let stub = SettingsPushStubClient()
        await runSync(stub)

        let attempts = await stub.patchCallCount
        XCTAssertEqual(attempts, 1, "the orchestrator must push the customization")

        let stillPushed = settingsManager.applyFromProfile(nil, profileName: proProfileName)
        XCTAssertNil(stillPushed["playbackSpeed"],
                     "a successful PATCH must commit — the key must not be retried")
    }

    /// First defect's cancellation half: the pull's bare `catch` used to swallow
    /// `CancellationError`/`.requestCancelled` and fall through to `applyFromProfile(nil, …)`,
    /// which is NOT a no-op — the no-server-view branch writes a base unconditionally. A
    /// cancelled pull must stop before that happens.
    func test_cancelledPull_doesNotWriteABase() async {
        let stub = SettingsPushStubClient()
        await stub.setGetProfileSettingsError(YourPodsProError.requestCancelled)
        await runSync(stub)

        XCTAssertNil(UserDefaults.standard.data(forKey: "proSettingsBase_\(proProfileName)"),
                     "a cancelled pull must not fall through to applyFromProfile and write a base")
        let patchAttempts = await stub.patchCallCount
        XCTAssertEqual(patchAttempts, 0, "a cancelled pull must stop before the push, too")
    }
}

// MARK: - Stub SyncClient for the orchestrator-level tests

/// Minimal `SyncClient` conformance scoped to this file. Only the members with no protocol
/// default get real bodies (see `SyncClient.swift`'s `extension SyncClient` for the rest);
/// `getProfileSettings`/`patchProfileSettings` are overridden with configurable
/// success/failure so tests can simulate a failed PATCH or a cancelled pull.
actor SettingsPushStubClient: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { true }

    private var profileSettingsResponse: ProProfileSettings?
    private var getProfileSettingsError: Error?
    private var patchProfileSettingsError: Error?
    private(set) var patchedPayload: [String: AnyCodableValue]?
    private(set) var patchCallCount = 0

    func setProfileSettingsResponse(_ response: ProProfileSettings?) {
        profileSettingsResponse = response
    }

    func setGetProfileSettingsError(_ error: Error) {
        getProfileSettingsError = error
    }

    func setPatchProfileSettingsError(_ error: Error) {
        patchProfileSettingsError = error
    }

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        if let getProfileSettingsError { throw getProfileSettingsError }
        return profileSettingsResponse
    }

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        patchCallCount += 1
        if let patchProfileSettingsError { throw patchProfileSettingsError }
        patchedPayload = payload
    }

    // MARK: - Required protocol members with no default implementation

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
    }

    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }

    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }

    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
        QueueSyncResult(items: items, droppedItems: [])
    }

    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - Settings sync is Pro in both directions

/// Per the sync contract, a free account sends neither settings PATCH —
/// `PATCH /settings/profile` nor `PATCH /settings/profile/podcasts` — and after a 402
/// it stops instead of re-sending every tick. The server re-accepts both PATCHes
/// from free accounts until 26.9 ships (a carve-out for 26.8), so a 2xx from a free
/// account is not permission: the client holds the line itself.
///
/// The user-protection half matters most. An edit made while free stays dirty — the base
/// only advances in `commitProfilePush` after a 2xx — and the first Pro sync PATCHes it
/// instead of adopting the server's older value. 26.8 lost exactly that edit.
///
/// Drives `ProSyncOrchestrator.syncSettings` (the foreground's step 1) against a small
/// tiered settings server. Every row gets its own `UserDefaults` suite, so no verdict
/// leaks between rows or into other classes.
@MainActor
final class FreeTierSettingsWriteGateTests: XCTestCase {

    private var suiteName: String?
    private var defaults: UserDefaults!
    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var settings: SettingsManager!
    private var profileName = ""
    private let profileId = "free-tier-settings-gate"
    private static let podcastUrl = "https://example.com/free-tier-settings-gate.xml"

    override func setUp() async throws {
        try await super.setUp()
        resetDevice()
    }

    override func tearDown() async throws {
        tearDownDevice()
        podcastManager = nil
        container = nil
        try await super.tearDown()
    }

    /// A fresh device signed in to a Pro-profile account — also run between table rows.
    private func resetDevice() {
        tearDownDevice()
        let name = "FreeTierSettingsWriteGateTests.\(UUID().uuidString)"
        suiteName = name
        defaults = UserDefaults(suiteName: name)
        profileName = "freetier-\(UUID().uuidString)"
        let profile = ServerProfile(
            id: profileId, name: "Free tier", baseUrl: "https://api.yourpods.app",
            username: "test", deviceId: "test-device",
            profileType: .yourpodsPro, proProfileName: profileName
        )
        defaults.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profileId, forKey: "activeProfileId")
        settings = SettingsManager.withTestAccounts(defaults: defaults)

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        podcastManager.settingsManager = settings
    }

    private func tearDownDevice() {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        // The per-podcast confirmed-push record lives in the standard domain.
        if !profileName.isEmpty {
            for key in ["proPodcastSettingsBase_\(profileName)", "proPodcastSettingsBaseAccount_\(profileName)",
                        "proPodcastSettingsFirstPullOwed_\(profileName)",
                        "proPodcastSettingsFirstPullAfterSwitch_\(profileName)",
                        "proPodcastSettingsCarriedFromAnotherAccount_\(profileName)"] {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    /// Give this device one podcast with a local per-podcast override, so the
    /// per-podcast PATCH has something to send.
    private func addPodcastWithALocalOverride() {
        let podcast = Podcast(url: Self.podcastUrl, title: "Gated")
        var overrides = PodcastSettings()
        overrides.skipIntroSeconds = 30
        podcast.settings = overrides
        container.mainContext.insert(podcast)
        podcastManager.subscriptions = [podcast]
    }

    private func sync(_ server: TieredSettingsServer) async {
        await ProSyncOrchestrator(client: server).syncSettings(settingsManager: settings, podcastManager: podcastManager)
    }

    // MARK: - The gate

    /// One gate for every Pro-only write: the server's verdict, or any 402 this device
    /// remembers. An unknown verdict alone never blocks, so a Pro account is never
    /// stalled before /auth/session answers.
    func test_proSyncWritesBlocked_truthTable() {
        let rows: [(name: String, verdict: Bool?, settingsGated: Bool, queueGated: Bool, blocked: Bool)] = [
            ("verdict unknown, no 402 seen", nil, false, false, false),
            ("server says Pro", true, false, false, false),
            ("server says free", false, false, false, true),
            ("settings read 402'd, verdict unknown", nil, true, false, true),
            ("queue read 402'd, verdict unknown", nil, false, true, true),
        ]
        for row in rows {
            resetDevice()
            settings.proServerVerdict = row.verdict
            settings.proSettingsReadGated = row.settingsGated
            settings.proQueueReadGated = row.queueGated
            XCTAssertEqual(settings.proSyncWritesBlocked, row.blocked, row.name)
        }
    }

    /// A Pro verdict lifts every 402 this device remembers: a regained account must not
    /// stay blocked by the memory of a read it made while free.
    func test_aProVerdict_liftsEvery402Memory() {
        settings.recordProVerdict(isPro: false)
        settings.proSettingsReadGated = true
        settings.proQueueReadGated = true

        settings.recordProVerdict(isPro: true)

        XCTAssertFalse(settings.proSettingsReadGated, "a Pro verdict must clear the settings read's 402")
        XCTAssertFalse(settings.proQueueReadGated, "a Pro verdict must clear the queue read's 402")
        XCTAssertFalse(settings.proSyncWritesBlocked)
    }

    // MARK: - Neither PATCH goes out unless the account may sync settings

    private struct TierRow {
        let name: String
        /// /auth/session's answer before this sync (nil = not heard).
        let verdict: Bool?
        /// An earlier GET /settings/profile answered 402.
        var settingsReadGated = false
        /// An earlier GET /queue answered 402.
        var queueReadGated = false
        let serverIsPro: Bool
        /// This cycle's GET /settings/profile fails with no answer, so the gate has only
        /// what it already knew.
        var settingsReadOffline = false
        let mayWrite: Bool
    }

    private let tierRows: [TierRow] = [
        TierRow(name: "server says free; this cycle's settings read is offline",
                verdict: false, serverIsPro: false, settingsReadOffline: true, mayWrite: false),
        TierRow(name: "an earlier settings read was 402'd; offline now",
                verdict: nil, settingsReadGated: true, serverIsPro: false, settingsReadOffline: true, mayWrite: false),
        TierRow(name: "an earlier queue read was 402'd; offline now",
                verdict: nil, queueReadGated: true, serverIsPro: false, settingsReadOffline: true, mayWrite: false),
        TierRow(name: "this cycle's settings read is 402'd (the carve-out would accept the PATCH)",
                verdict: nil, serverIsPro: false, mayWrite: false),
        TierRow(name: "verdict unknown, never gated; offline",
                verdict: nil, serverIsPro: true, settingsReadOffline: true, mayWrite: true),
        TierRow(name: "server says Pro",
                verdict: true, serverIsPro: true, mayWrite: true),
    ]

    func test_syncSettings_sendsNeitherPatch_unlessTheAccountMaySyncSettings() async {
        for row in tierRows {
            resetDevice()
            if let verdict = row.verdict { settings.recordProVerdict(isPro: verdict) }
            settings.proSettingsReadGated = row.settingsReadGated
            settings.proQueueReadGated = row.queueReadGated
            settings.playbackSpeed = 1.7
            addPodcastWithALocalOverride()
            let server = TieredSettingsServer(isPro: row.serverIsPro)
            await server.setProfileReadOffline(row.settingsReadOffline)

            await sync(server)

            let profilePatches = await server.profilePatchAttempts.count
            let podcastPatches = await server.podcastPatchAttempts
            let podcastReads = await server.podcastReads
            if row.mayWrite {
                XCTAssertEqual(profilePatches, 1, "\(row.name): PATCH /settings/profile")
                XCTAssertEqual(podcastPatches, 1, "\(row.name): PATCH /settings/profile/podcasts")
            } else {
                XCTAssertEqual(profilePatches, 0, "\(row.name): a free account must not PATCH /settings/profile")
                XCTAssertEqual(podcastPatches, 0, "\(row.name): a free account must not PATCH /settings/profile/podcasts")
                XCTAssertEqual(podcastReads, 0,
                               "\(row.name): no per-podcast pull either — without the push before it, it would apply the server's copy over an unsent local edit")
                XCTAssertEqual(settings.playbackSpeed, 1.7, "\(row.name): the local edit is kept")
            }
        }
    }

    // MARK: - A 402 stops it; it does not re-send every tick

    /// Past the carve-out, a free account's PATCH answers 402. One 402 is enough: every
    /// later tick sends nothing until the verdict changes. The read is offline in both
    /// cycles, so the 402 on the write is the only thing the device learns.
    func test_a402OnEitherPatch_stopsEverySettingsWrite_untilTheVerdictChanges() async {
        let rows: [(name: String, editGlobal: Bool, editPodcast: Bool)] = [
            ("PATCH /settings/profile 402'd", true, false),
            ("PATCH /settings/profile/podcasts 402'd", false, true),
        ]
        for row in rows {
            resetDevice()
            if row.editGlobal { settings.playbackSpeed = 1.7 }
            if row.editPodcast {
                addPodcastWithALocalOverride()
                // A device that has synced this account's per-podcast settings before, so its push comes first and meets the
                // 402. On a first sync the pull comes first, and its 402 stops the step before any PATCH.
                UserDefaults.standard.set(SettingsManager.testAccountKey("test"), forKey: "proPodcastSettingsBaseAccount_\(profileName)")
            }
            let server = TieredSettingsServer(isPro: false, carveOut: false)
            await server.setProfileReadOffline(true)

            await sync(server)
            await sync(server)

            let profileAttempts = await server.profilePatchAttempts.count
            let podcastAttempts = await server.podcastPatchAttempts
            XCTAssertEqual(profileAttempts + podcastAttempts, 1, "\(row.name): the second tick must not re-send it")
            XCTAssertEqual(settings.proServerVerdict, false, "\(row.name): a 402 is the server's verdict")
            if row.editGlobal {
                XCTAssertEqual(settings.playbackSpeed, 1.7, "\(row.name): the local edit is kept")
            }
        }
    }

    /// A first sync for the account (no per-podcast record for it on this device), before the device knows its tier: the read
    /// comes first (the server's rule), and a free account's read answers 402, so no per-podcast PATCH is sent at all,
    /// even to a server that would still accept it under its carve-out for older builds.
    func test_aFirstSyncForTheAccount_readsBeforeAnyPerPodcastPatch_soAFreeAccountsReadSendsNone() async {
        addPodcastWithALocalOverride()
        let server = TieredSettingsServer(isPro: false, carveOut: true)
        await server.setProfileReadOffline(true)

        await sync(server)
        await sync(server)

        let podcastAttempts = await server.podcastPatchAttempts
        let podcastReads = await server.podcastReads
        XCTAssertEqual(podcastReads, 1, "the first sync reads the account's per-podcast settings, and the 402 stops the next")
        XCTAssertEqual(podcastAttempts, 0, "nothing is pushed before that read, and a 402 on it pushes nothing")
        XCTAssertEqual(settings.proServerVerdict, false)
    }

    // MARK: - Scenario: an edit made while free survives the upgrade

    private enum Signal { case authSession, inBand }

    /// Scenario (26.8's loss): Pro period → lapse → the user changes a setting while
    /// free → gated, no PATCH → the account becomes Pro again → the next sync PATCHes the
    /// edit, and the one after it does not undo it.
    ///
    /// Rows vary how the device hears about each change (/auth/session, or the settings
    /// read itself: 402 while free, 2xx once Pro) and whether the server still carries
    /// the 26.8 carve-out.
    func test_Scenario_aSettingChangedWhileFree_isPatchedAfterUpgrade_andSurvivesThePull() async {
        let rows: [(lapse: Signal, upgrade: Signal, carveOut: Bool)] = [
            (.authSession, .authSession, true),
            (.inBand, .inBand, true),
            (.authSession, .inBand, false),
            (.inBand, .authSession, false),
        ]
        for row in rows {
            let name = "lapse via \(row.lapse), upgrade via \(row.upgrade), carve-out \(row.carveOut ? "on" : "off")"
            resetDevice()
            let original = settings.playbackSpeed
            let server = TieredSettingsServer(isPro: true, carveOut: row.carveOut,
                                              profile: ["playbackSpeed": .double(original)])

            // Pro period: the first sync adopts the server's profile, seeds the keys the
            // server lacks (one PATCH), and settles the base.
            await sync(server)
            let proPeriodPatches = await server.profilePatchAttempts.count

            // The account lapses.
            await server.setPro(false)
            if row.lapse == .authSession { settings.recordProVerdict(isPro: false) }

            // The user changes a setting while free; two sync ticks pass.
            settings.playbackSpeed = 1.7
            await sync(server)
            await sync(server)
            let freePatches = await server.profilePatchAttempts.dropFirst(proPeriodPatches)
            XCTAssertTrue(freePatches.isEmpty, "\(name): no PATCH while free, got \(Array(freePatches))")
            XCTAssertEqual(settings.playbackSpeed, 1.7, "\(name): the local edit is kept while free")

            // The account becomes Pro again. The server still holds the old value.
            await server.setPro(true)
            if row.upgrade == .authSession { settings.recordProVerdict(isPro: true) }

            let beforeUpgradeSync = await server.profilePatchAttempts.count
            await sync(server)
            let proPatches = await server.profilePatchAttempts
            XCTAssertEqual(proPatches.count, beforeUpgradeSync + 1, "\(name): the first Pro sync must PATCH the edit")
            XCTAssertEqual(proPatches.last?["playbackSpeed"], .double(1.7), "\(name): the PATCH carries the free-tier edit")
            let serverValue = await server.profile["playbackSpeed"]
            XCTAssertEqual(serverValue, .double(1.7), "\(name): the server now has the edit")
            XCTAssertEqual(settings.playbackSpeed, 1.7, "\(name): the pull before the PATCH must not adopt the server's older value")

            await sync(server)
            let laterPatches = await server.profilePatchAttempts.count
            XCTAssertEqual(laterPatches, beforeUpgradeSync + 1, "\(name): a confirmed edit is not re-sent")
            XCTAssertEqual(settings.playbackSpeed, 1.7, "\(name): the edit survives the next pull")
        }
    }
}

/// A settings server with an account tier. A free account's reads answer 402. Its
/// PATCHes are ACCEPTED while `carveOut` is on (the server's carve-out for 26.8)
/// and answer 402 once it is gone. Every PATCH attempt is counted, accepted or not, so
/// a test can tell "the client withheld it" from "the server refused it".
private actor TieredSettingsServer: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { true }

    private var isPro: Bool
    private let carveOut: Bool
    private var profileReadOffline = false
    private(set) var profile: [String: AnyCodableValue]
    private(set) var profilePatchAttempts: [[String: AnyCodableValue]] = []
    private(set) var podcastPatchAttempts = 0
    private(set) var podcastReads = 0

    init(isPro: Bool, carveOut: Bool = true, profile: [String: AnyCodableValue] = [:]) {
        self.isPro = isPro
        self.carveOut = carveOut
        self.profile = profile
    }

    func setPro(_ pro: Bool) { isPro = pro }
    func setProfileReadOffline(_ offline: Bool) { profileReadOffline = offline }

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        if profileReadOffline {
            throw YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: "offline")
        }
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        return ProProfileSettings(profileName: profileName, payload: profile, updatedAt: nil)
    }

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        profilePatchAttempts.append(payload)
        guard isPro || carveOut else { throw YourPodsProError.subscriptionRequired(nil) }
        for (key, value) in payload { profile[key] = value }   // jsonb `||`: shallow, per key
    }

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] {
        podcastReads += 1
        guard isPro else { throw YourPodsProError.subscriptionRequired(nil) }
        return []
    }

    func pushPodcastSettingsBatch(
        profileName: String,
        items: [(podcastUrl: String, payload: [String: AnyCodableValue])]
    ) async throws {
        podcastPatchAttempts += 1
        guard isPro || carveOut else { throw YourPodsProError.subscriptionRequired(nil) }
    }

    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}

// MARK: - syncConflictStrategy left unset on the account

/// When in doubt, ask the user. The Nextcloud bridge reads the account's DEFAULT
/// settings profile only, and reads `syncConflictStrategy` as `serverWins` unless it is a non-empty string: absent, a stored
/// `null` and `""` all apply a newer Nextcloud position without asking (the server's Nextcloud
/// mirror). iOS shows and acts on `ask` meanwhile. So once
/// this device has a server view that leaves the key unset, it stores its own strategy there: in the same cycle as that read, once
/// per account (a marker recorded after the PATCH lands), and only on the default profile. Never over a word the server holds,
/// known or out of vocabulary. Every other key keeps the rule that a value the server omits is never pushed.
final class ConflictStrategyUnsetPushTests: XCTestCase {

    private var suiteNames: [String] = []
    private let profileId = "conflict-strategy-unset"

    override func tearDown() {
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suiteNames = []
        super.tearDown()
    }

    /// A fresh device on its own `UserDefaults` suite, removed in tearDown.
    private func makeDevice() -> (SettingsManager, UserDefaults) {
        let name = "ConflictStrategyUnsetPushTests.\(UUID().uuidString)"
        suiteNames.append(name)
        guard let defaults = UserDefaults(suiteName: name) else {
            XCTFail("could not create the isolated defaults suite")
            return (SettingsManager.withTestAccounts(defaults: .standard), .standard)
        }
        return (SettingsManager.withTestAccounts(defaults: defaults), defaults)
    }

    private func server(_ payload: [String: AnyCodableValue]) -> ProProfileSettings {
        ProProfileSettings(profileName: "yourpodspro", payload: payload, updatedAt: nil)
    }

    // MARK: Which server views owe the push

    private struct OwedRow {
        let name: String
        var profileName = "yourpodssync"
        let server: [String: AnyCodableValue]?
        var pick: SyncStrategy?
        var alreadyStored = false
        var heldWord: String?
        /// A build before this fix held a pulled `""` as an out-of-vocabulary word. This build never holds one, so the row writes
        /// what that build left on disk.
        var emptyStringHeldByAnEarlierBuild = false
        let expected: String?
    }

    /// The first row is the positive case. Every negative row below it differs from it in one input, so none passes vacuously.
    func test_owedConflictStrategyPush_decisionTable() {
        let rows: [OwedRow] = [
            OwedRow(name: "absent on the default profile: this device's default, ask",
                    server: ["playbackSpeed": .double(1.0)], expected: "ask"),
            OwedRow(name: "a stored null reads as unset to the bridge", server: ["syncConflictStrategy": .null], expected: "ask"),
            OwedRow(name: "a stored empty string reads as unset to the bridge",
                    server: ["syncConflictStrategy": .string("")], expected: "ask"),
            OwedRow(name: "the listener's own pick goes, not the default", server: [:], pick: .deviceWins, expected: "deviceWins"),
            OwedRow(name: "the Pro name is the same default profile", profileName: "yourpodspro", server: [:], expected: "ask"),
            OwedRow(name: "an empty name is the same default profile", profileName: "", server: [:], expected: "ask"),
            OwedRow(name: "an empty string held by an earlier build is no word: stored over", server: [:],
                    emptyStringHeldByAnEarlierBuild: true, expected: "ask"),
            // Negative rows.
            OwedRow(name: "a stored known word is the account's choice",
                    server: ["syncConflictStrategy": .string("serverWins")], expected: nil),
            OwedRow(name: "a stored ask needs nothing", server: ["syncConflictStrategy": .string("ask")], expected: nil),
            OwedRow(name: "an out-of-vocabulary word is held, never overwritten",
                    server: ["syncConflictStrategy": .string("futureValue")], expected: nil),
            OwedRow(name: "no server view: nothing is known to be unset", server: nil, expected: nil),
            OwedRow(name: "already stored once for this account", server: [:], alreadyStored: true, expected: nil),
            OwedRow(name: "a forked Sync Profile Name is not the profile the bridge reads",
                    profileName: "family", server: [:], expected: nil),
            OwedRow(name: "a held out-of-vocabulary word is not this device's to replace", server: [:], heldWord: "futureValue",
                    expected: nil),
        ]
        for row in rows {
            let (s, defaults) = makeDevice()
            if let pick = row.pick { s.syncConflictStrategy = pick }
            if row.alreadyStored { defaults.set(true, forKey: SettingsManager.conflictStrategyStoredKey(profileId: profileId)) }
            if let heldWord = row.heldWord {
                // Holds are per device, not per profile: another profile's pull left this one.
                s.applyFromProfileConfirmingPush(ProProfileSettings(profileName: "elsewhere",
                                                                    payload: ["syncConflictStrategy": .string(heldWord)],
                                                                    updatedAt: nil), profileName: "elsewhere")
                XCTAssertEqual(s.heldServerValue(forWireKey: "syncConflictStrategy"), heldWord, "\(row.name): precondition, held")
            }
            if row.emptyStringHeldByAnEarlierBuild {
                defaults.set("", forKey: "heldServerValue_syncConflictStrategy")
                XCTAssertEqual(s.heldServerValue(forWireKey: "syncConflictStrategy"), "", "\(row.name): precondition, held")
            }

            let owed = s.owedConflictStrategyPush(row.server.map(server), profileName: row.profileName, profileId: profileId, account: nil)

            if let expected = row.expected {
                XCTAssertEqual(owed, ["syncConflictStrategy": .string(expected)], "\(row.name): only this key, with this value")
            } else {
                XCTAssertEqual(owed, [:], "\(row.name): nothing owed")
            }
        }
    }

    /// The narrow scope: the steady-state merge itself still never pushes a value the server omits, for this key or any
    /// other. The one-time push is the only thing that sends `syncConflictStrategy`, and it sends nothing else.
    func test_theMergeStillPushesNoOmittedKey_andOnlyTheOneTimePushCarriesTheStrategy() {
        let (s, _) = makeDevice()
        s.applyFromProfileConfirmingPush(nil, profileName: "yourpodssync")   // an offline first reconcile seeds the base
        let omitting = server(["playbackSpeed": .double(s.playbackSpeed)])

        let merged = s.applyFromProfile(omitting, profileName: "yourpodssync")
        let owed = s.owedConflictStrategyPush(omitting, profileName: "yourpodssync", profileId: profileId, account: nil)

        XCTAssertEqual(merged, [:], "no key the server omits is pushed by the merge, glassAppearance and the rest included")
        XCTAssertEqual(Array(owed.keys), ["syncConflictStrategy"], "the one-time push carries this key alone")
    }

    // MARK: The marker

    /// Recorded only by a confirmed PATCH that carried the key to the default profile.
    func test_recordConflictStrategyStored_marksOnlyAConfirmedDefaultProfilePushThatCarriedTheKey() {
        let rows: [(name: String, payload: [String: AnyCodableValue], profileName: String, marked: Bool)] = [
            ("carried the key to the default profile", ["syncConflictStrategy": .string("ask")], "yourpodssync", true),
            ("carried the key to the default profile by its Pro name", ["syncConflictStrategy": .string("ask")], "yourpodspro", true),
            ("carried other keys only", ["playbackSpeed": .double(1.5)], "yourpodssync", false),
            ("carried the key to a fork", ["syncConflictStrategy": .string("ask")], "family", false),
        ]
        for row in rows {
            let (s, defaults) = makeDevice()
            s.recordConflictStrategyStored(row.payload, profileName: row.profileName, profileId: profileId, account: nil)
            XCTAssertEqual(defaults.bool(forKey: SettingsManager.conflictStrategyStoredKey(profileId: profileId)), row.marked, row.name)
            let owedAfter = s.owedConflictStrategyPush(server([:]), profileName: "yourpodssync", profileId: profileId, account: nil)
            XCTAssertEqual(owedAfter.isEmpty, row.marked, "\(row.name): a marked account is not asked again")
        }
    }

    /// The one-time store is owed once per ACCOUNT. A local
    /// profile signed in to another account is owed its own; the account it was stored for is not asked again. A marker from a
    /// build before the account was recorded (the fix first shipped keyed by the local profile alone) is adopted by the account active at
    /// its first check, so a device that stored it on a shipped build is not asked again by the same account.
    func test_owedConflictStrategyPush_isOwedOncePerAccount_andAShippedMarkerIsTheFirstAccountChecked() {
        let (s, defaults) = makeDevice()
        let unset = server(["playbackSpeed": .double(1.0)])
        defaults.set(true, forKey: SettingsManager.conflictStrategyStoredKey(profileId: profileId))

        XCTAssertEqual(s.owedConflictStrategyPush(unset, profileName: "yourpodssync", profileId: profileId, account: "host/uid-a"), [:],
                       "a shipped marker is adopted by the account checked first")
        XCTAssertEqual(defaults.string(forKey: SettingsManager.conflictStrategyStoredAccountKey(profileId: profileId)), "host/uid-a")
        XCTAssertEqual(s.owedConflictStrategyPush(unset, profileName: "yourpodssync", profileId: profileId, account: "host/uid-b"),
                       ["syncConflictStrategy": .string("ask")], "another account on the same local profile is owed its own")

        s.recordConflictStrategyStored(["syncConflictStrategy": .string("ask")], profileName: "yourpodssync", profileId: profileId,
                                       account: "host/uid-b")
        XCTAssertEqual(s.owedConflictStrategyPush(unset, profileName: "yourpodssync", profileId: profileId, account: "host/uid-b"), [:],
                       "once per account")
        XCTAssertEqual(s.owedConflictStrategyPush(unset, profileName: "yourpodssync", profileId: profileId, account: "host/uid-a"),
                       ["syncConflictStrategy": .string("ask")], "the marker names the last account it was stored for")
    }

    // MARK: A stored "" is unset, not a held word

    /// For this key only, `""` is what the bridge reads as unset, so it is not an out-of-vocabulary word: it is not held, and
    /// it does not replace the listener's pick. A real out-of-vocabulary word is still held (the twin row).
    func test_aStoredEmptyString_isNotHeld_andKeepsTheListenersPick_butAnUnknownWordIsStillHeld() {
        let rows: [(name: String, word: String, held: String?, reads: SyncStrategy)] = [
            ("empty string", "", nil, .deviceWins),
            ("unknown word", "futureValue", "futureValue", .ask),
        ]
        for row in rows {
            // Fresh adopt: the first reconcile with a server view.
            let (fresh, _) = makeDevice()
            fresh.syncConflictStrategy = .deviceWins
            fresh.applyFromProfileConfirmingPush(server(["syncConflictStrategy": .string(row.word)]), profileName: "yourpodssync")
            XCTAssertEqual(fresh.heldServerValue(forWireKey: "syncConflictStrategy"), row.held, "fresh adopt, \(row.name): held")
            XCTAssertEqual(fresh.syncConflictStrategy, row.reads, "fresh adopt, \(row.name): what the device acts on")

            // Steady state: the account stored deviceWins, then the server's value changed under it.
            let (steady, _) = makeDevice()
            steady.applyFromProfileConfirmingPush(server(["syncConflictStrategy": .string("deviceWins")]), profileName: "yourpodssync")
            XCTAssertEqual(steady.syncConflictStrategy, .deviceWins, "steady state, \(row.name): precondition")
            steady.applyFromProfileConfirmingPush(server(["syncConflictStrategy": .string(row.word)]), profileName: "yourpodssync")
            XCTAssertEqual(steady.heldServerValue(forWireKey: "syncConflictStrategy"), row.held, "steady state, \(row.name): held")
            XCTAssertEqual(steady.syncConflictStrategy, row.reads, "steady state, \(row.name): what the device acts on")
        }
    }
}

/// The unset-strategy push through the real reconcile entry point, `ProSyncOrchestrator.syncSettings`, against a settings server that stores what
/// a PATCH sends per key (jsonb `||`) and records the profile name each PATCH named. Each device has its own `UserDefaults` suite;
/// the standard-domain keys the per-podcast half writes under the wire profile name are restored afterwards.
@MainActor
final class ConflictStrategyUnsetPushOrchestratorTests: XCTestCase {

    private var suiteName: String?
    private var defaults: UserDefaults!
    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    private var settings: SettingsManager!
    private var profileId = ""
    private var standardSnapshot: [String: Any] = [:]
    private var snapshotNames: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        resetDevice(proProfileName: "yourpodssync")
    }

    override func tearDown() async throws {
        tearDownDevice()
        settings = nil
        podcastManager = nil
        container = nil
        try await super.tearDown()
    }

    /// A fresh device signed in to a YourPods account under `proProfileName`. Also run between table rows.
    private func resetDevice(proProfileName: String) {
        tearDownDevice()
        let name = "ConflictStrategyUnsetPushOrchestratorTests.\(UUID().uuidString)"
        suiteName = name
        defaults = UserDefaults(suiteName: name)
        profileId = "conflict-strategy-unset-\(UUID().uuidString)"
        let profile = ServerProfile(id: profileId, name: "Unset strategy", baseUrl: "https://api.yourpods.app",
                                    username: "test", deviceId: "test-device",
                                    profileType: .yourpodsPro, proProfileName: proProfileName)
        defaults.set(try! JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profileId, forKey: "activeProfileId")
        settings = SettingsManager.withTestAccounts(defaults: defaults)

        snapshotNames = [proProfileName, profileId]
        standardSnapshot = UserDefaults.standard.dictionaryRepresentation().filter { key, _ in
            snapshotNames.contains { key.contains($0) }
        }

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try! ModelContainer(for: Podcast.self, Episode.self, configurations: config)
        podcastManager = PodcastManager(modelContext: container.mainContext)
        podcastManager.settingsManager = settings
    }

    private func tearDownDevice() {
        if let suiteName { defaults?.removePersistentDomain(forName: suiteName) }
        suiteName = nil
        guard !snapshotNames.isEmpty else { return }
        let standard = UserDefaults.standard
        for key in standard.dictionaryRepresentation().keys where snapshotNames.contains(where: { key.contains($0) }) {
            if let saved = standardSnapshot[key] { standard.set(saved, forKey: key) } else { standard.removeObject(forKey: key) }
        }
        snapshotNames = []
        standardSnapshot = [:]
    }

    private func sync(_ server: UnsetStrategySettingsServer) async {
        await ProSyncOrchestrator(client: server).syncSettings(settingsManager: settings, podcastManager: podcastManager)
    }

    private var marked: Bool { defaults.bool(forKey: SettingsManager.conflictStrategyStoredKey(profileId: profileId)) }

    // MARK: The scenario

    /// Scenario: the first reconcile had no server view (offline), the listener never touched the setting, and the account
    /// leaves the key unset. The next reconcile with a server view PATCHes `"syncConflictStrategy":"ask"`, and nothing else,
    /// to the profile the bridge reads; after that nothing is sent again.
    func test_Scenario_offlineFirstReconcile_thenTheServerOmitsTheKey_patchesAskToTheDefaultProfile_once() async {
        let server = UnsetStrategySettingsServer(profile: ["playbackSpeed": .double(settings.playbackSpeed)])
        await server.setReadOffline(true)
        await sync(server)
        let offlinePatches = await server.patches
        XCTAssertEqual(offlinePatches, [], "precondition: an untouched device pushes nothing without a server view")

        await server.setReadOffline(false)
        await sync(server)

        let patches = await server.patches
        XCTAssertEqual(patches.count, 1, "the first reconcile with a server view stores the strategy")
        XCTAssertEqual(patches.first?.payload, ["syncConflictStrategy": .string("ask")],
                       "only the strategy: no other key the server omits is pushed")
        XCTAssertEqual(patches.first.map { YourPodsProClient.canonicalProfileName($0.profileName) }, "yourpodspro",
                       "to the default profile, the only one the bridge reads")
        let stored = await server.profile["syncConflictStrategy"]
        XCTAssertEqual(stored, .string("ask"), "the account now stores it, so the bridge honours Ask")
        XCTAssertTrue(marked, "and this account is marked once the PATCH landed")

        await sync(server)
        let later = await server.patches
        XCTAssertEqual(later.count, 1, "a stored value is not sent again")
    }

    /// The marker, not the server's copy, is what stops a second push: a server that loses the value again is not
    /// overwritten on every cycle (PATCH /settings/profile has no version guard).
    func test_theMarker_stopsASecondPush_whenTheServerLosesTheKeyAgain() async {
        let rows: [(name: String, storesNull: Bool)] = [
            ("another client stores null over it", true),
            ("the server never kept it", false),
        ]
        for row in rows {
            resetDevice(proProfileName: "yourpodssync")
            let server = UnsetStrategySettingsServer(profile: [:])
            await server.setReadOffline(true)
            await sync(server)
            await server.setReadOffline(false)
            if !row.storesNull { await server.setStoresPatches(false) }
            await sync(server)
            let first = await server.patches.filter { $0.payload["syncConflictStrategy"] != nil }.count
            XCTAssertEqual(first, 1, "\(row.name): precondition, the one-time push went out")

            if row.storesNull { await server.setStoredValue(.null) }
            await sync(server)
            await sync(server)

            let total = await server.patches.filter { $0.payload["syncConflictStrategy"] != nil }.count
            XCTAssertEqual(total, 1, "\(row.name): once per account, never again")
        }
    }

    /// A PATCH that fails records nothing, so the next cycle sends it again, until one lands.
    func test_aFailedPatch_isRetriedNextCycle_untilOneLands() async {
        let server = UnsetStrategySettingsServer(profile: ["playbackSpeed": .double(settings.playbackSpeed)])
        await server.setReadOffline(true)
        await sync(server)
        await server.setReadOffline(false)
        await server.setPatchError(YourPodsProError.serverError(500))
        await sync(server)
        let failed = await server.patches
        XCTAssertEqual(failed.map(\.payload), [["syncConflictStrategy": .string("ask")]], "attempted")
        XCTAssertFalse(marked, "a failed PATCH records no marker")

        await server.setPatchError(nil)
        await sync(server)
        let retried = await server.patches
        XCTAssertEqual(retried.map(\.payload), [["syncConflictStrategy": .string("ask")], ["syncConflictStrategy": .string("ask")]],
                       "the next cycle retries it")
        XCTAssertTrue(marked, "and marks the account once it lands")

        await sync(server)
        let settled = await server.patches.count
        XCTAssertEqual(settled, 2, "then nothing more")
    }

    /// A stored `null` or `""` reads as Server Wins to the bridge, so it is stored over once too. Rows cover both
    /// the steady-state merge (an offline first reconcile) and the fresh adopt (a first reconcile with a server view).
    func test_aStoredNullOrEmptyString_isStoredOverOnce_inEveryBranch() async {
        let values: [(name: String, value: AnyCodableValue?)] = [("absent", nil), ("null", .null), ("empty string", .string(""))]
        for firstOffline in [true, false] {
            for value in values {
                let name = "\(value.name), first reconcile \(firstOffline ? "offline" : "online")"
                resetDevice(proProfileName: "yourpodssync")
                var profile: [String: AnyCodableValue] = ["playbackSpeed": .double(settings.playbackSpeed)]
                if let stored = value.value { profile["syncConflictStrategy"] = stored }
                let server = UnsetStrategySettingsServer(profile: profile)
                if firstOffline {
                    await server.setReadOffline(true)
                    await sync(server)
                    await server.setReadOffline(false)
                }
                await sync(server)
                if !firstOffline {
                    // The fresh adopt seeds no default, so on a fresh device whose first read lands this
                    // PATCH is `owedConflictStrategyPush`'s alone, and it carries nothing else.
                    let patches = await server.patches
                    XCTAssertEqual(patches.map(\.payload), [["syncConflictStrategy": .string("ask")]],
                                   "\(name): the one-time push stores Ask for the bridge, and nothing else")
                }
                let stored = await server.profile["syncConflictStrategy"]
                XCTAssertEqual(stored, .string("ask"), "\(name): the account stores Ask")
                XCTAssertEqual(settings.syncConflictStrategy, .ask, "\(name): and the device still acts on Ask")
                XCTAssertTrue(marked, "\(name): marked")

                let before = await server.patches.count
                await sync(server)
                let after = await server.patches.count
                XCTAssertEqual(after, before, "\(name): nothing sent on the next cycle")
            }
        }
    }

    /// A build before this fix held a pulled `""` as an out-of-vocabulary word, and nothing in this build applies `""`, so that hold
    /// would never clear and the account would stay on Server Wins. It is no word: it is stored over once, and the next pull's
    /// `ask` replaces the hold.
    func test_anEmptyStringHeldByAnEarlierBuild_isStoredOver_andTheNextPullClearsTheHold() async {
        defaults.set("", forKey: "heldServerValue_syncConflictStrategy")   // what the earlier build left on disk
        XCTAssertEqual(settings.heldServerValue(forWireKey: "syncConflictStrategy"), "", "precondition: held")
        let server = UnsetStrategySettingsServer(profile: ["playbackSpeed": .double(settings.playbackSpeed),
                                                           "syncConflictStrategy": .string("")])
        await sync(server)

        let stored = await server.profile["syncConflictStrategy"]
        XCTAssertEqual(stored, .string("ask"), "the account stores Ask over the empty string")
        XCTAssertTrue(marked, "marked")

        await sync(server)
        XCTAssertNil(settings.heldServerValue(forWireKey: "syncConflictStrategy"), "the pulled ask replaces the hold")
        XCTAssertEqual(settings.syncConflictStrategy, .ask, "and the device acts on Ask")
        let patches = await server.patches.filter { $0.payload["syncConflictStrategy"] != nil }.count
        XCTAssertEqual(patches, 1, "stored once")
    }

    // MARK: A fork never reaches the bridge

    /// A renamed Sync Profile Name is a fork the bridge never reads, so nothing is sent there and no marker is recorded. The
    /// positive twin is the scenario above, on the default name.
    func test_aForkedSyncProfileName_neverPushesIt_andRecordsNoMarker() async {
        resetDevice(proProfileName: "family")
        let server = UnsetStrategySettingsServer(profile: ["playbackSpeed": .double(settings.playbackSpeed)])
        await server.setReadOffline(true)
        await sync(server)
        await server.setReadOffline(false)
        await sync(server)

        let reads = await server.reads
        XCTAssertEqual(reads.last, "family", "precondition: the fork's settings were read with a server view")
        let patches = await server.patches
        XCTAssertEqual(patches, [], "nothing is pushed to a fork")
        XCTAssertFalse(marked, "and no marker is recorded")
    }

    // MARK: The marker goes with the profile

    /// `PodcastManager.clearProfileData` forgets the marker with the profile (the production `SettingsManager` uses the
    /// standard domain, as does the cleanup), and leaves another profile's.
    func test_clearProfileData_forgetsTheMarker_andLeavesAnotherProfiles() {
        let other = "conflict-strategy-unset-other-\(UUID().uuidString)"
        let standard = UserDefaults.standard
        let key = SettingsManager.conflictStrategyStoredKey(profileId: profileId)
        let otherKey = SettingsManager.conflictStrategyStoredKey(profileId: other)
        let accountKey = SettingsManager.conflictStrategyStoredAccountKey(profileId: profileId)
        standard.set(true, forKey: key)
        standard.set("host/uid-a", forKey: accountKey)
        standard.set(true, forKey: otherKey)
        defer { standard.removeObject(forKey: otherKey) }
        XCTAssertTrue(standard.bool(forKey: key), "precondition: the marker is stored")

        podcastManager.clearProfileData(profileId: profileId)

        XCTAssertNil(standard.object(forKey: key), "the cleared profile's marker is gone")
        XCTAssertNil(standard.object(forKey: accountKey), "and the account it was stored for")
        XCTAssertTrue(standard.bool(forKey: otherKey), "another profile's marker stays")
    }
}

/// One PATCH as the settings server received it.
struct UnsetStrategyPatch: Equatable, Sendable {
    let profileName: String
    let payload: [String: AnyCodableValue]
}

/// A Pro settings server for the unset-strategy push. Reads answer the stored document (or fail as offline); each PATCH is recorded with the
/// profile name it named, then merged per key unless `storesPatches` is off or `patchError` is set.
actor UnsetStrategySettingsServer: SyncClient {
    var supportsQueueSync: Bool { false }
    var supportsSettingsSync: Bool { true }

    private(set) var profile: [String: AnyCodableValue]
    private(set) var patches: [UnsetStrategyPatch] = []
    private(set) var reads: [String] = []
    private var readOffline = false
    private var patchError: Error?
    private var storesPatches = true

    init(profile: [String: AnyCodableValue]) { self.profile = profile }

    func setReadOffline(_ offline: Bool) { readOffline = offline }
    func setPatchError(_ error: Error?) { patchError = error }
    func setStoresPatches(_ stores: Bool) { storesPatches = stores }
    func setStoredValue(_ value: AnyCodableValue?) { profile["syncConflictStrategy"] = value }

    func getProfileSettings(profileName: String) async throws -> ProProfileSettings? {
        reads.append(profileName)
        if readOffline { throw YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: "offline") }
        return ProProfileSettings(profileName: YourPodsProClient.canonicalProfileName(profileName), payload: profile, updatedAt: nil)
    }

    func patchProfileSettings(profileName: String, payload: [String: AnyCodableValue]) async throws {
        patches.append(UnsetStrategyPatch(profileName: profileName, payload: payload))
        if let patchError { throw patchError }
        guard storesPatches else { return }
        for (key, value) in payload { profile[key] = value }   // jsonb `||`: shallow, per key, a null stored as null
    }

    func pullPodcastSettings(profileName: String, since: Date?) async throws -> [ProPodcastSetting] { [] }
    func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }
    func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
        SubscriptionDelta(add: [], remove: [], timestamp: 0)
    }
    func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }
    func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult { QueueSyncResult(items: items, droppedItems: []) }
    func getQueue() async throws -> [QueueSyncItem] { [] }
}
