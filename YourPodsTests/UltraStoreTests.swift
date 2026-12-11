import XCTest
import SwiftUI
import Observation
import os
@testable import YourPods

/// `UltraStore` part I: enablement from the session advisory and the active account
/// in either order, `refresh()`, the one error handler, and the optional `\.ultraStore` key. The store is driven through
/// a fake `UltraAPI` actor, an injected clock and an isolated defaults suite. The scheduler is built with a sleeper that
/// throws at once and its `refresh` stays nil, so no loop and no real time is involved anywhere in this file.
@MainActor
final class UltraStoreTests: XCTestCase {

    private static let account = "a@example.com"
    private static let showFeedUrl = "https://feeds.example.com/show.xml"

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var settings: SettingsManager!
    private var subscriptions: SubscriptionManager!
    private var scheduler: UltraRefreshScheduler!
    private var api: FakeUltraAPI!
    private var store: UltraStore!
    private var apiAvailable = true
    private var connected = true
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var sleepLog = SleepLog()

    override func setUp() async throws {
        try await super.setUp()
        try resetRig()
    }

    override func tearDown() async throws {
        store = nil
        scheduler = nil
        defaults?.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    /// A fresh store, scheduler, fake API, settings suite and subscription manager. Also run between table rows.
    private func resetRig() throws {
        defaults?.removePersistentDomain(forName: suiteName)
        suiteName = "UltraStoreTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = SettingsManager(defaults: defaults)
        subscriptions = SubscriptionManager()
        scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        api = FakeUltraAPI()
        apiAvailable = true
        connected = true
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        let log = SleepLog()
        sleepLog = log
        store = UltraStore(
            api: { [unowned self] in
                guard self.apiAvailable else { return nil }
                return self.api
            },
            library: { [] },
            isConnected: { [unowned self] in self.connected },
            settingsManager: settings,
            subscriptionManager: subscriptions,
            scheduler: scheduler,
            defaults: defaults,
            now: { [unowned self] in self.clock },
            sleep: { duration in await log.record(duration) }
        )
    }

    // MARK: - The predicate and the environment key

    func test_entryPoint_isVisible_onlyWhenBothInputsHold() {
        let rows: [(hasUltraAPI: Bool, advisory: Bool, visible: Bool)] = [
            (true, true, true), (true, false, false), (false, true, false), (false, false, false),
        ]
        for row in rows {
            XCTAssertEqual(
                UltraEntryPoint.isVisible(hasUltraAPI: row.hasUltraAPI, ultraAdvisory: row.advisory), row.visible,
                "hasUltraAPI \(row.hasUltraAPI), ultraAdvisory \(row.advisory)")
        }
    }

    func test_environmentKey_defaultsToNil_andCarriesTheStoreItIsGiven() {
        var values = EnvironmentValues()
        XCTAssertNil(values.ultraStore, "a presentation that never received the key must read nil, never trap")
        values.ultraStore = store
        XCTAssertTrue(values.ultraStore === store, "the key must carry the store it was given")
    }

    // MARK: - Enablement: two inputs, either order

    private struct EnableRow {
        let name: String
        let advisoryIsUltra: Bool
        let advisoryAccount: String?
        let activeAccount: String?
        let hasClient: Bool
        let enabled: Bool
    }

    private let enableRows: [EnableRow] = [
        EnableRow(name: "same account", advisoryIsUltra: true, advisoryAccount: "a@example.com",
                  activeAccount: "a@example.com", hasClient: true, enabled: true),
        EnableRow(name: "same account, different case", advisoryIsUltra: true, advisoryAccount: "A@Example.com",
                  activeAccount: "a@EXAMPLE.COM", hasClient: true, enabled: true),
        EnableRow(name: "another account's advisory", advisoryIsUltra: true, advisoryAccount: "b@example.com",
                  activeAccount: "a@example.com", hasClient: true, enabled: false),
        EnableRow(name: "no account on either side", advisoryIsUltra: true, advisoryAccount: nil,
                  activeAccount: nil, hasClient: true, enabled: false),
        EnableRow(name: "advisory without an email", advisoryIsUltra: true, advisoryAccount: nil,
                  activeAccount: "a@example.com", hasClient: true, enabled: false),
        EnableRow(name: "no active account", advisoryIsUltra: true, advisoryAccount: "a@example.com",
                  activeAccount: nil, hasClient: true, enabled: false),
        EnableRow(name: "the session says not Ultra", advisoryIsUltra: false, advisoryAccount: "a@example.com",
                  activeAccount: "a@example.com", hasClient: true, enabled: false),
        EnableRow(name: "no Pro client (gPodder, Nextcloud, Vault)", advisoryIsUltra: true,
                  advisoryAccount: "a@example.com", activeAccount: "a@example.com", hasClient: false, enabled: false),
    ]

    func test_enablement_needsBothInputs_inEitherOrder() throws {
        for row in enableRows {
            for advisoryFirst in [true, false] {
                try resetRig()
                apiAvailable = row.hasClient
                if advisoryFirst {
                    store.advisoryDidChange(isUltra: row.advisoryIsUltra, account: row.advisoryAccount)
                    store.accountDidChange(to: row.activeAccount)
                } else {
                    store.accountDidChange(to: row.activeAccount)
                    store.advisoryDidChange(isUltra: row.advisoryIsUltra, account: row.advisoryAccount)
                }
                let label = "\(row.name), \(advisoryFirst ? "advisory first" : "account first")"
                XCTAssertEqual(store.isEnabled, row.enabled, label)
                XCTAssertEqual(scheduler.isRunning, row.enabled, "\(label): the scheduler runs exactly while the store is enabled")
            }
        }
    }

    func test_anAdvisoryRecordedBeforeTheAccount_stillEnables_afterAnAccountRoundTrip() {
        store.advisoryDidChange(isUltra: true, account: Self.account)
        store.accountDidChange(to: Self.account)
        XCTAssertTrue(store.isEnabled)

        store.accountDidChange(to: nil)   // sign-out: the client goes away
        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(scheduler.isRunning)
        XCTAssertTrue(store.advisory.isUltra, "disable() keeps the advisory, so the input that arrived first survives")
        XCTAssertEqual(store.advisory.account, Self.account)

        store.accountDidChange(to: Self.account)
        XCTAssertTrue(store.isEnabled, "the account arriving again enables at once: the advisory is still there")
    }

    func test_aProToProSwitch_doesNotCarryTheFirstAccountsAdvisoryToTheSecond() {
        store.advisoryDidChange(isUltra: true, account: Self.account)
        store.accountDidChange(to: Self.account)
        XCTAssertTrue(store.isEnabled)

        store.accountDidChange(to: "b@example.com")   // signOut() never runs on a Pro-to-Pro switch
        XCTAssertFalse(store.isEnabled, "the advisory belongs to the first account")
        XCTAssertEqual(store.account, "b@example.com")

        store.advisoryDidChange(isUltra: true, account: "b@example.com")
        XCTAssertTrue(store.isEnabled, "the second account's own session answer enables it")
    }

    func test_aRepeatedTrueAdvisory_bumpsTheEpochEachTime() {
        store.accountDidChange(to: Self.account)
        store.advisoryDidChange(isUltra: true, account: Self.account)
        XCTAssertTrue(store.isEnabled)
        XCTAssertTrue(scheduler.isRunning)
        let first = store.epoch

        store.advisoryDidChange(isUltra: true, account: Self.account)
        XCTAssertEqual(store.epoch, first + 1, "every verified session answer is a fresh boundary (web's lastAuthAt)")
        XCTAssertTrue(store.isEnabled)
        XCTAssertTrue(scheduler.isRunning)
    }

    func test_disable_bumpsTheEpoch_stopsTheScheduler_andKeepsTheInputs() throws {
        try enable()
        connected = false
        let before = store.epoch

        store.disable()

        XCTAssertFalse(store.isEnabled)
        XCTAssertEqual(store.epoch, before + 1)
        XCTAssertFalse(scheduler.isRunning)
        XCTAssertEqual(store.account, Self.account, "disable() keeps the account")
        XCTAssertTrue(store.advisory.isUltra, "disable() keeps the advisory")
        XCTAssertEqual(store.advisory.account, Self.account)
        XCTAssertFalse(store.isConnected, "isConnected is the injected closure and is never emptied")
    }

    func test_reevaluate_followsTheClient() throws {
        try enable()
        apiAvailable = false
        store.reevaluate()
        XCTAssertFalse(store.isEnabled, "a profile with no Pro client (gPodder, Vault) is never Ultra")
        XCTAssertFalse(scheduler.isRunning)

        apiAvailable = true
        store.reevaluate()
        XCTAssertTrue(store.isEnabled, "the client coming back enables it again: both inputs are still held")
    }

    func test_advisoryDidChange_lowercasesTheAccount() {
        store.advisoryDidChange(isUltra: true, account: "A@Example.COM")
        XCTAssertEqual(store.advisory.account, "a@example.com")
        store.accountDidChange(to: "A@EXAMPLE.com")
        XCTAssertEqual(store.account, "a@example.com")
        XCTAssertTrue(store.isEnabled)
    }

    func test_Scenario_aSessionAnswer_reachesTheStoreThroughTheSubscriptionManagerHook() throws {
        subscriptions.onUltraAdvisoryChanged = { [weak self] isUltra, account in
            self?.store.advisoryDidChange(isUltra: isUltra, account: account)
        }
        // Sign-in order: the session answers before the profile is active.
        try applySession(email: "A@Example.com", isPro: true, ultra: true)
        XCTAssertTrue(subscriptions.ultraAdvisory)
        XCTAssertFalse(store.isEnabled, "no account is active yet")
        store.accountDidChange(to: "a@example.com")
        XCTAssertTrue(store.isEnabled, "the advisory recorded first enables as soon as the account arrives")

        try applySession(email: "A@Example.com", isPro: true, ultra: false)
        XCTAssertFalse(store.isEnabled, "a later session answer without the flag turns Ultra off")
        XCTAssertFalse(subscriptions.ultraAdvisory)

        try applySession(email: "A@Example.com", isPro: false, ultra: true)
        XCTAssertFalse(store.isEnabled, "isUltra needs isProEntitled: a contradictory answer never enables Ultra")
    }

    // MARK: - refresh: three reads, adopted only when they differ

    func test_refresh_adoptsTheThreeAnswers_andBuildsTheRequestIndex() async throws {
        try enable()
        try await scriptFixtureAnswers(retryAfterSec: 20)

        await store.refresh()

        XCTAssertEqual(store.requests.map(\.guid), ["ep-411", "ep-412", "ep-410", "ep-409"], "the server's newest-first order is kept")
        XCTAssertEqual(store.credits?.balance, 1934)
        XCTAssertEqual(store.follows.map(\.feedUrl), [Self.showFeedUrl, "https://feeds.example.com/other.xml"])
        let feedKey = try showFeedKey()
        XCTAssertEqual(store.requestIndex.count, 8, "four requests, each under its guid key and its enclosure key")
        XCTAssertEqual(store.requestIndex[UltraEpisodeKey.guid(feedKey: feedKey, guid: "ep-411")]?.state, .processing)
        XCTAssertEqual(store.requestIndex[UltraEpisodeKey.audio(feedKey: feedKey, url: "https://cdn.example.com/412.mp3")]?.id,
                       "8a7b6c5d-4e3f-4a2b-8c1d-0e9f8a7b6c5d")
        XCTAssertEqual(store.pollAfterSec, 20, "one request is processing: the Retry-After of the requests answer")
        let calls = await api.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertTrue(calls.contains(.requests(limit: 200)))
        XCTAssertTrue(calls.contains(.credits))
        XCTAssertTrue(calls.contains(.follows))
    }

    func test_refresh_theNewestRequestWinsADuplicateKey() async throws {
        try enable()
        try await scriptRequests(makeRequestsAnswer([("new", "g1", "ready"), ("old", "g1", "failed")]))

        await store.refresh()

        XCTAssertEqual(store.requests.map(\.id), ["new", "old"])
        let feedKey = try showFeedKey()
        XCTAssertEqual(store.requestIndex[UltraEpisodeKey.guid(feedKey: feedKey, guid: "g1")]?.id, "new",
                       "the list is newest first, so the first request for a key is the one the mark shows")
        XCTAssertEqual(store.requestIndex[UltraEpisodeKey.audio(feedKey: feedKey, url: "https://cdn.example.com/g1.mp3")]?.id, "new")
        XCTAssertEqual(store.requestIndex.count, 2)
    }

    func test_refresh_pollAfterSec_followsTheProcessingState() async throws {
        let rows: [(name: String, state: String, retryAfterSec: Int?, expected: Int?)] = [
            ("processing, Retry-After sent", "processing", 20, 20),
            ("processing, no Retry-After", "processing", nil, nil),
            ("nothing processing, Retry-After sent", "ready", 30, nil),
        ]
        for row in rows {
            try resetRig()
            try enable()
            try await scriptRequests(makeRequestsAnswer([("r1", "g1", row.state)], retryAfterSec: row.retryAfterSec))
            await store.refresh()
            XCTAssertEqual(store.pollAfterSec, row.expected, row.name)
        }
    }

    func test_refresh_capsTheRequestsAtTwoHundred() async throws {
        try enable()
        let rows = (0..<250).map { (id: "r\($0)", guid: "g\($0)", state: "ready") }
        try await scriptRequests(makeRequestsAnswer(rows))

        await store.refresh()

        XCTAssertEqual(store.requests.count, 200)
        XCTAssertEqual(store.requests.first?.id, "r0", "the newest 200 are kept")
        XCTAssertEqual(store.requestIndex.count, 400)
    }

    /// Guard-clause shape: it passes against an inert `refresh()`. It is mutation-checked in Step 14.
    func test_refresh_sendsNothing_whenTheStoreIsDisabled() async throws {
        try await scriptFixtureAnswers()
        XCTAssertFalse(store.isEnabled, "precondition: nothing has enabled the store")

        await store.refresh()

        let calls = await api.calls
        XCTAssertTrue(calls.isEmpty, "a disabled store sends no /ultra/ request")
        XCTAssertNil(store.credits)
        XCTAssertTrue(store.requests.isEmpty)
    }

    /// Pins the behaviour end to end: an identical poll invalidates no tracked reader. (`@Observable` already suppresses an
    /// equal `Equatable` write on Swift 6, so this cannot fail on a missing `if new != old` guard alone; see the task's difference 9.)
    func test_refresh_anUnchangedAnswer_performsNoObservedWrite() async throws {
        try enable()
        try await scriptFixtureAnswers(retryAfterSec: 20)
        await store.refresh()
        XCTAssertEqual(store.requests.count, 4, "precondition: the first round adopts (and legitimately writes)")

        let fired = OSAllocatedUnfairLock(initialState: 0)
        func track() {
            withObservationTracking {
                _ = store.credits
                _ = store.requests
                _ = store.follows
                _ = store.requestIndex
                _ = store.pollAfterSec
                _ = store.rateLimitedUntil
            } onChange: {
                fired.withLock { $0 += 1 }
            }
        }

        track()
        await store.refresh()
        XCTAssertEqual(fired.withLock { $0 }, 0, "an identical answer must invalidate no tracked reader")

        // Control: the same tracking does fire when an answer really changes, so the zero above is not vacuous.
        var changed = try loadAnswers().credits
        changed.balance = 1000
        await api.script(credits: .success(changed))
        await store.refresh()
        XCTAssertEqual(fired.withLock { $0 }, 1, "a changed balance must invalidate the tracked readers")
        XCTAssertEqual(store.credits?.balance, 1000)
    }

    func test_refresh_dropsTheAnswer_whenTheAccountChangesMidFlight() async throws {
        try enable()
        try await scriptFixtureAnswers()
        await api.holdRequests()
        let entered = expectation(description: "requests() is held at the gate")
        await api.onRequestsEntered { entered.fulfill() }

        let inFlight = Task { await self.store.refresh() }
        await fulfillment(of: [entered], timeout: 5)

        store.accountDidChange(to: Self.account)   // the same account again: a new epoch, and the store is enabled once more
        XCTAssertTrue(store.isEnabled)
        await api.releaseRequests()
        await inFlight.value

        XCTAssertTrue(store.requests.isEmpty, "an answer from the previous epoch must not be adopted")
        XCTAssertNil(store.credits, "credits and follows answered at once, but the whole round belongs to the old epoch")
        XCTAssertTrue(store.follows.isEmpty)
        XCTAssertTrue(store.requestIndex.isEmpty)

        await store.refresh()
        XCTAssertEqual(store.requests.count, 4, "the next round, started in the new epoch, adopts normally")
    }

    func test_refresh_dropsTheAnswer_whenTheCallerIsCancelled() async throws {
        try enable()
        try await scriptFixtureAnswers()
        await api.holdRequests()
        let entered = expectation(description: "requests() is held at the gate")
        await api.onRequestsEntered { entered.fulfill() }

        let inFlight = Task { await self.store.refresh() }
        await fulfillment(of: [entered], timeout: 5)
        inFlight.cancel()
        await api.releaseRequests()
        await inFlight.value

        XCTAssertTrue(store.requests.isEmpty, "a cancelled refresh adopts nothing")
        XCTAssertNil(store.credits)
        XCTAssertTrue(store.follows.isEmpty)
    }

    // MARK: - What has answered, and the request a notice opens

    func test_refresh_marksEachListLoaded_onlyWhenItsOwnReadAnswered() async throws {
        try enable()
        let answers = try loadAnswers()
        XCTAssertFalse(store.requestsLoaded, "precondition: nothing has answered yet")
        XCTAssertFalse(store.followsLoaded, "precondition: nothing has answered yet")
        await api.script(requests: .success(answers.requests), credits: .success(answers.credits),
                         follows: .failure(YourPodsProError.serverError(500)))

        await store.refresh()

        XCTAssertTrue(store.requestsLoaded, "the requests read answered")
        XCTAssertFalse(store.followsLoaded, "the follows read failed: that list has not answered")

        await api.script(follows: .success(answers.follows))
        await store.refresh()

        XCTAssertTrue(store.requestsLoaded)
        XCTAssertTrue(store.followsLoaded, "the second round's follows read answered")
    }

    func test_EDGE_aListThatAnswersEmpty_isStillLoaded() async throws {
        try enable()
        let answers = try loadAnswers()
        await api.script(requests: .success(try makeRequestsAnswer([])), credits: .success(answers.credits), follows: .success([]))

        await store.refresh()

        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertTrue(store.follows.isEmpty)
        XCTAssertTrue(store.requestsLoaded, "an empty answer is an answer")
        XCTAssertTrue(store.followsLoaded, "an empty answer is an answer")
    }

    func test_disable_forgetsWhatHadAnswered_andTheRequestToOpen() async throws {
        try enable()
        try await scriptFixtureAnswers()
        await store.refresh()
        store.requestOpen(id: "r1")
        XCTAssertTrue(store.requestsLoaded, "precondition")
        XCTAssertTrue(store.followsLoaded, "precondition")
        XCTAssertEqual(store.requestToOpen, "r1", "precondition")

        store.disable()

        XCTAssertFalse(store.requestsLoaded)
        XCTAssertFalse(store.followsLoaded)
        XCTAssertNil(store.requestToOpen)

        // An account switch is a disable too: the next account starts from nothing.
        store.reevaluate()
        await store.refresh()
        store.requestOpen(id: "r2")
        XCTAssertTrue(store.isEnabled, "precondition: enabled again before the switch")
        XCTAssertTrue(store.requestsLoaded, "precondition: the second round answered")
        XCTAssertTrue(store.followsLoaded, "precondition: the second round answered")
        XCTAssertEqual(store.requestToOpen, "r2", "precondition")
        store.accountDidChange(to: "b@example.com")
        XCTAssertFalse(store.requestsLoaded)
        XCTAssertFalse(store.followsLoaded)
        XCTAssertNil(store.requestToOpen)
    }

    func test_requestToOpen_isTakenOnce() throws {
        try enable()
        XCTAssertNil(store.takeRequestToOpen(), "nothing waits yet")

        store.requestOpen(id: "r1")
        XCTAssertEqual(store.requestToOpen, "r1")
        XCTAssertEqual(store.takeRequestToOpen(), "r1")
        XCTAssertNil(store.requestToOpen, "taking clears it")
        XCTAssertNil(store.takeRequestToOpen(), "and it is taken once")

        store.requestOpen(id: "r1")
        store.requestOpen(id: "r2")
        XCTAssertEqual(store.takeRequestToOpen(), "r2", "the latest Open wins")
    }

    /// The page keys its open task on this counter, not on `requestToOpen`, which the task itself clears (a task that edits its own
    /// id is cancelled and restarted). So it grows on every accepted Open, the same id again included, and is never taken, cleared or reset.
    func test_openToken_growsOnEveryAcceptedOpen_andIsNeverTakenOrReset() throws {
        XCTAssertEqual(store.openToken, 0, "a store nobody has opened anything on")
        store.requestOpen(id: "r1")
        XCTAssertEqual(store.openToken, 0, "an Open dropped while Ultra is off leaves it alone")

        try enable()
        store.requestOpen(id: "r1")
        XCTAssertEqual(store.openToken, 1)
        store.requestOpen(id: "r1")
        XCTAssertEqual(store.openToken, 2, "the same id again is a new Open: the page must act on it")
        XCTAssertEqual(store.takeRequestToOpen(), "r1")
        XCTAssertEqual(store.openToken, 2, "taking the id does not change the token the page's task is keyed on")

        store.disable()
        XCTAssertEqual(store.openToken, 2, "it only grows: a disable does not reset it")
        store.requestOpen(id: "r2")
        XCTAssertEqual(store.openToken, 2, "and an Open while off still counts for nothing")
        store.reevaluate()
        store.requestOpen(id: "r2")
        XCTAssertEqual(store.openToken, 3)
    }

    func test_EDGE_anOpenThatArrivesWhileUltraIsOff_isDropped_evenAcrossAReEnable() throws {
        XCTAssertFalse(store.isEnabled, "precondition: the store was never enabled")
        store.requestOpen(id: "r1")
        XCTAssertNil(store.requestToOpen, "a never-enabled store holds no id")

        try enable()
        store.disable()
        XCTAssertFalse(store.isEnabled, "precondition: disabled again")
        store.requestOpen(id: "r2")
        XCTAssertNil(store.requestToOpen, "a disabled store holds no id")

        store.reevaluate()
        XCTAssertTrue(store.isEnabled, "precondition: both inputs still hold, so it enables again")
        XCTAssertNil(store.requestToOpen, "the dropped Open does not come back with the same account")
        XCTAssertNil(store.takeRequestToOpen())
    }

    func test_EDGE_aRefreshFromAnOldEpoch_marksNothingLoaded() async throws {
        try enable()
        try await scriptFixtureAnswers()
        await api.holdRequests()
        let entered = expectation(description: "requests() is held at the gate")
        await api.onRequestsEntered { entered.fulfill() }

        let inFlight = Task { await self.store.refresh() }
        await fulfillment(of: [entered], timeout: 5)
        store.disable()
        await api.releaseRequests()
        await inFlight.value

        XCTAssertFalse(store.requestsLoaded, "the round belongs to a dead epoch")
        XCTAssertFalse(store.followsLoaded, "the round belongs to a dead epoch")
        XCTAssertTrue(store.requests.isEmpty)
    }

    // MARK: - disable() forgets what one account fetched

    func test_disable_emptiesEveryAnswer_butKeepsTheInputs() async throws {
        try enable()
        try await scriptFixtureAnswers(retryAfterSec: 20)
        await store.refresh()
        XCTAssertEqual(store.requests.count, 4, "precondition: the first round adopted")
        XCTAssertNotNil(store.credits)
        XCTAssertEqual(store.follows.count, 2)
        XCTAssertEqual(store.pollAfterSec, 20)

        store.disable()

        XCTAssertNil(store.credits)
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertTrue(store.follows.isEmpty)
        XCTAssertTrue(store.requestIndex.isEmpty)
        XCTAssertNil(store.pollAfterSec)
        XCTAssertEqual(store.account, Self.account, "the account survives disable()")
        XCTAssertTrue(store.advisory.isUltra, "the advisory survives disable()")

        // accountDidChange(to:) empties everything but the advisory too: a new account sees none of the old one's data.
        store.reevaluate()
        XCTAssertTrue(store.isEnabled, "precondition: both inputs are still held, so the store enables again")
        await store.refresh()
        XCTAssertEqual(store.requests.count, 4, "precondition: the second round adopted")

        store.accountDidChange(to: "b@example.com")

        XCTAssertNil(store.credits)
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertTrue(store.follows.isEmpty)
        XCTAssertTrue(store.requestIndex.isEmpty)
        XCTAssertNil(store.pollAfterSec)
        XCTAssertEqual(store.account, "b@example.com")
        XCTAssertTrue(store.advisory.isUltra, "the advisory survives accountDidChange(to:)")
        XCTAssertEqual(store.advisory.account, Self.account, "...and still names the first account")
    }

    // MARK: - The run must end

    /// A topic that is playing must stop when Ultra turns off for good (the banner and the audio would outlive the flag: a
    /// dark-gate violation) or when the account becomes another one (a done mark could land on the wrong account). It must NOT
    /// stop on a client reinstall: `accountDidChange(to:)` runs `disable()` and `reevaluate()` on every `setSyncClient`, and the
    /// store ends enabled again.
    func test_onRunMustEnd_firesOnceWhenEnablementSettlesOffOrTheAccountChanges_andNotOnAReinstall() throws {
        enum Event {
            case clientGone, advisoryRevoked, ultra402, signedOut, switchedAccount
            case reinstall, advisoryRefreshed, sameAccountTwice
        }
        let rows: [(Event, fires: Int, enabledAfter: Bool, why: String)] = [
            (.clientGone, 1, false, "no Pro client any more: Ultra is off"),
            (.advisoryRevoked, 1, false, "the session says the account is not Ultra"),
            (.ultra402, 1, false, "an Ultra 402 revokes the advisory and disables"),
            (.signedOut, 1, false, "the account is gone"),
            (.switchedAccount, 1, false, "another account (Ultra off for it until its own session answer)"),
            (.reinstall, 0, true, "the same account's client is installed again: disable() then reevaluate() end enabled"),
            (.advisoryRefreshed, 0, true, "a fresh true session answer re-enables"),
            (.sameAccountTwice, 0, true, "the same account twice"),
        ]
        for (event, fires, enabledAfter, why) in rows {
            try resetRig()
            try enable()
            var ended = 0
            store.onRunMustEnd = { ended += 1 }

            switch event {
            case .clientGone: apiAvailable = false; store.reevaluate()
            case .advisoryRevoked: store.advisoryDidChange(isUltra: false, account: Self.account)
            case .ultra402: store.handle(try ultraRequiredError(), startedIn: store.epoch)
            case .signedOut: store.accountDidChange(to: nil)
            case .switchedAccount: store.accountDidChange(to: "b@example.com")
            case .reinstall: store.accountDidChange(to: Self.account)
            case .advisoryRefreshed: store.advisoryDidChange(isUltra: true, account: Self.account)
            case .sameAccountTwice: store.accountDidChange(to: Self.account); store.accountDidChange(to: Self.account)
            }

            XCTAssertEqual(ended, fires, "\(event): \(why)")
            XCTAssertEqual(store.isEnabled, enabledAfter, "\(event): precondition for the row")
        }
    }

    /// The launch seed (`YourPodsApp.init`) reports the signed-in account to a store whose account is still nil. A run cannot exist
    /// under a nil account (`isEnabled` needs a non-nil advisory account that equals the store's), so that first report ends nothing:
    /// it must not fire `onRunMustEnd`, whether or not the session answer arrived first.
    func test_onRunMustEnd_doesNotFire_onTheFirstAccountOfAFreshStore_withOrWithoutTheAdvisoryFirst() throws {
        for advisoryFirst in [false, true] {
            try resetRig()
            var ended = 0
            store.onRunMustEnd = { ended += 1 }
            if advisoryFirst {
                try applySession(email: Self.account, isPro: true, ultra: true)
                store.advisoryDidChange(isUltra: true, account: Self.account)
            }

            store.accountDidChange(to: Self.account)

            XCTAssertEqual(ended, 0, "[advisoryFirst: \(advisoryFirst)] nil to the first account ends no run")
            XCTAssertEqual(store.isEnabled, advisoryFirst, "[advisoryFirst: \(advisoryFirst)] precondition for the row")
        }
    }

    /// At the level the app uses it: `YourPodsApp` wires `onRunMustEnd` to drop the clip rows from Up Next. A clip row restored at
    /// launch must survive the launch seed (nil to the account), and an account switch or a sign-out must still drop it.
    func test_aRestoredClipRow_survivesTheLaunchSeed_andAnAccountChangeDropsIt() async throws {
        for later in ["b@example.com", nil] as [String?] {
            try resetRig()
            for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] { UserDefaults.standard.removeObject(forKey: key) }
            defer { for key in ["savedQueue", "savedCurrentItem", "savedCurrentPosition"] { UserDefaults.standard.removeObject(forKey: key) } }
            let audio = AudioManager()
            try await audio.awaitQueueRestoration()
            let player = PlayerManager(audioManager: audio)
            let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:m1", title: "A moment", startSec: 10, endSec: 70, parts: nil, episodeGuid: "ep-1"))
            let episodeRow = QueueItem(id: "ep-1", title: "Episode", podcastTitle: "Show", audioUrl: "https://example.com/ep-1.mp3",
                                       artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                                       podcastUrl: "https://example.com/feed", pubDate: nil)
            let clipRow = QueueItem(id: clip.id, title: "Episode", podcastTitle: "Show", audioUrl: episodeRow.audioUrl,
                                    artworkUrl: nil, durationSeconds: 3600, positionSeconds: 0,
                                    podcastUrl: "https://example.com/feed", pubDate: nil, queueClip: clip)
            audio.replaceQueue([episodeRow, clipRow])
            // As YourPodsApp.init wires it, less the run player's stop.
            store.onRunMustEnd = { [weak player] in player?.dropClipRowsLocally() }

            store.accountDidChange(to: Self.account)   // the launch seed

            XCTAssertEqual(audio.queue.map(\.id), ["ep-1", clip.id], "the launch seed leaves a restored clip row alone")

            store.accountDidChange(to: later)

            XCTAssertEqual(audio.queue.map(\.id), ["ep-1"], "[\(later ?? "sign-out")] a changed account drops the clip rows, and only those")
        }
    }

    /// A store that was never enabled, with no change of account, has no run to end.
    func test_onRunMustEnd_doesNotFire_whenTheStoreWasNeverEnabled_andTheAccountDidNotChange() {
        var ended = 0
        store.onRunMustEnd = { ended += 1 }
        store.accountDidChange(to: nil)   // nil to nil: no change
        store.reevaluate()
        store.advisoryDidChange(isUltra: false, account: Self.account)
        XCTAssertEqual(ended, 0)
    }

    // MARK: - The remembered advisory

    private enum AdvisoryWrite { case session(isUltra: Bool, account: String?), ultra402, ultra402WithNoAccount }

    /// Both writers of the advisory keep it on this device, for Settings' Ultra-only row alone (`SettingsManager.lastUltraAdvisory`):
    /// a session answer, lowercased, and the Ultra 402 that revokes it, which keeps its account. A fresh `SettingsManager` over the same
    /// defaults reads it back, as the next launch does. An advisory with no account (a session answer without an email, or a 402
    /// while memory names no account, as on a fresh launch) leaves the record as it is: it cannot say whose answer it is.
    func test_advisory_isRememberedOnThisDevice_byBothWriters() throws {
        XCTAssertNil(SettingsManager(defaults: defaults).lastUltraAdvisory, "precondition: nothing remembered")
        let steps: [(name: String, write: AdvisoryWrite, isUltra: Bool?, account: String?)] = [
            ("a session answer with Ultra, lowercased", .session(isUltra: true, account: "A@Example.COM"), true, "a@example.com"),
            ("another account's answer without Ultra replaces it", .session(isUltra: false, account: "b@example.com"), false,
             "b@example.com"),
            ("this account's answer with Ultra again", .session(isUltra: true, account: Self.account), true, Self.account),
            ("the Ultra 402 revokes it and keeps the account", .ultra402, false, Self.account),
            ("a session answer with no account: the record is unchanged", .session(isUltra: true, account: nil), false,
             Self.account),
            ("a 402 while memory names no account: the record is unchanged", .ultra402WithNoAccount, false, Self.account),
        ]
        for step in steps {
            switch step.write {
            case .session(let isUltra, let account):
                store.advisoryDidChange(isUltra: isUltra, account: account)
            case .ultra402:
                store.accountDidChange(to: Self.account)
                XCTAssertTrue(store.isEnabled, "\(step.name): precondition, the store is on")
                store.handle(try ultraRequiredError(), startedIn: store.epoch)
                XCTAssertFalse(store.isEnabled, "\(step.name): precondition, the 402 disabled the store")
            case .ultra402WithNoAccount:
                XCTAssertNil(store.advisory.account, "\(step.name): precondition, memory names no account")
                store.handle(try ultraRequiredError(), startedIn: store.epoch)
            }
            let remembered = SettingsManager(defaults: defaults).lastUltraAdvisory
            XCTAssertEqual(remembered?.isUltra, step.isUltra, step.name)
            XCTAssertEqual(remembered?.account, step.account, step.name)
        }
    }

