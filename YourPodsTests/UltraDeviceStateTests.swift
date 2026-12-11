import XCTest
import os
@testable import YourPods

/// The one routine that clears everything Ultra keeps on this device for an account, and the profile delete that uses it. The routine signs an account out, so the rows that matter most are the ones that say when
/// it does not: nothing is signed out unless the profile being removed is the one the Ultra-only mode is in effect for.
@MainActor
final class UltraDeviceStateTests: XCTestCase {

    /// The YourPods profile's account, as `UltraOnlyWireWorld.yourPods` spells it once lowercased.
    private static let account = StoreRig.account
    private static let other = "someone.else@example.com"
    private static let yourPods = UltraOnlyWireWorld.yourPods
    private static let gPodder = UltraOnlyWireWorld.gPodder
    private static let feedUrl = StoreRig.feedUrl
    /// A second live YourPods account on the same server.
    private static let otherYourPods = ServerProfile(name: "Other", baseUrl: "https://sync.yourpods.app", username: "other@example.com",
                                                     deviceId: "yourpodssync", profileType: .yourpodsPro)
    /// A gPodder profile on the YourPods server itself: beside it the mode is barred (the excluded combination).
    private static let ownServerGPodder = ServerProfile(name: "YourPods gPodder", baseUrl: "https://sync.yourpods.app/api/2",
                                                        username: "user", profileType: .gpodder)

    // MARK: - The rig

    /// What the routine did, in order, and how often the Sync Unlock gate was re-applied.
    @MainActor
    private final class Log {
        var lines: [String] = []
        var gateRuns = 0
    }

    /// A vote API that records every send and fails it, so a vote stays owed.
    private actor RecordingVoteAPI: UltraVoteAPI {
        private(set) var sent: [UltraVote] = []
        func submitVote(_ vote: UltraVote) async throws -> UltraFeedbackVote {
            sent.append(vote)
            throw URLError(.notConnectedToInternet)
        }
    }

    @MainActor
    private struct Rig {
        let world: UltraOnlyWireWorld
        let resolver: UltraAccountResolver
        let storeRig: StoreRig
        let entitlements: EntitlementStore
        let played: UltraPlayedOutbox
        let votes: UltraVoteBook
        let voteOutbox: UltraVoteOutbox
        let unfollows: UltraUnfollowOutbox
        let state: UltraDeviceState
        let log: Log

        var store: UltraStore { storeRig.store }
        var defaults: UserDefaults { storeRig.defaults }
    }

    private var rigs: [Rig] = []

    override func tearDown() async throws {
        for rig in rigs { rig.storeRig.removeSuite() }
        rigs = []
        try await super.tearDown()
    }

    /// The Ultra-only world `UltraOnlyWireWorld.ultraOnly(active:)` describes, with the objects `YourPodsApp.init` builds over it, wired as
    /// it wires them. The store is enabled as `account`, so the rows run against a store that has something to forget.
    private func makeRig(world chosen: UltraOnlyWireWorld? = nil, api: (() -> (any UltraAPI)?)? = nil) throws -> Rig {
        let world = chosen ?? .ultraOnly(active: Self.gPodder)
        let log = Log()
        let resolver = world.resolver()
        let storeRig = try StoreRig(api: api ?? { resolver.ultraAPI() })
        let defaults = storeRig.defaults
        let store = storeRig.store
        let entitlements = EntitlementStore(defaults: defaults, appStore: FakeAppStoreClient(), channel: .appStore, build: "26.11.0(1)")
        entitlements.ultraOnlyAccount = { resolver.ultraOnlyAccount?.email }
        entitlements.onSyncAccessChanged = { log.gateRuns += 1 }
        // The app's `ultraAccounts.onChange`: a mode change re-applies the gate, and the store hears the account again.
        resolver.onChange = { [weak store, weak entitlements, weak resolver] change in
            if change == .mode {
                entitlements?.ultraOnlyModeDidChange()
                log.lines.append("modeChanged")
            }
            let key = resolver?.accountKey
            if store?.account == key { store?.reevaluate() } else { store?.accountDidChange(to: key) }
        }
        let played = UltraPlayedOutbox(defaults: defaults, account: { [weak store] in store?.account },
                                       isEnabled: { [weak store] in store?.isEnabled ?? false })
        let votes = UltraVoteBook(defaults: defaults, account: { [weak store] in store?.account })
        store.voteBook = votes
        let voteOutbox = UltraVoteOutbox(book: votes, isEnabled: { [weak store] in store?.isEnabled ?? false })
        let unfollows = UltraUnfollowOutbox(defaults: defaults, account: { [weak store] in store?.account },
                                            isEnabled: { [weak store] in store?.isEnabled ?? false })
        let state = UltraDeviceState(parts: UltraDeviceState.Parts(
            accounts: resolver, store: store, playedOutbox: { played }, voteBook: votes, unfollowOutbox: unfollows,
            stopRun: { log.lines.append("stopRun") },
            dropClipRows: { log.lines.append("dropClipRows") },
            dropCachedFiles: { log.lines.append("dropCachedFiles") },
            dropLocalUltraCopies: { _ in log.lines.append("dropLocalUltraCopies") }))
        let rig = Rig(world: world, resolver: resolver, storeRig: storeRig, entitlements: entitlements, played: played, votes: votes,
                      voteOutbox: voteOutbox, unfollows: unfollows, state: state, log: log)
        rigs.append(rig)
        return rig
    }

    /// The store is on for `account`: its session answered with Ultra, and the resolver hands out a client.
    private func enable(_ rig: Rig, as account: String = UltraDeviceStateTests.account) {
        rig.store.accountDidChange(to: account)
        rig.store.advisoryDidChange(isUltra: true, account: account)
    }

    private static let target = UltraVoteTarget(feedUrl: feedUrl, guid: "ep-1", enclosureUrl: nil, generation: 1, kind: .summary)

