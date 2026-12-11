import XCTest
import Security
import SwiftData
import WatchConnectivity
@testable import YourPods

/// The iPhone half of copying protected-feed logins to the watch: which logins go, and how the set is
/// versioned, queued over `transferUserInfo` and superseded.
///
/// `WatchService.shared` keeps the last set it sent and the last version it took for the whole test process, so every
/// test uses feed URLs of its own and asserts the order of versions, never a version's value.
@MainActor
final class WatchFeedCredentialSenderTests: XCTestCase {

    private var watchService: WatchService!
    private var mockSession: MockWatchSession!
    private var logins: FakeFeedLogins!
    private var container: ModelContainer!
    private var podcastManager: PodcastManager!
    /// Held here because `WatchService.settingsManager` is weak.
    private var settings: SettingsManager!
    private var settingsSuite: String?

    private var savedSession: WatchSessionProtocol?
    private var savedLookup: (@Sendable (String) throws -> (username: String, password: String)?)?
    private var savedClock: (@Sendable () -> Date)?
    private weak var savedPodcastManager: PodcastManager?
    private weak var savedSettingsManager: SettingsManager?

    override func setUp() async throws {
        try await super.setUp()
        watchService = WatchService.shared
        savedSession = watchService.session
        savedLookup = watchService.feedCredentialLookup
        savedClock = watchService.feedCredentialClock
        savedPodcastManager = watchService.podcastManager
        savedSettingsManager = watchService.settingsManager

        mockSession = MockWatchSession()
        watchService.session = mockSession
        let logins = FakeFeedLogins()
        self.logins = logins
        watchService.feedCredentialLookup = { try logins.login(for: $0) }

        container = try ModelContainer(for: Podcast.self, Episode.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        podcastManager = PodcastManager(modelContext: container.mainContext)
        watchService.podcastManager = podcastManager
        let suite = "WatchFeedCredentialSender-\(UUID().uuidString)"
        settingsSuite = suite
        settings = SettingsManager(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        watchService.settingsManager = settings
    }

    override func tearDown() async throws {
        if let savedSession { watchService.session = savedSession }
        if let savedLookup { watchService.feedCredentialLookup = savedLookup }
        if let savedClock { watchService.feedCredentialClock = savedClock }
        watchService.podcastManager = savedPodcastManager
        watchService.settingsManager = savedSettingsManager
        if let settingsSuite { UserDefaults().removePersistentDomain(forName: settingsSuite) }
        settings = nil
        podcastManager = nil
        container = nil
        mockSession = nil
        logins = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    /// A feed URL no other test uses.
    private func feed(_ name: String) -> String {
        "https://example.com/\(self.name.filter { $0.isLetter || $0.isNumber })/\(name)"
    }

    private func login(_ url: String, _ password: String) -> WatchWireFormat.FeedCredential {
        .init(feedUrl: url, username: "listener", password: password)
    }

    /// Subscribes to `feeds`, in this order, replacing the library.
    private func subscribe(_ feeds: [(url: String, requiresAuth: Bool)]) {
        podcastManager.subscriptions = feeds.map { feed in
            let podcast = Podcast(url: feed.url, title: "Show", requiresAuth: feed.requiresAuth)
            container.mainContext.insert(podcast)
            return podcast
        }
    }

    /// The credential sets still queued on the session, decoded, oldest first.
    private var queuedSets: [WatchWireFormat.FeedCredentialSet] {
        mockSession.queuedUserInfos.compactMap(WatchWireFormat.decodeFeedCredentials)
    }

    /// The passwords in each set still queued. What tells an old login from a new one in a failure message: a
    /// credential's description redacts its password.
    private var queuedPasswords: [[String]] {
        queuedSets.map { $0.items.map(\.password) }
    }

    /// Runs `trigger`, whose send runs on a task of its own, and waits until the session has queued a set.
    private func waitForAQueuedSet(_ description: String, after trigger: () -> Void) async {
        let queued = expectation(description: description)
        mockSession.onQueueUserInfo = { _ in queued.fulfill() }
        defer { mockSession.onQueueUserInfo = nil }
        trigger()
        await fulfillment(of: [queued], timeout: 5)
    }

    // MARK: - Which logins go

    func test_feedCredentialItems_table() {
        let a = "https://a.example/feed", b = "https://b.example/feed", c = "https://c.example/feed"
        let stored: [String: (username: String, password: String)] = [
            a: ("ann", "pa"), b: ("bob", "pb"), c: ("cy", "pc"),
        ]
        let locked = "https://locked.example/feed", alsoLocked = "https://locked-too.example/feed"
        // A read that fails, as before first unlock, against one that finds nothing.
        let lookup: (String) throws -> (username: String, password: String)? = { url in
            if url == locked || url == alsoLocked {
                throw KeychainHelper.FeedCredentialReadError(status: errSecInteractionNotAllowed)
            }
            return stored[url]
        }
        let loginA = WatchWireFormat.FeedCredential(feedUrl: a, username: "ann", password: "pa")
        let loginB = WatchWireFormat.FeedCredential(feedUrl: b, username: "bob", password: "pb")
        typealias Outcome = Result<[WatchWireFormat.FeedCredential], WatchService.FeedCredentialsUnreadable>
        let rows: [(name: String, feeds: [(url: String, requiresAuth: Bool)], syncEnabled: Bool, expected: Outcome)] = [
            ("Sync to Apple Watch off: nothing, which wipes the watch", [(a, true)], false, .success([])),
            ("a feed that doesn't require a login is left out", [(a, true), (c, false)], true, .success([loginA])),
            ("a protected feed with no stored login is left out", [(a, true), ("https://none.example/feed", true)],
             true, .success([loginA])),
            ("a duplicated URL gives one entry", [(a, true), (a, true)], true, .success([loginA])),
            ("EDGE: a duplicated URL counts as protected when any row is", [(a, false), (a, true)], true,
             .success([loginA])),
            ("sorted by feed URL", [(b, true), (a, true)], true, .success([loginA, loginB])),
            ("no subscriptions", [], true, .success([])),
            ("unreadable: a failed read (not one that finds nothing) leaves the set unknown, counted",
             [(a, true), (locked, true), (alsoLocked, true), ("https://none.example/feed", true)], true,
             .failure(.init(count: 2))),
            ("EDGE: Sync to Apple Watch off reads nothing, so a locked Keychain can't stop the wipe", [(locked, true)],
             false, .success([])),
            ("EDGE: an unreadable feed that doesn't require a login is never read", [(a, true), (locked, false)], true,
             .success([loginA])),
        ]
        for row in rows {
            let outcome: Outcome
            do {
                outcome = .success(try WatchService.feedCredentialItems(
                    feeds: row.feeds, syncEnabled: row.syncEnabled, lookup: lookup))
            } catch let unreadable as WatchService.FeedCredentialsUnreadable {
                outcome = .failure(unreadable)
            } catch {
                XCTFail("\(row.name): unexpected \(error)")
                continue
            }
            XCTAssertEqual(outcome, row.expected, row.name)
        }
    }

    // MARK: - Queueing the set

    func test_sendFeedCredentials_queuesOneTransfer_withTheSetAndAVersion() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "s3cret")
        let before = Int64(Date().timeIntervalSince1970 * 1000)

        await watchService.sendFeedCredentials(force: false)

        XCTAssertEqual(mockSession.queuedUserInfos.count, 1)
        XCTAssertEqual(mockSession.queuedUserInfos.first.map { Array($0.keys) }, [WatchWireFormat.feedCredentialsKey],
                       "the transfer carries the set and nothing else")
        XCTAssertEqual(queuedSets.first?.items, [login(url, "s3cret")])
        XCTAssertGreaterThanOrEqual(queuedSets.first?.version ?? 0, before, "the version is a millisecond clock")
        // A login never rides the application context or a message.
        XCTAssertFalse(String(describing: mockSession.lastUpdatedContext).contains("s3cret"))
        XCTAssertFalse(String(describing: mockSession.sentMessages).contains("s3cret"))
    }

    func test_sendFeedCredentials_cancelsAnOutstandingOlderSetFirst() async {
        let url = feed("private")
        subscribe([(url, true)])
        mockSession.queuedUserInfos = [["not_a_login": true]]
        logins.store(url, username: "listener", password: "old")
        await watchService.sendFeedCredentials(force: false)
        logins.store(url, username: "listener", password: "new")

        await watchService.sendFeedCredentials(force: false)

        XCTAssertEqual(queuedPasswords, [["new"]], "exactly one set left queued: the newer one")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1)
        XCTAssertEqual(mockSession.queuedUserInfos.count, 2, "only a credential set is cancelled; another transfer stays")
    }

