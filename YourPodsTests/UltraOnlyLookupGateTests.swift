import XCTest
import Observation
import os
@testable import YourPods

/// In Ultra-only mode our server may learn of a podcast or an episode only when the listener chooses to use Ultra on it.
/// Opening a library podcast's page, its settings or an episode screen must not send its feed address. The
/// gate lives in `UltraStore`, keyed off `servesUltraOnly` (the inverse of `recordsTierVerdict`): with the mode absent every lookup
/// goes out exactly as before.
///
/// A real store over a scripted `UltraAPI` that records what each read carried. No real time passes: every action is awaited.
@MainActor
final class UltraOnlyLookupGateTests: XCTestCase {

    // MARK: - The world

    static let account = "listener@example.com"
    static let followed = "https://feeds.lookups.invalid/followed.xml"
    static let requested = "https://feeds.lookups.invalid/requested.xml"
    static let plain = "https://feeds.lookups.invalid/plain.xml"
    static let other = "https://feeds.lookups.invalid/other.xml"
    static let showcase = "https://feeds.lookups.invalid/showcase.xml"
    static let library = [followed, requested, plain, other, showcase]

    static func key(_ feed: String) -> String { UltraFeedKey.key(feed) ?? "" }

    static func subject(_ feed: String, _ guid: String) -> UltraSubject? {
        UltraSubject(podcastUrl: feed, guid: guid, audioUrl: "https://media.lookups.invalid/\(guid).mp3")
    }

    /// A box the store's `recordsTierVerdict` reads, so a test can set or clear the mode under a running store.
    final class ModeBox { var ultraOnly: Bool; init(_ on: Bool) { ultraOnly = on } }

    struct Rig {
        let store: UltraStore
        let api: UltraLookupGateAPI
        let mode: ModeBox
        let defaults: UserDefaults
        let suite: String
        let votes: UltraVoteBook
    }

    /// An enabled store over `api`, in the mode or not, its library `library`. The store's `defaults` are `defaults` when given (a
    /// relaunch over the same stored values), else a fresh suite that the test removes.
    func makeRig(ultraOnly: Bool, api: UltraLookupGateAPI = UltraLookupGateAPI(), defaults given: (UserDefaults, String)? = nil,
                 account: String = UltraOnlyLookupGateTests.account, enable: Bool = true) throws -> Rig {
        let suite = given?.1 ?? "UltraOnlyLookupGateTests.\(UUID().uuidString)"
        let defaults = try given?.0 ?? XCTUnwrap(UserDefaults(suiteName: suite))
        if given == nil {
            defaults.removePersistentDomain(forName: suite)
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        }
        let mode = ModeBox(ultraOnly)
        let store = UltraStore(
            api: { api },
            library: { Self.library.map { UltraLibraryEntry(url: $0, title: $0) } },
            isConnected: { true },
            settingsManager: SettingsManager(defaults: defaults),
            subscriptionManager: SubscriptionManager(),
            scheduler: UltraRefreshScheduler(sleep: { _ in throw CancellationError() }),
            defaults: defaults,
            recordsTierVerdict: { !mode.ultraOnly })
        let votes = UltraVoteBook(defaults: defaults, account: { [weak store] in store?.account })
        store.voteBook = votes
        if enable {
            store.accountDidChange(to: account)
            store.advisoryDidChange(isUltra: true, account: account)
            XCTAssertTrue(store.isEnabled, "precondition: the store is enabled")
        }
        return Rig(store: store, api: api, mode: mode, defaults: defaults, suite: suite, votes: votes)
    }

    /// Loads the follows (`followed`) and the requests (one ready episode of `requested`).
    func loadLists(_ rig: Rig, follows: [String] = [followed], requests: [(feed: String, guid: String, state: String)]? = nil) async {
        await rig.api.script(follows: follows.map { UltraFollow(feedUrl: $0, createdAt: nil, pausedSince: nil) },
                             requests: (requests ?? [(Self.requested, "r-1", "ready")]).map(UltraLookupGateAPI.request))
        await rig.store.refresh()
        XCTAssertTrue(rig.store.requestsLoaded && rig.store.followsLoaded, "precondition: both lists loaded")
    }

    // MARK: - The feed predicate (rules 2, 3, 4)