    /// The five things Ultra keeps per account in `UserDefaults`, written through the real stores (the votes through a book of that
    /// account's own, so the other account's are not the store's account), and the Ultra-only mode's chosen feeds in the
    /// form the store writes them.
    private func seed(_ rig: Rig, account: String) throws {
        rig.played.record(clipId: "ultra-moment:m1", account: account)
        rig.unfollows.record(feedUrl: Self.feedUrl, account: account)
        rig.defaults.set(try JSONEncoder().encode(UltraSeenRecord(announced: ["r1"], opened: [], pausedPeriod: nil)),
                         forKey: UltraStore.seenKey(account: account))
        UltraVoteBook(defaults: rig.defaults, account: { account }).chooseUp(on: Self.target, shownLanguage: nil)
        rig.defaults.set([UltraFeedKey.key(Self.feedUrl) ?? ""], forKey: UltraStore.chosenFeedsKey(account: account))
    }

    /// The `UserDefaults` keys the five stores use for `account`.
    private static func keys(_ account: String) -> [String] {
        ["ultraSeen_\(account)", "ultraPlayedOutbox_\(account)", "ultraVotes_\(account)", unfollowKey(account),
         "ultraChosenFeeds_\(account)"]
    }

    private static func unfollowKey(_ account: String) -> String { "ultraUnfollowOutbox_\(account)" }

    // MARK: - clear(account:)

