import XCTest
import os
@testable import YourPods

/// What an Ultra-only account may send our server. In Ultra-only mode the listener's library syncs
/// elsewhere (Vault, Nextcloud, gPodder) and a saved YourPods profile is used for Ultra alone, so the app may send that account
/// only these calls. The queue's clip routes and `POST /auth/sync-unlock` are deliberately absent. `POST /account/delete`, the
/// password change and the data export are on the design's list but are started by hand in Edit Profile, so no test here drives
/// them.
///
/// One row is not the account's: `POST /api/yourpods/share/create`, which any listener's share reaches on the device path, with the
/// App Check header and no `Authorization`. Its rule (`isAllowed`): it may carry the account only for a moment or topic
/// share, whose body names a `clipId`. A signed, clip-less share is an ordinary share tied to the account, and a violation.
enum UltraOnlyWire {
    static let shareCreatePath = "/api/yourpods/share/create"

    /// Method + path, matched exactly on the request's path (its query dropped).
    static let allowed: [(method: String, path: String)] = [
        ("POST", "/auth/session"),
        ("GET", "/account/ultra"), ("DELETE", "/account/ultra/history"),
        ("POST", "/api/yourpods/ultra/episodes"), ("GET", "/api/yourpods/ultra/episodes"),
        ("GET", "/api/yourpods/ultra/episode"), ("GET", "/api/yourpods/ultra/requests"),
        ("GET", "/api/yourpods/ultra/credits"), ("GET", "/api/yourpods/ultra/follows"),
        ("PUT", "/api/yourpods/ultra/follows"), ("DELETE", "/api/yourpods/ultra/follows"),
        ("POST", "/api/yourpods/ultra/clips/played"), ("GET", "/api/yourpods/ultra/clips"),
        ("GET", "/api/yourpods/ultra/showcase"),
        ("POST", "/api/yourpods/ultra/feedback"), ("DELETE", "/api/yourpods/ultra/feedback"),
        ("POST", shareCreatePath),
    ]

    /// One request as the allow-list judges it: its route, and the two facts the share route's rule reads.
    struct Sent: Equatable {
        let method: String
        let path: String
        /// Whether it carries an `Authorization` header.
        let hasAuthorization: Bool
        /// Whether its JSON body names a `clipId`.
        let carriesClipId: Bool
    }

    /// `"METHOD path"` for every request not on `allowed`, in order. A request is allowed only when its method and its path are a
    /// row's exactly. Not a prefix: no allowed route uses a sub-path (every call the facade makes is a row as written), so a path
    /// below a row (`/ultra/follows/bulk`) is a new route that needs its own row and its own review.
    static func violations(in requests: [Sent]) -> [String] {
        requests.filter { !isAllowed($0) }.map { "\($0.method) \($0.path)" }
    }

    /// The same check for requests known by their route alone. Such a request cannot show that a share is unsigned, so it is judged
    /// as signed and clip-less: a share route fails closed here, and every other route is judged as it always was.
    static func violations(in requests: [(method: String, path: String)]) -> [String] {
        violations(in: requests.map { Sent(method: $0.method, path: $0.path, hasAuthorization: true, carriesClipId: false) })
    }

    private static func isAllowed(_ request: Sent) -> Bool {
        guard allowed.contains(where: { $0.method == request.method && $0.path == request.path }) else { return false }
        // The share route's two lawful forms: the device path, or a moment or topic that names its clip.
        if request.method == "POST", request.path == shareCreatePath { return !request.hasAuthorization || request.carriesClipId }
        return true
    }
}

/// An Ultra-only world as plain values, and a resolver over it whose `makeClient` builds a real `YourPodsProClient` over the
/// recording `URLProtocol` of `UltraGuardTests.swift`. Shared with that file's assertion-1 test, which builds it with the mode absent.
@MainActor
final class UltraOnlyWireWorld {
    /// The YourPods account, as `StoreRig.account` spells it.
    static let email = "listener@example.com"
    static let yourPods = ServerProfile(name: "YourPods", baseUrl: "https://sync.yourpods.app", username: "Listener@Example.com",
                                        profileType: .yourpodsPro)
    static let gPodder = ServerProfile(name: "Nextcloud", baseUrl: "https://cloud.example.com", username: "user",
                                       profileType: .gpodder)
    static let gPodderNet = ServerProfile(name: "gpodder.net", baseUrl: "https://gpodder.net", username: "user",
                                          profileType: .gpodderNet)
    static let vault = ServerProfile(name: "On this device")

    var active: ServerProfile?
    var saved: [ServerProfile]
    var mode: String?
    var signedIn: String? = UltraOnlyWireWorld.email

    init(active: ServerProfile?, saved: [ServerProfile], mode: String?) {
        self.active = active
        self.saved = saved
        self.mode = mode
    }

    /// `active` syncs (nil: no active profile at all), the YourPods profile is saved, the mode names it, and Firebase is signed in
    /// as its account.
    static func ultraOnly(active: ServerProfile?) -> UltraOnlyWireWorld {
        UltraOnlyWireWorld(active: active, saved: [active].compactMap { $0 } + [yourPods], mode: yourPods.id)
    }

    /// The closures hold the world strongly (it holds nothing back), so a resolver built from a temporary world can read it.
    func resolver() -> UltraAccountResolver {
        UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { [self] in active },
            savedProfiles: { [self] in saved },
            ultraOnlyProfileID: { [self] in mode },
            setUltraOnlyProfileID: { [self] in mode = $0 },
            wiredClient: { nil },
            signedInEmail: { [self] in signedIn },
            isAccountLocked: { _ in false },
            makeClient: { profile in UltraOnlyWireWorld.recordingClient(baseUrl: profile.baseUrl ?? "") }))
    }

    static func recordingClient(baseUrl: String) -> YourPodsProClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingURLProtocol.self]
        return YourPodsProClient(baseUrl: baseUrl, authProvider: StubAuthProvider(), session: URLSession(configuration: config))
    }
}

/// Assertion 2 of the allow-list design: a Vault or gPodder profile **with** an Ultra-only account sends our server only the allow-list.
/// Assertion 1 (no Ultra-only account: nothing at all) is
/// `UltraNoRequestWithoutFlagGuardTests.test_vaultNextcloudAndGPodderProfiles_withNoUltraOnlyAccount_sendNothing…`.
///
/// Two layers run over the real wire (a `YourPodsProClient` over a recording `URLProtocol`): everything the Ultra-only client can
/// be asked to do, and a real `UltraStore` over the resolver through every entry point. Tasks 6, 9, 10 and 11 add their steps to
/// the second layer. Every layer has a control that proves the calls reached the wire, so an empty violation list is a measurement.
@MainActor
final class UltraOnlyWireAllowListTests: XCTestCase {

    private static let gPodder = UltraOnlyWireWorld.gPodder
    private static let vault = UltraOnlyWireWorld.vault
    /// The rows every wire layer runs: a gPodder profile, Vault, and no active profile at all, each beside the Ultra-only account.
    private static let rows: [(name: String, active: ServerProfile?)] = [
        ("gPodder", gPodder), ("Vault", vault), ("no active profile", nil),
    ]
    /// The YourPods profile's host: every request in Ultra-only mode goes to the Ultra account's server.
    private static let yourPodsHost = "sync.yourpods.app"

    /// Every `"METHOD path"` the facade can put on the wire: every allow-list row except `GET /api/yourpods/ultra/clips`, which no
    /// client method calls. An exact set, so a new route and a lost one both fail.
    private static let everyFacadeRoute: Set<String> = [
        "POST /auth/session",
        "GET /account/ultra", "DELETE /account/ultra/history",
        "POST /api/yourpods/ultra/episodes", "GET /api/yourpods/ultra/episodes",
        "GET /api/yourpods/ultra/episode", "GET /api/yourpods/ultra/requests",
        "GET /api/yourpods/ultra/credits", "GET /api/yourpods/ultra/follows",
        "PUT /api/yourpods/ultra/follows", "DELETE /api/yourpods/ultra/follows",
        "POST /api/yourpods/ultra/clips/played",
        "GET /api/yourpods/ultra/showcase",
        "POST /api/yourpods/ultra/feedback", "DELETE /api/yourpods/ultra/feedback",
    ]