    /// Device-only, both ways, as `ultraOnlyProfileID`: never in the synced settings payload, and a server settings document that
    /// names the key changes nothing here (the real apply adopts the document's other key, so the apply ran).
    func test_rememberedAdvisory_isDeviceOnly() {
        settings.lastUltraAdvisory = (isUltra: true, account: Self.account)
        settings.ultraOnlyProfileID = "a-profile"
        let payload = settings.asProfilePayload()
        for key in [SettingsManager.lastUltraAdvisoryKey, SettingsManager.ultraOnlyProfileIDKey] {
            XCTAssertNotNil(defaults.object(forKey: key), "\(key) should have been written, or this test proves nothing")
            XCTAssertNil(payload[key], "\(key) must not sync")
        }

        XCTAssertFalse(settings.voiceBoostEnabled, "precondition: the control key's local value")
        let remote = ProProfileSettings(profileName: "yourpodssync", payload: [
            SettingsManager.lastUltraAdvisoryKey: .string("someone.else@example.com"),
            SettingsManager.ultraOnlyProfileIDKey: .string("another-profile"),
            "voiceBoost": .bool(true),
        ], updatedAt: nil)
        _ = settings.applyFromProfile(remote, profileName: "yourpodssync")
        XCTAssertTrue(settings.voiceBoostEnabled, "control: the apply ran and adopted the document's synced key")
        let remembered = SettingsManager(defaults: defaults).lastUltraAdvisory
        XCTAssertEqual(remembered?.isUltra, true, "inbound: the record is unchanged")
        XCTAssertEqual(remembered?.account, Self.account, "inbound: the record is unchanged")
        XCTAssertEqual(settings.ultraOnlyProfileID, "a-profile", "inbound: the mode is unchanged")
    }

    /// A remembered answer never turns Ultra on and never reaches the store's own advisory: a store over a device that remembers
    /// Ultra for the account stays off when that account becomes active, and only a session answer this launch enables it.
    func test_aRememberedAdvisory_neverSeedsTheStore_norEnablesIt() async throws {
        settings.lastUltraAdvisory = (isUltra: true, account: Self.account)
        store.accountDidChange(to: Self.account)
        XCTAssertFalse(store.isEnabled, "the remembered answer is not a session answer")
        XCTAssertNil(store.advisory.account, "the store's advisory stays empty")
        XCTAssertFalse(subscriptions.ultraAdvisory)
        let calls = await api.calls
        XCTAssertTrue(calls.isEmpty, "nothing asked")
        store.advisoryDidChange(isUltra: true, account: Self.account)
        XCTAssertTrue(store.isEnabled, "control: a session answer this launch enables it")
    }

    // MARK: - handle: the single table of Ultra failures

    func test_handle_ultraRequired_revokesTheAdvisory_disablesAndEmptiesTheStore_withoutAProVerdict() async throws {
        try enable()
        try await scriptFixtureAnswers(retryAfterSec: 20)
        await store.refresh()
        let key = try guidKey("ep-411")
        let feedKey = try showFeedKey()
        store.handle(YourPodsProError.requestCancelled, startedIn: store.epoch, context: .unlock(key))             // seeds an attempt
        store.handle(YourPodsProError.requestCancelled, startedIn: store.epoch, context: .follow(feedKey: feedKey))  // seeds a follow refusal
        XCTAssertFalse(store.attempts.isEmpty, "precondition")
        XCTAssertFalse(store.followRefusal.isEmpty, "precondition")
        XCTAssertTrue(subscriptions.ultraAdvisory, "precondition: the session said Ultra")

        store.handle(try ultraRequiredError(), startedIn: store.epoch)

        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(scheduler.isRunning, "the scheduler stops")
        XCTAssertFalse(subscriptions.ultraAdvisory, "revokeUltraAdvisory()")
        XCTAssertFalse(store.advisory.isUltra, "the store's own advisory is revoked too")
        XCTAssertEqual(store.advisory.account, Self.account, "the account the advisory was for is kept")
        XCTAssertNil(store.credits)
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertTrue(store.follows.isEmpty)
        XCTAssertTrue(store.requestIndex.isEmpty)
        XCTAssertNil(store.pollAfterSec)
        XCTAssertTrue(store.attempts.isEmpty)
        XCTAssertTrue(store.followRefusal.isEmpty)
        XCTAssertNil(settings.proServerVerdict, "an Ultra 402 is never a Pro verdict")
        XCTAssertFalse(settings.proSettingsReadGated)
        XCTAssertFalse(settings.proQueueReadGated)
    }

    func test_handle_ultraRequired_sticksUntilTheNextSessionAnswer() throws {
        try enable()
        store.handle(try ultraRequiredError(), startedIn: store.epoch)
        XCTAssertFalse(store.isEnabled)

        store.accountDidChange(to: Self.account)
        XCTAssertFalse(store.isEnabled, "the revoked advisory must not come back with the account")
        store.reevaluate()
        XCTAssertFalse(store.isEnabled)

        store.advisoryDidChange(isUltra: true, account: Self.account)   // a fresh session answer
        XCTAssertTrue(store.isEnabled, "only a new session answer can turn Ultra back on")
    }

    func test_handle_ultraCreditsExhausted_routesPerContext_andAdoptsTheBalance() async throws {
        let refusal = try creditsRefusal()
        XCTAssertEqual(refusal.balance, 12, "fixture: credits_exhausted.balance")
        XCTAssertEqual(refusal.needed, 66, "fixture: credits_exhausted.needed")
        let key = try guidKey("ep-411")
        let feedKey = try showFeedKey()
        let rows: [(name: String, context: UltraCallContext, attempt: UltraAttempt?)] = [
            ("read", .read, nil),
            ("unlock", .unlock(key), UltraAttempt(submitting: false, refusal: .allowance(refusal), answer: nil)),
            ("follow", .follow(feedKey: feedKey), nil),
        ]
        for row in rows {
            try resetRig()
            try enable()
            try await scriptFixtureAnswers()
            await store.refresh()
            XCTAssertEqual(store.credits?.balance, 1934, "\(row.name): precondition")
            let epochBefore = store.epoch

            store.handle(YourPodsProError.ultraCreditsExhausted(refusal), startedIn: store.epoch, context: row.context)

            if let expected = row.attempt {
                XCTAssertEqual(store.attempts[key], expected, "\(row.name): the tapped episode's attempt carries the allowance refusal")
            } else {
                XCTAssertTrue(store.attempts.isEmpty, "\(row.name): only an unlock stores an attempt")
            }
            XCTAssertEqual(store.credits?.balance, 12, "\(row.name): the refusal's balance is adopted")
            XCTAssertTrue(store.isEnabled, "\(row.name): never disables")
            XCTAssertEqual(store.epoch, epochBefore, "\(row.name): no new epoch")
            XCTAssertTrue(scheduler.isRunning, "\(row.name)")
            XCTAssertTrue(subscriptions.ultraAdvisory, "\(row.name): the advisory is not revoked")
            XCTAssertNil(settings.proServerVerdict, "\(row.name): never a Pro verdict")
            XCTAssertFalse(settings.proSettingsReadGated, "\(row.name)")
            XCTAssertFalse(settings.proQueueReadGated, "\(row.name)")
        }

        // A refusal without a balance leaves the balance alone; with no credits loaded there is nothing to adopt.
        try resetRig()
        try enable()
        try await scriptFixtureAnswers()
        await store.refresh()
        store.handle(YourPodsProError.ultraCreditsExhausted(UltraCreditsRefusal(balance: nil, needed: 5, refillAt: nil)),
                     startedIn: store.epoch)
        XCTAssertEqual(store.credits?.balance, 1934, "no balance in the refusal: the loaded balance stays")
        try resetRig()
        try enable()
        store.handle(YourPodsProError.ultraCreditsExhausted(refusal), startedIn: store.epoch)
        XCTAssertNil(store.credits, "no credits loaded: nothing to adopt, and nothing is invented")
    }

    func test_handle_subscriptionRequired_recordsAProVerdict_andDisables() throws {
        let proInfo = try proRequiredInfo()
        let infos: [(name: String, info: PaymentRequiredInfo?)] = [("Pro-shaped 402", proInfo), ("no body", nil)]
        for initial in [nil, true] as [Bool?] {
            for row in infos {
                let label = "\(row.name) from verdict \(initial.map { String($0) } ?? "nil")"
                try resetRig()
                try enable()
                if let initial { settings.recordProVerdict(isPro: initial) }

                store.handle(YourPodsProError.subscriptionRequired(row.info), startedIn: store.epoch)

                XCTAssertEqual(settings.proServerVerdict, false, "\(label): a Pro 402 on an Ultra route is a Pro verdict")
                XCTAssertFalse(store.isEnabled, label)
                XCTAssertFalse(scheduler.isRunning, label)
                XCTAssertFalse(subscriptions.ultraAdvisory, "\(label): the advisory is revoked")
                XCTAssertFalse(store.advisory.isUltra, label)
            }
        }
    }

    func test_handle_rateLimited_setsRateLimitedUntil_andNothingElse() async throws {
        try enable()
        let base = clock

        store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: store.epoch)

