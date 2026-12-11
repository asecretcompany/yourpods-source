import XCTest
import os
@testable import YourPods

/// The launch session check for an Ultra-only account: which account the app asks our server
/// about at launch, what it sends that account, and that a listener without the mode gets exactly today's check.
@MainActor
final class UltraOnlyLaunchSessionTests: XCTestCase {

    private static let yourPods = UltraOnlyWireWorld.yourPods
    private static let gPodder = UltraOnlyWireWorld.gPodder
    private static let vault = UltraOnlyWireWorld.vault

    /// The case a target is, without its payload.
    private enum Kind: Equatable { case wired, paused, ultraOnly, none }

    private static func kind(_ target: YourPodsApp.LaunchSessionTarget?) -> Kind {
        switch target {
        case .wired: .wired
        case .paused: .paused
        case .ultraOnly: .ultraOnly
        case nil: .none
        }
    }

    /// `world`'s resolver, as `UltraOnlyWireWorld.resolver()` builds it, with a lock state and the URL protocol its client uses.
    private static func resolver(_ world: UltraOnlyWireWorld, locked: Bool = false,
                                 protocolClass: URLProtocol.Type = RecordingURLProtocol.self) -> UltraAccountResolver {
        UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { world.active },
            savedProfiles: { world.saved },
            ultraOnlyProfileID: { world.mode },
            setUltraOnlyProfileID: { world.mode = $0 },
            wiredClient: { nil },
            signedInEmail: { world.signedIn },
            isAccountLocked: { _ in locked },
            makeClient: { profile in
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [protocolClass]
                return YourPodsProClient(baseUrl: profile.baseUrl ?? "", authProvider: StubAuthProvider(),
                                         session: URLSession(configuration: config))
            }))
    }

    /// `active` syncs, the YourPods profile is saved beside it, and no Ultra-only mode is stored: today.
    private static func modeAbsent(active: ServerProfile?) -> UltraOnlyWireWorld {
        UltraOnlyWireWorld(active: active, saved: [gPodder, vault, yourPods], mode: nil)
    }

    /// As `modeAbsent`, with the mode naming the YourPods profile.
    private static func modeStored(active: ServerProfile?) -> UltraOnlyWireWorld {
        UltraOnlyWireWorld(active: active, saved: [gPodder, vault, yourPods], mode: yourPods.id)
    }

    private static func signedOut(_ world: UltraOnlyWireWorld) -> UltraOnlyWireWorld {
        world.signedIn = nil
        return world
    }

    // MARK: - Which account the launch check asks

    func test_launchSessionTarget_table() {
        let proClient = UltraOnlyWireWorld.recordingClient(baseUrl: "https://sync.yourpods.app")
        let gPodderClient = GPodderClient(baseUrl: "https://cloud.example.com", username: "user", password: "pw", deviceId: "d")
        let rows: [(name: String, wired: (any SyncClient)?, attaches: Bool, paused: Bool, active: ServerProfile?,
                    world: UltraOnlyWireWorld?, locked: Bool, expected: Kind)] = [
            // Mode absent: today's three answers.
            ("a wired YourPods client", proClient, true, false, Self.yourPods, Self.modeAbsent(active: Self.yourPods), false, .wired),
            ("a paused YourPods profile", nil, true, true, Self.yourPods, Self.modeAbsent(active: Self.yourPods), false, .paused),
            ("a Mac test host attaches nothing", nil, false, true, Self.yourPods, Self.modeAbsent(active: Self.yourPods), false, .none),
            ("guard 5: gPodder with a YourPods profile saved", gPodderClient, true, false, Self.gPodder, Self.modeAbsent(active: Self.gPodder),
             false, .none),
            // Requirement (b): a Vault or gPodder profile, or none, without the mode makes no `/auth/session` call.
            ("(b) Vault, mode absent", nil, true, false, Self.vault, Self.modeAbsent(active: Self.vault), false, .none),
            ("(b) Vault paused, mode absent", nil, true, true, Self.vault, Self.modeAbsent(active: Self.vault), false, .none),
            ("(b) gPodder paused by the gate, mode absent", nil, true, true, Self.gPodder, Self.modeAbsent(active: Self.gPodder), false, .none),
            ("(b) no active profile, mode absent", nil, true, false, nil, Self.modeAbsent(active: nil), false, .none),
            ("(b) Vault, no resolver", nil, true, false, Self.vault, nil, false, .none),
            // The mode decides before `accountAPI()`, which without it would hand out a Pro client for the active YourPods profile.
            ("an unwired, unpaused YourPods profile, mode absent", nil, true, false, Self.yourPods, Self.modeAbsent(active: Self.yourPods),
             false, .none),
            // Ultra-only mode.
            ("gPodder, Ultra-only, signed in", gPodderClient, true, false, Self.gPodder, .ultraOnly(active: Self.gPodder), false, .ultraOnly),
            ("Vault, Ultra-only, signed in", nil, true, false, Self.vault, .ultraOnly(active: Self.vault), false, .ultraOnly),
            ("no active profile, Ultra-only, signed in", nil, true, false, nil, .ultraOnly(active: nil), false, .ultraOnly),
            ("gPodder, Ultra-only, signed out", gPodderClient, true, false, Self.gPodder, Self.signedOut(.ultraOnly(active: Self.gPodder)),
             false, .none),
            ("the gPodder pause is not this account's", nil, true, true, Self.gPodder, .ultraOnly(active: Self.gPodder), false, .ultraOnly),
            ("a Mac test host attaches nothing, Ultra-only", nil, false, false, Self.gPodder, .ultraOnly(active: Self.gPodder), false, .none),
            // Only a session answer clears a lock, so the launch check reaches a locked account.
            ("the Ultra-only account is locked", gPodderClient, true, false, Self.gPodder, .ultraOnly(active: Self.gPodder), true,
             .ultraOnly),
            // A mode stored while the YourPods profile is the active one is not in effect: today's two answers.
            ("mode stored, the active YourPods profile wired", proClient, true, false, Self.yourPods, Self.modeStored(active: Self.yourPods),
             false, .wired),
            ("mode stored, the active YourPods profile paused", nil, true, true, Self.yourPods, Self.modeStored(active: Self.yourPods),
             false, .paused),
        ]
        for row in rows {
            let resolver = row.world.map { Self.resolver($0, locked: row.locked) }
            let target = YourPodsApp.launchSessionTarget(wired: row.wired, attachesSyncProfile: row.attaches,
                                                         isSyncPaused: row.paused, activeProfile: row.active,
                                                         ultraAccounts: resolver)
            XCTAssertEqual(Self.kind(target), row.expected, row.name)
            switch target {
            case .wired(let client):
                XCTAssertTrue(client === proClient, "\(row.name): the wired client itself")
            case .ultraOnly(let api):
                XCTAssertTrue(api is UltraAccountClient, "\(row.name): the Ultra-only facade, never a Pro client")
            case .paused, nil:
                break
            }
        }
    }

    // MARK: - What the Ultra-only check sends

    func test_theUltraOnlyCheck_sendsOnlyTheSession_andIdentifiesRevenueCat() async throws {
        for (name, active) in [("gPodder", Self.gPodder), ("Vault", Self.vault)] {
            SessionRecordingURLProtocol.reset()
            let resolver = Self.resolver(.ultraOnly(active: active), protocolClass: SessionRecordingURLProtocol.self)
            let api = try XCTUnwrap(resolver.accountAPI(), name)
            XCTAssertTrue(api is UltraAccountClient, "precondition, \(name): the Ultra-only facade")
            let revenueCat = RevenueCatSessionFake()
            let subscriptions = SubscriptionManager(configureClient: { _ in revenueCat },
                                                    currentFirebaseUID: { SessionRecordingURLProtocol.firebaseUid })
            subscriptions.isUltraOnlyAccount = { email in
                resolver.ultraOnlyAccount.map { EntitlementStore.isSameAccount(email, as: $0.email) } ?? false
            }
            var verdicts = 0
            subscriptions.onServerVerdict = { _, _ in verdicts += 1 }

            try await YourPodsApp.runUltraOnlySessionCheck(api: api, subscriptions: subscriptions)
            await subscriptions.waitForPendingIdentityTransitionForTesting()

            let requests = SessionRecordingURLProtocol.requests
            XCTAssertEqual(requests.map { "\($0.method) \($0.path)" }, ["POST /auth/session"],
                           "\(name): the session only; never `POST /auth/sync-unlock`")
            XCTAssertEqual(UltraOnlyWire.violations(in: requests.map { ($0.method, $0.path) }), [], name)
            XCTAssertEqual(Set(requests.map(\.host)), ["sync.yourpods.app"], "\(name): asked of the Ultra account's server")
            XCTAssertTrue(revenueCat.callLog.contains("logIn(\(SessionRecordingURLProtocol.firebaseUid))"),
                          "\(name): RevenueCat is identified by the session's Firebase UID: \(revenueCat.callLog)")
            XCTAssertTrue(subscriptions.ultraAdvisory, "\(name): the session's Ultra flag is applied")
            XCTAssertEqual(verdicts, 0, "\(name): the Ultra-only account's Pro verdict is never filed for the active profile")
        }
    }

    // MARK: - The launch function

    func test_refreshProEntitlementOnLaunch_usesTheTarget_andSkipsTheProofForUltraOnly() throws {
        let app = try Self.appCode()
        let refresh = try Self.body(of: "private func refreshProEntitlementOnLaunch() async {", in: app)
        let switchAt = try XCTUnwrap(refresh.range(of: "switch Self.launchSessionTarget("),
                                     "the launch check switches over `launchSessionTarget`")
        let arms = try Self.body(of: "switch Self.launchSessionTarget(", in: String(refresh[switchAt.lowerBound...]))
        let afterSwitch = String(refresh[switchAt.lowerBound...].dropFirst(arms.count))

        let ultraArm = try Self.arm("case .ultraOnly", in: arms)
        XCTAssertTrue(ultraArm.contains("Self.runUltraOnlySessionCheck("), ultraArm)
        XCTAssertTrue(ultraArm.contains("return"), "the Ultra-only arm never falls through to the proof")
        XCTAssertTrue(try Self.arm("case nil", in: arms).contains("return"), "no target: nothing to check")
        XCTAssertFalse(arms.contains("sendProofIfNeeded"), "no arm sends a proof")
        XCTAssertEqual(afterSwitch.components(separatedBy: "sendProofIfNeeded(").count - 1, 1,
                       "the proof is sent once, after the switch: only the wired and paused arms reach it")

        let check = try Self.body(of: "static func runUltraOnlySessionCheck(", in: app)
        XCTAssertTrue(check.contains("validateSession()"))
        XCTAssertFalse(check.contains("sendProofIfNeeded"), "an Ultra-only account never carries a Sync Unlock proof")
        XCTAssertFalse(check.contains("submitSyncUnlockProof"))
    }

    // MARK: - Requirement (a): a Firebase sign-out reaches the resolver

    /// Every Firebase sign-out site calls `SubscriptionManager.signOut()` on the next line; its hook tells the resolver, which fires
    /// only while the mode is in effect.
    func test_aSignOut_reachesTheResolver_onlyWhileTheModeIsInEffect() {
        let rows: [(name: String, world: UltraOnlyWireWorld, expected: [UltraAccountResolver.Change])] = [
            ("gPodder, Ultra-only", .ultraOnly(active: Self.gPodder), [.accountState]),
            ("Vault, Ultra-only", .ultraOnly(active: Self.vault), [.accountState]),
            ("gPodder, mode absent", Self.modeAbsent(active: Self.gPodder), []),
            ("Vault, mode absent", Self.modeAbsent(active: Self.vault), []),
            ("the active YourPods profile", Self.modeAbsent(active: Self.yourPods), []),
        ]
        for row in rows {
            let resolver = Self.resolver(row.world)
            var changes: [UltraAccountResolver.Change] = []
            resolver.onChange = { changes.append($0) }
            let subscriptions = SubscriptionManager(configureClient: { _ in RevenueCatSessionFake() }, currentFirebaseUID: { nil })
            subscriptions.onSignedOut = { resolver.noteAccountStateChanged() }   // as `YourPodsApp.init` wires it
            row.world.signedIn = nil

            subscriptions.signOut()

            XCTAssertEqual(changes, row.expected, row.name)
        }
    }

    // MARK: - A locked Ultra-only account

    /// While the account is locked, nothing but the launch session check reaches our server: no Ultra route from any store entry
    /// point, and no Ultra or vote client handed out. The account client is (a pending account may buy Ultra, so
    /// the offer may ask `GET /account/ultra`), and nothing here asks it. A `pending` answer keeps the lock.
    func test_aLockedUltraOnlyAccount_sendsOnlyTheLaunchSessionCheck() async throws {
        SessionRecordingURLProtocol.reset(answering: SessionRecordingURLProtocol.pendingSession)
        let chain = try LockChain()
        defer { chain.removeSuite() }
        XCTAssertTrue(chain.rig.store.isEnabled, "precondition: Ultra is on")
        chain.entitlements.recordAccountLocked(account: UltraOnlyWireWorld.email)
        XCTAssertTrue(chain.entitlements.isAccountLocked(UltraOnlyWireWorld.email), "precondition: the account is locked")
        XCTAssertFalse(chain.rig.store.isEnabled, "precondition: a locked account has no Ultra")

        guard case .ultraOnly(let api) = chain.target() else { return XCTFail("the launch check reaches the locked account") }
        XCTAssertTrue(api is UltraAccountClient, "the Ultra-only facade")
        try await YourPodsApp.runUltraOnlySessionCheck(api: api, subscriptions: chain.subscriptions)
        let subject = try chain.rig.subject()
        for entryPoint in DrivenEntryPoint.allCases {
            await entryPoint.run(on: chain.rig.store, subject: subject)
        }
        chain.rig.scheduler.kick()
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(SessionRecordingURLProtocol.requests.map { "\($0.method) \($0.path)" }, ["POST /auth/session"],
                       "only the session check left the device")
        XCTAssertTrue(chain.entitlements.isAccountLocked(UltraOnlyWireWorld.email), "a pending answer keeps the lock")
        XCTAssertNil(chain.resolver.ultraAPI())
        XCTAssertNil(chain.resolver.voteAPI())
        XCTAssertTrue(chain.resolver.accountAPI() is UltraAccountClient, "the account routes reach a locked account, as the session check does")
        XCTAssertFalse(chain.rig.store.isEnabled)
    }

    /// The launch check of a locked account whose session now answers unlocked (Pro, Ultra) clears the lock, and Ultra is back.
    func test_aLockedUltraOnlyAccount_whoseSessionAnswersUnlocked_isUsableAgain() async throws {
        SessionRecordingURLProtocol.reset()
        let chain = try LockChain()
        defer { chain.removeSuite() }
        chain.entitlements.recordAccountLocked(account: UltraOnlyWireWorld.email)
        XCTAssertFalse(chain.rig.store.isEnabled, "precondition: a locked account has no Ultra")
        XCTAssertNil(chain.resolver.ultraAPI(), "precondition")

        guard case .ultraOnly(let api) = chain.target() else { return XCTFail("the launch check reaches the locked account") }
        try await YourPodsApp.runUltraOnlySessionCheck(api: api, subscriptions: chain.subscriptions)

        XCTAssertEqual(SessionRecordingURLProtocol.requests.first.map { "\($0.method) \($0.path)" }, "POST /auth/session")
        XCTAssertFalse(chain.entitlements.isAccountLocked(UltraOnlyWireWorld.email), "the session's tier cleared the lock")
        XCTAssertNotNil(chain.resolver.ultraAPI(), "the account has its Ultra client again")
        XCTAssertTrue(chain.rig.store.isEnabled, "Ultra is back on")
    }

    // MARK: - The sign-out convention

    /// The Firebase sign-out sites at this commit: each is followed by `SubscriptionManager.signOut()`, whose `onSignedOut` hook is
    /// how the Ultra account resolver hears of the sign-out.
    ///
    /// `ProfileSelectionView.swift` holds two: Delete My Account's, and the one `removeProfiles` hands to `UltraDeviceState.retire`
    /// when the profile removed is the Ultra-only account's. `retire` itself calls the closure it is given
    /// (`await signOut()`, no receiver), so `UltraDeviceState.swift` is not a site.
    private static let firebaseSignOutSites: [String: Int] = [
        "YourPods/YourPods/Views/ProfileSelectionView.swift": 2,
        "YourPods/YourPods/Views/ChangePasswordView.swift": 2,
        "YourPods/YourPods/Views/OnboardingView.swift": 1,
        "YourPods/YourPods/Services/Sync/SyncSetupConnector.swift": 2,
    ]
    private static let productionRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication",
                                          "YourPodsMenuBarKit"]
    /// The Firebase SDK call inside the provider's own `signOut()`: the implementation, not a site.
    private static let signOutImplementation = "YourPods/YourPods/Networking/FirebaseAuthProvider.swift"

    func test_everyFirebaseSignOut_isFollowedBySubscriptionManagerSignOut() throws {
        var sites: [String: Int] = [:]
        var unpaired: [String] = []
        for file in try SourceScanning.swiftSources(under: Self.productionRoots) where file.path != Self.signOutImplementation {
            let scan = Self.signOutScan(file.text)
            if scan.sites > 0 { sites[file.path] = scan.sites }
            unpaired += scan.unpaired.map { "\(file.path) \($0)" }
        }
        XCTAssertEqual(unpaired, [], "a Firebase sign-out not followed by `SubscriptionManager.signOut()` never reaches the Ultra resolver")
        XCTAssertEqual(sites, Self.firebaseSignOutSites, "a Firebase sign-out site was added or removed: check it calls `signOut()` next")
    }

    /// Control: the scan sees every spelling, pairs only the next statement, and ignores comments and the manager's own call.
    func test_theSignOutScan_flagsAPlantedUnpairedSignOut() {
        let rows: [(source: String, sites: Int, unpaired: Int)] = [
            ("await FirebaseAuthProvider().signOut()\n    subscriptionManager.signOut()", 1, 0),
            ("await current.auth.signOut()\n\n    subscriptions.signOut()", 1, 0),
            ("await auth.signOut()\n    logger.info(\"x\")\n    subscriptions.signOut()", 1, 1),
            ("try? Auth.auth().signOut()", 1, 1),
            ("await authProvider.signOut()\n}", 1, 1),
            ("subscriptionManager.signOut()", 0, 0),
            ("// await auth.signOut()", 0, 0),
        ]
        for row in rows {
            let scan = Self.signOutScan(row.source)
            XCTAssertEqual(scan.sites, row.sites, row.source)
            XCTAssertEqual(scan.unpaired.count, row.unpaired, row.source)
        }
    }

    /// Every `signOut()` call whose receiver is not the SubscriptionManager, and those whose next code line is not
    /// `subscriptionManager.signOut()` / `subscriptions.signOut()`.
    private static func signOutScan(_ source: String) -> (sites: Int, unpaired: [String]) {
        let lines = String(SourceScanning.masked(source)).components(separatedBy: "\n")
        let managerSignOut = #"^\s*(?:self\.)?(?:subscriptionManager|subscriptions)\??\.signOut\(\)\s*$"#
        var sites = 0
        var unpaired: [String] = []
        for (index, line) in lines.enumerated() where line.contains(".signOut()") {
            guard line.range(of: managerSignOut, options: .regularExpression) == nil else { continue }
            sites += 1
            let next = lines[(index + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if next?.range(of: managerSignOut, options: .regularExpression) == nil {
                unpaired.append("line \(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        return (sites, unpaired)
    }

    // MARK: - Helpers

    private enum ScanError: Error { case unclosed(String) }

    /// `YourPodsApp.swift` with comments and string text blanked.
    private static func appCode() throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("YourPods/YourPods/YourPodsApp.swift"), encoding: .utf8)
        return String(SourceScanning.masked(source))
    }

    /// The text from `signature` through its closing brace, found by counting braces (strings and comments are blanked).
    private static func body(of signature: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: signature), "no `\(signature)`")
        let open = try XCTUnwrap(text[start.lowerBound...].firstIndex(of: "{"), "`\(signature)` has no body")
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 { return String(text[start.lowerBound...index]) }
            }
            index = text.index(after: index)
        }
        throw ScanError.unclosed(signature)
    }

    /// One `case` arm of a switch body: from `label` to the next `case ` or `default:` or the switch's end.
    private static func arm(_ label: String, in arms: String) throws -> String {
        let start = try XCTUnwrap(arms.range(of: label), "no `\(label)` arm")
        let rest = arms[start.upperBound...]
        let end = [rest.range(of: "case ")?.lowerBound, rest.range(of: "default:")?.lowerBound].compactMap { $0 }.min() ?? rest.endIndex
        return String(rest[..<end])
    }
}