    /// The recorder does not read request bodies, so a request reaches the checker as clip-less. That is the truth of every request
    /// these tests drive; a clip share is judged by `test_theChecker_judgesTheShareRoute_byItsAuthorizationAndItsClip`.
    private static func recordedViolations() -> [String] {
        UltraOnlyWire.violations(in: RecordingURLProtocol.requests.map {
            UltraOnlyWire.Sent(method: $0.method, path: $0.path, hasAuthorization: $0.hasAuthorization, carriesClipId: false)
        })
    }

    /// Registers the recorder process-wide for the rest of the test, which is what lets it see a client left on `URLSession.shared`:
    /// the default of `YourPodsProClient(… session:)` and of `ShareClient()`. Only the two full-sync tests do it, so stray traffic of
    /// other tests cannot reach the older exact-equality assertions of this class. A client built over its own session configuration
    /// is invisible to it, and `test_noProductionFile_buildsAProClientOutsideTheKnownSites` is the guard for that.
    private func registerRecorderProcessWide() {
        URLProtocol.registerClass(RecordingURLProtocol.self)
        addTeardownBlock { URLProtocol.unregisterClass(RecordingURLProtocol.self) }
    }

    // MARK: - The checker

    func test_theChecker_flagsAPlantedSyncCall_andPassesTheAllowList() {
        // Every row in its lawful form: the share route unsigned (the device path), every other route as the account's.
        let lawful = UltraOnlyWire.allowed.map {
            UltraOnlyWire.Sent(method: $0.method, path: $0.path, hasAuthorization: $0.path != UltraOnlyWire.shareCreatePath,
                               carriesClipId: false)
        }
        XCTAssertEqual(UltraOnlyWire.violations(in: lawful), [])
        for planted in [("GET", "/api/yourpods/subscriptions"), ("POST", "/api/yourpods/queue/sync"), ("PATCH", "/api/yourpods/settings/profile"),
                        ("POST", "/api/yourpods/episodes"), ("POST", "/auth/sync-unlock"), ("GET", "/api/yourpods/ultra-extra"),
                        ("GET", "/api/2/subscriptions/user/device.json")] {
            XCTAssertEqual(UltraOnlyWire.violations(in: [planted]).count, 1, "\(planted)")
        }
        // The method must be the row's, and the path must be the row's exactly.
        XCTAssertEqual(UltraOnlyWire.violations(in: [("PUT", "/auth/session"), ("POST", "/auth/sessions"),
                                                     ("GET", "/api/yourpods/ultra/episodes-x"), ("POST", "/api/yourpods/ultra/clips")]),
                       ["PUT /auth/session", "POST /auth/sessions", "GET /api/yourpods/ultra/episodes-x", "POST /api/yourpods/ultra/clips"])
        // A path below a row is not the row: no allowed route has a sub-path today, so one would be a new route to review.
        XCTAssertEqual(UltraOnlyWire.violations(in: [("GET", "/api/yourpods/ultra/episodes/abc"), ("PUT", "/api/yourpods/ultra/follows/bulk")]),
                       ["GET /api/yourpods/ultra/episodes/abc", "PUT /api/yourpods/ultra/follows/bulk"])
    }

    /// The share route is the one row with a rule: lawful on the device path, or signed for a moment or topic; a signed share with
    /// no `clipId` is an ordinary share tied to the account.
    func test_theChecker_judgesTheShareRoute_byItsAuthorizationAndItsClip() {
        func share(method: String = "POST", signed: Bool, clip: Bool) -> UltraOnlyWire.Sent {
            UltraOnlyWire.Sent(method: method, path: UltraOnlyWire.shareCreatePath, hasAuthorization: signed, carriesClipId: clip)
        }
        let flagged = "POST \(UltraOnlyWire.shareCreatePath)"
        let rows: [(name: String, request: UltraOnlyWire.Sent, violations: [String])] = [
            ("planted: signed and clip-less, an ordinary share tied to the account", share(signed: true, clip: false), [flagged]),
            ("the device path: no Authorization, no clip", share(signed: false, clip: false), []),
            ("a moment or topic: signed, with its clip", share(signed: true, clip: true), []),
            ("a clip body with no Authorization (the server refuses it): not the account's", share(signed: false, clip: true), []),
            ("another method on the same path is not the row", share(method: "GET", signed: false, clip: false),
             ["GET \(UltraOnlyWire.shareCreatePath)"]),
        ]
        for row in rows {
            XCTAssertEqual(UltraOnlyWire.violations(in: [row.request]), row.violations, row.name)
        }
        // A request known by its route alone cannot show it is lawful, so it fails closed.
        XCTAssertEqual(UltraOnlyWire.violations(in: [("POST", UltraOnlyWire.shareCreatePath)]), [flagged])
    }

    // MARK: - Positive control

    /// The recorder sees one facade call as one request, with its method, its path and the account's token.
    func test_theRecorder_seesARequest() async throws {
        let resolver = UltraOnlyWireWorld.ultraOnly(active: Self.gPodder).resolver()
        RecordingURLProtocol.reset()
        let api = try XCTUnwrap(resolver.ultraAPI(), "precondition: the mode is in effect, so the resolver hands out the facade")
        _ = try? await api.credits()
        XCTAssertEqual(RecordingURLProtocol.requests,
                       [RecordingURLProtocol.Request(method: "GET", host: Self.yourPodsHost, path: "/api/yourpods/ultra/credits",
                                                     hasAuthorization: true)])
    }

    // MARK: - First layer: the client

    /// Assertion 2, first layer: everything the Ultra-only client can be asked to do.
    func test_everyCallTheUltraOnlyClientCanMake_staysOnTheAllowList() async throws {
        let feed = StoreRig.feedUrl
        let target = UltraVoteTarget(feedUrl: feed, guid: "ep-1", enclosureUrl: nil, generation: 1, kind: .summary)
        for (name, active) in Self.rows {
            RecordingURLProtocol.reset()
            let resolver = UltraOnlyWireWorld.ultraOnly(active: active).resolver()
            XCTAssertNotNil(resolver.ultraOnlyAccount, "precondition, \(name): the mode is in effect")
            let api = try XCTUnwrap(resolver.ultraAPI(), name)
            let votes = try XCTUnwrap(resolver.voteAPI(), name)
            let account = try XCTUnwrap(resolver.accountAPI(), name)
            XCTAssertTrue(api is UltraAccountClient && votes is UltraAccountClient && account is UltraAccountClient,
                          "precondition, \(name): every API is the Ultra-only facade")

            // Answers are the recorder's `{}` or a fixture, so most decodes fail: only what reached the wire is measured.
            _ = try? await api.unlock(feedUrl: feed, guid: "ep-1", enclosureUrl: StoreRig.audioUrl)
            _ = try? await api.feedEpisodes(feedUrl: feed)
            _ = try? await api.episode(feedUrl: feed, guid: "ep-1", enclosureUrl: nil)
            _ = try? await api.requests(limit: 20)
            _ = try? await api.credits()
            _ = try? await api.follows()
            _ = try? await api.follow(feedUrl: feed)
            _ = try? await api.unfollow(feedUrl: feed)
            _ = try? await api.clipPlayed(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", at: Date())
            _ = try? await api.showcase()
            _ = try? await votes.submitVote(UltraVote(target: target, rating: .up, comment: nil, locale: "en",
                                                      shownLanguage: nil, updatedAt: Date()))
            _ = try? await votes.submitVote(UltraVote(target: target, rating: nil, comment: nil, locale: "en",
                                                      shownLanguage: nil, updatedAt: Date()))
            _ = try? await account.accountUltra()
            _ = try? await account.deleteUltraHistory()
            _ = try? await account.validateSession()
            _ = try? await account.submitSyncUnlockProof(.transaction(jws: "jws"))   // refused by the facade: sends nothing

            XCTAssertEqual(Self.recordedViolations(), [], name)
            XCTAssertEqual(Set(RecordingURLProtocol.requests.map { "\($0.method) \($0.path)" }), Self.everyFacadeRoute,
                           "\(name): the control: every call reached the wire, and nothing else did")
            XCTAssertEqual(Set(RecordingURLProtocol.requests.map(\.host)), [Self.yourPodsHost], "\(name): every request went to our server")
            XCTAssertTrue(RecordingURLProtocol.requests.allSatisfy(\.hasAuthorization), "\(name): every request is the account's")
        }
    }

    // MARK: - The share leg

    /// A builder as the app makes it (`YourPodsApp.init`): a real `ShareClient` over the recording protocol, a signed-in session, and
    /// the Ultra-only mode asked of the resolver at every share. The App Check token is a fake, since the real provider sends nothing in
    /// a test, and the feed is public, so the gate never reads the Keychain.
    private static func shareBuilder(asksThe resolver: UltraAccountResolver) -> ShareLinkBuilder {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingURLProtocol.self]
        return ShareLinkBuilder(
            tokenProvider: FakeAppCheckTokenProvider(result: .success("tok")), client: ShareClient(session: URLSession(configuration: config)),
            authProvider: FakeAuthProvider(token: "jwt"), feedCredentialPresence: { _ in .absent },
            signsOrdinaryShares: { await MainActor.run { resolver.ultraOnlyAccount == nil } })
    }