    /// Whether `loadFeed` reaches `GET /ultra/episodes?feedUrl=`, per the mode and the podcast's standing. The chip and the settings
    /// sheet pass `fresh: false`, the episode sheet `fresh: true`; both are driven.
    func test_loadFeed_asksTheServer_onlyAboutAFeedTheListenerChose_inUltraOnlyMode() async throws {
        let rows: [(name: String, ultraOnly: Bool, lists: Bool, feed: String, prepare: (@MainActor (Rig) async throws -> Void)?, sent: Bool)] = [
            ("mode absent, a plain library podcast: today's read", false, true, Self.plain, nil, true),
            ("mode absent, lists not loaded: today's read", false, false, Self.plain, nil, true),
            ("mode on, a plain library podcast", true, true, Self.plain, nil, false),
            ("mode on, lists not loaded: not known yet is not a yes", true, false, Self.plain, nil, false),
            ("mode on, lists not loaded, even a podcast the lists would name", true, false, Self.followed, nil, false),
            ("mode on, followed", true, true, Self.followed, nil, true),
            ("mode on, an episode of it in the requests list", true, true, Self.requested, nil, true),
            ("mode on, the server's showcase podcast", true, true, Self.showcase, { rig in
                await rig.api.script(showcase: [UltraShowcaseFeed(feedUrl: Self.showcase, title: "Example")])
                await rig.store.refreshShowcase()
                XCTAssertTrue(rig.store.isShowcase(feedUrl: Self.showcase), "precondition: listed")
            }, true),
            ("mode on, the listener tapped Unlock on one of its episodes (refused)", true, true, Self.plain, { rig in
                await rig.store.unlock(try XCTUnwrap(Self.subject(Self.plain, "p-1")))
            }, true),
            ("mode on, the listener turned automatic on for it", true, true, Self.plain, { rig in
                await rig.api.script(follow: UltraFollow(feedUrl: Self.plain, createdAt: nil, pausedSince: nil))
                await rig.store.setFollowing(feedUrl: Self.plain, on: true)
            }, true),
            ("mode on, the listener rated one of its episodes", true, true, Self.plain, { rig in
                let target = try XCTUnwrap(UltraVoteTarget.make(feedUrl: Self.plain, guid: "p-1", enclosureUrl: nil, generation: 1,
                                                                kind: .summary))
                rig.votes.chooseUp(on: target, shownLanguage: nil)
                rig.store.reevaluate()
            }, true),
        ]
        for row in rows {
            for fresh in [false, true] {
                let rig = try makeRig(ultraOnly: row.ultraOnly)
                if row.lists { await loadLists(rig) }
                if let prepare = row.prepare { try await prepare(rig) }
                await rig.api.resetReads()
                await rig.store.loadFeed(feedUrl: row.feed, fresh: fresh)
                let reads = await rig.api.feedReads
                XCTAssertEqual(reads, row.sent ? [row.feed] : [], "\(row.name), fresh \(fresh)")
            }
        }
    }

    /// A feed address with no feed key is never sent: the store cannot tell whether it was chosen.
    func test_loadFeed_sendsNothing_forAnAddressWithNoFeedKey_inUltraOnlyMode() async throws {
        let rig = try makeRig(ultraOnly: true)
        await loadLists(rig)
        await rig.store.loadFeed(feedUrl: "   ", fresh: true)
        let reads = await rig.api.feedReads
        XCTAssertEqual(reads, [])
    }

    /// The views' answer (`mayLookUpFeed`) agrees with the gate, flips when the lists land, and is always yes with the mode absent.
    func test_mayLookUpFeed_isTheGatesAnswer_andTurnsYesWhenTheListsLand() async throws {
        let ordinary = try makeRig(ultraOnly: false)
        XCTAssertTrue(ordinary.store.mayLookUpFeed(feedUrl: Self.plain), "mode absent: always yes")
        XCTAssertTrue(ordinary.store.mayLookUpFeed(feedKey: Self.key(Self.plain)))

        let rig = try makeRig(ultraOnly: true)
        XCTAssertTrue(rig.store.ultraOnlyMode, "the store took the mode when it was evaluated")
        XCTAssertFalse(rig.store.mayLookUpFeed(feedUrl: Self.followed), "lists not loaded: not yet")
        await loadLists(rig)
        XCTAssertTrue(rig.store.mayLookUpFeed(feedUrl: Self.followed), "followed")
        XCTAssertTrue(rig.store.mayLookUpFeed(feedKey: Self.key(Self.requested)), "requested")
        XCTAssertFalse(rig.store.mayLookUpFeed(feedUrl: Self.plain), "plain")
        XCTAssertFalse(rig.store.mayLookUpFeed(feedUrl: "   "), "no feed key: no")
        XCTAssertEqual(rig.store.chosenFeedKeys, [Self.key(Self.followed), Self.key(Self.requested)])
    }