    func test_sendFeedCredentials_skipsAnUnchangedSet() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        await watchService.sendFeedCredentials(force: false)
        XCTAssertEqual(queuedSets.count, 1, "control: the first send queues")

        await watchService.sendFeedCredentials(force: false)

        XCTAssertEqual(mockSession.queuedUserInfos.count, 1, "an unchanged set is not queued again")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 0)
    }

    /// A reinstalled or newly paired watch asks again, and the in-memory dedupe must not answer
    /// "already sent".
    func test_sendFeedCredentials_force_resendsAnUnchangedSet() async throws {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        await watchService.sendFeedCredentials(force: false)
        let first = try XCTUnwrap(queuedSets.first?.version)

        await watchService.sendFeedCredentials(force: true)

        XCTAssertEqual(queuedSets.map(\.items), [[login(url, "pw")]])
        XCTAssertGreaterThan(queuedSets.first?.version ?? 0, first, "the resend is a newer set")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1, "the resend replaces the outstanding copy")
    }

    func test_sendFeedCredentials_versionsIncreaseStrictly() async throws {
        let sameMillisecond = Date()
        watchService.feedCredentialClock = { sameMillisecond }
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")

        await watchService.sendFeedCredentials(force: true)
        let first = try XCTUnwrap(queuedSets.last?.version)
        await watchService.sendFeedCredentials(force: true)
        let second = try XCTUnwrap(queuedSets.last?.version)

        XCTAssertGreaterThan(second, first, "two sends in the same millisecond still take increasing versions")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1, "the second set replaced the first; it wasn't dropped as stale")
    }

    /// Above every version taken before, in this process or a persisted earlier one, else the clock.
    func test_nextFeedCredentialVersion_table() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Int64(1_800_000_000_000)
        let rows: [(name: String, lastTaken: Int64, persisted: Int64, expected: Int64)] = [
            ("a first send: the clock", 0, 0, clock),
            ("an earlier send this process, in the same millisecond", clock, 0, clock + 1),
            ("a relaunch with the clock set back: above the persisted version", 0, clock + 3_600_000, clock + 3_600_001),
            ("a persisted version behind the clock: the clock", 0, clock - 5, clock),
            ("EDGE: this process ahead of the persisted version", clock + 9, clock + 2, clock + 10),
        ]
        for row in rows {
            XCTAssertEqual(WatchService.nextFeedCredentialVersion(now: now, lastTaken: row.lastTaken, persisted: row.persisted),
                           row.expected, row.name)
        }
    }

    /// The watch applies only a strictly newer set. An iPhone relaunched after its clock was set back (one that ran
    /// ahead and was corrected counts) must still send a newer version, or the watch refuses every set, the Sync to Apple
    /// Watch off wipe included, until the clock catches up.
    func test_Scenario_aRelaunchWithTheClockSetBack_stillSendsANewerVersion() async throws {
        // The last version an earlier process persisted on this device, taken while the clock read a year ahead. It is
        // far above any version this test process took, so the in-memory one can't mask a missing read.
        let persisted = Int64(Date().addingTimeInterval(365 * 24 * 3600).timeIntervalSince1970 * 1000)
        settings.watchFeedCredentialVersion = persisted
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")

        await watchService.sendFeedCredentials(force: true)

        let sent = try XCTUnwrap(queuedSets.last?.version, "control: the set is queued")
        XCTAssertGreaterThan(sent, persisted, "the watch would refuse a set no newer than the one it last applied")
        XCTAssertEqual(settings.watchFeedCredentialVersion, sent, "the version taken is kept for the next launch")
    }

    func test_sendFeedCredentials_dropsAStaleSnapshotThatFinishesLast() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "old")
        let arrived = expectation(description: "send 1 is reading the old login")
        logins.holdNextLookup(signalling: arrived)
        let service = watchService!
        let send1 = Task { await service.sendFeedCredentials(force: false) }
        await fulfillment(of: [arrived], timeout: 5)

        logins.store(url, username: "listener", password: "new")
        await watchService.sendFeedCredentials(force: false)
        XCTAssertEqual(queuedPasswords, [["new"]], "control: send 2 queues while send 1 still reads")

        logins.releaseHeldLookup()
        await send1.value

        XCTAssertEqual(queuedPasswords, [["new"]], "the older snapshot finished last; it must not replace the newer set")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 0)
    }

    // MARK: - The newest send wins

    /// Sync to Apple Watch goes on and off again while a send still reads the Keychain. The newer send
    /// (sync off, the empty set again, unchanged) decides; the older one's logins must never be queued.
    func test_sendFeedCredentials_syncOffDuringAnInFlightSend_neverQueuesLogins() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        settings.watchSyncEnabled = false
        await watchService.sendFeedCredentials(force: true)
        XCTAssertEqual(queuedSets.map(\.items), [[]], "control: the watch was last sent the empty set")

        settings.watchSyncEnabled = true
        let arrived = expectation(description: "send A is reading the login")
        logins.holdNextLookup(signalling: arrived)
        let service = watchService!
        let sendA = Task { await service.sendFeedCredentials(force: false) }
        await fulfillment(of: [arrived], timeout: 5)

        settings.watchSyncEnabled = false
        await watchService.sendFeedCredentials(force: false)    // send B: the empty set, unchanged
        logins.releaseHeldLookup()
        await sendA.value

        XCTAssertTrue(queuedSets.allSatisfy { $0.items.isEmpty },
                      "no set with a login is queued while sync is off; queued: \(queuedPasswords)")
        XCTAssertEqual(queuedSets.last?.items, [], "the last state queued is the empty set")
    }

    /// A newer send supersedes a forced one still reading, and must carry its force: activation and
    /// `request_library` exist to re-deliver an unchanged set to a reinstalled watch.
    func test_sendFeedCredentials_aSupersededForcedSend_stillForcesTheNewest() async throws {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        await watchService.sendFeedCredentials(force: false)
        let first = try XCTUnwrap(queuedSets.first?.version)

        let arrived = expectation(description: "forced send A is reading the login")
        logins.holdNextLookup(signalling: arrived)
        let service = watchService!
        let sendA = Task { await service.sendFeedCredentials(force: true) }
        await fulfillment(of: [arrived], timeout: 5)

        await watchService.sendFeedCredentials(force: false)    // send B: the same set, not forced itself
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1, "send B re-queued the unchanged set, carrying A's force")
        let resent = try XCTUnwrap(queuedSets.first?.version)
        XCTAssertGreaterThan(resent, first)

        logins.releaseHeldLookup()
        await sendA.value

        XCTAssertEqual(queuedSets.map(\.version), [resent], "exactly one set, send B's: the superseded A adds nothing")
        XCTAssertEqual(queuedPasswords, [["pw"]])
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1)
    }

    /// Belt and braces: Sync to Apple Watch goes off while the only send reads, before any newer send has started
    /// (the observation's hop hasn't run). The logins it read must still not be queued.
    func test_sendFeedCredentials_syncTurnedOffMidRead_neverQueuesLogins_evenWithNoNewerSend() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        let arrived = expectation(description: "the send is reading the login")
        logins.holdNextLookup(signalling: arrived)
        let service = watchService!
        let send = Task { await service.sendFeedCredentials(force: false) }
        await fulfillment(of: [arrived], timeout: 5)

        settings.watchSyncEnabled = false
        logins.releaseHeldLookup()
        await send.value

        XCTAssertTrue(mockSession.queuedUserInfos.isEmpty, "queued: \(queuedPasswords)")
    }

    /// With no settings to read, Sync to Apple Watch isn't known, so nothing is sent (as with no library).
    func test_sendFeedCredentials_withoutSettings_sendsNothing() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        watchService.settingsManager = nil

        await watchService.sendFeedCredentials(force: true)
        XCTAssertTrue(mockSession.queuedUserInfos.isEmpty, "no settings: nothing is sent")

        watchService.settingsManager = settings
        await watchService.sendFeedCredentials(force: false)
        XCTAssertEqual(queuedPasswords, [["pw"]], "control: with settings back, the set goes")
    }

    func test_sendFeedCredentials_doesNothing_whenNotPairedOrNotInstalled_table() async {
        let url = feed("private")
        subscribe([(url, true)])
        let rows: [(name: String, isPaired: Bool, isWatchAppInstalled: Bool)] = [
            ("not paired", false, true),
            ("watch app not installed", true, false),
            ("neither", false, false),
        ]
        for (index, row) in rows.enumerated() {
            let password = "pw-\(index)"
            logins.store(url, username: "listener", password: password)
            let away = MockWatchSession()
            away.isPaired = row.isPaired
            away.isWatchAppInstalled = row.isWatchAppInstalled
            watchService.session = away

            await watchService.sendFeedCredentials(force: false)

            XCTAssertTrue(away.queuedUserInfos.isEmpty, row.name)
            XCTAssertEqual(away.cancelledUserInfoCount, 0, row.name)

            // Control: the dropped set wasn't recorded as sent, so the same set still goes, unforced, once the watch
            // is there.
            let present = MockWatchSession()
            watchService.session = present
            await watchService.sendFeedCredentials(force: false)
            XCTAssertEqual(present.queuedUserInfos.compactMap(WatchWireFormat.decodeFeedCredentials)
                            .map { $0.items.map(\.password) }, [[password]], "\(row.name): control")
        }
    }

    /// With no library to read, the set isn't known: an empty one would wipe the watch (as `libraryReply()` leaves the
    /// library out rather than send an empty one). With Sync to Apple Watch off the set is empty whatever the library.
    func test_sendFeedCredentials_withoutALibrary_sendsNothing_unlessSyncToWatchIsOff() async {
        watchService.podcastManager = nil

        await watchService.sendFeedCredentials(force: true)
        XCTAssertTrue(mockSession.queuedUserInfos.isEmpty, "Sync to Apple Watch on, no library: nothing is sent")

        settings.watchSyncEnabled = false
        await watchService.sendFeedCredentials(force: true)
        XCTAssertEqual(queuedSets.map(\.items), [[]], "Sync to Apple Watch off: the empty set still goes")
    }

    /// A Keychain read that fails (before first unlock, say) is not "no login". A set without that feed would
    /// delete its login from the watch, so the whole send is abandoned and records nothing; the next trigger retries.
    func test_sendFeedCredentials_aKeychainReadFailure_queuesNothing_andTheNextSendRetries() async throws {
        let a = feed("a"), b = feed("b")
        subscribe([(a, true), (b, true)])
        logins.store(a, username: "listener", password: "pa")
        logins.store(b, username: "listener", password: "pb")
        // A good set the watch hasn't collected yet: a partial set must not cancel it.
        mockSession.queuedUserInfos = [WatchWireFormat.encodeFeedCredentials(
            .init(version: 1, items: [login(a, "pa"), login(b, "pb")]))]
        logins.makeUnreadable(b)

        await watchService.sendFeedCredentials(force: true)

        XCTAssertEqual(queuedSets.map(\.version), [1], "nothing queued, even forced; the outstanding set isn't replaced")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 0)

        logins.makeReadable(b)
        await watchService.sendFeedCredentials(force: false)

        XCTAssertEqual(queuedPasswords, [["pa", "pb"]], "the retry queues the whole set, unforced: nothing was recorded")
        XCTAssertGreaterThan(try XCTUnwrap(queuedSets.first?.version), 1)
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1)
    }

    // MARK: - Sync to Apple Watch off

    func test_syncOff_sendsAnEmptySet() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        await watchService.sendFeedCredentials(force: false)
        XCTAssertEqual(queuedSets.map(\.items), [[login(url, "pw")]], "control: the login went while sync was on")

        settings.watchSyncEnabled = false
        await watchService.sendFeedCredentials(force: false)

        XCTAssertEqual(queuedSets.map(\.items), [[]], "an empty set, which wipes the watch")
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1, "the set with the login is cancelled if still outstanding")
    }

    /// The watch advances its version even when a Keychain write fails, so a failed wipe heals only through a
    /// newer set. Every forced send therefore queues the empty set again with a fresh version, even when the last one
    /// queued was already empty.
    func test_syncOff_forcedSendsKeepQueuingAnEmptySetWithAFreshVersion() async throws {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        settings.watchSyncEnabled = false
        let service = watchService!
        let activation = { service.session(WCSession.default, activationDidCompleteWith: .activated, error: nil) }
        let triggers: [(name: String, fire: () -> Void)] = [
            ("activation", activation),
            ("request_library", {
                service.session(WCSession.default, didReceiveMessage: ["command": "request_library"]) { _ in }
            }),
            ("activation again", activation),
        ]

        var versions: [Int64] = []
        for trigger in triggers {
            await waitForAQueuedSet(trigger.name, after: trigger.fire)
            let set = try XCTUnwrap(queuedSets.last, trigger.name)
            XCTAssertEqual(set.items, [], trigger.name)
            XCTAssertEqual(queuedSets.count, 1, "\(trigger.name): the previous empty set is replaced, not left queued")
            versions.append(set.version)
        }

        XCTAssertEqual(mockSession.cancelledUserInfoCount, triggers.count - 1)
        XCTAssertTrue(zip(versions, versions.dropFirst()).allSatisfy { $0 < $1 }, "versions \(versions) must increase")
    }

    // MARK: - Triggers

    func test_requestLibraryReply_alsoForcesACredentialSend() async throws {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "pw")
        await watchService.sendFeedCredentials(force: false)    // the in-memory dedupe now says "already sent"
        let first = try XCTUnwrap(queuedSets.first?.version)
        let service = watchService!

        var reply: [String: Any]?
        await waitForAQueuedSet("request_library") {
            service.session(WCSession.default, didReceiveMessage: ["command": "request_library"]) { reply = $0 }
        }

        XCTAssertEqual(reply?["status"] as? String, "ok", "the library reply still goes")
        XCTAssertEqual(queuedSets.map(\.items), [[login(url, "pw")]])
        XCTAssertGreaterThan(queuedSets.first?.version ?? 0, first)
        XCTAssertEqual(mockSession.cancelledUserInfoCount, 1)
    }

    func test_aLoginChange_queuesTheNewSet() async {
        let url = feed("private")
        subscribe([(url, true)])
        logins.store(url, username: "listener", password: "old")
        await watchService.sendFeedCredentials(force: false)
        watchService.startObservingFeedCredentialInputs()

        logins.store(url, username: "listener", password: "new")
        await waitForAQueuedSet("login changed") {
            NotificationCenter.default.post(name: KeychainHelper.feedCredentialsDidChange, object: url)
        }

        XCTAssertEqual(queuedPasswords, [["new"]])
    }

    func test_inputObservation_sendsTheSet_whenSubscriptionsRequiresAuthOrSyncToWatchChange() async {
        let first = feed("first"), second = feed("second")
        subscribe([(first, true)])
        logins.store(first, username: "listener", password: "pw1")
        logins.store(second, username: "listener", password: "pw2")
        await watchService.sendFeedCredentials(force: false)
        watchService.startObservingFeedCredentialInputs()

        await waitForAQueuedSet("subscribed to a second protected feed") {
            subscribe([(first, true), (second, true)])
        }
        XCTAssertEqual(queuedSets.map(\.items), [[login(first, "pw1"), login(second, "pw2")]])

        // The list isn't reassigned and no login changes: only the show's own `requiresAuth` is tracked here.
        await waitForAQueuedSet("the second show no longer requires a login") {
            podcastManager.subscriptions.first { $0.url == second }?.requiresAuth = false
        }
        XCTAssertEqual(queuedSets.map(\.items), [[login(first, "pw1")]])

        await waitForAQueuedSet("Sync to Apple Watch turned off") { settings.watchSyncEnabled = false }
        XCTAssertEqual(queuedSets.map(\.items), [[]], "the wipe goes without an explicit send")
    }

    // MARK: - Wire

    /// `transferUserInfo` delivers a property list, so the version arrives as an `NSNumber`. It needs more than 32 bits.
    func test_credentialSet_survivesAPropertyListRoundTrip() throws {
        let sets = [
            WatchWireFormat.FeedCredentialSet(version: 1_763_000_000_000, items: [
                .init(feedUrl: "https://a.example/feed", username: "ann", password: "pa"),
                .init(feedUrl: "https://b.example/feed", username: "bob", password: "pb"),
            ]),
            WatchWireFormat.FeedCredentialSet(version: 1_763_000_000_001, items: []),
        ]
        for set in sets {
            let data = try PropertyListSerialization.data(
                fromPropertyList: WatchWireFormat.encodeFeedCredentials(set), format: .binary, options: 0)
            let delivered = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(WatchWireFormat.decodeFeedCredentials(delivered), set, "\(set.items.count) items")
        }
    }
}

