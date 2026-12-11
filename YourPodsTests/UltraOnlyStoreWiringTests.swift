import XCTest
import Observation
import os
import SwiftData
@testable import YourPods

/// Ultra's store, its done marks and its ratings read the Ultra account from `UltraAccountResolver`, so Ultra works for a saved,
/// inactive YourPods account beside a gPodder, Nextcloud or Vault sync profile, and nothing changes for a
/// listener without that mode.
///
/// `YourPodsApp.init` cannot run in a test, so `Rig` builds the same objects over fakes and `wire(_:)` hooks them up line for line
/// as the app does; `UltraAppWiringTests` pins the app's side by source scan, and the last test here pins the app's order.
@MainActor
final class UltraOnlyStoreWiringTests: XCTestCase {

    static let email = UltraOnlyWireWorld.email
    static let yourPods = UltraOnlyWireWorld.yourPods
    static let gPodder = UltraOnlyWireWorld.gPodder
    static let secondGPodder = ServerProfile(name: "Second Nextcloud", baseUrl: "https://other.example.com", username: "user2",
                                             profileType: .gpodder)
    static let vault = UltraOnlyWireWorld.vault

    // MARK: - The rig

    /// Counts the saved-profile decodes the rig's list makes.
    final class DecodeCounter { var count = 0 }