        XCTAssertEqual(store.rateLimitedUntil, base.addingTimeInterval(60))
        let rows: [(offset: TimeInterval, limited: Bool)] = [(0, true), (59, true), (60, false), (61, false)]
        for row in rows {
            clock = base.addingTimeInterval(row.offset)
            XCTAssertEqual(store.isRateLimited, row.limited, "\(row.offset) s after the 429")
        }
        XCTAssertTrue(store.isEnabled, "a 429 never disables Ultra")
        XCTAssertTrue(scheduler.isRunning)
        XCTAssertTrue(store.attempts.isEmpty, "handle(.rateLimited) writes only rateLimitedUntil")
        XCTAssertNil(settings.proServerVerdict)
        let calls = await api.calls
        XCTAssertTrue(calls.isEmpty, "the refused call is not retried by the store")
    }

    func test_handle_anUltraRefusal_routesPerContext() throws {
        let root = try UltraFixtures.object("ultra-refusals")
        let entries = try XCTUnwrap(root["refusals"] as? [String: [String: Any]])
        let rows: [(name: String, status: Int, reason: String)] = entries.compactMap { name, entry -> (name: String, status: Int, reason: String)? in
            guard let status = entry["status"] as? Int, status != 402,
                  let body = entry["body"] as? [String: Any], let reason = body["reason"] as? String else { return nil }
            return (name, status, reason)
        }.sorted { $0.name < $1.name }
        XCTAssertGreaterThanOrEqual(rows.count, 13, "the vendored fixture lists thirteen reason words (422 x7, 502, 404, 400 x2, 403, 409)")
        let key = try guidKey("ep-411")
        let feedKey = try showFeedKey()
        for row in rows {
            try resetRig()
            try enable()
            let refusal = UltraRefusal(status: row.status, reason: row.reason)

            store.handle(refusal, startedIn: store.epoch, context: .unlock(key))
            store.handle(refusal, startedIn: store.epoch, context: .follow(feedKey: feedKey))
            store.handle(refusal, startedIn: store.epoch, context: .read)

            XCTAssertEqual(store.attempts, [key: UltraAttempt(submitting: false, refusal: .reason(row.reason), answer: nil)],
                           "\(row.name): an unlock stores the reason word")
            XCTAssertEqual(store.followRefusal, [feedKey: row.reason], "\(row.name): a follow stores the reason word")
            XCTAssertTrue(store.isEnabled, "\(row.name): a refusal never disables Ultra")
            XCTAssertNil(settings.proServerVerdict, row.name)
        }
    }

    func test_handle_anyOtherFailure_keepsMemory_andReadsAsGeneric() async throws {
        let failures: [(name: String, error: Error)] = [
            ("unauthorized", YourPodsProError.unauthorized),
            ("serverError", YourPodsProError.serverError(500)),
            ("connectionFailed", YourPodsProError.connectionFailed(host: "api.yourpods.app", reason: "offline")),
            ("requestCancelled", YourPodsProError.requestCancelled),
            ("URLError", URLError(.timedOut)),
            ("CancellationError", CancellationError()),
        ]
        let key = try guidKey("ep-411")
        let feedKey = try showFeedKey()
        for failure in failures {
            try resetRig()
            try enable()
            try await scriptFixtureAnswers()
            await store.refresh()
            let epochBefore = store.epoch

            store.handle(failure.error, startedIn: store.epoch, context: .unlock(key))
            store.handle(failure.error, startedIn: store.epoch, context: .follow(feedKey: feedKey))
            store.handle(failure.error, startedIn: store.epoch, context: .read)

            XCTAssertEqual(store.attempts, [key: UltraAttempt(submitting: false, refusal: .reason(nil), answer: nil)],
                           "\(failure.name): an unlock reads as the generic failure")
            XCTAssertEqual(store.followRefusal, [feedKey: UltraStore.genericFailureReason],
                           "\(failure.name): a follow stores the generic reason word")
            XCTAssertTrue(store.isEnabled, "\(failure.name)")
            XCTAssertEqual(store.epoch, epochBefore, "\(failure.name)")
            XCTAssertEqual(store.requests.count, 4, "\(failure.name): memory is kept")
            XCTAssertEqual(store.credits?.balance, 1934, "\(failure.name): memory is kept")
            XCTAssertNil(settings.proServerVerdict, failure.name)
        }
    }

    /// Guard-clause shape: it passes against an inert `handle`. It is mutation-checked in Step 22.
    func test_handle_anErrorFromAnOlderEpoch_isIgnored() throws {
        let ultraRequired = try ultraRequiredError()
        let allowance = try creditsRefusal()
        let proInfo = try proRequiredInfo()
        let errors: [(name: String, error: Error)] = [
            ("ultraRequired", ultraRequired),
            ("ultraCreditsExhausted", YourPodsProError.ultraCreditsExhausted(allowance)),
            ("subscriptionRequired", YourPodsProError.subscriptionRequired(proInfo)),
            ("rateLimited", YourPodsProError.rateLimited(retryAfterSec: 30)),
            ("UltraRefusal", UltraRefusal(status: 422, reason: "private_feed")),
            ("unauthorized", YourPodsProError.unauthorized),
        ]
        let key = try guidKey("ep-411")
        for entry in errors {
            try resetRig()
            try enable()
            let started = store.epoch
            store.advisoryDidChange(isUltra: true, account: Self.account)   // a session answered `ultra: true` after the request began
            XCTAssertGreaterThan(store.epoch, started, "\(entry.name): precondition: a new epoch")

            store.handle(entry.error, startedIn: started, context: .unlock(key))

            XCTAssertTrue(store.isEnabled, "\(entry.name): a failure from a previous epoch must not disable the store (web's lastAuthAt guard)")
            XCTAssertTrue(scheduler.isRunning, entry.name)
            XCTAssertTrue(subscriptions.ultraAdvisory, entry.name)
            XCTAssertTrue(store.attempts.isEmpty, entry.name)
            XCTAssertTrue(store.followRefusal.isEmpty, entry.name)
            XCTAssertNil(store.rateLimitedUntil, entry.name)
            XCTAssertNil(settings.proServerVerdict, entry.name)
        }
    }

    func test_disable_emptiesWhatHandleStored() throws {
        try enable()
        let key = try guidKey("ep-411")
        let feedKey = try showFeedKey()
        store.handle(YourPodsProError.requestCancelled, startedIn: store.epoch, context: .unlock(key))
        store.handle(YourPodsProError.requestCancelled, startedIn: store.epoch, context: .follow(feedKey: feedKey))
        store.handle(YourPodsProError.rateLimited(retryAfterSec: 30), startedIn: store.epoch)
        XCTAssertFalse(store.attempts.isEmpty, "precondition")
        XCTAssertFalse(store.followRefusal.isEmpty, "precondition")
        XCTAssertNotNil(store.rateLimitedUntil, "precondition")

        store.disable()

        XCTAssertTrue(store.attempts.isEmpty)
        XCTAssertTrue(store.followRefusal.isEmpty)
        XCTAssertNil(store.rateLimitedUntil)
    }

    // MARK: - refresh: a failed read goes to the one handler

    func test_refresh_aFailingRead_isRoutedToHandle_andDoesNotBlockTheOthers() async throws {
        try enable()
        let answers = try loadAnswers()
        await api.script(requests: .success(answers.requests), credits: .failure(YourPodsProError.rateLimited(retryAfterSec: 30)),
                         follows: .success(answers.follows))

        await store.refresh()

        XCTAssertEqual(store.rateLimitedUntil, clock.addingTimeInterval(30), "the failed read reaches handle")
        XCTAssertEqual(store.requests.count, 4, "the other reads are adopted")
        XCTAssertEqual(store.follows.count, 2, "the other reads are adopted")
        XCTAssertNil(store.credits, "the failed read adopts nothing")
        XCTAssertTrue(store.isEnabled)
        let calls = await api.calls
        XCTAssertEqual(calls.count, 3, "each read is made once: the refused call is not retried")
    }

    func test_refresh_anUltraRequiredRead_disablesTheStore_andAdoptsNothingFromTheRound() async throws {
        try enable()
        let answers = try loadAnswers()
        await api.script(requests: .success(answers.requests), credits: .failure(try ultraRequiredError()),
                         follows: .success(answers.follows))

        await store.refresh()

        XCTAssertFalse(store.isEnabled)
        XCTAssertFalse(subscriptions.ultraAdvisory)
        XCTAssertTrue(store.requests.isEmpty, "a disabling 402 in one read means nothing of that round is adopted")
        XCTAssertTrue(store.follows.isEmpty)
        XCTAssertFalse(store.requestsLoaded, "nothing of that round counts as answered")
        XCTAssertFalse(store.followsLoaded, "nothing of that round counts as answered")
        XCTAssertNil(store.credits)
        XCTAssertNil(settings.proServerVerdict)
    }

    // MARK: - The seen record and the notice queue

    private static let seenAccountKey = "ultraSeen_a@example.com"

    private func storedSeen(_ key: String = UltraStoreTests.seenAccountKey) throws -> UltraSeenRecord? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try JSONDecoder().decode(UltraSeenRecord.self, from: data)
    }

    /// The banner stops its 8-second clock while an episode sheet covers the root. The flag is stored (the sheet map is not observed),
    /// follows the token set, and is not cleared by a disable (a sheet may be open across a client reinstall).
    func test_hasOpenSheet_followsTheOpenTokens() throws {
        try enable()
        let subject = try readSubject("g3")
        let first = UUID()
        let second = UUID()
        XCTAssertFalse(store.hasOpenSheet, "nothing is open")
        store.sheetOpened(subject, token: first)
        XCTAssertTrue(store.hasOpenSheet)
        store.sheetOpened(subject, token: first)
        store.sheetOpened(subject, token: second)
        store.sheetClosed(token: first)
        XCTAssertTrue(store.hasOpenSheet, "another sheet is still open")
        store.sheetClosed(token: UUID())
        XCTAssertTrue(store.hasOpenSheet, "an unknown token changes nothing")
        store.disable()
        XCTAssertTrue(store.hasOpenSheet, "a disable keeps the open sheets, as `openSheets` is kept")
        store.sheetClosed(token: second)
        XCTAssertFalse(store.hasOpenSheet, "the last close clears it")
        store.sheetClosed(token: second)
        XCTAssertFalse(store.hasOpenSheet, "and a second close finds nothing")
    }

    /// Enables the store and runs the first read over `rows`, which records them without announcing anything.
    private func firstRead(_ rows: [(id: String, guid: String, state: String)] = [("id-1", "g1", "ready"), ("id-2", "g2", "failed")]) async throws {
        try enable()
        try await scriptRequests(makeRequestsAnswer(rows))
        await store.refresh()
    }

    private func readSubject(_ guid: String) throws -> UltraSubject {
        try XCTUnwrap(UltraSubject(podcastUrl: Self.showFeedUrl, guid: guid, audioUrl: "https://cdn.example.com/\(guid).mp3"))
    }

    func test_notices_planOnlyAfterRequestsFollowsAndCreditsHaveAllAnswered() async throws {
        try enable()
        let answers = try loadAnswers()
        await api.script(requests: .success(answers.requests), credits: .failure(YourPodsProError.serverError(500)), follows: .success(answers.follows))

        await store.refresh()

        XCTAssertTrue(store.requestsLoaded)
        XCTAssertTrue(store.followsLoaded)
        XCTAssertNil(store.credits, "precondition: the allowance has not answered")
        XCTAssertNil(store.seen, "no plan before the allowance answers")
        XCTAssertNil(try storedSeen(), "and nothing is written")

        await api.script(credits: .success(answers.credits))
        await store.refresh()

        XCTAssertNotNil(store.seen, "all three have answered: the first read records")
        XCTAssertNotNil(try storedSeen())
    }

    func test_EDGE_firstReadOnThisDevice_announcesNothing_andRecordsEverySettledRequest() async throws {
        try enable()
        try await scriptFixtureAnswers()

        await store.refresh()

        XCTAssertEqual(store.notices, [], "a first read announces nothing, not even the pause that is already there")
        let seen = try XCTUnwrap(store.seen)
        XCTAssertEqual(seen.announced, store.requests.filter { $0.state == .ready || $0.state == .failed }.map(\.id))
        XCTAssertEqual(seen.opened, store.requests.filter { $0.state == .ready }.map(\.id))
        XCTAssertEqual(seen.pausedPeriod, store.credits?.periodStart)
        XCTAssertEqual(try storedSeen(), seen, "defaults now hold ultraSeen_<account>")
        XCTAssertFalse(store.hasNew)
    }

    func test_seenRecord_isWrittenUnderTheAccountKey_onlyWhenItChanges() async throws {
        try await firstRead()
        XCTAssertNotNil(defaults.data(forKey: Self.seenAccountKey), "written under the account key, lowercased")

        defaults.removeObject(forKey: Self.seenAccountKey)
        await store.refresh()
        XCTAssertNil(defaults.data(forKey: Self.seenAccountKey), "an unchanged second read writes nothing")

        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(try storedSeen()?.announced.first, "id-3", "a change writes again")
    }

    func test_EDGE_reenablingTheSameAccount_announcesNothingItAlreadyRecorded() async throws {
        try await firstRead()
        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(store.notices.count, 1, "precondition: a new result is announced once")

        store.disable()            // a 402 disables the store ...
        XCTAssertEqual(store.notices, [])
        XCTAssertNil(store.seen)
        store.reevaluate()         // ... and the flag comes back
        XCTAssertTrue(store.isEnabled)
        XCTAssertNotNil(store.seen, "the stored record is read again when Ultra comes back")

        await store.refresh()
        XCTAssertEqual(store.notices, [], "nothing it already recorded is announced again")
    }

    func test_EDGE_aSwitchToAnotherAccount_dropsQueuedNoticesAndTheRequestToOpen_andStartsWithoutARecord() async throws {
        try await firstRead()
        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        store.requestOpen(id: "id-3")
        XCTAssertEqual(store.notices.count, 1, "precondition")
        XCTAssertTrue(store.hasNew, "precondition")

        store.accountDidChange(to: "b@example.com")
        store.advisoryDidChange(isUltra: true, account: "b@example.com")

        XCTAssertTrue(store.isEnabled)
        XCTAssertEqual(store.notices, [], "account A's notices never show on account B")
        XCTAssertNil(store.requestToOpen)
        XCTAssertNil(store.seen, "B has no record")
        XCTAssertFalse(store.hasNew)

        await store.refresh()
        XCTAssertEqual(store.notices, [], "B's first read announces nothing")
        XCTAssertNotNil(try storedSeen("ultraSeen_b@example.com"))
        XCTAssertNotNil(try storedSeen(), "and A's record is untouched")
    }

    func test_notices_twoConsecutiveSameCountReads_queueTwoNoticesWithDistinctIds() async throws {
        try await firstRead()
        try await scriptRequests(makeRequestsAnswer([("id-4", "g4", "ready"), ("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        try await scriptRequests(makeRequestsAnswer([("id-6", "g6", "ready"), ("id-5", "g5", "ready"), ("id-4", "g4", "ready"),
                                                     ("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()

        XCTAssertEqual(store.notices.count, 2, "the head is on screen, so the second read does not merge into it")
        guard store.notices.count == 2, case .readyMany(2, _) = store.notices[0], case .readyMany(2, _) = store.notices[1] else {
            return XCTFail("two same-count notices: \(store.notices)")
        }
        XCTAssertNotEqual(store.notices[0].id, store.notices[1].id)
        XCTAssertNotEqual(store.notices[0], store.notices[1])
        let head = store.notices[0]
        await store.expireNotice(head)
        XCTAssertEqual(store.notices.count, 1, "expiring the first drops only the first")
        XCTAssertNotEqual(store.notices.first?.id, head.id, "and the new head has an id of its own")
    }

    func test_notices_aReadyJoinsTheQueuedTail_butNeverTheHead_andNeverAFailureOrPause() async throws {
        try await firstRead()
        let base = [("id-1", "g1", "ready"), ("id-2", "g2", "failed")]
        func read(_ newest: [(String, String, String)]) async throws {
            try await scriptRequests(makeRequestsAnswer(newest + base))
            await store.refresh()
        }
        try await read([("id-3", "g3", "ready")])
        guard case .ready = store.notices.first, store.notices.count == 1 else { return XCTFail("one ready: \(store.notices)") }

        try await read([("id-4", "g4", "ready"), ("id-3", "g3", "ready")])
        XCTAssertEqual(store.notices.count, 2, "the head is showing: the next ready queues behind it")
        let tail = store.notices[1]
        guard case .ready = tail else { return XCTFail("a ready: \(tail)") }

        try await read([("id-5", "g5", "ready"), ("id-4", "g4", "ready"), ("id-3", "g3", "ready")])
        XCTAssertEqual(store.notices.count, 2, "merged into the tail")
        XCTAssertEqual(store.notices[1], .readyMany(count: 2, seq: tail.seq), "the sum of the two, on the tail's sequence number")
        XCTAssertEqual(store.notices[1].id, tail.id, "the entry keeps its id: one banner")

        try await read([("id-7", "g7", "ready"), ("id-6", "g6", "ready"), ("id-5", "g5", "ready"), ("id-4", "g4", "ready"), ("id-3", "g3", "ready")])
        XCTAssertEqual(store.notices.count, 2)
        XCTAssertEqual(store.notices[1], .readyMany(count: 4, seq: tail.seq), "a collapsed notice takes a collapsed notice too")
    }

    func test_notices_aReadyDoesNotJoinAFailureOrAPause() async throws {
        try await firstRead()
        let failedByHand = #"{"id":"id-5","feedUrl":"\#(Self.showFeedUrl)","guid":"g5","enclosureUrl":"https://cdn.example.com/g5.mp3","state":"failed","source":"tap"}"#
        func ready(_ id: String, _ guid: String) -> String {
            #"{"id":"\#(id)","feedUrl":"\#(Self.showFeedUrl)","guid":"\#(guid)","enclosureUrl":"https://cdn.example.com/\#(guid).mp3","state":"ready"}"#
        }
        let old = #"{"id":"id-1","feedUrl":"\#(Self.showFeedUrl)","guid":"g1","state":"ready"},{"id":"id-2","feedUrl":"\#(Self.showFeedUrl)","guid":"g2","state":"failed"}"#
        let answers = try loadAnswers()
        func read(_ rows: [String]) async throws {
            let list = try JSONDecoder().decode(UltraRequestsAnswer.self, from: Data(#"{"requests":[\#(rows.joined(separator: ",")),\#(old)]}"#.utf8))
            await api.script(requests: .success(list), credits: .success(answers.credits), follows: .success(answers.follows))
            await store.refresh()
        }
        try await read([ready("id-3", "g3"), failedByHand])
        XCTAssertEqual(store.notices.count, 2, "a ready, then the failure")
        try await read([ready("id-4", "g4"), ready("id-3", "g3"), failedByHand])
        XCTAssertEqual(store.notices.count, 3, "the tail is a failure: the new ready stands alone")
        guard case .ready = store.notices[2] else { return XCTFail("the new ready is last: \(store.notices)") }
    }

    func test_hasNew_followsTheRequests_evenWhileTheAllowanceKeepsFailing() async throws {
        try enable()
        let record = UltraSeenRecord(announced: ["id-1"], opened: ["id-1"], pausedPeriod: nil)
        defaults.set(try JSONEncoder().encode(record), forKey: Self.seenAccountKey)
        store.reevaluate()    // reads the stored record, as Ultra coming back does
        XCTAssertEqual(store.seen, record, "precondition: a record is held")
        let answers = try loadAnswers()
        await api.script(requests: .success(try makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready")])),
                         credits: .failure(YourPodsProError.serverError(500)), follows: .success(answers.follows))

        await store.refresh()

        XCTAssertNil(store.credits, "precondition: the allowance never answered")
        XCTAssertEqual(store.notices, [], "so nothing is planned")
        XCTAssertTrue(store.isNew(try XCTUnwrap(store.requests.first { $0.id == "id-3" })))
        XCTAssertTrue(store.hasNew, "the badge says what the rows say (the web's useUltraHasNew does not wait for the allowance)")
    }

    func test_hasNew_flipsOnANewReady_andOffAfterMarkOpened() async throws {
        try await firstRead()
        XCTAssertFalse(store.hasNew)
        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        let fresh = try XCTUnwrap(store.requests.first { $0.id == "id-3" })
        XCTAssertTrue(store.hasNew)
        XCTAssertTrue(store.isNew(fresh))
        XCTAssertFalse(store.isNew(try XCTUnwrap(store.requests.first { $0.id == "id-1" })), "recorded as opened by the first read")

        store.markOpened(try readSubject("g3"))

        XCTAssertFalse(store.hasNew)
        XCTAssertFalse(store.isNew(fresh))
        XCTAssertEqual(try storedSeen()?.opened.first, "id-3", "the change is written")
        defaults.removeObject(forKey: Self.seenAccountKey)
        store.markOpened(try readSubject("g3"))
        XCTAssertNil(defaults.data(forKey: Self.seenAccountKey), "nothing to add: nothing written")
    }

    func test_aSheetThatIsOpen_suppressesItsReadyNotice_andMarksItOpened() async throws {
        try await firstRead()
        store.sheetOpened(try readSubject("g3"), token: UUID())
        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))

        await store.refresh()

        XCTAssertEqual(store.notices, [], "its card already says so")
        XCTAssertFalse(store.isNew(try XCTUnwrap(store.requests.first { $0.id == "id-3" })))
        XCTAssertFalse(store.hasNew)
        XCTAssertEqual(store.seen?.announced.first, "id-3")
    }

    func test_openSheets_areTokens_aRepeatedOpenIsIdempotent_andACloseRemovesOnlyItsOwn() async throws {
        try await firstRead()
        let subject = try readSubject("g3")
        let first = UUID()
        let second = UUID()
        let rows = [("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]
        func announces() async throws -> Bool {
            try await resetSeen(rows: [("id-1", "g1", "ready"), ("id-2", "g2", "failed")])
            try await scriptRequests(makeRequestsAnswer(rows))
            await store.refresh()
            return !store.notices.isEmpty
        }

        store.sheetOpened(subject, token: first)
        store.sheetOpened(subject, token: first)          // a Mac window re-show: onAppear twice
        store.sheetClosed(token: first)                   // one onDisappear
        var announced = try await announces()
        XCTAssertTrue(announced, "a repeated open does not leak: one close closes it")

        store.sheetOpened(subject, token: first)
        store.sheetOpened(subject, token: second)
        store.sheetClosed(token: first)
        announced = try await announces()
        XCTAssertFalse(announced, "another sheet of the same episode is still open")

        store.sheetClosed(token: second)
        store.sheetClosed(token: second)                  // a close that finds nothing
        store.sheetClosed(token: UUID())
        announced = try await announces()
        XCTAssertTrue(announced, "EDGE: closing never counts below zero, and an unknown token changes nothing")
    }

    /// Puts the record back to "has seen `rows`", with no notices, so a test can read the same new result more than once.
    private func resetSeen(rows: [(id: String, guid: String, state: String)]) async throws {
        store.disable()
        defaults.removeObject(forKey: Self.seenAccountKey)
        store.reevaluate()
        try await scriptRequests(makeRequestsAnswer(rows))
        await store.refresh()
        XCTAssertEqual(store.notices, [], "precondition: a first read announces nothing")
    }

    func test_expireNotice_dropsTheHeadAfterTheInjectedSleep_onlyIfItIsStillTheHead_andNeverWhenCancelled() async throws {
        try await firstRead()
        try await scriptRequests(makeRequestsAnswer([("id-4", "g4", "ready"), ("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(store.notices.count, 1)
        XCTAssertEqual(UltraStore.noticeLifetime, .seconds(8))
        let head = try XCTUnwrap(store.notices.first)
        guard case .readyMany(let count, _) = head else { return XCTFail("two new results collapse into one notice: \(head)") }
        XCTAssertEqual(count, 2)

        await store.expireNotice(.readyMany(count: 9))
        XCTAssertEqual(store.notices, [head], "a notice that is not the head leaves the queue alone")

        let cancelled = Task { await store.expireNotice(head) }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(store.notices, [head], "a cancelled task (the banner went away) must leave the notice")

        await store.expireNotice(head)
        XCTAssertEqual(store.notices, [], "the head is dropped when the sleeper returns")
        let slept = await sleepLog.durations
        XCTAssertEqual(slept, [.seconds(8), .seconds(8), .seconds(8)], "each wait was the notice lifetime, on the injected sleeper")
    }

    func test_dismissNotice_dropsOnlyTheHead() async throws {
        try await firstRead()
        let failedByHand = #"{"id":"id-5","feedUrl":"\#(Self.showFeedUrl)","guid":"g5","enclosureUrl":"https://cdn.example.com/g5.mp3","state":"failed","source":"tap"}"#
        let ready = #"{"id":"id-3","feedUrl":"\#(Self.showFeedUrl)","guid":"g3","enclosureUrl":"https://cdn.example.com/g3.mp3","state":"ready"}"#
        let answers = try loadAnswers()
        let old = #"{"id":"id-1","feedUrl":"\#(Self.showFeedUrl)","guid":"g1","state":"ready"},{"id":"id-2","feedUrl":"\#(Self.showFeedUrl)","guid":"g2","state":"failed"}"#
        let list = try JSONDecoder().decode(UltraRequestsAnswer.self, from: Data(#"{"requests":[\#(failedByHand),\#(ready),\#(old)]}"#.utf8))
        await api.script(requests: .success(list), credits: .success(answers.credits), follows: .success(answers.follows))

        await store.refresh()

        guard store.notices.count == 2, case .ready = store.notices[0], case .failed = store.notices[1] else {
            return XCTFail("ready first, then the failure: \(store.notices)")
        }
        store.dismissNotice()
        guard case .failed = store.notices.first else { return XCTFail("the head went") }
        store.dismissNotice()
        store.dismissNotice()
        XCTAssertEqual(store.notices, [])
    }

    func test_disable_dropsNotices_keepsOpenSheetsAndTheStoredRecord() async throws {
        try await firstRead()
        store.sheetOpened(try readSubject("g3"), token: UUID())
        try await scriptRequests(makeRequestsAnswer([("id-4", "g4", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(store.notices.count, 1, "precondition: g4 is announced, g3's sheet is open")
        XCTAssertTrue(store.hasNew)
        let stored = try XCTUnwrap(try storedSeen())

        store.disable()

        XCTAssertEqual(store.notices, [])
        XCTAssertNil(store.seen)
        XCTAssertFalse(store.hasNew, "hasNew is false after disable()")
        XCTAssertEqual(try storedSeen(), stored, "the stored record stays")

        store.reevaluate()    // a client reinstall while the sheet is still open
        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-4", "g4", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(store.notices, [], "the sheet that stayed open is still suppressed; g4 is recorded")
        XCTAssertFalse(store.isNew(try XCTUnwrap(store.requests.first { $0.id == "id-3" })))
    }

    func test_EDGE_sheetClosed_neverCountsBelowZero() async throws {
        try await firstRead()
        store.sheetClosed(token: UUID())
        store.sheetClosed(token: UUID())
        try await scriptRequests(makeRequestsAnswer([("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(store.notices.count, 1, "closes with nothing open leave nothing open")
        store.sheetOpened(try readSubject("g9"), token: UUID())
        try await scriptRequests(makeRequestsAnswer([("id-9", "g9", "ready"), ("id-3", "g3", "ready"), ("id-1", "g1", "ready"), ("id-2", "g2", "failed")]))
        await store.refresh()
        XCTAssertEqual(store.notices.count, 1, "a sheet opened after the stray closes still suppresses its own result")
    }

    // MARK: - Helpers

    /// Enables the store the way a signed-in Ultra account does: the session answer, then the active account.
    private func enable(file: StaticString = #filePath, line: UInt = #line) throws {
        try applySession(email: Self.account, isPro: true, ultra: true)
        store.advisoryDidChange(isUltra: true, account: Self.account)
        store.accountDidChange(to: Self.account)
        XCTAssertTrue(store.isEnabled, "precondition: the store is enabled", file: file, line: line)
    }

    /// Applies a real `/auth/session` answer to the subscription manager (no hook is wired unless a test wires it).
    private func applySession(email: String, isPro: Bool, ultra: Bool?) throws {
        let ultraField = ultra.map { #", "ultra": \#($0)"# } ?? ""
        let json = #"{"user": {"id": "u1", "email": "\#(email)", "firebaseUid": "fuid"}, "isPro": \#(isPro)\#(ultraField)}"#
        let session = try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8))
        subscriptions.applyServerSession(session)
    }

    /// One entry of the vendored `ultra-refusals.json` (`refusals.<name>`).
    private func refusalEntry(_ name: String) throws -> [String: Any] {
        let root = try UltraFixtures.object("ultra-refusals")
        let refusals = try XCTUnwrap(root["refusals"] as? [String: Any], "ultra-refusals.json has no `refusals`")
        return try XCTUnwrap(refusals[name] as? [String: Any], "ultra-refusals.json has no `\(name)`")
    }

    private func paymentRequiredInfo(_ name: String) throws -> PaymentRequiredInfo {
        let body = try XCTUnwrap(try refusalEntry(name)["body"], "ultra-refusals.json `\(name)` has no body")
        return try JSONDecoder().decode(PaymentRequiredInfo.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func ultraRequiredError() throws -> YourPodsProError {
        .ultraRequired(try paymentRequiredInfo("ultra_required"))
    }

    private func creditsRefusal() throws -> UltraCreditsRefusal {
        UltraCreditsRefusal(try paymentRequiredInfo("credits_exhausted"))
    }

    /// The Pro-shaped 402 is not in the Ultra fixture, so it is a literal.
    private func proRequiredInfo() throws -> PaymentRequiredInfo {
        let json = #"{"action":"subscribe","accountTier":"sync","requiredTier":"pro","upgradeUrl":"https://account.yourpods.app/upgrade"}"#
        return try JSONDecoder().decode(PaymentRequiredInfo.self, from: Data(json.utf8))
    }

    private func showFeedKey() throws -> String {
        try XCTUnwrap(UltraFeedKey.key(Self.showFeedUrl), "the show feed URL must have a feed key")
    }

    private func guidKey(_ guid: String) throws -> UltraEpisodeKey {
        let feedKey = try showFeedKey()
        return UltraEpisodeKey.guid(feedKey: feedKey, guid: guid)
    }

    /// The three vendored answers, decoded the way the client decodes them (a plain `JSONDecoder`).
    private func loadAnswers(retryAfterSec: Int? = nil) throws
        -> (requests: UltraRequestsAnswer, credits: UltraCredits, follows: [UltraFollow]) {
        let decoder = JSONDecoder()
        var requests = try decoder.decode(UltraRequestsAnswer.self, from: UltraFixtures.data("ultra-requests-response"))
        requests.retryAfterSec = retryAfterSec
        let credits = try decoder.decode(UltraCredits.self, from: UltraFixtures.data("ultra-credits-response"))
        let follows = try decoder.decode(UltraFollowsAnswer.self, from: UltraFixtures.data("ultra-follows-response")).follows
        return (requests, credits, follows)
    }

    private func scriptFixtureAnswers(retryAfterSec: Int? = nil) async throws {
        let answers = try loadAnswers(retryAfterSec: retryAfterSec)
        await api.script(requests: .success(answers.requests), credits: .success(answers.credits),
                         follows: .success(answers.follows))
    }

    /// Scripts `requests` with `answer` and the other two reads with the vendored fixtures.
    private func scriptRequests(_ answer: UltraRequestsAnswer) async throws {
        let answers = try loadAnswers()
        await api.script(requests: .success(answer), credits: .success(answers.credits), follows: .success(answers.follows))
    }

    /// A requests answer built from JSON, so these tests never depend on `UltraRequest`'s memberwise parameter order.
    private func makeRequestsAnswer(_ rows: [(id: String, guid: String, state: String)],
                                    retryAfterSec: Int? = nil) throws -> UltraRequestsAnswer {
        let items = rows.map {
            #"{"id":"\#($0.id)","feedUrl":"\#(Self.showFeedUrl)","guid":"\#($0.guid)","enclosureUrl":"https://cdn.example.com/\#($0.guid).mp3","state":"\#($0.state)"}"#
        }
        let json = #"{"requests":[\#(items.joined(separator: ","))]}"#
        var answer = try JSONDecoder().decode(UltraRequestsAnswer.self, from: Data(json.utf8))
        answer.retryAfterSec = retryAfterSec
        return answer
    }
}

// MARK: - The sleeper

/// The durations the store's injected sleeper was asked to wait. It returns at once, so no test waits in real time.
private actor SleepLog {
    private(set) var durations: [Duration] = []
    func record(_ duration: Duration) { durations.append(duration) }
}

// MARK: - The fake API

private struct UnscriptedUltraCall: Error {}

/// A scripted `UltraAPI`: one result per method (unscripted methods throw), a recorded call list, and an optional gate
/// that holds `requests(limit:)` until the test releases it, so a test can change the account while a refresh is in flight.
private actor FakeUltraAPI: UltraAPI {
    enum Method: Hashable, Sendable { case unlock, feedEpisodes, episode, requests, credits, follows, follow, unfollow, clipPlayed, showcase }
    enum Call: Equatable, Sendable {
        case unlock(feedUrl: String, guid: String?, enclosureUrl: String?)
        case feedEpisodes(feedUrl: String)
        case episode(feedUrl: String, guid: String?, enclosureUrl: String?)
        case requests(limit: Int)
        case credits
        case follows
        case follow(feedUrl: String)
        case unfollow(feedUrl: String)
        case clipPlayed(clipId: String, at: Date)
        case showcase

        var method: Method {
            switch self {
            case .unlock: return .unlock
            case .feedEpisodes: return .feedEpisodes
            case .episode: return .episode
            case .requests: return .requests
            case .credits: return .credits
            case .follows: return .follows
            case .follow: return .follow
            case .unfollow: return .unfollow
            case .clipPlayed: return .clipPlayed
            case .showcase: return .showcase
            }
        }
    }

    private(set) var calls: [Call] = []

    private var unlockResult: Result<UltraEpisodeAnswer, Error> = .failure(UnscriptedUltraCall())
    private var feedEpisodesResult: Result<UltraFeedEpisodes, Error> = .failure(UnscriptedUltraCall())
    private var episodeResult: Result<UltraEpisodeAnswer?, Error> = .failure(UnscriptedUltraCall())
    private var requestsResult: Result<UltraRequestsAnswer, Error> = .failure(UnscriptedUltraCall())
    private var creditsResult: Result<UltraCredits, Error> = .failure(UnscriptedUltraCall())
    private var followsResult: Result<[UltraFollow], Error> = .failure(UnscriptedUltraCall())
    private var followResult: Result<UltraFollow, Error> = .failure(UnscriptedUltraCall())
    private var unfollowResult: Result<Bool, Error> = .failure(UnscriptedUltraCall())
    private var showcaseResult: Result<[UltraShowcaseFeed], Error> = .failure(UnscriptedUltraCall())

    private var isHoldingRequests = false
    private var requestsGate: CheckedContinuation<Void, Never>?
    private var requestsEnteredHandler: (@Sendable () -> Void)?

    private var held: Set<Method> = []
    private var parked: [Method: [CheckedContinuation<Void, Never>]] = [:]

    /// Sets the result of each method that is passed; the others keep what they had.
    func script(unlock: Result<UltraEpisodeAnswer, Error>? = nil,
                feedEpisodes: Result<UltraFeedEpisodes, Error>? = nil,
                episode: Result<UltraEpisodeAnswer?, Error>? = nil,
                requests: Result<UltraRequestsAnswer, Error>? = nil,
                credits: Result<UltraCredits, Error>? = nil,
                follows: Result<[UltraFollow], Error>? = nil,
                follow: Result<UltraFollow, Error>? = nil,
                unfollow: Result<Bool, Error>? = nil,
                showcase: Result<[UltraShowcaseFeed], Error>? = nil) {
        if let unlock { unlockResult = unlock }
        if let feedEpisodes { feedEpisodesResult = feedEpisodes }
        if let episode { episodeResult = episode }
        if let requests { requestsResult = requests }
        if let credits { creditsResult = credits }
        if let follows { followsResult = follows }
        if let follow { followResult = follow }
        if let unfollow { unfollowResult = unfollow }
        if let showcase { showcaseResult = showcase }
    }

    /// From now on `requests(limit:)` suspends until `releaseRequests()`.
    func holdRequests() { isHoldingRequests = true }

    /// Called (once per held call) from inside `requests(limit:)` once it is suspended at the gate.
    func onRequestsEntered(_ handler: @escaping @Sendable () -> Void) { requestsEnteredHandler = handler }

    func releaseRequests() {
        isHoldingRequests = false
        requestsGate?.resume()
        requestsGate = nil
    }

    func callCount(_ method: Method) -> Int { calls.filter { $0.method == method }.count }

    /// Calls of `method` made from now on park, after being recorded, until `release(_:)`. Recording and parking happen in
    /// one actor turn, so a test that has seen the call recorded knows it is parked. Used for `unlock`, `feedEpisodes`,
    /// `episode`, `follow` and `unfollow`; the `requests` call keeps its own gate (`holdRequests`).
    func hold(_ method: Method) { held.insert(method) }

    /// Stops holding `method` and resumes every call parked on it.
    func release(_ method: Method) {
        held.remove(method)
        for continuation in parked.removeValue(forKey: method) ?? [] { continuation.resume() }
    }

    /// Resumes only the longest-parked call of `method`. The hold stays on and later calls stay parked, so a test can let an
    /// old call return while a newer one is still outstanding.
    func releaseOldest(_ method: Method) {
        guard var queue = parked[method], !queue.isEmpty else { return }
        queue.removeFirst().resume()
        parked[method] = queue.isEmpty ? nil : queue
    }

    private func parkIfHeld(_ method: Method) async {
        guard held.contains(method) else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            parked[method, default: []].append(continuation)
        }
    }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer {
        calls.append(.unlock(feedUrl: feedUrl, guid: guid, enclosureUrl: enclosureUrl))
        let result = unlockResult
        await parkIfHeld(.unlock)
        return try result.get()
    }

    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes {
        calls.append(.feedEpisodes(feedUrl: feedUrl))
        let result = feedEpisodesResult
        await parkIfHeld(.feedEpisodes)
        return try result.get()
    }

    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? {
        calls.append(.episode(feedUrl: feedUrl, guid: guid, enclosureUrl: enclosureUrl))
        let result = episodeResult
        await parkIfHeld(.episode)
        return try result.get()
    }

    func requests(limit: Int) async throws -> UltraRequestsAnswer {
        calls.append(.requests(limit: limit))
        if isHoldingRequests {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                requestsGate = continuation
                requestsEnteredHandler?()
            }
        }
        return try requestsResult.get()
    }

    func credits() async throws -> UltraCredits {
        calls.append(.credits)
        return try creditsResult.get()
    }

    func follows() async throws -> [UltraFollow] {
        calls.append(.follows)
        return try followsResult.get()
    }

    func showcase() async throws -> [UltraShowcaseFeed] {
        calls.append(.showcase)
        return try showcaseResult.get()
    }

    func follow(feedUrl: String) async throws -> UltraFollow {
        calls.append(.follow(feedUrl: feedUrl))
        let result = followResult
        await parkIfHeld(.follow)
        return try result.get()
    }

    func unfollow(feedUrl: String) async throws -> Bool {
        calls.append(.unfollow(feedUrl: feedUrl))
        let result = unfollowResult
        await parkIfHeld(.unfollow)
        return try result.get()
    }

    /// The store never posts a done mark (the outbox does); recorded so a test could say so, and unscripted: it throws.
    func clipPlayed(clipId: String, at: Date) async throws {
        calls.append(.clipPlayed(clipId: clipId, at: at))
        throw UnscriptedUltraCall()
    }
}

// MARK: - Part II: feed and episode reads, unlock, follow

/// The store's reads and actions against the fake `UltraAPI`: no network, no SwiftData, no real time. A call is held
/// open with `fake.hold(_:)` so a test can change the store while it is in flight (the `GatedURLResolver` shape), and
/// the test waits for the call to arrive by polling with `Task.yield()`, never by sleeping.
@MainActor
final class UltraStoreReadsAndActionsTests: XCTestCase {

    // MARK: Fixtures and harness

    private static let feedUrl = "https://feeds.example.com/show.xml"
    private static let feedKey = "feeds.example.com/show.xml"
    private static let otherFeedUrl = "https://feeds.example.com/other.xml"
    private static let thirdFeedUrl = "https://feeds.example.com/third.xml"
    private static let thirdFeedKey = "feeds.example.com/third.xml"
    private static let account = "listener@example.com"
    private static let readyAudio = "https://cdn.example.com/412.mp3"
    private static let processingAudio = "https://cdn.example.com/411.mp3"

    @MainActor
    private final class World {
        var library: [UltraLibraryEntry]
        var connected = true
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        /// What the app's `podcastSettings:` closure would answer, by the feed URL the store passes in.
        var overrides: [String: PodcastSettings] = [:]
        init(library: [UltraLibraryEntry]) { self.library = library }
    }

    private struct Harness {
        let store: UltraStore
        let fake: FakeUltraAPI
        let scheduler: UltraRefreshScheduler
        let world: World
        let settings: SettingsManager
        let subscriptions: SubscriptionManager
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "UltraStoreReadsAndActionsTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    /// A store wired to a fake `UltraAPI`, a library of `library` feed URLs, and (unless `enabled` is false) both inputs of
    /// the enable predicate. The scheduler is built as in the other store tests: a sleeper that throws, `refresh` left nil,
    /// so no loop runs and no real time is involved.
    private func makeHarness(library: [String]? = nil, enabled: Bool = true) throws -> Harness {
        let defaults = try makeDefaults()
        let fake = FakeUltraAPI()
        let world = World(library: (library ?? [Self.feedUrl]).map { UltraLibraryEntry(url: $0, title: "Show") })
        let settings = SettingsManager(defaults: defaults)
        let subscriptions = SubscriptionManager()
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        let store = UltraStore(api: { fake }, library: { world.library }, isConnected: { world.connected },
                               podcastSettings: { world.overrides[$0] },
                               settingsManager: settings, subscriptionManager: subscriptions, scheduler: scheduler,
                               defaults: defaults, now: { world.now })
        scheduler.store = store
        if enabled {
            store.advisoryDidChange(isUltra: true, account: Self.account)
            store.accountDidChange(to: Self.account)
            XCTAssertTrue(store.isEnabled, "precondition: the advisory and the account are both present")
        }
        return Harness(store: store, fake: fake, scheduler: scheduler, world: world, settings: settings, subscriptions: subscriptions)
    }

    private func fixture<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(T.self, from: UltraFixtures.data(name))
    }

    /// `UltraEpisodeState` has eighteen fields and no defaulted initializer; the tests only vary these.
    private func makeState(_ guid: String, _ enclosure: String?, _ state: UltraState = .available,
                           generation: Int? = nil, charged: Int? = nil) -> UltraEpisodeState {
        UltraEpisodeState(guid: guid, enclosureUrl: enclosure, state: state, stage: nil, delayed: nil,
                          estimatedCredits: nil, reason: nil, generation: generation, language: nil,
                          measuredDurationSec: nil, contentLength: nil, summary: nil, keyPoints: nil,
                          moments: nil, transcriptUrl: nil, chaptersUrl: nil, charged: charged, cacheHit: nil)
    }

    private func subject(guid: String? = "ep-412", audio: String = UltraStoreReadsAndActionsTests.readyAudio,
                         feed: String = UltraStoreReadsAndActionsTests.feedUrl) throws -> UltraSubject {
        try XCTUnwrap(UltraSubject(podcastUrl: feed, guid: guid, audioUrl: audio))
    }

    /// Polls without sleeping until the fake has recorded `times` calls of `method`. A held call parks in the same actor
    /// turn that records it, so once the count is visible the call is parked.
    private func waitForCalls(_ fake: FakeUltraAPI, _ method: FakeUltraAPI.Method, times: Int = 1) async {
        var seen = await fake.callCount(method)
        var spins = 0
        while seen < times && spins < 2_000 {
            await Task.yield()
            seen = await fake.callCount(method)
            spins += 1
        }
        XCTAssertGreaterThanOrEqual(seen, times, "precondition: \(times) \(method) call(s) must have reached the fake")
    }

    /// Lets every task already queued on the main actor run to its first suspension. The main actor runs jobs in the order
    /// they were queued, so a `Task` created before this call has reached its join-or-send decision when it returns. If that
    /// ever stopped being true the dedupe tests below would fail (a second request), never pass by accident.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    /// A refusal body from the vendored `ultra-refusals.json`, as the wire sends it.
    private func refusalInfo(_ name: String) throws -> PaymentRequiredInfo {
        let all = try XCTUnwrap(try UltraFixtures.object("ultra-refusals")["refusals"] as? [String: Any])
        let entry = try XCTUnwrap(all[name] as? [String: Any])
        let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["body"]))
        return try JSONDecoder().decode(PaymentRequiredInfo.self, from: body)
    }

    /// Fills `credits`, `requests` and `follows` the way the scheduler would, from the vendored fixtures: balance 1934,
    /// and two follows (`show.xml` active, `other.xml` paused).
    private func seedRefresh(_ h: Harness) async throws {
        let credits = try fixture(UltraCredits.self, "ultra-credits-response")
        let requests = try fixture(UltraRequestsAnswer.self, "ultra-requests-response")
        let follows = try fixture(UltraFollowsAnswer.self, "ultra-follows-response").follows
        await h.fake.script(requests: .success(requests), credits: .success(credits), follows: .success(follows))
        await h.store.refresh()
        XCTAssertEqual(h.store.credits?.balance, 1934, "precondition: credits adopted")
        XCTAssertEqual(h.store.follows.map(\.feedUrl), [Self.feedUrl, Self.otherFeedUrl], "precondition: follows adopted")
    }

    // MARK: - loadFeed: the library gate, the wire value, the cache

    func test_loadFeed_sendsNothing_forAFeedOutsideTheLibrary() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        let notInTheLibrary = [
            "https://elsewhere.example.com/feed.xml",
            "example.com/feed",      // no scheme: not an Ultra feed URL at all (its key is nil)
            "   ",
            "",
        ]
        for url in notInTheLibrary {
            await h.store.loadFeed(feedUrl: url, fresh: true)
        }
        var count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 0, "a feed outside library() sends nothing, whatever `fresh` says")
        XCTAssertTrue(h.store.feeds.isEmpty)

        // The bystander: the same harness does send for a library feed, so the zero above is the gate and not a dead fake.
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 1)
    }

    func test_loadFeed_sendsTheTrimmedRawFeedUrl_andStoresTheReadUnderTheFeedKey() async throws {
        let raw = "HTTPS://Feeds.Example.com:443/show.xml/"
        let h = try makeHarness(library: [raw])
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))

        await h.store.loadFeed(feedUrl: " \n\(raw)\t ", fresh: true)

        let calls = await h.fake.calls
        XCTAssertEqual(calls, [.feedEpisodes(feedUrl: raw)],
                       "the wire carries the feed URL trimmed of space, tab, CR and LF, never the feed key")
        XCTAssertEqual(h.store.feeds[Self.feedKey], feedAnswer)
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.feedUrl)?.following, true,
                       "lookup normalizes any spelling of the feed URL to the key")
    }

    func test_loadFeed_withFreshFalse_returnsTheCachedRead_andFreshTrueAsksAgain() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))

        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: false)   // nothing held yet: reads
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: false)   // held: cached
        var count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 1, "fresh: false returns the cached read")

        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 2, "fresh: true always asks")
    }

    // MARK: - loadFeed: one in-flight read per key

    func test_loadFeed_joinsTheReadAlreadyInFlight_forTheSameFeedKey() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        await h.fake.hold(.feedEpisodes)
        let store = h.store

        let first = Task { await store.loadFeed(feedUrl: Self.feedUrl, fresh: true) }
        await waitForCalls(h.fake, .feedEpisodes)
        // Another spelling of the same feed: the key, not the string, names the read.
        let second = Task { await store.loadFeed(feedUrl: "HTTPS://feeds.example.com:443/show.xml/", fresh: true) }
        await settle()
        await h.fake.release(.feedEpisodes)
        await first.value
        await second.value

        var count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 1, "two concurrent loadFeed calls for one feed key make one request")
        XCTAssertEqual(h.store.feeds[Self.feedKey], feedAnswer)

        // The read is over, so it is no longer joinable: the next fresh load is a new request.
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 2)
    }

    func test_loadFeed_readsDifferentFeedsIndependently() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl])
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        await h.fake.hold(.feedEpisodes)
        let store = h.store

        let first = Task { await store.loadFeed(feedUrl: Self.feedUrl, fresh: true) }
        let second = Task { await store.loadFeed(feedUrl: Self.otherFeedUrl, fresh: true) }
        await waitForCalls(h.fake, .feedEpisodes, times: 2)
        await h.fake.release(.feedEpisodes)
        await first.value
        await second.value

        XCTAssertEqual(h.store.feeds.count, 2, "one read per key means one per feed, not one in total")
    }

    func test_loadFeed_doesNotJoinAReadFromAnOlderEpoch() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        await h.fake.hold(.feedEpisodes)
        let store = h.store

        let old = Task { await store.loadFeed(feedUrl: Self.feedUrl, fresh: true) }
        await waitForCalls(h.fake, .feedEpisodes)
        // A verified session answers again: the epoch moves on, the store stays enabled, and the first read will be dropped.
        store.advisoryDidChange(isUltra: true, account: Self.account)
        let fresh = Task { await store.loadFeed(feedUrl: Self.feedUrl, fresh: true) }
        await waitForCalls(h.fake, .feedEpisodes, times: 2)
        await h.fake.release(.feedEpisodes)
        await old.value
        await fresh.value

        let count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 2, "a read that began after the epoch changed must not join one that will be dropped")
        XCTAssertEqual(h.store.feeds[Self.feedKey], feedAnswer, "the newer read's answer is the one stored")
    }

    // MARK: - loadFeed: failures and stale answers

    func test_loadFeed_aFailedRead_keepsWhatWasHeld() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        XCTAssertEqual(h.store.feeds[Self.feedKey], feedAnswer, "precondition: a read is held")

        await h.fake.script(feedEpisodes: .failure(YourPodsProError.connectionFailed(host: "feeds.example.com", reason: "offline")))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)

        XCTAssertEqual(h.store.feeds[Self.feedKey], feedAnswer, "a failed read keeps its last answer and only logs")
        let count = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(count, 2, "precondition: the failing read was attempted")
    }

    func test_loadFeed_dropsTheAnswer_whenTheEpochChangesWhileItIsInFlight() async throws {
        enum Change: CaseIterable { case accountChanged, sessionReverified }
        for change in Change.allCases {
            let h = try makeHarness()
            let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
            await h.fake.script(feedEpisodes: .success(feedAnswer))
            await h.fake.hold(.feedEpisodes)
            let store = h.store

            let read = Task { await store.loadFeed(feedUrl: Self.feedUrl, fresh: true) }
            await waitForCalls(h.fake, .feedEpisodes)
            switch change {
            case .accountChanged:
                store.accountDidChange(to: "someone.else@example.com")
            case .sessionReverified:
                // The store stays enabled and nothing is cancelled: only the epoch says this answer is old.
                store.advisoryDidChange(isUltra: true, account: Self.account)
            }
            await h.fake.release(.feedEpisodes)
            await read.value

            XCTAssertTrue(store.feeds.isEmpty, "[\(change)] an answer to a question asked in an older epoch is dropped")
            XCTAssertTrue(store.episodes.isEmpty, "[\(change)]")
        }
    }

    // MARK: - Indexing: every row under its guid key and its audio key

    func test_loadFeed_indexesEveryRowUnderItsGuidAndItsEnclosureKey() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        XCTAssertEqual(feedAnswer.episodes.count, 5, "precondition: the fixture's five rows")

        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)

        for row in feedAnswer.episodes {
            let url = try XCTUnwrap(row.enclosureUrl)
            XCTAssertEqual(h.store.episodes[.guid(feedKey: Self.feedKey, guid: row.guid)], row, "\(row.guid) under its guid key")
            XCTAssertEqual(h.store.episodes[.audio(feedKey: Self.feedKey, url: url)], row, "\(row.guid) under its audio key")
        }
        XCTAssertEqual(h.store.episode(for: try subject(guid: "ep-412"))?.state, .ready, "found by guid")
        XCTAssertEqual(h.store.episode(for: try subject(guid: nil, audio: Self.processingAudio))?.state, .processing,
                       "found by audio address when the row has no guid")
        XCTAssertNil(h.store.episode(for: try subject(guid: "ep-999", audio: "https://cdn.example.com/999.mp3")), "an unknown episode stays unknown")
        XCTAssertTrue(h.store.aliases.isEmpty, "a feed read has no asking row, so it aliases nothing")
    }

    func test_loadFeed_aReadyRowWithoutResults_neverReplacesOneThatHasThem() async throws {
        let h = try makeHarness()
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        let full = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer), episode: .success(UltraEpisodeAnswer(state: full, retryAfterSec: nil)))
        let ep412 = try subject(guid: "ep-412")

        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        XCTAssertNil(h.store.episode(for: ep412)?.generation, "precondition: the list row carries no results")
        await h.store.loadEpisode(ep412)
        XCTAssertEqual(h.store.episode(for: ep412)?.generation, 1, "precondition: the results were loaded")

        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)   // a reopened sheet asks for the list again

        XCTAssertEqual(h.store.episode(for: ep412), full, "the slim ready row must not erase results already held (web's putEpisode)")
        XCTAssertEqual(h.store.episode(for: try subject(guid: "ep-411", audio: Self.processingAudio))?.state, .processing,
                       "bystander: the other rows of the same read still land")
    }

    // MARK: - mark(for:)

    func test_mark_isNilWhileDisabled_andFollowsTheRequestRows() async throws {
        let h = try makeHarness()
        let answers = try fixture(UltraRequestsAnswer.self, "ultra-requests-response")
        let credits = try fixture(UltraCredits.self, "ultra-credits-response")
        let follows = try fixture(UltraFollowsAnswer.self, "ultra-follows-response").follows
        await h.fake.script(requests: .success(answers), credits: .success(credits), follows: .success(follows))
        await h.store.refresh()
        let ep411 = try subject(guid: "ep-411", audio: Self.processingAudio)
        let ep412 = try subject(guid: "ep-412")
        let ep409 = try subject(guid: "ep-409", audio: "https://cdn.example.com/409.mp3")

        XCTAssertEqual(h.store.mark(for: ep411), .working(stage: "transcribing"))
        XCTAssertEqual(h.store.mark(for: ep412), .ready)
        XCTAssertNil(h.store.mark(for: ep409), "a failed request draws no mark")
        XCTAssertNil(h.store.mark(for: nil), "an episode with no subject has no mark")

        // A feed read alone can leave an `available` row: nothing was asked for, so nothing is drawn.
        let feed = UltraFeedEpisodes(following: false, episodes: [makeState("ep-500", "https://cdn.example.com/500.mp3", .available)],
                                     feed: UltraFeedInfo(supported: true, reason: nil))
        await h.fake.script(feedEpisodes: .success(feed))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        let ep500 = try subject(guid: "ep-500", audio: "https://cdn.example.com/500.mp3")
        XCTAssertEqual(h.store.episode(for: ep500)?.state, .available, "precondition: the feed read landed")
        XCTAssertNil(h.store.mark(for: ep500))

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        XCTAssertFalse(h.store.isEnabled, "precondition: the dark gate is shut")
        for s in [ep411, ep412, ep409, ep500] {
            XCTAssertNil(h.store.mark(for: s), "a disabled store keeps no rows")
        }
    }

    /// A non-Ultra account pays one flag test per row and nothing else. The subject (a feed-key parse) is built inside the store,
    /// after the flag, so a disabled store never builds it.
    func test_mark_buildsNoSubject_whileDisabled() throws {
        let off = try makeHarness(enabled: false)
        var built = 0
        let episode = try subject()
        XCTAssertNil(off.store.mark(for: { built += 1; return episode }()))
        XCTAssertEqual(built, 0, "a disabled store never evaluates the subject")

        let on = try makeHarness()
        _ = on.store.mark(for: { built += 1; return episode }())
        XCTAssertEqual(built, 1, "an enabled store asks once")
    }

    // MARK: - loadEpisode

    func test_loadEpisode_sendsTheGuidAndTheEnclosure_andIndexesTheAnswerUnderBothKeys() async throws {
        let h = try makeHarness()
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))
        let s = try subject()

        await h.store.loadEpisode(s)

        let calls = await h.fake.calls
        XCTAssertEqual(calls, [.episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: Self.readyAudio)],
                       "every single-episode read sends both keys")
        XCTAssertEqual(h.store.episode(for: s), ready)
        XCTAssertEqual(h.store.episodes[.guid(feedKey: Self.feedKey, guid: "ep-412")], ready)
        XCTAssertEqual(h.store.episodes[.audio(feedKey: Self.feedKey, url: Self.readyAudio)], ready)
        XCTAssertNil(h.store.pollAfterSec, "a ready answer sets no pace")
    }

    func test_loadEpisode_sendsNothing_whenTheResultsAreAlreadyHeld() async throws {
        let h = try makeHarness()
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))
        let s = try subject()

        await h.store.loadEpisode(s)
        await h.store.loadEpisode(s)

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "results held (ready with a generation) are not fetched again")
    }

    // MARK: - loadEpisode(fresh:) (the re-read while a re-run is pending)

    /// The ready fixture, with the re-run flag set the way the server sets it while one is pending.
    private func readyState(retrying: Bool) throws -> UltraEpisodeState {
        var ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        ready.topicsRetrying = retrying
        return ready
    }

    func test_loadEpisode_fresh_readsAgainAHeldResult_andTheNewAnswerReplacesIt() async throws {
        let h = try makeHarness()
        let s = try subject()
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: try readyState(retrying: true), retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s)?.topicsRetrying, true, "precondition: the held result says a re-run is pending")

        let settled = try readyState(retrying: false)
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: settled, retryAfterSec: nil)))
        await h.store.loadEpisode(s, fresh: true)

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 2, "fresh: true asks again although the results are held")
        XCTAssertEqual(h.store.episode(for: s), settled, "the answer with topicsRetrying gone replaces the held one")
        XCTAssertEqual(h.store.episode(for: s)?.topicsRetrying, false)
        XCTAssertEqual(h.store.episodes[.audio(feedKey: Self.feedKey, url: Self.readyAudio)], settled,
                       "and under the audio key too")
    }

    func test_loadEpisode_withoutFresh_doesNotReadAgain_andKeepsTheHeldResult() async throws {
        let h = try makeHarness()
        let s = try subject()
        let retrying = try readyState(retrying: true)
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: retrying, retryAfterSec: nil)))
        await h.store.loadEpisode(s)

        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: try readyState(retrying: false), retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        await h.store.loadEpisode(s, fresh: false)

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "the default and an explicit fresh: false both leave held results alone")
        XCTAssertEqual(h.store.episode(for: s), retrying, "the held result is untouched")
    }

    /// The sync contract client duty 2 reverses what this test once pinned: `404 not_unlocked` for an episode
    /// held as unlocked means this account no longer holds the unlock (a purge, here or on another device), so its results go.
    func test_loadEpisode_fresh_aNilAnswer_dropsTheHeldResult() async throws {
        let h = try makeHarness()
        let s = try subject()
        let held = try readyState(retrying: true)
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: held, retryAfterSec: nil)))
        await h.store.loadEpisode(s)

        await h.fake.script(episode: .success(nil))   // 404 not_unlocked
        await h.store.loadEpisode(s, fresh: true)

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 2, "precondition: the fresh read was made")
        XCTAssertNil(h.store.episode(for: s), "an unlock the server no longer holds for the account is not shown")
    }

    func test_loadEpisode_fresh_sendsNothing_whenTheStoreIsNotEnabled() async throws {
        let h = try makeHarness(enabled: false)
        XCTAssertFalse(h.store.isEnabled, "precondition")

        await h.store.loadEpisode(try subject(), fresh: true)

        let calls = await h.fake.calls
        XCTAssertEqual(calls, [], "the dark gate holds for a fresh read too")
    }

    /// The sheet draws results only from a store that is enabled AND holds them (`EpisodeDetailSheet.ultraResults(for:)`). This is
    /// the other half of that gate on the real store: turning Ultra off empties what it held, so a sheet that is still open
    /// finds nothing to draw, and a fresh read after that sends nothing.
    func test_aDisabledStore_holdsNoResults_andAFreshReadAfterItSendsNothing() async throws {
        let h = try makeHarness()
        let s = try subject()
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: try readyState(retrying: true), retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        XCTAssertNotNil(h.store.episode(for: s), "precondition: the enabled store holds the results")

        h.store.disable()

        XCTAssertFalse(h.store.isEnabled)
        XCTAssertNil(h.store.episode(for: s), "nothing is left to draw once Ultra is off")
        await h.store.loadEpisode(s, fresh: true)
        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "and the re-read of a sheet that is still open sends nothing")
    }

    func test_loadEpisode_fresh_joinsTheReadAlreadyInFlight() async throws {
        let h = try makeHarness()
        let s = try subject()
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: try readyState(retrying: true), retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        await h.fake.hold(.episode)
        let store = h.store

        let first = Task { await store.loadEpisode(s, fresh: true) }
        await waitForCalls(h.fake, .episode, times: 2)
        let second = Task { await store.loadEpisode(s, fresh: true) }
        await settle()
        await h.fake.release(.episode)
        await first.value
        await second.value

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 2, "two concurrent fresh reads of one episode make one request")
    }

    func test_loadEpisode_aNilAnswer_storesNothing() async throws {
        let h = try makeHarness()
        await h.fake.script(episode: .success(nil))   // 404 not_unlocked: the client returns nil

        let s = try subject()

        await h.store.loadEpisode(s)

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "precondition: the read was made")
        XCTAssertTrue(h.store.episodes.isEmpty)
        XCTAssertTrue(h.store.aliases.isEmpty)
    }

    func test_loadEpisode_joinsTheReadAlreadyInFlight() async throws {
        let h = try makeHarness()
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))
        await h.fake.hold(.episode)
        let store = h.store
        let s = try subject()

        let first = Task { await store.loadEpisode(s) }
        await waitForCalls(h.fake, .episode)
        let second = Task { await store.loadEpisode(s) }
        await settle()
        await h.fake.release(.episode)
        await first.value
        await second.value

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "two concurrent loadEpisode calls for one episode make one request")
        XCTAssertEqual(store.episode(for: s), ready)
    }

    func test_loadEpisode_aProcessingAnswer_adoptsTheRetryAfterOrTheDefaultPace() async throws {
        let rows: [(name: String, retryAfter: Int?, expected: Int)] = [
            ("the server's Retry-After", 20, 20),
            ("no header: the default processing pace", nil, UltraPolling.defaultProcessingSec),
        ]
        for row in rows {
            let h = try makeHarness()
            let processing = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
            await h.fake.script(episode: .success(UltraEpisodeAnswer(state: processing, retryAfterSec: row.retryAfter)))
            let s = try subject(guid: "ep-411", audio: Self.processingAudio)

            await h.store.loadEpisode(s)

            XCTAssertEqual(h.store.episode(for: s), processing, "[\(row.name)]")
            XCTAssertEqual(h.store.pollAfterSec, row.expected, "[\(row.name)]")
        }
    }

    // MARK: - Aliases

    func test_alias_aRowThatSentOnlyAnEnclosure_findsTheEntryKeptUnderTheGuid() async throws {
        let h = try makeHarness()
        // The row has no guid; the server resolved one and states no enclosure of its own.
        let resolved = makeState("ep-412", nil, .ready, generation: 1)
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: resolved, retryAfterSec: nil)))
        let row = try subject(guid: nil, audio: Self.readyAudio)
        let rowKey = UltraEpisodeKey.audio(feedKey: Self.feedKey, url: Self.readyAudio)
        let guidKey = UltraEpisodeKey.guid(feedKey: Self.feedKey, guid: "ep-412")

        await h.store.loadEpisode(row)

        XCTAssertEqual(h.store.aliases, [rowKey: guidKey])
        XCTAssertNil(h.store.episodes[rowKey], "an alias, not a copy: a copy would freeze")
        XCTAssertEqual(h.store.episode(for: row), resolved)

        // A later read of the server's entry shows through the alias.
        let later = UltraFeedEpisodes(following: false, episodes: [makeState("ep-412", nil, .processing)],
                                      feed: UltraFeedInfo(supported: true, reason: nil))
        await h.fake.script(feedEpisodes: .success(later))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        XCTAssertEqual(h.store.episode(for: row)?.state, .processing, "the aliased row follows the server's entry")
    }

    func test_alias_aRotatedEnclosure_resolvesThroughTheGuidKey_andThroughTheAliasForARowWithoutAGuid() async throws {
        let h = try makeHarness()
        let old = "https://cdn.example.com/412.mp3?token=old"
        let rotated = "https://cdn.example.com/412.mp3?token=new"
        let resolved = makeState("ep-412", old, .ready, generation: 1)   // the server's enclosure is the address at its last feed read
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: resolved, retryAfterSec: nil)))

        // 1. A row with the guid and the old address: both its keys are the server's, so nothing is aliased.
        let withBothKeys = try subject(guid: "ep-412", audio: old)
        await h.store.loadEpisode(withBothKeys)
        XCTAssertTrue(h.store.aliases.isEmpty, "the answer carries the row's own keys")

        // 2. The same guid under the rotated address finds the entry through its guid key, with no request.
        XCTAssertEqual(h.store.episode(for: try subject(guid: "ep-412", audio: rotated)), resolved)

        // 3. A row with only the rotated address has nothing that links it yet; asking links it through an alias.
        let rotatedOnly = try subject(guid: nil, audio: rotated)
        XCTAssertNil(h.store.episode(for: rotatedOnly), "precondition: nothing links the rotated address")
        await h.store.loadEpisode(rotatedOnly)
        XCTAssertEqual(h.store.aliases, [.audio(feedKey: Self.feedKey, url: rotated): .guid(feedKey: Self.feedKey, guid: "ep-412")])
        XCTAssertEqual(h.store.episode(for: rotatedOnly), resolved)
        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 2, "step 2 made no request")
    }

    // MARK: - The read model dies with the epoch

    func test_disable_emptiesTheReadModel_onEveryTriggerThatDisablesTheStore() async throws {
        enum Trigger: CaseIterable { case accountChanged, signedOut, advisoryRevoked }
        for trigger in Trigger.allCases {
            let h = try makeHarness()
            let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
            await h.fake.script(feedEpisodes: .success(feedAnswer),
                                episode: .success(UltraEpisodeAnswer(state: makeState("ep-412", nil, .ready, generation: 1), retryAfterSec: nil)))
            await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
            let row = try subject(guid: nil, audio: Self.readyAudio)
            await h.store.loadEpisode(row)
            XCTAssertFalse(h.store.feeds.isEmpty, "[\(trigger)] precondition")
            XCTAssertFalse(h.store.episodes.isEmpty, "[\(trigger)] precondition")
            XCTAssertFalse(h.store.aliases.isEmpty, "[\(trigger)] precondition")

            switch trigger {
            case .accountChanged: h.store.accountDidChange(to: "someone.else@example.com")
            case .signedOut: h.store.accountDidChange(to: nil)
            case .advisoryRevoked: h.store.advisoryDidChange(isUltra: false, account: Self.account)
            }

            XCTAssertTrue(h.store.feeds.isEmpty, "[\(trigger)] feeds")
            XCTAssertTrue(h.store.episodes.isEmpty, "[\(trigger)] episodes")
            XCTAssertTrue(h.store.aliases.isEmpty, "[\(trigger)] aliases vanish with the epoch")
        }
    }

    // MARK: - unlock: the answer

    func test_unlock_sendsBothKeys_storesTheAnswer_adoptsThePace_andKicksTheScheduler() async throws {
        let rows: [(name: String, fixture: String, guid: String, audio: String, retryAfter: Int?, expectedPace: Int?)] = [
            ("processing, with the header", "ultra-episode-processing-response", "ep-411", Self.processingAudio, 20, 20),
            ("processing, no header", "ultra-episode-processing-response", "ep-411", Self.processingAudio, nil, UltraPolling.defaultProcessingSec),
            ("ready at once (already processed)", "ultra-episode-ready-response", "ep-412", Self.readyAudio, nil, nil),
        ]
        for row in rows {
            let h = try makeHarness()
            let answer = try fixture(UltraEpisodeState.self, row.fixture)
            await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: answer, retryAfterSec: row.retryAfter)))
            let s = try subject(guid: row.guid, audio: row.audio)
            let key = try XCTUnwrap(s.keys.first)
            let kicksBefore = h.scheduler.kickCount

            await h.store.unlock(s)

            let calls = await h.fake.calls
            var expectedCalls: [FakeUltraAPI.Call] = [.unlock(feedUrl: Self.feedUrl, guid: row.guid, enclosureUrl: row.audio)]
            if row.fixture == "ultra-episode-ready-response" {
                expectedCalls.append(.episode(feedUrl: Self.feedUrl, guid: row.guid, enclosureUrl: row.audio))
            }
            XCTAssertEqual(calls, expectedCalls, row.fixture == "ultra-episode-ready-response"
                           ? "[\(row.name)] both keys go on the wire, and a ready answer is read again for its ratings (trap 1)"
                           : "[\(row.name)] both keys go on the wire")
            let expected = UltraAttempt(submitting: false, refusal: nil, answer: answer)
            XCTAssertEqual(h.store.attempts[key], expected, "[\(row.name)] the attempt holds the answer and is no longer submitting")
            XCTAssertEqual(h.store.attempt(for: s), expected, "[\(row.name)] attempt(for:) reads the subject's first key")
            XCTAssertEqual(h.store.episode(for: s), answer, "[\(row.name)] the answer is indexed")
            XCTAssertEqual(h.store.pollAfterSec, row.expectedPace, "[\(row.name)]")
            XCTAssertEqual(h.scheduler.kickCount, kicksBefore + 1, "[\(row.name)] an unlock that resolved kicks the scheduler")
        }
    }

    func test_unlock_ignoresASecondActivation_whileTheFirstIsSubmitting() async throws {
        let h = try makeHarness()
        let answer = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: answer, retryAfterSec: 15)))
        await h.fake.hold(.unlock)
        let store = h.store
        let s = try subject(guid: "ep-411", audio: Self.processingAudio)
        let key = try XCTUnwrap(s.keys.first)

        let first = Task { await store.unlock(s) }
        await waitForCalls(h.fake, .unlock)
        XCTAssertEqual(store.attempts[key]?.submitting, true, "precondition: the first activation is in flight")
        // A Task, never a bare `await`: with the guard gone the second activation would park on the held fake and the test
        // would deadlock instead of failing (found by a mutation check).
        let second = Task { await store.unlock(s) }
        await settle()
        await h.fake.release(.unlock)
        await first.value
        await second.value

        let count = await h.fake.callCount(.unlock)
        XCTAssertEqual(count, 1, "a second activation while submitting sends nothing and spends nothing")
        XCTAssertEqual(store.attempts[key]?.submitting, false)

        // The bystander: once the first has finished, the key is free again.
        await store.unlock(s)
        let after = await h.fake.callCount(.unlock)
        XCTAssertEqual(after, 2)
    }

    // MARK: - unlock: an epoch that changes while the call is in flight

    func test_unlock_dropsTheAnswer_whenTheEpochChangesWhileItIsInFlight() async throws {
        enum Change: CaseIterable { case signedOut, sessionReverified }
        for change in Change.allCases {
            let h = try makeHarness()
            let answer = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
            await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: answer, retryAfterSec: 15)))
            await h.fake.hold(.unlock)
            let store = h.store
            let s = try subject(guid: "ep-411", audio: Self.processingAudio)
            let key = try XCTUnwrap(s.keys.first)

            let unlock = Task { await store.unlock(s) }
            await waitForCalls(h.fake, .unlock)
            XCTAssertEqual(store.attempts[key]?.submitting, true, "[\(change)] precondition: in flight")
            switch change {
            case .signedOut:
                store.accountDidChange(to: nil)
                XCTAssertTrue(store.attempts.isEmpty, "[\(change)] disable() emptied the attempts at once")
            case .sessionReverified:
                // The store stays enabled and the epoch moves on: nothing empties the attempts.
                store.advisoryDidChange(isUltra: true, account: Self.account)
                XCTAssertEqual(store.attempts[key]?.submitting, true, "[\(change)] precondition: the marker is still there")
            }
            let kicksBefore = h.scheduler.kickCount
            await h.fake.release(.unlock)
            await unlock.value

            XCTAssertTrue(store.episodes.isEmpty, "[\(change)] the answer belongs to an older epoch and is dropped")
            XCTAssertTrue(store.aliases.isEmpty, "[\(change)]")
            XCTAssertNil(store.pollAfterSec, "[\(change)]")
            XCTAssertEqual(h.scheduler.kickCount, kicksBefore, "[\(change)] a dropped answer kicks nothing")
            switch change {
            case .signedOut:
                XCTAssertTrue(store.attempts.isEmpty, "[\(change)] the dropped call must not put its marker back")
            case .sessionReverified:
                XCTAssertEqual(store.attempts[key]?.submitting, false,
                               "[\(change)] the call releases its own marker, or the card would work forever and every later tap would be ignored")
                XCTAssertNil(store.attempts[key]?.refusal, "[\(change)] a dropped call is not a refusal")
            }
        }
    }

    // MARK: - unlock: refusals

    func test_unlock_aRefusal_isStoredOnTheAttempt_andTheAllowanceBalanceIsAdopted() async throws {
        let allowance = UltraCreditsRefusal(try refusalInfo("credits_exhausted"))
        XCTAssertEqual(allowance.balance, 12, "precondition: the fixture's refusal states balance 12")
        let rows: [(name: String, error: any Error, refusal: UltraAttemptRefusal, balance: Double, kicks: Bool)] = [
            ("a reason the server gave", UltraRefusal(status: 422, reason: "private_feed"), .reason("private_feed"), 1934, true),
            ("the allowance", YourPodsProError.ultraCreditsExhausted(allowance), .allowance(allowance), 12, true),
            ("a transport failure", YourPodsProError.connectionFailed(host: "feeds.example.com", reason: "offline"), .reason(nil), 1934, false),
            ("a server error", YourPodsProError.serverError(500), .reason(nil), 1934, false),
        ]
        for row in rows {
            let h = try makeHarness()
            try await seedRefresh(h)
            let seeded = h.store.episodes   // the refresh merged the fixture's four request rows
            XCTAssertEqual(seeded.count, 8, "precondition: four rows, each under its guid key and its audio key")
            await h.fake.script(unlock: .failure(row.error))
            let s = try subject()
            let key = try XCTUnwrap(s.keys.first)
            let kicksBefore = h.scheduler.kickCount

            await h.store.unlock(s)

            XCTAssertEqual(h.store.attempts[key], UltraAttempt(submitting: false, refusal: row.refusal, answer: nil), "[\(row.name)]")
            XCTAssertEqual(h.store.episodes, seeded, "[\(row.name)] a refusal changes no episode")
            XCTAssertEqual(h.store.credits?.balance, row.balance, "[\(row.name)] only the allowance refusal moves the balance")
            XCTAssertTrue(h.store.isEnabled, "[\(row.name)] none of these disables Ultra")
            XCTAssertEqual(h.scheduler.kickCount, kicksBefore + (row.kicks ? 1 : 0),
                           "[\(row.name)] a refusal is an answer (the balance may have moved); a transport failure is not")
        }
    }

    func test_unlock_aServerRateLimit_releasesTheAttempt_recordsTheGenericFailure_andDoesNotKick() async throws {
        let h = try makeHarness()
        await h.fake.script(unlock: .failure(YourPodsProError.rateLimited(retryAfterSec: 60)))
        let s = try subject()
        let key = try XCTUnwrap(s.keys.first)
        let kicksBefore = h.scheduler.kickCount

        await h.store.unlock(s)

        XCTAssertEqual(h.store.rateLimitedUntil, h.world.now.addingTimeInterval(60))
        XCTAssertEqual(h.store.attempts[key], UltraAttempt(submitting: false, refusal: .reason(nil), answer: nil),
                       "a 429 on an unlock reads as the generic failed card, neither a stuck spinner nor a silent one")
        XCTAssertEqual(h.scheduler.kickCount, kicksBefore, "the scheduler's next ask must wait out the limit")
        await h.store.unlock(s)
        let count = await h.fake.callCount(.unlock)
        XCTAssertEqual(count, 1, "the refused call is not retried by the app, and the limit blocks the next tap")
    }

    func test_unlock_sendsNothing_whileOfflineOrRateLimited_andWorksAgainAfterwards() async throws {
        enum Block: CaseIterable { case offline, rateLimited }
        for block in Block.allCases {
            let h = try makeHarness()
            let answer = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
            await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: answer, retryAfterSec: 15)))
            let s = try subject(guid: "ep-411", audio: Self.processingAudio)
            switch block {
            case .offline:
                h.world.connected = false
            case .rateLimited:
                h.store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: h.store.epoch)
                XCTAssertTrue(h.store.isRateLimited, "[\(block)] precondition")
            }

            await h.store.unlock(s)

            var count = await h.fake.callCount(.unlock)
            XCTAssertEqual(count, 0, "[\(block)] sends nothing")
            XCTAssertTrue(h.store.attempts.isEmpty, "[\(block)] and records no attempt")

            // The bystander: when the block ends, the same call goes through.
            switch block {
            case .offline: h.world.connected = true
            case .rateLimited: h.world.now = h.world.now.addingTimeInterval(61)
            }
            await h.store.unlock(s)
            count = await h.fake.callCount(.unlock)
            XCTAssertEqual(count, 1, "[\(block)] works again afterwards")
        }
    }

    func test_unlock_aTierRefusal_disablesTheStore_andLeavesNothingBehind() async throws {
        let h = try makeHarness()
        let tierRefusal = try refusalInfo("ultra_required")
        await h.fake.script(unlock: .failure(YourPodsProError.ultraRequired(tierRefusal)))
        let s = try subject()
        let kicksBefore = h.scheduler.kickCount

        await h.store.unlock(s)

        XCTAssertFalse(h.store.isEnabled, "the Ultra 402 disables the store")
        XCTAssertTrue(h.store.attempts.isEmpty, "the failed call must not put its marker back after disable() emptied the attempts")
        XCTAssertEqual(h.scheduler.kickCount, kicksBefore, "a disabled store does not ask again")
    }

    // MARK: - setFollowing: the answer

    func test_setFollowing_on_storesTheServersFollow_flipsTheFeedRead_andKicksTheScheduler() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
        try await seedRefresh(h)
        let notFollowing = UltraFeedEpisodes(following: false, episodes: [], feed: UltraFeedInfo(supported: true, reason: nil))
        await h.fake.script(feedEpisodes: .success(notFollowing))
        await h.store.loadFeed(feedUrl: Self.thirdFeedUrl, fresh: false)
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.thirdFeedUrl)?.following, false, "precondition")
        let answer = UltraFollow(feedUrl: Self.thirdFeedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_100), pausedSince: nil)
        await h.fake.script(follow: .success(answer))
        let kicksBefore = h.scheduler.kickCount

        await h.store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true)

        let calls = await h.fake.calls.filter { $0.method == .follow }
        XCTAssertEqual(calls, [.follow(feedUrl: Self.thirdFeedUrl)])
        XCTAssertEqual(h.store.follows.map(\.feedUrl), [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
        XCTAssertEqual(h.store.follows.last, answer, "the answer replaces nothing and joins the list as the server sent it")
        XCTAssertTrue(h.store.isFollowing(feedUrl: Self.thirdFeedUrl))
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.thirdFeedUrl)?.following, true, "the feed read follows the answer")
        XCTAssertTrue(h.store.followBusy.isEmpty)
        XCTAssertTrue(h.store.followRefusal.isEmpty)
        XCTAssertEqual(h.scheduler.kickCount, kicksBefore + 1)
    }

    func test_aFollow_keepsTheFeedReadsShowcaseFlag() async throws {
        let h = try makeHarness()
        let showcaseFeed = UltraFeedEpisodes(following: false, episodes: [], feed: UltraFeedInfo(supported: true, reason: nil), showcase: true)
        await h.fake.script(feedEpisodes: .success(showcaseFeed))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: false)
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.feedUrl)?.showcase, true, "precondition")
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.feedUrl)?.following, false, "precondition")
        await h.fake.script(follow: .success(UltraFollow(feedUrl: Self.feedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_100), pausedSince: nil)))

        await h.store.setFollowing(feedUrl: Self.feedUrl, on: true)

        XCTAssertEqual(h.store.feed(forFeedUrl: Self.feedUrl)?.showcase, true, "a follow changes `following`, never `showcase`")
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.feedUrl)?.following, true)
    }

    func test_setFollowing_on_replacesTheFollowItAlreadyHolds_inPlace() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl])
        try await seedRefresh(h)
        let answer = UltraFollow(feedUrl: Self.feedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_200), pausedSince: nil)
        await h.fake.script(follow: .success(answer))

        await h.store.setFollowing(feedUrl: Self.feedUrl, on: true)

        XCTAssertEqual(h.store.follows.count, 2, "following again is idempotent: one entry per feed key")
        XCTAssertEqual(h.store.follows.first, answer, "replaced in place, order kept")
        XCTAssertEqual(h.store.follows.last?.feedUrl, Self.otherFeedUrl, "bystander: the other follow is untouched")
    }

    func test_setFollowing_off_removesTheFollow_whetherOrNotTheServerRemovedAnything() async throws {
        for removed in [true, false] {
            let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl])
            try await seedRefresh(h)
            let following = UltraFeedEpisodes(following: true, episodes: [], feed: UltraFeedInfo(supported: true, reason: nil))
            await h.fake.script(feedEpisodes: .success(following), unfollow: .success(removed))
            await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: false)
            let kicksBefore = h.scheduler.kickCount

            await h.store.setFollowing(feedUrl: Self.feedUrl, on: false)

            let calls = await h.fake.calls.filter { $0.method == .unfollow }
            XCTAssertEqual(calls, [.unfollow(feedUrl: Self.feedUrl)], "[removed: \(removed)]")
            XCTAssertEqual(h.store.follows.map(\.feedUrl), [Self.otherFeedUrl],
                           "[removed: \(removed)] `removed: false` still removes the local follow: there was nothing to remove")
            XCTAssertFalse(h.store.isFollowing(feedUrl: Self.feedUrl), "[removed: \(removed)]")
            XCTAssertEqual(h.store.feed(forFeedUrl: Self.feedUrl)?.following, false, "[removed: \(removed)]")
            XCTAssertEqual(h.scheduler.kickCount, kicksBefore + 1, "[removed: \(removed)]")
        }
    }

    func test_setFollowing_isNotOptimistic_andIgnoresASecondActivationWhileOutstanding() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
        try await seedRefresh(h)
        let answer = UltraFollow(feedUrl: Self.thirdFeedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_100), pausedSince: nil)
        await h.fake.script(follow: .success(answer))
        await h.fake.hold(.follow)
        let store = h.store

        let first = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
        await waitForCalls(h.fake, .follow)
        XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "busy while the answer is outstanding")
        XCTAssertFalse(store.isFollowing(feedUrl: Self.thirdFeedUrl), "the toggle shows what the server last said, never the tap")
        // Tasks, never bare `await`s: with the guard gone the second activation would park on the held fake and the test
        // would deadlock instead of failing (found by a mutation check).
        let again = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }       // a second activation
        let opposite = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: false) }   // and the opposite one
        await settle()
        await h.fake.release(.follow)
        await first.value
        await again.value
        await opposite.value

        let follows = await h.fake.callCount(.follow)
        let unfollows = await h.fake.callCount(.unfollow)
        XCTAssertEqual(follows, 1, "a second activation while busy sends nothing")
        XCTAssertEqual(unfollows, 0)
        XCTAssertTrue(store.isFollowing(feedUrl: Self.thirdFeedUrl), "flipped when the answer arrived")
        XCTAssertTrue(store.followBusy.isEmpty)
    }

    // MARK: - setFollowing: refusals

    func test_setFollowing_aRefusal_isStoredUnderTheFeedKey_andLeavesFollowsAlone() async throws {
        let generic = UltraStore.genericFailureReason
        let rows: [(name: String, error: any Error, reason: String, limited: Bool)] = [
            ("follow_limit", UltraRefusal(status: 422, reason: "follow_limit"), "follow_limit", false),
            ("private_feed", UltraRefusal(status: 422, reason: "private_feed"), "private_feed", false),
            ("feed_unreachable", UltraRefusal(status: 502, reason: "feed_unreachable"), "feed_unreachable", false),
            ("a transport failure", YourPodsProError.connectionFailed(host: "feeds.example.com", reason: "offline"), generic, false),
            ("a server error", YourPodsProError.serverError(500), generic, false),
            ("the plain-text 429", YourPodsProError.rateLimited(retryAfterSec: 60), generic, true),
        ]
        for row in rows {
            let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
            try await seedRefresh(h)
            let seeded = h.store.follows
            await h.fake.script(follow: .failure(row.error))
            let kicksBefore = h.scheduler.kickCount

            await h.store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true)

            XCTAssertEqual(h.store.followRefusal, [Self.thirdFeedKey: row.reason], "[\(row.name)]")
            XCTAssertEqual(h.store.follows, seeded, "[\(row.name)] a refusal changes no follow")
            XCTAssertTrue(h.store.followBusy.isEmpty, "[\(row.name)]")
            XCTAssertEqual(h.store.rateLimitedUntil != nil, row.limited, "[\(row.name)]")
            XCTAssertEqual(h.scheduler.kickCount, kicksBefore, "[\(row.name)] a follow that did not change asks for nothing")
        }
    }

    func test_setFollowing_theNextTapClearsThePreviousRefusal() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
        try await seedRefresh(h)
        await h.fake.script(follow: .failure(UltraRefusal(status: 422, reason: "follow_limit")))
        await h.store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true)
        XCTAssertEqual(h.store.followRefusal[Self.thirdFeedKey], "follow_limit", "precondition")

        let answer = UltraFollow(feedUrl: Self.thirdFeedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_100), pausedSince: nil)
        await h.fake.script(follow: .success(answer))
        await h.fake.hold(.follow)
        let store = h.store
        let second = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
        await waitForCalls(h.fake, .follow, times: 2)

        XCTAssertNil(store.followRefusal[Self.thirdFeedKey], "cleared by the next tap for that feed, not only by its success")
        await h.fake.release(.follow)
        await second.value
        XCTAssertTrue(store.followRefusal.isEmpty)
    }

    func test_setFollowing_sendsNothing_whileOfflineRateLimitedOrWithoutAFeedKey() async throws {
        enum Block: CaseIterable { case offline, rateLimited, notAFeedUrl }
        for block in Block.allCases {
            let h = try makeHarness(library: [Self.feedUrl, Self.thirdFeedUrl])
            let answer = UltraFollow(feedUrl: Self.thirdFeedUrl, createdAt: nil, pausedSince: nil)
            await h.fake.script(follow: .success(answer))
            var target = Self.thirdFeedUrl
            switch block {
            case .offline: h.world.connected = false
            case .rateLimited: h.store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: h.store.epoch)
            case .notAFeedUrl: target = "example.com/feed"
            }

            await h.store.setFollowing(feedUrl: target, on: true)

            var count = await h.fake.callCount(.follow)
            XCTAssertEqual(count, 0, "[\(block)] sends nothing")
            XCTAssertTrue(h.store.followBusy.isEmpty, "[\(block)]")
            XCTAssertTrue(h.store.followRefusal.isEmpty, "[\(block)] a tap that sent nothing is not a refusal")

            // The bystander: when the block ends, the same tap goes through.
            switch block {
            case .offline: h.world.connected = true
            case .rateLimited: h.world.now = h.world.now.addingTimeInterval(61)
            case .notAFeedUrl: target = Self.thirdFeedUrl
            }
            await h.store.setFollowing(feedUrl: target, on: true)
            count = await h.fake.callCount(.follow)
            XCTAssertEqual(count, 1, "[\(block)] works afterwards")
        }
    }

    func test_setFollowing_dropsTheAnswer_whenTheEpochChangesWhileItIsInFlight() async throws {
        enum Change: CaseIterable { case signedOut, sessionReverified }
        for change in Change.allCases {
            let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
            try await seedRefresh(h)
            let seeded = h.store.follows
            let answer = UltraFollow(feedUrl: Self.thirdFeedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_100), pausedSince: nil)
            await h.fake.script(follow: .success(answer))
            await h.fake.hold(.follow)
            let store = h.store

            let follow = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
            await waitForCalls(h.fake, .follow)
            XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "[\(change)] precondition: in flight")
            switch change {
            case .signedOut:
                store.accountDidChange(to: nil)
                XCTAssertTrue(store.followBusy.isEmpty, "[\(change)] disable() emptied the busy set at once")
            case .sessionReverified:
                store.advisoryDidChange(isUltra: true, account: Self.account)
                XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "[\(change)] precondition: the marker is still there")
            }
            let kicksBefore = h.scheduler.kickCount
            await h.fake.release(.follow)
            await follow.value

            XCTAssertTrue(store.followBusy.isEmpty, "[\(change)] a dropped call leaves the control usable")
            XCTAssertTrue(store.followRefusal.isEmpty, "[\(change)]")
            XCTAssertEqual(h.scheduler.kickCount, kicksBefore, "[\(change)]")
            if change == .sessionReverified {
                XCTAssertEqual(store.follows, seeded, "[\(change)] the answer belonged to an older epoch and is dropped")
            }
        }
    }

    func test_setFollowing_aTierRefusal_disablesTheStore() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.thirdFeedUrl])
        let tierRefusal = try refusalInfo("ultra_required")
        await h.fake.script(follow: .failure(YourPodsProError.ultraRequired(tierRefusal)))

        await h.store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true)

        XCTAssertFalse(h.store.isEnabled, "the Ultra 402 disables the store on the follow route too")
        XCTAssertTrue(h.store.followBusy.isEmpty)
        XCTAssertTrue(h.store.followRefusal.isEmpty, "a disabling 402 is not a refusal line: the section disappears")
    }

    // MARK: - isFollowing

    func test_isFollowing_matchesByFeedKey() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl])
        try await seedRefresh(h)
        let rows: [(url: String, expected: Bool)] = [
            (Self.feedUrl, true),
            ("HTTPS://Feeds.Example.com:443/show.xml/", true),
            ("  https://feeds.example.com/show.xml#frag \n", true),
            (Self.otherFeedUrl, true),               // a paused follow is still a follow
            (Self.thirdFeedUrl, false),
            ("example.com/feed", false),             // no feed key
            ("", false),
        ]
        for row in rows {
            XCTAssertEqual(h.store.isFollowing(feedUrl: row.url), row.expected, row.url)
        }
    }

    // MARK: - isInLibrary, follow and the library index

    func test_isInLibrary_andFollow_matchAnySpellingOfTheFeedUrl() async throws {
        let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl])
        try await seedRefresh(h)
        let spellings = ["http://FEEDS.example.com/show.xml/", "HTTPS://Feeds.Example.com:443/show.xml", "  https://feeds.example.com/show.xml#frag \n"]
        for spelling in spellings {
            XCTAssertTrue(h.store.isInLibrary(feedUrl: spelling), spelling)
            XCTAssertEqual(h.store.follow(feedUrl: spelling)?.feedUrl, Self.feedUrl, spelling)
        }
        XCTAssertTrue(h.store.isInLibrary(feedUrl: Self.otherFeedUrl))
        XCTAssertNotNil(h.store.follow(feedUrl: Self.otherFeedUrl)?.pausedSince, "the follows entry carries pausedSince")
        XCTAssertFalse(h.store.isInLibrary(feedUrl: Self.thirdFeedUrl), "a feed the library does not hold")
        XCTAssertNil(h.store.follow(feedUrl: Self.thirdFeedUrl), "and no follow")
        for unusable in ["", "example.com/feed", "not a url"] {
            XCTAssertFalse(h.store.isInLibrary(feedUrl: unusable), "[\(unusable)] has no feed key")
            XCTAssertNil(h.store.follow(feedUrl: unusable), "[\(unusable)] has no feed key")
        }
    }

    /// One index, feed key to title, built from the live library each time it is asked for. A library that lists a feed twice (two
    /// spellings of one address) does not trap the dictionary, and the first entry's title wins.
    func test_libraryIndex_isKeyedByFeedKey_andSurvivesTwoSpellingsOfOneFeed() throws {
        let h = try makeHarness(library: [])
        h.world.library = [
            UltraLibraryEntry(url: Self.feedUrl, title: "First"),
            UltraLibraryEntry(url: "http://FEEDS.example.com/show.xml/", title: "Second"),
            UltraLibraryEntry(url: Self.otherFeedUrl, title: "Other"),
            UltraLibraryEntry(url: "no key here", title: "Unkeyed"),
        ]
        XCTAssertEqual(h.store.libraryIndex(), [Self.feedKey: "First", "feeds.example.com/other.xml": "Other"])
        XCTAssertTrue(h.store.isInLibrary(feedUrl: Self.feedUrl))
        h.world.library = []
        XCTAssertTrue(h.store.libraryIndex().isEmpty, "the live library is read each time: a show removed elsewhere leaves it")
        XCTAssertFalse(h.store.isInLibrary(feedUrl: Self.feedUrl))
    }

    /// Characterization row, exempt from the failing-first rule: `setFollowing` never consults the library, so this passes before the task's
    /// implementation. It pins that nothing later adds a library check to the off path, which would strand a follow on the server for a
    /// show that left the library on another device. Mutation check before the commit: a library guard on the off path made it fail.
    func test_EDGE_switchingOff_aFeedThatLeftTheLibrary_stillSendsTheDelete() async throws {
        let h = try makeHarness(library: [])
        await h.fake.script(unfollow: .success(true))

        await h.store.setFollowing(feedUrl: Self.feedUrl, on: false)

        let calls = await h.fake.calls.filter { $0.method == .unfollow }
        XCTAssertEqual(calls, [.unfollow(feedUrl: Self.feedUrl)], "the DELETE goes out although the library no longer holds the show")
    }

    // MARK: - The follow state and the attempts die with the epoch

    func test_disable_emptiesAttemptsAndFollowState_onEveryTriggerThatDisablesTheStore() async throws {
        enum Trigger: CaseIterable { case accountChanged, signedOut, advisoryRevoked }
        for trigger in Trigger.allCases {
            let h = try makeHarness(library: [Self.feedUrl, Self.otherFeedUrl, Self.thirdFeedUrl])
            try await seedRefresh(h)
            await h.fake.script(unlock: .failure(UltraRefusal(status: 422, reason: "no_guid")),
                                follow: .failure(UltraRefusal(status: 422, reason: "follow_limit")))
            let s = try subject()
            await h.store.unlock(s)
            await h.store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true)
            XCTAssertFalse(h.store.attempts.isEmpty, "[\(trigger)] precondition")
            XCTAssertFalse(h.store.followRefusal.isEmpty, "[\(trigger)] precondition")

            switch trigger {
            case .accountChanged: h.store.accountDidChange(to: "someone.else@example.com")
            case .signedOut: h.store.accountDidChange(to: nil)
            case .advisoryRevoked: h.store.advisoryDidChange(isUltra: false, account: Self.account)
            }

            XCTAssertTrue(h.store.attempts.isEmpty, "[\(trigger)] attempts")
            XCTAssertTrue(h.store.followBusy.isEmpty, "[\(trigger)] followBusy")
            XCTAssertTrue(h.store.followRefusal.isEmpty, "[\(trigger)] followRefusal")
        }
    }

    // MARK: - A disabled store sends nothing

    func test_everyAction_sendsNothing_whileTheStoreIsDisabled() async throws {
        let h = try makeHarness(enabled: false)
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        let processing = makeState("ep-412", Self.readyAudio, .processing)
        let follow = UltraFollow(feedUrl: Self.feedUrl, createdAt: nil, pausedSince: nil)
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: processing, retryAfterSec: 15)),
                            feedEpisodes: .success(feedAnswer),
                            episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)),
                            follow: .success(follow))
        let s = try subject()

        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        await h.store.loadEpisode(s)
        await h.store.unlock(s)
        await h.store.setFollowing(feedUrl: Self.feedUrl, on: true)
        let before = await h.fake.calls
        XCTAssertEqual(before, [], "with the flag off no action reaches the API")

        // The bystander: enable the store and the same four calls each go through once.
        h.store.advisoryDidChange(isUltra: true, account: Self.account)
        h.store.accountDidChange(to: Self.account)
        XCTAssertTrue(h.store.isEnabled, "precondition")
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        await h.store.loadEpisode(s)
        await h.store.unlock(s)
        await h.store.setFollowing(feedUrl: Self.feedUrl, on: true)
        for method in [FakeUltraAPI.Method.feedEpisodes, .episode, .unlock, .follow] {
            let count = await h.fake.callCount(method)
            XCTAssertEqual(count, 1, "\(method)")
        }
    }

    // MARK: - loadEpisode: an epoch that changes while the read is in flight

    func test_loadEpisode_dropsTheAnswer_whenTheEpochChangesWhileItIsInFlight() async throws {
        enum Change: CaseIterable { case accountChanged, sessionReverified }
        for change in Change.allCases {
            let h = try makeHarness()
            // A row with no guid and an answer with no enclosure: a stored answer would be indexed, aliased and set the pace.
            let processing = makeState("ep-411", nil, .processing)
            await h.fake.script(episode: .success(UltraEpisodeAnswer(state: processing, retryAfterSec: 20)))
            await h.fake.hold(.episode)
            let store = h.store
            let s = try subject(guid: nil, audio: Self.processingAudio)

            let read = Task { await store.loadEpisode(s) }
            await waitForCalls(h.fake, .episode)
            switch change {
            case .accountChanged:
                store.accountDidChange(to: "someone.else@example.com")
            case .sessionReverified:
                // The store stays enabled and nothing is cancelled: only the epoch says this answer is old.
                store.advisoryDidChange(isUltra: true, account: Self.account)
            }
            await h.fake.release(.episode)
            await read.value

            XCTAssertTrue(store.episodes.isEmpty, "[\(change)] an answer to a question asked in an older epoch is dropped")
            XCTAssertTrue(store.aliases.isEmpty, "[\(change)] and aliases nothing")
            XCTAssertNil(store.pollAfterSec, "[\(change)] and sets no pace")
            XCTAssertNil(store.episode(for: s), "[\(change)]")

            if change == .sessionReverified {
                // The bystander: the same read in the new epoch lands, so the empty model above is the drop and not a dead fake.
                await store.loadEpisode(s)
                XCTAssertEqual(store.episode(for: s), processing, "[\(change)] the newer read's answer is stored")
                XCTAssertEqual(store.pollAfterSec, 20, "[\(change)]")
                XCTAssertFalse(store.aliases.isEmpty, "[\(change)]")
            }
        }
    }

    // MARK: - A late call releases only its own marker

    func test_unlock_anOldCallReturningAfterAReEnable_doesNotReleaseTheNewCallsMarker() async throws {
        let h = try makeHarness()
        let answer = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: answer, retryAfterSec: 15)))
        await h.fake.hold(.unlock)
        let store = h.store
        let s = try subject(guid: "ep-411", audio: Self.processingAudio)
        let key = try XCTUnwrap(s.keys.first)

        let old = Task { await store.unlock(s) }
        await waitForCalls(h.fake, .unlock)
        // The session ends and begins again while the old call is out: disable() empties the markers, the store enables in a newer epoch.
        store.disable()
        store.reevaluate()
        XCTAssertTrue(store.isEnabled, "precondition")
        XCTAssertTrue(store.attempts.isEmpty, "precondition: disable() emptied the old marker")
        let new = Task { await store.unlock(s) }
        await waitForCalls(h.fake, .unlock, times: 2)
        XCTAssertEqual(store.attempts[key]?.submitting, true, "precondition: the new call's marker")

        await h.fake.releaseOldest(.unlock)   // the OLD call returns first, while the new one is still outstanding
        await old.value

        XCTAssertEqual(store.attempts[key]?.submitting, true, "the old call must not release a marker that is not its own")
        // Tasks, never bare awaits: with the marker gone the third activation would park on the held fake.
        let third = Task { await store.unlock(s) }
        await settle()
        let whileOutstanding = await h.fake.callCount(.unlock)
        XCTAssertEqual(whileOutstanding, 2, "the second-activation guard still refuses while the new call is outstanding")
        await h.fake.release(.unlock)
        await new.value
        await third.value

        XCTAssertEqual(store.attempts[key], UltraAttempt(submitting: false, refusal: nil, answer: answer),
                       "the new call finished normally and kept its answer")
        let after = await h.fake.callCount(.unlock)
        XCTAssertEqual(after, 2)
    }

    func test_setFollowing_anOldCallReturningAfterAReEnable_doesNotReleaseTheNewCallsBusyMarker() async throws {
        let h = try makeHarness()
        let answer = UltraFollow(feedUrl: Self.thirdFeedUrl, createdAt: Date(timeIntervalSince1970: 1_790_000_100), pausedSince: nil)
        await h.fake.script(follow: .success(answer))
        await h.fake.hold(.follow)
        let store = h.store

        let old = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
        await waitForCalls(h.fake, .follow)
        XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "precondition: the old call is outstanding")
        store.disable()
        store.reevaluate()
        XCTAssertTrue(store.isEnabled, "precondition")
        XCTAssertTrue(store.followBusy.isEmpty, "precondition: disable() emptied the old marker")
        let new = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
        await waitForCalls(h.fake, .follow, times: 2)
        XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "precondition: the new call's marker")

        await h.fake.releaseOldest(.follow)   // the OLD call returns first, while the new one is still outstanding
        await old.value

        XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "the old call must not release a marker that is not its own")
        let third = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
        await settle()
        let whileOutstanding = await h.fake.callCount(.follow)
        XCTAssertEqual(whileOutstanding, 2, "the second-activation guard still refuses while the new call is outstanding")
        await h.fake.release(.follow)
        await new.value
        await third.value

        XCTAssertTrue(store.followBusy.isEmpty, "the new call finished normally")
        XCTAssertEqual(store.follows, [answer], "and its answer is the one stored")
        let after = await h.fake.callCount(.follow)
        XCTAssertEqual(after, 2)
    }

    // MARK: - pollAfterSec: only a processing answer sets it (Decision 5)

    func test_aNonProcessingAnswer_leavesPollAfterSecAlone() async throws {
        enum Path: CaseIterable { case unlock, loadEpisode }
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        let states: [(name: String, state: UltraEpisodeState)] = [
            ("ready", ready),
            ("available", makeState("ep-412", Self.readyAudio, .available)),
            ("failed", makeState("ep-412", Self.readyAudio, .failed)),
        ]
        for path in Path.allCases {
            for retryAfter in [nil, 99] as [Int?] {
                for row in states {
                    let name = "\(path), \(row.name), Retry-After \(retryAfter.map(String.init) ?? "none")"
                    let h = try makeHarness()
                    let processing = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
                    await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: processing, retryAfterSec: 20)))
                    await h.store.unlock(try subject(guid: "ep-411", audio: Self.processingAudio))
                    XCTAssertEqual(h.store.pollAfterSec, 20, "[\(name)] precondition: a processing answer set the pace")

                    let other = try subject(guid: "ep-412", audio: Self.readyAudio)
                    let answer = UltraEpisodeAnswer(state: row.state, retryAfterSec: retryAfter)
                    switch path {
                    case .unlock:
                        await h.fake.script(unlock: .success(answer))
                        await h.store.unlock(other)
                    case .loadEpisode:
                        await h.fake.script(episode: .success(answer))
                        await h.store.loadEpisode(other)
                    }

                    XCTAssertEqual(h.store.episode(for: other), row.state, "[\(name)] precondition: the answer was adopted")
                    XCTAssertEqual(h.store.pollAfterSec, 20, "[\(name)] only a processing answer sets the pace, and only refresh() clears it")
                }
            }
        }
    }

    // MARK: - A failure that arrives in an older epoch

    func test_unlock_aFailureFromAnOlderEpoch_writesNothing_kicksNothing_andReleasesItsMarker() async throws {
        enum Change: CaseIterable { case signedOut, sessionReverified }
        let allowance = UltraCreditsRefusal(try refusalInfo("credits_exhausted"))
        let errors: [(name: String, error: any Error)] = [
            ("a reason the server gave", UltraRefusal(status: 422, reason: "private_feed")),
            ("the allowance", YourPodsProError.ultraCreditsExhausted(allowance)),
            ("a rate limit (recorded only in the epoch it was met)", YourPodsProError.rateLimited(retryAfterSec: 60)),
        ]
        for change in Change.allCases {
            for row in errors {
                let name = "\(change), \(row.name)"
                let h = try makeHarness()
                await h.fake.script(unlock: .failure(row.error))
                await h.fake.hold(.unlock)
                let store = h.store
                let s = try subject()
                let key = try XCTUnwrap(s.keys.first)

                let unlock = Task { await store.unlock(s) }
                await waitForCalls(h.fake, .unlock)
                XCTAssertEqual(store.attempts[key]?.submitting, true, "[\(name)] precondition: in flight")
                switch change {
                case .signedOut:
                    store.accountDidChange(to: nil)
                case .sessionReverified:
                    // The store stays enabled and the epoch moves on: nothing empties the attempts.
                    store.advisoryDidChange(isUltra: true, account: Self.account)
                }
                let kicksBefore = h.scheduler.kickCount
                await h.fake.release(.unlock)
                await unlock.value

                switch change {
                case .signedOut:
                    XCTAssertTrue(store.attempts.isEmpty, "[\(name)] the dropped call must not put a marker or a refusal back")
                case .sessionReverified:
                    XCTAssertEqual(store.attempts[key], UltraAttempt(submitting: false, refusal: nil, answer: nil),
                                   "[\(name)] the marker is released and the old epoch's refusal is not written")
                }
                XCTAssertEqual(h.scheduler.kickCount, kicksBefore,
                               "[\(name)] a refusal that belongs to an older epoch is no reason to ask the server again")
                XCTAssertTrue(store.episodes.isEmpty, "[\(name)]")
                XCTAssertNil(store.rateLimitedUntil, "[\(name)]")
            }
        }
    }

    func test_setFollowing_aFailureFromAnOlderEpoch_writesNothing_andReleasesItsMarker() async throws {
        enum Change: CaseIterable { case signedOut, sessionReverified }
        let errors: [(name: String, error: any Error)] = [
            ("the plain-text 429", YourPodsProError.rateLimited(retryAfterSec: 60)),
            ("a reason the server gave", UltraRefusal(status: 422, reason: "follow_limit")),
            ("a transport failure", YourPodsProError.connectionFailed(host: "feeds.example.com", reason: "offline")),
        ]
        for change in Change.allCases {
            for row in errors {
                let name = "\(change), \(row.name)"
                let h = try makeHarness()
                await h.fake.script(follow: .failure(row.error))
                await h.fake.hold(.follow)
                let store = h.store

                let follow = Task { await store.setFollowing(feedUrl: Self.thirdFeedUrl, on: true) }
                await waitForCalls(h.fake, .follow)
                XCTAssertEqual(store.followBusy, [Self.thirdFeedKey], "[\(name)] precondition: in flight")
                switch change {
                case .signedOut:
                    store.accountDidChange(to: nil)
                case .sessionReverified:
                    store.advisoryDidChange(isUltra: true, account: Self.account)
                }
                let kicksBefore = h.scheduler.kickCount
                await h.fake.release(.follow)
                await follow.value

                XCTAssertTrue(store.followBusy.isEmpty, "[\(name)] the marker is released: the control stays usable")
                XCTAssertTrue(store.followRefusal.isEmpty,
                              "[\(name)] no refusal word is written for the new epoch (the plain-text 429's generic line included)")
                XCTAssertNil(store.rateLimitedUntil, "[\(name)] a limit the old epoch's call met is not adopted")
                XCTAssertTrue(store.follows.isEmpty, "[\(name)]")
                XCTAssertEqual(h.scheduler.kickCount, kicksBefore, "[\(name)]")
            }
        }
    }

    // MARK: - markPlayedLocally

    private static let topic1 = "ultra-topic:6d2f1b4e-0c3a-4f7e-9a1b-5e8c2d7f3a10"       // the server fixture's topic
    private static let topic2 = "ultra-topic:22222222-2222-4222-8222-222222222222"       // added by `topicsState()`, already done
    private static let playedMoment = "ultra-moment:9f2c1e0a-5b7d-4c3e-8a1f-2d6b4e9c7a10"      // inside topic1, made done by `topicsState()`
    private static let secondStandaloneMoment = "ultra-moment:1b6d3f7a-2c4e-4a9b-9d0c-5e8f1a2b3c4d"
    private static let standaloneMoment = "ultra-moment:c7a1e9d2-8f3b-4d6a-b5c0-7e2f9a4d1b6c"

    /// The server's topics fixture with the two rows the "already done" cases need and
    /// that file does not hold: a second topic that is done, and the first moment (the one inside topic1) done.
    /// Left as it is, the file has one topic, no row done, and an episode whose every mark would be a change.
    private func topicsState() throws -> UltraEpisodeState {
        var object = try UltraFixtures.object("ultra-episode-topics-response")
        var topics = try XCTUnwrap(object["topics"] as? [[String: Any]])
        topics.append(["id": Self.topic2, "title": "Who pays for the first plant", "totalSec": 200, "played": true,
                       "parts": [["startSec": 2400, "endSec": 2600]]])
        object["topics"] = topics
        var moments = try XCTUnwrap(object["moments"] as? [[String: Any]])
        moments[0]["played"] = true
        object["moments"] = moments
        return try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// `topicsState()`: two topics (the first not done, the second done), three moments (the first done),
    /// held under the guid key and the audio key of `ep-412`.
    private func loadTopicsEpisode(_ h: Harness) async throws -> (subject: UltraSubject, state: UltraEpisodeState) {
        let state = try topicsState()
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: state, retryAfterSec: nil)))
        let s = try subject()
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s), state, "precondition: the episode is held")
        return (s, state)
    }

    func test_markPlayedLocally_aTopic_setsPlayedOnThatTopicOnly_underEveryKeyTheStateIsHeldBy() async throws {
        let h = try makeHarness()
        let (s, before) = try await loadTopicsEpisode(h)
        XCTAssertEqual(before.topics?.map(\.played), [false, true], "precondition")

        h.store.markPlayedLocally(clipId: Self.topic1)

        let after = try XCTUnwrap(h.store.episode(for: s))
        XCTAssertEqual(after.topics?.map(\.played), [true, true])
        XCTAssertEqual(after.topics?.map(\.id), before.topics?.map(\.id), "nothing else about the topics changed")
        XCTAssertEqual(after.moments, before.moments, "a topic's mark does not touch the moments inside it")
        XCTAssertEqual(h.store.episodes.count, 2, "precondition: the state sits under its guid key and its audio key")
        XCTAssertTrue(h.store.episodes.values.allSatisfy { $0 == after }, "every key sees the new state")
    }

    func test_markPlayedLocally_aMoment_setsPlayedOnThatMomentOnly() async throws {
        let h = try makeHarness()
        let (s, before) = try await loadTopicsEpisode(h)
        XCTAssertEqual(before.moments?.map(\.played), [true, false, false], "precondition")

        h.store.markPlayedLocally(clipId: Self.standaloneMoment)
        h.store.markPlayedLocally(clipId: Self.secondStandaloneMoment)

        let after = try XCTUnwrap(h.store.episode(for: s))
        XCTAssertEqual(after.moments?.map(\.played), [true, true, true])
        XCTAssertEqual(after.topics, before.topics, "a moment's mark does not touch the topics")
    }

    func test_markPlayedLocally_anUnknownId_changesNothing_andNeitherDoesADoneOne() async throws {
        let h = try makeHarness()
        let (_, before) = try await loadTopicsEpisode(h)
        let heldBefore = h.store.episodes

        for id in ["ultra-topic:99999999-9999-4999-8999-999999999999", "ultra-moment:00000000-0000-4000-8000-000000000000",
                   "", Self.topic2, Self.playedMoment] {
            h.store.markPlayedLocally(clipId: id)
        }

        XCTAssertEqual(h.store.episodes, heldBefore, "an id that names nothing held, or something already done, changes no state")
        XCTAssertEqual(h.store.episode(for: try subject()), before)
    }

    func test_markPlayedLocally_alsoMarksTheAnswerAnUnlockCardHolds() async throws {
        let h = try makeHarness()
        let state = try fixture(UltraEpisodeState.self, "ultra-episode-topics-response")
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: state, retryAfterSec: nil)))
        let s = try subject()
        await h.store.unlock(s)
        let key = try XCTUnwrap(s.keys.first)
        XCTAssertEqual(h.store.attempts[key]?.answer?.topics?.first?.played, false, "precondition: the card holds the answer")

        h.store.markPlayedLocally(clipId: Self.topic1)

        XCTAssertEqual(h.store.attempts[key]?.answer?.topics?.first?.played, true)
        XCTAssertEqual(h.store.episode(for: s)?.topics?.first?.played, true)
    }

    func test_markPlayedLocally_writesNothingWhenNothingChanges_andSomethingWhenItDoes() async throws {
        let h = try makeHarness()
        _ = try await loadTopicsEpisode(h)
        // Concurrency-safety: `onChange` sets it at most once, and this test reads it only after the mutation that fires it returns.
        final class Flag: @unchecked Sendable { var fired = false }
        func watch(_ id: String) -> Bool {
            let flag = Flag()
            withObservationTracking { _ = h.store.episodes } onChange: { flag.fired = true }
            h.store.markPlayedLocally(clipId: id)
            return flag.fired
        }

        XCTAssertFalse(watch(Self.playedMoment), "already done: equality-guarded, so nothing re-renders")
        XCTAssertFalse(watch("ultra-moment:00000000-0000-4000-8000-000000000000"), "unknown: nothing re-renders")
        XCTAssertTrue(watch(Self.topic1), "a change is observed")
    }

    // MARK: - Sources

    private static let readyTranscriptUrl = "https://cdn.yourpods.app/transcripts/9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08.json"
    private static let readyChaptersUrl = "https://cdn.yourpods.app/chapters/2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae.json"
    private static let readyMoment = "ultra-moment:9f2c1e0a-5b7d-4c3e-8a1f-2d6b4e9c7a10"   // the first moment of `ultra-episode-ready-response`

    /// A feed read that leaves ep-412 ready and ep-411 processing, both in the list form (no results, no file addresses).
    private func loadFeedRows(_ h: Harness) async throws {
        let feedAnswer = try fixture(UltraFeedEpisodes.self, "ultra-episodes-response")
        await h.fake.script(feedEpisodes: .success(feedAnswer))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        XCTAssertEqual(h.store.episode(for: try subject())?.state, .ready, "precondition: ep-412 is ready")
        XCTAssertNil(h.store.episode(for: try subject())?.generation, "precondition: and holds no results")
    }

    /// Scripts the ready fixture (`ultra-episode-ready-response`: results, both file addresses, 3541 s) as the episode read.
    @discardableResult
    private func scriptReadyResults(_ h: Harness) async throws -> UltraEpisodeState {
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))
        return ready
    }

    /// Ports `TranscriptSourceSelectionTests.test_aPick_appliesOnlyToTheEpisodeItWasMadeOn`.
    func test_chooseSource_isHeldPerKindAndEpisode_underBothKeys_andAnotherEpisodeHasNone() throws {
        let h = try makeHarness()
        let ep412 = try subject(guid: "ep-412")
        let ep412ByAudio = try subject(guid: nil)
        let ep413 = try subject(guid: "ep-413", audio: "https://cdn.example.com/413.mp3")
        XCTAssertNil(h.store.sourceChoice(kind: .transcript, subject: ep412), "precondition: nothing is picked yet")

        h.store.chooseSource(kind: .transcript, subject: ep412, source: .publisher)

        XCTAssertEqual(h.store.sourceChoice(kind: .transcript, subject: ep412), .publisher, "found by guid")
        XCTAssertEqual(h.store.sourceChoice(kind: .transcript, subject: ep412ByAudio), .publisher, "and by the audio subject")
        XCTAssertEqual(h.store.sourceChoices.count, 2, "written under every key of the subject: its guid key and its audio key")
        XCTAssertNil(h.store.sourceChoice(kind: .transcript, subject: ep413), "the next episode starts from the settings again")
        XCTAssertNil(h.store.sourceChoice(kind: .chapters, subject: ep412), "a transcript pick is not a chapters pick")

        h.store.chooseSource(kind: .chapters, subject: ep412, source: .ultra)
        h.store.chooseSource(kind: .transcript, subject: ep412, source: .ultra)
        XCTAssertEqual(h.store.sourceChoice(kind: .chapters, subject: ep412ByAudio), .ultra, "each kind keeps its own pick")
        XCTAssertEqual(h.store.sourceChoice(kind: .transcript, subject: ep412ByAudio), .ultra, "a later pick replaces the earlier one")
        XCTAssertNil(h.store.sourceChoice(kind: .transcript, subject: ep413))
    }

    func test_disable_keepsTheOneOffPicks() throws {
        let h = try makeHarness()
        let s = try subject()
        h.store.chooseSource(kind: .transcript, subject: s, source: .publisher)
        h.store.chooseSource(kind: .chapters, subject: s, source: .ultra)
        XCTAssertEqual(h.store.sourceChoice(kind: .transcript, subject: s), .publisher, "precondition: the pick is held")

        h.store.disable()

        XCTAssertFalse(h.store.isEnabled, "precondition: disable() ran")
        XCTAssertEqual(h.store.sourceChoice(kind: .transcript, subject: s), .publisher,
                       "a pick is about which version opens, not Ultra data: it outlives the flag")
        XCTAssertEqual(h.store.sourceChoice(kind: .chapters, subject: s), .ultra)
    }

    func test_sourceSettings_readsTheRawGlobalAndTheLibraryOverride_forEveryAccount_evenDisabled() throws {
        let h = try makeHarness(enabled: false)
        XCTAssertFalse(h.store.isEnabled, "precondition: no Ultra flag, as for any other account")
        var override = PodcastSettings()
        override.ultraTranscriptSource = "publisher"
        override.ultraChaptersSource = "someFuture"
        h.world.overrides[Self.feedUrl] = override
        h.settings.ultraTranscriptSourceRaw = "someFuture"
        h.settings.ultraChaptersSourceRaw = "mine"

        let transcript = h.store.sourceSettings(kind: .transcript, feedUrl: Self.feedUrl)
        XCTAssertEqual(transcript.podcastOverride, "publisher")
        XCTAssertEqual(transcript.global, "someFuture", "an unknown value comes back as stored: the resolver reads it as unset")
        let chapters = h.store.sourceSettings(kind: .chapters, feedUrl: Self.feedUrl)
        XCTAssertEqual(chapters.podcastOverride, "someFuture")
        XCTAssertEqual(chapters.global, "mine", "and so does a transcript-only value stored for chapters")

        let noOverride = h.store.sourceSettings(kind: .transcript, feedUrl: Self.otherFeedUrl)
        XCTAssertNil(noOverride.podcastOverride, "a podcast without an override has none")
        XCTAssertEqual(noOverride.global, "someFuture", "but still sees the global key")
        h.settings.ultraTranscriptSourceRaw = nil
        XCTAssertNil(h.store.sourceSettings(kind: .transcript, feedUrl: Self.otherFeedUrl).global, "unset reads as nil")
    }

    /// `TrackedValue` recomputes from exactly what these reads touch, so each must register with Observation.
    func test_theSourceReads_areObserved_soATrackedValueRecomputesWhenTheirInputsChange() throws {
        let h = try makeHarness()
        let s = try subject()
        // Concurrency-safety: `onChange` sets it at most once, and this test reads it only after the mutation that fires it returns.
        final class Flag: @unchecked Sendable { var fired = false }
        func fires(reading read: () -> Void, after change: () -> Void) -> Bool {
            let flag = Flag()
            withObservationTracking { read() } onChange: { flag.fired = true }
            change()
            return flag.fired
        }

        XCTAssertTrue(fires(reading: { _ = h.store.sourceSettings(kind: .transcript, feedUrl: Self.feedUrl) },
                            after: { h.settings.ultraTranscriptSourceRaw = "publisher" }), "the global transcript key")
        XCTAssertTrue(fires(reading: { _ = h.store.sourceSettings(kind: .chapters, feedUrl: Self.feedUrl) },
                            after: { h.settings.ultraChaptersSourceRaw = "publisher" }), "the global chapters key")
        XCTAssertTrue(fires(reading: { _ = h.store.sourceChoice(kind: .transcript, subject: s) },
                            after: { h.store.chooseSource(kind: .transcript, subject: s, source: .publisher) }), "a one-off pick")
        XCTAssertFalse(fires(reading: { _ = h.store.sourceSettings(kind: .transcript, feedUrl: Self.feedUrl) },
                             after: { h.settings.ultraChaptersSourceRaw = "ultra" }), "bystander: the other kind's key is not an input")
    }

    func test_ultraFileURL_isNilWhenDisabled_orWithoutResults_andTheFixtureURLOtherwise() async throws {
        let h = try makeHarness()
        let s = try subject()
        let byAudio = try subject(guid: nil)
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s), "nothing is held for the episode")

        try await loadFeedRows(h)
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s), "a ready row in the list form has no file address")
        XCTAssertNil(h.store.ultraFileURL(kind: .chapters, subject: s))

        try await scriptReadyResults(h)
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: s), Self.readyTranscriptUrl)
        XCTAssertEqual(h.store.ultraFileURL(kind: .chapters, subject: s), Self.readyChaptersUrl)
        XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: byAudio), Self.readyTranscriptUrl, "found by the audio subject too")
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: try subject(guid: "ep-413", audio: "https://cdn.example.com/413.mp3")),
                     "another episode's file is not this one's")

        // Structural, not a gate test: `disable()` empties `episodes`, so this row passes with or without the `isEnabled` check in
        // `ultraFileURL`. The gate's teeth are `UltraFilesGateTests`' construct-scoped scan and the flag-on control.
        h.store.disable()
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s), "a disabled store hands out no address")
        XCTAssertNil(h.store.ultraFileURL(kind: .chapters, subject: s))
    }

    /// The ready fixture with `edit` applied to its JSON object, decoded the way the wire decodes it.
    private func readyState(editing edit: (inout [String: Any]) -> Void) throws -> UltraEpisodeState {
        var object = try UltraFixtures.object("ultra-episode-ready-response")
        edit(&object)
        return try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: object))
    }

    /// The gate is "results held", not "the row is ready": a ready row that names files but carries no `generation` is still the
    /// list form's neighbour, and its addresses are not handed out.
    func test_theFileReads_needResultsHeld_notJustAReadyRowThatNamesFiles() async throws {
        let h = try makeHarness()
        let s = try subject()
        let noResults = try readyState { $0["generation"] = nil }
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: noResults, retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        let held = try XCTUnwrap(h.store.episode(for: s), "precondition: the row is held")
        XCTAssertEqual(held.state, .ready, "precondition: it is ready")
        XCTAssertNil(held.generation, "precondition: and holds no results")
        XCTAssertEqual(held.transcriptUrl, Self.readyTranscriptUrl, "precondition: but it names a transcript file")

        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s))
        XCTAssertNil(h.store.ultraFileURL(kind: .chapters, subject: s))
        XCTAssertNil(h.store.ultraMeasuredDurationSec(subject: s))
        XCTAssertTrue(h.store.ultraFilesMayExist(subject: s), "ready, and the results are not loaded yet")
    }

    /// An empty address is no address: the loaders cannot use `""`, so a reader must not be handed one, and `ultraFilesMayExist`
    /// (which asks whether a transcript file is named) must not count it.
    func test_anEmptyFileAddress_readsAsAbsent() async throws {
        let rows: [(name: String, transcript: String, chapters: String, expectTranscript: String?, expectChapters: String?, mayExist: Bool)] = [
            ("empty transcript address", "", Self.readyChaptersUrl, nil, Self.readyChaptersUrl, false),
            ("empty chapters address", Self.readyTranscriptUrl, "", Self.readyTranscriptUrl, nil, true),
            ("both empty", "", "", nil, nil, false),
            ("control: both named", Self.readyTranscriptUrl, Self.readyChaptersUrl, Self.readyTranscriptUrl, Self.readyChaptersUrl, true),
        ]
        for row in rows {
            let h = try makeHarness()
            let s = try subject()
            let state = try readyState { $0["transcriptUrl"] = row.transcript; $0["chaptersUrl"] = row.chapters }
            await h.fake.script(episode: .success(UltraEpisodeAnswer(state: state, retryAfterSec: nil)))
            await h.store.loadEpisode(s)
            XCTAssertNotNil(h.store.episode(for: s)?.generation, "\(row.name): precondition: the results are held")

            XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: s), row.expectTranscript, "\(row.name): transcript")
            XCTAssertEqual(h.store.ultraFileURL(kind: .chapters, subject: s), row.expectChapters, "\(row.name): chapters")
            XCTAssertEqual(h.store.ultraFilesMayExist(subject: s), row.mayExist, "\(row.name): may exist")
        }
    }

    func test_ultraMeasuredDurationSec_isNilWithoutResults_andTheFixtureValueOtherwise() async throws {
        let h = try makeHarness()
        let s = try subject()
        XCTAssertNil(h.store.ultraMeasuredDurationSec(subject: s), "nothing is held")
        try await loadFeedRows(h)
        XCTAssertNil(h.store.ultraMeasuredDurationSec(subject: s), "a ready row in the list form has no measured duration")

        try await scriptReadyResults(h)
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.ultraMeasuredDurationSec(subject: s), 3541)
        XCTAssertEqual(h.store.ultraMeasuredDurationSec(subject: try subject(guid: nil)), 3541, "found by the audio subject too")

        // Structural, as in `test_ultraFileURL_isNilWhenDisabled…`: the emptied `episodes` already answers nil.
        h.store.disable()
        XCTAssertNil(h.store.ultraMeasuredDurationSec(subject: s))
    }

    func test_ultraFilesMayExist_forAReadyRowBeforeItsResults_andNotForProcessingOrDisabled() async throws {
        let h = try makeHarness()
        let ready = try subject()
        let processing = try subject(guid: "ep-411", audio: Self.processingAudio)
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: ready), "nothing is held for the episode")

        try await loadFeedRows(h)
        XCTAssertTrue(h.store.ultraFilesMayExist(subject: ready), "a ready row whose results are not loaded yet may have files")
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: processing), "a processing row has none yet")
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: try subject(guid: "ep-999", audio: "https://cdn.example.com/999.mp3")),
                       "an episode Ultra does not know has none")

        try await scriptReadyResults(h)
        await h.store.loadEpisode(ready)
        XCTAssertTrue(h.store.ultraFilesMayExist(subject: ready), "results that name a transcript file")

        // The same ready row, with results but no transcript file: the answer is now known to be no.
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: makeState("ep-412", Self.readyAudio, .ready, generation: 1),
                                                                 retryAfterSec: nil)))
        await h.store.loadEpisode(ready, fresh: true)
        XCTAssertNotNil(h.store.episode(for: ready)?.generation, "precondition: results are held")
        XCTAssertNil(h.store.episode(for: ready)?.transcriptUrl, "precondition: and they name no transcript file")
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: ready))

        // Structural, as in `test_ultraFileURL_isNilWhenDisabled…`: the emptied `episodes` already answers false.
        h.store.disable()
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: ready), "a disabled store has no files")
    }

    func test_prepareUltraFiles_readsTheEpisode_forAReadyRowWithoutResults_once() async throws {
        let h = try makeHarness()
        let s = try subject()
        try await loadFeedRows(h)
        try await scriptReadyResults(h)
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s), "precondition: no results yet")
        let before = await h.fake.callCount(.episode)
        XCTAssertEqual(before, 0, "precondition: no episode read yet")

        await h.store.prepareUltraFiles(subject: s)
        await h.store.prepareUltraFiles(subject: s)

        let count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "the results are read once; the second call finds them held")
        let calls = await h.fake.calls.filter { $0.method == .episode }
        XCTAssertEqual(calls, [.episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: Self.readyAudio)])
        XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: s), Self.readyTranscriptUrl, "the files are there to read")
    }

    func test_prepareUltraFiles_sendsNothing_disabled_processing_unknown_offline_orRateLimited() async throws {
        let h = try makeHarness()
        let ready = try subject()
        try await loadFeedRows(h)
        try await scriptReadyResults(h)

        // A processing row, and an episode Ultra has never heard of.
        await h.store.prepareUltraFiles(subject: try subject(guid: "ep-411", audio: Self.processingAudio))
        var count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 0, "processing: there are no files to read yet")
        await h.store.prepareUltraFiles(subject: try subject(guid: "ep-999", audio: "https://cdn.example.com/999.mp3"))
        count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 0, "unknown: no row says it is ready")

        // The ready row, offline and then rate limited.
        h.world.connected = false
        await h.store.prepareUltraFiles(subject: ready)
        count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 0, "offline")
        h.world.connected = true
        h.store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: h.store.epoch)
        XCTAssertTrue(h.store.isRateLimited, "precondition: the limit is in force")
        await h.store.prepareUltraFiles(subject: ready)
        count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 0, "rate limited")

        // The bystander: once the limit has lapsed the same call, on the same store, goes through.
        h.world.now = h.world.now.addingTimeInterval(61)
        XCTAssertFalse(h.store.isRateLimited, "precondition: the limit has lapsed")
        await h.store.prepareUltraFiles(subject: ready)
        count = await h.fake.callCount(.episode)
        XCTAssertEqual(count, 1, "each zero above was a guard, not a dead fake")

        // Disabled. Structural, as in `test_ultraFileURL_isNilWhenDisabled…`: a disabled store holds no rows, so this row passes with
        // or without the `isEnabled` guard (and `loadEpisode` checks the flag itself). The gate's teeth are `UltraFilesGateTests`'.
        let off = try makeHarness(enabled: false)
        try await scriptReadyResults(off)
        await off.store.prepareUltraFiles(subject: ready)
        let offCount = await off.fake.callCount(.episode)
        XCTAssertEqual(offCount, 0, "disabled")
    }

    func test_onFilesChanged_firesWhenARowTurnsReady_andWhenResultsArrive_andWhenDisableEmptiesTheRows_butNotForAnUnrelatedWrite() async throws {
        let h = try makeHarness()
        let s = try subject()
        var fired = 0
        h.store.onFilesChanged = { fired += 1 }

        try await loadFeedRows(h)
        XCTAssertEqual(fired, 1, "a row turned ready: the chapters can now read its results")
        try await loadFeedRows(h)
        XCTAssertEqual(fired, 1, "the same rows again change nothing")
        try await scriptReadyResults(h)
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: s), Self.readyTranscriptUrl, "precondition: the results arrived")
        XCTAssertEqual(fired, 2, "the file addresses arrived")

        // Unrelated: a played mark changes `moments`, not which rows are ready, hold results or where their files are.
        XCTAssertEqual(h.store.episode(for: s)?.moments?.first?.played, false, "precondition: the moment is not played yet")
        h.store.markPlayedLocally(clipId: Self.readyMoment)
        XCTAssertEqual(h.store.episode(for: s)?.moments?.first?.played, true, "precondition: the write happened")
        XCTAssertEqual(fired, 2, "a write that turns no row ready and moves no file address does not fire")

        h.store.disable()
        XCTAssertTrue(h.store.episodes.isEmpty, "precondition: disable() emptied the rows")
        XCTAssertEqual(fired, 3, "the rows went")
        h.store.disable()
        XCTAssertEqual(fired, 3, "and a second disable() has nothing to empty")
    }

    /// The hook fires on what a reader sees: a ready row that already named its files, and then gains its `generation`, turns
    /// `ultraFileURL` from nil to the address without any address changing.
    func test_onFilesChanged_firesOnce_whenResultsArriveOnARowThatAlreadyNamedItsFiles() async throws {
        let h = try makeHarness()
        let s = try subject()
        let namesFiles = try readyState { $0["generation"] = nil }
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: namesFiles, retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        XCTAssertNil(h.store.episode(for: s)?.generation, "precondition: ready, naming files, no results")
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s), "precondition: a reader sees no address")
        var seen: [String?] = []
        h.store.onFilesChanged = { seen.append(h.store.ultraFileURL(kind: .transcript, subject: s)) }

        try await scriptReadyResults(h)   // the same addresses, now with a generation
        await h.store.loadEpisode(s, fresh: true)

        XCTAssertEqual(seen, [Self.readyTranscriptUrl], "fired once, and at that moment the address was readable")
    }

    /// `adopt` writes the aliases before the rows, so a hook that resolves a subject reachable only through an alias finds the row
    /// at fire time. Nothing fires again later: `aliases` is not part of the signature.
    func test_onFilesChanged_theHookSeesAnAliasOnlySubjectsRow() async throws {
        let h = try makeHarness()
        // Neither key of this subject is one the server holds the answer under (guid ep-412, audio 412.mp3).
        let viaAlias = try subject(guid: "ep-412-renamed", audio: "https://cdn.example.com/412.mp3?token=new")
        try await scriptReadyResults(h)
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: viaAlias), "precondition: nothing links the subject yet")
        var seen: [String?] = []
        h.store.onFilesChanged = { seen.append(h.store.ultraFileURL(kind: .transcript, subject: viaAlias)) }

        await h.store.loadEpisode(viaAlias)

        XCTAssertEqual(h.store.aliases.count, 2, "precondition: both of the subject's keys are aliases of the server's")
        XCTAssertEqual(seen, [Self.readyTranscriptUrl], "fired once, and the alias was already there")
    }

    // MARK: - The transcript lookup

    /// A transcript descriptor for the reader's side of the lookup, in the store's feed unless told otherwise.
    private func descriptor(guid: String = "ep-412", audio: String = UltraStoreReadsAndActionsTests.readyAudio,
                            feed: String = UltraStoreReadsAndActionsTests.feedUrl) -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: feed, guid: guid), episodeTitle: "Episode", podcastTitle: "Show",
                                    feedLanguage: "en", audioURL: audio, transcriptURL: nil, transcriptType: nil,
                                    durationSeconds: 3541, publishedAt: nil, artworkURL: nil)
    }

    /// The reader reads the same keys for every account, and Ultra's file only behind the flag.
    func test_transcriptLookup_inputsForEveryAccount_andTheURLOnlyWhenEnabled() async throws {
        let d = descriptor()
        // An account without Ultra: the listener's pick and both settings levels are theirs, and there is no file to hand out.
        let plain = try makeHarness(enabled: false)
        XCTAssertFalse(plain.store.isEnabled, "precondition: no Ultra flag, as for any other account")
        var override = PodcastSettings()
        override.ultraTranscriptSource = "ultra"
        plain.world.overrides[Self.feedUrl] = override
        plain.settings.ultraTranscriptSourceRaw = "someFuture"
        plain.store.chooseSource(kind: .transcript, subject: try subject(), source: .publisher)
        XCTAssertEqual(plain.store.transcriptLookup().inputs(d),
                       TranscriptSourceInputs(episodeChoice: .publisher, podcastOverride: "ultra", global: "someFuture", ultraURL: nil),
                       "raw values as stored (an unknown one is the resolver's to read as unset), and no file")

        // An Ultra account: the file appears only once the episode's results are held.
        let h = try makeHarness()
        let lookup = h.store.transcriptLookup()
        h.settings.ultraTranscriptSourceRaw = "publisher"
        XCTAssertEqual(lookup.inputs(d), TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: "publisher", ultraURL: nil),
                       "nothing is held for the episode")
        try await loadFeedRows(h)
        XCTAssertNil(lookup.inputs(d).ultraURL, "a ready row whose results are not loaded names no file yet")
        try await scriptReadyResults(h)
        await h.store.loadEpisode(try subject())
        XCTAssertEqual(lookup.inputs(d), TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: "publisher",
                                                                ultraURL: Self.readyTranscriptUrl))
        XCTAssertNil(lookup.inputs(descriptor(guid: "ep-413", audio: "https://cdn.example.com/413.mp3")).ultraURL,
                     "another episode's file is not this one's")

        h.store.disable()
        XCTAssertNil(lookup.inputs(d).ultraURL, "a disabled store hands out no address")
        XCTAssertEqual(lookup.inputs(d).global, "publisher", "but the listener's own key is still read")
    }

    /// An episode the store cannot key (a feed address with no feed key) still has the listener's two settings levels, and nothing else.
    func test_transcriptLookup_withNoSubject_carriesOnlyTheTwoRawValues_andTheRestAnswersTheDefaults() async throws {
        let unkeyed = "feed-without-a-scheme"
        XCTAssertNil(UltraSubject(podcastUrl: unkeyed, guid: "ep-412", audioUrl: Self.readyAudio), "precondition: this feed has no feed key")
        let h = try makeHarness()
        var override = PodcastSettings()
        override.ultraTranscriptSource = "publisher"
        h.world.overrides[unkeyed] = override
        h.settings.ultraTranscriptSourceRaw = "mine"
        let lookup = h.store.transcriptLookup()
        let d = descriptor(feed: unkeyed)

        XCTAssertEqual(lookup.inputs(d), TranscriptSourceInputs(episodeChoice: nil, podcastOverride: "publisher", global: "mine", ultraURL: nil))
        lookup.choose(.publisher, .transcript, d)
        XCTAssertTrue(h.store.sourceChoices.isEmpty, "no subject, no pick")
        XCTAssertFalse(lookup.mayExist(d))
        XCTAssertNil(lookup.measuredDurationSec(d))
        await lookup.prepare(d)
        let sent = await h.fake.calls.count
        XCTAssertEqual(sent, 0, "and nothing is sent for it")
    }

    /// The pick is the store's, held for the episode it was made on, for every account, and it writes no key.
    func test_transcriptLookup_choose_writesTheStoresPick_forThatEpisodeOnly() throws {
        for enabled in [true, false] {
            let h = try makeHarness(enabled: enabled)
            let lookup = h.store.transcriptLookup()
            let ep412 = descriptor()
            let ep413 = descriptor(guid: "ep-413", audio: "https://cdn.example.com/413.mp3")

            lookup.choose(.publisher, .transcript, ep412)

            XCTAssertEqual(h.store.sourceChoice(kind: .transcript, subject: try subject()), .publisher, "enabled \(enabled): the store holds it")
            XCTAssertEqual(lookup.inputs(ep412).episodeChoice, .publisher, "enabled \(enabled): and the reader's inputs carry it")
            XCTAssertNil(lookup.inputs(ep413).episodeChoice, "enabled \(enabled): another episode starts from the settings again")
            XCTAssertNil(h.store.sourceChoice(kind: .chapters, subject: try subject()), "enabled \(enabled): a transcript pick is not a chapters pick")
            XCTAssertNil(h.settings.ultraTranscriptSourceRaw, "enabled \(enabled): the one-off switch never writes a key")
        }
    }

    /// The lookup's `inputs` is what a `TrackedValue` holds for the reader, so every read it makes must register with Observation:
    /// the pick, the global key, and the store's rows and flag behind Ultra's file address. A read that did not would leave the
    /// reader on a stale answer when Ultra's results arrive, a pick is made, a key changes or Ultra ends. The podcast override level
    /// is not exercised here: its observability rests on the app root's closure reading the subscription's SwiftData
    /// `Podcast.settings`, and this harness's override table is a plain dictionary.
    func test_aTrackedValueOverTheLookup_recomputesOnEachRealInput_andOnlyThen() async throws {
        let h = try makeHarness()
        let lookup = h.store.transcriptLookup()
        let d = descriptor()
        let tracked = TrackedValue<TranscriptSourceInputs>()
        tracked.track { lookup.inputs(d) }
        XCTAssertEqual(tracked.computeCount, 1)
        XCTAssertEqual(tracked.value, TranscriptSourceInputs(episodeChoice: nil, podcastOverride: nil, global: nil, ultraURL: nil))

        func settled(_ condition: @MainActor () -> Bool) async {
            for _ in 0..<200 where !condition() { await Task.yield() }
        }

        // The global key.
        h.settings.ultraTranscriptSourceRaw = "publisher"
        await settled { tracked.value?.global == "publisher" }
        XCTAssertEqual(tracked.value?.global, "publisher", "a settings key")

        // The one-off pick.
        h.store.chooseSource(kind: .transcript, subject: try subject(), source: .ultra)
        await settled { tracked.value?.episodeChoice == .ultra }
        XCTAssertEqual(tracked.value?.episodeChoice, .ultra, "a one-off pick")

        // The podcast's override, read through the library the store was built over.
        // (Not asserted as a recompute: the harness's override table is a plain dictionary, not observable state. The app root's
        // closure reads `PodcastManager.subscriptions`, which is.)

        // Ultra's results arriving: the rows the file address comes from.
        try await loadFeedRows(h)
        try await scriptReadyResults(h)
        await h.store.loadEpisode(try subject())
        await settled { tracked.value?.ultraURL == Self.readyTranscriptUrl }
        XCTAssertEqual(tracked.value?.ultraURL, Self.readyTranscriptUrl, "the episode's results arriving")

        // Ultra ending: the address goes with the flag and the rows.
        h.store.disable()
        await settled { tracked.value?.ultraURL == nil }
        XCTAssertNil(tracked.value?.ultraURL, "Ultra ending")
        XCTAssertEqual(tracked.value?.global, "publisher", "and the listener's own key stays")
        XCTAssertEqual(tracked.value?.episodeChoice, .ultra, "and so does the pick")

        // Bystander: the picks are one observed dictionary, so another episode's pick reruns the computation (a rare, listener-made
        // change, never a tick) and the answer comes out equal.
        let held = tracked.value
        h.store.chooseSource(kind: .transcript, subject: try subject(guid: "ep-413", audio: "https://cdn.example.com/413.mp3"), source: .publisher)
        XCTAssertEqual(lookup.inputs(d), held, "another episode's pick is not an input of this one")
        await settled { tracked.value != held }
        XCTAssertEqual(tracked.value, held, "and the held value does not change")
    }

    /// `mayExist`, the measured length and `prepare` are the store's own reads and its one request, through the descriptor.
    func test_transcriptLookup_mayExistMeasuredAndPrepare_followTheStoresReads() async throws {
        let h = try makeHarness()
        let lookup = h.store.transcriptLookup()
        let d = descriptor()
        XCTAssertFalse(lookup.mayExist(d), "nothing is held for the episode")
        XCTAssertNil(lookup.measuredDurationSec(d))

        try await loadFeedRows(h)
        try await scriptReadyResults(h)
        XCTAssertTrue(lookup.mayExist(d), "a ready row whose results are not loaded yet may have a transcript")
        XCTAssertNil(lookup.measuredDurationSec(d), "but its length is not known until the results are")

        await lookup.prepare(d)

        let reads = await h.fake.calls.filter { $0.method == .episode }
        XCTAssertEqual(reads, [.episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: Self.readyAudio)], "one read, for that episode")
        XCTAssertTrue(lookup.mayExist(d))
        XCTAssertEqual(lookup.measuredDurationSec(d), 3541)
        XCTAssertEqual(lookup.inputs(d).ultraURL, Self.readyTranscriptUrl)
    }

    // MARK: - The chapters provider

    private func queueItem(id: String = "ep-412", audio: String = UltraStoreReadsAndActionsTests.readyAudio,
                           feed: String = UltraStoreReadsAndActionsTests.feedUrl) -> QueueItem {
        QueueItem(id: id, title: "Episode", podcastTitle: "Show", audioUrl: audio, artworkUrl: nil,
                  durationSeconds: 3541, podcastUrl: feed, pubDate: nil)
    }

    /// A moment of ep-412 as its own Up Next row: its id is the clip's, and `episodeOfClip` is the episode behind it.
    private func clipRow() throws -> QueueItem {
        let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:m1", title: "A moment", startSec: 110, endSec: 420, parts: nil,
                                           episodeGuid: "ep-412"))
        let source = UltraRunSource(episodeGuid: "ep-412", podcastUrl: Self.feedUrl, audioUrl: Self.readyAudio,
                                    episodeTitle: "Episode", podcastTitle: "Show", artworkUrl: nil, durationSeconds: 3541)
        return QueueItem.clipRow(clip, source: source)
    }

    func test_ultraChapterChoice_isNilDisabled_preparesAReadyRow_andFollowsTheWantedSource() async throws {
        // A store without the Ultra flag answers nothing and sends nothing, whatever the rows would say.
        let off = try makeHarness(enabled: false)
        try await scriptReadyResults(off)
        let disabledProvider: any UltraChapterSourceProviding = off.store
        XCTAssertFalse(disabledProvider.servesUltraChapters(for: queueItem()))
        let disabledChoice = await disabledProvider.ultraChapterChoice(for: queueItem())
        // Structural, as in `test_ultraFileURL_isNilWhenDisabled…`: a disabled store holds no rows and `prepareUltraFiles` and
        // `ultraFileURL` check the flag themselves, so this row passes with or without the choice's own guard. The gate's teeth are
        // `UltraFilesGateTests`'.
        XCTAssertNil(disabledChoice)
        let offReads = await off.fake.callCount(.episode)
        XCTAssertEqual(offReads, 0, "disabled: nothing is asked")

        // A ready row in the list form: the results are read once, on the way to the answer.
        let h = try makeHarness()
        try await loadFeedRows(h)
        try await scriptReadyResults(h)
        let provider: any UltraChapterSourceProviding = h.store
        XCTAssertTrue(provider.servesUltraChapters(for: queueItem()))
        let first = await provider.ultraChapterChoice(for: queueItem())
        XCTAssertEqual(first, UltraChapterChoice(url: Self.readyChaptersUrl, preferred: true, measuredDurationSec: 3541))
        let reads = await h.fake.callCount(.episode)
        XCTAssertEqual(reads, 1, "the results were read to answer")
        let again = await provider.ultraChapterChoice(for: queueItem())
        XCTAssertEqual(again, first)
        let readsAfter = await h.fake.callCount(.episode)
        XCTAssertEqual(readsAfter, 1, "and are not read again once held")

        // No file to offer: another episode, an item the store cannot key, and a row that names no chapters file.
        let other = await provider.ultraChapterChoice(for: queueItem(id: "ep-413", audio: "https://cdn.example.com/413.mp3"))
        XCTAssertNil(other, "another episode has no row")
        let unkeyed = await provider.ultraChapterChoice(for: queueItem(feed: "feed-without-a-scheme"))
        XCTAssertNil(unkeyed, "no feed key, no subject, no question to ask")
        let noFile = try makeHarness()
        try await loadFeedRows(noFile)
        let withoutChapters = try readyState { $0["chaptersUrl"] = nil }
        await noFile.fake.script(episode: .success(UltraEpisodeAnswer(state: withoutChapters, retryAfterSec: nil)))
        let noFileChoice = await noFile.store.ultraChapterChoice(for: queueItem())
        XCTAssertNil(noFileChoice, "a ready row whose results name no chapters file")

        // The wanted source: (name, global key, podcast override, one-off pick, expected preferred).
        let rows: [(name: String, global: String?, override: String?, pick: UltraSource?, preferred: Bool)] = [
            ("nothing set: Ultra", nil, nil, nil, true),
            ("global publisher", "publisher", nil, nil, false),
            ("global ultra", "ultra", nil, nil, true),
            ("override beats global: ultra", "publisher", "ultra", nil, true),
            ("override beats global: publisher", "ultra", "publisher", nil, false),
            ("one-off beats both: publisher", "ultra", "ultra", .publisher, false),
            ("one-off beats both: ultra", "publisher", "publisher", .ultra, true),
            ("an unknown value reads as unset", "someFuture", "someFuture", nil, true),
            ("a transcript-only value reads as unset", "mine", nil, nil, true),
            ("the same for the override, which then falls to the global key", "publisher", "mine", nil, false),
            ("a chapters one-off of mine reads as unset", nil, nil, .mine, true),
            ("a chapters one-off of mine falls to the global key", "publisher", nil, .mine, false),
        ]
        for row in rows {
            let r = try makeHarness()
            try await loadFeedRows(r)
            try await scriptReadyResults(r)
            r.settings.ultraChaptersSourceRaw = row.global
            if let raw = row.override {
                var override = PodcastSettings()
                override.ultraChaptersSource = raw
                r.world.overrides[Self.feedUrl] = override
            }
            if let pick = row.pick { r.store.chooseSource(kind: .chapters, subject: try subject(), source: pick) }

            let choice = await r.store.ultraChapterChoice(for: queueItem())

            XCTAssertEqual(choice?.preferred, row.preferred, row.name)
            XCTAssertEqual(choice?.url, Self.readyChaptersUrl, "\(row.name): the file is offered whichever source is wanted")
        }

        // The clip row's chapters are its episode's.
        let clipHarness = try makeHarness()
        try await loadFeedRows(clipHarness)
        try await scriptReadyResults(clipHarness)
        let clipChoice = await clipHarness.store.ultraChapterChoice(for: try clipRow())
        XCTAssertEqual(clipChoice?.url, Self.readyChaptersUrl, "keyed by the episode behind the clip row")
    }

    func test_chooseChapterSource_writesTheStoresPickForTheItemsEpisode() throws {
        for enabled in [true, false] {
            let h = try makeHarness(enabled: enabled)
            let provider: any UltraChapterSourceProviding = h.store

            provider.chooseChapterSource(.publisher, for: queueItem())

            XCTAssertEqual(h.store.sourceChoice(kind: .chapters, subject: try subject()), .publisher, "enabled \(enabled): the pick is held")
            XCTAssertNil(h.store.sourceChoice(kind: .transcript, subject: try subject()), "enabled \(enabled): a chapters pick is not a transcript pick")
            XCTAssertNil(h.store.sourceChoice(kind: .chapters, subject: try subject(guid: "ep-413", audio: "https://cdn.example.com/413.mp3")),
                         "enabled \(enabled): another episode starts from the settings again")
            XCTAssertNil(h.settings.ultraChaptersSourceRaw, "enabled \(enabled): the one-off switch never writes a key")
        }

        // A clip row is picked for its episode: the pick lands under the episode's guid key, not under the clip's id.
        let h = try makeHarness()
        h.store.chooseChapterSource(.ultra, for: try clipRow())
        let keys = Set(h.store.sourceChoices.keys.map(\.key.raw))
        XCTAssertTrue(keys.contains(UltraEpisodeKey.guid(feedKey: Self.feedKey, guid: "ep-412").raw), "the episode's guid key")
        XCTAssertFalse(keys.contains { $0.contains("ultra-moment:m1") }, "never the clip row's own id")
        XCTAssertEqual(h.store.sourceChoice(kind: .chapters, subject: try subject()), .ultra)

        // An item the store cannot key holds no pick.
        let unkeyed = try makeHarness()
        unkeyed.store.chooseChapterSource(.publisher, for: queueItem(feed: "feed-without-a-scheme"))
        XCTAssertTrue(unkeyed.store.sourceChoices.isEmpty, "no subject, no pick")
    }

    func test_ultraChapters_fetchesNothing_whenTheStoreIsDisabled() async throws {
        let off = try makeHarness(enabled: false)
        let chapters = await off.store.ultraChapters(url: "https://cdn.yourpods.app/chapters/\(UUID().uuidString).json")
        XCTAssertEqual(chapters, [], "a disabled store answers no chapters")

        // The store forwards to `ChapterService.shared`, so the network is not stubbed here and the answer above cannot tell a guard
        // from a failed fetch. The order in the body can: the flag is read before the fetch.
        let sources = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/State/Ultra/UltraStore+Sources.swift"), encoding: .utf8)
        let start = try XCTUnwrap(sources.range(of: "func ultraChapters(url: String)"), "no `ultraChapters(url:)` in UltraStore+Sources.swift")
        let rest = sources[start.upperBound...]
        let end = try XCTUnwrap(rest.range(of: "\n    }\n"), "`ultraChapters(url:)` is not closed")
        let body = rest[..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        let guardAt = try XCTUnwrap(body.range(of: "mayShowResults"), "`ultraChapters(url:)` no longer reads mayShowResults")
        let fetchAt = try XCTUnwrap(body.range(of: "fetchUltraChapters("), "`ultraChapters(url:)` no longer forwards to fetchUltraChapters")
        XCTAssertLessThan(guardAt.lowerBound, fetchAt.lowerBound, "the gate (the flag or a showcase list) is checked before the file is fetched")
    }

    /// The transcript lookup's per-render closures read the flag before they build a subject (a feed-key parse), so the disabled
    /// majority pays one Bool read. Nothing else pins the order.
    func test_theLookupsMayExistAndMeasuredDurationClosures_readTheFlagBeforeBuildingASubject() throws {
        let sources = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/State/Ultra/UltraStore+Sources.swift"), encoding: .utf8)
        for closure in ["mayExist", "measuredDurationSec"] {
            let start = try XCTUnwrap(sources.range(of: "\(closure): { [weak self] descriptor in"), "no `\(closure)` closure in UltraStore+Sources.swift")
            let rest = sources[start.upperBound...]
            let end = try XCTUnwrap(rest.range(of: "\n            }"), "`\(closure)` is not closed")
            let body = rest[..<end.lowerBound].split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            let flagAt = try XCTUnwrap(body.range(of: "self.mayShowResults"), "`\(closure)` no longer reads the cheap gate")
            let subjectAt = try XCTUnwrap(body.range(of: "Self.subject(of:"), "`\(closure)` no longer builds a subject")
            XCTAssertLessThan(flagAt.lowerBound, subjectAt.lowerBound, "`\(closure)` reads mayShowResults before it builds the subject")
        }
    }

    // MARK: - Ratings

    /// The book on the harness clock (`World.now`, 2026-09-21), never the real one: the served votes are stamped 2026-11-05, so a vote
    /// written here is OLDER than every served vote, and only trap 3's "applied after the read started" rule can keep it. On the real
    /// clock (2026-11-06 or later) last-write-wins would keep it too, and the trap-3 test could not fail.
    private func ratingsBook(_ h: Harness) throws -> UltraVoteBook {
        let world = h.world
        return UltraVoteBook(defaults: try makeDefaults(), account: { Self.account }, now: { world.now }, locale: { "en" })
    }

    /// The vendored ready answer that carries `ratingsOpen` and two served votes (moments down with a reason, summary up). `ratingsOpen`
    /// is `true` as the fixture has it; `nil` removes the key and `false` sends it as false.
    private func feedbackState(generation: Int = 1, ratingsOpen: Bool? = true) throws -> UltraEpisodeState {
        var object = try UltraFixtures.object("ultra-episode-feedback-response")
        object["generation"] = generation
        object["ratingsOpen"] = ratingsOpen
        return try JSONDecoder().decode(UltraEpisodeState.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func voteTarget(_ kind: UltraRatingKind, generation: Int = 1) -> UltraVoteTarget {
        UltraVoteTarget(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: nil, generation: generation, kind: kind)
    }

    private func served(_ state: UltraEpisodeState) -> Result<UltraEpisodeAnswer?, Error> {
        .success(UltraEpisodeAnswer(state: state, retryAfterSec: nil))
    }

    /// The transcript reader's side of the thumbs: the lookup answers the store's transcript target, and the
    /// book the row reads. The target follows the held answer, `ratingsDidClose()` and the flag, as the other places' targets do.
    func test_theTranscriptLookup_answersTheStoresTranscriptTarget_andItsBook() async throws {
        let h = try makeHarness()
        let book = try ratingsBook(h)
        h.store.voteBook = book
        let lookup = h.store.transcriptLookup()
        XCTAssertTrue(lookup.votes() === book)
        XCTAssertNil(lookup.ratingTarget(descriptor()), "nothing held")

        await h.fake.script(episode: served(try feedbackState()))
        await h.store.loadEpisode(try subject(), fresh: true)
        XCTAssertEqual(lookup.ratingTarget(descriptor()), voteTarget(.transcript))

        h.store.ratingsDidClose()
        XCTAssertNil(lookup.ratingTarget(descriptor()), "ratings closed: the thumbs hide")

        // The fake keeps a scripted answer until it is scripted again, so the second read needs no new `script`.
        await h.store.loadEpisode(try subject(), fresh: true)
        XCTAssertEqual(lookup.ratingTarget(descriptor()), voteTarget(.transcript), "back after the read")

        // The middle assertion is what makes this one prove something: without it the nil could be left over from `ratingsDidClose()`.
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        XCTAssertNil(lookup.ratingTarget(descriptor()), "the flag first, as in `mayExist`")
    }

    func test_anEpisodeRead_putsTheServedVotesInTheBook_onlyWhileRatingsAreOpen() async throws {
        let h = try makeHarness()
        let book = try ratingsBook(h)
        h.store.voteBook = book
        let s = try subject()

        // Absent `ratingsOpen` says nothing about votes: the plain ready answer, and the answer that lists votes but does not say
        // ratings are open (absent, or a literal false).
        let plain = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        let closed: [(name: String, state: UltraEpisodeState)] = [
            ("the plain ready answer", plain),
            ("votes listed, `ratingsOpen` absent", try feedbackState(ratingsOpen: nil)),
            ("votes listed, `ratingsOpen` false", try feedbackState(ratingsOpen: false)),
        ]
        for row in closed {
            await h.fake.script(episode: served(row.state))
            await h.store.loadEpisode(s, fresh: true)
            XCTAssertEqual(book.entries, [], "[\(row.name)] absent `ratingsOpen` says nothing about votes")
        }

        await h.fake.script(episode: served(try feedbackState()))
        await h.store.loadEpisode(s, fresh: true)

        let moments = UltraVote(target: voteTarget(.moments), rating: .down,
                                comment: "The second moment's quote stops in the middle of a sentence.", locale: "en",
                                shownLanguage: nil, updatedAt: Date(timeIntervalSince1970: 1_793_902_800), pending: false)
        XCTAssertEqual(book.vote(for: voteTarget(.moments)), moments, "the served moments vote, with its reason and its own time")
        XCTAssertEqual(book.rating(for: voteTarget(.summary)), .up)
        XCTAssertNil(book.vote(for: voteTarget(.topics)), "the server lists no topics vote")
        XCTAssertEqual(book.pendingVotes(account: Self.account), [], "a served vote is never owed")
        XCTAssertEqual(book.entries.count, 2)
    }

    func test_aVoteMadeWhileAnEpisodeReadIsInFlight_survivesTheRead_atItsGeneration() async throws {
        let h = try makeHarness()
        let book = try ratingsBook(h)
        h.store.voteBook = book
        let s = try subject()
        await h.fake.script(episode: served(try feedbackState()))
        await h.fake.hold(.episode)
        let store = h.store
        let read = Task { await store.loadEpisode(s, fresh: true) }
        await waitForCalls(h.fake, .episode)

        book.chooseUp(on: voteTarget(.moments), shownLanguage: nil)
        await h.fake.release(.episode)
        await read.value

        let moments = try XCTUnwrap(book.vote(for: voteTarget(.moments)))
        XCTAssertEqual(moments.rating, .up, "the tap made while the read was out survives it")
        XCTAssertTrue(moments.pending, "and it is still owed")
        XCTAssertLessThan(moments.updatedAt, Date(timeIntervalSince1970: 1_793_902_800),
                          "precondition: the local vote is older than the served one, so only trap 3 can keep it")
        XCTAssertEqual(book.rating(for: voteTarget(.summary)), .up, "a section nobody touched is taken as served")
    }

    func test_aReadAtANewGeneration_isTakenAsServed_andLeavesTheOldGenerationsVoteToItsDrain() async throws {
        let h = try makeHarness()
        let book = try ratingsBook(h)
        h.store.voteBook = book
        let s = try subject()
        book.chooseUp(on: voteTarget(.moments, generation: 1), shownLanguage: nil)
        await h.fake.script(episode: served(try feedbackState(generation: 2)))

        await h.store.loadEpisode(s, fresh: true)

        XCTAssertEqual(book.rating(for: voteTarget(.moments, generation: 2)), .down, "the new generation is taken as served")
        let old = try XCTUnwrap(book.vote(for: voteTarget(.moments, generation: 1)))
        XCTAssertEqual(old.rating, .up, "the old generation's vote is left as it was")
        XCTAssertTrue(old.pending, "and is still owed to its own drain")
    }

    func test_aReadyUnlockAnswer_isFollowedByAFreshEpisodeRead_soRatingsOpenAndTheServedVotesArrive() async throws {
        let rows: [(name: String, fixture: String, guid: String, audio: String, rereads: Bool)] = [
            ("ready at once: a cache hit, or Try again", "ultra-episode-ready-response", "ep-412", Self.readyAudio, true),
            ("processing", "ultra-episode-processing-response", "ep-411", Self.processingAudio, false),
        ]
        for row in rows {
            let h = try makeHarness()
            let book = try ratingsBook(h)
            h.store.voteBook = book
            let s = try subject(guid: row.guid, audio: row.audio)
            let unlockAnswer = try fixture(UltraEpisodeState.self, row.fixture)
            await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: unlockAnswer, retryAfterSec: nil)),
                                episode: served(try feedbackState()))

            await h.store.unlock(s)

            let calls = await h.fake.calls
            let unlock = FakeUltraAPI.Call.unlock(feedUrl: Self.feedUrl, guid: row.guid, enclosureUrl: row.audio)
            if row.rereads {
                XCTAssertEqual(calls, [unlock, .episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: Self.readyAudio)],
                               "[\(row.name)] the unlock answer never carries ratingsOpen or the votes, so it is read again")
                XCTAssertEqual(h.store.episode(for: s)?.ratingsOpen, true, "[\(row.name)]")
                XCTAssertEqual(book.rating(for: voteTarget(.summary)), .up, "[\(row.name)] the earlier votes arrive without reopening the sheet")
            } else {
                XCTAssertEqual(calls, [unlock], "[\(row.name)] an episode that is still processing has no results to rate")
            }
        }
    }

    func test_EDGE_theReadAfterAReadyUnlock_joinsNoReadThatStartedBeforeIt() async throws {
        let h = try makeHarness()
        let s = try subject()
        let ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)), episode: served(try feedbackState()))
        await h.fake.hold(.episode)
        let store = h.store
        let early = Task { await store.loadEpisode(s, fresh: true) }
        await waitForCalls(h.fake, .episode)

        let unlocking = Task { await store.unlock(s) }
        await waitForCalls(h.fake, .episode, times: 2)
        let reads = await h.fake.callCount(.episode)
        XCTAssertEqual(reads, 2, "the re-read went out on its own instead of joining the earlier read")

        await h.fake.release(.episode)
        await early.value
        await unlocking.value
        XCTAssertEqual(h.store.episode(for: s)?.ratingsOpen, true, "the re-read's answer is the one held")
    }

    func test_aStaleVote_reReadsItsEpisode_addressedAsTheHeldRowIs() async throws {
        let h = try makeHarness()
        let s = try subject()
        await h.fake.script(episode: served(try feedbackState()))
        await h.store.loadEpisode(s, fresh: true)

        await h.store.rereadEpisode(for: voteTarget(.summary))
        var calls = await h.fake.calls
        XCTAssertEqual(calls.count, 2, "one read to hold the row, one re-read")
        XCTAssertEqual(calls.last, .episode(feedUrl: Self.feedUrl, guid: "ep-412", enclosureUrl: Self.readyAudio),
                       "a guid target is addressed by its guid and the audio address of the row the store holds")

        let audioOnly = UltraVoteTarget(feedUrl: Self.feedUrl, guid: nil, enclosureUrl: Self.readyAudio, generation: 1, kind: .summary)
        await h.store.rereadEpisode(for: audioOnly)
        calls = await h.fake.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.last, .episode(feedUrl: Self.feedUrl, guid: nil, enclosureUrl: Self.readyAudio),
                       "a target with no guid is addressed by its audio")

        let unheld = UltraVoteTarget(feedUrl: Self.feedUrl, guid: "ep-999", enclosureUrl: nil, generation: 1, kind: .summary)
        await h.store.rereadEpisode(for: unheld)
        calls = await h.fake.calls
        XCTAssertEqual(calls.count, 3, "a guid the store holds no row for has no audio address to ask by: nothing is sent")
    }

    func test_ratingsClosedAtTheDrain_hidesEveryThumbsRow_untilAReadSaysOpenAgain() async throws {
        let h = try makeHarness()
        let s = try subject()
        await h.fake.script(episode: served(try feedbackState()))
        await h.store.loadEpisode(s, fresh: true)
        XCTAssertEqual(h.store.ratingTarget(for: s, kind: .summary), voteTarget(.summary), "precondition: the row is drawn")

        h.store.ratingsDidClose()

        XCTAssertEqual(h.store.episode(for: s)?.ratingsOpen, false, "every held row reads as closed")
        XCTAssertNil(h.store.ratingTarget(for: s, kind: .summary), "so the thumbs hide")

        await h.store.loadEpisode(s, fresh: true)
        XCTAssertEqual(h.store.ratingTarget(for: s, kind: .summary), voteTarget(.summary), "a read that says ratingsOpen opens them again")
    }

    func test_ratingTarget_isOnlyForAnEnabledStore_aReadyRow_andRatingsOpen_table() async throws {
        let h = try makeHarness()
        let s = try subject()
        func targets() -> [UltraVoteTarget?] {
            UltraRatingKind.allCases.map { h.store.ratingTarget(for: s, kind: $0) }
        }
        let none = [UltraVoteTarget?](repeating: nil, count: UltraRatingKind.allCases.count)
        XCTAssertEqual(targets(), none, "nothing held")

        await h.fake.script(episode: served(try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")))
        await h.store.loadEpisode(s, fresh: true)
        XCTAssertNotNil(h.store.episode(for: s), "precondition: the plain ready answer is held")
        XCTAssertEqual(targets(), none, "a ready row that does not say ratingsOpen cannot be rated")

        await h.fake.script(episode: served(try feedbackState()))
        await h.store.loadEpisode(s, fresh: true)
        XCTAssertEqual(targets(), UltraRatingKind.allCases.map { voteTarget($0) as UltraVoteTarget? }, "every kind of a rateable row")
        for kind in UltraRatingKind.allCases {
            XCTAssertEqual(h.store.ratingTarget(forItem: queueItem(), kind: kind), voteTarget(kind), "[\(kind)] the player's item")
        }
        XCTAssertEqual(h.store.ratingTarget(forItem: try clipRow(), kind: .chapters), voteTarget(.chapters), "a clip row's is its episode's")
        XCTAssertNil(h.store.ratingTarget(for: nil, kind: .summary))
        XCTAssertNil(h.store.ratingTarget(forItem: nil, kind: .chapters))

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        XCTAssertFalse(h.store.isEnabled, "precondition: the advisory ended Ultra")
        XCTAssertEqual(targets(), none, "Ultra off: no target")
        XCTAssertNil(h.store.ratingTarget(forItem: queueItem(), kind: .chapters))
    }

    /// The session's switch reaches the store through the manager, for the one surface tied to no episode (the privacy row). The store
    /// holds no copy of it, so what it answers is what the manager last applied.
    func test_ratingsOpenAdvisory_isTheSessionsSwitch() throws {
        let h = try makeHarness()
        let json = #"{"user":{"id":"u","email":"listener@example.com"},"accountTier":"pro","isPro":true,"ultra":true,"ultraRatingsOpen":true}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase   // the client's own session decoder
        let decoded = try decoder.decode(ProSessionResponse.self, from: Data(json.utf8))

        XCTAssertFalse(h.store.ratingsOpenAdvisory, "before any session has answered")
        h.subscriptions.applyServerSession(decoded)
        XCTAssertTrue(h.store.ratingsOpenAdvisory, "the session said ratings are open")
    }
}

// MARK: - Request rows reach the episode index

extension UltraStoreReadsAndActionsTests {

    // MARK: Helpers

    /// One `/ultra/requests` row as the wire sends it. The audio address defaults to `https://cdn.example.com/<guid>.mp3`.
    private func requestRow(_ guid: String, _ state: String, audio: String? = nil, id: String? = nil, stage: String? = nil,
                            delayed: Bool? = nil, reason: String? = nil, charged: Int? = nil, cacheHit: Bool? = nil,
                            feedUrl: String = UltraStoreReadsAndActionsTests.feedUrl) -> [String: Any] {
        var row: [String: Any] = ["id": id ?? "req-\(guid)", "feedUrl": feedUrl, "guid": guid, "state": state,
                                  "enclosureUrl": audio ?? "https://cdn.example.com/\(guid).mp3"]
        if let stage { row["stage"] = stage }
        if let delayed { row["delayed"] = delayed }
        if let reason { row["reason"] = reason }
        if let charged { row["charged"] = charged }
        if let cacheHit { row["cacheHit"] = cacheHit }
        return row
    }

    private func decodeRequest(_ row: [String: Any]) throws -> UltraRequest {
        try JSONDecoder().decode(UltraRequest.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private func requestsAnswer(_ rows: [[String: Any]]) throws -> UltraRequestsAnswer {
        try JSONDecoder().decode(UltraRequestsAnswer.self, from: JSONSerialization.data(withJSONObject: ["requests": rows]))
    }

    /// Scripts the three refresh reads: `rows` (newest first) for `/requests`, the vendored fixtures for credits and follows.
    private func scriptRefresh(_ fake: FakeUltraAPI, rows: [[String: Any]]) async throws {
        let answer = try requestsAnswer(rows)
        let credits = try fixture(UltraCredits.self, "ultra-credits-response")
        let follows = try fixture(UltraFollowsAnswer.self, "ultra-follows-response").follows
        await fake.script(requests: .success(answer), credits: .success(credits), follows: .success(follows))
    }

    /// `makeState` plus an edit, for the fields it does not take (stage, delayed, reason, estimatedCredits).
    private func entry(_ guid: String, _ audio: String, _ state: UltraState,
                       _ edit: (inout UltraEpisodeState) -> Void = { _ in }) -> UltraEpisodeState {
        var value = makeState(guid, audio, state)
        edit(&value)
        return value
    }

    private func guidKey(_ guid: String, feed: String = UltraStoreReadsAndActionsTests.feedKey) -> UltraEpisodeKey {
        .guid(feedKey: feed, guid: guid)
    }

    private func audioKey(_ url: String, feed: String = UltraStoreReadsAndActionsTests.feedKey) -> UltraEpisodeKey {
        .audio(feedKey: feed, url: url)
    }

    // MARK: merge: the pure part

    func test_merge_aRowNeverTouchesResults_andUpdatesOnlyTheSixFields() throws {
        var held = try fixture(UltraEpisodeState.self, "ultra-episode-topics-response")
        held.topicsRetrying = true
        XCTAssertEqual(held.generation, 1, "precondition: a ready entry holding results")
        XCTAssertEqual(held.topics?.count, 1, "precondition")
        XCTAssertEqual(held.moments?.count, 3, "precondition")
        let g = guidKey("ep-412"), a = audioKey(Self.readyAudio)
        let row = try decodeRequest(requestRow("ep-412", "ready", audio: Self.readyAudio, charged: 70, cacheHit: true))

        let merged = UltraStore.merge(requests: [row], into: [g: held, a: held], aliases: [:])

        var expected = held
        expected.charged = 70
        expected.cacheHit = true
        XCTAssertEqual(merged, [g: expected, a: expected], "only charged and cacheHit changed, under both keys")
        let after = try XCTUnwrap(merged[g])
        XCTAssertEqual(after.charged, 70)
        XCTAssertEqual(after.generation, 1)
        XCTAssertEqual(after.summary, held.summary)
        XCTAssertEqual(after.keyPoints, held.keyPoints)
        XCTAssertEqual(after.topics, held.topics)
        XCTAssertEqual(after.moments, held.moments)
        XCTAssertEqual(after.transcriptUrl, held.transcriptUrl)
        XCTAssertEqual(after.chaptersUrl, held.chaptersUrl)
        XCTAssertTrue(after.topicsRetrying, "a flag the row does not carry is kept")
    }

    func test_merge_writesTheSixFieldsFromTheRow_butANilNeverErasesAKnownCharge() throws {
        typealias Six = (state: UltraState, stage: String?, delayed: Bool?, reason: String?, charged: Int?, cacheHit: Bool?)
        let audio = Self.processingAudio
        let rows: [(name: String, held: UltraEpisodeState, row: [String: Any], six: Six)] = [
            ("processing to ready clears the stage and the delayed flag",
             entry("ep-411", audio, .processing) { $0.stage = "transcribing"; $0.delayed = false },
             requestRow("ep-411", "ready", audio: audio, charged: 22, cacheHit: false),
             (.ready, nil, nil, nil, 22, false)),
            ("available to processing keeps the estimate it was never asked to change",
             entry("ep-411", audio, .available) { $0.estimatedCredits = 14 },
             requestRow("ep-411", "processing", audio: audio, stage: "queued", delayed: false, charged: 0, cacheHit: false),
             (.processing, "queued", false, nil, 0, false)),
            ("failed to processing clears the reason",
             entry("ep-411", audio, .failed) { $0.reason = "enclosure_unavailable" },
             requestRow("ep-411", "processing", audio: audio, stage: "downloading"),
             (.processing, "downloading", nil, nil, nil, nil)),
            ("processing to failed sets the reason",
             entry("ep-411", audio, .processing) { $0.stage = "transcribing"; $0.delayed = true },
             requestRow("ep-411", "failed", audio: audio, reason: "attempt_timeout", charged: 0, cacheHit: false),
             (.failed, nil, nil, "attempt_timeout", 0, false)),
            ("a ready row without charged or cacheHit keeps the figures the episode read gave",
             entry("ep-411", audio, .ready) { $0.charged = 65; $0.cacheHit = false },
             requestRow("ep-411", "ready", audio: audio),
             (.ready, nil, nil, nil, 65, false)),
        ]
        for r in rows {
            let g = guidKey("ep-411"), a = audioKey(audio)

            let merged = UltraStore.merge(requests: [try decodeRequest(r.row)], into: [g: r.held, a: r.held], aliases: [:])

            var expected = r.held
            expected.state = r.six.state
            expected.stage = r.six.stage
            expected.delayed = r.six.delayed
            expected.reason = r.six.reason
            expected.charged = r.six.charged
            expected.cacheHit = r.six.cacheHit
            XCTAssertEqual(merged, [g: expected, a: expected], "[\(r.name)]")
        }
    }

    func test_merge_appliesTheListOldestFirst_soTheNewestRequestForAnEpisodeStands() throws {
        let audio = Self.processingAudio
        let rows: [(name: String, newestFirst: [[String: Any]], expected: UltraState)] = [
            ("ready over processing",
             [requestRow("ep-411", "ready", audio: audio, id: "new"), requestRow("ep-411", "processing", audio: audio, id: "old")], .ready),
            ("processing over failed",
             [requestRow("ep-411", "processing", audio: audio, id: "new"), requestRow("ep-411", "failed", audio: audio, id: "old")], .processing),
            ("failed over ready",
             [requestRow("ep-411", "failed", audio: audio, id: "new"), requestRow("ep-411", "ready", audio: audio, id: "old")], .failed),
        ]
        for r in rows {
            let requests = try r.newestFirst.map { try decodeRequest($0) }

            let merged = UltraStore.merge(requests: requests, into: [:], aliases: [:])

            XCTAssertEqual(merged[guidKey("ep-411")]?.state, r.expected, "[\(r.name)] under the guid key")
            XCTAssertEqual(merged[audioKey(audio)]?.state, r.expected, "[\(r.name)] under the audio key")
        }
    }

    func test_merge_aRowWithNoEntry_createsAMinimalState_holdingOnlyTheRowsFields() throws {
        let audio = Self.processingAudio
        let row = try decodeRequest(requestRow("ep-411", "processing", audio: audio, stage: "queued", delayed: false,
                                               charged: 0, cacheHit: false))

        let merged = UltraStore.merge(requests: [row], into: [:], aliases: [:])

        var expected = makeState("ep-411", audio, .processing)
        expected.stage = "queued"
        expected.delayed = false
        expected.charged = 0
        expected.cacheHit = false
        XCTAssertEqual(merged, [guidKey("ep-411"): expected, audioKey(audio): expected],
                       "guid and enclosure for identity, the six fields, and no result field of any kind")
    }

    func test_merge_findsTheEntryByEitherKey_orThroughAnAlias_andCreatesNoSecondEntry() throws {
        let audio = Self.processingAudio
        let g = guidKey("ep-411"), a = audioKey(audio)
        let other = guidKey("ep-300")
        let bystander = makeState("ep-300", "https://cdn.example.com/300.mp3", .unavailable)
        let old = entry("ep-411", audio, .processing)
        let ready = requestRow("ep-411", "ready", audio: audio, charged: 9)
        func dropping(_ key: String, from row: [String: Any]) -> [String: Any] {
            var copy = row
            copy[key] = nil
            return copy
        }
        let rows: [(name: String, episodes: [UltraEpisodeKey: UltraEpisodeState], aliases: [UltraEpisodeKey: UltraEpisodeKey],
                    row: [String: Any], keys: Set<UltraEpisodeKey>)] = [
            ("held under both keys", [g: old, a: old], [:], ready, [g, a]),
            ("held under the guid key only", [g: old], [:], ready, [g]),
            ("held under the audio key only", [a: old], [:], ready, [a]),
            ("the audio key is an alias of the guid entry", [g: old], [a: g], ready, [g]),
            ("the guid key is an alias of the audio entry", [a: old], [g: a], ready, [a]),
            ("an alias to an entry that is gone", [:], [a: g], ready, [g, a]),
            ("a row without an enclosure", [:], [:], dropping("enclosureUrl", from: ready), [g]),
            ("a row with an empty enclosure", [:], [:], requestRow("ep-411", "ready", audio: "", charged: 9), [g]),
            ("a row whose feed URL has no feed key is skipped", [:], [:],
             requestRow("ep-411", "ready", audio: audio, charged: 9, feedUrl: "example.com/feed"), []),
        ]
        for r in rows {
            var episodes = r.episodes
            episodes[other] = bystander

            let merged = UltraStore.merge(requests: [try decodeRequest(r.row)], into: episodes, aliases: r.aliases)

            XCTAssertEqual(Set(merged.keys), r.keys.union([other]), "[\(r.name)] exactly these keys, no second copy")
            XCTAssertEqual(merged[other], bystander, "[\(r.name)] bystander: another episode's entry is untouched")
            for key in r.keys {
                XCTAssertEqual(merged[key]?.state, .ready, "[\(r.name)] \(key.raw)")
                XCTAssertEqual(merged[key]?.charged, 9, "[\(r.name)] \(key.raw)")
            }
        }
    }

    /// The merge skips a row whose feed URL has no feed key, and `adopt(requests:)` logs one debug line per round when it
    /// skipped any. The count is what a log line cannot be asserted for here: it is the number in that line, and zero means no line.
    func test_requestsWithoutFeedKey_countsTheRowsTheMergeSkips_andNothingElse() throws {
        let audio = Self.processingAudio
        let rows: [(name: String, rows: [[String: Any]], expected: Int)] = [
            ("no rows", [], 0),
            ("every row has a feed key", [requestRow("ep-411", "processing", audio: audio), requestRow("ep-412", "ready")], 0),
            ("a row from a feed on another host is still keyed",
             [requestRow("elsewhere-1", "ready", feedUrl: "https://elsewhere.example.com/feed.xml")], 0),
            ("one row without a scheme has no key", [requestRow("ep-411", "ready", feedUrl: "example.com/feed")], 1),
            ("an empty feed URL has no key", [requestRow("ep-411", "ready", feedUrl: "")], 1),
            ("two of three, in any position",
             [requestRow("ep-1", "ready", feedUrl: "ftp://example.com/feed"), requestRow("ep-2", "ready"),
              requestRow("ep-3", "failed", feedUrl: "not a url")], 2),
        ]
        for row in rows {
            let requests = try row.rows.map { try decodeRequest($0) }
            XCTAssertEqual(UltraStore.requestsWithoutFeedKey(in: requests), row.expected, row.name)
        }
    }

    // MARK: refresh: the wiring

    func test_refresh_mergesTheRequestRows_ofTheServersFixture_underBothKeysOfEachRow() async throws {
        let h = try makeHarness()

        try await seedRefresh(h)

        let expected: [(guid: String, audio: String, state: UltraState, stage: String?, reason: String?, charged: Int?, cacheHit: Bool?)] = [
            ("ep-411", "https://cdn.example.com/411.mp3", .processing, "transcribing", nil, 0, false),
            ("ep-412", "https://cdn.example.com/412.mp3", .ready, nil, nil, 65, false),
            ("ep-410", "https://cdn.example.com/410.mp3", .ready, nil, nil, 14, true),
            ("ep-409", "https://cdn.example.com/409.mp3", .failed, nil, "enclosure_unavailable", 0, false),
        ]
        XCTAssertEqual(h.store.episodes.count, 8, "four rows, each under its guid key and its audio key")
        for row in expected {
            for key in [guidKey(row.guid), audioKey(row.audio)] {
                let held = try XCTUnwrap(h.store.episodes[key], "\(row.guid) under \(key.raw)")
                XCTAssertEqual(held.state, row.state, row.guid)
                XCTAssertEqual(held.stage, row.stage, row.guid)
                XCTAssertEqual(held.reason, row.reason, row.guid)
                XCTAssertEqual(held.charged, row.charged, row.guid)
                XCTAssertEqual(held.cacheHit, row.cacheHit, row.guid)
                XCTAssertNil(held.generation, "\(row.guid): results come only from loadEpisode")
                XCTAssertNil(held.summary, row.guid)
            }
        }
        let calls = await h.fake.calls
        XCTAssertFalse(calls.contains { $0.method == .episode || $0.method == .feedEpisodes },
                       "the merge reads nothing but the three poll reads")
    }

    func test_refresh_movesAWorkingEpisodeToReady_withoutAnotherRead() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-411", audio: Self.processingAudio)
        try await scriptRefresh(h.fake, rows: [requestRow("ep-411", "processing", audio: Self.processingAudio, stage: "transcribing",
                                                          delayed: false, charged: 0, cacheHit: false)])
        await h.store.refresh()
        XCTAssertEqual(h.store.episode(for: s)?.state, .processing, "precondition: the card is working")
        XCTAssertEqual(h.store.episode(for: s)?.stage, "transcribing")

        try await scriptRefresh(h.fake, rows: [requestRow("ep-411", "ready", audio: Self.processingAudio, charged: 22, cacheHit: false)])
        await h.store.refresh()

        let ready = try XCTUnwrap(h.store.episode(for: s))
        XCTAssertEqual(ready.state, .ready)
        XCTAssertNil(ready.stage, "a ready entry does not keep the stage it had")
        XCTAssertNil(ready.delayed)
        XCTAssertEqual(ready.charged, 22)
        XCTAssertNil(ready.generation, "the merge writes no results: the sheet's readiness reload fetches them")
        let reads = await h.fake.callCount(.episode) + h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(reads, 0)
    }

    func test_refresh_keepsTheResultsOfAnEpisodeLoadedBefore_andUpdatesItsCharge() async throws {
        let h = try makeHarness()
        let s = try subject()
        let full = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: full, retryAfterSec: nil)))
        await h.store.loadEpisode(s)
        try await scriptRefresh(h.fake, rows: [requestRow("ep-412", "ready", audio: Self.readyAudio, charged: 70, cacheHit: true)])

        await h.store.refresh()

        let after = try XCTUnwrap(h.store.episode(for: s))
        XCTAssertEqual(after.generation, 1)
        XCTAssertEqual(after.summary, full.summary)
        XCTAssertEqual(after.moments, full.moments)
        XCTAssertEqual(after.charged, 70, "the request's figure replaces the one read earlier")
        XCTAssertEqual(after.cacheHit, true)
        await h.store.loadEpisode(s)
        let reads = await h.fake.callCount(.episode)
        XCTAssertEqual(reads, 1, "the results are still held, so nothing is fetched again")
    }

    func test_refresh_anUnchangedRequestList_performsNoObservedWriteOnTheEpisodes() async throws {
        let h = try makeHarness()
        try await seedRefresh(h)
        let fired = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = h.store.episodes
        } onChange: {
            fired.withLock { $0 += 1 }
        }

        await h.store.refresh()   // the same scripted answer again
        XCTAssertEqual(fired.withLock { $0 }, 0, "an identical list must invalidate no reader of the episode index")

        // Control: the same tracking does fire when a row really changes, so the zero above is not vacuous.
        try await scriptRefresh(h.fake, rows: [requestRow("ep-411", "ready", audio: Self.processingAudio, charged: 5)])
        await h.store.refresh()
        XCTAssertEqual(fired.withLock { $0 }, 1, "a changed row must invalidate the tracked reader")
    }

    func test_refresh_aRoundThatStartedInAnOlderEpoch_mergesNothing() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-411", audio: Self.processingAudio)
        try await scriptRefresh(h.fake, rows: [requestRow("ep-411", "processing", audio: Self.processingAudio, stage: "queued")])
        await h.fake.holdRequests()
        let store = h.store
        let round = Task { await store.refresh() }
        await waitForCalls(h.fake, .requests)
        store.advisoryDidChange(isUltra: true, account: Self.account)   // the store stays enabled and the epoch moves on
        await h.fake.releaseRequests()
        await round.value

        XCTAssertTrue(store.episodes.isEmpty, "a round that began in an older epoch adopts nothing, the episode index included")
        XCTAssertNil(store.episode(for: s))

        // Control: a round that starts in the new epoch does merge.
        await store.refresh()
        XCTAssertEqual(store.episode(for: s)?.state, .processing)
    }

    /// A request row for a podcast that is not in the library merges by its own keys. No library lookup, no read, no crash.
    func test_refresh_mergesARowForAPodcastOutsideTheLibrary_byItsOwnKeys() async throws {
        let h = try makeHarness()   // the library holds only the show.xml feed
        let elsewhere = "https://elsewhere.example.com/feed.xml"
        let audio = "https://cdn.example.com/elsewhere-1.mp3"
        let browsed = try subject(guid: "elsewhere-1", audio: audio, feed: elsewhere)
        try await scriptRefresh(h.fake, rows: [
            requestRow("elsewhere-1", "processing", audio: audio, stage: "downloading", feedUrl: elsewhere),
            requestRow("ep-411", "processing", audio: Self.processingAudio, stage: "queued"),
        ])

        await h.store.refresh()

        XCTAssertEqual(h.store.episode(for: browsed)?.state, .processing)
        XCTAssertEqual(h.store.episode(for: browsed)?.stage, "downloading")
        XCTAssertEqual(h.store.episode(for: try subject(guid: "ep-411", audio: Self.processingAudio))?.state, .processing,
                       "bystander: the library podcast's row merges as before")
        XCTAssertEqual(h.store.episodes.count, 4, "two rows, two keys each")
        let feedReads = await h.fake.callCount(.feedEpisodes)
        XCTAssertEqual(feedReads, 0, "the merge needs no library lookup and sends no read")
    }
}