    private static let ordinaryShare = ShareRequest(
        kind: .episode, podcastUrl: "https://f/show.xml", episodeUrl: "https://cdn/ep.mp3", episodeGuid: "g1", startSec: 42,
        episodeTitle: "Ep 1", podcastTitle: "Show", episodeLink: "https://site/ep1")

    /// Every ordinary entry point, each as one share: an episode at a moment, and a note.
    private static func ordinaryShares(through builder: ShareLinkBuilder) -> [(name: String, run: () async -> Void)] {
        [("an episode share", { _ = await builder.makeItems(for: ordinaryShare) }),
         ("a note share", {
             let note = NoteShareRequest(annotation: Annotation(
                 episodeUrl: "https://cdn/ep.mp3", podcastUrl: "https://f/show.xml", episodeGuid: "g1", timestampSec: 42,
                 noteText: "A thought", transcriptText: nil, podcastTitle: "Show", episodeTitle: "Ep 1"))
             _ = await builder.makeNoteItems(for: note)
         })]
    }

    /// Assertion 2, the share leg: with a saved YourPods account used for Ultra only and Firebase signed in as it, an
    /// ordinary share still reaches `share/create`, but on the device path: one POST, with no `Authorization`.
    func test_anOrdinaryShare_inUltraOnlyMode_carriesNoAuthorization() async throws {
        for (name, active) in Self.rows {
            let resolver = UltraOnlyWireWorld.ultraOnly(active: active).resolver()
            XCTAssertNotNil(resolver.ultraOnlyAccount, "precondition, \(name): the mode is in effect")
            for share in Self.ordinaryShares(through: Self.shareBuilder(asksThe: resolver)) {
                RecordingURLProtocol.reset()
                await share.run()
                let sent = RecordingURLProtocol.requests
                XCTAssertEqual(sent.map { "\($0.method) \($0.path)" }, ["POST \(UltraOnlyWire.shareCreatePath)"],
                               "\(name), \(share.name): exactly one share request")
                XCTAssertEqual(sent.map(\.hasAuthorization), [false], "\(name), \(share.name): on the device path, not as the account")
                XCTAssertEqual(sent.map(\.host), [Self.yourPodsHost], "\(name), \(share.name)")
                XCTAssertEqual(Self.recordedViolations(), [], "\(name), \(share.name)")
            }
        }
    }

    /// The control for the test above: with the mode absent the same builder signs the same share, and the checker flags it. The
    /// recorder answers `{}`, so the signed call fails to decode and the builder falls back to the device path, as it does on any
    /// failure of the account's call: the signed request is the first of the two.
    func test_anOrdinaryShare_withTheModeAbsent_isSigned_andTheCheckerFlagsIt() async throws {
        let today = UltraOnlyWireWorld(active: UltraOnlyWireWorld.yourPods, saved: [UltraOnlyWireWorld.yourPods], mode: nil)
        let resolver = today.resolver()
        XCTAssertNil(resolver.ultraOnlyAccount, "precondition: the YourPods profile syncs, so the mode is absent")
        XCTAssertNotNil(resolver.account, "precondition: and it is the Ultra account, as today")
        for share in Self.ordinaryShares(through: Self.shareBuilder(asksThe: resolver)) {
            RecordingURLProtocol.reset()
            await share.run()
            XCTAssertEqual(RecordingURLProtocol.requests.map(\.hasAuthorization), [true, false],
                           "\(share.name): signed first, then the device path after the `{}` answer")
            XCTAssertEqual(Self.recordedViolations(), ["POST \(UltraOnlyWire.shareCreatePath)"],
                           "\(share.name): the signed share is what the allow-list exists to catch")
        }
    }

    // MARK: - Second layer: the store

    /// What the store's entry points put on the wire today (recorded 2026-11-24), the paid writes included. A floor, not the whole
    /// set: the steps Tasks 6, 9, 10 and 11 add may send more, and the allow-list check above is what bounds it.
    private static let everyStoreRoute: Set<String> = [
        "GET /api/yourpods/ultra/requests", "GET /api/yourpods/ultra/credits", "GET /api/yourpods/ultra/follows",
        "GET /api/yourpods/ultra/episodes", "GET /api/yourpods/ultra/episode", "GET /api/yourpods/ultra/showcase",
        "POST /api/yourpods/ultra/episodes", "PUT /api/yourpods/ultra/follows", "DELETE /api/yourpods/ultra/follows",
    ]

    /// The two lookups that name a podcast or an episode without a choice to use Ultra on it.
    private static let lookups: Set<String> = ["GET /api/yourpods/ultra/episodes", "GET /api/yourpods/ultra/episode"]

