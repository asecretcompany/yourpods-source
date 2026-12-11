@_spi(Internal) import RevenueCat
import XCTest
import os
@testable import YourPods

/// `YourPodsApp.ultraOfferDependencies`: the one place the build channel, the active-account rule and
/// the purchase-recording rule enter `UltraOfferModel`. Each row builds the app's real services over the repo's fakes (an isolated
/// defaults suite, `RevenueCatSessionFake`, `FakeAppStoreClient`) and runs the live closures through a real model, so what is pinned is
/// the wiring itself, not a copy of it.
///
/// The account the offer reads is `UltraAccountResolver`'s: the active YourPods profile, or a
/// saved one used for Ultra only. The resolver hands out real `YourPodsProClient`s, so the account's server is a `URLProtocol`
/// (`AccountServerProtocol`) that answers `GET /account/ultra` and `POST /auth/session` and counts what reached it.
@MainActor
final class UltraOfferWiringTests: XCTestCase {

    // MARK: - Fakes

    /// What reached the account's server, counted by route.
    private struct AccountServer {
        var fetches: Int { AccountServerProtocol.hits.filter { $0.method == "GET" && $0.path == "/account/ultra" }.count }
        var checks: Int { AccountServerProtocol.hits.filter { $0.method == "POST" && $0.path == "/auth/session" }.count }
        var hits: [AccountServerProtocol.Hit] { AccountServerProtocol.hits }
    }

    private struct World {
        let settings: SettingsManager
        let subscriptions: SubscriptionManager
        let entitlements: EntitlementStore
        let revenueCat: RevenueCatSessionFake
        let server: AccountServer
        let resolver: UltraAccountResolver
        let dependencies: UltraOfferModel.Dependencies
    }

    // MARK: - Fixtures