    /// `chosenFeedKeys` is observed by views, so a poll that changes nothing must not write it.
    func test_chosenFeedKeys_isWrittenOnlyWhenItChanges() async throws {
        let rig = try makeRig(ultraOnly: true)
        await loadLists(rig)
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = rig.store.chosenFeedKeys } onChange: { fired.withLock { $0 = true } }
        await rig.store.refresh()
        XCTAssertFalse(fired.withLock { $0 }, "an unchanged poll writes nothing")
        await rig.api.script(requests: [UltraLookupGateAPI.request((Self.other, "o-1", "processing"))])
        await rig.store.refresh()
        XCTAssertTrue(fired.withLock { $0 }, "a new feed in the requests list is a change")
        XCTAssertTrue(rig.store.chosenFeedKeys.contains(Self.key(Self.other)))
    }

    // MARK: - The episode predicate (rule 5)

    /// Whether `loadEpisode` (fresh or not) and `rereadEpisode` reach `GET /ultra/episode`, per the mode and the episode's standing.
    /// The followed podcast's read holds one row per state, so a row the account did not ask for (`available`, `unavailable`) is held
    /// beside its own ones.
    func test_episodeReads_askTheServer_onlyAboutAnEpisodeTheListenerChose_inUltraOnlyMode() async throws {
        let heldRows: [(guid: String, state: String)] = [("f-ready", "ready"), ("f-processing", "processing"), ("f-failed", "failed"),
                                                     ("f-available", "available"), ("f-unavailable", "unavailable")]
        let rows: [(name: String, ultraOnly: Bool, feed: String, guid: String, prepare: (@MainActor (Rig) async throws -> Void)?,
                    sent: Bool)] = [
            ("mode absent, an episode nothing names: today's read", false, Self.plain, "p-1", nil, true),
            ("mode on, an episode nothing names", true, Self.plain, "p-1", nil, false),
            ("mode on, in the requests list", true, Self.requested, "r-1", nil, true),
            ("mode on, held ready (this account unlocked it)", true, Self.followed, "f-ready", nil, true),
            ("mode on, held processing (this account's request)", true, Self.followed, "f-processing", nil, true),
            ("mode on, held failed (this account asked)", true, Self.followed, "f-failed", nil, true),
            ("mode on, held only as available (processed for someone else)", true, Self.followed, "f-available", nil, false),
            ("mode on, held only as unavailable", true, Self.followed, "f-unavailable", nil, false),
            ("mode on, of a followed podcast but not held", true, Self.followed, "f-unknown", nil, false),
            ("mode on, just tapped (refused)", true, Self.plain, "p-1", { rig in
                await rig.store.unlock(try XCTUnwrap(Self.subject(Self.plain, "p-1")))
            }, true),
            ("mode on, the target of a rating", true, Self.plain, "p-1", { rig in
                let target = try XCTUnwrap(UltraVoteTarget.make(feedUrl: Self.plain, guid: "p-1", enclosureUrl: nil, generation: 1,
                                                                kind: .summary))
                rig.votes.chooseUp(on: target, shownLanguage: nil)
            }, true),
            ("mode on, a rating of another episode of the podcast does not count", true, Self.plain, "p-1", { rig in
                let target = try XCTUnwrap(UltraVoteTarget.make(feedUrl: Self.plain, guid: "p-2", enclosureUrl: nil, generation: 1,
                                                                kind: .summary))
                rig.votes.chooseUp(on: target, shownLanguage: nil)
            }, false),
            ("mode on, a showcase episode", true, Self.showcase, "s-1", { rig in
                await rig.api.script(showcase: [UltraShowcaseFeed(feedUrl: Self.showcase, title: "Example")])
                await rig.store.refreshShowcase()
            }, true),
        ]
        typealias Read = (name: String, run: @MainActor (UltraStore, UltraSubject) async -> Void)
        let reads: [Read] = [("loadEpisode", { await $0.loadEpisode($1) }), ("loadEpisode fresh", { await $0.loadEpisode($1, fresh: true) }),
                             ("rereadEpisode", { await $0.rereadEpisode($1) })]
        for row in rows {
            for read in reads {
                let rig = try makeRig(ultraOnly: row.ultraOnly)
                await rig.api.script(feed: [Self.followed: UltraLookupGateAPI.feed(heldRows)])
                await loadLists(rig)
                await rig.store.loadFeed(feedUrl: Self.followed, fresh: true)
                if let prepare = row.prepare { try await prepare(rig) }
                await rig.api.resetReads()
                let subject = try XCTUnwrap(Self.subject(row.feed, row.guid))
                await read.run(rig.store, subject)
                let sent = await rig.api.episodeReads
                XCTAssertEqual(sent.count, row.sent ? 1 : 0, "\(row.name), \(read.name): \(sent)")
            }
        }
    }

    /// A rating's 409 re-reads its episode (`rereadEpisode(for:)`): the rating is the listener's, so the read goes out in the mode. A
    /// target with no guid names its audio, so the re-read needs no held row to address the episode.
    func test_aStaleRatingsReread_goesOut_inUltraOnlyMode() async throws {
        let rig = try makeRig(ultraOnly: true)
        await loadLists(rig)
        let target = try XCTUnwrap(UltraVoteTarget.make(feedUrl: Self.plain, guid: nil, enclosureUrl: "https://media.lookups.invalid/p-1.mp3",
                                                        generation: 1, kind: .summary))
        rig.votes.chooseUp(on: target, shownLanguage: nil)
        await rig.api.resetReads()
        await rig.store.rereadEpisode(for: target)
        let sent = await rig.api.episodeReads
        XCTAssertEqual(sent.count, 1, "the rated episode is read again")
    }

    /// Rule 6 for episodes: a ready row read under an ordinary account does not let its episode through once the mode is on.
    func test_settingTheMode_dropsTheRowsThatWouldLetAnEpisodeThrough() async throws {
        let rig = try makeRig(ultraOnly: false)
        await rig.api.script(feed: [Self.plain: UltraLookupGateAPI.feed([("p-1", "ready")])])
        await rig.store.loadFeed(feedUrl: Self.plain, fresh: true)
        let subject = try XCTUnwrap(Self.subject(Self.plain, "p-1"))
        XCTAssertEqual(rig.store.episode(for: subject)?.state, .ready, "precondition: held ready under the ordinary account")
        rig.mode.ultraOnly = true
        rig.store.reevaluate()
        await rig.api.resetReads()
        await rig.store.loadEpisode(subject)
        await rig.store.prepareUltraFiles(subject: subject)
        let sent = await rig.api.episodeReads
        XCTAssertEqual(sent, [], "the ordinary account's row lets nothing through")
    }

    // MARK: - The stored set (rule 3): device-only, per account, feed keys

    private func stored(_ rig: Rig, account: String = UltraOnlyLookupGateTests.account) -> Set<String>? {
        rig.defaults.stringArray(forKey: UltraStore.chosenFeedsKey(account: account)).map(Set.init)
    }

    /// An unlock that fell off the server's 200-row requests list is still found after a relaunch: what the listener chose is kept
    /// on the device for the account, as feed keys, and a new store over the same defaults reads it before any list lands.
    func test_theChosenFeeds_surviveARelaunch_asFeedKeys() async throws {
        let first = try makeRig(ultraOnly: true)
        await loadLists(first)
        XCTAssertEqual(stored(first), [Self.key(Self.followed), Self.key(Self.requested)], "feed keys, not addresses")

        let relaunched = try makeRig(ultraOnly: true, defaults: (first.defaults, first.suite))
        XCTAssertFalse(relaunched.store.requestsLoaded, "precondition: no list has landed")
        XCTAssertTrue(relaunched.store.mayLookUpFeed(feedUrl: Self.requested), "the stored choice is known at once")
        await relaunched.store.loadFeed(feedUrl: Self.requested, fresh: true)
        await relaunched.store.loadFeed(feedUrl: Self.plain, fresh: true)
        let reads = await relaunched.api.feedReads
        XCTAssertEqual(reads, [Self.requested], "the stored podcast is read; a plain one still is not")
    }

    /// The set is the account's: another account on the same device finds nothing in it.
    func test_theChosenFeeds_areKeptPerAccount() async throws {
        let first = try makeRig(ultraOnly: true)
        await loadLists(first)
        let other = try makeRig(ultraOnly: true, defaults: (first.defaults, first.suite), account: "someone.else@example.com")
        XCTAssertFalse(other.store.mayLookUpFeed(feedUrl: Self.requested), "another account's choices are not this one's")
        await other.store.loadFeed(feedUrl: Self.requested, fresh: true)
        let reads = await other.api.feedReads
        XCTAssertEqual(reads, [])
        XCTAssertNil(stored(other, account: "someone.else@example.com"))
    }

    /// Removing the account's Ultra state on this device (`UltraDeviceState.clear` → `forgetDeviceState`) removes the set, stored and
    /// in memory.
    func test_forgettingTheAccountsDeviceState_removesTheChosenFeeds() async throws {
        let rig = try makeRig(ultraOnly: true)
        await loadLists(rig)
        XCTAssertNotNil(stored(rig), "precondition")
        rig.store.forgetDeviceState(account: Self.account)
        XCTAssertNil(stored(rig), "the stored set is gone")
        XCTAssertEqual(rig.store.chosenFeedKeys, [], "and the store forgot it")
        let relaunched = try makeRig(ultraOnly: true, defaults: (rig.defaults, rig.suite))
        XCTAssertFalse(relaunched.store.mayLookUpFeed(feedUrl: Self.requested))
    }

    /// With the mode absent nothing is stored: an ordinary account's device state is as it was.
    func test_theChosenFeeds_areNotStored_withTheModeAbsent() async throws {
        let rig = try makeRig(ultraOnly: false)
        await loadLists(rig)
        XCTAssertNil(stored(rig))
    }

    /// A refused tap wrote nothing on the server, so there is nothing to find after a relaunch: it lets the lookup through this session
    /// only. An answered unlock is the server's record too, and is stored.
    func test_onlyAnAnsweredTap_isStored() async throws {
        let rig = try makeRig(ultraOnly: true)
        await loadLists(rig)
        await rig.store.unlock(try XCTUnwrap(Self.subject(Self.plain, "p-1")))
        XCTAssertTrue(rig.store.chosenFeedKeys.contains(Self.key(Self.plain)), "this session: the tap is the listener's choice")
        XCTAssertFalse(stored(rig)?.contains(Self.key(Self.plain)) == true, "a refused tap is not stored")
        await rig.api.script(unlock: UltraEpisodeAnswer(state: UltraLookupGateAPI.state("o-1", "processing"), retryAfterSec: nil))
        await rig.store.unlock(try XCTUnwrap(Self.subject(Self.other, "o-1")))
        XCTAssertTrue(stored(rig)?.contains(Self.key(Self.other)) == true, "an answered unlock is stored")
        await rig.store.setFollowing(feedUrl: Self.showcase, on: true)   // no follow answer is scripted: refused
        XCTAssertTrue(rig.store.chosenFeedKeys.contains(Self.key(Self.showcase)), "this session: the tap is the listener's choice")
        XCTAssertFalse(stored(rig)?.contains(Self.key(Self.showcase)) == true, "a refused follow is not stored")
        await rig.api.script(follow: UltraFollow(feedUrl: Self.plain, createdAt: nil, pausedSince: nil))
        await rig.store.setFollowing(feedUrl: Self.plain, on: true)
        XCTAssertTrue(stored(rig)?.contains(Self.key(Self.plain)) == true, "an answered follow is stored")
    }

    /// The set is written only when it grows: a poll that changes nothing writes nothing.
    func test_theChosenFeeds_areWrittenOnlyWhenTheyGrow() async throws {
        let suite = "UltraOnlyLookupGateTests.recording.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UltraRecordingDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let rig = try makeRig(ultraOnly: true, defaults: (defaults, suite))
        await loadLists(rig)
        let key = UltraStore.chosenFeedsKey(account: Self.account)
        let first = defaults.writes.filter { $0 == "set \(key)" }.count
        XCTAssertTrue((1...2).contains(first), "the first lists grow the set: at most one write per list (\(first))")
        await rig.store.refresh()
        await rig.store.refresh()
        XCTAssertEqual(defaults.writes.filter { $0 == "set \(key)" }.count, first, "unchanged polls write nothing")
        await rig.api.script(requests: [UltraLookupGateAPI.request((Self.other, "o-1", "processing"))])
        await rig.store.refresh()
        XCTAssertEqual(defaults.writes.filter { $0 == "set \(key)" }.count, first + 1, "a new chosen feed is one more write")
    }

    // MARK: - The unlock card (rule 7)

    /// What the episode sheet tells the unlock card about the podcast. A podcast outside the library gets a locally built "supported"
    /// value (nothing is sent before the tap). In the mode, a library podcast whose read is withheld is treated the same once both lists
    /// have landed, so its episodes can still be unlocked; before that the card waits (nil keeps it hidden), so it never flashes Unlock
    /// for an episode a list is about to say is unlocked. A tap keeps the local value until the podcast's read lands, so the card does
    /// not vanish mid-unlock. With the mode absent a library podcast gets the store's read, as before.
    func test_cardFeed_table() {
        let local = UltraFeedInfo(supported: true, reason: nil)
        let refused = UltraFeedInfo(supported: false, reason: "private_feed")
        let read = UltraFeedEpisodes(following: false, episodes: [], feed: refused)
        let rows: [(name: String, inLibrary: Bool, read: UltraFeedEpisodes?, ultraOnly: Bool, mayLookUp: Bool, lists: Bool, tapped: Bool,
                    expected: UltraFeedInfo?)] = [
            ("a browsed podcast, mode absent", false, nil, false, true, true, false, local),
            ("a browsed podcast, in the mode", false, nil, true, false, false, false, local),
            ("mode absent, library, no read yet: hidden until it lands (today)", true, nil, false, true, false, false, nil),
            ("mode absent, library, read held: the read's", true, read, false, true, true, false, refused),
            ("mode on, library, read held: the read's", true, read, true, true, true, false, refused),
            ("mode on, withheld, lists landed: as a browsed podcast", true, nil, true, false, true, false, local),
            ("mode on, withheld, lists not landed: wait", true, nil, true, false, false, false, nil),
            ("mode on, chosen, no read yet: wait for it, as today", true, nil, true, true, true, false, nil),
            ("mode on, tapped, no read yet: keep the card", true, nil, true, true, true, true, local),
            ("mode on, tapped before the lists landed: keep the card", true, nil, true, true, false, true, local),
            ("mode absent, tapped, no read yet: hidden, as today", true, nil, false, true, true, true, nil),
        ]
        for row in rows {
            XCTAssertEqual(UltraStore.cardFeed(inLibrary: row.inLibrary, read: row.read, ultraOnly: row.ultraOnly, mayLookUp: row.mayLookUp,
                                               listsLoaded: row.lists, tapped: row.tapped),
                           row.expected, row.name)
        }
    }

    /// The store's answer for the sheet, end to end: a withheld library podcast draws the card once the lists land, and a tap lets the
    /// podcast's read go out, whose answer the card then takes.
    func test_cardFeed_forAWithheldLibraryPodcast_drawsTheCard_andTheTapLetsTheReadThrough() async throws {
        let rig = try makeRig(ultraOnly: true)
        let subject = try XCTUnwrap(Self.subject(Self.plain, "p-1"))
        XCTAssertNil(rig.store.cardFeed(for: subject, inLibrary: true), "the lists have not landed: the card waits")
        await loadLists(rig)
        XCTAssertEqual(rig.store.cardFeed(for: subject, inLibrary: true), UltraFeedInfo(supported: true, reason: nil),
                       "withheld, lists landed: the card draws as for a browsed podcast")
        await rig.store.unlock(subject)
        XCTAssertEqual(rig.store.cardFeed(for: subject, inLibrary: true), UltraFeedInfo(supported: true, reason: nil),
                       "after the tap, before the read: the card stays")
        XCTAssertTrue(rig.store.mayLookUpFeed(feedKey: subject.feedKey), "the tap made the podcast the listener's")
        await rig.api.script(feed: [Self.plain: UltraFeedEpisodes(following: false, episodes: [],
                                                                  feed: UltraFeedInfo(supported: false, reason: "blocked"))])
        await rig.store.loadFeed(feedUrl: Self.plain, fresh: true)
        XCTAssertEqual(rig.store.cardFeed(for: subject, inLibrary: true), UltraFeedInfo(supported: false, reason: "blocked"),
                       "the read landed: the card takes the server's word")
    }

    // MARK: - The views ask again when the answer turns (rule 4)

    private func squeezed(_ path: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()
        root.deleteLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8).filter { !$0.isWhitespace }
    }

    /// Each surface that reads a podcast's states keys its read on the store's answer, so a read withheld while the lists were loading
    /// runs once they say the podcast is chosen; and the sheet tells the card what the store decides.
    func test_theSurfaces_keyTheirReadOnTheAnswer_andTheSheetAsksTheStoreForTheCard() throws {
        let sheet = try squeezed("YourPods/YourPods/Views/EpisodeDetailSheet.swift")
        XCTAssertTrue(sheet.contains("|\\(store.mayLookUpFeed(feedKey:subject.feedKey))\""), "the sheet's task key carries the answer")
        XCTAssertTrue(sheet.contains("returnstore.cardFeed(for:subject,inLibrary:"), "the sheet asks the store what the card is told")
        let chip = try squeezed("YourPods/YourPods/Views/Ultra/UltraAutoChip.swift")
        XCTAssertTrue(chip.contains(".task(id:\"\\(feedUrl)|\\(store.mayLookUpFeed(feedUrl:feedUrl))\")"), "the chip's task key")
        let settings = try squeezed("YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift")
        XCTAssertTrue(settings.contains("ultraStore?.mayLookUpFeed(feedUrl:podcast.url)==true"), "the settings sheet's task key")
    }

    // MARK: - Rule 6: a mode change carries nothing over

    /// Reads made under an ordinary account must not let a feed through once the mode is on for the same account, which reaches the
    /// store as a `reevaluate()` alone (the app's mode hook), not through `disable()`.
    func test_settingTheMode_forTheSameAccount_dropsWhatWasReadBefore() async throws {
        let rig = try makeRig(ultraOnly: false)
        await rig.api.script(feed: [Self.plain: UltraLookupGateAPI.feed([("p-1", "ready")])])
        await rig.store.loadFeed(feedUrl: Self.plain, fresh: true)
        await loadLists(rig)
        XCTAssertNotNil(rig.store.feed(forFeedUrl: Self.plain), "precondition: read under the ordinary account")
        XCTAssertFalse(rig.store.chosenFeedKeys.isEmpty, "precondition")

        rig.mode.ultraOnly = true
        rig.store.reevaluate()
        XCTAssertTrue(rig.store.isEnabled, "the store stays on")
        XCTAssertTrue(rig.store.ultraOnlyMode)
        XCTAssertNil(rig.store.feed(forFeedUrl: Self.plain), "the ordinary account's read is gone")
        XCTAssertTrue(rig.store.episodes.isEmpty && rig.store.aliases.isEmpty, "and its rows")
        XCTAssertEqual(rig.store.chosenFeedKeys, [], "nothing chosen carries over")
        XCTAssertFalse(rig.store.requestsLoaded || rig.store.followsLoaded, "the lists are asked again")

        // The emptied state above is the proof; this leg only shows the plain podcast stays withheld once the store is in the mode.
        await rig.api.resetReads()
        await rig.store.loadFeed(feedUrl: Self.plain, fresh: true)
        let feeds = await rig.api.feedReads
        XCTAssertEqual(feeds, [], "in the mode the plain podcast is withheld")
    }

    /// A repeat fire of the hook (same account, mode unchanged) keeps what the store loaded, as before.
    func test_aRepeatReevaluate_withTheModeUnchanged_keepsTheLoadedState() async throws {
        let rig = try makeRig(ultraOnly: true)
        await loadLists(rig)
        rig.store.reevaluate()
        XCTAssertTrue(rig.store.requestsLoaded && rig.store.followsLoaded)
        XCTAssertEqual(rig.store.chosenFeedKeys, [Self.key(Self.followed), Self.key(Self.requested)])
    }
}