    /// The objects `YourPodsApp.init` builds, over an isolated defaults suite, an in-memory library, a recording Ultra client and
    /// a gPodder client that sends nothing in these tests.
    @MainActor
    final class Rig {
        let suite: String
        let defaults: UserDefaults
        let container: ModelContainer
        let settings: SettingsManager
        let subscriptions = SubscriptionManager()
        let entitlements: EntitlementStore
        let podcast: PodcastManager
        let decodes: DecodeCounter
        let savedProfileList: SavedProfileListCache
        var resolver: UltraAccountResolver!
        var store: UltraStore!
        var playedOutbox: UltraPlayedOutbox!
        var votes: UltraVoteBook!
        var voteOutbox: UltraVoteOutbox!
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })

        var signedIn: String? = UltraOnlyStoreWiringTests.email
        /// Every `YourPodsProClient` the resolver's `makeClient` built, oldest first.
        var builtClients: [YourPodsProClient] = []
        var runEnds = 0
        var gateRuns = 0
        /// The vote drains `onWrite` started, so a test can wait for them.
        var voteDrains: [Task<Void, Never>] = []
        /// `player.onSyncClientChanged`'s closure as the app wires it.
        var syncClientChanged: (() -> Void)?

        /// - Parameters:
        ///   - active: the active sync profile.
        ///   - saved: every saved profile.
        ///   - mode: the stored Ultra-only profile id at launch (a cold launch in the mode).
        ///   - records: the entitlement records saved at launch.
        init(active: ServerProfile?, saved: [ServerProfile], mode: String? = nil, records: EntitlementRecords? = nil) throws {
            suite = "UltraOnlyStoreWiringTests.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.removePersistentDomain(forName: suite)
            defaults.set(try JSONEncoder().encode(saved), forKey: "serverProfiles")
            if let records { defaults.set(try JSONEncoder().encode(records), forKey: EntitlementStore.recordsKey) }
            container = try ModelContainer(for: Podcast.self, Episode.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            settings = SettingsManager(defaults: defaults)
            settings.activeProfileId = active?.id
            settings.ultraOnlyProfileID = mode
            entitlements = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore, build: "26.11.0(1)")
            podcast = PodcastManager(modelContext: container.mainContext)
            let counter = DecodeCounter()
            decodes = counter
            savedProfileList = SavedProfileListCache(defaults: defaults, decode: {
                counter.count += 1
                return ServerProfile.decodeSavedList($0)
            })
        }

        func removeSuite() { defaults.removePersistentDomain(forName: suite) }

        /// The active profile's sync client, as `SyncClientFactory.makeClient` would build it: a gPodder client that sends nothing
        /// in these tests, or a YourPods client over the recorder.
        static func syncClient(for profile: ServerProfile) -> (any SyncClient)? {
            guard !profile.isLocal else { return nil }
            switch profile.profileType {
            case .gpodder, .gpodderNet:
                return GPodderClient(baseUrl: profile.baseUrl ?? "", username: profile.username ?? "", password: "pw", deviceId: "d")
            case .yourpodsPro:
                return UltraOnlyWireWorld.recordingClient(baseUrl: profile.baseUrl ?? "")
            }
        }

        var activeProfile: ServerProfile? { settings.activeProfile }

        /// The account a session answer is for.
        func session(email: String = UltraOnlyStoreWiringTests.email, isPro: Bool = true, ultra: Bool,
                     tier: String = "pro") throws -> ProSessionResponse {
            let json = #"{"user": {"id": "u1", "email": "\#(email)", "firebaseUid": "uid-a"}, "accountTier": "\#(tier)", "isPro": \#(isPro), "ultra": \#(ultra)}"#
            return try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
        }
    }

    private var rigs: [Rig] = []

    override func setUp() async throws {
        try await super.setUp()
        RecordingURLProtocol.reset()
    }

    override func tearDown() async throws {
        for rig in rigs { rig.removeSuite() }
        rigs = []
        RecordingURLProtocol.reset()
        try await super.tearDown()
    }

    /// A rig wired as the app wires it.
    private func makeRig(active: ServerProfile?, saved: [ServerProfile]? = nil, mode: String? = nil,
                         records: EntitlementRecords? = nil) throws -> Rig {
        let rig = try Rig(active: active, saved: saved ?? [active, Self.yourPods].compactMap { $0 }, mode: mode, records: records)
        rigs.append(rig)
        wire(rig)
        return rig
    }

    /// `YourPodsApp.init`'s Ultra wiring, line for line, in the app's order.
    private func wire(_ rig: Rig) {
        let settings = rig.settings
        let subscriptions = rig.subscriptions
        let entitlements = rig.entitlements
        let podcast = rig.podcast
        let defaults = rig.defaults
        let savedProfileList = rig.savedProfileList

        // ── The gate ──
        entitlements.isPro = { [weak subscriptions] in subscriptions?.isPro ?? false }
        entitlements.profileAccounts = {
            Set(savedProfileList.profiles.filter { $0.profileType == .yourpodsPro && !$0.isLocal }
                .compactMap { $0.username.map(EntitlementStore.accountKey) })
        }
        entitlements.activeAccount = { [settings] in EntitlementStore.yourPodsAccount(active: settings.activeProfile) }
        let ultraAccounts = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { [settings] in settings.activeProfileId.flatMap { id in savedProfileList.profiles.first { $0.id == id } } },
            savedProfiles: { savedProfileList.profiles },
            ultraOnlyProfileID: { [settings] in settings.ultraOnlyProfileID },
            setUltraOnlyProfileID: { [settings] in settings.ultraOnlyProfileID = $0 },
            wiredClient: { [weak podcast] in podcast?.currentSyncClient },
            signedInEmail: { [weak rig] in rig?.signedIn },
            isAccountLocked: { [weak entitlements] in entitlements?.isAccountLocked($0) ?? false },
            makeClient: { [weak rig] profile in
                let client = UltraOnlyWireWorld.recordingClient(baseUrl: profile.baseUrl ?? "")
                rig?.builtClients.append(client)
                return client
            }))
        rig.resolver = ultraAccounts
        entitlements.ultraOnlyAccount = { ultraAccounts.ultraOnlyAccount?.email }
        subscriptions.isUltraOnlyAccount = { email in
            ultraAccounts.ultraOnlyAccount.map { EntitlementStore.isSameAccount(email, as: $0.email) } ?? false
        }
        ultraAccounts.onAccountLocked = { [weak entitlements] in entitlements?.recordAccountLocked(account: $0) }
        subscriptions.onSignedOut = { ultraAccounts.noteAccountStateChanged() }
        subscriptions.onSignedIn = { ultraAccounts.noteAccountStateChanged() }
        subscriptions.onAccountTier = { [weak entitlements] tier, isPro, account in
            entitlements?.recordAccountTier(tier, isPro: isPro, account: account)
        }
        podcast.syncAdmission = entitlements

        // ── The launch rewire ──
        if let active = rig.activeProfile, !active.isLocal, let client = Rig.syncClient(for: active) {
            podcast.setSyncClient(client, deviceId: active.deviceId)
        }
        entitlements.onSyncAccessChanged = { [weak podcast, weak rig] in
            ultraAccounts.noteAccountStateChanged()
            rig?.gateRuns += 1
            guard let podcast else { return }
            let result = podcast.reconcileSyncAccess(activeProfile: settings.activeProfile) { Rig.syncClient(for: $0) }
            if result == .paused { podcast.cancelActiveSync() }
        }

        // ── The store, the outboxes and the ratings ──
        let ultra = UltraStore(
            api: { ultraAccounts.ultraAPI() },
            library: { [UltraLibraryEntry(url: StoreRig.feedUrl, title: "Show")] },
            isConnected: { true },
            settingsManager: settings, subscriptionManager: subscriptions, scheduler: rig.scheduler, defaults: defaults,
            recordsTierVerdict: { ultraAccounts.ultraOnlyAccount == nil })
        rig.store = ultra
        let playedOutbox = UltraPlayedOutbox(defaults: defaults, account: { [weak ultra] in ultra?.account },
                                             isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })
        rig.playedOutbox = playedOutbox
        let ultraVotes = UltraVoteBook(defaults: defaults, account: { [weak ultra] in ultra?.account })
        ultra.voteBook = ultraVotes
        rig.votes = ultraVotes
        let ultraVoteOutbox = UltraVoteOutbox(book: ultraVotes, isEnabled: { [weak ultra] in ultra?.isEnabled ?? false })
        rig.voteOutbox = ultraVoteOutbox
        ultraVotes.onWrite = { [weak ultra, weak rig, weak ultraVoteOutbox] in
            guard let account = ultra?.account else { return }
            let drain = Task { @MainActor () -> Void in
                await ultraVoteOutbox?.drain(using: ultraAccounts.voteAPI(), boundTo: account)
            }
            rig?.voteDrains.append(drain)
        }
        ultra.onRunMustEnd = { [weak rig] in rig?.runEnds += 1 }
        subscriptions.onUltraAdvisoryChanged = { [weak ultra] isUltra, account in
            ultra?.advisoryDidChange(isUltra: isUltra, account: account)
            Task { @MainActor in await ultra?.refreshShowcase() }
        }
        rig.syncClientChanged = { [weak ultra] in
            YourPodsApp.clearStoredModeNamingTheActiveProfile(activeProfileID: settings.activeProfileId, accounts: ultraAccounts)
            ultra?.accountDidChange(to: ultraAccounts.accountKey)
            Task { @MainActor in await ultra?.refreshShowcase() }
        }
        ultraAccounts.onChange = { [weak ultra, weak entitlements, weak ultraAccounts] change in
            if change == .mode { entitlements?.ultraOnlyModeDidChange() }
            let key = ultraAccounts?.accountKey
            if ultra?.account == key { ultra?.reevaluate() } else { ultra?.accountDidChange(to: key) }
            Task { @MainActor in await ultra?.refreshShowcase() }
        }
        // The launch seed.
        ultra.accountDidChange(to: ultraAccounts.accountKey)
    }

    /// Lets the tasks the calls under test started run.
    private func settle() async {
        for _ in 0..<40 { await Task.yield() }
    }

    /// Polls the main actor until `condition` holds. Never sleeps.
    private func waitUntil(_ what: String, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { await Task.yield() }
        if !condition() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
    }

    /// An Ultra-only rig with `active` syncing: the mode set through the resolver, and a session answer with Ultra for the account.
    private func ultraOnlyRig(active: ServerProfile, records: EntitlementRecords? = nil) throws -> Rig {
        let rig = try makeRig(active: active, records: records)
        try rig.resolver.setUltraOnly(profileID: Self.yourPods.id)
        rig.subscriptions.applyServerSession(try rig.session(ultra: true))
        return rig
    }

    // MARK: - Mode absent: today

    /// A saved YourPods profile beside a gPodder one is not Ultra-only mode. The mode is never inferred.
    func test_modeAbsent_savedInactiveYourPodsProfile_staysDark_asToday() async throws {
        let rig = try makeRig(active: Self.gPodder)
        rig.subscriptions.applyServerSession(try rig.session(ultra: true))
        await settle()

        XCTAssertNil(rig.store.account, "under a gPodder profile with the mode absent the store has no account")
        XCTAssertFalse(rig.store.isEnabled)
        // The wired client is the gPodder one, which is not an Ultra client, so with no client built for the saved YourPods
        // profile nothing in this rig can reach a YourPods route. (The recorder is process-wide, so it is not asserted here.)
        XCTAssertTrue(rig.builtClients.isEmpty, "no client is built for the saved YourPods profile")
        XCTAssertNil(rig.resolver.ultraAPI())
        XCTAssertNil(rig.resolver.voteAPI())
        XCTAssertNil(rig.entitlements.ultraOnlyAccount(), "the gate hears no Ultra-only account: nil, never \"\"")
    }

    /// Mode absent with the YourPods profile active: today's behaviour. The store runs on the wired YourPods client, no facade is
    /// built, and the gate hears no Ultra-only account.
    func test_modeAbsent_activeYourPodsProfile_usesTheWiredClient_asToday() async throws {
        let rig = try makeRig(active: Self.yourPods, saved: [Self.gPodder, Self.yourPods])
        let wired = try XCTUnwrap(rig.podcast.currentSyncClient as? YourPodsProClient, "precondition: the YourPods client is wired")
        rig.subscriptions.applyServerSession(try rig.session(ultra: true))

        XCTAssertEqual(rig.store.account, Self.email)
        XCTAssertTrue(rig.store.isEnabled)
        XCTAssertTrue((rig.resolver.ultraAPI() as? YourPodsProClient) === wired, "Ultra calls go through the wired client")
        XCTAssertTrue((rig.resolver.voteAPI() as? YourPodsProClient) === wired)
        XCTAssertTrue(rig.builtClients.isEmpty, "no Ultra-only client is built")
        XCTAssertNil(rig.resolver.ultraOnlyAccount)
        XCTAssertNil(rig.entitlements.ultraOnlyAccount(), "the gate hears no Ultra-only account")
        XCTAssertEqual(rig.entitlements.status, .includedWithPro, "the account's Pro includes sync, as today")

        let account = try XCTUnwrap(rig.store.account)
        await rig.playedOutbox.recordAndSend(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", account: account,
                                             using: rig.resolver.ultraAPI()).value
        XCTAssertTrue(RecordingURLProtocol.requests.contains { $0.method == "POST" && $0.path == "/api/yourpods/ultra/clips/played" },
                      "the done mark went out through the wired client")
        XCTAssertEqual(rig.playedOutbox.pending.count, 0)
    }

    /// Mode absent with the YourPods profile active but paused by the gate (its account locked): no Ultra, as today.
    func test_modeAbsent_pausedActiveYourPodsProfile_hasNoUltra_asToday() throws {
        var records = EntitlementRecords()
        records.accountVerdicts = [Self.email: .locked]
        let rig = try makeRig(active: Self.yourPods, records: records)
        XCTAssertTrue(rig.podcast.isSyncPaused, "precondition: the gate paused the YourPods profile")
        rig.store.advisoryDidChange(isUltra: true, account: Self.email)

        XCTAssertEqual(rig.store.account, Self.email)
        XCTAssertFalse(rig.store.isEnabled, "no client, no Ultra")
        XCTAssertNil(rig.resolver.ultraAPI())
        XCTAssertNil(rig.resolver.voteAPI())
        XCTAssertTrue(rig.builtClients.isEmpty)
        XCTAssertNil(rig.entitlements.ultraOnlyAccount())
    }

    // MARK: - Ultra-only mode

    func test_ultraOnly_theStoreEnables_forGPodderAndVault_keyedByTheAccountsEmail() async throws {
        for active in [Self.gPodder, Self.vault] {
            let rig = try ultraOnlyRig(active: active)
            XCTAssertEqual(rig.store.account, Self.email, active.name)
            XCTAssertTrue(rig.store.isEnabled, "\(active.name): Ultra is on for the Ultra-only account")
            XCTAssertEqual(UltraStore.seenKey(account: try XCTUnwrap(rig.store.account)), "ultraSeen_listener@example.com", active.name)
            XCTAssertEqual(rig.entitlements.ultraOnlyAccount(), Self.email, active.name)
            XCTAssertEqual(rig.entitlements.status, .locked,
                           "\(active.name): the Ultra account's Pro is not a Sync Unlock")
            XCTAssertTrue(rig.store.isEnabled, "\(active.name): Vault needs no Sync Unlock to use Ultra, and neither does Ultra itself")
        }
    }

    func test_aSwitchBetweenTwoNonYourPodsProfiles_keepsTheStoreEnabled_andEndsNoRun() throws {
        let rig = try makeRig(active: Self.gPodder, saved: [Self.gPodder, Self.secondGPodder, Self.yourPods])
        try rig.resolver.setUltraOnly(profileID: Self.yourPods.id)
        rig.subscriptions.applyServerSession(try rig.session(ultra: true))
        XCTAssertTrue(rig.store.isEnabled, "precondition")
        rig.runEnds = 0

        rig.settings.activeProfileId = Self.secondGPodder.id
        rig.syncClientChanged?()

        XCTAssertTrue(rig.store.isEnabled, "the Ultra account did not change")
        XCTAssertEqual(rig.store.account, Self.email)
        XCTAssertEqual(rig.runEnds, 0, "no run ends and no clip row is dropped")
    }

    func test_clearingTheMode_disablesTheStore_endsTheRun_andReappliesTheGate() throws {
        let rig = try ultraOnlyRig(active: Self.gPodder)
        XCTAssertTrue(rig.store.isEnabled, "precondition")
        rig.runEnds = 0
        rig.gateRuns = 0

        rig.resolver.clearUltraOnly()

        XCTAssertFalse(rig.store.isEnabled)
        XCTAssertNil(rig.store.account)
        XCTAssertEqual(rig.runEnds, 1, "the run ends once")
        XCTAssertEqual(rig.gateRuns, 1, "the gate is re-applied once")
        XCTAssertNil(rig.entitlements.ultraOnlyAccount())
    }

    /// A gate change that leaves the Ultra account as it was (here a Sync Unlock bought while the mode is on) re-checks Ultra without
    /// dropping what the store has loaded: no new epoch of empty rows, no run ended, no 429 pause forgotten.
    func test_anEntitlementChange_forTheSameUltraOnlyAccount_keepsTheStoresLoadedState() async throws {
        let rig = try ultraOnlyRig(active: Self.gPodder)
        XCTAssertTrue(rig.store.isEnabled, "precondition")
        await rig.store.refresh()
        XCTAssertTrue(rig.store.followsLoaded, "precondition: the follows were read")
        let follows = rig.store.follows
        rig.runEnds = 0
        rig.gateRuns = 0

        rig.entitlements.record(.syncUnlock())

        XCTAssertEqual(rig.gateRuns, 1, "precondition: the gate ran")
        XCTAssertTrue(rig.store.isEnabled)
        XCTAssertEqual(rig.store.account, Self.email)
        XCTAssertTrue(rig.store.followsLoaded, "the loaded rows are kept")
        XCTAssertEqual(rig.store.follows, follows)
        XCTAssertEqual(rig.runEnds, 0)
    }

    /// A Firebase sign-out while the mode is in effect (`SubscriptionManager.signOut()`, which every sign-out site calls) leaves the
    /// resolver no client for the account, so the store goes dark; a sign-in (`SubscriptionManager.firebaseSignedIn()`) enables it
    /// again, before any session answer.
    func test_aSignOut_inUltraOnlyMode_disablesTheStore_andASignInEnablesItAgain() throws {
        for active in [Self.gPodder, Self.vault] {
            let rig = try ultraOnlyRig(active: active)
            XCTAssertTrue(rig.store.isEnabled, "precondition, \(active.name)")

            rig.signedIn = nil
            rig.subscriptions.signOut()

            XCTAssertNil(rig.resolver.ultraAPI(), "precondition, \(active.name): a signed-out account has no client")
            XCTAssertFalse(rig.store.isEnabled, "\(active.name): the store hears the sign-out")
            XCTAssertEqual(rig.store.account, Self.email, "\(active.name): the Ultra account is still the saved profile's")

            // The sign-in alone, before any session answer (`SyncSetupConnector.signIn` reports it once Firebase authenticated).
            rig.signedIn = Self.email
            rig.subscriptions.firebaseSignedIn()

            XCTAssertNotNil(rig.resolver.ultraAPI(), "\(active.name): signed in again, the account has its client")
            XCTAssertTrue(rig.store.isEnabled, "\(active.name): signed in again, Ultra is back")
        }
    }

    /// Requirement (b): setting the mode re-applies the gate too.
    func test_settingTheMode_reappliesTheGate() throws {
        let rig = try makeRig(active: Self.gPodder)
        rig.gateRuns = 0
        try rig.resolver.setUltraOnly(profileID: Self.yourPods.id)
        XCTAssertEqual(rig.gateRuns, 1, "the gate is re-applied once")
    }

    func test_aPlayedMark_andARating_goThroughTheUltraOnlyClient() async throws {
        let rig = try ultraOnlyRig(active: Self.gPodder)
        XCTAssertTrue(rig.store.isEnabled, "precondition")
        await settle()
        RecordingURLProtocol.reset()
        let account = try XCTUnwrap(rig.store.account)

        await rig.playedOutbox.recordAndSend(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", account: account,
                                             using: rig.resolver.ultraAPI()).value
        let target = UltraVoteTarget(feedUrl: StoreRig.feedUrl, guid: "ep-1", enclosureUrl: nil, generation: 1, kind: .summary)
        rig.votes.chooseUp(on: target, shownLanguage: nil)
        XCTAssertEqual(rig.voteDrains.count, 1, "the rating drains at once")
        for drain in rig.voteDrains { await drain.value }

        // Writes only: a showcase read the session answer started may land on the process-wide recorder at any time.
        let sent = RecordingURLProtocol.requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.path)" }
        XCTAssertEqual(sent, ["POST /api/yourpods/ultra/clips/played", "POST /api/yourpods/ultra/feedback"])
        XCTAssertTrue(RecordingURLProtocol.requests.allSatisfy(\.hasAuthorization), "sent as the Ultra account")
        XCTAssertEqual(rig.builtClients.count, 1, "through the Ultra-only client")
        XCTAssertEqual(rig.playedOutbox.pending.count, 0)
        XCTAssertEqual(rig.votes.pendingVotes(account: account).count, 0)
    }

    // MARK: - Launch

    /// A cold launch in Ultra-only mode with no purchased Sync Unlock: the gate must already know the mode when the saved
    /// gPodder profile is rewired.
    func test_init_wiresTheUltraOnlyAccountIntoTheGate_beforeTheLaunchClientIsAttached() throws {
        let flat = try Self.appInit()
        let order = ["let ultraAccounts = UltraAccountResolver(", "entitlements.ultraOnlyAccount = {",
                     "podcast.setSyncClient(client, deviceId: active.deviceId)"]
        var previous: String.Index?
        for statement in order {
            XCTAssertEqual(flat.components(separatedBy: statement).count - 1, 1, "`\(statement)` must appear exactly once")
            let at = try XCTUnwrap(flat.range(of: statement), "YourPodsApp.init() no longer contains: \(statement)").lowerBound
            if let previous { XCTAssertLessThan(previous, at, "`\(statement)` is out of order") }
            previous = at
        }
    }

    func test_coldLaunch_inUltraOnlyMode_withoutAPurchase_pausesTheGPodderProfile() throws {
        var records = EntitlementRecords()
        records.accountVerdicts = [Self.email: .unlocked]

        let control = try makeRig(active: Self.gPodder, records: records)
        XCTAssertFalse(control.podcast.isSyncPaused, "control, mode absent: the saved account's verdict includes sync, as today")
        XCTAssertTrue(control.podcast.currentSyncClient is GPodderClient)

        let rig = try makeRig(active: Self.gPodder, mode: Self.yourPods.id, records: records)
        XCTAssertTrue(rig.podcast.isSyncPaused, "the Ultra account's persisted verdict must not admit the gPodder client")
        XCTAssertNil(rig.podcast.currentSyncClient)
    }

    // MARK: - A lapse, a 429, a lock

    /// A lapse keeps the account and the mode.
    func test_aLapse_hidesUltra_andKeepsTheMode() throws {
        let rig = try ultraOnlyRig(active: Self.gPodder)
        XCTAssertTrue(rig.store.isEnabled, "precondition")

        rig.subscriptions.applyServerSession(try rig.session(ultra: false))
        XCTAssertFalse(rig.store.isEnabled)
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, Self.yourPods.id, "the mode is kept")
        XCTAssertNotNil(rig.resolver.ultraOnlyAccount)

        rig.subscriptions.applyServerSession(try rig.session(ultra: true))
        XCTAssertTrue(rig.store.isEnabled, "Ultra back on the account turns it back on with no other step")
    }

    /// A 429 or an account lock on an Ultra call never pauses or locks the active profile's sync.
    func test_a429_orAnAccountLock_onAnUltraCall_neverPausesOrLocksTheActiveProfilesSync() async throws {
        let rig = try makeRig(active: Self.gPodder)
        rig.entitlements.record(.syncUnlock())
        XCTAssertTrue(rig.podcast.currentSyncClient is GPodderClient, "precondition: the purchase wires the gPodder profile")
        try rig.resolver.setUltraOnly(profileID: Self.yourPods.id)
        rig.subscriptions.applyServerSession(try rig.session(ultra: true))
        XCTAssertTrue(rig.store.isEnabled, "precondition")
        XCTAssertNotNil(rig.resolver.ultraAPI())
        let client = try XCTUnwrap(rig.builtClients.first, "the Ultra-only client")

        client.rateLimitHook.fire(retryAfterSec: 30)
        XCTAssertFalse(rig.podcast.syncBackoff.isBlocked(), "the gPodder profile's sync does not wait")
        XCTAssertTrue(rig.resolver.backoff.isBlocked(), "the Ultra-only client's own pause")

        client.accountLockHook.fire()
        await waitUntil("the lock to reach the store") { !rig.store.isEnabled }

        XCTAssertFalse(rig.podcast.isSyncPaused, "the gPodder profile keeps syncing")
        XCTAssertTrue(rig.podcast.currentSyncClient is GPodderClient)
        XCTAssertTrue(rig.entitlements.syncUnlocked)
        XCTAssertTrue(rig.entitlements.isAccountLocked(Self.email), "the lock is the Ultra account's")
        XCTAssertNil(rig.resolver.ultraAPI())
        XCTAssertFalse(rig.store.isEnabled)

        rig.subscriptions.applyServerSession(try rig.session(ultra: true, tier: "pro"))
        XCTAssertFalse(rig.entitlements.isAccountLocked(Self.email))
        XCTAssertTrue(rig.store.isEnabled, "the account's own unlock turns Ultra back on")
    }

    // MARK: - Requirement (c): the hot path decodes nothing per row

    func test_ultraOnly_theRowsCalls_decodeTheSavedProfilesOnlyWhenTheyChange() throws {
        let rig = try ultraOnlyRig(active: Self.gPodder)
        XCTAssertTrue(rig.store.isEnabled, "precondition")
        rig.decodes.count = 0

        for _ in 0..<100 {
            XCTAssertNotNil(rig.resolver.ultraAPI())
            XCTAssertNotNil(rig.resolver.voteAPI())
        }
        XCTAssertEqual(rig.decodes.count, 0, "nothing changed, so nothing is decoded again")

        rig.defaults.set(try JSONEncoder().encode([Self.gPodder, Self.secondGPodder, Self.yourPods]), forKey: "serverProfiles")
        XCTAssertNotNil(rig.resolver.ultraAPI())
        XCTAssertNotNil(rig.resolver.ultraAPI())
        XCTAssertEqual(rig.decodes.count, 1, "a new stored list is decoded once")

        rig.defaults.set(try JSONEncoder().encode([Self.gPodder]), forKey: "serverProfiles")
        XCTAssertNil(rig.resolver.ultraAPI(), "the profile is gone: never a stale answer")
    }

    // MARK: - Requirement (d): the status row hears the mode

    /// `ultraOnlyAccount` is `@ObservationIgnored` on the gate, but observation follows the read through the resolver into
    /// `SettingsManager.ultraOnlyProfileID`, so a view that reads `status` (`SyncAccessStatusRow`) is invalidated when the mode is
    /// set or cleared.
    func test_aViewReadingTheStatus_isInvalidated_whenTheModeIsSetOrCleared() throws {
        for active in [Self.gPodder, Self.vault] {
            let rig = try makeRig(active: active)
            let invalidations = OSAllocatedUnfairLock(initialState: 0)
            withObservationTracking { _ = rig.entitlements.status } onChange: { invalidations.withLock { $0 += 1 } }
            try rig.resolver.setUltraOnly(profileID: Self.yourPods.id)
            XCTAssertEqual(invalidations.withLock { $0 }, 1, "\(active.name): setting the mode")

            invalidations.withLock { $0 = 0 }
            withObservationTracking { _ = rig.entitlements.status } onChange: { invalidations.withLock { $0 += 1 } }
            rig.resolver.clearUltraOnly()
            XCTAssertEqual(invalidations.withLock { $0 }, 1, "\(active.name): clearing the mode")
        }
    }

    // MARK: - Source

    /// `YourPodsApp.init()`, whitespace runs collapsed and whole-line comments dropped.
    private static func appInit() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        let lower = try XCTUnwrap(source.range(of: "    init() {"))
        let rest = source[lower.lowerBound...]
        let upper = try XCTUnwrap(rest.range(of: "    var body: some Scene {"))
        return rest[..<upper.lowerBound].split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// The saved profiles are decoded once per stored value (requirement (c)).
