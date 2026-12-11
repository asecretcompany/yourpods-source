import XCTest
@testable import YourPods

@MainActor
final class EntitlementStoreTests: XCTestCase {

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var appStore: FakeAppStoreClient!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "test.entitlements.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        appStore = FakeAppStoreClient()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        appStore = nil
        try await super.tearDown()
    }

    private func makeStore(_ channel: BuildChannel = .appStore, build: String = "26.10.0(3)") -> EntitlementStore {
        EntitlementStore(defaults: defaults, appStore: appStore, channel: channel, build: build)
    }

    // MARK: - Nothing known

    func test_freshInstall_isLocked() {
        let store = makeStore()
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertEqual(store.status, .locked)
        XCTAssertFalse(store.macUnlocked)
    }

    // MARK: - First launch

    func test_firstLaunch_withSyncProfile_unlocksAtOnce_offline() {
        let store = makeStore(.appStore)
        store.recordFirstLaunch(hasSyncProfile: true)
        XCTAssertTrue(store.syncUnlocked)
        XCTAssertEqual(store.status, .includedWithPurchase)
        XCTAssertEqual(store.records.syncProfileAtFirstLaunch, .appStore)
        XCTAssertEqual(appStore.state.withLock { $0.checkCount }, 0, "the stamp never contacts Apple")
    }

    func test_firstLaunch_runsOnce_soALaterProfileNeverStamps() {
        let store = makeStore()
        store.recordFirstLaunch(hasSyncProfile: false)
        store.recordFirstLaunch(hasSyncProfile: true)
        XCTAssertNil(store.records.syncProfileAtFirstLaunch)
        XCTAssertFalse(store.syncUnlocked)
    }

    func test_firstLaunch_recordsTheChannelThatWroteIt() {
        for channel in BuildChannel.allCases {
            let suite = "test.entitlements.channel.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let store = EntitlementStore(defaults: d, appStore: appStore, channel: channel)
            store.recordFirstLaunch(hasSyncProfile: true)
            XCTAssertEqual(store.records.syncProfileAtFirstLaunch, channel, "\(channel)")
        }
    }

    // MARK: - Persistence

    func test_records_surviveARelaunch() {
        let first = makeStore()
        first.recordFirstLaunch(hasSyncProfile: true)
        first.record(.syncUnlock())
        let second = makeStore()
        XCTAssertEqual(second.records, first.records)
        XCTAssertTrue(second.records.firstLaunchCheckDone)
    }

    func test_EDGE_corruptRecords_loadAsEmpty_andNeverCrash() {
        defaults.set(Data("not json".utf8), forKey: EntitlementStore.recordsKey)
        let store = makeStore()
        XCTAssertEqual(store.records, EntitlementRecords())
    }

    // MARK: - Purchases (P) and the channel

    func test_unlockRecord_countsByEnvironmentAndChannel() {
        let cases: [(env: StoreEnvironment, channel: BuildChannel, counts: Bool)] = [
            (.production, .appStore, true),
            (.production, .testFlight, true),
            (.sandbox, .appStore, false),   // a TestFlight purchase never unlocks an App Store build
            (.sandbox, .testFlight, true),
            (.xcode, .development, true),
            (.sandbox, .unknown, true),     // settled later from a verified AppTransaction
            (.xcode, .appStore, false),
        ]
        for c in cases {
            let suite = "test.entitlements.p.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let store = EntitlementStore(defaults: d, appStore: appStore, channel: c.channel)
            store.record(.syncUnlock(environment: c.env))
            XCTAssertEqual(store.syncUnlocked, c.counts, "env=\(c.env) channel=\(c.channel)")
            XCTAssertEqual(store.status, c.counts ? .unlocked : .locked, "env=\(c.env) channel=\(c.channel)")
        }
    }

    /// TestFlight testers sign up for free, never for Pro. The server ignores
    /// sandbox Pro purchases, so a TestFlight build never sells Pro. A Debug build keeps it for the StoreKit configuration,
    /// and an unsettled Mac build keeps it until a verified answer says TestFlight.
    func test_proPurchase_isOfferedInEveryChannelButTestFlight() {
        let cases: [(channel: BuildChannel, offered: Bool)] = [
            (.development, true), (.testFlight, false), (.appStore, true), (.unknown, true),
        ]
        for c in cases {
            XCTAssertEqual(makeStore(c.channel).proPurchaseAvailable, c.offered, "\(c.channel)")
        }
        let mac = makeStore(.unknown)
        mac.recordVerifiedEnvironment(.sandbox)
        XCTAssertFalse(mac.proPurchaseAvailable, "a Mac build the sandbox settled as TestFlight")
    }

    /// A TestFlight build sells Pro to an account the server allows
    /// (`appStoreSandboxProOk`) and to nobody else. Every other channel sells it as before, without asking.
    func test_sellsPro_inATestFlightBuild_onlyToAnAccountTheServerAllows() {
        let cases: [(channel: BuildChannel, allowed: Bool?, sells: Bool)] = [
            (.testFlight, nil, false), (.testFlight, false, false), (.testFlight, true, true),
            (.appStore, nil, true), (.appStore, false, true), (.development, nil, true), (.unknown, nil, true),
        ]
        for c in cases {
            XCTAssertEqual(makeStore(c.channel).sellsPro(sandboxProOk: c.allowed), c.sells,
                           "\(c.channel) allowed=\(String(describing: c.allowed))")
        }
    }

    // MARK: - An App Store build running in the sandbox

    private static let appTransactionDate = Date(timeIntervalSince1970: 1_700_000_000)

    private static func appTransaction(_ environment: StoreEnvironment) -> AppPurchaseCheck {
        .verified(environment: environment, originalPurchaseDate: appTransactionDate, jws: "app-transaction")
    }

    private static func macGrant(_ environment: StoreEnvironment) -> MacUnlockGrant {
        MacUnlockGrant(productID: MacUnlockPolicy.macUnlockProductID, purchaseDate: appTransactionDate,
                       observedAt: appTransactionDate, environment: environment, verification: .verified)
    }

    /// An App Store-signed Mac app can run against the App Store sandbox. Its own `AppTransaction` says so, and then its
    /// sandbox Sync Unlock and Mac Extras count. Any other answer keeps them out, as does a sandbox record a TestFlight build left.
    /// The answer settles the store only: never a pre-free purchase, and the channel stays App Store, so Mac Extras are not free.
    func test_anAppStoreBuild_countsSandboxPurchases_onlyWhenItsOwnAppTransactionSaysSandbox() async {
        let cases: [(name: String, check: AppPurchaseCheck, counts: Bool)] = [
            ("sandbox", Self.appTransaction(.sandbox), true),
            ("production", Self.appTransaction(.production), false),
            ("xcode", Self.appTransaction(.xcode), false),
            ("unverified", .unverified, false),
            ("failed", .failed("offline"), false),
        ]
        for c in cases {
            let suite = "test.entitlements.session.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let store = EntitlementStore(defaults: d, appStore: appStore, channel: .appStore)
            store.record(.syncUnlock(environment: .sandbox))
            XCTAssertTrue(store.recordMacGrant(Self.macGrant(.sandbox)), "\(c.name): precondition, the grant is kept")
            XCTAssertFalse(store.syncUnlocked, "\(c.name): not before Apple answers")
            XCTAssertFalse(store.macUnlocked, "\(c.name): not before Apple answers")

            appStore.state.withLock { $0.appPurchase = c.check }
            await store.settleBuildChannelIfNeeded()

            XCTAssertEqual(store.syncUnlocked, c.counts, c.name)
            XCTAssertEqual(store.macUnlocked, c.counts, c.name)
            XCTAssertFalse(store.records.paidAppVerified, "\(c.name): the store's answer is never a pre-free purchase")
            XCTAssertEqual(store.channel, .appStore, c.name)
        }
    }

    /// The answer belongs to the process that got it: the next launch asks again before a sandbox purchase counts.
    func test_theSandboxAnswer_isNotSaved() async {
        appStore.state.withLock { $0.appPurchase = Self.appTransaction(.sandbox) }
        let first = makeStore(.appStore)
        first.record(.syncUnlock(environment: .sandbox))
        await first.settleBuildChannelIfNeeded()
        XCTAssertTrue(first.syncUnlocked, "precondition")

        let next = makeStore(.appStore)
        XCTAssertFalse(next.syncUnlocked, "a new launch over the same records")
    }

    /// At launch an App Store build asks Apple which store it runs against only while it holds a sandbox purchase, so a listener
    /// with nothing from the sandbox never adds the call.
    func test_launch_inAnAppStoreBuild_asksOnlyWhileHoldingASandboxPurchase() async {
        let cases: [(name: String, hold: (EntitlementStore) -> Void, asks: Int, unlocked: Bool)] = [
            ("nothing held", { _ in }, 0, false),
            ("a production Sync Unlock", { $0.record(.syncUnlock(environment: .production)) }, 0, true),
            ("a sandbox Sync Unlock", { $0.record(.syncUnlock(environment: .sandbox)) }, 1, true),
            ("a sandbox Mac Extras grant", { _ = $0.recordMacGrant(Self.macGrant(.sandbox)) }, 1, false),
        ]
        for c in cases {
            let suite = "test.entitlements.launch.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.appPurchase = Self.appTransaction(.sandbox) }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: .appStore)
            c.hold(store)
            if case .production = store.records.unlocks[SyncUnlockPolicy.syncUnlockProductID]?.environment {
                fake.state.withLock { $0.current = [.syncUnlock(environment: .production)] }
            }

            await store.runLaunchChecks()

            XCTAssertEqual(fake.state.withLock { $0.checkCount }, c.asks, c.name)
            XCTAssertEqual(store.syncUnlocked, c.unlocked, c.name)
        }
    }

    /// The Mac's launch refresh (`MacUnlockPurchaseService.startIfPurchased`) asks Apple only while a sandbox purchase is held, so a
    /// listener who bought Mac Extras for real adds no call at launch. Two askers in one launch share one call.
    func test_settle_atLaunch_asksOnlyForASandboxPurchase_andConcurrentAsksShareOneCall() async {
        appStore.state.withLock { $0.appPurchase = Self.appTransaction(.production) }
        let paid = makeStore(.appStore)
        XCTAssertTrue(paid.recordMacGrant(Self.macGrant(.production)), "precondition")
        await paid.settleBuildChannelIfNeeded(onlyForSandboxPurchases: true)
        XCTAssertEqual(appStore.state.withLock { $0.checkCount }, 0, "a production grant adds no call at launch")
        XCTAssertTrue(paid.macUnlocked)

        let suite = "test.entitlements.shared.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let fake = FakeAppStoreClient()
        let gate = RevenueCatCallGate()
        fake.state.withLock {
            $0.appPurchase = Self.appTransaction(.sandbox)
            $0.checkGate = gate
        }
        let review = EntitlementStore(defaults: d, appStore: fake, channel: .appStore)
        XCTAssertTrue(review.recordMacGrant(Self.macGrant(.sandbox)), "precondition")
        async let first: Void = review.settleBuildChannelIfNeeded(onlyForSandboxPurchases: true)
        async let second: Void = review.runLaunchChecks()
        await gate.waitUntilEntered()
        await gate.release()
        _ = await (first, second)
        XCTAssertEqual(fake.state.withLock { $0.checkCount }, 1, "one call for the launch")
        XCTAssertTrue(review.macUnlocked)
    }

    /// Buying the Sync Unlock in an App Store build that runs in the sandbox: the sandbox purchase counts once Apple says this is the sandbox. A
    /// production purchase asks nothing more.
    func test_buyingTheSyncUnlock_inAnAppStoreBuild_inTheSandbox_unlocks() async {
        let cases: [(environment: StoreEnvironment, asks: Int)] = [(.sandbox, 1), (.production, 0)]
        for c in cases {
            let suite = "test.entitlements.buy.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock {
                $0.purchaseOutcome = .purchased(.syncUnlock(environment: c.environment))
                $0.appPurchase = Self.appTransaction(c.environment)
            }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: .appStore)

            _ = await store.buySyncUnlock()

            XCTAssertTrue(store.syncUnlocked, "\(c.environment)")
            XCTAssertEqual(fake.state.withLock { $0.checkCount }, c.asks, "\(c.environment)")
        }
    }

    func test_unknownChannel_isSettledByTheVerifiedEnvironment() {
        let store = makeStore(.unknown)
        store.record(.syncUnlock(environment: .sandbox))
        XCTAssertTrue(store.syncUnlocked)
        store.recordVerifiedEnvironment(.production)
        XCTAssertEqual(store.channel, .appStore)
        XCTAssertFalse(store.syncUnlocked, "a sandbox purchase stops counting once the build is known to be App Store")
    }

    /// A Mac TestFlight answer (`.sandbox`) must not settle a later Mac App Store binary: the channel is settled per build.
    func test_unknownChannel_settledUnderOneBuild_isUnknownAgainInTheNext() {
        let first = makeStore(.unknown, build: "26.10.0(3)")
        first.recordVerifiedEnvironment(.sandbox)
        first.record(.syncUnlock(environment: .sandbox))
        XCTAssertEqual(first.channel, .testFlight)
        XCTAssertEqual(first.records.verifiedEnvironmentBuild, "26.10.0(3)")

        let next = makeStore(.unknown, build: "26.10.0(4)")
        XCTAssertEqual(next.channel, .unknown, "the earlier build's answer must not settle this binary")
        XCTAssertTrue(next.syncUnlocked, "a sandbox unlock counts until this build is re-checked")
        next.recordVerifiedEnvironment(.production)
        XCTAssertEqual(next.channel, .appStore)
        XCTAssertFalse(next.syncUnlocked, "once this build is known to be App Store, the sandbox unlock stops counting")
        XCTAssertEqual(next.records.verifiedEnvironmentBuild, "26.10.0(4)")
    }

    func test_unknownChannel_settledUnderTheSameBuild_staysSettled_afterARelaunch() {
        makeStore(.unknown, build: "26.10.0(3)").recordVerifiedEnvironment(.sandbox)
        let relaunched = makeStore(.unknown, build: "26.10.0(3)")
        XCTAssertEqual(relaunched.channel, .testFlight)
    }

    func test_EDGE_verifiedEnvironmentWithNoBuild_neverSettlesAChannel() {
        // Records written before the build was kept: the answer's origin is unknown, so it settles nothing.
        defaults.set(Data(#"{"verifiedEnvironment":"sandbox"}"#.utf8), forKey: EntitlementStore.recordsKey)
        let store = makeStore(.unknown)
        XCTAssertEqual(store.records.verifiedEnvironment, .sandbox)
        XCTAssertNil(store.records.verifiedEnvironmentBuild)
        XCTAssertEqual(store.channel, .unknown)
    }

    func test_knownChannel_ignoresTheVerifiedEnvironment_whateverTheBuild() {
        let store = makeStore(.appStore, build: "26.10.0(3)")
        store.recordVerifiedEnvironment(.sandbox)
        XCTAssertEqual(store.channel, .appStore, "only an unknown channel is settled from Apple")
    }

    func test_macUnlock_isSeparate_andFedOnlyByItsProduct() {
        let store = makeStore()
        store.recordFirstLaunch(hasSyncProfile: true)
        XCTAssertFalse(store.macUnlocked, "the first-launch unlock never feeds the Mac Unlock")
        store.recordMacGrant(.macUnlock())
        XCTAssertTrue(store.macUnlocked)
    }

    func test_macUnlock_sandboxInUnknownNativeMacChannel_remainsLocked() {
        let store = makeStore(.unknown)
        store.recordMacGrant(.macUnlock(environment: .sandbox))

        XCTAssertFalse(store.macUnlocked)
    }

    func test_unlockSources_keepSyncAndMacAccessIndependent() async {
        enum Source: String, CaseIterable {
            case macUnlock
            case syncUnlock
            case pro
            case account
            case paidApp
        }

        for source in Source.allCases {
            let suite = "test.entitlements.independent.\(source.rawValue).\(UUID().uuidString)"
            let isolatedDefaults = UserDefaults(suiteName: suite)!
            defer { isolatedDefaults.removePersistentDomain(forName: suite) }
            let isolatedAppStore = FakeAppStoreClient()
            let store = EntitlementStore(defaults: isolatedDefaults, appStore: isolatedAppStore, channel: .appStore)

            switch source {
            case .macUnlock:
                store.recordMacGrant(.macUnlock())
            case .syncUnlock:
                store.record(.syncUnlock())
            case .pro:
                store.isPro = { true }
            case .account:
                store.profileAccounts = { ["account@example.com"] }
                store.recordAccountTier("sync", isPro: false, account: "account@example.com")
            case .paidApp:
                isolatedAppStore.state.withLock {
                    $0.appPurchase = .verified(environment: .production,
                                               originalPurchaseDate: SyncUnlockPolicy.goFreeCutoff.addingTimeInterval(-1),
                                               jws: "paid-app")
                }
                _ = await store.checkAppStorePurchase()
            }

            XCTAssertEqual(store.syncUnlocked, source != .macUnlock, "source=\(source.rawValue)")
            XCTAssertEqual(store.macUnlocked, source == .macUnlock, "source=\(source.rawValue)")
        }
    }

    func test_macUnlock_countsProductionEverywhere_butSandboxOnlyInTrustedChannels() {
        let cases: [(environment: StoreEnvironment, channel: BuildChannel, expected: Bool)] = [
            (.production, .unknown, true),
            (.sandbox, .unknown, false),
            (.sandbox, .testFlight, true),
            (.sandbox, .development, true),
            (.sandbox, .appStore, false),
            (.xcode, .unknown, false),
            (.xcode, .appStore, false),
        ]

        for testCase in cases {
            let suite = "test.entitlements.unknown-mac.\(UUID().uuidString)"
            let isolatedDefaults = UserDefaults(suiteName: suite)!
            defer { isolatedDefaults.removePersistentDomain(forName: suite) }
            let store = EntitlementStore(defaults: isolatedDefaults, appStore: appStore, channel: testCase.channel)
            store.recordMacGrant(.macUnlock(environment: testCase.environment))
            XCTAssertEqual(store.macUnlocked, testCase.expected,
                           "environment=\(testCase.environment) channel=\(testCase.channel)")
        }
    }

    func test_directMacOwnedUnlock_isIgnored_withoutNotificationOrSavedProof() {
        let store = makeStore()
        var notifications = 0
        store.onSyncAccessChanged = { notifications += 1 }
        for revoked in [false, true] {
            store.record(OwnedUnlock(productID: "com.yourpods.mac.unlock", environment: .production,
                                     transactionID: 21, originalTransactionID: 21, isRevoked: revoked, jws: "foreign-proof"))
            XCTAssertFalse(store.macUnlocked, "direct Mac evidence never grants, even before a later refund")
        }
        XCTAssertFalse(store.macUnlocked)
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertTrue(store.records.unlocks.isEmpty)
        XCTAssertNil(store.records.macRevenueCatGrant)
        XCTAssertNil(defaults.data(forKey: EntitlementStore.recordsKey))
        XCTAssertEqual(notifications, 0)
    }

    func test_legacyJSON_preservesEveryExistingSource_butDoesNotGrantMac() throws {
        let oldJSON = #"{"paidAppVerified":true,"syncProfileAtFirstLaunch":"testFlight","firstLaunchCheckDone":true,"unlocks":{"com.yourpods.sync.unlock":{"environment":"production","transactionID":5,"originalTransactionID":5},"com.yourpods.mac.unlock":{"environment":"production","transactionID":7,"originalTransactionID":7}},"accountVerdicts":{"account@example.com":"unlocked"},"verifiedEnvironment":"sandbox","verifiedEnvironmentBuild":"26.10.0(3)"}"#
        defaults.set(Data(oldJSON.utf8), forKey: EntitlementStore.recordsKey)
        let store = makeStore()
        XCTAssertTrue(store.records.paidAppVerified)
        XCTAssertEqual(store.records.syncProfileAtFirstLaunch, .testFlight)
        XCTAssertTrue(store.records.firstLaunchCheckDone)
        XCTAssertEqual(store.records.unlocks["com.yourpods.sync.unlock"]?.transactionID, 5)
        XCTAssertEqual(store.records.unlocks["com.yourpods.mac.unlock"]?.transactionID, 7, "legacy data is preserved without promoting its authority")
        XCTAssertEqual(store.records.accountVerdicts, ["account@example.com": .unlocked])
        XCTAssertEqual(store.records.verifiedEnvironment, .sandbox)
        XCTAssertEqual(store.records.verifiedEnvironmentBuild, "26.10.0(3)")
        XCTAssertNil(store.records.macRevenueCatGrant)
        XCTAssertNil(store.records.macRevocation)
        XCTAssertTrue(store.syncUnlocked)
        XCTAssertFalse(store.macUnlocked)
        let roundTrip = try JSONDecoder().decode(EntitlementRecords.self, from: JSONEncoder().encode(store.records))
        XCTAssertEqual(roundTrip, store.records)
    }

    func test_macGrantAndRevocation_persistOffline_withoutChangingSyncRecords() {
        let store = makeStore(.unknown)
        store.recordFirstLaunch(hasSyncProfile: false)
        store.record(.syncUnlock(id: 5, originalID: 5))
        store.recordAccountTier("sync", isPro: false, account: "account@example.com")
        let sync = store.records.unlocks
        let accounts = store.records.accountVerdicts
        let grant = MacUnlockGrant.macUnlock()
        let revocation = MacUnlockRevocation(transactionID: "older-purchase", revocationDate: Date(timeIntervalSince1970: 90))
        store.recordMacGrant(grant)
        store.recordMacRevocation(revocation)
        let offline = makeStore(.unknown)
        XCTAssertEqual(offline.records, store.records)
        XCTAssertEqual(offline.records.macRevenueCatGrant, grant)
        XCTAssertEqual(offline.records.macRevocation, revocation)
        XCTAssertEqual(offline.records.unlocks, sync)
        XCTAssertEqual(offline.records.accountVerdicts, accounts)
        XCTAssertTrue(offline.records.firstLaunchCheckDone)
        XCTAssertTrue(offline.macUnlocked)
        XCTAssertTrue(offline.syncUnlocked)
    }

    func test_macRecords_keepLatestPurchaseAndRefund_andRepeatedRecordingIsIdempotent() {
        let store = makeStore()
        var notifications = 0
        store.onSyncAccessChanged = { notifications += 1 }
        let grant = MacUnlockGrant.macUnlock()
        store.recordMacGrant(grant)
        let saved = defaults.data(forKey: EntitlementStore.recordsKey)
        store.recordMacGrant(grant)
        XCTAssertEqual(defaults.data(forKey: EntitlementStore.recordsKey), saved)
        XCTAssertEqual(notifications, 1)
        XCTAssertTrue(store.macUnlocked)
        XCTAssertFalse(store.syncUnlocked)
        let refund = MacUnlockRevocation(transactionID: "refund", revocationDate: Date(timeIntervalSince1970: 100))
        store.recordMacRevocation(refund)
        store.recordMacRevocation(refund)
        store.recordMacRevocation(MacUnlockRevocation(transactionID: "older", revocationDate: Date(timeIntervalSince1970: 99)))
        XCTAssertEqual(store.records.macRevocation, refund)
        XCTAssertEqual(notifications, 2)
        XCTAssertFalse(store.macUnlocked)
        let repurchase = MacUnlockGrant.macUnlock(purchaseDate: Date(timeIntervalSince1970: 101), observedAt: Date(timeIntervalSince1970: 300))
        store.recordMacGrant(repurchase)
        store.recordMacGrant(grant)
        XCTAssertEqual(store.records.macRevenueCatGrant, repurchase)
        XCTAssertTrue(store.macUnlocked)
        XCTAssertEqual(notifications, 3)
    }

    func test_macGrantSelection_preservesValidProductionAcrossEnvironments_andRefundWatermark() {
        let production = MacUnlockGrant.macUnlock()
        let sandbox = MacUnlockGrant.macUnlock(environment: .sandbox,
                                              purchaseDate: Date(timeIntervalSince1970: 102))
        let repurchase = MacUnlockGrant.macUnlock(purchaseDate: Date(timeIntervalSince1970: 102))
        let newerObservation = MacUnlockGrant.macUnlock(observedAt: Date(timeIntervalSince1970: 201))
        let olderObservation = MacUnlockGrant.macUnlock(observedAt: Date(timeIntervalSince1970: 199))
        let refund = MacUnlockRevocation(transactionID: "refund", revocationDate: Date(timeIntervalSince1970: 101))
        let cases: [(name: String, saved: MacUnlockGrant, candidate: MacUnlockGrant,
                     refund: MacUnlockRevocation?, expected: MacUnlockGrant)] = [
            ("production survives newer sandbox", production, sandbox, nil, production),
            ("older active production restore replaces sandbox", sandbox, production, nil, production),
            ("revoked production permits later sandbox repurchase", production, sandbox, refund, sandbox),
            ("revoked production permits later production repurchase", production, repurchase, refund, repurchase),
            ("revoked production restore cannot replace later sandbox", sandbox, production, refund, sandbox),
            ("same production keeps newer purchase", repurchase, production, nil, repurchase),
            ("same purchase keeps newer observation", production, olderObservation, nil, production),
            ("same purchase accepts newer observation", production, newerObservation, nil, newerObservation),
        ]
        for testCase in cases {
            for channel in BuildChannel.allCases {
                let suite = "test.entitlements.mac-selection.\(UUID().uuidString)"
                let isolatedDefaults = UserDefaults(suiteName: suite)!
                defer { isolatedDefaults.removePersistentDomain(forName: suite) }
                let store = EntitlementStore(defaults: isolatedDefaults, appStore: appStore, channel: channel)
                store.recordMacGrant(testCase.saved)
                if let refund = testCase.refund { store.recordMacRevocation(refund) }
                var notifications = 0
                store.onSyncAccessChanged = { notifications += 1 }
                store.recordMacGrant(testCase.candidate)
                let expectedNotifications = testCase.expected == testCase.saved ? 0 : 1
                let context = "\(testCase.name), channel=\(channel)"
                XCTAssertEqual(store.records.macRevenueCatGrant, testCase.expected, context)
                XCTAssertEqual(notifications, expectedNotifications, context)
                let bytes = isolatedDefaults.data(forKey: EntitlementStore.recordsKey)
                store.recordMacGrant(testCase.candidate)
                XCTAssertEqual(notifications, expectedNotifications, context)
                XCTAssertEqual(isolatedDefaults.data(forKey: EntitlementStore.recordsKey), bytes, context)
                let offline = EntitlementStore(defaults: isolatedDefaults, appStore: appStore, channel: channel)
                XCTAssertEqual(offline.records, store.records, context)
                XCTAssertEqual(offline.records.macRevenueCatGrant, testCase.expected, context)
                XCTAssertEqual(offline.records.macRevocation, testCase.refund, context)
                let expectedAccess = testCase.expected.environment == .production
                    || channel == .development || channel == .testFlight
                XCTAssertEqual(store.macUnlocked, expectedAccess, context)
                XCTAssertEqual(offline.macUnlocked, expectedAccess, context)
                XCTAssertFalse(offline.syncUnlocked, context)
            }
        }
    }

    func test_macRecorder_rejectsWrongSKUAndXcode_withoutOverwritingVerifiedGrant() {
        let store = makeStore(.development)
        for productID in ["com.yourpods.sync.unlock", "com.yourpods.pro.yearly", "unknown"] {
            store.recordMacGrant(MacUnlockGrant(productID: productID, purchaseDate: Date(timeIntervalSince1970: 100),
                                               observedAt: Date(timeIntervalSince1970: 200), environment: .production, verification: .verified))
        }
        store.recordMacGrant(.macUnlock(environment: .xcode))
        XCTAssertNil(store.records.macRevenueCatGrant)
        let grant = MacUnlockGrant.macUnlock()
        store.recordMacGrant(grant)
        store.recordMacGrant(.macUnlock(environment: .xcode, purchaseDate: Date(timeIntervalSince1970: 300)))
        XCTAssertEqual(store.records.macRevenueCatGrant, grant)
        XCTAssertTrue(store.macUnlocked)
    }

    func test_otherProducts_areIgnored() {
        let store = makeStore()
        store.record(OwnedUnlock(productID: "com.yourpods.pro.yearly", environment: .production,
                                 transactionID: 1, originalTransactionID: 1, isRevoked: false, jws: "j"))
        XCTAssertTrue(store.records.unlocks.isEmpty)
    }

    // MARK: - Revocation

    func test_revocation_removesOnlyThatPurchase() {
        let store = makeStore()
        store.recordFirstLaunch(hasSyncProfile: false)
        store.record(.syncUnlock(id: 5, originalID: 5))
        store.record(.syncUnlock(id: 6, originalID: 5, revoked: true))
        XCTAssertNil(store.records.unlocks[SyncUnlockPolicy.syncUnlockProductID])
        XCTAssertFalse(store.syncUnlocked)
        XCTAssertTrue(store.records.firstLaunchCheckDone, "nothing else is touched")
    }

    func test_EDGE_revocationOfAnotherPurchase_keepsThisOne() {
        let store = makeStore()
        store.record(.syncUnlock(id: 5, originalID: 5))
        store.record(.syncUnlock(id: 9, originalID: 9, revoked: true))
        XCTAssertTrue(store.syncUnlocked)
    }

    func test_revocation_firesOnUnlockRevoked() {
        let store = makeStore()
        var revoked: [OwnedUnlock] = []
        store.onUnlockRevoked = { revoked.append($0) }
        store.record(.syncUnlock(id: 5, originalID: 5))
        store.record(.syncUnlock(id: 6, originalID: 5, revoked: true))
        XCTAssertEqual(revoked.map(\.transactionID), [6])
    }

    // MARK: - YourPods accounts (A) and Pro

    func test_accountTier_table() {
        let cases: [(tier: String?, isPro: Bool, expected: AccountVerdict?)] = [
            ("sync", false, .unlocked),
            ("pro", false, .unlocked),
            (nil, true, .unlocked),
            ("pending", false, .locked),
            (nil, false, nil),          // absent is not locked
            ("weird", false, nil),
        ]
        for c in cases {
            let suite = "test.entitlements.a.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let store = EntitlementStore(defaults: d, appStore: appStore, channel: .appStore)
            store.recordAccountTier(c.tier, isPro: c.isPro, account: " Me@Example.com ")
            XCTAssertEqual(store.records.accountVerdicts["me@example.com"], c.expected, "tier=\(String(describing: c.tier)) isPro=\(c.isPro)")
        }
    }

    func test_unlockedAccount_unlocksOnlyWhileItsProfileIsOnTheDevice() {
        let store = makeStore()
        store.profileAccounts = { ["me@example.com"] }
        store.recordAccountTier("sync", isPro: false, account: "me@example.com")
        XCTAssertEqual(store.status, .includedWithAccount)
        store.profileAccounts = { [] }
        XCTAssertFalse(store.syncUnlocked, "removing the account's profile removes source A")
    }

    // MARK: - First launch deferred until the defaults are readable

    /// A launch whose defaults could not be read yet leaves the stamp for the first time the app is active
    /// in the same process: App.init does not run again, so "next launch" is not a retry.
    func test_deferredFirstLaunch_staysDeferred_whileTheDefaultsAreUnreadable() {
        let store = makeStore()
        store.deferFirstLaunchRecords()
        var asked = 0
        store.retryDeferredFirstLaunch(isReadable: { false }, hasSyncProfile: { asked += 1; return true })
        XCTAssertFalse(store.records.firstLaunchCheckDone, "an unreadable retry must not stamp")
        XCTAssertTrue(store.firstLaunchRecordsDeferred, "still deferred: the next foreground retries")
        XCTAssertEqual(asked, 0, "the saved profiles are not read while the defaults are unreadable")
    }

    func test_deferredFirstLaunch_stampsASyncingUser_onceTheDefaultsAreReadable_andOnlyOnce() {
        let store = makeStore(.appStore)
        var notified = 0
        store.onSyncAccessChanged = { notified += 1 }
        store.deferFirstLaunchRecords()
        store.retryDeferredFirstLaunch(isReadable: { true }, hasSyncProfile: { true })
        XCTAssertEqual(store.records.syncProfileAtFirstLaunch, .appStore)
        XCTAssertEqual(store.status, .includedWithPurchase)
        XCTAssertFalse(store.firstLaunchRecordsDeferred)
        XCTAssertGreaterThan(notified, 0, "the gate is re-applied, which resumes the paused profile")
        var asked = 0
        store.retryDeferredFirstLaunch(isReadable: { true }, hasSyncProfile: { asked += 1; return false })
        XCTAssertEqual(asked, 0, "a retry with nothing deferred does nothing")
    }

    /// EDGE: the store read its records before the defaults were readable, so it holds an empty copy. Stamping
    /// that copy would save it over the real records and drop every purchase and the earlier stamp.
    func test_EDGE_deferredFirstLaunch_reloadsTheSavedRecordsBeforeStamping() {
        let late = makeStore(.appStore)   // created while the defaults read as empty
        let real = makeStore(.appStore)
        real.record(.syncUnlock())
        real.recordFirstLaunch(hasSyncProfile: false)
        late.deferFirstLaunchRecords()
        late.retryDeferredFirstLaunch(isReadable: { true }, hasSyncProfile: { true })
        XCTAssertEqual(late.records, real.records, "the saved records win over the empty copy")
        XCTAssertNil(late.records.syncProfileAtFirstLaunch, "the saved check had already run")
        XCTAssertEqual(makeStore(.appStore).records, real.records, "nothing was saved over the real records")
    }

    func test_deferredFirstLaunch_prunesTheVerdictsOfRemovedProfiles_afterTheStamp() {
        let store = makeStore()
        store.recordAccountLocked(account: "gone@example.com")
        store.profileAccounts = { [] }
        store.deferFirstLaunchRecords()
        store.retryDeferredFirstLaunch(isReadable: { true }, hasSyncProfile: { false })
        XCTAssertTrue(store.records.accountVerdicts.isEmpty)
        XCTAssertTrue(store.records.firstLaunchCheckDone)
    }

    func test_retry_withNothingDeferred_changesNothing() {
        let store = makeStore()
        var asked = 0
        store.retryDeferredFirstLaunch(isReadable: { true }, hasSyncProfile: { asked += 1; return true })
        XCTAssertEqual(asked, 0)
        XCTAssertFalse(store.records.firstLaunchCheckDone)
    }

    // MARK: - Account verdicts of removed profiles

    /// A removed profile's email must not stay in the defaults (privacy hygiene).
    func test_pruneAccountVerdicts_dropsAccountsWithNoSavedProfile_andKeepsTheRest() {
        let store = makeStore()
        store.recordAccountTier("sync", isPro: false, account: "Kept@Example.com")
        store.recordAccountLocked(account: "gone@example.com")
        store.profileAccounts = { ["kept@example.com"] }
        store.pruneAccountVerdicts()
        XCTAssertEqual(store.records.accountVerdicts, ["kept@example.com": .unlocked])
        XCTAssertEqual(makeStore().records.accountVerdicts, ["kept@example.com": .unlocked], "the prune is saved")
    }

    func test_pruneAccountVerdicts_withNoSavedProfiles_dropsEveryVerdict() {
        let store = makeStore()
        store.recordAccountTier("pro", isPro: true, account: "a@example.com")
        store.profileAccounts = { [] }
        store.pruneAccountVerdicts()
        XCTAssertTrue(store.records.accountVerdicts.isEmpty)
    }

    func test_pruneAccountVerdicts_whenNothingIsStale_changesNothingAndNotifiesNobody() {
        let store = makeStore()
        store.recordAccountTier("sync", isPro: false, account: "a@example.com")
        store.profileAccounts = { ["a@example.com"] }
        var notified = 0
        store.onSyncAccessChanged = { notified += 1 }
        store.pruneAccountVerdicts()
        XCTAssertEqual(notified, 0)
        XCTAssertEqual(store.records.accountVerdicts.count, 1)
    }

    /// Sign-in records the verdict before the profile is saved, so recording must never prune.
    func test_EDGE_aVerdictRecordedBeforeItsProfileIsSaved_survivesTheRecording() {
        let store = makeStore()
        store.profileAccounts = { [] } // the new profile is not saved yet
        store.recordAccountTier("sync", isPro: false, account: "new@example.com")
        store.recordAccountLocked(account: "other@example.com")
        XCTAssertEqual(store.records.accountVerdicts, ["new@example.com": .unlocked, "other@example.com": .locked])
    }

    func test_isPro_unlocks() {
        let store = makeStore()
        store.isPro = { true }
        XCTAssertEqual(store.status, .includedWithPro)
    }

    func test_isAccountLocked_matchesNormalizedAccount() {
        let store = makeStore()
        store.recordAccountLocked(account: "Me@Example.com")
        XCTAssertTrue(store.isAccountLocked("me@example.com "))
        XCTAssertFalse(store.isAccountLocked("other@example.com"))
        XCTAssertFalse(store.isAccountLocked(nil))
    }

    func test_lockedAccountOnTheDevice_neverUnlocks() {
        let store = makeStore()
        store.profileAccounts = { ["me@example.com"] }
        store.recordAccountLocked(account: "me@example.com")
        XCTAssertEqual(store.status, .locked)
        XCTAssertFalse(store.syncUnlocked)
    }

    // MARK: - Status order

    func test_status_prefersPurchaseOverEverythingElse() {
        let store = makeStore()
        store.isPro = { true }
        store.record(.syncUnlock())
        store.recordFirstLaunch(hasSyncProfile: true)
        XCTAssertEqual(store.status, .includedWithPurchase)
    }

    // MARK: - Change notification

    func test_onSyncAccessChanged_firesOnEveryRecordChange_andNotOnANoOp() {
        let store = makeStore()
        var calls = 0
        store.onSyncAccessChanged = { calls += 1 }
        store.record(.syncUnlock())
        store.record(.syncUnlock())   // identical: no change
        store.recordAccountTier(nil, isPro: false, account: "a@b.c")   // absent: no change
        XCTAssertEqual(calls, 1)
    }
}

@MainActor
final class EntitlementCrossPlatformTests: XCTestCase {
    func test_syncUnlockTransactionRestoredAcrossSharedAppTargets_hasIdenticalSyncAccess() {
        let firstSuite = "test.entitlements.cross-platform.first.\(UUID().uuidString)"
        let secondSuite = "test.entitlements.cross-platform.second.\(UUID().uuidString)"
        let firstDefaults = UserDefaults(suiteName: firstSuite)!
        let secondDefaults = UserDefaults(suiteName: secondSuite)!
        defer {
            firstDefaults.removePersistentDomain(forName: firstSuite)
            secondDefaults.removePersistentDomain(forName: secondSuite)
        }

        let transaction = OwnedUnlock.syncUnlock(id: 987, originalID: 654)
        let first = EntitlementStore(defaults: firstDefaults, appStore: FakeAppStoreClient(), channel: .development)
        first.record(transaction)
        secondDefaults.set(firstDefaults.data(forKey: EntitlementStore.recordsKey), forKey: EntitlementStore.recordsKey)
        let restored = EntitlementStore(defaults: secondDefaults, appStore: FakeAppStoreClient(), channel: .appStore)

        XCTAssertTrue(first.syncUnlocked)
        XCTAssertTrue(restored.syncUnlocked)
        XCTAssertFalse(first.macUnlocked)
        XCTAssertFalse(restored.macUnlocked)
    }

    func test_sharedSyncOwnershipAndTargets_keepSyncAvailableCrossPlatform() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let storeKit = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Services/Entitlements/StoreKitAppStoreClient.swift"), encoding: .utf8)
        let policy = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Services/Entitlements/SyncUnlockPolicy.swift"), encoding: .utf8)
        let store = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Services/Entitlements/EntitlementStore.swift"), encoding: .utf8)

        for target in ["YourPods", "YourPodsMac"] {
            let section = try XCTUnwrap(projectSection(target, in: project), "project target \(target) exists")
            XCTAssertTrue(section.contains("PRODUCT_BUNDLE_IDENTIFIER: com.asecretcompany.yourpods"),
                          "\(target) keeps the shared bundle identifier")
            for source in ["Services/Entitlements/EntitlementStore.swift",
                           "Services/Entitlements/StoreKitAppStoreClient.swift"] {
                XCTAssertTrue(targetIncludesSharedSource(source, in: section),
                              "\(target) includes shared source \(source)")
            }
        }

        let currentUnlocks = try XCTUnwrap(sourceFunction("func currentUnlocks()", in: storeKit))
        XCTAssertFalse(currentUnlocks.contains("#if os("), "current unlocks are not platform-filtered")
        XCTAssertFalse(currentUnlocks.contains("SyncPlatform"), "current unlocks are not platform-filtered")
        let ownsTransaction = try XCTUnwrap(sourceFunction("func ownsTransaction(", in: policy))
        XCTAssertEqual(ownedProductReferences(in: ownsTransaction),
                       ["syncUnlockProductID"],
                       "only Sync belongs to the custom unlock client")
        let record = try XCTUnwrap(sourceFunction("func record(_ unlock:", in: store))
        XCTAssertEqual(ownedProductReferences(in: record),
                       ["SyncUnlockPolicy.syncUnlockProductID"],
                       "the direct record store only accepts Sync")
    }

    func test_sourceGuard_rejectsAThirdOwnedProduct() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let policy = try String(contentsOf: root.appendingPathComponent(
            "YourPods/YourPods/Services/Entitlements/SyncUnlockPolicy.swift"), encoding: .utf8)
        let mutated = policy.replacingOccurrences(
            of: "productID == syncUnlockProductID",
            with: "productID == syncUnlockProductID || productID == \"com.yourpods.pro.yearly\"")

        let originalPredicate = try XCTUnwrap(sourceFunction("func ownsTransaction(", in: policy))
        let mutatedPredicate = try XCTUnwrap(sourceFunction("func ownsTransaction(", in: mutated))
        XCTAssertEqual(ownedProductReferences(in: originalPredicate),
                       ["syncUnlockProductID"])
        XCTAssertNotEqual(ownedProductReferences(in: mutatedPredicate),
                          ["syncUnlockProductID"],
                          "the ownership guard rejects a third product")
    }

    func test_sourceGuard_rejectsAnIndividualEntitlementFileExclusion() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let section = try XCTUnwrap(projectSection("YourPodsMac", in: project))
        let mutated = section.replacingOccurrences(
            of: "- path: YourPods/YourPods\n        type: group",
            with: "- path: YourPods/YourPods\n        type: group\n        excludes:\n          - \"Services/Entitlements/StoreKitAppStoreClient.swift\"")

        XCTAssertTrue(targetIncludesSharedSource("Services/Entitlements/StoreKitAppStoreClient.swift", in: section))
        XCTAssertFalse(targetIncludesSharedSource("Services/Entitlements/StoreKitAppStoreClient.swift", in: mutated),
                       "the target guard rejects an individual shared source exclusion")
        XCTAssertTrue(targetIncludesSharedSource("Services/Entitlements/EntitlementStore.swift", in: mutated),
                      "the mutation control excludes only the selected file")
    }

    private func ownedProductReferences(in function: String) -> [String] {
        let pattern = #"(?:unlock\.)?productID\s*==\s*(\"[^\"]*\"|[A-Za-z][A-Za-z0-9_.]*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(function.startIndex..., in: function)
        return regex.matches(in: function, range: range).compactMap { match in
            guard let valueRange = Range(match.range(at: 1), in: function) else { return nil }
            let value = String(function[valueRange])
            return value.hasPrefix("\"") ? String(value.dropFirst().dropLast()) : value
        }
    }

    private func targetIncludesSharedSource(_ source: String, in target: String) -> Bool {
        guard let groupStart = target.range(of: "- path: YourPods/YourPods\n"),
              let groupEnd = target[groupStart.lowerBound...].range(of: "\n      - path:") else { return false }
        let group = String(target[groupStart.lowerBound..<groupEnd.lowerBound])
        guard group.contains("type: group") else { return false }
        let excludes = group.components(separatedBy: "\n")
            .compactMap { line -> String? in
                guard let marker = line.range(of: "- \"") else { return nil }
                let value = line[marker.upperBound...].split(separator: "\"", maxSplits: 1).first
                return value.map(String.init)
            }
        return !excludes.contains { exclusion in
            if exclusion.hasSuffix("/**") {
                return source.hasPrefix(String(exclusion.dropLast(3)) + "/")
            }
            return source == exclusion
        }
    }

    private func projectSection(_ target: String, in project: String) -> String? {
        guard let start = project.range(of: "  \(target):\n") else { return nil }
        let remaining = project[start.upperBound...]
        guard let end = remaining.range(of: "\n  [A-Za-z][A-Za-z0-9]*:\n", options: .regularExpression) else {
            return String(remaining)
        }
        return String(remaining[..<end.lowerBound])
    }

    private func sourceFunction(_ signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature) else { return nil }
        let remaining = source[start.lowerBound...]
        guard let end = remaining.range(of: "\n    (?:static )?func ", options: .regularExpression,
                                        range: remaining.index(after: start.lowerBound)..<remaining.endIndex) else {
            return String(remaining)
        }
        return String(remaining[..<end.lowerBound])
    }
}
