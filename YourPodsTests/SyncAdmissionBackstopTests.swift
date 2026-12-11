import SwiftData
import XCTest
@testable import YourPods

@MainActor
final class SyncAdmissionBackstopTests: XCTestCase {

    /// A do-nothing client: the members `protocol SyncClient` requires, the same set as `ParitySpy`
    /// (YourPodsTests/SyncOrchestratorParityTests.swift) minus its call tracking.
    private actor SpyClient: SyncClient {
        var supportsQueueSync: Bool { true }
        var supportsSettingsSync: Bool { false }

        func syncQueue(items: [QueueSyncItem]) async throws -> QueueSyncResult {
            QueueSyncResult(items: items, droppedItems: [])
        }

        func getQueue() async throws -> [QueueSyncItem] { [] }

        func pushSubscriptions(add: [String], remove: [String], deviceId: String) async throws -> [URLRewrite] { [] }

        func pullSubscriptionChanges(deviceId: String, since: Int) async throws -> SubscriptionDelta {
            SubscriptionDelta(add: [], remove: [], timestamp: Int(Date().timeIntervalSince1970))
        }

        func uploadEpisodeActions(_ actions: [EpisodeAction]) async throws -> [URLRewrite] { [] }

        func getEpisodeActions(since: Int) async throws -> [EpisodeAction] { [] }
    }

    private final class ScriptedAdmission: SyncAdmission {
        var admit = true
        var lockedReports = 0
        func admits(_ client: any SyncClient) -> Bool { admit }
        func serverReportedAccountLocked() { lockedReports += 1 }
    }

    private final class StubAuthProvider: AuthProvider, @unchecked Sendable {
        var isAuthenticated: Bool { true }
        var currentUserEmail: String? { "me@example.com" }
        func signIn(email: String, password: String) async throws -> String { "stub-token" }
        func createUser(email: String, password: String) async throws -> String { "stub-token" }
        func getValidToken() async throws -> String { "stub-token" }
        func signOut() async {}
    }

    private var container: ModelContainer!
    private var manager: PodcastManager!
    private var audioManager: AudioManager!
    private var playerManager: PlayerManager!

    override func setUp() async throws {
        try await super.setUp()
        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        manager = PodcastManager(modelContext: container.mainContext)
    }

    override func tearDown() async throws {
        manager = nil
        playerManager = nil
        audioManager = nil
        container = nil
        try await super.tearDown()
    }

    // MARK: - setSyncClient

    func test_nilAdmission_wiresEveryClient() {
        manager.setSyncClient(SpyClient(), deviceId: "d")
        XCTAssertNotNil(manager.currentSyncClient)
        XCTAssertFalse(manager.isSyncPaused)
    }

