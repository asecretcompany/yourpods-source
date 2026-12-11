import XCTest
@testable import YourPods

/// The sync-setup flow: every step, every way out, and where the unlock sheet sits.
@MainActor
final class SyncSetupFlowTests: XCTestCase {
    private var services: FakeSyncSetupServices!

    override func setUp() async throws {
        try await super.setUp()
        services = FakeSyncSetupServices()
    }

    override func tearDown() async throws {
        services = nil
        try await super.tearDown()
    }

    private func flow(_ entry: SyncSetupEntry = .onboarding, startAt: SyncSetupStep = .choose) -> SyncSetupFlow {
        SyncSetupFlow(entry: entry, services: services, startAt: startAt)
    }

    private static let form = ServerForm(kind: .gpodder, profileName: "Home", serverURL: " https://nc.example.com ",
                                         username: " me ", password: "pw", deviceID: "", authMethod: .manual)

    func test_vaultCompletionWaitsForPublication_andFailedDeliveryCanRetry() async throws {
        struct Refused: Error {}
        for entry in [SyncSetupEntry.onboarding, .addAccount(offersLocal: true, hasYourPodsProfile: false)] {
            for outcome in ["success", "refusal", "cancelled"] {
                let fixture = try DiscoveryProfileFixture()
                defer { fixture.remove() }
                let created = ServerProfile(id: "setup-completion-\(UUID().uuidString)", name: "New Vault")
                defer { fixture.manager.clearProfileData(profileId: created.id) }
                let original = try XCTUnwrap(fixture.defaults.data(forKey: "serverProfiles"))
                let lease = try XCTUnwrap(fixture.manager.captureDiscoveryLease())
                let gate = DownloadTestGate()
                let oldEntered = expectation(description: "old entered discovery commit")
                let old = Task {
                    try await fixture.manager.discoveryCoordinator.withCommit(lease) {
                        oldEntered.fulfill()
                        await gate.wait()
                        try Task.checkCancellation()
                    }
                }
                await fulfillment(of: [oldEntered], timeout: 2)
                let requested = expectation(description: "completion reached real publication")
                fixture.manager.discoveryCoordinator.publicationRequested = { _ in requested.fulfill() }
                var attempts = 0
                var acknowledgements = 0
                var refuse = outcome != "success"
                let view = SyncSetupView(entry: entry, onCreateVault: {
                    attempts += 1
                    let encoded = try JSONEncoder().encode([fixture.a, fixture.b, created])
                    try await fixture.manager.withDiscoveryBindingPublication(profile: created,
                        activeProfileID: created.id, client: nil) {
                        if refuse {
                            if outcome == "cancelled" { throw CancellationError() }
                            throw Refused()
                        }
                        fixture.defaults.set(encoded, forKey: "serverProfiles")
                        fixture.settings.activeProfileId = created.id
                        fixture.manager.switchActiveProfile(to: created.id)
                        fixture.manager.setSyncClient(nil, deviceId: created.deviceId)
                    }
                }, onFinish: { _ in acknowledgements += 1 })
                let setup = flow(entry)
                setup.chooseLocal()
                let completion = Task { await setup.reportFinish(using: view.complete) }
                let reached = await XCTWaiter.fulfillment(of: [requested], timeout: 2)
                XCTAssertEqual(reached, .completed, outcome)
                XCTAssertEqual(attempts, 1, "the actual view completion must create the selected Vault")
                XCTAssertEqual(acknowledgements, 0, "dismissal/advancement precedes no local receipt")
                XCTAssertTrue(setup.isWorking, "pending completion disables duplicate choices")
                XCTAssertEqual(fixture.defaults.data(forKey: "serverProfiles"), original)
                await setup.reportFinish(using: view.complete)
                XCTAssertEqual(attempts, 1, "duplicate delivery cannot enter another creation")
                await gate.open()
                _ = await old.result
                await completion.value
                fixture.manager.discoveryCoordinator.publicationRequested = nil
                if outcome != "success" {
                    XCTAssertEqual(acknowledgements, 0)
                    XCTAssertNil(setup.finish, "failed one-shot completion must permit the same choice again")
                    XCTAssertNotNil(setup.errorMessage, "existing presentation channel must expose failure")
                    XCTAssertEqual(fixture.defaults.data(forKey: "serverProfiles"), original)
                    XCTAssertEqual(fixture.settings.activeProfileId, fixture.a.id)
                    refuse = false
                    setup.chooseLocal()
                    XCTAssertEqual(setup.finish, .vault)
                    await setup.reportFinish(using: view.complete)
                    XCTAssertEqual(attempts, 2)
                }
                XCTAssertFalse(setup.isWorking)
                XCTAssertEqual(acknowledgements, 1)
                XCTAssertEqual(fixture.settings.activeProfileId, created.id)
                XCTAssertTrue(ServerProfile.loadSaved(from: fixture.defaults).contains(created))
                await setup.reportFinish(using: view.complete)
                XCTAssertEqual(acknowledgements, 1, "a successful completion is reported once")
            }
        }
    }

    // MARK: - What each entry offers