    /// Second layer: a real store over the resolver, through every entry point. Each entry point adds its steps here.
    ///
    /// The store is wired with the mode as the app wires it, and the rig's show is not followed and has no request, so
    /// neither lookup goes out before the listener taps Unlock; after the tap, both do.
    func test_theStore_overTheResolver_staysOnTheAllowList() async throws {
        for (name, active) in Self.rows {
            RecordingURLProtocol.reset()
            // The vendored follows fixture follows the rig's own show, which would make its lookups the listener's choice.
            RecordingURLProtocol.answer("GET", "/api/yourpods/ultra/follows", with: #"{"follows":[]}"#)
            let resolver = UltraOnlyWireWorld.ultraOnly(active: active).resolver()
            let rig = try StoreRig(api: { resolver.ultraAPI() }, recordsTierVerdict: { resolver.ultraOnlyAccount == nil })
            defer { rig.removeSuite() }
            XCTAssertEqual(resolver.accountKey, StoreRig.account, "precondition, \(name): the rig's account is the Ultra account")
            rig.store.accountDidChange(to: resolver.accountKey)
            rig.store.advisoryDidChange(isUltra: true, account: resolver.accountKey)
            XCTAssertTrue(rig.store.isEnabled, "precondition, \(name): the store is enabled over the Ultra-only client")
            XCTAssertTrue(rig.store.servesUltraOnly, "precondition, \(name): the store serves the Ultra-only account")

            let subject = try rig.subject()
            for entryPoint in DrivenEntryPoint.allCases {
                if entryPoint == .unlock {
                    let before = Set(RecordingURLProtocol.requests.map { "\($0.method) \($0.path)" })
                    XCTAssertTrue(before.contains("GET /api/yourpods/ultra/follows") && before.contains("GET /api/yourpods/ultra/requests"),
                                  "\(name): control: the lists were asked before the tap")
                    XCTAssertTrue(rig.store.requestsLoaded && rig.store.followsLoaded, "\(name): control: and they landed")
                    XCTAssertEqual(before.intersection(Self.lookups), [],
                                   "\(name): before the tap, the store asks about neither the podcast nor the episode")
                }
                await entryPoint.run(on: rig.store, subject: subject)
            }
            // After the tap the podcast and the episode are the listener's choice: the episode sheet's reads go out.
            await rig.store.loadFeed(feedUrl: subject.podcastUrl, fresh: true)
            await rig.store.loadEpisode(subject, fresh: true)
            rig.scheduler.kick()
            rig.scheduler.setForeground(false)
            rig.scheduler.setForeground(true)

            // A played mark and a rating through the outboxes, as the app wires them over the resolver, and a queue edit
            // (a clip row added to Up Next and removed) with the profile's own client wired.
            let account = try XCTUnwrap(rig.store.account, name)
            let played = UltraPlayedOutbox(defaults: rig.defaults, account: { rig.store.account },
                                           isEnabled: { rig.store.isEnabled })
            await played.recordAndSend(clipId: "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11", account: account,
                                       using: resolver.ultraAPI()).value
            let votes = UltraVoteBook(defaults: rig.defaults, account: { rig.store.account })
            let voteOutbox = UltraVoteOutbox(book: votes, isEnabled: { rig.store.isEnabled })
            votes.chooseUp(on: UltraVoteTarget(feedUrl: StoreRig.feedUrl, guid: "ep-1", enclosureUrl: nil, generation: 1,
                                                  kind: .summary), shownLanguage: nil)
            await voteOutbox.drain(using: resolver.voteAPI(), boundTo: account)
            let edit = try await Self.addAndRemoveAClipRow(wiring: active?.profileType == .gpodder ? Self.offlineGPodderClient() : nil)
            XCTAssertEqual(Self.clipEditLeaks(edit), [], "\(name): nothing about the clip row went out through the profile's own client")
            XCTAssertTrue(edit.allSatisfy { $0.host == "cloud.example.com" }, "\(name): the edit reached no server but the gPodder one: \(edit)")
            // The launch session check, through the target `refreshProEntitlementOnLaunch` switches over. The recorder's `{}`
            // does not decode as a session, so only what reached the wire is measured.
            guard case .ultraOnly(let sessionAPI) = YourPodsApp.launchSessionTarget(
                wired: nil, attachesSyncProfile: true, isSyncPaused: false, activeProfile: active, ultraAccounts: resolver) else {
                XCTFail("\(name): the launch check asks the Ultra-only account")
                continue
            }
            let subscriptions = SubscriptionManager(configureClient: { _ in RevenueCatSessionFake() }, currentFirebaseUID: { nil })
            try? await YourPodsApp.runUltraOnlySessionCheck(api: sessionAPI, subscriptions: subscriptions)
            for _ in 0..<20 { await Task.yield() }   // let any fire-and-forget task show itself

            XCTAssertEqual(Self.recordedViolations(), [], name)
            XCTAssertEqual(Set(RecordingURLProtocol.requests.map(\.host)), [Self.yourPodsHost], "\(name): every request went to our server")
            let sent = Set(RecordingURLProtocol.requests.map { "\($0.method) \($0.path)" })
            XCTAssertTrue(sent.isSuperset(of: Self.everyStoreRoute),
                          "\(name): the control: every entry point reached the wire; missing \(Self.everyStoreRoute.subtracting(sent).sorted())")
            XCTAssertTrue(sent.isSuperset(of: ["POST /api/yourpods/ultra/clips/played", "POST /api/yourpods/ultra/feedback"]),
                          "\(name): the control: the played mark and the rating reached the wire")
            XCTAssertTrue(sent.contains("POST /auth/session"), "\(name): the control: the launch session check reached the wire")
            XCTAssertEqual(played.pending.count, 0, name)
            XCTAssertEqual(votes.pendingVotes(account: account).count, 0, name)
        }
    }

    // MARK: - Browsing the library

    /// In Ultra-only mode our server learns of a podcast or an episode only when the listener chooses to
    /// use Ultra on it. A library of four podcasts: one followed, one with an unlocked episode, two never used with Ultra. Every surface
    /// that reads the store is opened on each, a full `refreshAndSync` runs (the library on the listener's own sync), the poll after it
    /// runs, and every surface is opened again: nothing that reached our server names a feed, guid or audio address but the followed
    /// feed, the unlocked episode and its feed. Then the listener taps Unlock on an episode of the third podcast, and its lookup goes out.
    func test_browsingTheLibrary_inUltraOnlyMode_sendsNoFeedOrEpisodeTheListenerDidNotSendToUltra() async throws {
        registerRecorderProcessWide()
        let rows: [(name: String, active: ServerProfile, withGPodderClient: Bool)] = [
            ("gPodder", Self.gPodder, true), ("Vault", Self.vault, false),
        ]
        for row in rows {
            RecordingURLProtocol.reset()
            UltraOnlyOfflineURLProtocol.reset()
            try Browse.script()
            let resolver = UltraOnlyWireWorld.ultraOnly(active: row.active).resolver()
            let rig = try StoreRig(api: { resolver.ultraAPI() }, library: Browse.library,
                                   recordsTierVerdict: { resolver.ultraOnlyAccount == nil })
            defer { rig.removeSuite() }
            rig.store.accountDidChange(to: resolver.accountKey)
            rig.store.advisoryDidChange(isUltra: true, account: resolver.accountKey)
            XCTAssertTrue(rig.store.isEnabled && rig.store.servesUltraOnly, "precondition, \(row.name): enabled, in the mode")
            await rig.store.refresh()
            XCTAssertTrue(rig.store.requestsLoaded && rig.store.followsLoaded, "precondition, \(row.name): both lists landed")
            try await Browse.browse(rig.store)

            // One full sync of the library on the listener's own sync, then the store's poll that a finished sync asks for.
            let after = try UltraAfterSyncRig(test: self, active: row.active, mode: UltraOnlyWireWorld.yourPods.id, marks: 0, votes: 0,
                                              protocolClass: RecordingURLProtocol.self)
            let harness = try await UltraSyncHarness(test: self, active: row.active,
                                                     client: row.withGPodderClient ? Self.offlineGPodderClient() : nil,
                                                     feedFetcher: BrowseSilentFetcher())
            harness.manager.afterSyncPass = { await after.pass.run() }
            for feed in Browse.feeds {
                harness.context.insert(Podcast(url: feed, title: feed))
                try harness.context.save()
                harness.manager.associateWithCurrentProfile(url: feed)
            }
            harness.manager.loadSubscriptions()
            XCTAssertEqual(Set(harness.manager.subscriptions.map(\.url)), Set(Browse.feeds), "precondition, \(row.name): the library")
            _ = await harness.sync()
            await rig.store.refresh()
            try await Browse.browse(rig.store)
            for _ in 0..<20 { await Task.yield() }   // let any fire-and-forget task show itself

            let ours = RecordingURLProtocol.carried.filter { $0.host == Self.yourPodsHost }
            XCTAssertEqual(UltraOnlyWire.violations(in: ours.map { ($0.method, $0.path) }), [], row.name)
            let leaks = ours.flatMap { request in
                request.values.intersection(Browse.planted).subtracting(Browse.chosen).map { "\(request.method) \(request.path): \($0)" }
            }
            XCTAssertEqual(leaks, [], "\(row.name): our server learned of a podcast or an episode the listener did not use with Ultra")
            // The controls: the recorder sees what it carries, and the chosen lookups did go out.
            let lines = ours.map(\.line)
            XCTAssertTrue(lines.contains("GET /api/yourpods/ultra/episodes?feedUrl=\(Browse.followed)"),
                          "\(row.name): the followed podcast's states were read: \(lines)")
            XCTAssertTrue(lines.contains("GET /api/yourpods/ultra/episodes?feedUrl=\(Browse.unlocked)"),
                          "\(row.name): the podcast of the unlocked episode was read")
            XCTAssertTrue(lines.contains(Browse.episodeLine(Browse.unlocked)), "\(row.name): the unlocked episode's results were read")

            // The listener taps Unlock on an episode of the third podcast: the tap names it, and the sheet's read of it now goes out.
            let tapped = try XCTUnwrap(Browse.subject(Browse.third))
            await rig.store.unlock(tapped)
            await rig.store.loadFeed(feedUrl: Browse.third, fresh: true)
            let now = RecordingURLProtocol.carried.filter { $0.host == Self.yourPodsHost }
            XCTAssertTrue(now.contains { $0.method == "POST" && $0.path == "/api/yourpods/ultra/episodes" && $0.values.contains(Browse.third) },
                          "\(row.name): the tap sent the third podcast's episode")
            XCTAssertTrue(now.map(\.line).contains("GET /api/yourpods/ultra/episodes?feedUrl=\(Browse.third)"),
                          "\(row.name): after the tap, the third podcast's lookup goes out")
            XCTAssertFalse(now.contains { !$0.values.isDisjoint(with: Browse.identifiers(of: Browse.fourth)) },
                           "\(row.name): the fourth podcast never left the device")
        }
    }

    /// Parity (rule 8): with an active YourPods account and the mode absent the same browse sends exactly what it sent before the gate
    /// (recorded before the gate): each podcast read once by the page and once more by its episode sheet (the settings
    /// sheet takes the page's answer), and the unlocked episode read by its sheet and again by the player, whose answer holds no results.
    func test_browsingTheLibrary_withAnActiveYourPodsAccount_sendsExactlyWhatItSentBefore() async throws {
        RecordingURLProtocol.reset()
        try Browse.script()
        let client = UltraOnlyWireWorld.recordingClient(baseUrl: UltraOnlyWireWorld.yourPods.baseUrl ?? "")
        let resolver = UltraAccountResolver(dependencies: UltraAccountResolver.Dependencies(
            activeProfile: { UltraOnlyWireWorld.yourPods }, savedProfiles: { [UltraOnlyWireWorld.yourPods] },
            ultraOnlyProfileID: { nil }, setUltraOnlyProfileID: { _ in }, wiredClient: { client },
            signedInEmail: { UltraOnlyWireWorld.email }, isAccountLocked: { _ in false }, makeClient: { _ in nil }))
        XCTAssertNil(resolver.ultraOnlyAccount, "precondition: the YourPods profile syncs, so the mode is absent")
        let rig = try StoreRig(api: { resolver.ultraAPI() }, library: Browse.library,
                               recordsTierVerdict: { resolver.ultraOnlyAccount == nil })
        defer { rig.removeSuite() }
        rig.store.accountDidChange(to: resolver.accountKey)
        rig.store.advisoryDidChange(isUltra: true, account: resolver.accountKey)
        XCTAssertTrue(rig.store.isEnabled, "precondition: enabled over the wired client")
        XCTAssertFalse(rig.store.servesUltraOnly, "precondition: an ordinary YourPods account")
        await rig.store.refresh()
        let start = RecordingURLProtocol.carried.count
        try await Browse.browse(rig.store)
        let sent = RecordingURLProtocol.carried.dropFirst(start).map(\.line)
        func feed(_ url: String) -> String { "GET /api/yourpods/ultra/episodes?feedUrl=\(url)" }
        XCTAssertEqual(sent, [
            feed(Browse.followed), feed(Browse.followed),
            feed(Browse.unlocked), feed(Browse.unlocked), Browse.episodeLine(Browse.unlocked), Browse.episodeLine(Browse.unlocked),
            feed(Browse.third), feed(Browse.third),
            feed(Browse.fourth), feed(Browse.fourth),
        ])
    }

    /// The control for the queue-edit leg: the same edit with a client that syncs the queue wired (a YourPods client on the offline
    /// recorder) sends the clip row's delete, and `clipEditLeaks` flags it. Without this the leg could not fail: a gPodder client never
    /// sends a queue route, and Vault wires no client.
    func test_theQueueEditCheck_flagsAClipDelete_whenAQueueSyncingClientIsWired() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UltraOnlyOfflineURLProtocol.self]
        let planted = YourPodsProClient(baseUrl: "https://planted.example.com", authProvider: StubAuthProvider(),
                                        session: URLSession(configuration: config))
        let edit = try await Self.addAndRemoveAClipRow(wiring: planted, awaitingARequest: true)
        XCTAssertTrue(Self.clipEditLeaks(edit).contains {
            $0.method == "DELETE" && $0.host == "planted.example.com" && $0.path == "/api/yourpods/queue" && $0.url.contains("ultra-topic")
        }, "planted: the clip row's delete is seen and flagged: \(edit)")
    }

    /// The requests of a queue edit that name the queue or the clip.
    private static func clipEditLeaks(_ requests: [UltraOnlyOfflineURLProtocol.Request]) -> [UltraOnlyOfflineURLProtocol.Request] {
        requests.filter { $0.path.contains("/queue") || $0.url.contains("ultra-topic") }
    }

    /// A gPodder client whose requests never leave the device: each is recorded by the offline recorder and fails at once. Kept off
    /// the main recorder, so its own `/api/2` traffic never mixes with what this test measures.
    private static func offlineGPodderClient() -> GPodderClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UltraOnlyOfflineURLProtocol.self]
        return GPodderClient(baseUrl: "https://cloud.example.com", username: "user", password: "pw", deviceId: "d",
                             session: URLSession(configuration: config))
    }

    /// Adds a topic to Up Next through `PlayerManager` and removes its row, with `client` wired as the player's sync client, and
    /// returns what the offline recorder saw across the add and the removal (the login sync is cancelled before either).
    /// - Parameter awaitingARequest: wait (bounded) for a request to arrive, for the planted control; otherwise yield a while.
    private static func addAndRemoveAClipRow(wiring client: (any SyncClient)?,
                                             awaitingARequest: Bool = false) async throws -> [UltraOnlyOfflineURLProtocol.Request] {
        let suite = "UltraOnlyWireAllowListTests.queue.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let audio = AudioManager(queueDefaults: defaults)
        try await audio.awaitQueueRestoration()
        let player = PlayerManager(audioManager: audio)
        player.ultraIsEnabled = { true }
        player.clipDeclarationSwitch = { true }
        player.queuePushDebounce = .seconds(3600)   // a debounced queue push is not the edit under test, and must not land later
        if let client {
            player.setSyncClient(client, deviceId: "d")
            player.cancelInFlightPlaybackSync()   // the login sync is not the edit under test
        }
        for _ in 0..<20 { await Task.yield() }
        UltraOnlyOfflineURLProtocol.reset()
        let run = try XCTUnwrap(UltraRun(topic: UltraTopic(id: "ultra-topic:t1", title: "A topic", summary: nil,
                                                           parts: [UltraPart(startSec: 10, endSec: 40)], totalSec: nil,
                                                           played: false)))
        let source = UltraRunSource(episodeGuid: "ep-1", podcastUrl: StoreRig.feedUrl, audioUrl: StoreRig.audioUrl,
                                    episodeTitle: "Episode", podcastTitle: "Show", artworkUrl: nil, durationSeconds: 3600)
        let outcome = try await player.addClipToUpNext(run, source: source, playNext: false)
        XCTAssertEqual(outcome, .added, "the control: the clip row was added")
        let row = try XCTUnwrap(audio.queue.first { $0.id == run.clipId }, "the clip row is in Up Next")
        player.removeClipRow(row)
        XCTAssertFalse(audio.queue.contains { $0.id == run.clipId }, "the control: the clip row was removed")
        // The server delete, if any, runs in a task.
        if awaitingARequest {
            let deadline = Date().addingTimeInterval(5)
            while UltraOnlyOfflineURLProtocol.requests.isEmpty && Date() < deadline { await Task.yield() }
        } else {
            for _ in 0..<40 { await Task.yield() }
        }
        return UltraOnlyOfflineURLProtocol.requests
    }

    // MARK: - A full refreshAndSync

    /// Control for the process-wide recorder: a request on `URLSession.shared` to our host is recorded, and the checker flags it. Without
    /// this, an empty violation list from the test below could mean the recorder is blind to the shared session.
    func test_theProcessWideRecorder_seesARequestOnTheSharedSession_andTheCheckerFlagsIt() async throws {
        registerRecorderProcessWide()
        RecordingURLProtocol.reset()
        let url = try XCTUnwrap(URL(string: "https://\(Self.yourPodsHost)/api/yourpods/subscriptions"))
        _ = try? await URLSession.shared.data(from: url)
        XCTAssertEqual(RecordingURLProtocol.requests.filter { $0.host == Self.yourPodsHost }.map { "\($0.method) \($0.path)" },
                       ["GET /api/yourpods/subscriptions"], "the shared session's request reached the recorder")
        XCTAssertEqual(Self.recordedViolations(), ["GET /api/yourpods/subscriptions"], "and it is a violation")
    }

    /// Assertion 2, third layer: a real `refreshAndSync` for a gPodder profile and for Vault, in Ultra-only mode, with
    /// done marks and a rating owed and two shows unsubscribed (one followed, one not), sends our server only the two drain routes and
    /// one unfollow, for the followed show. The gPodder client is a real `GPodderClient` on the offline recorder, so its traffic is told
    /// apart from ours by host, and the process-wide recorder sees anything on the shared session.
    func test_aFullRefreshAndSync_inUltraOnlyMode_staysOnTheAllowList() async throws {
        registerRecorderProcessWide()
        let follows = try JSONDecoder().decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
        let followed = try XCTUnwrap(follows.first?.feedUrl, "the fixture's followed show")
        let unfollowed = "https://never-followed.example.com/feed"
        let rows: [(name: String, active: ServerProfile, withGPodderClient: Bool)] = [
            ("gPodder", Self.gPodder, true), ("Vault", Self.vault, false),
        ]
        for row in rows {
            RecordingURLProtocol.reset()
            UltraOnlyOfflineURLProtocol.reset()
            let rig = try UltraAfterSyncRig(test: self, active: row.active, mode: UltraOnlyWireWorld.yourPods.id, marks: 2, votes: 1,
                                            protocolClass: RecordingURLProtocol.self)
            let harness = try await UltraSyncHarness(test: self, active: row.active,
                                                     client: row.withGPodderClient ? Self.offlineGPodderClient() : nil)
            harness.manager.afterSyncPass = { await rig.pass.run() }
            XCTAssertNotNil(rig.resolver.ultraOnlyAccount, "precondition, \(row.name): the mode is in effect")
            // Unsubscribe a followed show and one the account never followed, through the app's own removal hook.
            rig.inputs.follows = follows
            rig.readsTheLibrary(of: harness.manager)
            rig.observeRemovals(on: harness.manager)
            for feed in [followed, unfollowed] {
                harness.context.insert(Podcast(url: feed, title: feed))
                try harness.context.save()
                harness.manager.associateWithCurrentProfile(url: feed)
            }
            harness.manager.loadSubscriptions()
            for feed in [followed, unfollowed] {
                let podcast = try XCTUnwrap(harness.manager.subscriptions.first { $0.url == feed }, "\(row.name): \(feed) is in the library")
                let removed = await harness.manager.removeSubscription(podcast)
                XCTAssertTrue(removed, "\(row.name): precondition: \(feed) was unsubscribed")
            }
            XCTAssertEqual(rig.unfollows.pending.map(\.feedUrl), [followed, unfollowed], "\(row.name): precondition: both removals were recorded")

            _ = await harness.sync()
            for _ in 0..<20 { await Task.yield() }   // let any fire-and-forget task show itself

            let ours = RecordingURLProtocol.requests.filter { $0.host == Self.yourPodsHost }
            XCTAssertEqual(UltraOnlyWire.violations(in: ours.map { ($0.method, $0.path) }), [], row.name)
            XCTAssertEqual(ours.map { "\($0.method) \($0.path)" },
                           ["POST /api/yourpods/ultra/clips/played", "POST /api/yourpods/ultra/clips/played", "POST /api/yourpods/ultra/feedback",
                            "DELETE /api/yourpods/ultra/follows"],
                           "\(row.name): exactly the two drain routes, the marks first, then one unfollow")
            let deleted = RecordingURLProtocol.ultraURLs.filter { $0.contains("/ultra/follows") }
                .compactMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "feedUrl" }?.value }
            XCTAssertEqual(deleted, [followed], "\(row.name): the only DELETE is for the followed feed; the unfollowed one's address never left the device")
            XCTAssertEqual(rig.unfollows.pending, [], "\(row.name): both entries are settled")
            XCTAssertTrue(ours.allSatisfy(\.hasAuthorization), "\(row.name): and they are the Ultra account's")
            // The gPodder side: its requests go to its own host, never ours, and a gPodder profile's sync did reach its client.
            let gPodderSide = UltraOnlyOfflineURLProtocol.requests
            XCTAssertTrue(gPodderSide.allSatisfy { $0.host == "cloud.example.com" }, "\(row.name): the gPodder client talks to its own host: \(gPodderSide)")
            XCTAssertEqual(!gPodderSide.isEmpty, row.withGPodderClient, "\(row.name): control: a gPodder sync made its requests and Vault made none")
            XCTAssertEqual([rig.owedMarks, rig.owedVotes], [0, 0], "\(row.name): control: the owed entries went out")
        }
    }

    // MARK: - The coordinator

    /// The requests to our server that carry any of `feeds`, in its URL (plain or percent-encoded) or its body (plain or with the
    /// JSON encoder's escaped slashes).
    private static func requests(_ requests: [CoordinatorWireProtocol.Request], carryingAnyOf feeds: [String]) -> [String] {
        requests.filter { $0.host == CoordinatorWireProtocol.ourHost }.filter { request in
            feeds.contains { feed in
                let forms = [feed, feed.replacingOccurrences(of: "/", with: "\\/"),
                             feed.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? feed]
                return forms.contains { request.url.contains($0) || request.body.contains($0) }
            }
        }.map { "\($0.method) \($0.path)" }
    }

    /// "Keep my sync" uploads nothing of the library. The world is a failed move's, made worse: a failed move leaves no pending adds (asserted), so the library is seeded as pending adds of the YourPods profile
    /// by hand. After `keep` and one full `refreshAndSync` with the gPodder profile active, our server got only allow-listed calls, none
    /// of the move's routes, and no request naming any of the three shows.
    func test_keepMySync_uploadsNothingOfTheLibrary() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder)
        let feeds = ["https://feeds.coordinator-test.invalid/one.xml", "https://feeds.coordinator-test.invalid/two.xml",
                     "https://feeds.coordinator-test.invalid/three.xml"]
        try rig.setLibrary(feeds, of: rig.gPodder.id)
        rig.manager.episodeActionSync.replaceActionMap([
            "a": EpisodeAction(podcast: feeds[0], episode: "https://media.coordinator-test.invalid/1.mp3", guid: "1", action: "play",
                               timestamp: 1_700_000_100, position: 100, started: 0, total: 3600, device: "phone"),
        ])
        rig.purchaseSyncUnlock()
        // A failed move: its upload was refused, and it filed nothing under the YourPods profile.
        CoordinatorWireProtocol.reset(addStatus: 500)
        do {
            try await rig.coordinator.moveLibrary(profileID: rig.yourPods.id)
            XCTFail("precondition: the move fails")
        } catch {}
        XCTAssertEqual(rig.pendingAdds(of: rig.yourPods.id), [], "a failed move files no pending adds")
        // The worst case anyway: the library as the YourPods profile's pending adds.
        UserDefaults.standard.set(feeds, forKey: "pendingSubscriptionAdds_\(rig.yourPods.id)")
        XCTAssertEqual(rig.pendingAdds(of: rig.yourPods.id), Set(feeds), "precondition: the library is pending under the YourPods profile")
        XCTAssertEqual(Self.requests(CoordinatorWireProtocol.requests, carryingAnyOf: feeds), ["POST /api/yourpods/subscriptions/add"],
                       "control: the checker sees the library in the failed move's upload")

        // The listener as they are before choosing: the player attached and their gPodder client wired (its login pull included), so
        // `keep` meets a wired client, the gate is re-applied over it, and the sync below runs playback and queue sync too.
        try await rig.attachPlayer()
        rig.manager.setSyncClient(SyncClientFactory.makeClient(for: rig.gPodder), deviceId: rig.gPodder.deviceId)
        await rig.player?.playbackSyncTask?.value
        CoordinatorWireProtocol.reset()
        try await rig.coordinator.keep(profileID: rig.yourPods.id, acknowledgedSyncUnlock: false)
        XCTAssertTrue(rig.manager.currentSyncClient is GPodderClient, "precondition: the purchase keeps the gPodder client wired")
        await rig.runSync()
        await rig.player?.playbackSyncTask?.value
        for _ in 0..<20 { await Task.yield() }

        let sent = CoordinatorWireProtocol.requests
        let ours = sent.filter { $0.host == CoordinatorWireProtocol.ourHost }.map { "\($0.method) \($0.path)" }
        // Exactly the session check: no other route of ours, so none of the move's routes and nothing off the allow-list.
        XCTAssertEqual(ours, ["POST /auth/session"], "only the Ultra-only session check")
        XCTAssertEqual(Self.requests(sent, carryingAnyOf: feeds), [], "no request to our server names any of the three shows")
        XCTAssertFalse(CoordinatorWireProtocol.own.isEmpty, "control: the gPodder sync ran against the listener's own server")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.yourPods.id)
    }

    /// The Ultra-only re-sign-in sends only the session check: no Sync Unlock proof.
    func test_signInAgain_sendsOnlyTheSessionCheck() async throws {
        let rig = try CoordinatorRig(test: self, active: .gPodder, modeSet: true)
        rig.signedIn = nil
        try await rig.coordinator.signInAgain(password: "right-password")
        let ours = CoordinatorWireProtocol.requests.filter { $0.host == CoordinatorWireProtocol.ourHost }
        XCTAssertEqual(ours.map(\.path), ["/auth/session"])
        XCTAssertEqual(UltraOnlyWire.violations(in: ours.map { ($0.method, $0.path) }), [])
        XCTAssertEqual(CoordinatorWireProtocol.own, [], "the listener's own server is not contacted")
    }

    // MARK: - The Ultra-only sign-in

    /// The requests to our server that carry any of `feeds`, in the URL (plain or percent-encoded) or the body (plain or with the JSON
    /// encoder's escaped slashes).
    private static func requests(_ requests: [ConnectorUltraWire.Request], carryingAnyOf feeds: [String]) -> [String] {
        requests.filter { $0.host == ConnectorUltraWire.ourHost }.filter { request in
            feeds.contains { feed in
                let forms = [feed, feed.replacingOccurrences(of: "/", with: "\\/"),
                             feed.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? feed]
                return forms.contains { request.url.contains($0) || request.body.contains($0) }
            }
        }.map { "\($0.method) \($0.path)" }
    }

    private static let task10Feeds = ["https://feeds.connector-ultra.invalid/one.xml", "https://feeds.connector-ultra.invalid/two.xml"]

    /// The real connector over the recording protocol, a gPodder profile active with a library, this device holding a Sync Unlock it
    /// can prove, and a pending account. Returns the connector after a sign-in for the Ultra plan and a scripted Ultra purchase.
    private func task10World(coordinator: Bool = true) async throws -> (rig: ConnectorUltraRig, connector: SyncSetupConnector,
                                                                         account: AccountSession) {
        let rig = try ConnectorUltraRig(test: self, active: .gPodder)
        rig.deviceHoldsAProof()
        rig.purchaseSyncUnlock()
        try rig.setLibrary(Self.task10Feeds, of: rig.gPodder.id)
        rig.wireOwnClient()
        await rig.scriptAnUltraPurchase()
        ConnectorUltraWire.reset(sessions: [ConnectorUltraWire.session(tier: "pending", isPro: false, ultra: false),
                                            ConnectorUltraWire.session(tier: "pro", isPro: true, ultra: true)])
        let connector = rig.connector(withCoordinator: coordinator)
        let held: AccountSession
        // Deferred, the account stays pending (no proof); today's, the proof unlocks it. The proof itself is what the test asserts.
        switch await connector.signIn(.createForUltra, email: ConnectorUltraRig.email, password: "pw", plan: .ultra) {
        case .needsUnlockOrPro(let account), .ready(let account): held = account
        case let other:
            XCTFail("unexpected sign-in outcome: \(other)")
            throw URLError(.cancelled)
        }
        guard coordinator else { return (rig, connector, held) }
        guard case .purchased(let account) = await connector.buyUltra(held) else {
            XCTFail("precondition: Ultra was bought")
            throw URLError(.cancelled)
        }
        return (rig, connector, account)
    }

    /// The Ultra-only sign-in sends no POST /auth/sync-unlock and creates no second profile, and nothing of the gPodder library reaches
    /// our server (our server learns of a show only when the listener uses Ultra on it). Sign-in, Ultra purchase,
    /// "Keep", then the same again for the same email.
    func test_theUltraOnlySignIn_sendsNoSyncUnlockProof_andCreatesNoSecondProfile() async throws {
        // Control: the same sign-in with no coordinator is today's, and its proof is on the wire, so its absence below is measured.
        let (_, _, _) = try await task10World(coordinator: false)
        XCTAssertTrue(ConnectorUltraWire.ours.contains("POST /auth/sync-unlock"), "control: the recorder sees the proof route")

        let (rig, connector, account) = try await task10World()
        try await connector.connectAccount(account, target: .ultraOnly(acknowledgedSyncUnlock: false))
        await connector.waitForUltraConfirmationForTesting()
        guard case .ready(let again) = await connector.signIn(.createForUltra, email: ConnectorUltraRig.email, password: "pw",
                                                              plan: .ultra) else {
            return XCTFail("expected the same account to sign in again")
        }
        try await connector.connectAccount(again, target: .ultraOnly(acknowledgedSyncUnlock: false))
        await connector.waitForUltraConfirmationForTesting()

        let sent = ConnectorUltraWire.requests
        let ours = sent.filter { $0.host == ConnectorUltraWire.ourHost }
        XCTAssertFalse(ours.isEmpty, "control: the sign-ins and the session checks reached the recorder")
        XCTAssertFalse(ours.contains { $0.path == "/auth/sync-unlock" }, "no Sync Unlock proof: \(ours.map(\.path))")
        XCTAssertEqual(UltraOnlyWire.violations(in: ours.map {
            UltraOnlyWire.Sent(method: $0.method, path: $0.path, hasAuthorization: $0.hasAuthorization, carriesClipId: false)
        }), [])
        XCTAssertEqual(Self.requests(sent, carryingAnyOf: Self.task10Feeds), [], "nothing of the gPodder library")
        XCTAssertEqual(rig.savedYourPods.count, 1, "one YourPods profile")
        XCTAssertEqual(rig.settings.ultraOnlyProfileID, rig.savedYourPods.first?.id)
        XCTAssertEqual(rig.settings.activeProfileId, rig.gPodder.id)
    }

    /// Control for the library check above: a move does carry the library to our server, and the check sees it there.
    func test_theLibraryCheck_seesTheLibraryInAMovesUpload() async throws {
        let (_, connector, account) = try await task10World()
        try? await connector.connectAccount(account, target: .moveLibrary)
        XCTAssertEqual(Self.requests(ConnectorUltraWire.requests, carryingAnyOf: Self.task10Feeds),
                       ["POST /api/yourpods/subscriptions/add"], "the move's upload names the library")
    }

    // MARK: - Where a Pro client is built

    /// Every production root, the Mac's menu-bar kit included.
    private static let productionRoots = ["YourPods/YourPods", "YourPodsWidgets", "YourPodsWatch", "YourPodsComplication",
                                          "YourPodsMenuBarKit"]

    /// The construction sites of a `YourPodsProClient` (recorded 2026-11-24): one per file.
    /// The Ultra resolver adds none: `UltraAccountResolver` builds its client through `Dependencies.makeClient`.
    private static let knownProClientConstructions: [String: Int] = [
        "YourPods/YourPods/Services/Sync/SyncClientFactory.swift": 1,
        "YourPods/YourPods/Services/Sync/SyncSetupConnector.swift": 1,
        "YourPods/YourPods/Views/ProfileSelectionView.swift": 1,
    ]

    /// The spellings that build a Pro client, ICU expressions over code with comments and string text blanked:
    /// - `YourPodsProClient(baseUrl:` and `YourPodsProClient.init(baseUrl:`;
    /// - `.init(baseUrl:` after a type annotation (`let c: YourPodsProClient = .init(baseUrl: …)`), and `Self.init(baseUrl:`.
    ///   The scan cannot see the annotation's type, so it counts every `.init(baseUrl:`, whatever type it builds; none exists today;
    /// - `Self(baseUrl:`, as an extension of the client would spell it. Not scoped to the client's own type: any type's counts.
    /// The two unscoped arms over-match on purpose: a hit outside the pin fails, and a reviewer decides whether it builds a Pro client.
    private static let proClientConstruction =
        #"\bYourPodsProClient\s*(?:\.\s*init\s*)?\(\s*baseUrl\s*:|\.\s*init\s*\(\s*baseUrl\s*:|\bSelf\s*\(\s*baseUrl\s*:"#

    /// How many times `source`'s code builds a Pro client.
    private static func proClientConstructions(in source: String) -> Int {
        let code = String(SourceScanning.masked(source))
        guard let regex = try? NSRegularExpression(pattern: proClientConstruction) else { return -1 }
        return regex.numberOfMatches(in: code, range: NSRange(code.startIndex..., in: code))
    }

    /// The client is built at known sites only, one per file.
    func test_noProductionFile_buildsAProClientOutsideTheKnownSites() throws {
        var found: [String: Int] = [:]
        for file in try SourceScanning.swiftSources(under: Self.productionRoots) {
            let count = Self.proClientConstructions(in: file.text)
            if count != 0 { found[file.path] = count }
        }
        XCTAssertEqual(found, Self.knownProClientConstructions,
                       "a Pro client is built at a new site, a second time in a known file, or no longer at a known one: an Ultra-only client must come from the resolver")
    }

    /// Control: each spelling counts once, two sites in one file count twice, and a comment, a string or a type does not count.
    func test_theProClientScan_countsEverySpelling_andNothingElse() {
        let rows: [(source: String, expected: Int)] = [
            ("let c = YourPodsProClient(baseUrl: u, authProvider: a)", 1),
            ("let c = YourPodsProClient.init( baseUrl : u, authProvider: a)", 1),
            ("let c: YourPodsProClient = .init(baseUrl: u, authProvider: a)", 1),
            ("let c: YourPodsProClient = Self.init(baseUrl: u, authProvider: a)", 1),
            ("extension YourPodsProClient { static func make() -> Self { Self(baseUrl: u, authProvider: a) } }", 1),
            ("let a = YourPodsProClient(baseUrl: u, authProvider: a)\nlet b = YourPodsProClient(baseUrl: v, authProvider: a)", 2),
            // Documented over-match: the unscoped arms count another type's `.init(baseUrl:` and `Self(baseUrl:` too.
            ("let g: GPodderClient = .init(baseUrl: u, username: n, password: p, deviceId: d)", 1),
            ("extension GPodderClient { static func make() -> Self { Self(baseUrl: u, username: n, password: p, deviceId: d) } }", 1),
            ("// let c = YourPodsProClient(baseUrl: u, authProvider: a)", 0),
            (#"let s = "YourPodsProClient(baseUrl: u""#, 0),
            ("let c: YourPodsProClient? = nil", 0),
            ("let g = GPodderClient(baseUrl: u, username: n, password: p, deviceId: d)", 0),
        ]
        for row in rows {
            XCTAssertEqual(Self.proClientConstructions(in: row.source), row.expected, row.source)
        }
    }
}