    private static let username = "Listener@Example.com"
    private static let yourPods = ServerProfile(name: "YourPods", baseUrl: "https://sync.yourpods.app", username: username,
                                                profileType: .yourpodsPro)
    private static let vault = ServerProfile(name: "On this device")
    /// A gPodder login that is not the YourPods email, so a purchase recorded under the wrong account shows.
    private static let gPodder = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example.com", username: "user",
                                               profileType: .gpodder)
    /// The YourPods account's server host: every request in these rows goes there.
    private static let yourPodsHost = "sync.yourpods.app"

    private static func offer(salesOpen: Bool?, sandboxOk: Bool?, yearlyOpen: Bool? = nil) -> AccountUltraOffer {
        var offer = AccountUltraOffer(appStoreSalesOpen: salesOpen, appStoreSandboxOk: sandboxOk, proVia: nil, subscription: nil)
        offer.appStoreYearlyOpen = yearlyOpen
        return offer
    }

    /// `GET /account/ultra` as the server writes it; absent fields stay absent (`appStoreYearlyOpen` is sent only when set).
    private static func offerJSON(_ offer: AccountUltraOffer) -> Data {
        func bool(_ value: Bool?) -> String { value.map { $0 ? "true" : "false" } ?? "null" }
        let yearly = offer.appStoreYearlyOpen.map { #", "appStoreYearlyOpen": \#(bool($0))"# } ?? ""
        return Data(#"{"appStoreSalesOpen": \#(bool(offer.appStoreSalesOpen)), "appStoreSandboxOk": \#(bool(offer.appStoreSandboxOk))\#(yearly)}"#.utf8)
    }

    private static func sessionJSON(ultra: Bool) -> Data {
        Data(#"{"user": {"id": "u1", "email": "\#(username)", "firebaseUid": "uid-a"}, "accountTier": "pro", "isPro": true, "ultra": \#(ultra)}"#.utf8)
    }

    private static func session(ultra: Bool) throws -> ProSessionResponse {
        try JSONDecoder().decode(ProSessionResponse.self, from: sessionJSON(ultra: ultra))
    }

    /// RevenueCat answers Pro in `default` and, when `withUltra`, the Ultra product in its own `ultra` offering; with `withYearly`, the
    /// Ultra yearly product too, listed before the monthly one so only its product id can find it.
    private static func offerings(withUltra: Bool, withYearly: Bool = false) -> Offerings {
        func package(_ productID: String, offering: String) -> Package {
            let isUltra = productID == UltraPurchasePolicy.productID
            let isYearly = productID == UltraPurchasePolicy.yearlyProductID
            let price: Decimal = isYearly ? Decimal(850) / 100 : isUltra ? 1.00 : 3.00
            let product = TestStoreProduct(localizedTitle: productID, price: price, currencyCode: "USD",
                localizedPriceString: isYearly ? "$8.50" : isUltra ? "$1.00" : "$3.00", productIdentifier: productID,
                productType: .autoRenewableSubscription, localizedDescription: productID,
                locale: Locale(identifier: "en_US")).toStoreProduct()
            return Package(identifier: isYearly ? "$rc_annual" : "$rc_monthly", packageType: isYearly ? .annual : .monthly,
                storeProduct: product, presentedOfferingContext: PresentedOfferingContext(offeringIdentifier: offering),
                webCheckoutUrl: nil)
        }
        var all = [Offering(identifier: "default", serverDescription: "fixture",
                            availablePackages: [package("pro_yearly", offering: "default")], webCheckoutUrl: nil)]
        if withUltra {
            let ultraIDs = (withYearly ? [UltraPurchasePolicy.yearlyProductID] : []) + [UltraPurchasePolicy.productID]
            all.append(Offering(identifier: UltraPurchasePolicy.offeringID, serverDescription: "fixture",
                                availablePackages: ultraIDs.map { package($0, offering: "ultra") }, webCheckoutUrl: nil))
        }
        return Offerings.preview(offerings: all, currentOfferingID: "default")
    }

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "UltraOfferWiringTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        try await super.tearDown()
    }

    /// The app's services, with `profile` active, RevenueCat identified for `uid-a` with its offerings loaded, and the live dependencies
    /// built over them as `YourPodsApp.init` builds them: the resolver over `settings`, and the gate's closures wired to it.
    ///
    /// `saved` is what `serverProfiles` holds (the active `profile` alone by default) and `ultraOnly` the stored mode. The account's
    /// server answers `offer` and a session saying Ultra or not. A Firebase uid of nil is a signed-out Firebase user; otherwise the
    /// signed-in Firebase user's email is `signedInAs` (the YourPods profile's username by default). A YourPods
    /// profile is wired as the app wires it, and every client the resolver builds sends over `AccountServerProtocol`: no row reaches
    /// the network.
    private func world(profile: ServerProfile?, saved: [ServerProfile]? = nil, ultraOnly: String? = nil, channel: BuildChannel,
                       offer: AccountUltraOffer, uid: String? = "uid-a", signedInAs email: String = username,
                       ultraSession: Bool = false, ultraOffering: Bool = true, yearlyOffering: Bool = false) async throws -> World {
        let defaults = try XCTUnwrap(self.defaults)
        let settings = SettingsManager(defaults: defaults)
        let savedProfiles = saved ?? profile.map { [$0] } ?? []
        if !savedProfiles.isEmpty { defaults.set(try JSONEncoder().encode(savedProfiles), forKey: "serverProfiles") }
        if let profile { settings.activeProfileId = profile.id }
        settings.ultraOnlyProfileID = ultraOnly
        let revenueCat = RevenueCatSessionFake(identity: "uid-a", originalID: "uid-a")
        revenueCat.setOfferings(Self.offerings(withUltra: ultraOffering, withYearly: yearlyOffering))
        let subscriptions = SubscriptionManager(configureClient: { _ in revenueCat }, currentFirebaseUID: { "uid-a" })
        subscriptions.identify(firebaseUID: "uid-a", earlyAdopterPricingEligible: false)
        await subscriptions.waitForPendingIdentityTransitionForTesting()
        let appStore = FakeAppStoreClient()
        appStore.state.withLock { $0.storefrontCode = "USA" }
        let entitlements = EntitlementStore(defaults: defaults, appStore: appStore, channel: channel, build: "26.11.0(1)")
        AccountServerProtocol.reset(offer: Self.offerJSON(offer), session: Self.sessionJSON(ultra: ultraSession))
        let wired = profile?.profileType == .yourpodsPro ? AccountServerProtocol.client(baseUrl: profile?.baseUrl ?? "") : nil
        let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { settings.activeProfile },
            savedProfiles: { ServerProfile.loadSaved(from: defaults) },
            ultraOnlyProfileID: { settings.ultraOnlyProfileID },
            setUltraOnlyProfileID: { settings.ultraOnlyProfileID = $0 },
            wiredClient: { wired },
            signedInEmail: { uid == nil ? nil : email },
            isAccountLocked: { entitlements.isAccountLocked($0) },
            makeClient: { AccountServerProtocol.client(baseUrl: $0.baseUrl ?? "") }))
        // The gate as `YourPodsApp.init` wires it, so `status` reads what the app's would.
        entitlements.isPro = { [weak subscriptions] in subscriptions?.isPro ?? false }
        entitlements.profileAccounts = {
            Set(ServerProfile.loadSaved(from: defaults).filter { $0.profileType == .yourpodsPro && !$0.isLocal }
                .compactMap { $0.username.map(EntitlementStore.accountKey) })
        }
        entitlements.activeAccount = { EntitlementStore.yourPodsAccount(active: settings.activeProfile) }
        entitlements.ultraOnlyAccount = { resolver.ultraOnlyAccount?.email }
        let dependencies = YourPodsApp.ultraOfferDependencies(
            settings: settings, subscriptions: subscriptions, entitlements: entitlements,
            ultraAccounts: resolver, currentFirebaseUID: { uid })
        return World(settings: settings, subscriptions: subscriptions, entitlements: entitlements, revenueCat: revenueCat,
                     server: AccountServer(), resolver: resolver, dependencies: dependencies)
    }

    // MARK: - The build channel and the active account

    /// The Buy rule and the active-account rule, through the live closures: a TestFlight build sells only to an account the server
    /// allows in the sandbox, an App Store build to an account whose sales are open, and only the Ultra account, signed in, is an
    /// active account: the active YourPods profile, or in Ultra-only mode the saved one the mode names
    /// beside a gPodder or Vault profile. With the mode absent a saved YourPods profile is no account (guard 5).
    func test_theLiveWiring_decidesBuyByChannelAndUltraAccount_table() async throws {
        let salesOpen = Self.offer(salesOpen: true, sandboxOk: false)
        let rows: [(name: String, profile: ServerProfile?, saved: [ServerProfile]?, ultraOnly: String?, channel: BuildChannel,
                    offer: AccountUltraOffer, uid: String?, account: String?, state: UltraOfferState)] = [
            ("TestFlight, sales open, sandbox not allowed", Self.yourPods, nil, nil, .testFlight,
             Self.offer(salesOpen: true, sandboxOk: false), "uid-a", "uid-a", .nothing),
            ("App Store, free and sales open", Self.yourPods, nil, nil, .appStore,
             Self.offer(salesOpen: true, sandboxOk: false), "uid-a", "uid-a", .buy),
            ("TestFlight, sandbox allowed", Self.yourPods, nil, nil, .testFlight,
             Self.offer(salesOpen: false, sandboxOk: true), "uid-a", "uid-a", .buy),
            ("development, sandbox not allowed", Self.yourPods, nil, nil, .development,
             Self.offer(salesOpen: true, sandboxOk: false), "uid-a", "uid-a", .nothing),
            ("a channel not yet known", Self.yourPods, nil, nil, .unknown,
             Self.offer(salesOpen: true, sandboxOk: true), "uid-a", "uid-a", .nothing),
            ("Vault active", Self.vault, nil, nil, .appStore, salesOpen, "uid-a", nil, .nothing),
            ("gPodder active", Self.gPodder, nil, nil, .appStore, salesOpen, "uid-a", nil, .nothing),
            ("no profile", nil, nil, nil, .appStore, salesOpen, "uid-a", nil, .nothing),
            ("YourPods active, signed out", Self.yourPods, nil, nil, .appStore, salesOpen, nil, nil, .nothing),
            // Ultra-only mode: the saved YourPods profile is the account, whatever syncs.
            ("gPodder active, Ultra-only", Self.gPodder, saved: [Self.gPodder, Self.yourPods], ultraOnly: Self.yourPods.id,
             .appStore, salesOpen, "uid-a", account: "uid-a", .buy),
            ("Vault active, Ultra-only", Self.vault, saved: [Self.vault, Self.yourPods], ultraOnly: Self.yourPods.id,
             .appStore, salesOpen, "uid-a", account: "uid-a", .buy),
            ("gPodder active, Ultra-only, Firebase signed out", Self.gPodder, saved: [Self.gPodder, Self.yourPods],
             ultraOnly: Self.yourPods.id, .appStore, salesOpen, nil, account: nil, .nothing),
            // The mode absent: a saved YourPods profile beside a gPodder or Vault one is no account (guard 5).
            ("gPodder active, YourPods saved, mode absent", Self.gPodder, saved: [Self.gPodder, Self.yourPods], ultraOnly: nil,
             .appStore, salesOpen, "uid-a", account: nil, .nothing),
            ("Vault active, YourPods saved, mode absent", Self.vault, saved: [Self.vault, Self.yourPods], ultraOnly: nil,
             .appStore, salesOpen, "uid-a", account: nil, .nothing),
        ]
        for row in rows {
            defaults.removePersistentDomain(forName: suiteName)
            let world = try await world(profile: row.profile, saved: row.saved, ultraOnly: row.ultraOnly, channel: row.channel,
                                        offer: row.offer, uid: row.uid)
            XCTAssertEqual(world.dependencies.activeAccountID(), row.account, row.name)
            XCTAssertEqual(world.dependencies.channel(), row.channel, row.name)
            let model = UltraOfferModel(dependencies: world.dependencies)
            await model.settingsAppeared()
            XCTAssertEqual(model.state, row.state, row.name)
            XCTAssertEqual(world.server.fetches, row.account == nil ? 0 : 1, "\(row.name): the offer is fetched only for an Ultra account")
            XCTAssertEqual(world.server.hits.filter { $0.host != Self.yourPodsHost }, [], "\(row.name): only the account's server is asked")
            XCTAssertEqual(UltraOnlyWire.violations(in: world.server.hits.map { ($0.method, $0.path) }), [],
                           "\(row.name): the offer asks only the Ultra allow-list's routes")
        }
    }

    /// The offer's active account needs the Ultra account's own Firebase session: in Ultra-only mode with
    /// Firebase signed in as another account (`needsSignIn`) there is no active account, so the offer shows nothing and fetches
    /// nothing, never "being confirmed" with nothing able to confirm it. With the mode absent the active YourPods profile keeps
    /// today's value, and a YourPods profile with a blank username is no account, whatever the mode names.
    func test_activeAccountID_needsTheUltraAccountsOwnSession_table() async throws {
        let salesOpen = Self.offer(salesOpen: true, sandboxOk: false)
        let blank = ServerProfile(name: "Blank", baseUrl: "https://sync.yourpods.app", username: "", profileType: .yourpodsPro)
        let rows: [(name: String, profile: ServerProfile, saved: [ServerProfile], ultraOnly: String?, signedInAs: String,
                    account: String?, state: UltraOfferState)] = [
            ("gPodder active, Ultra-only, Firebase signed in as another account", Self.gPodder, [Self.gPodder, Self.yourPods],
             Self.yourPods.id, "someone.else@example.com", nil, .nothing),
            ("control: gPodder active, Ultra-only, signed in as the account", Self.gPodder, [Self.gPodder, Self.yourPods],
             Self.yourPods.id, Self.username, "uid-a", .buy),
            ("mode absent, YourPods active: today's value", Self.yourPods, [Self.yourPods], nil, Self.username, "uid-a", .buy),
            ("mode absent, YourPods active, Firebase signed in as another account: today's value", Self.yourPods, [Self.yourPods], nil,
             "someone.else@example.com", "uid-a", .buy),
            ("blank-username YourPods active, mode absent", blank, [blank], nil, Self.username, nil, .nothing),
            ("blank-username YourPods active, mode names a saved YourPods profile", blank, [blank, Self.yourPods], Self.yourPods.id,
             Self.username, nil, .nothing),
        ]
        for row in rows {
            defaults.removePersistentDomain(forName: suiteName)
            let world = try await world(profile: row.profile, saved: row.saved, ultraOnly: row.ultraOnly, channel: .appStore,
                                        offer: salesOpen, signedInAs: row.signedInAs)
            XCTAssertEqual(world.dependencies.activeAccountID(), row.account, row.name)
            let model = UltraOfferModel(dependencies: world.dependencies)
            await model.settingsAppeared()
            XCTAssertEqual(model.state, row.state, row.name)
            XCTAssertEqual(world.server.fetches, row.account == nil ? 0 : 1, "\(row.name): the offer is fetched only for an Ultra account")
        }
    }

    /// A locked ("account pending") Ultra-only account may still buy Ultra, as a paused YourPods profile may: the
    /// offer's client ignores the lock, so `GET /account/ultra` is fetched and Buy can show. While it is locked no Ultra route
    /// (`/api/yourpods/ultra/*`) is sent: the Ultra and vote clients still refuse it.
    func test_aLockedUltraOnlyAccount_isOfferedUltra_andNoUltraRouteIsSent() async throws {
        let world = try await world(profile: Self.gPodder, saved: [Self.gPodder, Self.yourPods], ultraOnly: Self.yourPods.id,
                                    channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false))
        world.entitlements.recordAccountLocked(account: Self.username)
        XCTAssertTrue(world.entitlements.isAccountLocked(Self.username), "precondition: the Ultra-only account is locked")
        XCTAssertNotNil(world.resolver.ultraOnlyAccount, "precondition: the mode is in effect")
        XCTAssertNil(world.resolver.ultraAPI(), "locked: no Ultra client")
        XCTAssertNil(world.resolver.voteAPI(), "locked: no vote client")

        let model = UltraOfferModel(dependencies: world.dependencies)
        await model.settingsAppeared()

        XCTAssertEqual(world.server.fetches, 1, "the offer is fetched for the locked account")
        XCTAssertEqual(model.state, .buy, "and it resolves to an offer")
        XCTAssertEqual(world.server.hits.filter { $0.path.hasPrefix("/api/yourpods/ultra") }, [], "no Ultra route while locked")
        XCTAssertEqual(UltraOnlyWire.violations(in: world.server.hits.map { ($0.method, $0.path) }), [],
                       "only the Ultra allow-list's routes")
    }

    func test_isMac_isTheBuildsPlatform() async throws {
        let world = try await world(profile: Self.yourPods, channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false))
        #if os(macOS)
        XCTAssertTrue(world.dependencies.isMac)
        #else
        XCTAssertFalse(world.dependencies.isMac)
        #endif
    }

    // MARK: - The services each closure reads

    /// The price is RevenueCat's Ultra package, the session's Ultra is `ultraAdvisory`, RevenueCat's paid signal is
    /// `rcHasUltraEntitlement`, an applied answer goes through `applyServerSession`, and the storefront is the App Store client's.
    func test_theLiveClosures_readTheServicesTheyName() async throws {
        let world = try await world(profile: Self.yourPods, channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false))
        let dependencies = world.dependencies
        XCTAssertEqual(dependencies.ultraDisplayPrice(), "$1.00")
        let storefront = await dependencies.storefrontCountryCode()
        XCTAssertEqual(storefront, "USA")
        XCTAssertFalse(dependencies.sessionSaysUltra())
        XCTAssertFalse(dependencies.rcHasUltraEntitlement())

        world.revenueCat.setSnapshot(CustomerInfo(
            entitlements: EntitlementInfos(entitlements: [UltraPurchasePolicy.entitlementID: EntitlementInfo(
                identifier: UltraPurchasePolicy.entitlementID, isActive: true, willRenew: true, periodType: .normal, store: .appStore,
                productIdentifier: UltraPurchasePolicy.productID, isSandbox: true, ownershipType: .purchased)]),
            requestDate: Date(timeIntervalSince1970: 1_800_000_000), firstSeen: Date(timeIntervalSince1970: 1_700_000_000),
            originalAppUserId: "uid-a"))
        await world.subscriptions.refreshEntitlement()
        XCTAssertTrue(dependencies.rcHasUltraEntitlement(), "RevenueCat's snapshot")
        XCTAssertFalse(dependencies.sessionSaysUltra(), "which is never the session's Ultra")

        dependencies.applySession(try Self.session(ultra: true))
        XCTAssertTrue(world.subscriptions.ultraAdvisory, "an applied answer is the subscription manager's")
        XCTAssertTrue(dependencies.sessionSaysUltra())
    }

    // MARK: - The Ultra offering, retried once

    /// Through the live wiring: the `ultra` offering missed the launch fetch, so the first Settings appearance fetches it once more and
    /// the listener sees Buy; when the retry does not help either, a second appearance sends nothing more this launch.
    func test_aMissingOffering_isRetriedOncePerLaunch_throughTheLiveWiring() async throws {
        func offeringsCalls(_ world: World) -> Int { world.revenueCat.callLog.filter { $0 == "offerings" }.count }

        let helped = try await world(profile: Self.yourPods, channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false),
                                     ultraOffering: false)
        XCTAssertNil(helped.dependencies.ultraDisplayPrice(), "precondition: the launch fetch had no Ultra offering")
        helped.revenueCat.setOfferings(Self.offerings(withUltra: true))
        let model = UltraOfferModel(dependencies: helped.dependencies)
        await model.settingsAppeared()
        XCTAssertEqual(offeringsCalls(helped), 2, "the launch fetch and one retry")
        XCTAssertEqual(model.state, .buy)

        defaults.removePersistentDomain(forName: suiteName)
        let unhelped = try await world(profile: Self.yourPods, channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false),
                                       ultraOffering: false)
        let stillMissing = UltraOfferModel(dependencies: unhelped.dependencies)
        await stillMissing.settingsAppeared()
        await stillMissing.settingsAppeared()
        XCTAssertEqual(offeringsCalls(unhelped), 2, "one retry for the account in this launch, however often Settings appears")
        XCTAssertEqual(stillMissing.state, .nothing, "no price, no Buy")
    }

    // MARK: - The yearly plan

    /// Through the live wiring, end to end: the yearly price is the subscription manager's (both Ultra packages, found by product id),
    /// and Subscribe buys the plan the model hands the purchase closure. Yearly is bought by default when the server opens it and the
    /// store has it; monthly when the listener picks monthly, when the server's flag is absent, and when the `ultra` offering has no
    /// yearly package.
    func test_theLiveWiring_buysThePlanTheModelChooses_table() async throws {
        let saving = UltraYearlyPrice(display: "$8.50", savingPercent: 29)
        let yearly = "purchase(\(UltraPurchasePolicy.yearlyProductID))"
        let monthly = "purchase(\(UltraPurchasePolicy.productID))"
        let rows: [(name: String, flag: Bool?, yearlyPackage: Bool, picks: [UltraPlan], price: UltraYearlyPrice?, offers: Bool,
                    bought: String)] = [
            ("open, both packages: yearly by default", true, true, [], saving, true, yearly),
            ("open, both packages, monthly picked", true, true, [.monthly], saving, true, monthly),
            ("the flag absent, both packages", nil, true, [], saving, false, monthly),
            ("open, no yearly package", true, false, [], nil, false, monthly),
        ]
        for row in rows {
            defaults.removePersistentDomain(forName: suiteName)
            let world = try await world(profile: Self.yourPods, channel: .appStore,
                                        offer: Self.offer(salesOpen: true, sandboxOk: false, yearlyOpen: row.flag),
                                        ultraSession: true, yearlyOffering: row.yearlyPackage)
            XCTAssertEqual(world.dependencies.ultraYearlyPrice(), row.price, "\(row.name): the subscription manager's yearly price")
            let model = UltraOfferModel(dependencies: world.dependencies)
            await model.settingsAppeared()
            XCTAssertEqual(model.state, .buy, "\(row.name): precondition")
            for plan in row.picks { model.select(plan) }
            XCTAssertEqual(model.offersYearly, row.offers, row.name)

            await model.buy()
            await model.waitForConfirmationForTesting()

            XCTAssertEqual(world.revenueCat.callLog.filter { $0.hasPrefix("purchase(") }, [row.bought], row.name)
        }
    }

    // MARK: - Recording the purchase

    /// A completed purchase is recorded as `ProPaywallView.subscribe` records a Pro purchase, under the Ultra account: the key
    /// `EntitlementStore` keeps its purchase window by, not the Firebase uid the model passes. Here the account is the active YourPods
    /// profile. Run end to end: Settings loads the offer, Subscribe buys through RevenueCat, and the session's first answer confirms it.
    func test_recordPurchase_recordsTheUltraAccount_likeTheProSheet() async throws {
        let world = try await world(profile: Self.yourPods, channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false),
                                    ultraSession: true)
        let model = UltraOfferModel(dependencies: world.dependencies)
        await model.settingsAppeared()
        XCTAssertEqual(model.state, .buy, "precondition")

        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(world.revenueCat.callLog.filter { $0.hasPrefix("purchase(") }, ["purchase(\(UltraPurchasePolicy.productID))"])
        XCTAssertTrue(world.entitlements.isFinishingProPurchase(account: Self.username), "recorded under the profile's username")
        XCTAssertEqual(world.entitlements.records.accountVerdicts[EntitlementStore.accountKey(Self.username)], .unlocked)
        XCTAssertFalse(world.entitlements.isFinishingProPurchase(account: "uid-a"), "never under the uid")
        XCTAssertEqual(world.server.checks, 1, "the session's first answer confirmed it")
        XCTAssertNotEqual(world.entitlements.status, .locked, "control: with the YourPods profile syncing, its Pro does unlock sync")
    }

    /// In Ultra-only mode a gPodder profile syncs and the saved YourPods profile is the Ultra account. The purchase is recorded under
    /// that account, never under the gPodder login the old rule read (`settings.activeProfile?.username`), and it unlocks nothing of
    /// the gPodder profile's sync: `status` stays locked. Only the Ultra account's server is asked, and only its
    /// allow-list routes.
    func test_recordPurchase_inUltraOnlyMode_recordsTheUltraAccount_neverTheGPodderLogin() async throws {
        let world = try await world(profile: Self.gPodder, saved: [Self.gPodder, Self.yourPods], ultraOnly: Self.yourPods.id,
                                    channel: .appStore, offer: Self.offer(salesOpen: true, sandboxOk: false), ultraSession: true)
        let model = UltraOfferModel(dependencies: world.dependencies)
        await model.settingsAppeared()
        XCTAssertEqual(model.state, .buy, "precondition")

        await model.buy()
        await model.waitForConfirmationForTesting()

        XCTAssertEqual(world.revenueCat.callLog.filter { $0.hasPrefix("purchase(") }, ["purchase(\(UltraPurchasePolicy.productID))"])
        XCTAssertTrue(world.entitlements.isFinishingProPurchase(account: "listener@example.com"))
        XCTAssertEqual(world.entitlements.records.accountVerdicts["listener@example.com"], .unlocked, "the Ultra account's own record")
        XCTAssertNil(world.entitlements.records.accountVerdicts["user"], "never the gPodder login")
        XCTAssertFalse(world.entitlements.isFinishingProPurchase(account: "user"))
        XCTAssertEqual(world.entitlements.status, .locked, "the purchase did not unlock the gPodder profile's sync")
        XCTAssertEqual(world.server.checks, 1, "the session's first answer confirmed it")
        XCTAssertEqual(world.server.hits.filter { $0.host != Self.yourPodsHost }, [])
        XCTAssertEqual(UltraOnlyWire.violations(in: world.server.hits.map { ($0.method, $0.path) }), [])
    }

    /// With no Ultra account there is nothing to record under: a gPodder profile active and the mode absent records nothing, where the
    /// old rule filed the purchase under the gPodder login.
    func test_recordPurchase_withNoUltraAccount_recordsNothing() async throws {
        for (name, profile, saved) in [("gPodder, YourPods saved, mode absent", Self.gPodder, [Self.gPodder, Self.yourPods]),
                                       ("Vault", Self.vault, [Self.vault])] {
            defaults.removePersistentDomain(forName: suiteName)
            let world = try await world(profile: profile, saved: saved, channel: .appStore,
                                        offer: Self.offer(salesOpen: true, sandboxOk: false))
            world.dependencies.recordPurchase("uid-a")
            XCTAssertTrue(world.entitlements.records.accountVerdicts.isEmpty, name)
            XCTAssertFalse(world.entitlements.isFinishingProPurchase(account: "user"), name)
            XCTAssertFalse(world.entitlements.isFinishingProPurchase(account: "listener@example.com"), name)
        }
    }

    // MARK: - The app builds it this way

    /// `YourPodsApp.init` builds the live dependencies once, over the Ultra account resolver (its `accountAPI()` for the offer and the
    /// session check, its `account` for the active account, its email for the purchase record) and the signed-in Firebase uid. Nothing
    /// in the offer reaches for the active profile's client or login any more.
    func test_theApp_buildsTheLiveDependencies_overTheUltraAccountResolverAndTheFirebaseUID() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/YourPodsApp.swift")
        let app = String(SourceScanning.masked(try String(contentsOf: url, encoding: .utf8))).filter { !$0.isWhitespace }
        XCTAssertEqual(app.components(separatedBy: "Self.ultraOfferDependencies(").count - 1, 1, "built once")
        for part in [
            "Self.ultraOfferDependencies(settings:settings,subscriptions:subscriptions,entitlements:entitlements,ultraAccounts:ultraAccounts,"
                + "currentFirebaseUID:{FirebaseAuthProvider().currentUserID})",
            "offerAPI:{ultraAccounts.accountAPI()},sessionAPI:{ultraAccounts.accountAPI()},",
            "activeAccountID:{guardultraAccounts.account!=nil,!ultraAccounts.needsSignInelse{returnnil}returncurrentFirebaseUID()},",
            "recordPurchase:{[weakentitlements]_inguardletentitlements,letaccount=ultraAccounts.account?.emailelse{",
        ] {
            XCTAssertEqual(app.components(separatedBy: part).count - 1, 1, part)
        }
        XCTAssertFalse(app.contains("SyncClientFactory.accountClient("), "the offer's client is the resolver's, never the active profile's")
        XCTAssertFalse(app.contains("settings?.activeProfile?.username"), "the purchase is not recorded under the active profile's login")
    }
}