/// The iPhone Keychain as the sender reads it, through `WatchService.feedCredentialLookup`. Never the real Keychain: a
/// save there posts `feedCredentialsDidChange`, which starts a send of its own.
///
/// A feed can be made unreadable: its lookup throws, as a Keychain read before first unlock does.
///
/// It can hold one lookup until the test lets it go. `GatedURLResolver` does that for an `async` resolver, as an actor
/// whose hold is an `await`. The sender's lookup is a synchronous closure on a detached task, so it can't await an actor:
/// the held lookup fulfils an expectation and then blocks on a semaphore the test signals.
// Concurrency-safety: `logins`, `unreadable` and `held` are read and written only under `lock`; the sender calls `login(for:)` from a
// detached task while the test writes from the main actor. `gate` is a semaphore, safe from any thread.
private final class FakeFeedLogins: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var logins: [String: (username: String, password: String)] = [:]
    private var unreadable: Set<String> = []
    private var held: XCTestExpectation?

    func store(_ url: String, username: String, password: String) {
        lock.withLock { logins[url] = (username, password) }
    }

    func makeUnreadable(_ url: String) {
        lock.withLock { _ = unreadable.insert(url) }
    }

    func makeReadable(_ url: String) {
        lock.withLock { _ = unreadable.remove(url) }
    }

    /// The next lookup reads its answer, fulfils `arrived`, then waits for `releaseHeldLookup()`.
    func holdNextLookup(signalling arrived: XCTestExpectation) {
        lock.withLock { held = arrived }
    }

    func releaseHeldLookup() {
        gate.signal()
    }

    func login(for url: String) throws -> (username: String, password: String)? {
        let (answer, isUnreadable, arrived) = lock.withLock {
            () -> ((username: String, password: String)?, Bool, XCTestExpectation?) in
            defer { held = nil }
            return (logins[url], unreadable.contains(url), held)
        }
        if isUnreadable { throw KeychainHelper.FeedCredentialReadError(status: errSecInteractionNotAllowed) }
        if let arrived {
            arrived.fulfill()
            // The test releases it; the timeout only turns a broken test into a failure instead of a hang.
            _ = gate.wait(timeout: .now() + 10)
        }
        return answer
    }
}
