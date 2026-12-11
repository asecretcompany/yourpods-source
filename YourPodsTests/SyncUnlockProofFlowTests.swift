import XCTest
@testable import YourPods

/// When the app sends the purchase proof to our server, and what it does with the answer.
/// The submit call is injected, so no network is used.
///
/// The server route is not deployed yet (`POST /auth/sync-unlock` answers 404). Every test of a failing
/// submit pins the degrade-to-no-op rule: the flow logs, returns nil and changes no verdict.
@MainActor
final class SyncUnlockProofFlowTests: XCTestCase {

    private let account = "Reader@Example.com"
    private var accountKey: String { EntitlementStore.accountKey(account) }

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var appStore: FakeAppStoreClient!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "test.entitlements.proof.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        appStore = FakeAppStoreClient()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        appStore = nil
        try await super.tearDown()
    }

    private let before = SyncUnlockPolicy.goFreeCutoff.addingTimeInterval(-86_400)
    private let after = SyncUnlockPolicy.goFreeCutoff.addingTimeInterval(86_400)

    /// A store whose account has just been reported `pending` by the session check, as sign-in does.
    private func makeStore(_ channel: BuildChannel = .appStore, sessionTier: String? = "pending") -> EntitlementStore {
        let store = EntitlementStore(defaults: defaults, appStore: appStore, channel: channel, build: "26.10.0(3)")
        store.recordAccountTier(sessionTier, isPro: false, account: account)
        return store
    }

    /// A scripted server: records every proof and answers with `answer`.
    @MainActor private final class Server {
        var proofs: [SyncUnlockProof] = []
        /// The account each proof was sent for, when the caller said (`submitProofForActiveAccount` does).
        var accounts: [String] = []
        var answer: Result<SyncUnlockProofResult, Error> = .success(.tier("sync"))
        /// Runs while the request is in flight, before the answer comes back.
        var whileInFlight: (@MainActor () -> Void)?
        func submit(_ proof: SyncUnlockProof) async throws -> SyncUnlockProofResult {
            proofs.append(proof)
            whileInFlight?()
            return try answer.get()
        }
        func submit(_ proof: SyncUnlockProof, for account: String) async throws -> SyncUnlockProofResult {
            accounts.append(account)
            return try await submit(proof)
        }
    }

    private func send(_ store: EntitlementStore, _ server: Server, tier: String?) async -> SyncUnlockProofResult? {
        await store.sendProofIfNeeded(account: account, tier: tier, submit: server.submit)
    }

    // MARK: - Which proof, and when

    func test_pending_withAHeldProductionUnlock_sendsTheTransaction_andTheAccountUnlocks() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        let server = Server()
        XCTAssertTrue(store.isAccountLocked(account))

        let result = await send(store, server, tier: "pending")

        XCTAssertEqual(server.proofs, [.transaction(jws: "jws-100")])
        XCTAssertEqual(result, .tier("sync"))
        XCTAssertFalse(store.isAccountLocked(account))
        XCTAssertEqual(store.records.accountVerdicts[accountKey], .unlocked)
    }

    func test_pending_withNoPurchaseButAVerifiedPreCutoffAppTransaction_sendsTheAppTransaction() async {
        appStore.state.withLock {
            $0.appPurchase = .verified(environment: .production, originalPurchaseDate: before, jws: "app-jws")
        }
        let store = makeStore()
        let server = Server()

        let result = await send(store, server, tier: "pending")

        XCTAssertEqual(server.proofs, [.appTransaction(jws: "app-jws")])
        XCTAssertEqual(result, .tier("sync"))
        XCTAssertFalse(store.isAccountLocked(account))
    }

    /// Both held: the Sync Unlock is the proof, the app purchase is the fallback.
    func test_pending_withBoth_prefersTheTransaction() async {
        appStore.state.withLock {
            $0.current = [.syncUnlock()]
            $0.appPurchase = .verified(environment: .production, originalPurchaseDate: before, jws: "app-jws")
        }
        let server = Server()
        _ = await send(makeStore(), server, tier: "pending")
        XCTAssertEqual(server.proofs, [.transaction(jws: "jws-100")])
    }

    /// Channel by tier by what Apple holds. A row sends nothing unless it is a pending account with a proof
    /// the server could accept, or a TestFlight build renewing its sandbox unlock.
    func test_sendsNothing_table() async {
        let prodUnlock = OwnedUnlock.syncUnlock()
        let sandboxUnlock = OwnedUnlock.syncUnlock(environment: .sandbox)
        let preFree = AppPurchaseCheck.verified(environment: .production, originalPurchaseDate: before, jws: "a")
        let rows: [(name: String, channel: BuildChannel, tier: String?, current: [OwnedUnlock], app: AppPurchaseCheck)] = [
            ("pending, no proof at all", .appStore, "pending", [], .failed("offline")),
            ("pending, unverified App Store record", .appStore, "pending", [], .unverified),
            ("EDGE: pending, post-cutoff AppTransaction", .appStore, "pending", [],
             .verified(environment: .production, originalPurchaseDate: after, jws: "a")),
            ("EDGE: pending, sandbox AppTransaction (the server always refuses it)", .testFlight, "pending", [],
             .verified(environment: .sandbox, originalPurchaseDate: before, jws: "a")),
            ("pending, only a Mac Unlock", .appStore, "pending",
             [OwnedUnlock(productID: SyncUnlockPolicy.macUnlockProductID, environment: .production, transactionID: 7,
                          originalTransactionID: 7, isRevoked: false, jws: "mac-jws")], .failed("offline")),
            ("sync, App Store build, production unlock", .appStore, "sync", [prodUnlock], preFree),
            ("pro, App Store build, production unlock", .appStore, "pro", [prodUnlock], preFree),
            ("no tier reported, production unlock", .appStore, nil, [prodUnlock], preFree),
            ("an unknown tier", .appStore, "gold", [prodUnlock], preFree),
            ("EDGE: sync, App Store build, sandbox unlock (only TestFlight renews)", .appStore, "sync", [sandboxUnlock], preFree),
            ("EDGE: sync, development build, sandbox unlock", .development, "sync", [sandboxUnlock], preFree),
            ("EDGE: sync, TestFlight, a production unlock (nothing to renew)", .testFlight, "sync", [prodUnlock], preFree),
            // The server verifies the chain against Apple Root CA - G3 and always answers `bad_signature` to an
            // Xcode StoreKit configuration's signature, so it is never sent.
            ("EDGE: pending, development build, an Xcode-signed unlock (the server always refuses it)", .development, "pending",
             [.syncUnlock(environment: .xcode)], .failed("offline")),
            ("sync, TestFlight, no unlock", .testFlight, "sync", [], preFree),
        ]
        for row in rows {
            let suite = "test.entitlements.proof.row.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.current = row.current; $0.appPurchase = row.app }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: row.channel, build: "26.10.0(3)")
            store.recordAccountTier("pending", isPro: false, account: account)
            let server = Server()

            let result = await send(store, server, tier: row.tier)

            XCTAssertNil(result, row.name)
            XCTAssertTrue(server.proofs.isEmpty, row.name)
            XCTAssertTrue(store.isAccountLocked(account), "\(row.name): nothing was sent, so the verdict stands")
            if row.tier != "pending" {
                XCTAssertEqual(fake.state.withLock { $0.checkCount }, 0,
                               "\(row.name): an account that is not pending never reaches Apple's AppTransaction")
            }
        }
    }

    /// TestFlight renews the server's 30-day window with every launch, even when the tier is already `sync`.
    func test_aTestFlightBuild_withASandboxPurchase_sendsAtEveryLaunch_evenWhenTheTierIsSync() async {
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let store = makeStore(.testFlight, sessionTier: "sync")
        let server = Server()

        for _ in 0..<3 { _ = await send(store, server, tier: "sync") }

        XCTAssertEqual(server.proofs, Array(repeating: .transaction(jws: "jws-100"), count: 3))
        XCTAssertFalse(store.isAccountLocked(account))
    }

    /// The native Mac app cannot tell offline that it is a TestFlight build; `channel` settles it from the last
    /// verified `AppTransaction`, and the renewal follows the settled channel.
    func test_aMacBuildSettledAsTestFlight_alsoRenews() async {
        appStore.state.withLock { $0.current = [.syncUnlock(environment: .sandbox)] }
        let store = makeStore(.unknown, sessionTier: "sync")
        let server = Server()

        _ = await send(store, server, tier: "sync")
        XCTAssertTrue(server.proofs.isEmpty, "an unsettled channel is not TestFlight")

        store.recordVerifiedEnvironment(.sandbox)
        _ = await send(store, server, tier: "sync")
        XCTAssertEqual(server.proofs, [.transaction(jws: "jws-100")])
    }

    // MARK: - Honouring the answer

    func test_theServersTier_isRecorded() async {
        let cases: [(answer: String, locked: Bool, status: SyncAccessStatus)] = [
            ("sync", false, .includedWithAccount),
            ("pro", false, .includedWithAccount),
            ("pending", true, .locked),
        ]
        for c in cases {
            let suite = "test.entitlements.proof.tier.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.current = [.syncUnlock()] }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: .appStore, build: "26.10.0(3)")
            let key = accountKey
            store.profileAccounts = { [key] in [key] }
            store.recordAccountTier("pending", isPro: false, account: account)
            let server = Server()
            server.answer = .success(.tier(c.answer))

            let result = await send(store, server, tier: "pending")

            XCTAssertEqual(result, .tier(c.answer), c.answer)
            XCTAssertEqual(store.isAccountLocked(account), c.locked, c.answer)
            XCTAssertEqual(store.status, c.status, c.answer)
        }
    }

    func test_limitReachedAndRejected_leaveTheVerdictUnchanged_andReturnTheResultForTheUI() async {
        let answers: [SyncUnlockProofResult] = [
            .limitReached(limit: 3), .limitReached(limit: nil),
            .rejected(reason: "bad_signature"), .rejected(reason: "unknown_future_reason"), .rejected(reason: nil),
        ]
        for answer in answers {
            appStore.state.withLock { $0.current = [.syncUnlock()] }
            let store = makeStore()
            let recordsBefore = store.records
            let server = Server()
            server.answer = .success(answer)

            let result = await send(store, server, tier: "pending")

            XCTAssertEqual(result, answer)
            XCTAssertEqual(store.records, recordsBefore, "\(answer): the verdict is the server's, and it refused")
            XCTAssertTrue(store.isAccountLocked(account), "\(answer)")
        }
    }

    /// The route is not deployed yet: it answers 404, `submitSyncUnlockProof` throws, and the flow does
    /// nothing visible. Neither a thrown HTTP error nor a transport failure changes a verdict or shows anything.
    func test_aThrowingSubmit_returnsNil_andLeavesTheVerdictUnchanged() async {
        let failures: [Error] = [
            YourPodsProError.httpError(404),
            YourPodsProError.connectionFailed(host: "sync.yourpods.app", reason: "offline"),
            YourPodsProError.rateLimited(retryAfterSec: 10),
            YourPodsProError.unauthorized,
        ]
        for failure in failures {
            appStore.state.withLock { $0.current = [.syncUnlock()] }
            let store = makeStore()
            let recordsBefore = store.records
            let server = Server()
            server.answer = .failure(failure)

            let result = await send(store, server, tier: "pending")

            XCTAssertNil(result, "\(failure)")
            XCTAssertEqual(server.proofs.count, 1, "\(failure): it did try")
            XCTAssertEqual(store.records, recordsBefore, "\(failure)")
            XCTAssertTrue(store.isAccountLocked(account), "\(failure)")
        }
    }

    func test_aSyncAnswer_notifiesTheGateOnce() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        var changes = 0
        store.onSyncAccessChanged = { changes += 1 }

        _ = await send(store, Server(), tier: "pending")

        XCTAssertEqual(changes, 1, "the verdict flip re-applies the gate once, which resumes a paused profile")
    }

    // MARK: - What the user reads

    func test_proofCopy_table() {
        let cases: [(SyncUnlockProofResult, String?)] = [
            (.limitReached(limit: 3),
             "This purchase is already linked to the most YourPods accounts it can unlock. Contact support for help."),
            (.limitReached(limit: nil),
             "This purchase is already linked to the most YourPods accounts it can unlock. Contact support for help."),
            // One generic sentence for every 422 reason; the reason goes to the log only.
            (.rejected(reason: "bad_signature"), "We couldn't verify your purchase. Try again later."),
            (.rejected(reason: "after_cutoff"), "We couldn't verify your purchase. Try again later."),
            (.rejected(reason: nil), "We couldn't verify your purchase. Try again later."),
            // A verdict needs no message, including "still pending".
            (.tier("sync"), nil), (.tier("pro"), nil), (.tier("pending"), nil),
        ]
        for (result, expected) in cases {
            XCTAssertEqual(SyncUnlockProofCopy.message(for: result), expected, "\(result)")
        }
    }

    // MARK: - The paused row's path (a locked YourPods account that gets the unlock)

    private func wireActiveAccount(_ store: EntitlementStore, server: Server, active: String? = nil) {
        let acct = account
        store.activeAccount = { active ?? acct }
        store.submitProofForActiveAccount = { proof, acct in try await server.submit(proof, for: acct) }
    }

    /// The unlock sheet finishes at once, with no purchase, on a device that already holds the unlock. The proof
    /// goes out all the same, because the row calls this whenever the sheet reports unlocked.
    func test_aLockedActiveYourPodsAccount_sendsTheHeldUnlock_withoutAPurchase() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        let server = Server()
        wireActiveAccount(store, server: server)

        let result = await store.sendProofForLockedActiveAccount()

        XCTAssertEqual(result, .tier("sync"))
        XCTAssertEqual(server.proofs, [.transaction(jws: "jws-100")])
        XCTAssertFalse(store.isAccountLocked(account))
        XCTAssertEqual(appStore.state.withLock { $0.purchaseCount }, 0, "no purchase happened")
    }

    func test_aPurchaseMadeFromThePausedRow_sendsTheNewTransaction() async {
        appStore.state.withLock { $0.purchaseOutcome = .purchased(.syncUnlock(id: 555, originalID: 555)) }
        let store = makeStore()
        let server = Server()
        wireActiveAccount(store, server: server)
        // The device holds the purchase only once StoreKit reports it.
        appStore.state.withLock { $0.current = [.syncUnlock(id: 555, originalID: 555)] }

        let outcome = await store.buySyncUnlock()
        guard case .purchased = outcome else { return XCTFail("\(outcome)") }
        let result = await store.sendProofForLockedActiveAccount()

        XCTAssertEqual(result, .tier("sync"))
        XCTAssertEqual(server.proofs, [.transaction(jws: "jws-555")])
    }

    func test_thePausedRowsProof_isSentOnlyForALockedActiveYourPodsAccount() async {
        // (active account, verdict recorded for the account, submit wired)
        let cases: [(name: String, active: String?, verdict: String?, wired: Bool)] = [
            ("no active YourPods profile (gPodder or Vault)", nil, "pending", true),
            ("EDGE: the active account was never reported on", account, nil, true),
            ("the server says the account is unlocked", account, "sync", true),
            ("nothing wired to send with", account, "pending", false),
        ]
        for c in cases {
            let suite = "test.entitlements.proof.row.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.current = [.syncUnlock()] }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: .appStore, build: "26.10.0(3)")
            store.recordAccountTier(c.verdict, isPro: false, account: account)
            let server = Server()
            if c.wired {
                store.activeAccount = { c.active }
                store.submitProofForActiveAccount = { proof, acct in try await server.submit(proof, for: acct) }
            }

            let result = await store.sendProofForLockedActiveAccount()

            XCTAssertNil(result, c.name)
            XCTAssertTrue(server.proofs.isEmpty, c.name)
        }
    }

    func test_thePausedRowsProof_whenTheServerIsUnreachable_changesNothing() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        let server = Server()
        server.answer = .failure(YourPodsProError.httpError(404))
        wireActiveAccount(store, server: server)
        let recordsBefore = store.records

        let result = await store.sendProofForLockedActiveAccount()

        XCTAssertNil(result)
        XCTAssertEqual(store.records, recordsBefore)
    }

    /// The active account is read before Apple is asked and before the request goes out. If the user switches
    /// profile while it is in flight, the answer is about an account this send may not have been made for, so it
    /// is dropped: nothing is recorded for either account, and the next session check settles both.
    func test_thePausedRowsAnswer_isDropped_whenTheActiveAccountChangesWhileItIsInFlight() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        let server = Server()
        wireActiveAccount(store, server: server)
        let other = "Someone.Else@Example.com"
        server.whileInFlight = { [unowned store] in store.activeAccount = { other } }
        let recordsBefore = store.records

        let result = await store.sendProofForLockedActiveAccount()

        XCTAssertEqual(server.proofs.count, 1, "it did send")
        XCTAssertNil(result, "an answer for a possibly different account is not handed to the UI")
        XCTAssertEqual(store.records, recordsBefore, "no verdict was recorded for either account")
        XCTAssertTrue(store.isAccountLocked(account))
        XCTAssertFalse(store.isAccountLocked(other))
    }

    /// Positive control: the same account, spelled in another case, is still the active one.
    func test_thePausedRowsAnswer_isRecorded_whenTheActiveAccountIsTheSameAccount() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore()
        let server = Server()
        wireActiveAccount(store, server: server)
        server.whileInFlight = { [unowned store] in store.activeAccount = { "READER@example.COM" } }

        let result = await store.sendProofForLockedActiveAccount()

        XCTAssertEqual(result, .tier("sync"))
        XCTAssertFalse(store.isAccountLocked(account))
    }

    // MARK: - The proof is sent as the account it was started for (task11-r1)

    /// The active account is read when the send starts. Apple is asked next (two awaits), and a profile switch
    /// there used to send the proof as the NEW account, because the sending closure re-read the active profile.
    func test_thePausedRowsProof_isNotSent_whenTheActiveAccountChangesDuringTheStoreKitLookup() async {
        let gate = RevenueCatCallGate()
        appStore.state.withLock { $0.current = [.syncUnlock()]; $0.currentGate = gate }
        let store = makeStore()
        let server = Server()
        wireActiveAccount(store, server: server)
        let other = "Someone.Else@Example.com"
        let recordsBefore = store.records

        let send = Task { await store.sendProofForLockedActiveAccount() }
        await gate.waitUntilEntered()
        store.activeAccount = { other }          // the user switches profile while Apple is being asked
        await gate.release()
        let result = await send.value

        XCTAssertTrue(server.proofs.isEmpty, "no proof is sent after the active account changed")
        XCTAssertNil(result)
        XCTAssertEqual(store.records, recordsBefore, "no verdict was recorded for either account")
    }

    /// Positive control: the same switch-free flow, with the lookup suspended, still sends.
    func test_thePausedRowsProof_isSent_whenTheStoreKitLookupIsSlowButTheAccountIsUnchanged() async {
        let gate = RevenueCatCallGate()
        appStore.state.withLock { $0.current = [.syncUnlock()]; $0.currentGate = gate }
        let store = makeStore()
        let server = Server()
        wireActiveAccount(store, server: server)

        let send = Task { await store.sendProofForLockedActiveAccount() }
        await gate.waitUntilEntered()
        await gate.release()
        let result = await send.value

        XCTAssertEqual(result, .tier("sync"))
        XCTAssertEqual(server.proofs.count, 1)
    }

    /// The sending closure is told which account the send was started for, so it never has to guess from the
    /// active profile at the moment it runs. The courtesy revoke is the same.
    func test_theSubmitClosure_isToldTheAccountTheSendWasStartedFor() async {
        appStore.state.withLock { $0.current = [.syncUnlock()] }
        let store = makeStore(sessionTier: "pending")
        let server = Server()
        wireActiveAccount(store, server: server)

        _ = await store.sendProofForLockedActiveAccount()
        _ = await store.sendCourtesyRevoke(.syncUnlock(id: 101, originalID: 100, revoked: true))

        XCTAssertEqual(server.accounts, [account, account])
    }

    /// The sending closure may use the active profile only when it is a YourPods profile for the account the send was
    /// started for (the same account in another spelling counts).
    func test_proofProfile_table() {
        let reader = ServerProfile(name: "Reader", baseUrl: "https://sync.example.com", username: "reader@example.com",
                                   deviceId: "d", profileType: .yourpodsPro)
        let other = ServerProfile(name: "Other", baseUrl: "https://sync.example.com", username: "someone.else@example.com",
                                  deviceId: "d", profileType: .yourpodsPro)
        let gpodder = ServerProfile(name: "NC", baseUrl: "https://nc.example.com", username: "reader@example.com",
                                    deviceId: "d", profileType: .gpodder)
        let local = ServerProfile(name: "Vault Mode")
        let noName = ServerProfile(name: "No name", baseUrl: "https://sync.example.com", username: nil,
                                   deviceId: "d", profileType: .yourpodsPro)
        let cases: [(name: String, active: ServerProfile?, expected: ServerProfile?)] = [
            ("the same account, spelled differently", reader, reader),
            ("EDGE: the user switched to another YourPods account", other, nil),
            ("EDGE: the user switched to a gPodder profile with the same username", gpodder, nil),
            ("EDGE: the user switched to Vault", local, nil),
            ("EDGE: a YourPods profile with no username", noName, nil),
            ("no active profile", nil, nil),
        ]
        for c in cases {
            XCTAssertEqual(EntitlementStore.proofProfile(active: c.active, for: "  Reader@Example.com ")?.id,
                           c.expected?.id, c.name)
        }
    }

    func test_isSameAccount_table() {
        let cases: [(String?, String, Bool)] = [
            ("reader@example.com", "Reader@Example.com", true),
            (" reader@example.com\n", "reader@example.com", true),
            ("someone.else@example.com", "reader@example.com", false),
            (nil, "reader@example.com", false),
            ("", "reader@example.com", false),
        ]
        for (candidate, account, expected) in cases {
            XCTAssertEqual(EntitlementStore.isSameAccount(candidate, as: account), expected, "\(candidate ?? "nil") vs \(account)")
        }
    }

    // MARK: - The paused row's feedback (subs-2)

    private let notDelivered = "Sync stays paused for now, and we'll try again the next time you open YourPods."

    /// A paused YourPods account on a device that already holds the Sync Unlock: the button has nothing to sell,
    /// so it sends the held proof directly (no sheet that would only flash and dismiss) and never offers Buy.
    func test_aPausedYourPodsAccount_onADeviceThatHoldsTheUnlock_sendsTheHeldProof_andOffersNoPurchase() async {
        let held = OwnedUnlock.syncUnlock()
        appStore.state.withLock { $0.current = [held] }
        let store = makeStore()
        store.record(held)
        let server = Server()
        wireActiveAccount(store, server: server)
        XCTAssertEqual(store.status, .unlocked)
        XCTAssertTrue(store.isAccountLocked(account))
        XCTAssertEqual(SyncAccessStatusRow.unlockAction(syncUnlocked: store.syncUnlocked,
                                                        accountLocked: store.isAccountLocked(account)),
                       .sendHeldProof, "the sheet is not shown for a purchase the device already holds")

        let message = await store.sendProofFromPausedRow()

        XCTAssertNil(message, "a 200 unlocks the account: the row stops being paused, which is the feedback")
        XCTAssertEqual(server.proofs, [.transaction(jws: "jws-100")])
        XCTAssertFalse(store.isAccountLocked(account))
        XCTAssertEqual(appStore.state.withLock { $0.purchaseCount }, 0, "no purchase was offered or made")
    }

    /// What the listener reads under the button after a try. The proof's failure modes all leave sync paused, and
    /// each says so; a refusal keeps its own sentence; an unlocking answer says nothing (the row goes away).
    func test_sendProofFromPausedRow_table() async {
        let limit = "This purchase is already linked to the most YourPods accounts it can unlock. Contact support for help."
        let rejected = "We couldn't verify your purchase. Try again later."
        let held = [OwnedUnlock.syncUnlock()]
        let rows: [(name: String, held: [OwnedUnlock], answer: Result<SyncUnlockProofResult, Error>,
                    verdict: String?, expected: String?, sends: Bool)] = [
            ("404: the route is not deployed", held, .failure(YourPodsProError.httpError(404)), "pending", notDelivered, true),
            ("offline", held, .failure(YourPodsProError.connectionFailed(host: "x", reason: "offline")), "pending", notDelivered, true),
            ("a 200 that keeps the account pending", held, .success(.tier("pending")), "pending", notDelivered, true),
            ("EDGE: no proof held, so nothing was sent", [], .success(.tier("sync")), "pending", notDelivered, false),
            ("409", held, .success(.limitReached(limit: 3)), "pending", limit, true),
            ("422", held, .success(.rejected(reason: "bad_signature")), "pending", rejected, true),
            ("200 sync", held, .success(.tier("sync")), "pending", nil, true),
            ("200 pro", held, .success(.tier("pro")), "pending", nil, true),
            // A device-level pause (a gPodder profile the unlock gate holds) has no server verdict to wait for.
            ("EDGE: the active account is not locked", held, .success(.tier("sync")), "sync", nil, false),
        ]
        for row in rows {
            let suite = "test.entitlements.proof.row.\(UUID().uuidString)"
            let d = UserDefaults(suiteName: suite)!
            defer { d.removePersistentDomain(forName: suite) }
            let fake = FakeAppStoreClient()
            fake.state.withLock { $0.current = row.held }
            let store = EntitlementStore(defaults: d, appStore: fake, channel: .appStore, build: "26.10.0(3)")
            store.recordAccountTier(row.verdict, isPro: false, account: account)
            let server = Server()
            server.answer = row.answer
            wireActiveAccount(store, server: server)

            let message = await store.sendProofFromPausedRow()

            XCTAssertEqual(message, row.expected, row.name)
            XCTAssertEqual(!server.proofs.isEmpty, row.sends, row.name)
        }
    }

    /// The sentence is pinned: it must say that sync stays paused and that it will be retried.
    func test_notDeliveredCopy_saysSyncStaysPaused_andWillRetry() {
        XCTAssertEqual(SyncUnlockProofCopy.notDelivered, notDelivered)
    }

    // MARK: - What blocks a sign-in

    /// Only an account that is `pending` can be refused at sign-in. A `sync` or `pro` account is never blocked:
    /// a TestFlight tester's launch-style renewal is sent for them too, and a 409 or 422 on
    /// it says nothing about whether the account may sign in.
    func test_blocksSignIn_table() {
        let results: [(name: String, result: SyncUnlockProofResult?, blocksWhenPending: Bool)] = [
            ("nothing was sent, or it was not delivered", nil, false),
            ("a verdict: sync", .tier("sync"), false),
            ("a verdict: pro", .tier("pro"), false),
            ("a verdict: still pending", .tier("pending"), false),
            ("409 with a limit", .limitReached(limit: 3), true),
            ("EDGE: 409 without a limit", .limitReached(limit: nil), true),
            ("422 with a reason", .rejected(reason: "bad_signature"), true),
            ("EDGE: 422 without a reason", .rejected(reason: nil), true),
        ]
        for r in results {
            XCTAssertEqual(SyncUnlockProofResult.blocksSignIn(r.result, accountTier: "pending"), r.blocksWhenPending,
                           "pending: \(r.name)")
            for tier in ["sync", "pro", nil, "gold"] as [String?] {
                XCTAssertFalse(SyncUnlockProofResult.blocksSignIn(r.result, accountTier: tier),
                               "\(tier ?? "nil" ): \(r.name) never blocks an account that is not pending")
            }
        }
    }

    // MARK: - The courtesy revoke

    /// A revocation StoreKit reports while a YourPods profile is active sends the revoked transaction's JWS, once.
    /// The second report of the same revocation finds nothing saved, so `record(_:)` neither fires the hook
    /// nor sends.
    func test_aRevocation_whileAYourPodsProfileIsActive_sendsTheRevokedJWS_once() async {
        let store = makeStore(sessionTier: "sync")
        let server = Server()
        wireActiveAccount(store, server: server)
        // The held transaction and the revocation event carry different JWS strings (same purchase), so the
        // assertion below proves the EVENT's JWS is the one sent.
        let held = OwnedUnlock.syncUnlock(id: 100, originalID: 100)
        let revocation = OwnedUnlock.syncUnlock(id: 101, originalID: 100, revoked: true)
        XCTAssertNotEqual(held.jws, revocation.jws)
        appStore.state.withLock { $0.current = [held] }
        store.record(held)
        var hookCalls = 0
        store.onUnlockRevoked = { _ in hookCalls += 1 }
        let sent = expectation(description: "the revoke is sent")
        store.submitProofForActiveAccount = { proof, acct in
            let answer = try await server.submit(proof, for: acct)
            sent.fulfill()
            return answer
        }

        store.record(revocation)
        store.record(revocation)
        await fulfillment(of: [sent], timeout: 10)

        XCTAssertEqual(hookCalls, 1, "the second report is a no-op, so no second send was started")
        XCTAssertEqual(server.proofs, [.transaction(jws: revocation.jws)])
    }

    func test_theRevokesAnswer_isRecorded_andItsFailureIgnored() async {
        let store = makeStore(sessionTier: "sync")
        let server = Server()
        wireActiveAccount(store, server: server)
        let revoked = OwnedUnlock.syncUnlock(revoked: true)

        server.answer = .success(.tier("pending"))
        var result = await store.sendCourtesyRevoke(revoked)
        XCTAssertEqual(result, .tier("pending"))
        XCTAssertTrue(store.isAccountLocked(account), "the 200 is the only verdict, and this account lost its unlock")

        let lockedRecords = store.records
        server.answer = .failure(YourPodsProError.httpError(404))
        result = await store.sendCourtesyRevoke(revoked)
        XCTAssertNil(result, "the revoke is a courtesy: the device already re-locked")
        XCTAssertEqual(store.records, lockedRecords)
    }

    func test_aRevoke_isNotSent_whenThereIsNothingToSendItTo_orItIsNotTheSyncUnlock() async {
        let macUnlock = OwnedUnlock(productID: SyncUnlockPolicy.macUnlockProductID, environment: .production,
                                    transactionID: 9, originalTransactionID: 9, isRevoked: true, jws: "mac-jws")
        let cases: [(name: String, unlock: OwnedUnlock, active: String?, wired: Bool)] = [
            ("no active YourPods profile", .syncUnlock(revoked: true), nil, true),
            ("EDGE: the Mac Unlock is another product", macUnlock, account, true),
            ("EDGE: an unrevoked transaction", .syncUnlock(), account, true),
            ("nothing wired", .syncUnlock(revoked: true), account, false),
        ]
        for c in cases {
            let store = makeStore(sessionTier: "sync")
            let server = Server()
            if c.wired {
                store.activeAccount = { c.active }
                store.submitProofForActiveAccount = { proof, acct in try await server.submit(proof, for: acct) }
            }

            let result = await store.sendCourtesyRevoke(c.unlock)

            XCTAssertNil(result, c.name)
            XCTAssertTrue(server.proofs.isEmpty, c.name)
        }
    }

    // MARK: - The proofs StoreKit holds

    func test_currentSyncUnlockProof_table() async {
        let sync = OwnedUnlock.syncUnlock(id: 1, originalID: 1)
        let sandbox = OwnedUnlock.syncUnlock(environment: .sandbox, id: 2, originalID: 2)
        let mac = OwnedUnlock(productID: SyncUnlockPolicy.macUnlockProductID, environment: .production,
                              transactionID: 3, originalTransactionID: 3, isRevoked: false, jws: "mac-jws")
        let cases: [(name: String, held: [OwnedUnlock], expected: OwnedUnlock?)] = [
            ("nothing held", [], nil),
            ("a production Sync Unlock", [sync], sync),
            // The environment is the caller's concern (`sendProofIfNeeded` checks the channel), so a
            // sandbox unlock is still the proof StoreKit holds.
            ("a sandbox Sync Unlock", [sandbox], sandbox),
            ("EDGE: only the Mac Unlock", [mac], nil),
            ("the Mac Unlock beside the Sync Unlock", [mac, sync], sync),
        ]
        for c in cases {
            appStore.state.withLock { $0.current = c.held }
            let store = makeStore()
            let proof = await store.currentSyncUnlockProof()
            XCTAssertEqual(proof, c.expected, c.name)
            XCTAssertEqual(store.records, makeStore().records, "\(c.name): reading a proof records nothing")
        }
    }

    func test_currentAppTransactionProof_table() async {
        let cases: [(name: String, check: AppPurchaseCheck, expected: String?)] = [
            ("production, before the cutoff",
             .verified(environment: .production, originalPurchaseDate: before, jws: "app-jws"), "app-jws"),
            ("production, after the cutoff",
             .verified(environment: .production, originalPurchaseDate: after, jws: "app-jws"), nil),
            ("EDGE: production, exactly at the cutoff (the server needs strictly before C)",
             .verified(environment: .production, originalPurchaseDate: SyncUnlockPolicy.goFreeCutoff, jws: "app-jws"), nil),
            ("sandbox, before the cutoff (the server always refuses it)",
             .verified(environment: .sandbox, originalPurchaseDate: before, jws: "app-jws"), nil),
            ("xcode, before the cutoff",
             .verified(environment: .xcode, originalPurchaseDate: before, jws: "app-jws"), nil),
            ("unverified", .unverified, nil),
            ("the check failed", .failed("offline"), nil),
        ]
        for c in cases {
            appStore.state.withLock { $0.appPurchase = c.check }
            let store = makeStore()
            let jws = await store.currentAppTransactionProof()
            XCTAssertEqual(jws, c.expected, c.name)
            XCTAssertEqual(store.records, makeStore().records, "\(c.name): reading a proof records nothing")
        }
    }

    // MARK: - Wiring (YourPodsApp.init and the views cannot run in a unit test)

    private func source(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/\(relativePath)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func offset(of needle: String, in source: String, from start: String.Index? = nil,
                        file: StaticString = #filePath, line: UInt = #line) throws -> String.Index {
        let range = start.map { source.range(of: needle, range: $0..<source.endIndex) } ?? source.range(of: needle)
        return try XCTUnwrap(range?.lowerBound, "missing: \(needle)", file: file, line: line)
    }

    func test_theApp_wiresTheOneSubmitClosure_forTheActiveYourPodsProfile() throws {
        let app = try source("YourPodsApp.swift")
        let wire = try offset(of: "entitlements.submitProofForActiveAccount = ", in: app)
        let gate = try offset(of: "podcast.syncAdmission = entitlements", in: app)
        XCTAssertLessThan(wire, gate, "wired with the other store closures, before the gate is assigned")
        let body = String(app[wire...].prefix(1300))
        XCTAssertTrue(body.contains("proof, account in"), "the closure is told which account the send is for")
        XCTAssertTrue(body.contains("EntitlementStore.proofProfile(active: settings.activeProfile, for: account)"),
                      "only a YourPods profile for that account has a proof route; a switched profile gets nothing")
        XCTAssertTrue(body.contains("SyncClientFactory.makeClient(for: active)"))
        XCTAssertTrue(body.contains("submitSyncUnlockProof("))
    }

    func test_launch_sendsTheProof_afterTheSessionVerdict() throws {
        let app = try source("YourPodsApp.swift")
        let refresh = try offset(of: "private func refreshProEntitlementOnLaunch() async {", in: app)
        let apply = try offset(of: "subscriptionManager.applyServerSession(session)", in: app, from: refresh)
        let send = try offset(of: "entitlementStore.sendProofIfNeeded(", in: app, from: refresh)
        XCTAssertLessThan(apply, send, "the proof is sent after the session tier is recorded")
        let identify = try offset(of: "subscriptionManager.identify(", in: app, from: refresh)
        XCTAssertLessThan(identify, send, "RevenueCat is identified first, so a slow proof request cannot delay it")
        let sendLine = String(app[send...].prefix(400))
        XCTAssertTrue(sendLine.contains("session.accountTier"))
        XCTAssertTrue(sendLine.contains("submitSyncUnlockProof("))
    }

    /// The one sign-in: the verdict, then the proof, then the refusal policy, then RevenueCat, and no profile
    /// is created inside it. Profiles are made only by `connectAccount`, after the flow has the answer.
    func test_theSignInConnector_sendsTheProof_beforeAnyProfileIsCreated() throws {
        let text = try source("Services/Sync/SyncSetupConnector.swift")
        let start = try offset(of: "func signIn(_ intent: AccountIntent", in: text)
        let end = try offset(of: "func sendHeldProof(", in: text, from: start)
        let body = text[start..<end]
        let apply = try offset(of: "subscriptions.applyServerSession(session)", in: text, from: start)
        let send = try offset(of: "entitlements.sendProofIfNeeded(", in: text, from: start)
        let policy = try offset(of: "SyncUnlockProofResult.blocksSignIn(proof, accountTier: session.accountTier)", in: text, from: start)
        let identify = try offset(of: "subscriptions.identify(", in: text, from: start)
        XCTAssertLessThan(apply, send)
        XCTAssertLessThan(send, policy)
        XCTAssertLessThan(policy, identify, "a refused proof stops before RevenueCat is identified")
        XCTAssertLessThan(identify, end)
        XCTAssertFalse(body.contains("ServerProfile("), "sign-in creates no profile")
        XCTAssertTrue(body.contains("SyncUnlockProofCopy.message(for:"), "one shared refusal copy")
    }

    /// A proof the server refused is logged where it is returned (the line or two above), in the sign-in and for the held
    /// account alike.
    func test_theConnector_logsEveryRefusedProof() throws {
        let text = try source("Services/Sync/SyncSetupConnector.swift")
        var searchFrom = text.startIndex
        var refusals = 0
        while let found = text.range(of: "return .refused(message)", range: searchFrom..<text.endIndex) {
            // The last element is the return line's own indentation; the two before it are the lines above.
            let linesAbove = text[..<found.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).dropLast().suffix(2)
            XCTAssertTrue(linesAbove.contains { $0.contains("Self.logger") },
                          "a refusal is logged in the two lines above it: \(linesAbove)")
            refusals += 1
            searchFrom = found.upperBound
        }
        XCTAssertEqual(refusals, 2, "the sign-in's refusal and the held account's")
    }

    /// `buyPro` and `sendHeldProof` await while the listener can walk away. What they write back to `held` afterwards is
    /// written only if `held` is still the account they were asked about (RevenueCat refuses a stale purchase on its own,
    /// so the purchase path has no behavioural test that can reach this guard).
    func test_theConnector_rechecksTheHeldAccount_afterTheAwaitsThatWriteBack() throws {
        let text = try source("Services/Sync/SyncSetupConnector.swift")
        let buy = try offset(of: "func buyPro(_ account: AccountSession)", in: text)
        let buyEnd = try offset(of: "func connectAccount(", in: text, from: buy)
        let purchase = try offset(of: "subscriptions.purchasePro()", in: text, from: buy)
        let buyRecheck = try offset(of: "held?.session.id == account.id", in: text, from: purchase)
        let record = try offset(of: "entitlements.recordPurchasedPro(", in: text, from: purchase)
        let boughtWrite = try offset(of: "held?.boughtPro = true", in: text, from: purchase)
        XCTAssertLessThan(buyRecheck, record, "the purchase window is opened only for an account still held")
        XCTAssertLessThan(buyRecheck, boughtWrite)
        XCTAssertLessThan(boughtWrite, buyEnd)

        let send = try offset(of: "func sendHeldProof(_ account: AccountSession)", in: text)
        let sendEnd = try offset(of: "func buyPro(", in: text, from: send)
        let submit = try offset(of: "entitlements.sendProofIfNeeded(", in: text, from: send)
        let sendRecheck = try offset(of: "held?.session.id == account.id", in: text, from: submit)
        let write = try offset(of: "held?.session = updated", in: text, from: submit)
        XCTAssertLessThan(sendRecheck, write)
        XCTAssertLessThan(write, sendEnd)
    }

    func test_thePausedRow_sendsTheProof_whenTheSheetReportsUnlocked() throws {
        let row = try source("Views/SyncUnlock/SyncAccessStatusRow.swift")
        let sheet = try offset(of: ".syncUnlockSheet(", in: row)
        XCTAssertTrue(String(row[sheet...].prefix(700)).contains("Task { await sendProof() }"),
                      "the row's onUnlocked must send the proof")
        let send = try offset(of: "private func sendProof() async", in: row)
        XCTAssertTrue(String(row[send...]).contains("entitlements.sendProofFromPausedRow()"),
                      "one send, which also tells the listener why the account is still paused")
        let button = try offset(of: "Button(\"Unlock Sync\")", in: row)
        XCTAssertTrue(String(row[button...].prefix(700)).contains("case .sendHeldProof: Task { await sendProof() }"),
                      "a device that already holds the unlock sends the proof directly, with no sheet to flash and dismiss")
    }

    /// The message appears under a button the user just finished with; VoiceOver is told, as `ClipPlaybackBanner` does.
    func test_thePausedRow_announcesTheProofMessage_toVoiceOver() throws {
        let row = try source("Views/SyncUnlock/SyncAccessStatusRow.swift")
        let change = try offset(of: ".onChange(of: proofMessage", in: row)
        XCTAssertTrue(String(row[change...].prefix(300)).contains("AccessibilityNotification.Announcement("),
                      "a new proof message must be announced, not only shown")
    }
}
