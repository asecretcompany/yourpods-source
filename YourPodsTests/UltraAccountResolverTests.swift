import XCTest
@testable import YourPods

/// Who the Ultra account is, and what may be called on it.
///
/// The resolver reads the world through closures, so every row here builds a `World` of plain values: the active profile, the
/// saved profiles, the stored mode, the wired sync client, the signed-in Firebase email and the locked accounts.
@MainActor
final class UltraAccountResolverTests: XCTestCase {

    // MARK: - Fixtures (as in UltraOfferWiringTests)

    private static let username = "Listener@Example.com"
    private static let email = "listener@example.com"
    private static let yourPods = ServerProfile(name: "YourPods", baseUrl: "https://sync.yourpods.app", username: username,
                                                profileType: .yourpodsPro)
    private static let gPodder = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example.com", username: "user",
                                               profileType: .gpodder)
    private static let vault = ServerProfile(name: "On this device")
    /// A gPodder profile on our own server's `/api/2`: the excluded combination (planner's call 3).
    private static let ownServerGPodder = ServerProfile(name: "Own server", baseUrl: "https://SYNC.yourpods.app/api/2",
                                                        username: "user", profileType: .gpodder)
    /// YourPods profiles with a blank username: no account, under either rule (the gate reads a blank account as none too).
    private static let blankYourPods = ServerProfile(name: "Blank", baseUrl: "https://sync.yourpods.app", username: "",
                                                     profileType: .yourpodsPro)
    private static let whitespaceYourPods = ServerProfile(name: "Spaces", baseUrl: "https://sync.yourpods.app", username: "  \n",
                                                          profileType: .yourpodsPro)
    /// A second saved YourPods account, for the "a YourPods profile is active" rows.
    private static let otherYourPods = ServerProfile(name: "YourPods 2", baseUrl: "https://sync.yourpods.app",
                                                     username: "second@example.com", profileType: .yourpodsPro)

    /// Whether `a` holds the very object `b` (nil holds nothing).
    private static func same(_ a: Any?, _ b: Any?) -> Bool {
        guard let a, let b else { return false }
        return (a as AnyObject) === (b as AnyObject)
    }

    private static func proClient() -> YourPodsProClient {
        YourPodsProClient(baseUrl: "https://sync.yourpods.app", authProvider: StubAuthProvider())
    }

    /// Everything the resolver reads, as mutable values, with counters on the reads the hot path must not make.
    @MainActor private final class World {
        var active: ServerProfile?
        var saved: [ServerProfile]
        var mode: String?
        var wired: (any SyncClient)?
        var signedIn: String? = UltraAccountResolverTests.email
        var locked: Set<String> = []

        var activeReads = 0
        var savedReads = 0
        /// Every client `makeClient` built, in order.
        var built: [YourPodsProClient] = []

        init(active: ServerProfile?, saved: [ServerProfile] = [], mode: String? = nil) {
            self.active = active
            self.saved = saved
            self.mode = mode
        }

        /// The closures hold the world strongly (it holds nothing back), so a resolver built from a temporary world can read it.
        var dependencies: UltraAccountResolver.Dependencies {
            UltraAccountResolver.Dependencies(
                activeProfile: { [self] in activeReads += 1; return active },
                savedProfiles: { [self] in savedReads += 1; return saved },
                ultraOnlyProfileID: { [self] in mode },
                setUltraOnlyProfileID: { [self] in mode = $0 },
                wiredClient: { [self] in wired },
                signedInEmail: { [self] in signedIn },
                isAccountLocked: { [self] in locked.contains($0) },
                makeClient: { [self] profile in
                    let client = YourPodsProClient(baseUrl: profile.baseUrl ?? "", authProvider: StubAuthProvider())
                    built.append(client)
                    return client
                })
        }

        func resolver() -> UltraAccountResolver { UltraAccountResolver(dependencies: dependencies) }
    }

    // MARK: - Who the Ultra account is

    func test_account_table() {
        let yp = Self.yourPods
        let rows: [(name: String, active: ServerProfile?, saved: [ServerProfile], mode: String?, expected: UltraAccount?)] = [
            ("YourPods active, mode absent", yp, [yp, Self.gPodder], nil,
             UltraAccount(profileID: yp.id, email: Self.email, binding: .syncProfile)),
            ("YourPods active, mode names it: the active rule wins, never Ultra-only", yp, [yp, Self.gPodder], yp.id,
             UltraAccount(profileID: yp.id, email: Self.email, binding: .syncProfile)),
            ("gPodder active, YourPods saved, mode absent: today's behaviour (guard 5)", Self.gPodder, [Self.gPodder, yp], nil, nil),
            ("gPodder active, YourPods saved, mode names it", Self.gPodder, [Self.gPodder, yp], yp.id,
             UltraAccount(profileID: yp.id, email: Self.email, binding: .ultraOnly)),
            ("Vault active, YourPods saved, mode names it", Self.vault, [Self.vault, yp], yp.id,
             UltraAccount(profileID: yp.id, email: Self.email, binding: .ultraOnly)),
            ("gPodder active, mode names a profile that is gone", Self.gPodder, [Self.gPodder, yp], "gone", nil),
            ("gPodder active, mode names the gPodder profile", Self.gPodder, [Self.gPodder, yp], Self.gPodder.id, nil),
            ("own-server gPodder active, mode names YourPods: excluded", Self.ownServerGPodder, [Self.ownServerGPodder, yp], yp.id, nil),
            ("another YourPods profile active, mode names YourPods: the active one is the account",
             Self.otherYourPods, [Self.otherYourPods, yp], yp.id,
             UltraAccount(profileID: Self.otherYourPods.id, email: "second@example.com", binding: .syncProfile)),
            ("YourPods active with a blank username: no account", Self.blankYourPods, [Self.blankYourPods], nil, nil),
            ("YourPods active with a whitespace username: no account", Self.whitespaceYourPods, [Self.whitespaceYourPods], nil, nil),
            // An active YourPods profile ends resolution, with or without an account: never the Ultra-only rule.
            ("blank-username YourPods profile active, mode names another valid saved YourPods profile: no account",
             Self.blankYourPods, [Self.blankYourPods, yp], yp.id, nil),
            ("whitespace-username YourPods profile active, mode names another valid saved YourPods profile: no account",
             Self.whitespaceYourPods, [Self.whitespaceYourPods, yp], yp.id, nil),
            ("gPodder active, mode names a blank-username YourPods profile: no account",
             Self.gPodder, [Self.gPodder, Self.blankYourPods], Self.blankYourPods.id, nil),
            ("gPodder active, mode names a whitespace-username YourPods profile: no account",
             Self.gPodder, [Self.gPodder, Self.whitespaceYourPods], Self.whitespaceYourPods.id, nil),
            ("no profile, mode absent", nil, [], nil, nil),
            ("no active profile, mode names a saved YourPods profile", nil, [yp], yp.id,
             UltraAccount(profileID: yp.id, email: Self.email, binding: .ultraOnly)),
        ]
        for row in rows {
            let world = World(active: row.active, saved: row.saved, mode: row.mode)
            let resolver = world.resolver()
            XCTAssertEqual(resolver.account, row.expected, row.name)
            XCTAssertEqual(resolver.accountKey, row.expected?.email, "\(row.name): the account key is the account's email")
            XCTAssertEqual(resolver.ultraOnlyAccount, row.expected?.binding == .ultraOnly ? row.expected : nil,
                           "\(row.name): ultraOnlyAccount is the account only while the mode is in effect")
        }
    }

    func test_isExcluded_isSameHost_forAGPodderProfileOnly_caseInsensitively() {
        XCTAssertTrue(UltraAccountResolver.isExcluded(active: Self.ownServerGPodder, ultra: Self.yourPods))
        let gpodderNetOnOurHost = ServerProfile(name: "net", baseUrl: "https://sync.YourPods.app", username: "u", profileType: .gpodderNet)
        XCTAssertTrue(UltraAccountResolver.isExcluded(active: gpodderNetOnOurHost, ultra: Self.yourPods))
        XCTAssertFalse(UltraAccountResolver.isExcluded(active: Self.gPodder, ultra: Self.yourPods), "another host")
        XCTAssertFalse(UltraAccountResolver.isExcluded(active: Self.vault, ultra: Self.yourPods), "Vault has no server")
        XCTAssertFalse(UltraAccountResolver.isExcluded(active: nil, ultra: Self.yourPods), "no active profile")
        XCTAssertFalse(UltraAccountResolver.isExcluded(active: Self.otherYourPods, ultra: Self.yourPods),
                       "a YourPods profile is not the gPodder exclusion")
    }

    /// Addresses as a profile may hold them: a missing scheme is read as `https://`; an address with no readable host
    /// never excludes (the combination cannot be shown to share a server).
    func test_isExcluded_readsSchemelessAddresses_andNeverExcludesAnUnreadableOne() {
        func gpodder(_ baseUrl: String) -> ServerProfile {
            ServerProfile(name: "g", baseUrl: baseUrl, username: "user", profileType: .gpodder)
        }
        func yourPods(_ baseUrl: String) -> ServerProfile {
            ServerProfile(name: "y", baseUrl: baseUrl, username: Self.username, profileType: .yourpodsPro)
        }
        let rows: [(name: String, active: ServerProfile, ultra: ServerProfile, expected: Bool)] = [
            ("scheme-less gPodder address on our host", gpodder("SYNC.yourpods.app/api/2"), Self.yourPods, true),
            ("scheme-less YourPods address", Self.ownServerGPodder, yourPods("sync.yourpods.app"), true),
            ("both scheme-less", gpodder("sync.yourpods.app"), yourPods("sync.yourpods.app"), true),
            ("scheme-less on another host", gpodder("cloud.example.com"), Self.yourPods, false),
            ("unreadable gPodder address", gpodder("https://sync yourpods app"), Self.yourPods, false),
            ("unreadable YourPods address", Self.ownServerGPodder, yourPods("https://sync yourpods app"), false),
            ("empty gPodder address", gpodder(""), Self.yourPods, false),
            ("empty YourPods address", Self.ownServerGPodder, yourPods(""), false),
        ]
        for row in rows {
            XCTAssertEqual(UltraAccountResolver.isExcluded(active: row.active, ultra: row.ultra), row.expected, row.name)
        }
    }

    // MARK: - What may be called on it

    func test_syncProfileBinding_handsOutTheWiredClient_asToday() async {
        let world = World(active: Self.yourPods, saved: [Self.yourPods])
        let wired = Self.proClient()
        world.wired = wired
        let resolver = world.resolver()
        XCTAssertTrue(Self.same(resolver.ultraAPI(), wired), "ultraAPI is the wired client itself")
        XCTAssertTrue(Self.same(resolver.voteAPI(), wired), "voteAPI is the wired client itself")
        XCTAssertTrue(Self.same(resolver.accountAPI(), wired), "accountAPI is the wired client, as SyncClientFactory.accountClient gives it")
        XCTAssertEqual(world.built.count, 0, "no facade is built for the active YourPods profile")

        world.wired = nil   // paused by the Sync Unlock gate
        XCTAssertNil(resolver.ultraAPI(), "a paused YourPods profile has no Ultra client today")
        XCTAssertNil(resolver.voteAPI())
        XCTAssertNotNil(resolver.accountAPI(), "the account routes are built for the call while paused, as today")
        XCTAssertFalse(resolver.accountAPI() is UltraAccountClient)
        XCTAssertEqual(world.built.count, 0)
        XCTAssertFalse(resolver.needsSignIn, "the mode is not in effect")
    }

    /// The hot-path shortcut must not bypass rule 1: a paused active YourPods profile with the mode naming a second saved one
    /// is the active profile's account, so no facade.
    func test_pausedActiveYourPods_withTheModeNamingAnotherProfile_handsOutNoFacade() {
        let world = World(active: Self.otherYourPods, saved: [Self.otherYourPods, Self.yourPods], mode: Self.yourPods.id)
        let resolver = world.resolver()
        XCTAssertNil(resolver.ultraAPI())
        XCTAssertNil(resolver.voteAPI())
        XCTAssertFalse(resolver.accountAPI() is UltraAccountClient)
        XCTAssertNil(resolver.ultraOnlyAccount)
        XCTAssertEqual(world.built.count, 0, "no Ultra-only client is built while a YourPods profile is active")
    }

    /// An active YourPods profile with a blank username is no account, and with the mode naming another saved YourPods profile it is
    /// still no account: the clients are the ones the mode absent gives (its own wired client, or none while paused), never the
    /// Ultra-only facade, and no account key names another account.
    func test_aBlankUsernameActiveYourPodsProfile_neverFallsThroughToTheMode() {
        for active in [Self.blankYourPods, Self.whitespaceYourPods] {
            let name = "username \(String(reflecting: active.username ?? ""))"
            let world = World(active: active, saved: [active, Self.yourPods], mode: Self.yourPods.id)
            let resolver = world.resolver()
            XCTAssertNil(resolver.account, name)
            XCTAssertNil(resolver.accountKey, "\(name): no account key, so nothing is filed under another account")
            XCTAssertNil(resolver.ultraOnlyAccount, name)
            XCTAssertFalse(resolver.needsSignIn, name)

            let wired = Self.proClient()
            world.wired = wired
            XCTAssertTrue(Self.same(resolver.ultraAPI(), wired), "\(name): its own wired client, as with the mode absent")
            XCTAssertTrue(Self.same(resolver.voteAPI(), wired), name)

            world.wired = nil   // paused by the Sync Unlock gate
            XCTAssertNil(resolver.ultraAPI(), "\(name): paused, no Ultra client, as with the mode absent")
            XCTAssertNil(resolver.voteAPI(), name)
            XCTAssertNil(resolver.sessionAPI(), name)
            XCTAssertFalse(resolver.accountAPI() is UltraAccountClient, "\(name): today's account client, never the facade")
            XCTAssertEqual(world.built.count, 0, "\(name): no Ultra-only client is built")
        }
    }

    func test_ultraOnlyBinding_handsOutOneFacade_onlyWhileSignedInAsThatAccount_andUnlocked() {
        let world = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: Self.yourPods.id)
        world.wired = GPodderClient(baseUrl: "https://cloud.example.com", username: "user", password: "pw", deviceId: "d")
        let resolver = world.resolver()

        let first = resolver.ultraAPI()
        XCTAssertTrue(first is UltraAccountClient, "the Ultra-only account is handed out as the facade")
        XCTAssertTrue(Self.same(resolver.ultraAPI(), first), "a second call returns the same facade")
        XCTAssertTrue(Self.same(resolver.voteAPI(), first))
        XCTAssertTrue(Self.same(resolver.accountAPI(), first))
        XCTAssertEqual(world.built.count, 1, "one client is built for the profile")
        XCTAssertFalse(resolver.needsSignIn)

        world.signedIn = nil
        XCTAssertNil(resolver.ultraAPI(), "signed out: no Ultra call")
        XCTAssertNil(resolver.voteAPI())
        XCTAssertNil(resolver.accountAPI())
        XCTAssertTrue(resolver.needsSignIn)
        XCTAssertEqual(world.mode, Self.yourPods.id, "a lost session keeps the mode")

        world.signedIn = "other@x.com"
        XCTAssertNil(resolver.ultraAPI(), "signed in as another account: no Ultra call")
        XCTAssertNil(resolver.voteAPI())
        XCTAssertNil(resolver.accountAPI())
        XCTAssertTrue(resolver.needsSignIn)

        world.signedIn = "LISTENER@example.com "
        XCTAssertTrue(Self.same(resolver.ultraAPI(), first), "the same account however it is spelled")
        XCTAssertFalse(resolver.needsSignIn)

        world.locked = [Self.email]
        XCTAssertNil(resolver.ultraAPI(), "a locked account means no Ultra, as today")
        XCTAssertNil(resolver.voteAPI())
        XCTAssertTrue(Self.same(resolver.accountAPI(), first), "the account routes still reach a locked account: it may buy Ultra")
        XCTAssertFalse(resolver.needsSignIn, "locked is not signed out")
        world.locked = []
        XCTAssertEqual(world.built.count, 1, "the facade outlives a sign-out and a lock")

        var moved = Self.yourPods
        moved.baseUrl = "https://sync2.yourpods.app"
        world.saved = [Self.gPodder, moved]
        let rebuilt = resolver.ultraAPI()
        XCTAssertTrue(rebuilt is UltraAccountClient)
        XCTAssertFalse(Self.same(rebuilt, first), "a new server address builds a new facade")
        XCTAssertEqual(world.built.count, 2)

        // Same profile id and address, another account: the old facade's lock hook would report the old email.
        var renamed = moved
        renamed.username = "Renamed@Example.com"
        world.saved = [Self.gPodder, renamed]
        world.signedIn = "renamed@example.com"
        let forRenamed = resolver.ultraAPI()
        XCTAssertTrue(forRenamed is UltraAccountClient)
        XCTAssertFalse(Self.same(forRenamed, rebuilt), "another account on the same profile id and address builds a new facade")
        XCTAssertEqual(world.built.count, 3)
        XCTAssertTrue(Self.same(resolver.ultraAPI(), forRenamed), "and keeps it")
        XCTAssertEqual(world.built.count, 3)
    }

    // MARK: - Setting and clearing the mode

    func test_setUltraOnly_refusals_writeNothing_andSuccessFiresModeChangeOnce() {
        let refusals: [(name: String, active: ServerProfile?, id: String, expected: UltraAccountResolver.ModeRefusal)] = [
            ("a profile that is gone", Self.gPodder, "gone", .noSuchProfile),
            ("a gPodder profile", Self.vault, Self.gPodder.id, .notAYourPodsAccount),
            ("the active gPodder profile", Self.gPodder, Self.gPodder.id, .notAYourPodsAccount),
            ("the active YourPods profile", Self.yourPods, Self.yourPods.id, .profileIsActive),
            ("own-server gPodder active", Self.ownServerGPodder, Self.yourPods.id, .activeSyncIsOnTheSameServer),
            ("a YourPods profile with a blank username", Self.gPodder, Self.blankYourPods.id, .notAYourPodsAccount),
            ("a YourPods profile with a whitespace username", Self.gPodder, Self.whitespaceYourPods.id, .notAYourPodsAccount),
        ]
        for row in refusals {
            let world = World(active: row.active, saved: [Self.gPodder, Self.yourPods, Self.ownServerGPodder, Self.vault,
                                                          Self.blankYourPods, Self.whitespaceYourPods])
            let resolver = world.resolver()
            var changes: [UltraAccountResolver.Change] = []
            resolver.onChange = { changes.append($0) }
            XCTAssertThrowsError(try resolver.setUltraOnly(profileID: row.id), row.name) { error in
                XCTAssertEqual(error as? UltraAccountResolver.ModeRefusal, row.expected, row.name)
            }
            XCTAssertNil(world.mode, "\(row.name): a refusal writes nothing")
            XCTAssertEqual(changes, [], "\(row.name): a refusal fires nothing")
        }

        let world = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods])
        let resolver = world.resolver()
        var changes: [UltraAccountResolver.Change] = []
        resolver.onChange = { changes.append($0) }
        XCTAssertNoThrow(try resolver.setUltraOnly(profileID: Self.yourPods.id))
        XCTAssertEqual(world.mode, Self.yourPods.id)
        XCTAssertEqual(changes, [.mode])

        resolver.clearUltraOnly()
        XCTAssertNil(world.mode)
        XCTAssertEqual(changes, [.mode, .mode])
        resolver.clearUltraOnly()
        XCTAssertEqual(changes, [.mode, .mode], "clearing an absent mode fires nothing")
    }

    func test_noteAccountStateChanged_firesOnlyWhileTheModeIsInEffect() {
        let absent = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods]).resolver()
        var absentChanges: [UltraAccountResolver.Change] = []
        absent.onChange = { absentChanges.append($0) }
        absent.noteAccountStateChanged()
        XCTAssertEqual(absentChanges, [])

        let inEffect = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: Self.yourPods.id).resolver()
        var changes: [UltraAccountResolver.Change] = []
        inEffect.onChange = { changes.append($0) }
        inEffect.noteAccountStateChanged()
        XCTAssertEqual(changes, [.accountState])
    }

    // MARK: - Cost on the hot path

    func test_ultraAPI_decodesNoProfile_whenAProClientIsWired_orTheModeIsAbsent() {
        let wiredWorld = World(active: Self.yourPods, saved: [Self.yourPods])
        let wired = Self.proClient()
        wiredWorld.wired = wired
        let wiredResolver = wiredWorld.resolver()
        for _ in 0..<100 {
            XCTAssertTrue(Self.same(wiredResolver.ultraAPI(), wired))
            XCTAssertTrue(Self.same(wiredResolver.voteAPI(), wired))
        }
        XCTAssertEqual(wiredWorld.activeReads, 0, "a wired YourPods client is handed out without reading a profile")
        XCTAssertEqual(wiredWorld.savedReads, 0)

        let gPodderWorld = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods])
        gPodderWorld.wired = GPodderClient(baseUrl: "https://cloud.example.com", username: "user", password: "pw", deviceId: "d")
        let gPodderResolver = gPodderWorld.resolver()
        for _ in 0..<100 {
            XCTAssertNil(gPodderResolver.ultraAPI())
            XCTAssertNil(gPodderResolver.voteAPI())
        }
        XCTAssertEqual(gPodderWorld.activeReads, 0, "the mode absent answers nil without reading a profile")
        XCTAssertEqual(gPodderWorld.savedReads, 0)
    }

    // MARK: - The Ultra-only client's hooks

    func test_theLockHook_reportsTheUltraAccount_andTheRateLimitHook_notesOnlyTheResolversBackoff() async throws {
        let world = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: Self.yourPods.id)
        let resolver = world.resolver()
        var events: [String] = []
        let reported = expectation(description: "the lock hook reports the Ultra account, then the state change")
        resolver.onAccountLocked = { account in events.append("locked \(account)") }
        resolver.onChange = { change in
            events.append("change \(change)")
            reported.fulfill()
        }
        XCTAssertNotNil(resolver.ultraAPI())
        let client = try XCTUnwrap(world.built.first, "the facade's client")

        client.accountLockHook.fire()
        await fulfillment(of: [reported], timeout: 5)
        XCTAssertEqual(events, ["locked \(Self.email)", "change accountState"],
                       "the lock is recorded for the account first, then the account state changes (so a reader sees the lock)")

        XCTAssertFalse(resolver.backoff.isBlocked())
        client.rateLimitHook.fire(retryAfterSec: 30)
        XCTAssertTrue(resolver.backoff.isBlocked(), "a 429 on the Ultra-only client pauses the resolver's own backoff")
    }

    // MARK: - The launch session check's client

    /// `sessionAPI()` and `accountAPI()` reach the Ultra-only account even while it is locked: only a session answer clears a lock,
    /// and a pending account may buy Ultra too (on main the paused YourPods profile gets a client built for the offer's call;
    /// a locked account behaves the same in both modes). The Ultra and vote clients still
    /// refuse a locked account. Both need the mode in effect and the signed-in Firebase user to be the account, and hand out the same
    /// cached facade.
    func test_sessionAPIAndAccountAPI_reachALockedUltraOnlyAccount_andTheUltraAndVoteClientsDoNot() {
        let world = World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: Self.yourPods.id)
        let resolver = world.resolver()
        let facade = resolver.ultraAPI()
        XCTAssertTrue(facade is UltraAccountClient, "precondition")
        XCTAssertTrue(Self.same(resolver.sessionAPI(), facade), "the same facade")

        world.locked = [Self.email]
        XCTAssertTrue(Self.same(resolver.sessionAPI(), facade), "a locked account still gets its session check")
        XCTAssertTrue(Self.same(resolver.accountAPI(), facade), "and its account routes: a pending account may buy Ultra")
        XCTAssertNil(resolver.ultraAPI(), "locked: no Ultra call")
        XCTAssertNil(resolver.voteAPI())

        world.signedIn = nil
        XCTAssertNil(resolver.sessionAPI(), "signed out: no session check")
        XCTAssertNil(resolver.accountAPI(), "signed out: no account call")
        world.signedIn = "other@x.com"
        XCTAssertNil(resolver.sessionAPI(), "signed in as another account: no session check")
        XCTAssertNil(resolver.accountAPI(), "signed in as another account: no account call")
        XCTAssertEqual(world.built.count, 1)

        let rows: [(name: String, world: World)] = [
            ("mode absent, gPodder", World(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods])),
            ("mode absent, the active YourPods profile", World(active: Self.yourPods, saved: [Self.yourPods])),
            ("mode stored, the active YourPods profile", World(active: Self.yourPods, saved: [Self.yourPods], mode: Self.yourPods.id)),
        ]
        for row in rows {
            row.world.wired = row.world.active?.profileType == .yourpodsPro ? Self.proClient() : nil
            row.world.locked = [Self.email]
            XCTAssertNil(row.world.resolver().sessionAPI(), "\(row.name): only the Ultra-only account; the active profile has today's path")
            XCTAssertEqual(row.world.built.count, 0, row.name)
        }
    }
}