/// Records every request (method, host, path) and answers `POST /auth/session` with a real session for the Ultra account (Pro
/// and Ultra), everything else with `{}`. Kept apart from `RecordingURLProtocol`, whose `{}` answers other tests rely on.
private final class SessionRecordingURLProtocol: URLProtocol {
    struct Request: Equatable, Sendable {
        let method: String
        let host: String
        let path: String
    }

    static let firebaseUid = "uid-ultra-account"
    static let recorded = OSAllocatedUnfairLock<[Request]>(initialState: [])
    static var requests: [Request] { recorded.withLock { $0 } }
    /// Clears the record and sets what `/auth/session` answers.
    static func reset(answering session: Data = proUltraSession) {
        recorded.withLock { $0.removeAll() }
        answer.withLock { $0 = session }
    }

    /// The account with Pro and Ultra.
    static let proUltraSession = Data(#"{"user": {"id": "u1", "email": "Listener@Example.com", "firebaseUid": "\#(firebaseUid)"}, "accountTier": "pro", "isPro": true, "ultra": true}"#.utf8)
    /// The account still pending: the gate locks it.
    static let pendingSession = Data(#"{"user": {"id": "u1", "email": "Listener@Example.com", "firebaseUid": "\#(firebaseUid)"}, "accountTier": "pending", "isPro": false, "ultra": false}"#.utf8)
    private static let answer = OSAllocatedUnfairLock<Data>(initialState: proUltraSession)

    /// A Pro client whose requests this protocol records and answers.
    static func client(baseUrl: String) -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionRecordingURLProtocol.self]
        return YourPodsProClient(baseUrl: baseUrl, authProvider: StubAuthProvider(), session: URLSession(configuration: config))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        let entry = Request(method: method, host: request.url?.host ?? "", path: path)
        Self.recorded.withLock { $0.append(entry) }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let session = Self.answer.withLock { $0 }
        client?.urlProtocol(self, didLoad: method == "POST" && path == "/auth/session" ? session : Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The objects the launch check of a locked Ultra-only account runs through, wired as `YourPodsApp.init` wires them: the gate's lock
/// read by the resolver, the session's tier recorded by the gate, a gate change and the session's Ultra flag heard by the store.
/// The resolver's client answers through `SessionRecordingURLProtocol`.
@MainActor
private final class LockChain {
    let world: UltraOnlyWireWorld
    let suite: String
    let defaults: UserDefaults
    let entitlements: EntitlementStore
    let subscriptions: SubscriptionManager
    let resolver: UltraAccountResolver
    let rig: StoreRig

    init() throws {
        suite = "UltraOnlyLaunchSessionTests.lock.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let world = UltraOnlyWireWorld.ultraOnly(active: UltraOnlyWireWorld.gPodder)
        self.world = world
        let entitlements = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore,
                                            build: "26.11.0(1)")
        let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { world.active },
            savedProfiles: { world.saved },
            ultraOnlyProfileID: { world.mode },
            setUltraOnlyProfileID: { world.mode = $0 },
            wiredClient: { nil },
            signedInEmail: { world.signedIn },
            isAccountLocked: { [weak entitlements] in entitlements?.isAccountLocked($0) ?? false },
            makeClient: { SessionRecordingURLProtocol.client(baseUrl: $0.baseUrl ?? "") }))
        let subscriptions = SubscriptionManager(configureClient: { _ in RevenueCatSessionFake() },
                                                currentFirebaseUID: { SessionRecordingURLProtocol.firebaseUid })
        let rig = try StoreRig(api: { resolver.ultraAPI() })
        let store = rig.store
        subscriptions.isUltraOnlyAccount = { email in
            resolver.ultraOnlyAccount.map { EntitlementStore.isSameAccount(email, as: $0.email) } ?? false
        }
        subscriptions.onAccountTier = { [weak entitlements] tier, isPro, account in
            entitlements?.recordAccountTier(tier, isPro: isPro, account: account)
        }
        subscriptions.onUltraAdvisoryChanged = { [weak store] isUltra, account in store?.advisoryDidChange(isUltra: isUltra, account: account) }
        entitlements.onSyncAccessChanged = { resolver.noteAccountStateChanged() }
        resolver.onChange = { [weak store] _ in store?.reevaluate() }
        store.accountDidChange(to: resolver.accountKey)
        store.advisoryDidChange(isUltra: true, account: resolver.accountKey)
        self.entitlements = entitlements
        self.subscriptions = subscriptions
        self.resolver = resolver
        self.rig = rig
    }

    /// The launch target, as `refreshProEntitlementOnLaunch` asks for it with the gPodder profile unwired.
    func target() -> YourPodsApp.LaunchSessionTarget? {
        YourPodsApp.launchSessionTarget(wired: nil, attachesSyncProfile: true, isSyncPaused: false, activeProfile: world.active,
                                        ultraAccounts: resolver)
    }

    func removeSuite() {
        defaults.removePersistentDomain(forName: suite)
        rig.removeSuite()
    }
}