// MARK: - A 429 on an unlock is the generic failure

extension UltraStoreReadsAndActionsTests {

    func test_handle_aRateLimit_recordsTheGenericFailure_onlyForAnUnlockInTheCurrentEpoch() throws {
        let key = UltraEpisodeKey.guid(feedKey: Self.feedKey, guid: "ep-412")
        let generic = UltraAttempt(submitting: false, refusal: .reason(nil), answer: nil)
        let rows: [(name: String, context: UltraCallContext, epochOffset: Int, attempts: [UltraEpisodeKey: UltraAttempt], limited: Bool)] = [
            ("a read", .read, 0, [:], true),
            ("an unlock", .unlock(key), 0, [key: generic], true),
            ("a follow (setFollowing adds its own generic word after handle returns)", .follow(feedKey: Self.feedKey), 0, [:], true),
            ("an unlock that started in an older epoch", .unlock(key), -1, [:], false),
        ]
        for row in rows {
            let h = try makeHarness()

            h.store.handle(YourPodsProError.rateLimited(retryAfterSec: 60), startedIn: h.store.epoch + row.epochOffset, context: row.context)

            XCTAssertEqual(h.store.attempts, row.attempts, "[\(row.name)]")
            XCTAssertEqual(h.store.rateLimitedUntil != nil, row.limited, "[\(row.name)] the limit is set in the current epoch only")
            XCTAssertTrue(h.store.followRefusal.isEmpty, "[\(row.name)] handle writes no follow word for a 429")
            XCTAssertTrue(h.store.isEnabled, "[\(row.name)] a 429 never disables Ultra")
        }
    }