// MARK: - The scripted API

/// Records what each Ultra call carried and answers from a script; an unscripted call throws.
actor UltraLookupGateAPI: UltraAPI {
    struct Unscripted: Error {}

    private(set) var feedReads: [String] = []
    /// `"feed|guid|audio"` per single-episode read.
    private(set) var episodeReads: [String] = []
    private(set) var unlocks: [String] = []

    private var followsAnswer: [UltraFollow]?
    private var requestsAnswer: [UltraRequest]?
    private var feedAnswers: [String: UltraFeedEpisodes] = [:]
    private var showcaseAnswer: [UltraShowcaseFeed] = []
    private var followAnswer: UltraFollow?
    private var unlockAnswer: UltraEpisodeAnswer?

    func script(follows: [UltraFollow]? = nil, requests: [UltraRequest]? = nil, feed: [String: UltraFeedEpisodes]? = nil,
                showcase: [UltraShowcaseFeed]? = nil, follow: UltraFollow? = nil, unlock: UltraEpisodeAnswer? = nil) {
        if let follows { followsAnswer = follows }
        if let requests { requestsAnswer = requests }
        if let feed { feedAnswers.merge(feed) { $1 } }
        if let showcase { showcaseAnswer = showcase }
        if let follow { followAnswer = follow }
        if let unlock { unlockAnswer = unlock }
    }

    func resetReads() {
        feedReads = []
        episodeReads = []
        unlocks = []
    }

    static func request(_ row: (feed: String, guid: String, state: String)) -> UltraRequest {
        UltraRequest(id: "\(row.feed)#\(row.guid)", feedUrl: row.feed, guid: row.guid,
                     enclosureUrl: "https://media.lookups.invalid/\(row.guid).mp3", title: nil, state: UltraState(raw: row.state),
                     stage: nil, delayed: nil, reason: nil, source: "tap", createdAt: nil, settledAt: nil, charged: nil, cacheHit: nil)
    }

    static func state(_ guid: String, _ state: String) -> UltraEpisodeState {
        let json = #"{"guid":"\#(guid)","enclosureUrl":"https://media.lookups.invalid/\#(guid).mp3","state":"\#(state)"}"#
        // The fixtures decode through the same path; a row that does not decode is a broken test, not an empty answer.
        return (try? JSONDecoder().decode(UltraEpisodeState.self, from: Data(json.utf8)))
            ?? UltraEpisodeState(guid: guid, enclosureUrl: nil, state: .unavailable, stage: nil, delayed: nil, estimatedCredits: nil,
                                 reason: "test-decode-failed", generation: nil, language: nil, measuredDurationSec: nil,
                                 contentLength: nil, summary: nil, keyPoints: nil, moments: nil, transcriptUrl: nil, chaptersUrl: nil,
                                 charged: nil, cacheHit: nil)
    }

    static func feed(_ rows: [(guid: String, state: String)]) -> UltraFeedEpisodes {
        UltraFeedEpisodes(following: false, episodes: rows.map { state($0.guid, $0.state) }, feed: UltraFeedInfo(supported: true, reason: nil))
    }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer {
        unlocks.append("\(feedUrl)|\(guid ?? "")|\(enclosureUrl ?? "")")
        guard let unlockAnswer else { throw UltraRefusal(status: 422, reason: "unsupported_language") }
        return unlockAnswer
    }
    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes {
        feedReads.append(feedUrl)
        return feedAnswers[feedUrl] ?? UltraFeedEpisodes(following: false, episodes: [], feed: UltraFeedInfo(supported: true, reason: nil))
    }
    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? {
        episodeReads.append("\(feedUrl)|\(guid ?? "")|\(enclosureUrl ?? "")")
        return nil
    }
    func requests(limit: Int) async throws -> UltraRequestsAnswer {
        guard let requestsAnswer else { throw Unscripted() }
        return UltraRequestsAnswer(requests: requestsAnswer, timestamp: nil)
    }
    func credits() async throws -> UltraCredits { throw Unscripted() }
    func follows() async throws -> [UltraFollow] {
        guard let followsAnswer else { throw Unscripted() }
        return followsAnswer
    }
    func follow(feedUrl: String) async throws -> UltraFollow {
        guard let followAnswer else { throw Unscripted() }
        return followAnswer
    }
    func unfollow(feedUrl: String) async throws -> Bool { true }
    func clipPlayed(clipId: String, at: Date) async throws {}
    func showcase() async throws -> [UltraShowcaseFeed] { showcaseAnswer }
}