/// The four-podcast library the browse tests open: one followed, one with an unlocked episode, two never used with Ultra.
/// Each podcast has one episode, `<name>-1`, whose audio is `https://media.browse.invalid/<name>-1.mp3`.
@MainActor
private enum Browse {
    static let followed = "https://feeds.browse.invalid/followed.xml"
    static let unlocked = "https://feeds.browse.invalid/unlocked.xml"
    static let third = "https://feeds.browse.invalid/third.xml"
    static let fourth = "https://feeds.browse.invalid/fourth.xml"
    static let feeds = [followed, unlocked, third, fourth]
    static let library = feeds.map { UltraLibraryEntry(url: $0, title: $0) }

    static func guid(_ feed: String) -> String {
        (URL(string: feed)?.deletingPathExtension().lastPathComponent ?? feed) + "-1"
    }
    static func audio(_ feed: String) -> String { "https://media.browse.invalid/\(guid(feed)).mp3" }
    static func subject(_ feed: String) -> UltraSubject? { UltraSubject(podcastUrl: feed, guid: guid(feed), audioUrl: audio(feed)) }
    static func identifiers(of feed: String) -> Set<String> { [feed, guid(feed), audio(feed)] }

    /// Every library-derived value the browse could put on the wire.
    static var planted: Set<String> { feeds.reduce(into: Set<String>()) { $0.formUnion(identifiers(of: $1)) } }
    /// What the listener chose: the followed podcast, and the unlocked episode with its podcast.
    static var chosen: Set<String> { identifiers(of: unlocked).union([followed]) }