    /// A 429 while another episode is submitting marks only the episode whose unlock got it.
    func test_unlock_aRateLimitOnOneEpisode_marksOnlyThatEpisode_andLeavesAnotherSubmitting() async throws {
        let h = try makeHarness()
        let a = try subject(guid: "ep-412", audio: Self.readyAudio)
        let b = try subject(guid: "ep-411", audio: Self.processingAudio)
        let keyA = try XCTUnwrap(a.keys.first)
        let keyB = try XCTUnwrap(b.keys.first)
        let processing = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
        let store = h.store
        // The fake captures the scripted result when a call ARRIVES and parks it afterwards, so re-scripting between two parked
        // calls gives each its own answer: A's call carries the 429, B's carries the success.
        await h.fake.hold(.unlock)
        await h.fake.script(unlock: .failure(YourPodsProError.rateLimited(retryAfterSec: 60)))
        let first = Task { await store.unlock(a) }
        await waitForCalls(h.fake, .unlock, times: 1)
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: processing, retryAfterSec: 15)))
        let second = Task { await store.unlock(b) }
        await waitForCalls(h.fake, .unlock, times: 2)
        XCTAssertEqual(store.attempts[keyA]?.submitting, true, "precondition: A is in flight")
        XCTAssertEqual(store.attempts[keyB]?.submitting, true, "precondition: B is in flight")

        await h.fake.releaseOldest(.unlock)   // A's 429 lands while B is still outstanding
        await first.value

        XCTAssertEqual(store.attempts[keyA], UltraAttempt(submitting: false, refusal: .reason(nil), answer: nil), "A reads as the generic failure")
        XCTAssertEqual(store.attempts[keyB]?.submitting, true, "B keeps submitting until its own answer lands")
        XCTAssertNil(store.attempts[keyB]?.refusal, "B is not marked failed by A's 429")
        XCTAssertTrue(store.isRateLimited)

        await h.fake.release(.unlock)
        await second.value
        XCTAssertEqual(store.attempts[keyB], UltraAttempt(submitting: false, refusal: nil, answer: processing), "B's own answer lands")
        XCTAssertEqual(store.episode(for: b), processing)
    }

    func test_unlock_afterTheLimitPasses_aFreshTapClearsTheGenericFailure() async throws {
        let h = try makeHarness()
        let processing = try fixture(UltraEpisodeState.self, "ultra-episode-processing-response")
        let s = try subject(guid: "ep-411", audio: Self.processingAudio)
        let key = try XCTUnwrap(s.keys.first)
        await h.fake.script(unlock: .failure(YourPodsProError.rateLimited(retryAfterSec: 60)))
        await h.store.unlock(s)
        XCTAssertEqual(h.store.attempts[key]?.refusal, UltraAttemptRefusal.reason(nil), "precondition: the card reads failed")
        XCTAssertTrue(h.store.isRateLimited)

        await h.store.unlock(s)   // still limited: sends nothing and does not clear the failure
        var count = await h.fake.callCount(.unlock)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(h.store.attempts[key]?.refusal, UltraAttemptRefusal.reason(nil), "a tap the limit blocks changes nothing")

        h.world.now = h.world.now.addingTimeInterval(61)
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: processing, retryAfterSec: 15)))
        await h.store.unlock(s)

        count = await h.fake.callCount(.unlock)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(h.store.attempts[key], UltraAttempt(submitting: false, refusal: nil, answer: processing),
                       "Try again after the limit clears the generic failure")
    }
}