/// The Ultra account's server: answers `GET /account/ultra` and `POST /auth/session` and records every request (method, host, path),
/// so a row can say what was asked and where. The shape of `SessionRecordingURLProtocol` in `UltraOnlyLaunchSessionTests`, kept
/// private to this file because its answers are this file's.
private final class AccountServerProtocol: URLProtocol {
    /// One request as it reached the network layer.
    struct Hit: Equatable, Sendable {
        let method: String
        let host: String
        let path: String
    }

    private struct State: Sendable {
        var offer = Data("{}".utf8)
        var session = Data("{}".utf8)
        var hits: [Hit] = []
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var hits: [Hit] { state.withLock { $0.hits } }

    /// Forgets the requests and sets what the two routes answer.
    static func reset(offer: Data, session: Data) {
        state.withLock { $0 = State(offer: offer, session: session) }
    }

    /// A Pro client whose requests this protocol records and answers.
    static func client(baseUrl: String) -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountServerProtocol.self]
        return YourPodsProClient(baseUrl: baseUrl, authProvider: StubAuthProvider(), session: URLSession(configuration: config))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = Self.state.withLock { state -> Data in
            state.hits.append(Hit(method: method, host: url.host ?? "", path: path))
            switch (method, path) {
            case ("GET", "/account/ultra"): return state.offer
            case ("POST", "/auth/session"): return state.session
            default: return Data("{}".utf8)
            }
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