    /// The single read of `feed`'s episode, as `RecordingURLProtocol.Carried.line` spells it.
    static func episodeLine(_ feed: String) -> String {
        "GET /api/yourpods/ultra/episode?enclosureUrl=\(audio(feed))&feedUrl=\(feed)&guid=\(guid(feed))"
    }

    /// The follows list names `followed`; the requests list holds one ready episode of `unlocked`; the allowance is the fixture's.
    static func script() throws {
        RecordingURLProtocol.answer("GET", "/api/yourpods/ultra/follows",
                                    with: #"{"follows":[{"feedUrl":"\#(followed)","createdAt":"2026-10-01T17:40:00Z","pausedSince":null}]}"#)
        RecordingURLProtocol.answer("GET", "/api/yourpods/ultra/requests", with: #"""
            {"requests":[{"id":"r-1","feedUrl":"\#(unlocked)","guid":"\#(guid(unlocked))","enclosureUrl":"\#(audio(unlocked))",
            "state":"ready","source":"tap","charged":10,"cacheHit":false}],"timestamp":"2026-10-01T18:05:00Z"}
            """#)
        let credits = try XCTUnwrap(String(data: try UltraFixtures.data("ultra-credits-response"), encoding: .utf8))
        RecordingURLProtocol.answer("GET", "/api/yourpods/ultra/credits", with: credits)
    }

    /// What a listener's browsing makes the store do, per podcast, with `fresh` as each surface passes it: the page's chip and the
    /// settings sheet (`loadFeed(fresh: false)`), the episode sheet (`loadFeed(fresh: true)`, then the results when the held row or the
    /// request says the episode is ready), and playing it or opening its transcript (`prepareUltraFiles`).
    static func browse(_ store: UltraStore) async throws {
        for feed in feeds {
            let subject = try XCTUnwrap(subject(feed))
            await store.loadFeed(feedUrl: feed, fresh: false)
            await store.loadFeed(feedUrl: feed, fresh: false)
            await store.loadFeed(feedUrl: feed, fresh: true)
            let request = subject.keys.lazy.compactMap { store.requestIndex[$0] }.first
            if UltraResultsLayout.shouldLoadEpisode(held: store.episode(for: subject), request: request) { await store.loadEpisode(subject) }
            await store.prepareUltraFiles(subject: subject)
        }
    }
}

/// Answers "nothing changed" for every feed, so the sync's feed refresh runs its real control flow without a network.
private struct BrowseSilentFetcher: FeedFetching {
    func fetchFeed(url: String, authHeader: String?) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode])? { nil }
}

/// Records every request (method, host, path, whole URL) and fails it at once, so a client built on it never reaches the network.
/// Lock-guarded `static let`, as `RecordingURLProtocol`'s.
private final class UltraOnlyOfflineURLProtocol: URLProtocol {
    struct Request: Equatable, Sendable {
        let method: String
        let host: String
        let path: String
        let url: String
    }

    static let recorded = OSAllocatedUnfairLock<[Request]>(initialState: [])
    static var requests: [Request] { recorded.withLock { $0 } }
    static func reset() { recorded.withLock { $0.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let entry = Request(method: request.httpMethod ?? "GET", host: request.url?.host ?? "", path: request.url?.path ?? "",
                            url: request.url?.absoluteString ?? "")
        Self.recorded.withLock { $0.append(entry) }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