    func test_entries_table() {
        let cases: [(entry: SyncSetupEntry, local: Bool, yourPodsAdded: Bool, asks: Bool, target: ConnectTarget)] = [
            (.onboarding, true, false, false, .newProfile),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), true, false, false, .newProfile),
            (.addAccount(offersLocal: false, hasYourPodsProfile: true), false, true, false, .newProfile),
            (.connectVault(profileID: "v", podcastCount: 0), false, false, false, .promote(vaultProfileID: "v")),
            (.connectVault(profileID: "v", podcastCount: 42), false, false, true, .promote(vaultProfileID: "v")),
            (.connectVault(profileID: "v", podcastCount: 42, hasYourPodsProfile: false), false, false, true, .promote(vaultProfileID: "v")),
            (.connectVault(profileID: "v", podcastCount: 0, hasYourPodsProfile: true), false, true, false, .promote(vaultProfileID: "v")),
        ]
        for c in cases {
            let f = flow(c.entry)
            XCTAssertEqual(f.offersLocal, c.local, "\(c.entry)")
            XCTAssertEqual(f.yourPodsAlreadyAdded, c.yourPodsAdded, "\(c.entry)")
            XCTAssertEqual(f.asksWhereTheLibraryGoes, c.asks, "\(c.entry)")
            XCTAssertEqual(f.target, c.target, "\(c.entry)")
        }
    }

    /// After Keep It Separate the Vault library stays in Vault and the new profile starts empty, so "Your library is syncing"
    /// would be false. Connect to Sync confirms by where the library went.
    func test_theConnectedConfirmation_followsWhereTheLibraryWent() {
        XCTAssertEqual(SyncSetupCopy.connected(placement: .merge), SyncSetupCopy.connected)
        XCTAssertNotEqual(SyncSetupCopy.connected(placement: .separate), SyncSetupCopy.connected,
                          "the Vault library did not go anywhere")
        XCTAssertEqual(SyncSetupCopy.connected(placement: .separate), SyncSetupCopy.connectedSeparate)
    }

    func test_keepItSeparate_endsConnected_withThePlacementTheViewReports() async {
        services.signInResult = .ready(.fixture(tier: "sync"))
        let f = flow(.connectVault(profileID: "v", podcastCount: 3))
        f.placement = .separate
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.finish, .connected)
        XCTAssertEqual(f.placement, .separate, "what the view hands the presenter")
        XCTAssertEqual(f.target, .newProfile)
    }

    func test_keepItSeparate_targetsANewProfile() {
        let f = flow(.connectVault(profileID: "v", podcastCount: 42))
        f.placement = .separate
        XCTAssertEqual(f.target, .newProfile)
    }

    // MARK: - Screen 2

    func test_chooseLocal_table() {
        let cases: [(entry: SyncSetupEntry, finish: SyncSetupFinish?)] = [
            (.onboarding, .vault),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), .vault),
            (.addAccount(offersLocal: false, hasYourPodsProfile: false), nil), // EDGE: a Vault profile already exists
            (.connectVault(profileID: "v", podcastCount: 3), nil),            // EDGE: Connect to Sync has no local choice
        ]
        for c in cases {
            let f = flow(c.entry)
            f.chooseLocal()
            XCTAssertEqual(f.finish, c.finish, "\(c.entry)")
        }
        XCTAssertEqual(services.calls, [], "choosing local contacts nothing")
    }

    /// One YourPods profile per device, whichever way in: Firebase holds one session at a time, so signing in as a second
    /// account would replace the saved profile's.
    func test_chooseYourPods_isRefused_table() {
        let cases: [(entry: SyncSetupEntry, refused: Bool)] = [
            (.addAccount(offersLocal: false, hasYourPodsProfile: true), true),
            (.connectVault(profileID: "v", podcastCount: 3, hasYourPodsProfile: true), true),
            (.connectVault(profileID: "v", podcastCount: 0, hasYourPodsProfile: true), true),
            (.addAccount(offersLocal: false, hasYourPodsProfile: false), false),
            (.connectVault(profileID: "v", podcastCount: 3, hasYourPodsProfile: false), false),
            (.onboarding, false),
        ]
        for c in cases {
            let f = flow(c.entry)
            let first = f.step
            f.chooseYourPods()
            XCTAssertEqual(f.step, c.refused ? first : .yourPods(nil), "\(c.entry)")
        }
    }

    // MARK: - Screen 2 and 2b (keep it here, or sync; then which sync)

    /// An entry with no "keep it here" choice has nothing to ask on screen 2, so it opens on the sync choice.
    func test_firstScreen_table() {
        let cases: [(entry: SyncSetupEntry, first: SyncSetupStep)] = [
            (.onboarding, .choose),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), .choose),
            (.addAccount(offersLocal: false, hasYourPodsProfile: false), .chooseSync),
            (.addAccount(offersLocal: false, hasYourPodsProfile: true), .chooseSync),
            (.connectVault(profileID: "v", podcastCount: 3), .chooseSync),
        ]
        for c in cases {
            XCTAssertEqual(flow(c.entry).step, c.first, "\(c.entry)")
        }
        XCTAssertEqual(flow(.connectVault(profileID: "v", podcastCount: 3), startAt: .yourPods(nil)).step, .yourPods(nil),
                       "EDGE: an explicit start other than screen 2 is kept")
    }

    func test_chooseSync_opensTheSyncChoice_andContactsNothing() {
        let f = flow()
        f.chooseSync()
        XCTAssertEqual(f.step, .chooseSync)
        XCTAssertEqual(services.calls, [])
    }

    /// Back shows where there is somewhere to go: onboarding's screen 2 goes back to the welcome page, and a sheet's
    /// first screen has only Not Now.
    func test_canGoBack_table() {
        let cases: [(entry: SyncSetupEntry, step: SyncSetupStep, back: Bool)] = [
            (.onboarding, .choose, true),
            (.onboarding, .chooseSync, true),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), .choose, false),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), .chooseSync, true),
            (.addAccount(offersLocal: false, hasYourPodsProfile: false), .chooseSync, false),
            (.connectVault(profileID: "v", podcastCount: 3), .chooseSync, false),
            (.connectVault(profileID: "v", podcastCount: 3), .ownServer, true),
            (.onboarding, .yourPods(nil), true),
        ]
        for c in cases {
            XCTAssertEqual(flow(c.entry, startAt: c.step).canGoBack, c.back, "\(c.entry) \(c.step)")
        }
    }

    func test_back_fromTheSyncChoice_table() async {
        let cases: [(entry: SyncSetupEntry, expectedStep: SyncSetupStep, finish: SyncSetupFinish?)] = [
            (.onboarding, .choose, nil),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), .choose, nil),
            (.addAccount(offersLocal: false, hasYourPodsProfile: false), .chooseSync, .cancelled),
            (.connectVault(profileID: "v", podcastCount: 3), .chooseSync, .cancelled),
        ]
        for c in cases {
            let f = flow(c.entry, startAt: .chooseSync)
            await f.back()
            XCTAssertEqual(f.step, c.expectedStep, "\(c.entry)")
            XCTAssertEqual(f.finish, c.finish, "\(c.entry)")
        }
    }

    // MARK: - Own server: the unlock sheet after the row is picked

    func test_pickServer_whenUnlocked_opensTheForm_withNoSheet() {
        services.syncUnlocked = true
        let f = flow()
        f.chooseOwnServer()
        f.pickServer(.nextcloud)
        XCTAssertEqual(f.step, .serverForm(.nextcloud))
        XCTAssertFalse(f.isUnlockPresented)
    }

    func test_pickServer_whenLocked_opensTheSheet_andTheFormFollowsAnUnlock() async {
        let f = flow()
        f.chooseOwnServer()
        f.pickServer(.gpodderNet)
        XCTAssertEqual(f.step, .ownServer, "nothing moves until the sheet reports an unlock")
        XCTAssertTrue(f.isUnlockPresented)
        XCTAssertEqual(f.pendingUnlock, .serverForm(.gpodderNet))
        services.syncUnlocked = true
        await f.unlockSucceeded()
        XCTAssertEqual(f.step, .serverForm(.gpodderNet))
        XCTAssertNil(f.pendingUnlock)
    }

    /// Not Now on the sheet: the sheet's binding goes false and the sheet never calls `unlockSucceeded`.
    func test_unlockSheetClosed_changesNothing() async {
        let f = flow()
        f.chooseOwnServer()
        f.pickServer(.gpodder)
        f.isUnlockPresented = false
        XCTAssertEqual(f.step, .ownServer)
        XCTAssertEqual(services.calls, [])
        await f.back()
        XCTAssertNil(f.pendingUnlock, "leaving the screen forgets what the sheet was for")
        await f.unlockSucceeded()
        XCTAssertEqual(f.step, .chooseSync, "EDGE: a late unlock with nothing pending moves nothing")
    }

    /// From Connect to Sync: Not Now on the sheet saves nothing, the screen
    /// underneath stays, and the flow still holds what it was set to (the library placement; the form's text
    /// lives in the view and is untouched because the step never moves).
    func test_unlockSheetClosed_onConnectVault_ownServerPath_changesNothing() async {
        for placement in [LibraryPlacement.merge, .separate] {
            services = FakeSyncSetupServices()
            let f = flow(.connectVault(profileID: "v", podcastCount: 42))
            f.placement = placement
            f.chooseOwnServer()
            let targetBefore = f.target
            f.pickServer(.nextcloud)
            XCTAssertTrue(f.isUnlockPresented, "\(placement)")
            f.isUnlockPresented = false             // Not Now
            XCTAssertEqual(f.step, .ownServer, "\(placement)")
            XCTAssertNil(f.finish, "\(placement)")
            XCTAssertNil(f.errorMessage, "\(placement)")
            XCTAssertEqual(f.placement, placement, "\(placement)")
            XCTAssertEqual(f.target, targetBefore, "\(placement)")
            XCTAssertEqual(services.calls, [], "nothing saved, nothing contacted (\(placement))")
        }
    }

    func test_unlockSheetClosed_onConnectVault_startWithSync_changesNothing() async {
        for placement in [LibraryPlacement.merge, .separate] {
            services = FakeSyncSetupServices()
            let f = flow(.connectVault(profileID: "v", podcastCount: 42))
            f.placement = placement
            f.chooseYourPods()
            let targetBefore = f.target
            await f.startWithSync()
            XCTAssertTrue(f.isUnlockPresented, "\(placement)")
            f.isUnlockPresented = false             // Not Now
            XCTAssertEqual(f.step, .yourPods(nil), "\(placement)")
            XCTAssertNil(f.finish, "\(placement)")
            XCTAssertNil(f.errorMessage, "\(placement)")
            XCTAssertNil(f.heldAccount, "\(placement)")
            XCTAssertEqual(f.placement, placement, "\(placement)")
            XCTAssertEqual(f.target, targetBefore, "\(placement)")
            XCTAssertEqual(services.calls, [], "nothing saved, nothing contacted (\(placement))")
        }
    }

    // MARK: - The YourPods card

    func test_startWithSync_whenLocked_opensTheSheet_thenTheCreateForm() async {
        let f = flow()
        f.chooseYourPods()
        await f.startWithSync()
        XCTAssertEqual(f.step, .yourPods(nil))
        XCTAssertTrue(f.isUnlockPresented)
        services.syncUnlocked = true
        await f.unlockSucceeded()
        XCTAssertEqual(f.step, .account(.createForSync))
    }

    func test_startWithSync_whenUnlocked_goesStraightToTheCreateForm() async {
        services.syncUnlocked = true
        let f = flow()
        f.chooseYourPods()
        await f.startWithSync()
        XCTAssertEqual(f.step, .account(.createForSync))
        XCTAssertFalse(f.isUnlockPresented)
    }

    func test_startPro_neverOpensTheUnlockSheet() async {
        let f = flow()
        f.chooseYourPods()
        await f.startPro()
        XCTAssertEqual(f.step, .account(.createForPro))
        XCTAssertFalse(f.isUnlockPresented, "Pro includes the Sync Unlock")
    }

    // MARK: - Accounts

    func test_signIn_unlockedAccount_inOnboarding_connects_thenOffersPro() async {
        services.signInResult = .ready(.fixture(tier: "sync"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.step, .proOffer)
        f.proOfferClosed()
        XCTAssertEqual(f.finish, .connected)
    }

    func test_signIn_proAccount_orOutsideOnboarding_finishesWithNoOffer() async {
        let cases: [(entry: SyncSetupEntry, session: AccountSession)] = [
            (.onboarding, .fixture(tier: "pro", isPro: true)),
            (.addAccount(offersLocal: false, hasYourPodsProfile: false), .fixture(tier: "sync")),
        ]
        for c in cases {
            services = FakeSyncSetupServices()
            services.signInResult = .ready(c.session)
            let f = flow(c.entry)
            f.chooseYourPods()
            f.signIn()
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertEqual(f.finish, .connected, "\(c.entry)")
        }
    }

    func test_signIn_pendingWithNoProof_returnsToTheCard_andSavesNothing() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
        XCTAssertEqual(f.heldAccount, held)
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)"], "no profile, no purchase, no paywall first")
        XCTAssertFalse(f.isUnlockPresented)
    }

    func test_aHeldAccount_StartWithSync_sendsTheProof_neverASecondAccount() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        services.heldProofResult = .ready(held.with(tier: "sync", isPro: false))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        await f.startWithSync()                      // locked: the sheet
        XCTAssertTrue(f.isUnlockPresented)
        services.syncUnlocked = true
        await f.unlockSucceeded()
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "sendHeldProof(me@example.com)",
                                        "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.finish, .connected)
        XCTAssertNil(f.heldAccount)
    }

    func test_aHeldAccount_whoseProofStillDoesNotUnlock_staysOnTheCard() async {
        let held = AccountSession.fixture(tier: "pending")
        services.syncUnlocked = true
        services.signInResult = .needsUnlockOrPro(held)
        services.heldProofResult = .needsUnlockOrPro(held)
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        await f.startWithSync()
        XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
        XCTAssertNil(f.finish)
    }

    func test_aHeldAccount_Pro_buysWithoutASecondForm() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        services.proResult = .purchased(held.with(tier: "pro", isPro: true))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        await f.startPro()
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "buyPro(me@example.com)",
                                        "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.finish, .connected)
    }

    func test_createForPro_buysAfterTheAccount_andACancelReturnsToTheCard() async {
        let created = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(created)
        services.proResult = .cancelled
        let f = flow()
        f.chooseYourPods()
        await f.startPro()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(createForPro, me@example.com)", "buyPro(me@example.com)"])
        XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
        XCTAssertEqual(f.heldAccount, created, "Start with Sync can still use this account")
    }

    func test_createForPro_onAnAlreadyProAccount_connectsWithoutBuying() async {
        services.signInResult = .ready(.fixture(tier: "pro", isPro: true))
        let f = flow()
        f.chooseYourPods()
        await f.startPro()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(createForPro, me@example.com)", "connectAccount(me@example.com, newProfile)"])
    }

    func test_refusedOrFailedSignIn_staysOnTheForm_withTheMessage() async {
        for outcome in [AccountSignInOutcome.refused("We couldn't verify your purchase. Try again later."),
                        .failed("The password is invalid.")] {
            services = FakeSyncSetupServices()
            services.syncUnlocked = true
            services.signInResult = outcome
            let f = flow()
            f.chooseYourPods()
            await f.startWithSync()
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertEqual(f.step, .account(.createForSync))
            XCTAssertNotNil(f.errorMessage)
            XCTAssertNil(f.heldAccount)
            XCTAssertEqual(services.calls.count, 1, "nothing after a refusal")
        }
    }

    func test_aFailedSignIn_fromTheCard_forgetsTheHeldAccount() async {
        services.signInResult = .needsUnlockOrPro(.fixture(tier: "pending"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertNotNil(f.heldAccount)
        f.signIn()
        services.signInResult = .failed("The password is invalid.")
        await f.submitAccount(email: "other@example.com", password: "bad")
        XCTAssertNil(f.heldAccount, "the connector let go of it when the new sign-in started")
        await f.back()
        services.syncUnlocked = true
        await f.startWithSync()
        XCTAssertEqual(f.step, .account(.createForSync), "a fresh account, not a proof for an account nobody holds")
    }

    // MARK: - Servers

    func test_submitServer_connects_andFinishes() async {
        services.syncUnlocked = true
        let f = flow(.connectVault(profileID: "v", podcastCount: 3))
        f.chooseOwnServer()
        f.pickServer(.gpodder)
        await f.submitServer(Self.form)
        XCTAssertEqual(services.calls, ["connectServer(gpodder, promote(vaultProfileID: \"v\"))"])
        XCTAssertEqual(f.finish, .connected)
    }

    func test_submitServer_failure_staysOnTheForm_withTheMessage() async {
        services.syncUnlocked = true
        services.serverError = ScriptedSetupError("The server could not be found.")
        let f = flow()
        f.chooseOwnServer()
        f.pickServer(.gpodder)
        await f.submitServer(Self.form)
        XCTAssertEqual(f.step, .serverForm(.gpodder))
        XCTAssertEqual(f.errorMessage, "The server could not be found.")
        XCTAssertNil(f.finish)
    }

    func test_EDGE_submitServer_afterALockMidFlow_reopensTheSheet_andContactsNothing() async {
        services.syncUnlocked = true
        let f = flow()
        f.chooseOwnServer()
        f.pickServer(.gpodder)
        services.syncUnlocked = false                // a refund arrived while the form was open
        await f.submitServer(Self.form)
        XCTAssertTrue(f.isUnlockPresented)
        XCTAssertEqual(services.calls, [])
        services.syncUnlocked = true
        await f.unlockSucceeded()
        XCTAssertEqual(f.step, .serverForm(.gpodder), "the form, and what was typed in it, stays")
    }

    // MARK: - Ways out

    func test_notNow_table() async {
        let cases: [(entry: SyncSetupEntry, finish: SyncSetupFinish)] = [
            (.onboarding, .vault),
            (.addAccount(offersLocal: true, hasYourPodsProfile: false), .cancelled),
            (.connectVault(profileID: "v", podcastCount: 3), .cancelled),
        ]
        for c in cases {
            let f = flow(c.entry)
            f.chooseOwnServer()
            await f.notNow()
            XCTAssertEqual(f.finish, c.finish, "\(c.entry)")
        }
    }

    func test_back_table() async {
        let cases: [(start: SyncSetupStep, expectedStep: SyncSetupStep, finish: SyncSetupFinish?)] = [
            (.choose, .choose, .cancelled),
            (.yourPods(nil), .chooseSync, nil),
            (.ownServer, .chooseSync, nil),
            (.serverForm(.nextcloud), .ownServer, nil),
            (.account(.signIn), .yourPods(nil), nil),
            (.proOffer, .proOffer, .connected),   // the account is already connected
        ]
        for c in cases {
            let f = flow(startAt: c.start)
            await f.back()
            XCTAssertEqual(f.step, c.expectedStep, "\(c.start)")
            XCTAssertEqual(f.finish, c.finish, "\(c.start)")
        }
    }

    func test_back_fromTheCard_dropsTheHeldAccount() async {
        services.signInResult = .needsUnlockOrPro(.fixture(tier: "pending"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        await f.back()
        XCTAssertNil(f.heldAccount)
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
    }

    func test_notNow_withAHeldAccount_signsItOut() async {
        services.signInResult = .needsUnlockOrPro(.fixture(tier: "pending"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        await f.notNow()
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
        XCTAssertEqual(f.finish, .vault)
    }

    /// The view's `onDisappear`: a swipe-down dismissal is neither Back nor Not Now, but a held account must not
    /// stay signed in behind it. It is not a finish.
    func test_discardHeldAccountIfAny_signsOutAndKeepsFinishNil() async {
        services.signInResult = .needsUnlockOrPro(.fixture(tier: "pending"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertNotNil(f.heldAccount)
        await f.discardHeldAccountIfAny()
        XCTAssertNil(f.heldAccount)
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
        XCTAssertNil(f.finish, "dropping the account does not end the flow")
    }

    func test_EDGE_discardHeldAccountIfAny_withNoHeldAccount_contactsNothing() async {
        let f = flow()
        f.chooseYourPods()
        await f.discardHeldAccountIfAny()
        XCTAssertEqual(services.calls, [])
        XCTAssertNil(f.finish)
    }

    // MARK: - Fix round 1: one call at a time, one finish

    /// A sign-in held mid-flight: Back and Not Now are ignored, so the flow cannot end behind the call's back.
    func test_notNowAndBack_whileASignInIsInFlight_changeNothing() async {
        let gate = SetupGate()
        services.signInGate = gate
        services.signInResult = .ready(.fixture(tier: "pro", isPro: true))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        let submit = Task { await f.submitAccount(email: "me@example.com", password: "pw") }
        await gate.waitUntilArrived()
        XCTAssertTrue(f.isWorking)
        await f.notNow()
        await f.back()
        XCTAssertNil(f.finish)
        XCTAssertEqual(f.step, .account(.signIn))
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))
        gate.release()
        await submit.value
        XCTAssertEqual(f.finish, .connected, "the call finished the flow, nothing overwrote it")
        XCTAssertFalse(f.isWorking)
    }

    /// The case where a drop would hurt: an account IS held while its proof is in flight.
    func test_notNowAndBack_whileAHeldProofIsInFlight_neverDropTheAccount() async {
        let held = AccountSession.fixture(tier: "pending")
        services.syncUnlocked = true
        services.signInResult = .needsUnlockOrPro(held)
        services.heldProofResult = .ready(held.with(tier: "sync", isPro: false))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        let gate = SetupGate()
        services.sendHeldProofGate = gate
        let start = Task { await f.startWithSync() }
        await gate.waitUntilArrived()
        await f.notNow()
        await f.back()
        XCTAssertNil(f.finish)
        XCTAssertEqual(f.heldAccount, held)
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))
        gate.release()
        await start.value
        XCTAssertEqual(f.finish, .connected)
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "sendHeldProof(me@example.com)",
                                        "connectAccount(me@example.com, newProfile)"])
    }

    func test_startPro_whileAPurchaseIsInFlight_buysOnce() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        services.proResult = .cancelled
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        let gate = SetupGate()
        services.buyProGate = gate
        let first = Task { await f.startPro() }
        await gate.waitUntilArrived()
        await f.startPro()                         // a second tap while the first purchase is open
        gate.release()
        await first.value
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("buyPro") }.count, 1)
    }

    func test_startWithSync_whileAProofIsInFlight_sendsItOnce() async {
        let held = AccountSession.fixture(tier: "pending")
        services.syncUnlocked = true
        services.signInResult = .needsUnlockOrPro(held)
        services.heldProofResult = .needsUnlockOrPro(held)
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        let gate = SetupGate()
        services.sendHeldProofGate = gate
        let first = Task { await f.startWithSync() }
        await gate.waitUntilArrived()
        await f.startWithSync()
        gate.release()
        await first.value
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("sendHeldProof") }.count, 1)
    }

    /// EDGE: `finish` is set once. Whatever asks second is ignored, through every public way to end.
    func test_EDGE_aSecondFinish_isIgnored() async {
        let f = flow()
        await f.notNow()                           // onboarding: Vault
        XCTAssertEqual(f.finish, .vault)
        f.proOfferClosed()
        XCTAssertEqual(f.finish, .vault)
        await f.back()                             // from screen 2 this would cancel
        XCTAssertEqual(f.finish, .vault)
        f.chooseLocal()
        XCTAssertEqual(f.finish, .vault)

        services = FakeSyncSetupServices()
        let g = flow(.addAccount(offersLocal: true, hasYourPodsProfile: false))
        g.chooseLocal()                            // Vault profile added
        XCTAssertEqual(g.finish, .vault)
        await g.notNow()                           // would be .cancelled
        XCTAssertEqual(g.finish, .vault)
    }

    // MARK: - Fix round 1: the Pro offer, and a retry after a failed connect

    func test_notNow_atTheProOffer_endsConnected_neverVault() async {
        let entries: [SyncSetupEntry] = [.onboarding, .addAccount(offersLocal: true, hasYourPodsProfile: false),
                                         .connectVault(profileID: "v", podcastCount: 3)]
        for entry in entries {
            services = FakeSyncSetupServices()
            let f = flow(entry, startAt: .proOffer)
            await f.notNow()
            XCTAssertEqual(f.finish, .connected, "\(entry): the account is already connected")
            XCTAssertEqual(services.calls, [], "\(entry)")
        }
    }

    func test_notNow_atTheProOffer_afterARealSignIn_endsConnected() async {
        services.signInResult = .ready(.fixture(tier: "sync"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .proOffer)
        await f.notNow()
        XCTAssertEqual(f.finish, .connected)
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))
    }

    func test_connectFailure_fromTheAccountForm_landsOnTheCard_andStartWithSyncRetries() async {
        let account = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(account)
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .yourPods(nil), "the card, where Start with Sync and Pro both retry")
        XCTAssertEqual(f.errorMessage, "The profile could not be saved.", "setting the step keeps the message")
        XCTAssertEqual(f.heldAccount, account)
        XCTAssertNil(f.finish)
        services.accountError = nil
        await f.startWithSync()
        XCTAssertNil(f.errorMessage, "the retry clears the old message")
        XCTAssertEqual(f.finish, .connected)
        XCTAssertNil(f.heldAccount)
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "connectAccount(me@example.com, newProfile)",
                                        "connectAccount(me@example.com, newProfile)"])
    }

    func test_aHeldProAccount_afterAFailedConnect_startPro_connectsWithoutBuying() async {
        let account = AccountSession.fixture(tier: "pro", isPro: true)
        services.signInResult = .ready(account)
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.heldAccount, account)
        services.accountError = nil
        await f.startPro()
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "connectAccount(me@example.com, newProfile)",
                                        "connectAccount(me@example.com, newProfile)"], "no buyPro for a Pro account")
        XCTAssertEqual(f.finish, .connected)
    }

    // MARK: - A build that sells Pro only to an account the server allows (TestFlight)

    /// The card offers Pro there too, because an allowed account can buy it. With no account yet,
    /// Pro opens the create step with Pro remembered; the account is asked about when it buys.
    func test_whenProIsSoldOnlyToAllowedAccounts_startPro_withNoAccount_opensTheCreateStep() async {
        services.proPurchaseAvailable = false
        let f = flow()
        f.chooseYourPods()
        await f.startPro()
        XCTAssertEqual(f.step, .account(.createForPro))
        XCTAssertEqual(f.plan, .pro)
        XCTAssertEqual(services.calls, [], "nothing is asked of the services before there is an account")
    }

    /// The server does not allow this account (`ProPurchaseOutcome.notSold`): the card says Pro can't be bought in this build,
    /// keeps the account for Start with Sync, and remembers no Pro plan. Whether Pro was chosen before or after the account.
    func test_whenTheServerDoesNotAllowTheAccount_theCardSaysProCannotBeBought() async {
        let message = String(localized: ProSheetCopy.notSoldInThisBuild)
        let cases: [(name: String, proFirst: Bool)] = [("account first", false), ("Pro first", true)]
        for c in cases {
            services = FakeSyncSetupServices()
            services.proPurchaseAvailable = false
            services.proResult = .notSold
            services.signInResult = .needsUnlockOrPro(.fixture(tier: "pending"))
            let f = flow()
            f.chooseYourPods()
            if c.proFirst {
                await f.startPro()
            } else {
                f.signIn()
            }
            await f.submitAccount(email: "me@example.com", password: "pw")
            if !c.proFirst { await f.startPro() }

            XCTAssertEqual(services.calls.last, "buyPro(me@example.com)", c.name)
            XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro), c.name)
            XCTAssertEqual(f.errorMessage, message, c.name)
            XCTAssertNil(f.plan, c.name)
            XCTAssertNotNil(f.heldAccount, c.name)
            XCTAssertNil(f.finish, c.name)
        }
    }

    /// Selling nothing must not strand an account that already has Pro: it still connects.
    func test_whenProCannotBeBought_aHeldProAccount_stillConnects() async {
        services.proPurchaseAvailable = false
        let account = AccountSession.fixture(tier: "pro", isPro: true)
        services.signInResult = .ready(account)
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        services.accountError = nil
        await f.startPro()
        XCTAssertEqual(f.finish, .connected)
    }

    /// After a sign-in in onboarding the Pro offer is skipped: it would be a sheet with nothing to buy.
    func test_whenProCannotBeBought_signIn_inOnboarding_finishesWithNoOffer() async {
        services.proPurchaseAvailable = false
        services.signInResult = .ready(.fixture(tier: "sync"))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.finish, .connected)
    }

    /// A failed purchase lands on the card with the message; the held account stays for a retry.
    func test_proPurchaseFailure_landsOnTheCard_withTheMessage() async {
        let cases: [(session: AccountSignInOutcome, connectFails: Bool, card: YourPodsCardNotice?)] = [
            (.needsUnlockOrPro(.fixture(tier: "pending")), false, .needsUnlockOrPro),
            (.ready(.fixture(tier: "sync")), true, nil),     // unlocked, but its connect failed first
        ]
        for c in cases {
            services = FakeSyncSetupServices()
            services.signInResult = c.session
            services.proResult = .failed("The purchase could not be completed.")
            if c.connectFails { services.accountError = ScriptedSetupError("The profile could not be saved.") }
            let f = flow()
            f.chooseYourPods()
            f.signIn()
            await f.submitAccount(email: "me@example.com", password: "pw")
            await f.startPro()
            XCTAssertEqual(f.step, .yourPods(c.card), "\(c.session)")
            XCTAssertEqual(f.errorMessage, "The purchase could not be completed.", "\(c.session)")
            XCTAssertNotNil(f.heldAccount, "\(c.session)")
            XCTAssertNil(f.finish, "\(c.session)")
        }
    }

    // MARK: - Ultra ("Getting to Ultra")

    /// Get Ultra with no account opens the create step with Ultra remembered. It does not ask whether this build sells Pro:
    /// TestFlight may sell Ultra to an allowlisted account.
    func test_startUltra_withoutAnAccount_opensTheCreateStep_withUltraRemembered() async {
        services.proPurchaseAvailable = false
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        XCTAssertEqual(f.step, .account(.createForUltra))
        XCTAssertEqual(f.plan, .ultra)
        XCTAssertFalse(f.isUnlockPresented, "Ultra includes the Sync Unlock")
        XCTAssertEqual(services.calls, [], "nothing is asked of the services before there is an account")
    }

    func test_startAtCreateForUltra_remembersUltra() {
        let cases: [(start: SyncSetupStep, plan: SetupPlan?)] = [
            (.account(.createForUltra), .ultra),
            (.account(.createForPro), .pro),
            (.account(.createForSync), nil),
            (.account(.signIn), nil),
            (.yourPods(nil), nil),
            (.choose, nil),
        ]
        for c in cases {
            XCTAssertEqual(flow(startAt: c.start).plan, c.plan, "\(c.start)")
        }
    }

    func test_createForUltra_buysUltra_thenConnects() async {
        let created = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(created)
        services.ultraRouteResult = .buy
        services.ultraResult = .purchased(created.with(tier: "pro", isPro: true))
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(createForUltra, me@example.com)", "ultraRoute(me@example.com)",
                                        "buyUltra(me@example.com)", "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.finish, .connected, "no Pro offer after Ultra")
        XCTAssertNil(f.heldAccount)
    }

    /// A purchase that went through but whose connect failed holds the upgraded account; the retry connects, never buys again.
    func test_ultraPurchased_butTheConnectFails_holdsTheUpgradedAccount_andTheRetryNeverBuysAgain() async {
        let created = AccountSession.fixture(tier: "pending")
        let upgraded = created.with(tier: "pro", isPro: true)
        services.signInResult = .needsUnlockOrPro(created)
        services.ultraRouteResult = .buy
        services.ultraResult = .purchased(upgraded)
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.heldAccount, upgraded)
        XCTAssertEqual(f.step, .yourPods(nil))
        XCTAssertEqual(f.errorMessage, "The profile could not be saved.")
        XCTAssertNil(f.plan)
        services.accountError = nil
        services.ultraRouteResult = .connect          // the server now shows the subscription
        await f.startUltra()
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("buyUltra") }.count, 1)
        XCTAssertEqual(services.calls.last, "connectAccount(me@example.com, newProfile)")
        XCTAssertEqual(f.finish, .connected)
    }

    /// "Already have an account? Sign in" from Ultra's account step keeps Ultra until the card shows.
    func test_signInFromTheAccountStep_keepsUltra() async {
        let account = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(account)
        services.ultraRouteResult = .unavailable(.notYet)
        let gate = SetupGate()
        services.signInGate = gate
        let f = flow(startAt: .account(.createForUltra))
        f.signIn()
        XCTAssertEqual(f.step, .account(.signIn))
        XCTAssertEqual(f.plan, .ultra)
        let submit = Task { await f.submitAccount(email: "me@example.com", password: "pw") }
        await gate.waitUntilArrived()
        XCTAssertEqual(f.plan, .ultra, "still Ultra while the sign-in is in flight")
        gate.release()
        await submit.value
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "ultraRoute(me@example.com)"])
        XCTAssertEqual(f.step, .yourPods(nil))
        XCTAssertEqual(f.ultraNotice, .notYet)
        XCTAssertNil(f.plan, "the card is where choices are explicit")
        XCTAssertEqual(f.heldAccount, account)
    }

    /// The same rule for Pro: signing in from Pro's account step buys Pro for the account, with no Pro offer.
    func test_signInFromTheProAccountStep_keepsPro() async {
        services.signInResult = .ready(.fixture(tier: "sync"))
        services.proResult = .cancelled
        let f = flow(startAt: .account(.createForPro))
        f.signIn()
        XCTAssertEqual(f.plan, .pro)
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "buyPro(me@example.com)"])
        XCTAssertEqual(f.step, .yourPods(nil))
        XCTAssertNil(f.plan)
    }

    func test_heldAccountWithUltra_connects_neverBuys() async {
        let account = AccountSession.fixture(tier: "pro", isPro: true)
        // Through the account step: signing in from Ultra's step connects with no Pro offer, even for an account without Pro
        // (a purchase RevenueCat already shows, before the session catches up, routes `.connect`).
        services.signInResult = .ready(.fixture(tier: "sync"))
        services.ultraRouteResult = .connect
        let f = flow(startAt: .account(.createForUltra))
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "ultraRoute(me@example.com)",
                                        "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.finish, .connected)

        // A held account on the card (its first connect failed): Ultra connects it.
        services = FakeSyncSetupServices()
        services.signInResult = .ready(account)
        services.ultraRouteResult = .connect
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        let g = flow()
        g.chooseYourPods()
        g.signIn()
        await g.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(g.heldAccount, account)
        services.accountError = nil
        await g.startUltra()
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "connectAccount(me@example.com, newProfile)",
                                        "ultraRoute(me@example.com)", "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(g.finish, .connected)
        XCTAssertNil(g.heldAccount)
    }

    /// Ultra cannot be had here. Nothing connects, the account stays held on the card, and Start with Sync
    /// still works for it. Entered from the account step and from the card with an account already held.
    func test_ultraUnavailable_keepsTheAccountHeld_andConnectsNothing() async {
        for fromTheCard in [false, true] {
            let held = AccountSession.fixture(tier: "pending")
            services = FakeSyncSetupServices()
            services.signInResult = .needsUnlockOrPro(held)
            services.heldProofResult = .ready(held.with(tier: "sync", isPro: false))
            services.ultraRouteResult = .unavailable(.notYet)
            let f = flow()
            f.chooseYourPods()
            let signIn: String
            if fromTheCard {
                f.signIn()
                await f.submitAccount(email: "me@example.com", password: "pw")
                XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
                await f.startUltra()
                signIn = "signIn(signIn, me@example.com)"
            } else {
                await f.startUltra()
                await f.submitAccount(email: "me@example.com", password: "pw")
                signIn = "signIn(createForUltra, me@example.com)"
            }
            let name = fromTheCard ? "from the card" : "from the account step"
            XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro), name)
            XCTAssertEqual(f.ultraNotice, .notYet, name)
            XCTAssertEqual(f.heldAccount, held, name)
            XCTAssertNil(f.plan, name)
            XCTAssertNil(f.finish, name)
            XCTAssertEqual(services.calls, [signIn, "ultraRoute(me@example.com)"], "\(name): nothing connects")

            services.syncUnlocked = true
            await f.startWithSync()
            XCTAssertEqual(services.calls, [signIn, "ultraRoute(me@example.com)", "sendHeldProof(me@example.com)",
                                            "connectAccount(me@example.com, newProfile)"], name)
            XCTAssertEqual(f.finish, .connected, name)
        }
    }

    /// Ask to Buy waits for approval on the card with the account held; Back drops it as today.
    func test_ultraAskToBuy_showsWaiting_andBackDropsTheAccount() async {
        let account = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(account)
        services.ultraRouteResult = .buy
        services.ultraResult = .pending
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(createForUltra, me@example.com)", "ultraRoute(me@example.com)",
                                        "buyUltra(me@example.com)"])
        XCTAssertEqual(f.step, .yourPods(nil))
        XCTAssertEqual(f.ultraNotice, .waitingForApproval)
        XCTAssertEqual(f.heldAccount, account)
        XCTAssertNil(f.errorMessage)
        XCTAssertNil(f.plan)
        XCTAssertNil(f.finish)
        await f.back()
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
        XCTAssertNil(f.heldAccount)
        XCTAssertNil(f.ultraNotice)
        XCTAssertEqual(f.step, .chooseSync)
    }

    /// While the held account's Ultra purchase waits for Ask to Buy, Pro is refused: a second request in the same subscription group
    /// must not start (the plan screen's `isUltraPurchasePending` rule). Nothing is remembered, the line stays, and Start with Sync
    /// still connects the account. Both ways the card comes to wait: this purchase asked, or one was already waiting for the account.
    func test_startPro_isRefused_whileAnUltraPurchaseWaitsForApproval() async {
        let cases: [(name: String, route: SetupUltraRoute)] = [
            ("this purchase asked", .buy),
            ("a purchase was already waiting", .unavailable(.waitingForApproval)),
        ]
        for c in cases {
            let held = AccountSession.fixture(tier: "pending")
            services = FakeSyncSetupServices()
            services.signInResult = .needsUnlockOrPro(held)
            services.heldProofResult = .ready(held.with(tier: "sync", isPro: false))
            services.ultraRouteResult = c.route
            services.ultraResult = .pending
            services.proResult = .purchased(held.with(tier: "pro", isPro: true))
            let f = flow()
            f.chooseYourPods()
            await f.startUltra()
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertEqual(f.ultraNotice, .waitingForApproval, "\(c.name): precondition")
            let before = services.calls

            await f.startPro()

            XCTAssertEqual(services.calls, before, "\(c.name): no Pro purchase while Ultra waits for approval")
            XCTAssertNil(f.plan, "\(c.name): a refused Pro is not remembered")
            XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro), c.name)
            XCTAssertEqual(f.heldAccount, held, c.name)
            XCTAssertEqual(f.ultraNotice, .waitingForApproval, c.name)
            XCTAssertNil(f.finish, c.name)

            services.syncUnlocked = true
            await f.startWithSync()
            XCTAssertEqual(Array(services.calls.dropFirst(before.count)),
                           ["sendHeldProof(me@example.com)", "connectAccount(me@example.com, newProfile)"], c.name)
            XCTAssertEqual(f.finish, .connected, c.name)
        }
    }

    /// A cancelled or failed purchase returns to the card with the account held, as Pro does. The earlier connect error is
    /// cleared when Ultra is chosen; a failure shows its own message.
    func test_ultraCancelled_and_failed_returnToTheCard_withTheAccountHeld() async {
        let cases: [(outcome: UltraSetupPurchaseOutcome, message: String?)] = [(.cancelled, nil), (.failed("x"), "x")]
        for c in cases {
            let account = AccountSession.fixture(tier: "sync")
            services = FakeSyncSetupServices()
            services.signInResult = .ready(account)
            services.accountError = ScriptedSetupError("The profile could not be saved.")
            services.ultraRouteResult = .buy
            services.ultraResult = c.outcome
            let f = flow()
            f.chooseYourPods()
            f.signIn()
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertNotNil(f.errorMessage)
            await f.startUltra()
            XCTAssertEqual(f.step, .yourPods(nil), "\(c.outcome)")
            XCTAssertEqual(f.errorMessage, c.message, "\(c.outcome)")
            XCTAssertEqual(f.heldAccount, account, "\(c.outcome)")
            XCTAssertNil(f.ultraNotice, "\(c.outcome)")
            XCTAssertNil(f.plan, "\(c.outcome)")
            XCTAssertNil(f.finish, "\(c.outcome)")
            XCTAssertEqual(services.calls.suffix(2), ["ultraRoute(me@example.com)", "buyUltra(me@example.com)"], "\(c.outcome)")
        }
    }

    func test_startUltra_isIgnored_whileWorking() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        services.ultraRouteResult = .buy
        services.ultraResult = .cancelled
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        let gate = SetupGate()
        services.buyUltraGate = gate
        // Waited through an expectation, so a flow that never reaches the purchase fails here instead of hanging the run.
        let arrived = expectation(description: "the Ultra purchase is in flight")
        Task { await gate.waitUntilArrived(); arrived.fulfill() }
        let first = Task { await f.startUltra() }
        await fulfillment(of: [arrived], timeout: 5)
        XCTAssertTrue(f.isWorking)
        await f.startUltra()                       // a second tap while the first purchase is open
        gate.release()
        await first.value
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("ultraRoute") }.count, 1)
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("buyUltra") }.count, 1)
        XCTAssertFalse(f.isWorking)
        XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
    }

    // MARK: - The Ultra yearly plan

    private static let planChoice = UltraPlanChoice(monthlyPrice: "$1.00",
                                                    yearly: UltraYearlyPrice(display: "$8.50", savingPercent: 29))

    /// While the yearly plan is offered, choosing Ultra buys nothing yet: the card holds the account and asks for the plan, with both
    /// prices. The pick buys that plan for the held account, then connects, and the question goes. Both orders a dialog can give: the
    /// pick with the question still up, and the dialog's own dismissal (which clears the question) running before the pick's action.
    func test_ultraWithTheYearlyPlanOffered_asksForThePlan_thenBuysThePick() async {
        let rows: [(plan: UltraPlan, dismissedFirst: Bool)] = [(.yearly, false), (.monthly, false), (.yearly, true), (.monthly, true)]
        for (plan, dismissedFirst) in rows {
            let account = AccountSession.fixture(tier: "sync")
            services = FakeSyncSetupServices()
            services.signInResult = .ready(account)
            services.ultraRouteResult = .choosePlan(Self.planChoice)
            services.ultraResult = .purchased(account.with(tier: "pro", isPro: true))
            let f = flow()
            f.chooseYourPods()
            await f.startUltra()
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertEqual(services.calls, ["signIn(createForUltra, me@example.com)", "ultraRoute(me@example.com)"],
                           "\(plan): nothing is bought before the pick")
            XCTAssertEqual(f.ultraPlanChoice, Self.planChoice, "\(plan)")
            XCTAssertEqual(f.step, .yourPods(nil), "\(plan)")
            XCTAssertEqual(f.heldAccount, account, "\(plan)")
            XCTAssertNil(f.finish, "\(plan)")

            if dismissedFirst { f.cancelUltraPlanChoice() }
            await f.buyUltra(plan: plan)

            let bought = plan == .yearly ? "buyUltra(me@example.com, yearly)" : "buyUltra(me@example.com)"
            XCTAssertEqual(Array(services.calls.suffix(2)), [bought, "connectAccount(me@example.com, newProfile)"],
                           "\(plan), dismissed first: \(dismissedFirst)")
            XCTAssertNil(f.ultraPlanChoice, "\(plan): the question goes")
            XCTAssertEqual(f.finish, .connected, "\(plan), dismissed first: \(dismissedFirst)")
        }
    }

    /// Cancel buys nothing: the account stays held on the card with Ultra, Start with Sync and Pro still there, and Get Ultra asks again.
    /// Back drops the account and the question with it.
    func test_cancellingThePlanChoice_buysNothing_andKeepsTheAccountHeld() async {
        let account = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(account)
        services.ultraRouteResult = .choosePlan(Self.planChoice)
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.ultraPlanChoice, Self.planChoice, "precondition")
        let before = services.calls

        f.cancelUltraPlanChoice()

        XCTAssertNil(f.ultraPlanChoice)
        XCTAssertEqual(services.calls, before, "Cancel buys nothing")
        XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
        XCTAssertEqual(f.heldAccount, account)
        XCTAssertNil(f.ultraNotice)
        XCTAssertNil(f.errorMessage)
        XCTAssertNil(f.finish)

        await f.startUltra()
        XCTAssertEqual(Array(services.calls.dropFirst(before.count)), ["ultraRoute(me@example.com)"], "Get Ultra asks again")
        XCTAssertEqual(f.ultraPlanChoice, Self.planChoice)

        await f.back()
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
        XCTAssertNil(f.heldAccount)
        XCTAssertNil(f.ultraPlanChoice, "the question belongs to the held account and goes with it")
    }

    /// EDGE: a pick with no account held (it was dropped) buys nothing.
    func test_EDGE_buyUltraWithAPlan_withNoAccountHeld_buysNothing() async {
        let f = flow()
        f.chooseYourPods()
        await f.buyUltra(plan: .yearly)
        XCTAssertEqual(services.calls, [])
        XCTAssertNil(f.finish)
    }

    /// A second pick while the first plan's purchase is open buys nothing: one purchase, the first pick's.
    func test_buyUltraWithAPlan_isIgnored_whileWorking() async {
        services.signInResult = .ready(.fixture(tier: "sync"))
        services.ultraRouteResult = .choosePlan(Self.planChoice)
        services.ultraResult = .cancelled
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.ultraPlanChoice, Self.planChoice, "precondition")
        let gate = SetupGate()
        services.buyUltraGate = gate
        // Waited through an expectation, so a flow that never reaches the purchase fails here instead of hanging the run.
        let arrived = expectation(description: "the yearly purchase is in flight")
        Task { await gate.waitUntilArrived(); arrived.fulfill() }
        let first = Task { await f.buyUltra(plan: .yearly) }
        await fulfillment(of: [arrived], timeout: 5)
        XCTAssertTrue(f.isWorking)
        await f.buyUltra(plan: .monthly)            // a second pick while the first purchase is open
        gate.release()
        await first.value
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("buyUltra") }, ["buyUltra(me@example.com, yearly)"])
        XCTAssertFalse(f.isWorking)
        XCTAssertEqual(f.step, .yourPods(nil))
    }

    func test_startPro_afterABackToTheCard_isPro_notUltra() async {
        services.signInResult = .ready(.fixture(tier: "sync"))
        services.proResult = .cancelled
        let f = flow(startAt: .account(.createForUltra))
        await f.back()
        XCTAssertEqual(f.step, .yourPods(nil))
        XCTAssertNil(f.plan)
        await f.startPro()
        XCTAssertEqual(f.step, .account(.createForPro))
        XCTAssertEqual(f.plan, .pro)
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls, ["signIn(createForPro, me@example.com)", "buyPro(me@example.com)"], "never Ultra")
    }

    /// EDGE: a Pro the server does not allow this account must not leave Pro remembered behind it: Start with Sync afterwards
    /// sends the proof and never buys.
    func test_EDGE_startPro_whenProIsNotSold_remembersNoPlan() async {
        let held = AccountSession.fixture(tier: "pending")
        services.proPurchaseAvailable = false
        services.proResult = .notSold
        services.signInResult = .needsUnlockOrPro(held)
        services.heldProofResult = .ready(held.with(tier: "sync", isPro: false))
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        await f.startPro()
        XCTAssertNil(f.plan)
        services.syncUnlocked = true
        await f.startWithSync()
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)", "buyPro(me@example.com)", "sendHeldProof(me@example.com)",
                                        "connectAccount(me@example.com, newProfile)"])
    }

    /// The notice belongs to the held account: choosing Ultra again, or a new sign-in, clears it.
    func test_theUltraNotice_isClearedByStartUltra_andByANewSignIn() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        services.ultraRouteResult = .unavailable(.notSoldInThisBuild)
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.ultraNotice, .notSoldInThisBuild)

        services.ultraRouteResult = .buy
        services.ultraResult = .cancelled
        await f.startUltra()
        XCTAssertNil(f.ultraNotice, "choosing Ultra again clears the old line")

        services.ultraRouteResult = .unavailable(.notYet)
        await f.startUltra()
        XCTAssertEqual(f.ultraNotice, .notYet)
        f.signIn()
        services.signInResult = .failed("The password is invalid.")
        await f.submitAccount(email: "other@example.com", password: "bad")
        XCTAssertNil(f.ultraNotice, "a new sign-in replaces the held account, and its line")
    }

    /// Pro stays available on the card when Ultra cannot be had: Pro buys for the account still held.
    func test_ultraUnavailable_thenPro_buysPro() async {
        let held = AccountSession.fixture(tier: "pending")
        services.signInResult = .needsUnlockOrPro(held)
        services.ultraRouteResult = .unavailable(.notYet)
        services.proResult = .purchased(held.with(tier: "pro", isPro: true))
        let f = flow()
        f.chooseYourPods()
        await f.startUltra()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .yourPods(.needsUnlockOrPro))
        XCTAssertEqual(f.heldAccount, held)
        await f.startPro()
        XCTAssertEqual(services.calls, ["signIn(createForUltra, me@example.com)", "ultraRoute(me@example.com)",
                                        "buyPro(me@example.com)", "connectAccount(me@example.com, newProfile)"])
        XCTAssertEqual(f.finish, .connected)
    }

    /// EDGE: a connect that succeeds forgets the plan. If the presenter's local completion then fails, the flow stays put
    /// with no `finish`, and the next Start with Sync must not route by the plan of the account that already connected.
    func test_EDGE_aConnectedPlan_isForgotten_soAFailedCompletionDoesNotReuseIt() async {
        let account = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(account)
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        services.ultraRouteResult = .connect
        let f = flow()
        f.chooseYourPods()
        f.signIn()
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.heldAccount, account)
        services.accountError = nil
        await f.startUltra()
        XCTAssertEqual(f.finish, .connected)
        await f.reportFinish { _ in throw ScriptedSetupError("The profile list could not be saved.") }
        XCTAssertNil(f.finish, "a failed local completion clears the ending for a retry")
        XCTAssertNil(f.plan, "the plan went with the account that connected")

        let before = services.calls.count
        services.syncUnlocked = true
        services.signInResult = .ready(.fixture("next@example.com", tier: "sync"))
        await f.startWithSync()
        XCTAssertEqual(f.step, .account(.createForSync))
        await f.submitAccount(email: "next@example.com", password: "pw")
        let after = Array(services.calls.dropFirst(before))
        XCTAssertEqual(after, ["signIn(createForSync, next@example.com)", "connectAccount(next@example.com, newProfile)"],
                       "no ultraRoute and no buyPro")
        XCTAssertEqual(f.finish, .connected)
    }

    // MARK: - The Ultra choice

    private static let cloud = UltraChoiceOffer.CurrentSync.server(host: "cloud.example.com")

    /// An offer as `UltraChoicePolicy` builds one inside the setup flow.
    private static func offer(_ currentSync: UltraChoiceOffer.CurrentSync = cloud, move: UltraChoiceOffer.Move = .migrate,
                              keepAllowed: Bool = true, keepNeedsSyncUnlock: Bool = false) -> UltraChoiceOffer {
        UltraChoiceOffer(email: "me@example.com", currentSync: currentSync, move: move, keepAllowed: keepAllowed,
                         keepNeedsSyncUnlock: keepNeedsSyncUnlock, moveIsSwitchBack: false,
                         preselected: !keepAllowed || currentSync == .vault ? .move : .keep,
                         dismissalKeeps: keepAllowed && !keepNeedsSyncUnlock)
    }

    /// Buys Ultra from the account step beside the listener's own sync, which lands on the choice when `offer` is non-nil.
    private func flowAfterBuyingUltra(_ offer: UltraChoiceOffer?,
                                      entry: SyncSetupEntry = .addAccount(offersLocal: false, hasYourPodsProfile: false)) async -> SyncSetupFlow {
        let created = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(created)
        services.ultraRouteResult = .buy
        services.ultraResult = .purchased(created.with(tier: "pro", isPro: true))
        services.ultraChoiceOfferResult = offer
        let f = flow(entry, startAt: .account(.createForUltra))
        await f.submitAccount(email: "me@example.com", password: "pw")
        return f
    }

    func test_afterBuyingUltra_besideASync_theChoiceIsShown_andNothingConnects() async {
        let offer = Self.offer()
        let f = await flowAfterBuyingUltra(offer)
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertFalse(services.calls.contains { $0.hasPrefix("connectAccount") }, "nothing is saved before the listener chooses")
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))
        XCTAssertNotNil(f.heldAccount, "the purchased account waits for the choice")
        XCTAssertNil(f.finish)
    }

    /// Keep sets the mode through the connector and ends `.ultraOnly`, never `.connected` ("a sync profile is active" would be
    /// false). Continue with the warning on screen acknowledges it.
    func test_keep_connectsUltraOnly_andEndsUltraOnly() async {
        for needsUnlock in [false, true] {
            services = FakeSyncSetupServices()
            let f = await flowAfterBuyingUltra(Self.offer(keepNeedsSyncUnlock: needsUnlock))
            await f.chooseUltra(.keep)
            XCTAssertEqual(services.calls.last, "connectAccount(.ultraOnly(acknowledgedSyncUnlock: \(needsUnlock)))", "\(needsUnlock)")
            XCTAssertEqual(services.calls.filter { $0.hasPrefix("connectAccount") }.count, 1, "\(needsUnlock)")
            XCTAssertEqual(f.finish, .ultraOnly, "\(needsUnlock)")
            XCTAssertNil(f.heldAccount, "\(needsUnlock)")
            XCTAssertFalse(services.calls.contains("discardHeldAccount"), "the saved profile uses the account: \(needsUnlock)")
        }
    }

    /// Move: `.promote` with the offer's Vault profile (the active one, `UltraChoicePolicyTests.test_offer_table`), never the
    /// entry's; else the adds-only move. From a server the notice follows, and its Done ends `.connected`. A move reports a merge,
    /// whatever the merge question was answered before the choice.
    func test_move_table() async {
        typealias Row = (name: String, offer: UltraChoiceOffer, entry: SyncSetupEntry, call: String, step: SyncSetupStep?)
        let rows: [Row] = [
            ("from a server", Self.offer(Self.cloud, move: .migrate), .addAccount(offersLocal: false, hasYourPodsProfile: false),
             "connectAccount(.moveLibrary)", .movedNotice(host: "cloud.example.com")),
            ("from Vault, a YourPods profile already saved", Self.offer(.vault, move: .migrate),
             .connectVault(profileID: "v", podcastCount: 3), "connectAccount(.moveLibrary)", nil),
            ("from Vault, nothing saved: the offer's Vault profile", Self.offer(.vault, move: .promoteVault(profileID: "active-vault")),
             .connectVault(profileID: "entry-vault", podcastCount: 3),
             "connectAccount(me@example.com, \(ConnectTarget.promote(vaultProfileID: "active-vault")))", nil),
        ]
        for row in rows {
            services = FakeSyncSetupServices()
            let f = await flowAfterBuyingUltra(row.offer, entry: row.entry)
            f.placement = .separate
            await f.chooseUltra(.move)
            XCTAssertEqual(services.calls.last, row.call, row.name)
            XCTAssertNil(f.heldAccount, row.name)
            XCTAssertNil(f.errorMessage, row.name)
            if let step = row.step {
                XCTAssertEqual(f.step, step, row.name)
                XCTAssertNil(f.finish, "the notice is up: \(row.name)")
                f.movedNoticeClosed()
            }
            XCTAssertEqual(f.finish, .connected, row.name)
            XCTAssertEqual(f.placement, .merge, "the library moved: \(row.name)")
        }
    }

    /// A failed move stays on the choice with the account held. The underlying error is logged; the line is the move-failed
    /// sentence, except a refused Sync Unlock proof, which says why.
    func test_aFailedMove_staysOnTheChoice_withTheAccountHeld() async {
        let moveFailed = String(localized: UltraChoiceCopy.moveFailed)
        let rows: [(error: any Error, line: String)] = [
            (ScriptedSetupError("The upload failed with 500."), moveFailed),
            (UltraModeCoordinator.Failure.upload(.uploadFailed("500")), moveFailed),
            (SyncSetupConnectorError.proofRefused("This purchase belongs to another account."), "This purchase belongs to another account."),
        ]
        for row in rows {
            services = FakeSyncSetupServices()
            let offer = Self.offer()
            let f = await flowAfterBuyingUltra(offer)
            services.accountError = row.error
            await f.chooseUltra(.move)
            XCTAssertEqual(f.step, .ultraChoice(offer), "\(row.error)")
            XCTAssertEqual(f.errorMessage, row.line, "\(row.error)")
            XCTAssertNotNil(f.heldAccount, "\(row.error)")
            XCTAssertNil(f.finish, "\(row.error)")
            XCTAssertFalse(services.calls.contains("discardHeldAccount"), "\(row.error)")
        }
    }

    /// A failed keep stays on the choice with the account held and the error's own line.
    func test_aFailedKeep_staysOnTheChoice_withTheAccountHeld() async {
        let offer = Self.offer()
        let f = await flowAfterBuyingUltra(offer)
        services.accountError = ScriptedSetupError("Sign in again to continue.")
        await f.chooseUltra(.keep)
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertEqual(f.errorMessage, "Sign in again to continue.")
        XCTAssertNotNil(f.heldAccount)
        XCTAssertNil(f.finish)
    }

    /// Another screen's mode change still running (`busy`), and a move no longer offered (`notNeeded`), are not the listener's doing:
    /// no line (their description reads as the move-failed sentence), the choice stays, the account stays held. (The rows that stood
    /// here for a Keep refused with `notNeeded` pinned the dead end after a Vault was converted; the tests below
    /// replace them.)
    func test_aBusyCall_orANotNeededMove_showsNothing_andStaysOnTheChoice() async {
        let rows: [(failure: UltraModeCoordinator.Failure, choice: UltraChoice)] = [(.busy, .keep), (.busy, .move), (.notNeeded, .move)]
        for row in rows {
            services = FakeSyncSetupServices()
            let offer = Self.offer()
            let f = await flowAfterBuyingUltra(offer)
            services.accountError = row.failure
            await f.chooseUltra(row.choice)
            XCTAssertNil(f.errorMessage, "\(row)")
            XCTAssertEqual(f.step, .ultraChoice(offer), "\(row)")
            XCTAssertNotNil(f.heldAccount, "\(row)")
            XCTAssertNil(f.finish, "\(row)")
        }
    }

    // MARK: - A Move from Vault that failed after the Vault profile was converted

    private static let promoteVault = "connectAccount(me@example.com, \(ConnectTarget.promote(vaultProfileID: "v")))"

    /// Move from Vault, where `.promote` converted and activated the Vault profile and then its upload failed: the connector now offers
    /// no choice (the active profile is the account's YourPods profile), which the fake says with a nil offer.
    private func flowAfterAPromoteThatConvertedAndFailed(_ error: any Error) async -> SyncSetupFlow {
        let f = await flowAfterBuyingUltra(Self.offer(.vault, move: .promoteVault(profileID: "v")),
                                           entry: .connectVault(profileID: "v", podcastCount: 3))
        services.ultraChoiceOfferResult = nil
        services.accountError = error
        await f.chooseUltra(.move)
        return f
    }

    /// The listener has already moved, so Keep can no longer be honoured and is not offered: only Move (Try Again) remains, with Not
    /// Now. The line is the promotion error's own, never the move-failed sentence ("nothing was changed"). A Keep that arrives anyway
    /// does nothing.
    func test_aPromoteThatConvertedAndFailed_offersOnlyMove_withThePromotionErrorsOwnLine() async {
        let errors: [PodcastManager.PromotionError] = [.uploadFailed("500"), .uploadPending]
        for error in errors {
            services = FakeSyncSetupServices()
            let f = await flowAfterAPromoteThatConvertedAndFailed(error)
            guard case .ultraChoice(let shown) = f.step else {
                XCTFail("\(error): expected the choice, got \(f.step)")
                continue
            }
            XCTAssertFalse(shown.keepAllowed, "\(error)")
            XCTAssertFalse(shown.dismissalKeeps, "\(error): leaving must not try to keep")
            XCTAssertEqual(shown.move, .promoteVault(profileID: "v"), "\(error): Try Again is the same promote")
            XCTAssertEqual(UltraChoiceLayout.make(offer: shown, selection: nil, device: .iPhone).options.map(\.choice), [.move],
                           "\(error)")
            XCTAssertEqual(f.errorMessage, error.localizedDescription, "\(error)")
            XCTAssertNotEqual(f.errorMessage, String(localized: UltraChoiceCopy.moveFailed), "\(error)")
            XCTAssertTrue(f.offersNotNow, "\(error)")
            XCTAssertNotNil(f.heldAccount, "\(error)")
            XCTAssertNil(f.finish, "\(error)")

            let before = services.calls
            await f.chooseUltra(.keep)
            XCTAssertEqual(services.calls, before, "\(error)")
            XCTAssertNil(f.finish, "\(error)")
        }
    }

    /// Not Now leaves: it drops the held account and closes as `main`'s card does after a failed promote (`.cancelled`, so no
    /// "connected" message for an upload that failed). No connect is tried. The connector keeps the account signed in because the
    /// converted profile uses it (`SyncSetupConnectorUltraOnlyTests.test_aPromoteThatConvertedAndFailed_offersNoChoice_andLeavingSignsNothingOut`).
    func test_aPromoteThatConvertedAndFailed_notNow_dropsTheAccount_connectsNothing_andCloses() async {
        let f = await flowAfterAPromoteThatConvertedAndFailed(PodcastManager.PromotionError.uploadFailed("500"))
        let connects = services.calls.filter { $0.hasPrefix("connectAccount") }.count
        await f.notNow()
        XCTAssertEqual(services.calls.filter { $0.hasPrefix("connectAccount") }.count, connects, "no keep, no promote")
        XCTAssertEqual(services.calls.filter { $0 == "discardHeldAccount" }.count, 1)
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
        XCTAssertNil(f.heldAccount)
        XCTAssertEqual(f.finish, .cancelled)
    }

    /// Try Again is the same `.promote`. A second failure stays move-only with its line; a success ends `.connected` as a merge.
    func test_aPromoteThatConvertedAndFailed_tryAgain_promotesAgain_andASuccessEndsConnectedAsAMerge() async {
        let f = await flowAfterAPromoteThatConvertedAndFailed(PodcastManager.PromotionError.uploadPending)
        f.placement = .separate
        services.accountError = PodcastManager.PromotionError.uploadFailed("503")
        await f.chooseUltra(.move)
        XCTAssertEqual(services.calls.filter { $0 == Self.promoteVault }.count, 2)
        guard case .ultraChoice(let shown) = f.step else { return XCTFail("expected the choice, got \(f.step)") }
        XCTAssertFalse(shown.keepAllowed)
        XCTAssertEqual(f.errorMessage, PodcastManager.PromotionError.uploadFailed("503").localizedDescription)

        services.accountError = nil
        await f.chooseUltra(.move)
        XCTAssertEqual(services.calls.filter { $0 == Self.promoteVault }.count, 3)
        XCTAssertEqual(services.calls.last, Self.promoteVault)
        XCTAssertEqual(f.finish, .connected)
        XCTAssertEqual(f.placement, .merge)
        XCTAssertNil(f.heldAccount)
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))
    }

    /// A promote that failed before it converted anything (the offer is still there) is as before: the same choice, Keep still
    /// offered, the move-failed sentence.
    func test_aPromoteThatFailedBeforeConverting_staysOnTheSameChoice() async {
        let offer = Self.offer(.vault, move: .promoteVault(profileID: "v"))
        let f = await flowAfterBuyingUltra(offer, entry: .connectVault(profileID: "v", podcastCount: 3))
        services.accountError = ScriptedSetupError("The session check failed.")
        await f.chooseUltra(.move)
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertEqual(f.errorMessage, String(localized: UltraChoiceCopy.moveFailed))
        XCTAssertNotNil(f.heldAccount)
        XCTAssertNil(f.finish)
    }

    /// The Sync Unlock went away while the choice was up (a refund): the connector refuses a Keep the listener did not confirm with
    /// the warning on screen. The offer is asked again, so the warning shows and the next Continue acknowledges it.
    func test_aKeepRefusedForTheWarning_asksTheOfferAgain_soTheWarningShows() async {
        let f = await flowAfterBuyingUltra(Self.offer(keepNeedsSyncUnlock: false))
        let warned = Self.offer(keepNeedsSyncUnlock: true)
        services.ultraChoiceOfferResult = warned
        services.accountError = UltraModeCoordinator.Failure.needsSyncUnlockAcknowledged
        await f.chooseUltra(.keep)
        XCTAssertEqual(f.step, .ultraChoice(warned))
        XCTAssertNil(f.errorMessage, "the warning on the screen is the message")
        services.accountError = nil
        await f.chooseUltra(.keep)
        XCTAssertEqual(services.calls.last, "connectAccount(.ultraOnly(acknowledgedSyncUnlock: true))")
        XCTAssertEqual(f.finish, .ultraOnly)
    }

    /// "Keep" is not offered in the same-server case: a Keep that arrives anyway does nothing.
    func test_keep_isIgnored_whenOnlyMoveIsOffered() async {
        let offer = Self.offer(keepAllowed: false)
        let f = await flowAfterBuyingUltra(offer)
        let before = services.calls
        await f.chooseUltra(.keep)
        XCTAssertEqual(services.calls, before)
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertNil(f.finish)
    }

    func test_chooseUltra_isIgnored_awayFromTheChoice() async {
        services.signInResult = .ready(.fixture())
        services.accountError = ScriptedSetupError("The profile could not be saved.")
        let f = flow(.addAccount(offersLocal: false, hasYourPodsProfile: false), startAt: .account(.signIn))
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .yourPods(nil))
        let before = services.calls
        await f.chooseUltra(.move)
        await f.chooseUltra(.keep)
        XCTAssertEqual(services.calls, before)
        XCTAssertNil(f.finish)
    }

    /// Leaving the choice keeps the listener's sync and turns Ultra on. It never discards or signs out the account.
    func test_notNow_onTheChoice_keeps_andNeverDiscardsTheAccount() async {
        let f = await flowAfterBuyingUltra(Self.offer())
        XCTAssertTrue(f.offersNotNow)
        await f.notNow()
        XCTAssertEqual(services.calls.filter { $0 == "discardHeldAccount" }.count, 0)
        XCTAssertEqual(services.calls.last, "connectAccount(.ultraOnly(acknowledgedSyncUnlock: false))")
        XCTAssertEqual(f.finish, .ultraOnly)
        XCTAssertNil(f.heldAccount)
    }

    /// A Not Now whose keep fails stays on the choice with the account held: the purchase is never thrown away.
    func test_notNow_onTheChoice_whenTheKeepFails_staysWithTheAccountHeld() async {
        let offer = Self.offer()
        let f = await flowAfterBuyingUltra(offer)
        services.accountError = ScriptedSetupError("Sign in again to continue.")
        await f.notNow()
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertEqual(f.errorMessage, "Sign in again to continue.")
        XCTAssertNotNil(f.heldAccount)
        XCTAssertNil(f.finish)
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))
    }

    /// The same-server case offers only "Move": Not Now discards the account as today, so nobody is forced to move. That holds even
    /// when the offer also says keeping would need the Sync Unlock: Keep is not offered, so there is no warning to confirm.
    func test_notNow_whenOnlyMoveIsOffered_discardsAsToday() async {
        for needsUnlock in [false, true] {
            services = FakeSyncSetupServices()
            let f = await flowAfterBuyingUltra(Self.offer(keepAllowed: false, keepNeedsSyncUnlock: needsUnlock))
            XCTAssertTrue(f.offersNotNow, "\(needsUnlock)")
            await f.notNow()
            XCTAssertEqual(services.calls.last, "discardHeldAccount", "\(needsUnlock)")
            XCTAssertFalse(services.calls.contains { $0.hasPrefix("connectAccount") }, "\(needsUnlock)")
            XCTAssertEqual(f.finish, .cancelled, "\(needsUnlock)")
        }
    }

    /// Keep would lock the listener's own sync: there is no Not Now, so the mode is never set silently and the purchase is never
    /// thrown away. A Not Now that arrives anyway does nothing.
    func test_whenKeepingNeedsSyncUnlock_thereIsNoNotNow_andNothingIsSetOrDiscarded() async {
        let offer = Self.offer(keepNeedsSyncUnlock: true)
        let f = await flowAfterBuyingUltra(offer)
        XCTAssertFalse(f.offersNotNow)
        let before = services.calls
        await f.notNow()
        XCTAssertEqual(services.calls, before)
        XCTAssertNil(f.finish)
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertNotNil(f.heldAccount)
    }

    /// The merge question is asked whatever the plan: an Ultra plan may still end on the card, where Start with
    /// Sync connects by the answer. When the choice appears, it decides and the earlier answer is dropped: a move reports a merge.
    func test_theMergeQuestion_isAsked_evenForUltra_andAMoveFromTheChoiceReportsAMerge() async {
        XCTAssertTrue(flow(.connectVault(profileID: "v", podcastCount: 3), startAt: .account(.createForUltra)).asksWhereTheLibraryGoes)
        XCTAssertTrue(flow(.connectVault(profileID: "v", podcastCount: 3), startAt: .account(.signIn)).asksWhereTheLibraryGoes)
        XCTAssertTrue(flow(.connectVault(profileID: "v", podcastCount: 3), startAt: .account(.createForPro)).asksWhereTheLibraryGoes)

        let offer = Self.offer(.vault, move: .promoteVault(profileID: "v"))
        services.signInResult = .ready(.fixture())
        services.ultraChoiceOfferResult = offer
        let f = flow(.connectVault(profileID: "v", podcastCount: 3), startAt: .account(.signIn))
        XCTAssertNil(f.plan)
        f.placement = .separate
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .ultraChoice(offer), "the session says Ultra: the choice decides")
        await f.chooseUltra(.move)
        XCTAssertEqual(services.calls.last, "connectAccount(me@example.com, \(ConnectTarget.promote(vaultProfileID: "v")))")
        XCTAssertEqual(f.placement, .merge)
        XCTAssertEqual(f.finish, .connected)
    }

    /// Fix round 1: an Ultra plan that ends on the card (cancelled, failed, waiting for approval, unavailable) leaves Start with Sync
    /// to connect by the merge answer the form asked for: "keep separate" a new profile, never the Vault promoted unasked.
    func test_anUltraPlanThatEndsOnTheCard_connectsByTheMergeAnswer() async {
        typealias Outcome = (name: String, route: SetupUltraRoute, purchase: UltraSetupPurchaseOutcome)
        let outcomes: [Outcome] = [
            ("cancelled", .buy, .cancelled),
            ("failed", .buy, .failed("The purchase failed.")),
            ("waiting for approval", .buy, .pending),
            ("unavailable", .unavailable(.notYet), .failed("not reached")),
        ]
        let answers: [(placement: LibraryPlacement, target: ConnectTarget)] = [
            (.separate, .newProfile), (.merge, .promote(vaultProfileID: "v")),
        ]
        for outcome in outcomes {
            for answer in answers {
                let name = "\(outcome.name), \(answer.placement)"
                services = FakeSyncSetupServices()
                services.signInResult = .ready(.fixture(tier: "sync"))
                services.ultraRouteResult = outcome.route
                services.ultraResult = outcome.purchase
                let f = flow(.connectVault(profileID: "v", podcastCount: 3), startAt: .account(.createForUltra))
                XCTAssertTrue(f.asksWhereTheLibraryGoes, "the form asks before it submits: \(name)")
                f.placement = answer.placement
                await f.submitAccount(email: "me@example.com", password: "pw")
                guard case .yourPods = f.step else { return XCTFail("expected the card: \(name), got \(f.step)") }
                XCTAssertNotNil(f.heldAccount, name)
                await f.startWithSync()
                XCTAssertEqual(services.calls.last, "connectAccount(me@example.com, \(answer.target))", name)
                XCTAssertEqual(f.finish, .connected, name)
            }
        }
    }

    /// Fix round 1: the connector no longer holds the account (`signInAgain`), so neither choice can succeed, and with the Sync Unlock
    /// warning there is no Not Now. The held account is discarded as today's discard does and the sign-in form opens with the line;
    /// the mode is never set. The purchase stays with the account, and signing in again returns to the choice.
    func test_aSignInAgainFromTheChoice_opensTheSignIn_andASignInReturnsToTheChoice() async {
        for choice in [UltraChoice.keep, .move] {
            services = FakeSyncSetupServices()
            let offer = Self.offer(keepNeedsSyncUnlock: true)
            let f = await flowAfterBuyingUltra(offer)
            services.accountError = SyncSetupConnectorError.signInAgain
            await f.chooseUltra(choice)
            XCTAssertEqual(f.step, .account(.signIn), "\(choice)")
            XCTAssertEqual(services.calls.filter { $0 == "discardHeldAccount" }.count, 1, "\(choice)")
            XCTAssertNil(f.heldAccount, "\(choice)")
            XCTAssertNil(f.finish, "nothing ended, the mode is not set: \(choice)")
            XCTAssertEqual(f.errorMessage, SyncSetupConnector.signInAgain, "\(choice)")

            services.accountError = nil
            // The flow follows the connector's route. For an account that has Ultra the connector answers Connect, never Buy
            // (`SyncSetupConnectorTests.test_ultraRoute_whenRevenueCatAlreadyShowsUltra_connects_andWaitsForTheServer`); given
            // Connect, the flow buys nothing more and returns to the choice.
            services.ultraRouteResult = .connect
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertEqual(f.step, .ultraChoice(offer), "\(choice)")
            XCTAssertEqual(services.calls.filter { $0.hasPrefix("buyUltra") }.count, 1, "no purchase after Connect: \(choice)")
            XCTAssertNil(f.finish, "\(choice)")
        }
    }

    /// The same, when Ultra was bought through the card's "Choose your plan" question: the question holds the account on the card,
    /// whose step forgets the plan, so the pick must remember Ultra again. Otherwise the sign-in after the choice carries no plan, the
    /// connector files it as a Pro verdict on the active profile, and the flow never asks Ultra's route.
    func test_aSignInAgainFromTheChoice_afterAPlanPick_signsInForUltra_andReturnsToTheChoice() async {
        for choice in [UltraChoice.keep, .move] {
            services = FakeSyncSetupServices()
            let offer = Self.offer(keepNeedsSyncUnlock: true)
            let created = AccountSession.fixture(tier: "sync")
            services.signInResult = .ready(created)
            services.ultraRouteResult = .choosePlan(Self.planChoice)
            services.ultraResult = .purchased(created.with(tier: "pro", isPro: true))
            services.ultraChoiceOfferResult = offer
            let f = flow(.addAccount(offersLocal: false, hasYourPodsProfile: false), startAt: .account(.createForUltra))
            await f.submitAccount(email: "me@example.com", password: "pw")
            await f.buyUltra(plan: .yearly)
            XCTAssertEqual(f.step, .ultraChoice(offer), "precondition: \(choice)")
            services.accountError = SyncSetupConnectorError.signInAgain
            await f.chooseUltra(choice)
            XCTAssertEqual(f.step, .account(.signIn), "\(choice)")

            services.accountError = nil
            services.ultraRouteResult = .connect
            await f.submitAccount(email: "me@example.com", password: "pw")
            XCTAssertEqual(services.signInPlans, [.ultra, .ultra], "the sign-in after the choice is for Ultra: \(choice)")
            XCTAssertEqual(Array(services.calls.suffix(2)), ["signIn(signIn, me@example.com)", "ultraRoute(me@example.com)"],
                           "the sign-in follows Ultra's route: \(choice)")
            XCTAssertEqual(f.step, .ultraChoice(offer), "\(choice)")
            XCTAssertEqual(services.calls.filter { $0.hasPrefix("buyUltra") }, ["buyUltra(me@example.com, yearly)"], "\(choice)")
            XCTAssertNil(f.finish, "\(choice)")
        }
    }

    /// A Not Now that keeps, refused with `signInAgain` (the connector no longer holds the account),
    /// discards the held account once and opens the sign-in form with the line, as Continue does. The mode is never set.
    func test_aNotNowThatKeeps_refusedWithSignInAgain_discardsOnce_andOpensTheSignIn() async {
        let f = await flowAfterBuyingUltra(Self.offer())
        XCTAssertTrue(f.offersNotNow, "precondition: leaving keeps")
        services.accountError = SyncSetupConnectorError.signInAgain
        await f.notNow()
        XCTAssertEqual(services.calls.filter { $0 == "connectAccount(.ultraOnly(acknowledgedSyncUnlock: false))" }.count, 1)
        XCTAssertEqual(services.calls.filter { $0 == "discardHeldAccount" }.count, 1)
        XCTAssertEqual(services.calls.last, "discardHeldAccount")
        XCTAssertEqual(f.step, .account(.signIn))
        XCTAssertEqual(f.errorMessage, SyncSetupConnector.signInAgain)
        XCTAssertNil(f.heldAccount)
        XCTAssertNil(f.finish, "nothing ended: the mode is not set")
    }

    /// A pick changed after a failure: the line was about the other option, so it goes. Nothing else changes.
    func test_changingThePick_clearsTheFailureLine_andNothingElse() async {
        let offer = Self.offer()
        let f = await flowAfterBuyingUltra(offer)
        services.accountError = ScriptedSetupError("The upload failed with 500.")
        await f.chooseUltra(.move)
        XCTAssertNotNil(f.errorMessage, "precondition")
        let calls = services.calls
        let held = f.heldAccount
        f.ultraPickChanged()
        XCTAssertNil(f.errorMessage)
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertEqual(f.heldAccount, held)
        XCTAssertEqual(services.calls, calls)
        XCTAssertNil(f.finish)
    }

    /// Keep after a "Keep it separate" answer reports nothing: `.ultraOnly` never calls `onConnected`.
    func test_theUltraOnlyFinish_callsOnFinish_neverOnConnected() async throws {
        var finished: [SyncSetupFinish] = []
        var connected = 0
        let view = SyncSetupView(entry: .connectVault(profileID: "v", podcastCount: 3), onConnected: { _ in connected += 1 },
                                 onFinish: { finished.append($0) })
        try await view.complete(.ultraOnly)
        XCTAssertEqual(finished, [.ultraOnly])
        XCTAssertEqual(connected, 0)
    }

    /// Back has nowhere to go at the choice (the account is bought) or at the notice (the library moved). The notice has its own
    /// Done: no Not Now, and one that arrives anyway does nothing, as Back does.
    func test_theChoiceAndTheNotice_haveNoBack_andTheNoticeNoNotNow() async {
        let offer = Self.offer()
        let f = await flowAfterBuyingUltra(offer)
        XCTAssertFalse(f.canGoBack)
        await f.back()
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertNotNil(f.heldAccount)
        XCTAssertFalse(services.calls.contains("discardHeldAccount"))

        await f.chooseUltra(.move)
        XCTAssertEqual(f.step, .movedNotice(host: "cloud.example.com"))
        XCTAssertFalse(f.canGoBack)
        XCTAssertFalse(f.offersNotNow)
        await f.back()
        await f.notNow()
        XCTAssertEqual(f.step, .movedNotice(host: "cloud.example.com"))
        XCTAssertNil(f.finish, "the notice ends only by its Done")
        f.movedNoticeClosed()
        XCTAssertEqual(f.finish, .connected)
    }

    /// After a kill between the purchase and the choice, signing in again (no plan remembered) reaches the choice.
    func test_signingInAgainAfterAKill_reachesTheChoice() async {
        let offer = Self.offer()
        services.signInResult = .ready(.fixture(tier: "pro", isPro: true))
        services.ultraChoiceOfferResult = offer
        let f = flow(.addAccount(offersLocal: false, hasYourPodsProfile: false), startAt: .account(.signIn))
        XCTAssertNil(f.plan)
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(f.step, .ultraChoice(offer))
        XCTAssertEqual(services.calls, ["signIn(signIn, me@example.com)"], "nothing connects, and no Pro offer")
        XCTAssertNil(f.finish)
    }

    /// The Sync Unlock bought from the warning returns to the choice with the offer asked again, so the warning
    /// goes at once. It never sends a proof or connects (`continueWithSync` would settle the sign-in and send the proof).
    func test_aSyncUnlockBoughtFromTheWarning_returnsToTheChoice_withTheOfferAskedAgain() async {
        let f = await flowAfterBuyingUltra(Self.offer(keepNeedsSyncUnlock: true))
        let before = services.calls
        f.unlockSyncFromTheChoice()
        XCTAssertTrue(f.isUnlockPresented)
        XCTAssertEqual(f.pendingUnlock, .ultraChoice)
        let unlocked = Self.offer(keepNeedsSyncUnlock: false)
        services.ultraChoiceOfferResult = unlocked
        f.isUnlockPresented = false
        await f.unlockSucceeded()
        XCTAssertEqual(f.step, .ultraChoice(unlocked))
        XCTAssertTrue(f.offersNotNow, "with no warning, leaving keeps")
        XCTAssertEqual(services.calls, before, "no proof, no connect")
        XCTAssertNil(f.pendingUnlock)
        XCTAssertNotNil(f.heldAccount)
    }

    /// A Pro purchase never reaches the choice: the listener bought sync.
    func test_aProPurchase_neverReachesTheChoice() async {
        let created = AccountSession.fixture(tier: "sync")
        services.signInResult = .ready(created)
        services.proResult = .purchased(created.with(tier: "pro", isPro: true))
        services.ultraChoiceOfferResult = Self.offer()
        let f = flow(.addAccount(offersLocal: false, hasYourPodsProfile: false), startAt: .account(.createForPro))
        await f.submitAccount(email: "me@example.com", password: "pw")
        XCTAssertEqual(services.calls.last, "connectAccount(me@example.com, newProfile)")
        XCTAssertEqual(f.finish, .connected)
    }

    func test_withNoOffer_everyExistingEndingIsUnchanged() async {
        let f = await flowAfterBuyingUltra(nil)
        XCTAssertEqual(services.calls.last, "connectAccount(me@example.com, newProfile)")
        XCTAssertEqual(f.finish, .connected)
        XCTAssertTrue(f.offersNotNow)
    }

    // MARK: - ServerForm

    func test_serverForm_mapsEachKind() {
        let cases: [(kind: OwnServerKind, type: ProfileType, flavor: GPodderClient.ServerFlavor)] = [
            (.nextcloud, .gpodder, .nextcloud),
            (.gpodder, .gpodder, .nextcloud),
            (.gpodderNet, .gpodderNet, .gpodderNet),
        ]
        for c in cases {
            var form = Self.form
            form = ServerForm(kind: c.kind, profileName: form.profileName, serverURL: form.serverURL,
                              username: form.username, password: form.password, deviceID: form.deviceID,
                              authMethod: form.authMethod)
            XCTAssertEqual(form.profileType, c.type, "\(c.kind)")
            XCTAssertEqual(form.flavor, c.flavor, "\(c.kind)")
            let profile = form.makeProfile(id: "p")
            XCTAssertEqual(profile.profileType, c.type)
            XCTAssertEqual(profile.baseUrl, "https://nc.example.com", "trimmed")
            XCTAssertEqual(profile.username, "me", "trimmed")
            XCTAssertEqual(profile.deviceId, "yourpods-ios", "EDGE: an empty device id falls back")
            XCTAssertEqual(profile.resolvedAuthMethod, .manual)
        }
    }

    func test_serverForm_names_andCompleteness() {
        let blankName = ServerForm(kind: .gpodder, profileName: "  ", serverURL: "https://x", username: "me",
                                   password: "pw", deviceID: "d", authMethod: .manual)
        XCTAssertEqual(blankName.effectiveName, "me")
        let net = ServerForm(kind: .gpodderNet, profileName: "", serverURL: "https://gpodder.net", username: "me",
                             password: "pw", deviceID: "d", authMethod: .manual)
        XCTAssertEqual(net.effectiveName, "gpodder.net")
        XCTAssertEqual(net.host, "gpodder.net")
        let loginFlow = ServerForm(kind: .nextcloud, profileName: "", serverURL: "https://nc", username: "me",
                                   password: "app-pw", deviceID: "d", authMethod: .loginFlow)
        XCTAssertEqual(loginFlow.makeProfile(id: "p").resolvedAuthMethod, .loginFlow)
        let cases: [(form: ServerForm, complete: Bool)] = [
            (blankName, true),
            (ServerForm(kind: .gpodder, profileName: "", serverURL: " ", username: "me", password: "pw",
                        deviceID: "", authMethod: .manual), false),
            (ServerForm(kind: .gpodder, profileName: "", serverURL: "https://x", username: "", password: "pw",
                        deviceID: "", authMethod: .manual), false),
            (ServerForm(kind: .gpodder, profileName: "", serverURL: "https://x", username: "me", password: "",
                        deviceID: "", authMethod: .manual), false),
        ]
        for c in cases { XCTAssertEqual(c.form.isComplete, c.complete, "\(c.form.serverURL)|\(c.form.username)") }
    }
}