// MARK: - A stale `failed` is dropped

extension UltraStoreReadsAndActionsTests {

    private static let audio409 = "https://cdn.example.com/409.mp3"
    private static let audio408 = "https://cdn.example.com/408.mp3"

    /// Holds `rows` by a feed read, the way a reopened sheet would.
    private func seedFeed(_ store: UltraStore, _ fake: FakeUltraAPI, _ rows: [UltraEpisodeState]) async {
        let feed = UltraFeedEpisodes(following: false, episodes: rows, feed: UltraFeedInfo(supported: true, reason: nil))
        await fake.script(feedEpisodes: .success(feed))
        await store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
    }

    // MARK: Path 1: the single read answers 404 not_unlocked

    /// A server client duty that widens the stale-failure drop: `404 not_unlocked` for an episode held as unlocked
    /// (ready, processing or failed, with results or without) drops that episode's cached state, so a purge made elsewhere, or by an
    /// older server that sends no `ultraPurgedAt`, takes it off this device. A row that was never unlocked (available, unavailable)
    /// stays.
    func test_loadEpisode_notUnlocked_dropsWhatWasHeldAsUnlocked_neverAnAvailableOrUnavailableRow() async throws {
        let rows: [(name: String, held: UltraEpisodeState, dropped: Bool)] = [
            ("failed, no results", makeState("ep-409", Self.audio409, .failed), true),
            ("failed, holding results", makeState("ep-409", Self.audio409, .failed, generation: 1), true),
            ("available", makeState("ep-409", Self.audio409, .available), false),
            ("processing", makeState("ep-409", Self.audio409, .processing), true),
            ("unavailable", makeState("ep-409", Self.audio409, .unavailable), false),
            ("ready, no results", makeState("ep-409", Self.audio409, .ready), true),
            ("ready, holding results", makeState("ep-409", Self.audio409, .ready, generation: 1), true),
        ]
        for row in rows {
            let h = try makeHarness()
            let bystander = makeState("ep-408", Self.audio408, .failed)
            await seedFeed(h.store, h.fake, [row.held, bystander])
            let s = try subject(guid: "ep-409", audio: Self.audio409)
            XCTAssertEqual(h.store.episode(for: s), row.held, "[\(row.name)] precondition: the entry is held")
            XCTAssertEqual(h.store.episodes.count, 4, "[\(row.name)] precondition: two entries, two keys each")
            await h.fake.script(episode: .success(nil))   // 404 not_unlocked: the client returns nil

            await h.store.loadEpisode(s, fresh: true)

            let reads = await h.fake.callCount(.episode)
            XCTAssertEqual(reads, 1, "[\(row.name)] the read was made")
            XCTAssertEqual(h.store.episode(for: s), row.dropped ? nil : row.held, "[\(row.name)]")
            XCTAssertEqual(h.store.episodes.count, row.dropped ? 2 : 4, "[\(row.name)] a dropped entry leaves neither of its two keys")
            XCTAssertEqual(h.store.episode(for: try subject(guid: "ep-408", audio: Self.audio408))?.state, .failed,
                           "[\(row.name)] bystander: another episode's failure is not this subject's")
        }
    }