    func test_admittedClient_isWired() {
        let admission = ScriptedAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "d")
        XCTAssertNotNil(manager.currentSyncClient)
        XCTAssertFalse(manager.isSyncPaused)
    }

    func test_refusedClient_isNotWired_andPauses_andClearsThePreviousClient() {
        let admission = ScriptedAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "a")
        admission.admit = false
        manager.setSyncClient(SpyClient(), deviceId: "b")
        XCTAssertNil(manager.currentSyncClient, "running as Vault: no client from the previous profile either")
        XCTAssertTrue(manager.isSyncPaused)
    }

    func test_nilClient_isAlwaysAccepted_andClearsPause() {
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "a")
        XCTAssertTrue(manager.isSyncPaused, "precondition: the refused client paused sync")
        manager.setSyncClient(nil, deviceId: "local")
        XCTAssertFalse(manager.isSyncPaused, "switching to Vault is not a pause")
    }

    // MARK: - reconcileSyncAccess

    func test_reconcile_pausesAWiredClientTheGateNoLongerAdmits() {
        let admission = ScriptedAdmission()
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "a")
        admission.admit = false
        let result = manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in SpyClient() }
        XCTAssertEqual(result, .paused)
        XCTAssertNil(manager.currentSyncClient)
        XCTAssertTrue(manager.isSyncPaused)
    }

    func test_reconcile_resumesThePausedProfile_whenUnlocked() {
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "a")
        admission.admit = true
        let result = manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in SpyClient() }
        XCTAssertEqual(result, .resumed)
        XCTAssertNotNil(manager.currentSyncClient)
        XCTAssertFalse(manager.isSyncPaused)
    }

    func test_reconcile_EDGE_nothingToDo_isUnchanged() {
        let admission = ScriptedAdmission()
        manager.syncAdmission = admission
        XCTAssertEqual(manager.reconcileSyncAccess(activeProfile: nil) { _ in SpyClient() }, .unchanged, "Vault, not paused")
        manager.setSyncClient(SpyClient(), deviceId: "a")
        XCTAssertEqual(manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in SpyClient() }, .unchanged, "wired and admitted")
    }

    func test_reconcile_EDGE_stillLocked_staysPausedAndUnchanged() {
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "a")
        let result = manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in SpyClient() }
        XCTAssertEqual(result, .unchanged, "the gate still refuses: nothing resumes")
        XCTAssertNil(manager.currentSyncClient)
        XCTAssertTrue(manager.isSyncPaused)
    }

    func test_reconcile_EDGE_pausedButNoActiveProfileOrClient_isUnchanged() {
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission
        manager.setSyncClient(SpyClient(), deviceId: "a")
        admission.admit = true
        XCTAssertEqual(manager.reconcileSyncAccess(activeProfile: nil) { _ in SpyClient() }, .unchanged, "no active profile to resume")
        XCTAssertEqual(manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in nil }, .unchanged, "the profile builds no client")
        XCTAssertTrue(manager.isSyncPaused, "still paused: nothing was wired")
    }

    func test_reconcile_nilAdmission_isUnchanged() {
        manager.setSyncClient(SpyClient(), deviceId: "a")
        let result = manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in SpyClient() }
        XCTAssertEqual(result, .unchanged)
        XCTAssertNotNil(manager.currentSyncClient)
    }

    // MARK: - PlayerManager never keeps a refused or paused client

    /// Attaches a real `PlayerManager` the way `YourPodsApp.init` does, so its own sync client can be observed
    /// through `syncQueueWithServer()`, whose first step is `getQueue()`.
    private func attachPlayerManager() {
        audioManager = AudioManager()
        playerManager = PlayerManager(audioManager: audioManager)
        manager.playerManager = playerManager
        playerManager.podcastManager = manager
    }

    private func getQueueCalls(_ spy: QueueFixSpy) async -> Int {
        await spy.callOrder.filter { $0 == "getQueue" }.count
    }

    func test_refusal_forwardsNilToPlayerManager() async {
        attachPlayerManager()
        let admission = ScriptedAdmission()
        manager.syncAdmission = admission
        let spyA = QueueFixSpy()
        let spyB = QueueFixSpy()

        manager.setSyncClient(spyA, deviceId: "a")
        _ = await playerManager.syncQueueWithServer()
        let reachedA = await getQueueCalls(spyA)
        XCTAssertEqual(reachedA, 1, "precondition: the admitted client is the player's, so the observation can see it")

        admission.admit = false
        manager.setSyncClient(spyB, deviceId: "b")
        _ = await playerManager.syncQueueWithServer()
        let afterRefusalA = await getQueueCalls(spyA)
        let afterRefusalB = await getQueueCalls(spyB)
        XCTAssertEqual(afterRefusalA, reachedA, "the previous profile's client must not stay wired in the PlayerManager")
        XCTAssertEqual(afterRefusalB, 0, "the refused client must never reach the PlayerManager")
    }

    func test_reconcilePause_forwardsNilToPlayerManager() async {
        attachPlayerManager()
        let admission = ScriptedAdmission()
        manager.syncAdmission = admission
        let spy = QueueFixSpy()

        manager.setSyncClient(spy, deviceId: "a")
        _ = await playerManager.syncQueueWithServer()
        let reached = await getQueueCalls(spy)
        XCTAssertEqual(reached, 1, "precondition: the admitted client is the player's, so the observation can see it")

        admission.admit = false
        let result = manager.reconcileSyncAccess(activeProfile: Self.gpodderProfile) { _ in QueueFixSpy() }
        XCTAssertEqual(result, .paused)
        _ = await playerManager.syncQueueWithServer()
        let afterPause = await getQueueCalls(spy)
        XCTAssertEqual(afterPause, reached, "a paused client must not stay wired in the PlayerManager")
    }

    // MARK: - EntitlementStore as the admission

    func test_entitlementStore_admitsGPodderOnlyWhenUnlocked_andYourPodsUnlessThatAccountIsLocked() throws {
        let suite = "test.admission.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore)
        store.activeAccount = { "me@example.com" }
        let gpodder = GPodderClient(baseUrl: "https://nc.example.com", username: "u", password: "p", deviceId: "d")
        let yourpods = YourPodsProClient(baseUrl: "https://sync.yourpods.app", authProvider: StubAuthProvider())

        XCTAssertFalse(store.admits(gpodder))
        XCTAssertTrue(store.admits(yourpods), "the server decides for YourPods accounts")
        store.recordAccountLocked(account: "me@example.com")
        XCTAssertFalse(store.admits(yourpods))
        store.activeAccount = { "someone.else@example.com" }
        XCTAssertTrue(store.admits(yourpods), "a locked verdict for a different account does not refuse this one")
        store.activeAccount = { nil }
        XCTAssertTrue(store.admits(yourpods), "no active YourPods account: nothing to refuse")
        store.activeAccount = { "me@example.com" }
        store.record(.syncUnlock())
        XCTAssertTrue(store.admits(gpodder))
        XCTAssertFalse(store.admits(yourpods), "a local purchase does not unlock a locked YourPods account; its proof does")
    }

    func test_entitlementStore_serverReportedAccountLocked_locksTheActiveAccount() throws {
        let suite = "test.admission.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore)
        store.activeAccount = { "me@example.com" }
        XCTAssertFalse(store.isAccountLocked("me@example.com"))
        store.serverReportedAccountLocked()
        XCTAssertTrue(store.isAccountLocked("me@example.com"))
    }

    // MARK: - Account actions on a paused account (subs-1)

    private static let proProfile = ServerProfile(
        name: "me", baseUrl: "https://sync.yourpods.app", username: "me@example.com",
        deviceId: "yourpodssync", profileType: .yourpodsPro, proProfileName: "yourpodssync")

    /// A locked YourPods account has no wired client, yet the server still answers `/account/delete`,
    /// `/account/export` and change-password for it. Those actions need only the session.
    func test_accountClient_usesTheWiredClient_elseBuildsASessionOnlyOneFromAProProfile() {
        let wired = YourPodsProClient(baseUrl: "https://sync.yourpods.app", authProvider: StubAuthProvider())

        let fromWired = SyncClientFactory.accountClient(wired: wired, profile: Self.proProfile)
        XCTAssertTrue(fromWired === wired, "a wired YourPods client is used as is")

        let paused = SyncClientFactory.accountClient(wired: nil, profile: Self.proProfile, authProvider: StubAuthProvider())
        XCTAssertNotNil(paused, "a paused account has no wired client; one is built from its profile")
        XCTAssertNil(manager.currentSyncClient, "building it wires nothing")

        let otherWired = SyncClientFactory.accountClient(wired: SpyClient(), profile: Self.proProfile, authProvider: StubAuthProvider())
        XCTAssertNotNil(otherWired, "EDGE: a gPodder client wired for the active profile is not this account's client")
    }

    func test_accountClient_isNil_withoutAYourPodsProfile() {
        XCTAssertNil(SyncClientFactory.accountClient(wired: nil, profile: nil))
        XCTAssertNil(SyncClientFactory.accountClient(wired: nil, profile: ServerProfile(name: "Vault Mode")))
        XCTAssertNil(SyncClientFactory.accountClient(wired: SpyClient(), profile: Self.gpodderProfile))
        let incomplete = ServerProfile(name: "me", baseUrl: nil, username: nil, deviceId: "d", profileType: .yourpodsPro)
        XCTAssertNil(SyncClientFactory.accountClient(wired: nil, profile: incomplete), "EDGE: a profile that builds no client")
    }

    func test_theAccountActionViews_resolveTheirClientThroughTheSessionOnlyResolver() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let profileView = try source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let passwordView = try source("YourPods/YourPods/Views/ChangePasswordView.swift")
        // `forkAndSave` keeps the wired client on purpose: forking a profile is a sync route, which a locked account
        // is refused (the one remaining use in ProfileSelectionView). ProfileSelectionView's three account-client uses are Delete My
        // Account, the data export, and the Apple-billing warning the delete confirmation fetches through the delete's own client
        // (the sync contract).
        for (name, text, uses, wiredOnly) in [("ProfileSelectionView", profileView, 3, 1), ("ChangePasswordView", passwordView, 1, 0)] {
            XCTAssertEqual(text.components(separatedBy: "currentSyncClient as? YourPodsProClient").count - 1, wiredOnly,
                           "\(name): the account actions require a wired client, so a paused account cannot delete, export or change its password")
            XCTAssertEqual(text.components(separatedBy: "SyncClientFactory.accountClient(").count - 1, uses, name)
            XCTAssertFalse(text.contains("user.delete()"), "\(name): the server deletes the Firebase user, never the client")
        }
    }

    // MARK: - SyncClientFactory and ServerProfile.loadSaved

    func test_factory_buildsTheRightClient_andNoneForVault() {
        XCTAssertNil(SyncClientFactory.makeClient(for: ServerProfile(name: "Vault Mode")))
        XCTAssertTrue(SyncClientFactory.makeClient(for: Self.gpodderProfile) is GPodderClient)
        let net = ServerProfile(name: "net", baseUrl: "https://gpodder.net", username: "u", deviceId: "d", profileType: .gpodderNet)
        XCTAssertTrue(SyncClientFactory.makeClient(for: net) is GPodderClient)
        let pro = ServerProfile(name: "me", baseUrl: "https://sync.yourpods.app", username: "me@example.com",
                                deviceId: "yourpodssync", profileType: .yourpodsPro, proProfileName: "yourpodssync")
        XCTAssertTrue(SyncClientFactory.makeClient(for: pro, authProvider: StubAuthProvider()) is YourPodsProClient)
    }

    func test_factory_EDGE_incompleteProfile_buildsNoClient() {
        let noUser = ServerProfile(name: "x", baseUrl: "https://nc.example.com", username: nil, profileType: .gpodder)
        XCTAssertNil(SyncClientFactory.makeClient(for: noUser))
    }

    func test_loadSaved_readsTheProfilesKey_andIsEmptyWhenAbsentOrUnreadable() throws {
        let suite = "test.loadsaved.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ServerProfile.loadSaved(from: defaults), [], "nothing saved")
        defaults.set(Data("not json".utf8), forKey: "serverProfiles")
        XCTAssertEqual(ServerProfile.loadSaved(from: defaults), [], "unreadable data is no profiles, not a crash")
        defaults.set(try JSONEncoder().encode([Self.gpodderProfile]), forKey: "serverProfiles")
        XCTAssertEqual(ServerProfile.loadSaved(from: defaults), [Self.gpodderProfile])
    }

    // MARK: - A locked device never converts a Vault library

    /// Saves one Vault profile in `.standard`, where both promote functions read and write
    /// `serverProfiles`, and puts the previous value back when the test ends.
    private func seedVaultProfile() throws -> (profile: ServerProfile, saved: Data) {
        let previous = UserDefaults.standard.object(forKey: "serverProfiles")
        addTeardownBlock {
            if let previous {
                UserDefaults.standard.set(previous, forKey: "serverProfiles")
            } else {
                UserDefaults.standard.removeObject(forKey: "serverProfiles")
            }
        }
        let vault = ServerProfile(id: "promote-refusal-vault", name: "Vault Mode")
        let saved = try JSONEncoder().encode([vault])
        UserDefaults.standard.set(saved, forKey: "serverProfiles")
        return (vault, saved)
    }

    func test_promoteVaultToSync_throwsLocked_andLeavesTheVaultProfileAndKeychainUntouched_whenTheGateRefuses() async throws {
        let (vault, saved) = try seedVaultProfile()
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission

        do {
            // `.invalid` never resolves: a refusal that comes only after the probe would surface a network error.
            let form = ServerForm(kind: .gpodder, profileName: "", serverURL: "https://sync-unlock-promote.invalid",
                                  username: "u", password: "p", deviceID: "d", authMethod: .manual)
            _ = try await manager.promoteVaultToSync(profile: vault, client: form.makeClient(), server: form)
            XCTFail("a locked device must not promote a Vault profile")
        } catch {
            XCTAssertEqual(error as? SyncUnlockError, .locked)
        }
        XCTAssertEqual(UserDefaults.standard.data(forKey: "serverProfiles"), saved,
                       "the saved Vault profile is byte-identical: nothing was rewritten")
        XCTAssertNil(KeychainHelper.shared.password(forProfileId: vault.id), "no password was saved")
        XCTAssertNil(manager.currentSyncClient, "no client was wired")
    }

    func test_promoteVaultToPro_throwsLocked_andLeavesTheVaultProfileUntouched_whenTheGateRefuses() async throws {
        let (vault, saved) = try seedVaultProfile()
        let admission = ScriptedAdmission()
        admission.admit = false
        manager.syncAdmission = admission

        do {
            _ = try await manager.promoteVaultToPro(
                profile: vault,
                client: YourPodsProClient(baseUrl: "https://sync-unlock-promote.invalid", authProvider: StubAuthProvider()),
                email: "me@example.com", baseUrl: "https://sync-unlock-promote.invalid")
            XCTFail("a refused client must not promote a Vault profile")
        } catch {
            XCTAssertEqual(error as? SyncUnlockError, .locked)
        }
        XCTAssertEqual(UserDefaults.standard.data(forKey: "serverProfiles"), saved)
        XCTAssertNil(manager.currentSyncClient)
    }

    func test_syncUnlockError_describesItselfWithTheBannerCopy() {
        XCTAssertEqual(SyncUnlockError.locked.errorDescription, SyncErrorCopy.syncLocked)
        XCTAssertEqual(SyncUnlockError.locked.localizedDescription, SyncErrorCopy.syncLocked)
    }

    private static let gpodderProfile = ServerProfile(
        id: "gpodder-profile", name: "NC", baseUrl: "https://nc.example.com", username: "u", deviceId: "d", profileType: .gpodder)
}