@MainActor
final class SavedProfileListCacheTests: XCTestCase {

    func test_profiles_areDecodedOncePerStoredValue_andNeverStale() throws {
        let suite = "SavedProfileListCacheTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var decodes = 0
        let cache = SavedProfileListCache(defaults: defaults, decode: {
            decodes += 1
            return ServerProfile.decodeSavedList($0)
        })
        let gPodder = UltraOnlyWireWorld.gPodder
        let yourPods = UltraOnlyWireWorld.yourPods

        XCTAssertEqual(cache.profiles.map(\.id), [], "nothing saved: no profiles")
        XCTAssertEqual(decodes, 0)

        defaults.set(try JSONEncoder().encode([gPodder, yourPods]), forKey: "serverProfiles")
        for _ in 0..<100 { XCTAssertEqual(cache.profiles.map(\.id), [gPodder.id, yourPods.id]) }
        XCTAssertEqual(decodes, 1, "one decode for one stored value")

        defaults.set(try JSONEncoder().encode([yourPods]), forKey: "serverProfiles")
        XCTAssertEqual(cache.profiles.map(\.id), [yourPods.id], "any writer's change is seen at the next read")
        XCTAssertEqual(cache.profiles.map(\.id), [yourPods.id])
        XCTAssertEqual(decodes, 2)

        defaults.removeObject(forKey: "serverProfiles")
        XCTAssertEqual(cache.profiles.map(\.id), [])
        XCTAssertEqual(decodes, 2, "a removed list needs no decode")
    }
}