    func test_loadEpisode_notUnlocked_dropsAFailedEntryReachedThroughAnAlias() async throws {
        let h = try makeHarness()
        let resolved = makeState("ep-409", nil, .failed)   // the server states no enclosure, so the row's audio key is an alias
        let row = try subject(guid: nil, audio: Self.audio409)
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: resolved, retryAfterSec: nil)))
        await h.store.loadEpisode(row)
        XCTAssertEqual(h.store.aliases.count, 1, "precondition: the audio key points at the guid entry")
        XCTAssertEqual(h.store.episode(for: row), resolved, "precondition")
        await h.fake.script(episode: .success(nil))

        await h.store.loadEpisode(row)

        XCTAssertNil(h.store.episode(for: row))
        XCTAssertTrue(h.store.episodes.isEmpty, "the entry went from under its guid key, not only the alias")
    }

    // MARK: Path 2: a refresh no longer lists the request

    func test_refresh_dropsAFailedEntry_whoseRequestIsNoLongerListed() async throws {
        let h = try makeHarness()
        let r409 = requestRow("ep-409", "failed", audio: Self.audio409, reason: "enclosure_unavailable", charged: 0, cacheHit: false)
        let r408 = requestRow("ep-408", "failed", audio: Self.audio408, reason: "enclosure_unavailable", charged: 0, cacheHit: false)
        let s409 = try subject(guid: "ep-409", audio: Self.audio409)
        let s408 = try subject(guid: "ep-408", audio: Self.audio408)
        try await scriptRefresh(h.fake, rows: [r409, r408])
        await h.store.refresh()
        XCTAssertEqual(h.store.episode(for: s409)?.state, .failed, "precondition: the merge holds the failure")
        XCTAssertEqual(h.store.episodes.count, 4)

        try await scriptRefresh(h.fake, rows: [r408])   // ep-409 was queued or finished for someone else: its request left the list
        await h.store.refresh()

        XCTAssertNil(h.store.episode(for: s409), "the stale failure is gone")
        XCTAssertEqual(h.store.episodes.count, 2, "and neither of its two keys is left")
        XCTAssertEqual(h.store.episode(for: s408)?.state, .failed, "bystander: its request is still listed")
    }

    /// Another server client duty that widens the stale-failure drop: a request that leaves a list SHORTER than the `limit`
    /// asked for takes its episode's cached unlock with it (ready, processing or failed, results or not). A row that was never unlocked
    /// (available, unavailable) stays.
    func test_refresh_whenARequestLeavesAShortList_dropsItsUnlock_keepsANeverUnlockedRow() async throws {
        let rows: [(name: String, entry: UltraEpisodeState, dropped: Bool)] = [
            ("a failure that holds results", makeState("ep-409", Self.audio409, .failed, generation: 1), true),
            ("an episode processed for someone else", makeState("ep-409", Self.audio409, .available), false),
            ("an episode being processed again", makeState("ep-409", Self.audio409, .processing), true),
            ("a ready episode", makeState("ep-409", Self.audio409, .ready), true),
            ("a ready episode holding results", makeState("ep-409", Self.audio409, .ready, generation: 2), true),
            ("an episode that can never be processed", makeState("ep-409", Self.audio409, .unavailable), false),
        ]
        for row in rows {
            let h = try makeHarness()
            let s = try subject(guid: "ep-409", audio: Self.audio409)
            try await scriptRefresh(h.fake, rows: [requestRow("ep-409", "failed", audio: Self.audio409, reason: "enclosure_unavailable")])
            await h.store.refresh()
            await seedFeed(h.store, h.fake, [row.entry])   // a later feed read: the server's word replaces the merged failure
            XCTAssertEqual(h.store.episode(for: s), row.entry, "[\(row.name)] precondition")

            try await scriptRefresh(h.fake, rows: [])
            await h.store.refresh()

            XCTAssertEqual(h.store.episode(for: s), row.dropped ? nil : row.entry, "[\(row.name)] its request left a short list")
        }
    }

    /// That duty's other half: a list as long as the `limit` asked for (200) may simply have pushed the request off its end, so an unlock
    /// that is no longer listed stays. Only a stale failure without results goes, as the stale-failure drop already had it.
    func test_refresh_whenARequestLeavesAFullList_keepsItsUnlock() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-409", audio: Self.audio409)
        try await scriptRefresh(h.fake, rows: [requestRow("ep-409", "ready", audio: Self.audio409)])
        await h.store.refresh()
        XCTAssertEqual(h.store.episode(for: s)?.state, .ready, "precondition: the merge holds the unlock")

        let full = (0..<200).map { requestRow("ep-other-\($0)", "ready") }
        try await scriptRefresh(h.fake, rows: full)
        await h.store.refresh()

        XCTAssertEqual(h.store.requests.count, 200, "precondition: the list is as long as the limit asked for")
        XCTAssertEqual(h.store.episode(for: s)?.state, .ready, "pushed off a full list, the unlock stays")
    }

    /// A full list is judged by the rows the server sent, not by the rows this build could read: one undecodable row in a list of 200
    /// does not make it short, so an unlock pushed off its end stays.
    func test_refresh_whenAFullListHasAnUnreadableRow_keepsTheUnlockItNoLongerLists() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-409", audio: Self.audio409)
        try await scriptRefresh(h.fake, rows: [requestRow("ep-409", "ready", audio: Self.audio409)])
        await h.store.refresh()
        XCTAssertEqual(h.store.episode(for: s)?.state, .ready, "precondition: the merge holds the unlock")

        let full = (0..<199).map { requestRow("ep-other-\($0)", "ready") } + [["guid": "no-id-or-feed", "state": "ready"]]
        try await scriptRefresh(h.fake, rows: full)
        await h.store.refresh()

        XCTAssertEqual(h.store.requests.count, 199, "precondition: the unreadable row was dropped")
        XCTAssertEqual(h.store.episode(for: s)?.state, .ready, "the server sent 200 rows: the list is full, and the unlock stays")
    }

    func test_refresh_keepsAFailedEntry_whenANewerRequestForTheSameEpisodeIsListed() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-409", audio: Self.audio409)
        try await scriptRefresh(h.fake, rows: [requestRow("ep-409", "failed", audio: Self.audio409, id: "first", reason: "enclosure_unavailable")])
        await h.store.refresh()
        // A feed read adds a field no request row ever carries, so "merged into" and "dropped, then rebuilt from the row" differ.
        await seedFeed(h.store, h.fake, [entry("ep-409", Self.audio409, .failed) { $0.estimatedCredits = 14 }])
        XCTAssertEqual(h.store.episode(for: s)?.estimatedCredits, 14, "precondition")

        // The first request left the list, but the user asked again: the episode is listed under another request id.
        try await scriptRefresh(h.fake, rows: [requestRow("ep-409", "processing", audio: Self.audio409, id: "second", stage: "queued")])
        await h.store.refresh()

        XCTAssertEqual(h.store.episode(for: s)?.state, .processing, "listed again, so it is merged")
        XCTAssertEqual(h.store.episode(for: s)?.stage, "queued")
        XCTAssertEqual(h.store.episode(for: s)?.estimatedCredits, 14, "merged into, not dropped and rebuilt from the row")
    }

    func test_refresh_dropsNothing_forAFailedEntryNoRequestEverListed() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-409", audio: Self.audio409)
        await seedFeed(h.store, h.fake, [makeState("ep-409", Self.audio409, .failed)])
        XCTAssertEqual(h.store.episode(for: s)?.state, .failed, "precondition: a failure from a feed read")

        for _ in 0..<2 {
            try await scriptRefresh(h.fake, rows: [])
            await h.store.refresh()
        }

        XCTAssertEqual(h.store.episode(for: s)?.state, .failed, "only an entry whose request left the list is dropped, not every failure")
    }
}