    func test_clear_removesEveryStoredPieceForThatAccount_andNothingOfAnother() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.account)
        try seed(rig, account: Self.other)
        enable(rig)
        for key in Self.keys(Self.account) + Self.keys(Self.other) {
            XCTAssertNotNil(rig.defaults.object(forKey: key), "precondition: \(key) is stored")
        }
        XCTAssertNotNil(rig.store.seen, "precondition: the enabled store holds its account's record")
        XCTAssertFalse(rig.votes.entries.isEmpty, "precondition: the book holds its account's vote in memory")

        await rig.state.clear(account: Self.account)

        for key in Self.keys(Self.account) {
            XCTAssertNil(rig.defaults.object(forKey: key), "\(key) is gone")
        }
        for key in Self.keys(Self.other) {
            XCTAssertNotNil(rig.defaults.object(forKey: key), "\(key) belongs to another account and stays")
        }
        XCTAssertEqual(rig.log.lines, ["stopRun", "dropClipRows", "dropCachedFiles"], "the run is stopped before its rows go")
        XCTAssertTrue(rig.store.requests.isEmpty)
        XCTAssertNil(rig.store.seen, "the store's in-memory record went with the stored one")
        XCTAssertTrue(rig.votes.entries.isEmpty, "the book's in-memory table went with the stored one")
        XCTAssertTrue(rig.played.pending.isEmpty)
        XCTAssertTrue(rig.unfollows.pending.isEmpty)
    }

    /// Outboxes are dropped, never drained: a mark, a vote or an unfollow owed by the account must not be sent after it is cleared.
    func test_clear_dropsTheOutboxes_andSendsNothing() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.account)
        enable(rig)
        let follows = [UltraFollow(feedUrl: Self.feedUrl, createdAt: nil, pausedSince: nil)]

        // Control: before the clear, the same three drains reach their APIs, so an empty record afterwards is a measurement.
        let control = RecordingUltraAPI()
        let controlVotes = RecordingVoteAPI()
        await rig.played.drain(using: control)
        await rig.unfollows.drain(using: control, boundTo: nil, follows: follows, libraryKeys: [])
        await rig.voteOutbox.drain(using: controlVotes)
        let controlCalls = await control.calls
        let controlSent = await controlVotes.sent
        XCTAssertEqual(controlCalls, ["clipPlayed", "unfollow"], "control: the mark and the unfollow were owed")
        XCTAssertEqual(controlSent.count, 1, "control: the vote was owed")

        await rig.state.clear(account: Self.account)

        let api = RecordingUltraAPI()
        let voteAPI = RecordingVoteAPI()
        await rig.played.drain(using: api)
        await rig.unfollows.drain(using: api, boundTo: nil, follows: follows, libraryKeys: [])
        await rig.voteOutbox.drain(using: voteAPI)
        let calls = await api.calls
        let sent = await voteAPI.sent
        XCTAssertEqual(calls, [], "nothing owed is sent after the clear")
        XCTAssertEqual(sent, [], "no vote is sent after the clear")
    }

    /// The showcase list is the free examples every YourPods account sees, not the account's history.
    func test_clear_keepsTheShowcaseList() async throws {
        let feeds = [UltraShowcaseFeed(feedUrl: Self.feedUrl, title: "Show")]
        let showcaseAPI = RecordingUltraAPI(showcase: feeds)
        let rig = try makeRig(api: { showcaseAPI })
        enable(rig)
        await rig.store.refreshShowcase()
        XCTAssertEqual(rig.store.showcaseFeeds, feeds, "precondition: the list is read")

        await rig.state.clear(account: Self.account)

        XCTAssertEqual(rig.store.showcaseFeeds, feeds, "the showcase list stays")
    }

    /// The retire path keeps the unfollows the account still owes (they end follows still running on the server, and drain only when
    /// that account is the Ultra account again); a purge (`clear(account:)`) drops all three outboxes.
    func test_clear_keepingOwedUnfollows_dropsTheOtherOutboxes_andKeepsTheUnfollows() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.account)
        enable(rig)

        await rig.state.clear(account: Self.account, keepingOwedUnfollows: true)

        for key in Self.keys(Self.account) where key != Self.unfollowKey(Self.account) {
            XCTAssertNil(rig.defaults.object(forKey: key), "\(key) is gone")
        }
        XCTAssertNotNil(rig.defaults.object(forKey: Self.unfollowKey(Self.account)), "the owed unfollows stay")
        XCTAssertEqual(rig.unfollows.pending.map(\.feedUrl), [Self.feedUrl])

        await rig.state.clear(account: Self.account)

        XCTAssertNil(rig.defaults.object(forKey: Self.unfollowKey(Self.account)), "a plain clear drops the unfollows too")
    }

    /// Clearing an account that is not the store's current one removes its stored record and leaves the store alone: no new epoch, no
    /// loss of what the current account's session loaded. The run and Up Next's clip rows are device-wide and belong to the current
    /// account, so they are left alone too.
    func test_clear_ofAnotherAccount_leavesTheStoreOnForTheCurrentOne() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.account)
        try seed(rig, account: Self.other)
        enable(rig)
        let epoch = rig.store.epoch
        let seen = try XCTUnwrap(rig.store.seen, "precondition: the current account's record is loaded")

        await rig.state.clear(account: Self.other)

        for key in Self.keys(Self.other) {
            XCTAssertNil(rig.defaults.object(forKey: key), "\(key) is gone")
        }
        for key in Self.keys(Self.account) {
            XCTAssertNotNil(rig.defaults.object(forKey: key), "\(key) belongs to the current account and stays")
        }
        XCTAssertEqual(rig.store.epoch, epoch, "the store was not turned off and on for an account it is not on")
        XCTAssertEqual(rig.store.seen, seen)
        XCTAssertTrue(rig.store.isEnabled)
        XCTAssertEqual(rig.log.lines, ["dropCachedFiles"], "the current account's run is not stopped and its clip rows stay")
    }

    // MARK: - clearAfterPurge(account:purgedAt:)

    /// A purge after every write: the caches and every owed write go, as in `clear`, and this device's own Ultra copies go too. Another
    /// account's state stays, and so does the showcase list.
    func test_clearAfterPurge_ofEverythingOwed_dropsTheCachesTheWritesAndTheLocalCopies() async throws {
        let feeds = [UltraShowcaseFeed(feedUrl: Self.feedUrl, title: "Show")]
        let showcaseAPI = RecordingUltraAPI(showcase: feeds)
        let rig = try makeRig(api: { showcaseAPI })
        try seed(rig, account: Self.account)
        try seed(rig, account: Self.other)
        enable(rig)
        await rig.store.refreshShowcase()

        let ranInFull = await rig.state.clearAfterPurge(account: Self.account, purgedAt: Date().addingTimeInterval(60))

        XCTAssertTrue(ranInFull, "the store is on the account: the whole clear ran")
        for key in Self.keys(Self.account) {
            XCTAssertNil(rig.defaults.object(forKey: key), "\(key) is gone")
        }
        for key in Self.keys(Self.other) {
            XCTAssertNotNil(rig.defaults.object(forKey: key), "\(key) belongs to another account and stays")
        }
        XCTAssertEqual(rig.log.lines, ["stopRun", "dropClipRows", "dropLocalUltraCopies", "dropCachedFiles"])
        XCTAssertNil(rig.store.seen)
        XCTAssertTrue(rig.votes.entries.isEmpty)
        XCTAssertEqual(rig.store.showcaseFeeds, feeds, "the showcase list is not history")
    }

    /// Duty 2: a write stamped after the purge is new activity, kept and sent. The caches go all the same.
    func test_clearAfterPurge_keepsTheWritesStampedAfterIt() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.account)
        enable(rig)

        await rig.state.clearAfterPurge(account: Self.account, purgedAt: Date().addingTimeInterval(-3600))

        XCTAssertNil(rig.defaults.object(forKey: "ultraSeen_\(Self.account)"), "the cache goes")
        XCTAssertNil(rig.defaults.object(forKey: "ultraChosenFeeds_\(Self.account)"), "the cache goes")
        XCTAssertEqual(rig.played.pending.map(\.clipId), ["ultra-moment:m1"], "a later mark is kept")
        XCTAssertEqual(rig.unfollows.pending.map(\.feedUrl), [Self.feedUrl], "a later unfollow is kept")
        XCTAssertEqual(rig.votes.pendingVotes(account: Self.account).count, 1, "a later vote is kept")
    }

    /// Of an account the store is not on: its stored pieces go, and the current account's run, clip rows and local copies stay.
    func test_clearAfterPurge_ofAnotherAccount_leavesTheCurrentOnesRunAndCopies() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.other)
        enable(rig)

        let ranInFull = await rig.state.clearAfterPurge(account: Self.other, purgedAt: Date().addingTimeInterval(60))

        XCTAssertFalse(ranInFull, "the store is elsewhere: only part of the clear ran, so the purger keeps no time")
        for key in Self.keys(Self.other) {
            XCTAssertNil(rig.defaults.object(forKey: key), "\(key) is gone")
        }
        XCTAssertEqual(rig.log.lines, ["dropCachedFiles"])
    }

    // MARK: - Which account to retire

    /// The account is retired only when the profile removed is the one the mode is in effect for.
    func test_accountToRetire_table() {
        let inEffect = UltraAccount(profileID: Self.yourPods.id, email: Self.account, binding: .ultraOnly)
        let activeYourPods = UltraAccount(profileID: Self.yourPods.id, email: Self.account, binding: .syncProfile)
        let rows: [(name: String, removed: [ServerProfile], ultraOnly: UltraAccount?, expected: String?)] = [
            ("the Ultra-only profile", [Self.yourPods], inEffect, Self.account),
            ("the Ultra-only profile among others", [Self.gPodder, Self.yourPods], inEffect, Self.account),
            ("a profile that is not the Ultra account", [Self.gPodder], inEffect, nil),
            ("no profile at all", [], inEffect, nil),
            ("mode absent: today's behaviour", [Self.yourPods], nil, nil),
            ("an active YourPods profile is today's path", [Self.yourPods], activeYourPods, nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraDeviceState.accountToRetire(removed: row.removed, ultraOnly: row.ultraOnly), row.expected, row.name)
        }
    }

    /// The instance form reads this device's resolver, before the profiles are removed.
    func test_accountToRetire_readsTheResolver() throws {
        let inEffect = try makeRig()
        XCTAssertEqual(inEffect.state.accountToRetire(removing: [Self.yourPods]), Self.account)
        XCTAssertNil(inEffect.state.accountToRetire(removing: [Self.gPodder]))

        let modeAbsent = try makeRig(world: UltraOnlyWireWorld(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: nil))
        XCTAssertNil(modeAbsent.state.accountToRetire(removing: [Self.yourPods]), "mode absent: the profile delete signs nothing out")

        let modeStoredYourPodsActive = try makeRig(world: UltraOnlyWireWorld(active: Self.yourPods, saved: [Self.gPodder, Self.yourPods],
                                                                              mode: Self.yourPods.id))
        XCTAssertNil(modeStoredYourPodsActive.state.accountToRetire(removing: [Self.yourPods]),
                     "a stored mode that is not in effect (the active profile is the YourPods one) retires nothing")
    }

    /// `accountToRetire` answers one question: which account does the removed profile stand for. It never looks at who is signed in.
    /// Whether the sign-out then runs is `retire`'s own check (`test_retire_signsOutOnlyWhen…`): a different Firebase user signed in
    /// still has the Ultra account retired (its mode and device state cleared), and is not signed out.
    func test_accountToRetire_doesNotLookAtWhoIsSignedIn() throws {
        let world = UltraOnlyWireWorld.ultraOnly(active: Self.gPodder)
        world.signedIn = Self.other
        let rig = try makeRig(world: world)
        XCTAssertEqual(rig.state.accountToRetire(removing: [Self.yourPods]), Self.account)
    }

    // MARK: - retire

    /// The production order: `removeProfiles` reads the account, removes the profile, then retires. By then the profile is gone, so
    /// the resolver already reads the mode as absent, and the routine must still clear the stored mode and the account's state.
    func test_retire_signsOut_clearsTheMode_thenClearsTheState() async throws {
        let rig = try makeRig()
        try seed(rig, account: Self.account)
        enable(rig)
        XCTAssertTrue(rig.store.isEnabled, "precondition: Ultra is on")
        let retiring = try XCTUnwrap(rig.state.accountToRetire(removing: [Self.yourPods]))
        rig.world.saved.removeAll { $0.id == Self.yourPods.id }
        XCTAssertNotNil(rig.world.mode, "precondition: the stored mode outlives the profile")
        XCTAssertNil(rig.resolver.account, "precondition: with the profile gone the resolver reads the mode as absent")
        let gateRunsBefore = rig.log.gateRuns

        await rig.state.retire(account: retiring, signOut: {
            rig.log.lines.append("signOut")
            rig.world.signedIn = nil
        })

        XCTAssertEqual(rig.log.lines, ["signOut", "modeChanged", "stopRun", "dropClipRows", "dropCachedFiles"],
                       "signs out, then clears the mode, then clears the state")
        XCTAssertNil(rig.world.mode, "the stored mode is nil")
        XCTAssertNil(rig.resolver.account)
        XCTAssertNil(rig.entitlements.ultraOnlyAccount(), "the gate no longer treats the mode as in effect")
        XCTAssertEqual(rig.log.gateRuns - gateRunsBefore, 1, "the Sync Unlock gate was re-applied once")
        XCTAssertFalse(rig.store.isEnabled, "Ultra is off for the account")
        for key in Self.keys(Self.account) where key != Self.unfollowKey(Self.account) {
            XCTAssertNil(rig.defaults.object(forKey: key), "\(key) is gone")
        }
        XCTAssertNotNil(rig.defaults.object(forKey: Self.unfollowKey(Self.account)),
                        "the owed unfollows stay: they end follows still running on the server, and only the same account sends them")
    }

    /// `retire` signs out only when it is safe: the signed-in Firebase user is the account being retired, or nobody is signed in
    /// (then `SubscriptionManager.signOut()` still clears a lingering RevenueCat identity). A different signed-in user is never signed
    /// out. In every case the mode is cleared and the account's device state is cleared. Read after the profile is gone, as
    /// `removeProfiles` does.
    func test_retire_signsOutOnlyWhenTheSignedInUserIsTheAccountOrNobody_andClearsTheRestInEveryCase() async throws {
        let rows: [(name: String, signedIn: String?, signsOut: Bool)] = [
            ("the account is signed in", Self.account, true),
            ("the account is signed in under another spelling of its email", "  Listener@Example.com ", true),
            ("a different user is signed in", Self.other, false),
            ("nobody is signed in", nil, true),
        ]
        for row in rows {
            let world = UltraOnlyWireWorld.ultraOnly(active: Self.gPodder)
            let rig = try makeRig(world: world)
            try seed(rig, account: Self.account)
            enable(rig)
            let retiring = try XCTUnwrap(rig.state.accountToRetire(removing: [Self.yourPods]), row.name)
            world.saved.removeAll { $0.id == Self.yourPods.id }
            world.signedIn = row.signedIn
            let gateRunsBefore = rig.log.gateRuns

            await rig.state.retire(account: retiring, signOut: { rig.log.lines.append("signOut") })

            let expected = (row.signsOut ? ["signOut"] : []) + ["modeChanged", "stopRun", "dropClipRows", "dropCachedFiles"]
            XCTAssertEqual(rig.log.lines, expected, "\(row.name): the sign-out \(row.signsOut ? "runs" : "is skipped"), the rest always runs")
            XCTAssertNil(world.mode, "\(row.name): the mode is cleared")
            XCTAssertNil(rig.resolver.account, row.name)
            XCTAssertEqual(rig.log.gateRuns - gateRunsBefore, 1, "\(row.name): the gate was re-applied once")
            XCTAssertFalse(rig.store.isEnabled, row.name)
            for key in Self.keys(Self.account) where key != Self.unfollowKey(Self.account) {
                XCTAssertNil(rig.defaults.object(forKey: key), "\(row.name): \(key) is gone")
            }
        }
    }

    /// The repo's rule, "never sign out a session a saved profile syncs with" (`EntitlementStore.savedProfileUsesSession`): when a
    /// YourPods profile of the same account, on a server, is still saved after the removal, `retire` keeps the session and still clears
    /// the mode and the device state (the owed unfollows kept). Any other remaining profile, including a YourPods profile of another
    /// account, a gPodder profile whose username is the account's email, and a Vault row named for it, signs out as before.
    func test_retire_keepsTheSession_whenARemainingSavedYourPodsProfileIsTheSameAccount() async throws {
        let sameAccount = ServerProfile(name: "YourPods again", baseUrl: "https://sync.yourpods.app", username: " LISTENER@example.com",
                                        profileType: .yourpodsPro)
        let otherAccount = ServerProfile(name: "Other", baseUrl: "https://sync.yourpods.app", username: Self.other,
                                         profileType: .yourpodsPro)
        let gPodderNamedForIt = ServerProfile(name: "g", baseUrl: "https://cloud.example.com", username: Self.account,
                                              profileType: .gpodder)
        let vaultNamedForIt = ServerProfile(name: "Vault Mode", username: Self.account, profileType: .yourpodsPro)
        let rows: [(name: String, alsoRemaining: [ServerProfile], signsOut: Bool)] = [
            ("a YourPods profile of the same account remains", [sameAccount], false),
            ("a YourPods profile of another account remains", [otherAccount], true),
            ("only the gPodder profile remains", [], true),
            ("a gPodder profile whose username is the account's email remains", [gPodderNamedForIt], true),
            ("a Vault row named for the account remains", [vaultNamedForIt], true),
        ]
        for row in rows {
            let world = UltraOnlyWireWorld.ultraOnly(active: Self.gPodder)
            let rig = try makeRig(world: world)
            try seed(rig, account: Self.account)
            enable(rig)
            let retiring = try XCTUnwrap(rig.state.accountToRetire(removing: [Self.yourPods]), row.name)
            world.saved.removeAll { $0.id == Self.yourPods.id }
            world.saved += row.alsoRemaining

            await rig.state.retire(account: retiring, signOut: { rig.log.lines.append("signOut") })

            let expected = (row.signsOut ? ["signOut"] : []) + ["modeChanged", "stopRun", "dropClipRows", "dropCachedFiles"]
            XCTAssertEqual(rig.log.lines, expected, "\(row.name): the sign-out \(row.signsOut ? "runs" : "is skipped"), the rest always runs")
            XCTAssertNil(world.mode, "\(row.name): the mode is cleared")
            XCTAssertFalse(rig.store.isEnabled, row.name)
            for key in Self.keys(Self.account) where key != Self.unfollowKey(Self.account) {
                XCTAssertNil(rig.defaults.object(forKey: key), "\(row.name): \(key) is gone")
            }
            XCTAssertNotNil(rig.defaults.object(forKey: Self.unfollowKey(Self.account)), "\(row.name): the owed unfollows stay")
        }
    }

    // MARK: - The order of the removal's last steps

    /// The removal's last steps, after the profile is gone: with the mode in effect it read absent, while the Ultra account's session
    /// Pro (`isPro`) was still live. In the order `removeProfiles` now uses (retire, then prune) the Sync Unlock gate is never
    /// re-applied as admitted for the gPodder profile. The old order (prune, then retire) is the control: its prune re-applies the
    /// gate while the Ultra account's Pro still counts, which admitted the locked gPodder profile until the sign-out.
    func test_theRemovalsLastSteps_retireBeforeThePrune_neverReapplyTheGateAsAdmitted() async throws {
        @MainActor final class Session { var isPro = true }
        enum Order: String { case retireThenPrune = "retire, then prune", pruneThenRetire = "control: prune, then retire" }
        for order in [Order.retireThenPrune, .pruneThenRetire] {
            let world = UltraOnlyWireWorld.ultraOnly(active: Self.gPodder)
            let rig = try makeRig(world: world)
            let session = Session()
            rig.entitlements.isPro = { session.isPro }
            rig.entitlements.profileAccounts = {
                Set(world.saved.filter { $0.profileType == .yourpodsPro && !$0.isLocal }.compactMap { $0.username.map(EntitlementStore.accountKey) })
            }
            rig.entitlements.recordAccountTier("pro", isPro: true, account: Self.account)   // the Ultra account's own verdict
            XCTAssertEqual(rig.entitlements.status, .locked, "precondition, \(order.rawValue): the mode keeps the Ultra account's Pro off sync")
            var applied: [SyncAccessStatus] = []
            rig.entitlements.onSyncAccessChanged = { applied.append(rig.entitlements.status) }
            let retiring = try XCTUnwrap(rig.state.accountToRetire(removing: [Self.yourPods]))
            world.saved.removeAll { $0.id == Self.yourPods.id }   // the funnel's save
            let signOut: @MainActor () async -> Void = {
                world.signedIn = nil
                session.isPro = false   // `SubscriptionManager.signOut()` drops the session's Pro
            }

            switch order {
            case .retireThenPrune:
                await rig.state.retire(account: retiring, signOut: signOut)
                rig.entitlements.pruneAccountVerdicts()
            case .pruneThenRetire:
                rig.entitlements.pruneAccountVerdicts()
                await rig.state.retire(account: retiring, signOut: signOut)
            }

            XCTAssertEqual(applied.count, 2, "precondition, \(order.rawValue): the gate was re-applied by the mode clear and by the prune")
            let admitted = applied.filter { $0 != .locked }
            if order == .retireThenPrune {
                XCTAssertEqual(admitted, [], "\(order.rawValue): the gate is never re-applied as admitted")
            } else {
                XCTAssertEqual(admitted, [.includedWithPro], "\(order.rawValue): the prune admitted the gPodder profile on the Ultra account's Pro")
            }
            XCTAssertEqual(rig.entitlements.status, .locked, "\(order.rawValue): locked at the end either way")
        }
    }

    // MARK: - Removing the active profile while the mode is in effect

    /// A removal of the active gPodder or Vault profile picks the next sync profile from what remains (`SyncUnlockGate`). While the
    /// mode is in effect the Ultra-only YourPods profile must never be that pick: it would start syncing the library to our server
    /// without the listener's choice, and leave the stored mode naming the active profile.
    func test_promotableProfiles_table() {
        let vault = UltraOnlyWireWorld.vault
        let inEffect = UltraAccount(profileID: Self.yourPods.id, email: Self.account, binding: .ultraOnly)
        let activeYourPods = UltraAccount(profileID: Self.yourPods.id, email: Self.account, binding: .syncProfile)
        let rows: [(name: String, remaining: [ServerProfile], ultraOnly: UltraAccount?, expected: [String])] = [
            ("mode in effect: the Ultra-only profile is left out", [Self.yourPods, vault], inEffect, [vault.id]),
            ("mode in effect, it is the only one left", [Self.yourPods], inEffect, []),
            ("mode in effect, order kept", [vault, Self.yourPods, Self.gPodder], inEffect, [vault.id, Self.gPodder.id]),
            ("mode absent: the input is unchanged", [Self.yourPods, vault], nil, [Self.yourPods.id, vault.id]),
            ("mode stored but not in effect: unchanged", [Self.yourPods, vault], activeYourPods, [Self.yourPods.id, vault.id]),
            // By design, only the profile the mode is in effect for is held back. A second saved
            // YourPods account is an ordinary sync profile and may be promoted, as today.
            ("two saved YourPods profiles, mode in effect for the first: the second may be promoted",
             [Self.yourPods, Self.otherYourPods], inEffect, [Self.otherYourPods.id]),
        ]
        for row in rows {
            let promotable = UltraDeviceState.promotableProfiles(from: row.remaining, ultraOnly: row.ultraOnly)
            XCTAssertEqual(promotable.map(\.id), row.expected, row.name)
        }
    }

    /// The chooser as `removeProfiles` feeds it: the active gPodder profile is removed, the Ultra-only YourPods profile is saved.
    /// With the mode in effect the Ultra-only profile is not activated (Vault, or none, takes over), the mode stays in effect and
    /// nothing is retired; with the mode absent the same profiles promote the YourPods profile, as today.
    func test_removingTheActiveProfile_neverPromotesTheUltraOnlyProfile_whileTheModeIsInEffect() throws {
        let vault = UltraOnlyWireWorld.vault
        let scenarios: [(name: String, saved: [ServerProfile], mode: String?, expected: ServerProfile?)] = [
            ("mode in effect, Vault remains", [Self.gPodder, Self.yourPods, vault], Self.yourPods.id, vault),
            ("mode in effect, only the Ultra-only profile remains: Vault fallback, nothing promoted", [Self.gPodder, Self.yourPods],
             Self.yourPods.id, nil),
            ("mode absent, same profiles: today's promotion", [Self.gPodder, Self.yourPods], nil, Self.yourPods),
            ("mode absent, a YourPods profile before Vault: today's promotion", [Self.gPodder, Self.yourPods, vault], nil, Self.yourPods),
        ]
        for scenario in scenarios {
            let world = UltraOnlyWireWorld(active: Self.gPodder, saved: scenario.saved, mode: scenario.mode)
            let rig = try makeRig(world: world)
            let remaining = scenario.saved.filter { $0.id != Self.gPodder.id }

            let candidates = rig.state.promotableProfiles(from: remaining)
            let target = SyncUnlockGate.nextActiveProfile(from: candidates, entitlements: rig.entitlements)

            XCTAssertEqual(target?.id, scenario.expected?.id, scenario.name)
            XCTAssertNil(rig.state.accountToRetire(removing: [Self.gPodder]), "\(scenario.name): removing gPodder signs nothing out")
            // The removal applied: the chosen profile (or none) is active, the Ultra-only profile is still saved.
            world.saved = remaining
            world.active = target
            if scenario.mode != nil {
                XCTAssertEqual(world.mode, Self.yourPods.id, "\(scenario.name): the mode is untouched")
                XCTAssertEqual(rig.resolver.ultraOnlyAccount?.email, Self.account, "\(scenario.name): the mode is still in effect")
            }
        }
    }

    /// The mode in effect, as the profile list reads it: the resolver's answer, read at each call.
    func test_currentUltraOnlyAccount_isTheModeInEffect_readNow() throws {
        let rows: [(name: String, world: UltraOnlyWireWorld, expected: String?)] = [
            ("mode in effect", .ultraOnly(active: Self.gPodder), Self.yourPods.id),
            ("mode absent", UltraOnlyWireWorld(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods], mode: nil), nil),
            ("mode stored, YourPods active: not in effect",
             UltraOnlyWireWorld(active: Self.yourPods, saved: [Self.gPodder, Self.yourPods], mode: Self.yourPods.id), nil),
        ]
        for row in rows {
            let rig = try makeRig(world: row.world)
            XCTAssertEqual(rig.state.currentUltraOnlyAccount?.profileID, row.expected, row.name)
        }
        let rig = try makeRig()
        XCTAssertEqual(rig.state.currentUltraOnlyAccount?.email, Self.account)
        rig.world.mode = nil
        XCTAssertNil(rig.state.currentUltraOnlyAccount, "read now, never cached")
    }

    /// The excluded same-server combination. The active gPodder profile on our own
    /// server is removed while the stored mode names the saved YourPods profile. The resolver reads that mode as absent, so the YourPods
    /// profile IS promoted, as today, and nothing is retired. Its stored mode then names the active profile, which the activation hook
    /// clears (`YourPodsApp.clearStoredModeNamingTheActiveProfile`), so a later switch to a gPodder profile cannot revive it.
    func test_removingTheActiveSameServerGPodder_promotesTheYourPodsProfile_whileTheModeIsStoredButNotInEffect() throws {
        let world = UltraOnlyWireWorld(active: Self.ownServerGPodder, saved: [Self.ownServerGPodder, Self.yourPods, Self.gPodder],
                                       mode: Self.yourPods.id)
        let rig = try makeRig(world: world)
        XCTAssertNil(rig.resolver.ultraOnlyAccount, "precondition: the mode is stored but not in effect")
        let remaining = [Self.yourPods, Self.gPodder]

        let candidates = rig.state.promotableProfiles(from: remaining)
        let target = SyncUnlockGate.nextActiveProfile(from: candidates, entitlements: rig.entitlements)

        XCTAssertEqual(candidates.map(\.id), [Self.yourPods.id, Self.gPodder.id], "nothing is held back")
        XCTAssertEqual(target?.id, Self.yourPods.id, "the YourPods profile is promoted, as today")
        XCTAssertNil(rig.state.accountToRetire(removing: [Self.ownServerGPodder]), "nothing is signed out")
        world.saved = remaining
        world.active = target
        XCTAssertEqual(world.mode, Self.yourPods.id, "the removal leaves the stored value: the activation hook clears it")
        YourPodsApp.clearStoredModeNamingTheActiveProfile(activeProfileID: world.active?.id, accounts: rig.resolver)
        XCTAssertNil(world.mode)
        world.active = Self.gPodder
        XCTAssertNil(rig.resolver.ultraOnlyAccount, "a later switch to gPodder does not bring the mode into effect")
    }

    // MARK: - forgetMode

    func test_forgetMode_clearsOnlyAModeThatNamesARemovedProfile() throws {
        let rig = try makeRig()
        rig.state.forgetMode(ifNaming: [Self.gPodder])
        XCTAssertEqual(rig.world.mode, Self.yourPods.id, "removing another profile keeps the mode")
        XCTAssertEqual(rig.log.gateRuns, 0)

        rig.state.forgetMode(ifNaming: [Self.gPodder, Self.yourPods])
        XCTAssertNil(rig.world.mode, "removing the profile the mode names clears it")
        XCTAssertEqual(rig.log.gateRuns, 1, "and the gate is re-applied")

        rig.state.forgetMode(ifNaming: [Self.yourPods])
        XCTAssertEqual(rig.log.gateRuns, 1, "mode absent: nothing is cleared, and the gate is not re-applied")
        XCTAssertEqual(rig.log.lines, ["modeChanged"])
    }

    /// A stored mode that is not in effect (the YourPods profile is the active one) is a stale id: it is cleared with its profile and
    /// nothing is signed out or cleared (the profile delete leaves the Firebase session as it does today).
    func test_forgetMode_clearsAStaleModeWithoutTouchingAnAccount() async throws {
        let world = UltraOnlyWireWorld(active: Self.yourPods, saved: [Self.gPodder, Self.yourPods], mode: Self.yourPods.id)
        let rig = try makeRig(world: world)
        try seed(rig, account: Self.account)
        XCTAssertNil(rig.state.accountToRetire(removing: [Self.yourPods]), "precondition: no account is retired")

        rig.state.forgetMode(ifNaming: [Self.yourPods])

        XCTAssertNil(world.mode)
        XCTAssertEqual(rig.log.lines, ["modeChanged"], "no run stopped, no file removed")
        for key in Self.keys(Self.account) {
            XCTAssertNotNil(rig.defaults.object(forKey: key), "\(key) is untouched")
        }
    }

    // MARK: - The remembered session answer

    /// The account's remembered session answer (`SettingsManager.lastUltraAdvisory`) goes with its profile. A removal with the mode
    /// absent (`forgetMode(ifNaming:)`, the funnels' branch when nothing is retired) and a retire both forget it, unless a remaining
    /// saved YourPods profile is still that account. Another account's answer, or a removal of another profile, keeps it.
    func test_removingTheYourPodsProfile_forgetsItsRememberedSessionAnswer() async throws {
        let twin = ServerProfile(name: "YourPods again", baseUrl: "https://sync.yourpods.app", username: "listener@example.com",
                                 deviceId: "yourpodssync", profileType: .yourpodsPro)
        let rows: [(name: String, mode: Bool, removed: [ServerProfile], remaining: [ServerProfile], remembered: String,
                    forgotten: Bool)] = [
            ("the mode absent, the YourPods profile removed", false, [Self.yourPods], [Self.gPodder], Self.account, true),
            ("the mode absent, another profile removed", false, [Self.gPodder], [Self.yourPods], Self.account, false),
            ("the mode absent, another account remembered", false, [Self.yourPods], [Self.gPodder], Self.other, false),
            ("the mode absent, the same account still saved", false, [Self.yourPods], [Self.gPodder, twin], Self.account, false),
            ("the mode in effect, its profile removed: retired", true, [Self.yourPods], [Self.gPodder], Self.account, true),
        ]
        for row in rows {
            let world = UltraOnlyWireWorld(active: Self.gPodder, saved: [Self.gPodder, Self.yourPods, twin].filter {
                row.remaining.contains($0) || row.removed.contains($0)
            }, mode: row.mode ? Self.yourPods.id : nil)
            let rig = try makeRig(world: world)
            let settings = SettingsManager(defaults: rig.defaults)
            settings.lastUltraAdvisory = (isUltra: true, account: row.remembered)
            let retiring = rig.state.accountToRetire(removing: row.removed)
            XCTAssertEqual(retiring != nil, row.mode, "\(row.name): precondition")
            world.saved = row.remaining
            if let retiring {
                await rig.state.retire(account: retiring, signOut: { world.signedIn = nil })
            } else {
                rig.state.forgetMode(ifNaming: row.removed)
            }
            XCTAssertEqual(settings.lastUltraAdvisory == nil, row.forgotten, row.name)
        }
    }

    // MARK: - The wiring (source scans)

    private func source(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text from `signature` through its closing brace of the code with comments blanked and string text kept, found by counting
    /// braces.
    private func body(of signature: String, in source: String) throws -> String {
        let text = String(SourceScanning.masked(source, keepStrings: true))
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
        throw NSError(domain: "UltraDeviceStateTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "unclosed `\(signature)`"])
    }

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    private func flattened(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// `removeProfiles` is the one funnel for the profile list, Delete My Account and Change Password. It reads the account to retire
    /// before the profiles go, retires (signs out and clears the mode) BEFORE the verdicts are pruned (in between
    /// the mode reads absent while the Ultra account's Pro is still the session's, and a prune would re-apply the gate as admitted),
    /// forgets a stale mode after the prune as before, and names no store, outbox or defaults key itself.
    func test_removeProfiles_retiresThroughTheOneRoutine() throws {
        let view = try source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let removal = try body(of: "private func removeProfiles(", in: view)

        XCTAssertEqual(count(".accountToRetire(removing:", in: removal), 1, "the account is read once")
        XCTAssertEqual(count(".retire(", in: removal), 1, "and retired once")
        XCTAssertEqual(count(".forgetMode(ifNaming:", in: removal), 1, "a stale mode is forgotten once")
        let read = try XCTUnwrap(removal.range(of: ".accountToRetire(removing:"))
        let save = try XCTUnwrap(removal.range(of: "UserDefaults.standard.set(encoded, forKey: \"serverProfiles\")"))
        let prune = try XCTUnwrap(removal.range(of: "entitlements.pruneAccountVerdicts()"))
        let retire = try XCTUnwrap(removal.range(of: ".retire("))
        let forget = try XCTUnwrap(removal.range(of: ".forgetMode(ifNaming:"))
        XCTAssertLessThan(read.lowerBound, save.lowerBound, "the account is read before the profile is removed: after it, the resolver reads the mode as absent")
        XCTAssertLessThan(retire.lowerBound, prune.lowerBound, "retired before the verdicts are pruned")
        XCTAssertLessThan(prune.lowerBound, forget.lowerBound, "with nothing to retire, the order is as before: prune, then forget")
        XCTAssertEqual(count("entitlements.pruneAccountVerdicts()", in: removal), 1, "pruned once, whichever branch runs")

        // The sign-out is the app's two calls on consecutive lines (the sign-out convention guard reads them as a pair), and it is
        // inside the retire call: nothing else in the funnel signs anything out.
        XCTAssertEqual(count("FirebaseAuthProvider().signOut()", in: removal), 1)
        XCTAssertTrue(flattened(removal).contains("await FirebaseAuthProvider().signOut() subscriptionManager.signOut()"))
        let signOut = try XCTUnwrap(removal.range(of: "FirebaseAuthProvider().signOut()"))
        XCTAssertGreaterThan(signOut.lowerBound, retire.lowerBound, "the sign-out is what `retire` is handed")

        for forbidden in ["Outbox", "VoteBook", "ultraSeen", "ultraVotes", "removeObject", "dropAll", "forgetDeviceState", ".clear(account:",
                          "TranscriptService", "ChapterService", "UltraStore", "clearUltraOnly"] {
            XCTAssertFalse(removal.contains(forbidden), "the funnel reaches Ultra's state only through `UltraDeviceState`: \(forbidden)")
        }
        XCTAssertTrue(removal.contains("playerManager.ultraDeviceState"), "reached through the player manager the view holds")
    }

    /// The chooser is fed what the routine says may be promoted, once, and with the mode absent that is `remaining` itself.
    func test_removeProfiles_feedsTheChooserOnlyWhatMayBePromoted() throws {
        let view = try source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let removal = try body(of: "private func removeProfiles(", in: view)
        let flat = flattened(removal)
        XCTAssertEqual(count(".promotableProfiles(from: remaining)", in: removal), 1)
        XCTAssertTrue(flat.contains("playerManager.ultraDeviceState?.promotableProfiles(from: remaining) ?? remaining"),
                      "no routine: the chooser sees `remaining`, as before")
        XCTAssertEqual(count("SyncUnlockGate.nextActiveProfile(", in: removal), 1)
        XCTAssertTrue(flat.contains("SyncUnlockGate.nextActiveProfile(from: candidates,"), "the chooser takes the filtered list")
        let filter = try XCTUnwrap(removal.range(of: ".promotableProfiles(from: remaining)"))
        let chooser = try XCTUnwrap(removal.range(of: "SyncUnlockGate.nextActiveProfile("))
        let save = try XCTUnwrap(removal.range(of: "UserDefaults.standard.set(encoded, forKey: \"serverProfiles\")"))
        XCTAssertLessThan(filter.lowerBound, chooser.lowerBound)
        XCTAssertLessThan(chooser.lowerBound, save.lowerBound, "read before the profiles go: afterwards the resolver reads the mode as absent")
    }

    /// A removal that names the stored mode's profile while the app built no routine clears and signs out nothing; it says so.
    func test_removeProfiles_logsWhenTheModeNamesARemovedProfileAndThereIsNoRoutine() throws {
        let view = try source("YourPods/YourPods/Views/ProfileSelectionView.swift")
        let removal = try body(of: "private func removeProfiles(", in: view)
        let flat = flattened(removal)
        XCTAssertTrue(flat.contains("settings.ultraOnlyProfileID"), "reads the stored mode, read-only")
        XCTAssertFalse(flat.contains("settings.ultraOnlyProfileID ="), "and never writes it")
        XCTAssertTrue(flat.contains(".error(\"⟦ULTRA⟧"), "the missing routine is an error in the log")
    }

    func test_theApp_buildsTheRoutine_andAssignsItToThePlayerManagerOnce() throws {
        let app = try source("YourPods/YourPods/YourPodsApp.swift")
        let initText = try body(of: "    init() {", in: app)
        XCTAssertEqual(count("player.ultraDeviceState =", in: initText), 1, "YourPodsApp.init assigns the routine once")
        XCTAssertEqual(count("UltraDeviceState(parts:", in: initText), 1, "and builds it once")
        let assign = try XCTUnwrap(initText.range(of: "player.ultraDeviceState ="))
        for earlier in ["player.ultraRun = ultraPlayer", "player.ultraPlayedOutbox = ", "let ultraVotes = UltraVoteBook(",
                        "let unfollows = UltraUnfollowOutbox(", "let ultra = UltraStore("] {
            let at = try XCTUnwrap(initText.range(of: earlier), "no `\(earlier)` in init")
            XCTAssertLessThan(at.lowerBound, assign.lowerBound, "`\(earlier)` comes before the routine is assigned")
        }
        let build = try XCTUnwrap(initText.range(of: "UltraDeviceState(parts:"))
        let parts = String(initText[build.lowerBound...].prefix(2_500))
        let flat = flattened(parts)
        for row in ["accounts: ultraAccounts", "store: ultra", "voteBook: ultraVotes", "unfollowOutbox: unfollows",
                    "TranscriptService.shared.removeCachedUltraTranscripts()", "ChapterService.shared.clearUltraMemo()",
                    "ultraPlayer", "dropClipRowsLocally()"] {
            XCTAssertTrue(flat.contains(row), "the routine's parts name `\(row)`")
        }
        let manager = try source("YourPods/YourPods/State/PlayerManager.swift")
        XCTAssertEqual(count("@ObservationIgnored var ultraDeviceState: UltraDeviceState?", in: manager), 1)
    }
}