// MARK: - Scenarios: the store's outputs, run through the card's resolver

extension UltraStoreReadsAndActionsTests {

    private static let audio500 = "https://cdn.example.com/500.mp3"
    private static let audio501 = "https://cdn.example.com/501.mp3"

    /// The card the sheet would draw for `s` right now: the store's own episode, credits and attempt for it, and the memory the view keeps
    /// (`sawUnready`, moved on exactly as the view moves it). `feed` is what the sheet hands a podcast outside the library; a one-hour
    /// feed-stated length makes the estimate 66 at the fixture's rates.
    private func cardNow(_ h: Harness, _ s: UltraSubject, seen: inout Bool, feed: UltraFeedInfo? = UltraFeedInfo(supported: true, reason: nil),
                         durationSec: Int? = 3600) -> UltraCardState {
        let episode = h.store.episode(for: s)
        seen = UltraCardMemory.sawUnready(previous: seen, feed: feed, episode: episode)
        return UltraCardState.resolve(feed: feed, episode: episode, credits: h.store.credits, durationSec: durationSec,
                                      sawUnready: seen, attempt: h.store.attempt(for: s))
    }

    /// Scenario: the listener unlocks an episode the server has not processed. The unlock answer is processing, the next poll lists the
    /// request ready, and the card goes Unlock, Working, Ready with the server's charge. The held entry is ready without results
    /// (the merge writes none), which is what flips the sheet's task key so the results are read.
    func test_Scenario_unlockThenPoll_goesUnlock_Working_Ready_andHoldsNoResultsYet() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-500", audio: Self.audio500)
        try await scriptRefresh(h.fake, rows: [])
        await h.store.refresh()
        var seen = false
        XCTAssertEqual(cardNow(h, s, seen: &seen), .unlock(cost: 66, lengthKnown: true, already: false, balance: 1934),
                       "an episode the server does not know: the estimate from a one-hour length")

        let queued = entry("ep-500", Self.audio500, .processing) { $0.stage = "queued"; $0.delayed = false }
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: queued, retryAfterSec: 15)))
        await h.store.unlock(s)
        XCTAssertEqual(cardNow(h, s, seen: &seen), .working(stage: "queued", delayed: false), "the unlock answer is processing")

        try await scriptRefresh(h.fake, rows: [requestRow("ep-500", "ready", audio: Self.audio500, charged: 66, cacheHit: false)])
        await h.store.refresh()

        XCTAssertEqual(cardNow(h, s, seen: &seen), .ready(charged: 66), "the poll listed the request ready: Ready, with the server's figure")
        let held = try XCTUnwrap(h.store.episode(for: s))
        XCTAssertEqual(held.state, .ready)
        XCTAssertNil(held.generation, "the merge writes no results, so the sheet's key term (state == .ready) flips and loadEpisode runs")
    }

    /// Scenario: the listener unlocks the episode that is playing and closes the sheet; minutes later the poll lists
    /// the request ready. That list-form row holds no results, yet it is the moment the playing item's chapters can switch to Ultra's, so
    /// the store must tell `onFilesChanged` once. The chapters' re-check then asks for the choice, which reads the results once; their
    /// arrival fires again, and a poll that repeats the same rows fires nothing. This is also what a cold launch needs: the first poll
    /// after launch lists every ready request, and the restored item loaded its chapters before the store held a row.
    func test_Scenario_aPollListsThePlayingEpisodeReady_firesOnce_andTheChaptersReadItsResultsOnce() async throws {
        let h = try makeHarness()
        let playing = queueItem()
        let s = try subject()
        var fired = 0
        h.store.onFilesChanged = { fired += 1 }

        try await scriptRefresh(h.fake, rows: [requestRow("ep-412", "processing", audio: Self.readyAudio)])
        await h.store.refresh()
        XCTAssertEqual(h.store.episode(for: s)?.state, .processing, "precondition: the poll lists the request processing")
        XCTAssertEqual(fired, 0, "a row that is not ready is nothing for the chapters to read")

        try await scriptRefresh(h.fake, rows: [requestRow("ep-412", "ready", audio: Self.readyAudio, charged: 66, cacheHit: false)])
        await h.store.refresh()
        XCTAssertEqual(h.store.episode(for: s)?.state, .ready, "precondition: the poll lists it ready")
        XCTAssertNil(h.store.episode(for: s)?.generation, "precondition: the merge writes no results")
        XCTAssertEqual(fired, 1, "the row turned ready: the playing item's chapters must be asked again")

        try await scriptReadyResults(h)
        let choice = await h.store.ultraChapterChoice(for: playing)
        XCTAssertEqual(choice, UltraChapterChoice(url: Self.readyChaptersUrl, preferred: true, measuredDurationSec: 3541),
                       "the re-check finds Ultra's chapters for the playing item")
        let reads = await h.fake.callCount(.episode)
        XCTAssertEqual(reads, 1, "and reads the results once to do it")
        XCTAssertEqual(fired, 2, "the results' arrival fires again, with the addresses readable")

        try await scriptRefresh(h.fake, rows: [requestRow("ep-412", "ready", audio: Self.readyAudio, charged: 66, cacheHit: false)])
        await h.store.refresh()
        XCTAssertEqual(fired, 2, "a poll that lists the same ready request again changes nothing: no loop")
        let readsAfter = await h.fake.callCount(.episode)
        XCTAssertEqual(readsAfter, 1, "and reads nothing")
    }

    /// Scenario: the server answers an unlock with a 429. The card is the generic Failed card, Try again does nothing until the wait
    /// passes, and a tap after it works again.
    func test_Scenario_aRateLimitedUnlock_isFailed_untilTheWaitPasses_thenTryAgainWorks() async throws {
        let h = try makeHarness()
        let s = try subject(guid: "ep-501", audio: Self.audio501)
        try await scriptRefresh(h.fake, rows: [])
        await h.store.refresh()
        var seen = false
        await h.fake.script(unlock: .failure(YourPodsProError.rateLimited(retryAfterSec: 60)))

        await h.store.unlock(s)

        let failed = cardNow(h, s, seen: &seen)
        XCTAssertEqual(failed, .failed(reason: nil), "a 429 reads as the generic failed card, never a spinner or silence")
        XCTAssertTrue(h.store.isRateLimited)
        let credits = try XCTUnwrap(h.store.credits)
        let retry = UltraUnlockFigures.resolve(episode: h.store.episode(for: s), credits: credits, durationSec: 3600)
        XCTAssertEqual(UltraUnlockAction.decide(state: failed, instant: false, rateLimited: h.store.isRateLimited, retryFigures: retry),
                       .none, "Try again is inert while the wait lasts")

        h.world.now = h.world.now.addingTimeInterval(61)
        XCTAssertFalse(h.store.isRateLimited, "the wait has passed")
        XCTAssertEqual(UltraUnlockAction.decide(state: failed, instant: false, rateLimited: h.store.isRateLimited, retryFigures: retry),
                       .confirm(cost: 66, lengthKnown: true, already: false, balance: 1934), "and Try again asks again, with the fresh figures")
        let queued = entry("ep-501", Self.audio501, .processing) { $0.stage = "queued"; $0.delayed = false }
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: queued, retryAfterSec: 15)))
        await h.store.unlock(s)
        XCTAssertEqual(cardNow(h, s, seen: &seen), .working(stage: "queued", delayed: false), "the next tap clears the failure")
    }

    /// Scenario: an episode somebody has processed already (a cache hit). It is not free: the server charges ceil(full x permille / 1000),
    /// 14 of a full 66 here, so the card asks first with that figure, and the unlock answers ready at once with the results.
    func test_Scenario_aCacheHit_isNotFree_asksFirst_thenIsReadyAtOnceWithItsResults() async throws {
        let h = try makeHarness()
        let s = try subject()   // ep-412
        try await scriptRefresh(h.fake, rows: [])
        await h.store.refresh()
        await seedFeed(h.store, h.fake, [entry("ep-412", Self.readyAudio, .available) { $0.estimatedCredits = 14 }])
        let feed = h.store.feed(forFeedUrl: Self.feedUrl)?.feed
        var seen = false

        let offer = cardNow(h, s, seen: &seen, feed: feed)

        XCTAssertEqual(offer, .unlock(cost: 14, lengthKnown: true, already: true, balance: 1934), "the discounted cost the server stated")
        XCTAssertEqual(UltraUnlockAction.decide(state: offer, instant: false, rateLimited: false),
                       .confirm(cost: 14, lengthKnown: true, already: true, balance: 1934), "14 is a real charge, so the dialog still appears")

        var ready = try fixture(UltraEpisodeState.self, "ultra-episode-ready-response")
        ready.charged = 14
        ready.cacheHit = true
        await h.fake.script(unlock: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))
        await h.store.unlock(s)

        XCTAssertEqual(cardNow(h, s, seen: &seen, feed: feed), .ready(charged: 14), "ready at once, and the card names the charge it was told")
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "the answer carried the results, so the sheet draws them")
        XCTAssertEqual(h.store.episode(for: s)?.cacheHit, true)
    }

    // MARK: The 200-row cap

    /// A failed request that the 200-row window pushes out of the list is "no longer listed", so its entry is dropped, as the web does
    /// (known and agreed: at the cap a new request scrolls the oldest one off). One at the cap exactly stays.
    func test_refresh_aFailedRequestPastTheTwoHundredthRow_isDropped_butOneAtTheCapStays() async throws {
        func filler(_ n: Int) -> [String: Any] {
            requestRow("filler-\(n)", "ready", audio: "https://cdn.example.com/filler-\(n).mp3", charged: 1, cacheHit: false)
        }
        let failed = requestRow("ep-409", "failed", audio: Self.audio409, reason: "enclosure_unavailable", charged: 0, cacheHit: false)
        let s409 = try subject(guid: "ep-409", audio: Self.audio409)
        let lastKept = try subject(guid: "filler-198", audio: "https://cdn.example.com/filler-198.mp3")
        let atTheCap = (0..<199).map(filler) + [failed]             // 200 rows, the failed one the oldest
        let oneOver = [filler(199)] + atTheCap                      // 201 rows: the failed one is the 201st
        let rows: [(name: String, second: [[String: Any]], listed: Bool)] = [
            ("the same 200 rows again", atTheCap, true),
            ("a newer request pushes the failed one to the 201st", oneOver, false),
        ]
        for row in rows {
            let h = try makeHarness()
            try await scriptRefresh(h.fake, rows: atTheCap)
            await h.store.refresh()
            XCTAssertEqual(h.store.requests.count, 200, "[\(row.name)] precondition: the window is full")
            XCTAssertEqual(h.store.episode(for: s409)?.state, .failed, "[\(row.name)] precondition: the merge holds the failure")

            try await scriptRefresh(h.fake, rows: row.second)
            await h.store.refresh()

            XCTAssertEqual(h.store.requests.count, 200, "[\(row.name)] the list is capped at 200")
            let expected: UltraState? = row.listed ? .failed : nil
            XCTAssertEqual(h.store.episode(for: s409)?.state, expected, "[\(row.name)]")
            XCTAssertEqual(h.store.episode(for: lastKept)?.state, .ready, "[\(row.name)] bystander: the 200th row is kept")
        }
    }
}

// MARK: - The Enhanced share item's offer

extension UltraStoreReadsAndActionsTests {

    /// Holds `credits` the way a poll tick would, with the vendored requests and follows.
    private func seedCredits(_ h: Harness, _ name: String) async throws {
        let credits = try fixture(UltraCredits.self, name)
        let requests = try fixture(UltraRequestsAnswer.self, "ultra-requests-response")
        let follows = try fixture(UltraFollowsAnswer.self, "ultra-follows-response").follows
        await h.fake.script(requests: .success(requests), credits: .success(credits), follows: .success(follows))
        await h.store.refresh()
        XCTAssertEqual(h.store.credits?.balance, 1934, "precondition: credits adopted")
    }

    private static let enhancedResetsAt = Date(timeIntervalSince1970: 1_793_523_600)

    func test_enhancedShareOffer_isMade_onAReadyEpisodeThisAccountUnlocked_whileTheServerSendsEnhancedShares() async throws {
        let h = try makeHarness()
        try await seedCredits(h, "ultra-credits-enhanced-response")
        await seedFeed(h.store, h.fake, [makeState("ep-412", Self.readyAudio, .ready)])
        let s = try subject()

        XCTAssertEqual(h.store.enhancedShareOffer(for: s, feedLogin: .absent),
                       EnhancedShareOffer(left: 2, limit: 3, resetsAt: Self.enhancedResetsAt))
    }

    /// The pin that keeps the app a no-op while the server's switch is closed: `GET /ultra/credits` without `enhancedShares`
    /// (the switch-closed fixture) offers no item, on an episode that would otherwise qualify.
    func test_enhancedShareOffer_isNeverMade_whileTheCreditsCarryNoEnhancedShares() async throws {
        let h = try makeHarness()
        try await seedCredits(h, "ultra-credits-response")
        await seedFeed(h.store, h.fake, [makeState("ep-412", Self.readyAudio, .ready)])

        XCTAssertNil(h.store.enhancedShareOffer(for: try subject(), feedLogin: .absent))
    }

    func test_enhancedShareOffer_isNotMade_forAnEpisodeNotReadyOnThisAccount_orAShowcasePodcast() async throws {
        let h = try makeHarness()
        try await seedCredits(h, "ultra-credits-enhanced-response")
        for state in [UltraState.available, .processing, .failed, .unavailable] {
            await seedFeed(h.store, h.fake, [makeState("ep-412", Self.readyAudio, state)])
            XCTAssertNil(h.store.enhancedShareOffer(for: try subject(), feedLogin: .absent), "\(state)")
        }
        XCTAssertNil(h.store.enhancedShareOffer(for: try subject(guid: "ep-999", audio: "https://cdn.example.com/999.mp3"), feedLogin: .absent),
                                                "an episode the store holds nothing for")

        // A showcase podcast, by its own read's flag: every share of it is already enhanced.
        let showcase = UltraFeedEpisodes(following: false, episodes: [makeState("ep-412", Self.readyAudio, .ready)],
                                         feed: UltraFeedInfo(supported: true, reason: nil), showcase: true)
        await h.fake.script(feedEpisodes: .success(showcase))
        await h.store.loadFeed(feedUrl: Self.feedUrl, fresh: true)
        XCTAssertEqual(h.store.episode(for: try subject())?.state, .ready, "precondition: the row is ready")
        XCTAssertNil(h.store.enhancedShareOffer(for: try subject(), feedLogin: .absent))
    }

    func test_enhancedShareOffer_isNotMade_withUltraOff() async throws {
        let h = try makeHarness(enabled: false)
        XCTAssertNil(h.store.enhancedShareOffer(for: try subject(), feedLogin: .absent))
    }

    /// The share answer's `enhancedLeft` moves the held count to what the server said, so the subtitle is right at once. With no
    /// count held (the switch closed) it adds none: the item stays off.
    func test_noteEnhancedSharesLeft_adoptsTheServersCount_andNeverTurnsTheFeatureOn() async throws {
        let h = try makeHarness()
        try await seedCredits(h, "ultra-credits-enhanced-response")
        await seedFeed(h.store, h.fake, [makeState("ep-412", Self.readyAudio, .ready)])
        let s = try subject()

        h.store.noteEnhancedSharesLeft(0)
        XCTAssertEqual(h.store.enhancedShareOffer(for: s, feedLogin: .absent),
                       EnhancedShareOffer(left: 0, limit: 3, resetsAt: Self.enhancedResetsAt), "none left: still offered")
        h.store.noteEnhancedSharesLeft(3)
        XCTAssertEqual(h.store.enhancedShareOffer(for: s, feedLogin: .absent)?.left, 3)
        h.store.noteEnhancedSharesLeft(9)
        XCTAssertEqual(h.store.enhancedShareOffer(for: s, feedLogin: .absent)?.left, 3, "never more than the limit")

        let closed = try makeHarness()
        try await seedCredits(closed, "ultra-credits-response")
        closed.store.noteEnhancedSharesLeft(2)
        XCTAssertNil(closed.store.credits?.enhancedShares)
    }
}
