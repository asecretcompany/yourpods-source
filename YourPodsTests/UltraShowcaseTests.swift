import XCTest
@testable import YourPods

/// Showcase podcasts: the store's second rule beside
/// `isEnabled`. A feed is a showcase feed when the active profile has a YourPods client and the feed's key is in this session's
/// `GET /ultra/showcase` answer. Showcase reads have their own cache, epoch, in-flight registry and call context, so neither
/// `disable()` nor a refusal touches Ultra or Pro state, and an account change drops everything.
///
/// Against a fake `UltraAPI`: no network, no SwiftData, no real time. A held `feedEpisodes` parks in the fake until released, and
/// the test waits for it by polling with `Task.yield()`, never by sleeping.
@MainActor
final class UltraShowcaseStoreTests: XCTestCase {

    // MARK: Fixtures and harness

    private static let account = "listener@example.com"
    private static let otherAccount = "other@example.com"
    private static let listedUrl = "https://feeds.example.com/showcase.xml"
    private static let listedKey = "feeds.example.com/showcase.xml"
    private static let secondUrl = "https://feeds.example.com/second.xml"
    private static let otherUrl = "https://feeds.example.com/other.xml"
    private static let readyAudio = "https://cdn.example.com/412.mp3"
    private static let transcriptUrl = "https://cdn.yourpods.app/transcripts/412.json"
    private static let listed = [UltraShowcaseFeed(feedUrl: listedUrl, title: "Showcase Show")]

    @MainActor
    private final class World {
        var library: [UltraLibraryEntry]
        /// False plays a Vault, Nextcloud or gPodder profile: the app's `api` closure answers nil without a YourPods client.
        var apiPresent = true
        init(library: [UltraLibraryEntry]) { self.library = library }
    }

    private struct Harness {
        let store: UltraStore
        let fake: ShowcaseFakeAPI
        let scheduler: UltraRefreshScheduler
        let world: World
        let settings: SettingsManager
        let subscriptions: SubscriptionManager
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "UltraShowcaseStoreTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    /// The `UltraStoreReadsAndActionsTests.makeHarness` shape, signed in to nothing: the scheduler's sleeper throws and its
    /// `refresh` stays nil, so no loop runs and no real time passes. The library is empty unless a test names one.
    private func makeHarness(library: [String] = []) throws -> Harness {
        let defaults = try makeDefaults()
        let fake = ShowcaseFakeAPI()
        let world = World(library: library.map { UltraLibraryEntry(url: $0, title: "Show") })
        let settings = SettingsManager(defaults: defaults)
        let subscriptions = SubscriptionManager()
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        let store = UltraStore(api: { () -> (any UltraAPI)? in world.apiPresent ? fake : nil },
                               library: { world.library }, isConnected: { true },
                               settingsManager: settings, subscriptionManager: subscriptions, scheduler: scheduler,
                               defaults: defaults)
        scheduler.store = store
        return Harness(store: store, fake: fake, scheduler: scheduler, world: world, settings: settings, subscriptions: subscriptions)
    }

    /// Both inputs of a sign-in, in the order the app usually delivers them: the session answer, then the profile's account.
    private func signIn(_ h: Harness, ultra: Bool, account: String = UltraShowcaseStoreTests.account) {
        h.store.advisoryDidChange(isUltra: ultra, account: account)
        h.store.accountDidChange(to: account)
    }

    /// Signs in and loads `feeds` as this session's showcase list.
    private func loadList(_ h: Harness, _ feeds: [UltraShowcaseFeed] = UltraShowcaseStoreTests.listed, ultra: Bool = false) async {
        await h.fake.script(showcase: .success(feeds))
        signIn(h, ultra: ultra)
        await h.store.refreshShowcase()
        XCTAssertEqual(h.store.showcaseFeeds.count, feeds.count, "precondition: the showcase list is loaded")
    }

    /// `UltraEpisodeState` has no defaulted initializer; these tests vary only these fields.
    private func makeState(_ guid: String, _ enclosure: String?, _ state: UltraState, generation: Int? = nil,
                           summary: String? = nil, transcriptUrl: String? = nil) -> UltraEpisodeState {
        UltraEpisodeState(guid: guid, enclosureUrl: enclosure, state: state, stage: nil, delayed: nil,
                          estimatedCredits: nil, reason: nil, generation: generation, language: nil,
                          measuredDurationSec: nil, contentLength: nil, summary: summary, keyPoints: nil,
                          moments: nil, transcriptUrl: transcriptUrl, chaptersUrl: nil, charged: nil, cacheHit: nil)
    }

    /// The single read's answer for a ready episode with results: generation 1, a summary and a transcript.
    private func readyAnswer(guid: String = "ep-412", audio: String = UltraShowcaseStoreTests.readyAudio) -> UltraEpisodeAnswer {
        UltraEpisodeAnswer(state: makeState(guid, audio, .ready, generation: 1, summary: "What the episode says.",
                                            transcriptUrl: Self.transcriptUrl),
                           retryAfterSec: nil)
    }

    /// A podcast read naming one ready row in its list form (no results).
    private func feedAnswer(rows: [UltraEpisodeState]? = nil) -> UltraFeedEpisodes {
        UltraFeedEpisodes(following: false, episodes: rows ?? [makeState("ep-412", Self.readyAudio, .ready)],
                          feed: UltraFeedInfo(supported: true, reason: nil), showcase: true)
    }

    private func subject(feed: String = UltraShowcaseStoreTests.listedUrl, guid: String = "ep-412",
                         audio: String = UltraShowcaseStoreTests.readyAudio) throws -> UltraSubject {
        try XCTUnwrap(UltraSubject(podcastUrl: feed, guid: guid, audioUrl: audio))
    }

    /// The Up Next row of an episode: its id is the guid, as `UltraSubject(queueItem:)` reads it.
    private func queueItem(feed: String = UltraShowcaseStoreTests.listedUrl, id: String = "ep-412",
                           audio: String = UltraShowcaseStoreTests.readyAudio) -> QueueItem {
        QueueItem(id: id, title: "Episode", podcastTitle: "Show", audioUrl: audio, artworkUrl: nil,
                  durationSeconds: 3541, podcastUrl: feed, pubDate: nil)
    }

    /// A transcript descriptor for the reader's side of the lookup.
    private func descriptor(feed: String = UltraShowcaseStoreTests.listedUrl, guid: String = "ep-412",
                            audio: String = UltraShowcaseStoreTests.readyAudio) -> TranscriptEpisodeDescriptor {
        TranscriptEpisodeDescriptor(id: TranscriptEpisodeID(feedURL: feed, guid: guid), episodeTitle: "Episode", podcastTitle: "Show",
                                    feedLanguage: "en", audioURL: audio, transcriptURL: nil, transcriptType: nil,
                                    durationSeconds: 3541, publishedAt: nil, artworkURL: nil)
    }

    /// Polls without sleeping until the fake has recorded `times` calls of `method`. A held call parks in the same actor turn
    /// that records it, so once the count is visible the call is parked.
    private func waitForCalls(_ fake: ShowcaseFakeAPI, _ method: ShowcaseFakeAPI.Method, times: Int = 1) async {
        var seen = await fake.callCount(method)
        var spins = 0
        while seen < times && spins < 2_000 {
            await Task.yield()
            seen = await fake.callCount(method)
            spins += 1
        }
        XCTAssertGreaterThanOrEqual(seen, times, "precondition: \(times) \(method) call(s) must have reached the fake")
    }

    /// The Ultra 402 body from the vendored `ultra-refusals.json`, as the wire sends it.
    private func ultraRequired() throws -> YourPodsProError {
        let all = try XCTUnwrap(try UltraFixtures.object("ultra-refusals")["refusals"] as? [String: Any])
        let entry = try XCTUnwrap(all["ultra_required"] as? [String: Any])
        let body = try JSONSerialization.data(withJSONObject: try XCTUnwrap(entry["body"]))
        return .ultraRequired(try JSONDecoder().decode(PaymentRequiredInfo.self, from: body))
    }

    /// The Pro 402 a Sync account gets on an Ultra route (not in the Ultra fixture, whose 402s are the two Ultra shapes).
    private func proRequired() throws -> YourPodsProError {
        let json = #"{"action":"subscribe","accountTier":"sync","requiredTier":"pro","upgradeUrl":"https://account.yourpods.app/upgrade"}"#
        return .subscriptionRequired(try JSONDecoder().decode(PaymentRequiredInfo.self, from: Data(json.utf8)))
    }

    // MARK: - The rule: a YourPods client and this session's list, never the local Pro state

    func test_showcaseRule_table() async throws {
        let listed = Self.listed
        // apiPresent, sessionForAccount, localProVerdict, ultra, list answer → isShowcase(listed), showcase calls
        let rows: [(name: String, api: Bool, session: Bool, verdict: Bool?, ultra: Bool,
                    answer: Result<[UltraShowcaseFeed], Error>, shows: Bool, calls: Int)] = [
            ("Pro without Ultra", true, true, true, false, .success(listed), true, 1),
            ("local verdict says not Pro: never consulted", true, true, false, false, .success(listed), true, 1),
            ("Ultra account also gets the list", true, true, true, true, .success(listed), true, 1),
            ("Sync account: the Pro 402", true, true, nil, false, .failure(YourPodsProError.subscriptionRequired(nil)), false, 1),
            ("transport failure", true, true, true, false, .failure(URLError(.notConnectedToInternet)), false, 1),
            ("Vault/Nextcloud/gPodder: no YourPods client", false, true, nil, false, .success(listed), false, 0),
            ("no session answer for this account yet", true, false, nil, false, .success(listed), false, 0),
        ]
        for row in rows {
            let h = try makeHarness()
            h.world.apiPresent = row.api
            if let verdict = row.verdict { h.settings.recordProVerdict(isPro: verdict) }
            await h.fake.script(showcase: row.answer)
            if row.session {
                signIn(h, ultra: row.ultra)
            } else {
                h.store.accountDidChange(to: Self.account)
            }

            await h.store.refreshShowcase()

            XCTAssertEqual(h.store.isShowcase(feedUrl: Self.listedUrl), row.shows, row.name)
            let calls = await h.fake.callCount(.showcase)
            XCTAssertEqual(calls, row.calls, "\(row.name): showcase list calls")
            XCTAssertFalse(h.store.isShowcase(feedUrl: Self.otherUrl), "\(row.name): an unlisted feed is never a showcase feed")
            XCTAssertEqual(h.store.isEnabled, row.ultra, "\(row.name): the list never turns Ultra on or off")
            XCTAssertEqual(h.settings.proServerVerdict, row.verdict, "\(row.name): the showcase never reads or writes the Pro verdict")
            XCTAssertEqual(h.store.mayShowResults, row.ultra || row.shows, row.name)
        }
    }

    func test_aListedFeed_isNotShowcase_onceTheProfileHasNoYourPodsClient() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl), "precondition: listed")
        XCTAssertTrue(h.store.showsResults(for: s), "precondition: a listed feed shows its results without Ultra")

        h.world.apiPresent = false

        XCTAssertFalse(h.store.isShowcase(feedUrl: Self.listedUrl), "no YourPods client, no showcase, whatever the list says")
        XCTAssertFalse(h.store.isShowcase(feedKey: Self.listedKey))
        XCTAssertFalse(h.store.showsResults(for: s))
    }

    func test_EDGE_aListedFeedSpelledDifferently_stillMatchesByFeedKey() async throws {
        let h = try makeHarness()
        // Kept: the first entry for a key. Dropped: a second spelling of the same key, and an entry with no feed key.
        await h.fake.script(showcase: .success([
            UltraShowcaseFeed(feedUrl: "https://Feeds.Example.com:443/showcase.xml/", title: "  Showcase Show \n"),
            UltraShowcaseFeed(feedUrl: Self.listedUrl, title: "Second spelling"),
            UltraShowcaseFeed(feedUrl: "feeds.example.com/no-scheme.xml", title: "No key"),
            UltraShowcaseFeed(feedUrl: "", title: "Empty"),
        ]))
        signIn(h, ultra: false)
        await h.store.refreshShowcase()

        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl), "letter case, a default port and a trailing slash are one feed key")
        XCTAssertTrue(h.store.isShowcase(feedKey: Self.listedKey))
        XCTAssertEqual(h.store.showcaseFeeds.map(\.feedUrl), ["https://Feeds.Example.com:443/showcase.xml/"],
                       "only entries with a feed key, one per key, the first winning")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: Self.listedKey), "Showcase Show", "the listed title, trimmed")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: "feeds.example.com/other.xml"), "", "no listed title")
        XCTAssertFalse(h.store.isShowcase(feedUrl: ""), "an empty URL has no feed key and matches nothing, listed empty entry or not")
        XCTAssertFalse(h.store.isShowcase(feedKey: ""), "nor does an empty feed key")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: ""), "", "and names no title")
    }

    /// The title is a lookup in a map the store builds each time the list is written, so a retitle, a dropped feed and an emptied list
    /// all show in it, and a view that reads it redraws.
    func test_showcaseTitle_followsEveryListWrite_andIsObserved() async throws {
        final class Flag: @unchecked Sendable { var fired = false }
        let h = try makeHarness()
        await loadList(h, [UltraShowcaseFeed(feedUrl: Self.listedUrl, title: "Showcase Show"),
                           UltraShowcaseFeed(feedUrl: Self.secondUrl, title: "  Second \n"),
                           UltraShowcaseFeed(feedUrl: Self.otherUrl, title: "   ")])
        let secondKey = "feeds.example.com/second.xml"
        XCTAssertEqual(h.store.showcaseTitle(feedKey: Self.listedKey), "Showcase Show")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: secondKey), "Second", "trimmed")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: "feeds.example.com/other.xml"), "", "a listed feed with a blank title names none")

        // A retitle keeps every key, and a view that reads the title redraws.
        let flag = Flag()
        withObservationTracking { _ = h.store.showcaseTitle(feedKey: Self.listedKey) } onChange: { flag.fired = true }
        await h.fake.script(showcase: .success([UltraShowcaseFeed(feedUrl: Self.listedUrl, title: "A New Title")]))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        XCTAssertTrue(flag.fired, "a retitle redraws a reader of the title")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: Self.listedKey), "A New Title")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: secondKey), "", "a feed the answer dropped names no title")

        // An emptied list names none, and a feed dropped by a refusal goes with its title.
        await h.fake.script(showcase: .success([]))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        XCTAssertEqual(h.store.showcaseTitle(feedKey: Self.listedKey), "", "an emptied list names no title")
    }

    // MARK: - The free example the Ultra offer links to

    private func listedFeed(_ name: String, _ title: String) -> UltraShowcaseFeed {
        UltraShowcaseFeed(feedUrl: "https://feeds.example.com/\(name).xml", title: title)
    }

    /// The offer links to the first listed podcast the server named: entries with no title (`""` or blank) are skipped, and the title it
    /// carries is trimmed, because the offer draws `example.title` as it is.
    func test_showcaseExample_isTheFirstListedFeedWithATitle() async throws {
        let h = try makeHarness()
        await loadList(h, [listedFeed("a", ""), listedFeed("b", "  "), listedFeed("c", "Showcase Show"), listedFeed("d", "Other")])
        XCTAssertEqual(h.store.showcaseExample, listedFeed("c", "Showcase Show"), "the first with a title, not the first listed")

        let padded = try makeHarness()
        await loadList(padded, [listedFeed("a", " \n"), listedFeed("c", "  Showcase Show \n")])
        XCTAssertEqual(padded.store.showcaseExample, listedFeed("c", "Showcase Show"), "the title is trimmed, the address is the listed one")
    }

    func test_showcaseExample_isNil_withNoTitle_noYourPodsClient_orAfterAnAccountChange() async throws {
        let untitled = try makeHarness()
        await loadList(untitled, [listedFeed("a", ""), listedFeed("b", "   ")])
        XCTAssertNil(untitled.store.showcaseExample, "no listed podcast has a title")

        let none = try makeHarness()
        await loadList(none, [])
        XCTAssertNil(none.store.showcaseExample, "an empty list")

        let h = try makeHarness()
        await loadList(h, [listedFeed("c", "Showcase Show")])
        XCTAssertNotNil(h.store.showcaseExample, "precondition: an example")
        h.world.apiPresent = false
        XCTAssertNil(h.store.showcaseExample, "no YourPods client, no example, whatever the list says")
        h.world.apiPresent = true
        XCTAssertNotNil(h.store.showcaseExample, "precondition: back with the client")
        h.store.accountDidChange(to: Self.otherAccount)
        XCTAssertNil(h.store.showcaseExample, "an account change drops the list and its example")
    }

    /// A view that draws the example redraws when the list lands.
    func test_showcaseExample_isObserved_soTheOfferRedrawsWhenTheListLands() async throws {
        final class Flag: @unchecked Sendable { var fired = false }
        let h = try makeHarness()
        signIn(h, ultra: false)
        await h.fake.script(showcase: .success([listedFeed("c", "Showcase Show")]))
        let flag = Flag()
        withObservationTracking { _ = h.store.showcaseExample } onChange: { flag.fired = true }
        await h.store.refreshShowcase()
        XCTAssertTrue(flag.fired, "the list landing")
        XCTAssertNotNil(h.store.showcaseExample)
    }

    /// `feed(forFeedKey:)` is `feed(forFeedUrl:)` for a caller that already holds the key: the same answer from either cache.
    func test_feedForFeedKey_answersAsFeedForFeedUrl_fromBothCaches() async throws {
        let h = try makeHarness(library: [Self.otherUrl])
        await loadList(h)
        XCTAssertNil(h.store.feed(forFeedKey: Self.listedKey), "precondition: nothing read yet")
        await h.fake.script(feedEpisodes: .success(feedAnswer()))
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        let spelled = "https://Feeds.Example.com:443/showcase.xml/"
        XCTAssertNotNil(h.store.feed(forFeedKey: Self.listedKey), "the showcase cache")
        XCTAssertEqual(h.store.feed(forFeedKey: Self.listedKey), h.store.feed(forFeedUrl: spelled))
        XCTAssertNil(h.store.feed(forFeedKey: "feeds.example.com/other.xml"), "an unread feed")

        let ultra = try makeHarness(library: [Self.otherUrl])
        await loadList(ultra, [], ultra: true)
        await ultra.fake.script(feedEpisodes: .success(feedAnswer()))
        await ultra.store.loadFeed(feedUrl: Self.otherUrl, fresh: false)
        XCTAssertNotNil(ultra.store.feed(forFeedKey: "feeds.example.com/other.xml"), "Ultra's cache")
        XCTAssertEqual(ultra.store.feed(forFeedKey: "feeds.example.com/other.xml"), ultra.store.feed(forFeedUrl: Self.otherUrl))
    }

    // MARK: - The list: asked once per session answer, failures not retried

    func test_theListIsAskedOncePerSessionAnswer() async throws {
        let h = try makeHarness()
        await h.fake.script(showcase: .success(Self.listed))
        signIn(h, ultra: false)

        await h.store.refreshShowcase()
        await h.store.refreshShowcase()
        var calls = await h.fake.callCount(.showcase)
        XCTAssertEqual(calls, 1, "the same session answer asks once")

        h.store.accountDidChange(to: Self.account)   // the same client installed again
        await h.store.refreshShowcase()
        calls = await h.fake.callCount(.showcase)
        XCTAssertEqual(calls, 1, "a client reinstall for the same account is not a new session answer")
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl), "and keeps the list")

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        calls = await h.fake.callCount(.showcase)
        XCTAssertEqual(calls, 2, "a new session answer asks again")
    }

    func test_aFailedListRead_isNotRetried_untilTheNextSessionAnswer() async throws {
        let h = try makeHarness()
        await loadList(h)
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl), "precondition: listed")

        await h.fake.script(showcase: .failure(URLError(.notConnectedToInternet)))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        var calls = await h.fake.callCount(.showcase)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(h.store.showcaseFeeds, [], "a failed list read means no showcase this session")
        XCTAssertFalse(h.store.isShowcase(feedUrl: Self.listedUrl), "and the feed-key lookup agrees with the emptied list")

        await h.store.refreshShowcase()
        calls = await h.fake.callCount(.showcase)
        XCTAssertEqual(calls, 2, "not retried in the same session")

        await h.fake.script(showcase: .success(Self.listed))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        calls = await h.fake.callCount(.showcase)
        XCTAssertEqual(calls, 3, "the next session answer asks again")
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl))
    }

    // MARK: - Overlapping list reads: the newer read's answer stands

    /// Two session answers for one account can start two list reads in one showcase epoch. The older read, once it lands, is a stale
    /// answer whatever it says: a late list must not replace the newer one, and a late failure must not empty it.
    func test_overlappingListReads_theOlderReadsLateAnswer_neverOverwritesTheNewerList() async throws {
        let outcomes: [(name: String, late: Result<[UltraShowcaseFeed], Error>)] = [
            ("a late failure", .failure(URLError(.notConnectedToInternet))),
            ("a late refusal", .failure(try ultraRequired())),
            ("a late list that differs", .success([UltraShowcaseFeed(feedUrl: Self.otherUrl, title: "Older")])),
        ]
        let newer = [UltraShowcaseFeed(feedUrl: Self.secondUrl, title: "Newer")]
        for outcome in outcomes {
            let h = try makeHarness()
            signIn(h, ultra: false)
            await h.fake.holdNextShowcase(thenAnswering: outcome.late)
            let store = h.store
            let older = Task { await store.refreshShowcase() }
            await waitForCalls(h.fake, .showcase)
            // A second session answer for the same account, in the same showcase epoch: a new moment to ask, and a second read.
            h.store.advisoryDidChange(isUltra: false, account: Self.account)
            await h.fake.script(showcase: .success(newer))
            await h.store.refreshShowcase()
            XCTAssertEqual(h.store.showcaseFeeds, newer, "precondition, \(outcome.name): the newer read's list is held")

            await h.fake.releaseHeldShowcase()
            await older.value

            let calls = await h.fake.callCount(.showcase)
            XCTAssertEqual(calls, 2, "precondition, \(outcome.name): both reads reached the fake")
            XCTAssertEqual(h.store.showcaseFeeds, newer, "\(outcome.name): the older read changes nothing")
            XCTAssertTrue(h.store.isShowcase(feedUrl: Self.secondUrl), outcome.name)
            XCTAssertFalse(h.store.isShowcase(feedUrl: Self.otherUrl), outcome.name)
        }
    }

    /// The list read's own epoch guard, alone: no second read exists, so only the account change can drop this answer.
    func test_aListReadInFlight_isDropped_whenTheAccountChanges() async throws {
        let h = try makeHarness()
        signIn(h, ultra: false)
        await h.fake.holdNextShowcase(thenAnswering: .success(Self.listed))
        let store = h.store

        let read = Task { await store.refreshShowcase() }
        await waitForCalls(h.fake, .showcase)
        h.store.accountDidChange(to: Self.otherAccount)
        await h.fake.releaseHeldShowcase()
        await read.value

        XCTAssertEqual(h.store.showcaseFeeds, [], "a list that was asked under the old account is not applied to the new one")
        XCTAssertFalse(h.store.isShowcase(feedUrl: Self.listedUrl))
        XCTAssertFalse(h.store.isShowcase(feedKey: Self.listedKey))
    }

    /// A view that asks `isShowcase`, `showsResults` or `mayShowResults` redraws when the list lands, drops a feed or empties.
    func test_theShowcaseQuestions_areObserved_soAViewRedrawsWhenTheListChanges() async throws {
        final class Flag: @unchecked Sendable { var fired = false }
        let h = try makeHarness()
        let s = try subject()
        func fires(reading read: () -> Void, after change: () async -> Void) async -> Bool {
            let flag = Flag()
            withObservationTracking { read() } onChange: { flag.fired = true }
            await change()
            return flag.fired
        }
        signIn(h, ultra: false)
        await h.fake.script(showcase: .success(Self.listed))

        let landed = await fires(reading: { _ = h.store.isShowcase(feedKey: Self.listedKey) }, after: { await h.store.refreshShowcase() })
        XCTAssertTrue(landed, "isShowcase(feedKey:): the list landing")
        XCTAssertTrue(h.store.isShowcase(feedKey: Self.listedKey), "precondition: listed")

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.fake.script(showcase: .success([]))
        let emptied = await fires(reading: { _ = h.store.isShowcase(feedUrl: Self.listedUrl) }, after: { await h.store.refreshShowcase() })
        XCTAssertTrue(emptied, "isShowcase(feedUrl:): the list emptying")

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.fake.script(showcase: .success(Self.listed))
        let shows = await fires(reading: { _ = h.store.showsResults(for: s) }, after: { await h.store.refreshShowcase() })
        XCTAssertTrue(shows, "showsResults(for:): the list landing")

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.fake.script(showcase: .success([]))
        let may = await fires(reading: { _ = h.store.mayShowResults }, after: { await h.store.refreshShowcase() })
        XCTAssertTrue(may, "mayShowResults: the list emptying")
    }

    // MARK: - Refusals: their own context, never Ultra or Pro state

    func test_aShowcaseRefusal_recordsNoVerdict_revokesNothing_andKeepsUltra() async throws {
        let shapes: [(name: String, error: YourPodsProError)] = [("ultra_required", try ultraRequired()), ("pro 402", try proRequired())]
        let contexts: [(name: String, context: UltraCallContext, kept: [String])] = [
            ("the list", .showcase(feedKey: nil), []),
            ("a listed feed's read", .showcase(feedKey: Self.listedKey), [Self.secondUrl]),
        ]
        for shape in shapes {
            for row in contexts {
                let label = "\(shape.name) on \(row.name)"
                let h = try makeHarness()
                let json = #"{"user": {"id": "u1", "email": "listener@example.com", "firebaseUid": "fuid"}, "isPro": true, "ultra": true}"#
                h.subscriptions.applyServerSession(try JSONDecoder().decode(ProSessionResponse.self, from: Data(json.utf8)))
                h.settings.recordProVerdict(isPro: true)
                await loadList(h, Self.listed + [UltraShowcaseFeed(feedUrl: Self.secondUrl, title: "Second Show")], ultra: true)
                XCTAssertTrue(h.store.isEnabled, "precondition, \(label): Ultra is on")
                XCTAssertTrue(h.subscriptions.ultraAdvisory, "precondition, \(label)")

                h.store.handle(shape.error, startedIn: h.store.showcaseEpoch, context: row.context)

                XCTAssertTrue(h.store.isEnabled, "\(label): a showcase refusal never disables Ultra")
                XCTAssertTrue(h.subscriptions.ultraAdvisory, "\(label): ...nor revokes the advisory")
                XCTAssertEqual(h.settings.proServerVerdict, true, "\(label): ...nor records a Pro verdict")
                XCTAssertTrue(h.scheduler.isRunning, "\(label): ...nor stops the scheduler")
                XCTAssertEqual(h.store.showcaseFeeds.map(\.feedUrl), row.kept, label)
            }
        }
    }

    // MARK: - Lifetime: kept by a session answer, dropped by an account change

    func test_aNoUltraSessionAnswer_keepsShowcaseResults() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "precondition: the showcase results are held")
        XCTAssertNotNil(h.store.feed(forFeedUrl: Self.listedUrl), "precondition: the podcast read is held")

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        h.store.disable()

        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "a session answer without Ultra, and disable(), keep the showcase cache")
        XCTAssertNotNil(h.store.feed(forFeedUrl: Self.listedUrl))
        XCTAssertTrue(h.store.showsResults(for: s))
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl))
    }

    func test_anAccountSwitch_clearsTheListAndTheResults() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "precondition: the showcase results are held")
        let epochBefore = h.store.showcaseEpoch

        h.store.accountDidChange(to: Self.otherAccount)

        XCTAssertEqual(h.store.showcaseFeeds, [])
        XCTAssertNil(h.store.episode(for: s))
        XCTAssertNil(h.store.feed(forFeedUrl: Self.listedUrl))
        XCTAssertTrue(h.store.showcaseFeedReads.isEmpty)
        XCTAssertGreaterThan(h.store.showcaseEpoch, epochBefore, "an account change starts a new showcase epoch")
        XCTAssertFalse(h.store.showsResults(for: s))
    }

    func test_aShowcaseReadInFlight_isDropped_whenTheAccountChanges() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()))
        await h.fake.holdFeedEpisodes()
        let store = h.store

        let load = Task { await store.loadFeed(feedUrl: Self.listedUrl, fresh: true) }
        await waitForCalls(h.fake, .feedEpisodes)
        h.store.accountDidChange(to: Self.otherAccount)
        await h.fake.releaseFeedEpisodes()
        await load.value

        XCTAssertTrue(h.store.showcaseFeedReads.isEmpty, "a read that began under the old account writes nothing")
        XCTAssertNil(h.store.episode(for: s))
        XCTAssertNil(h.store.feed(forFeedUrl: Self.listedUrl))
    }

    func test_EDGE_aShowcaseReadLandingAfterItsFeedWasDropped_writesNothing() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()))
        await h.fake.holdFeedEpisodes()
        let store = h.store

        let load = Task { await store.loadFeed(feedUrl: Self.listedUrl, fresh: true) }
        await waitForCalls(h.fake, .feedEpisodes)
        // Another read of the same feed was refused while this one was out: the feed left the list, in the same epoch.
        h.store.handle(try ultraRequired(), startedIn: h.store.showcaseEpoch, context: .showcase(feedKey: Self.listedKey))
        XCTAssertFalse(h.store.isShowcase(feedUrl: Self.listedUrl), "precondition: the feed was dropped")
        await h.fake.releaseFeedEpisodes()
        await load.value

        XCTAssertNil(h.store.feed(forFeedUrl: Self.listedUrl), "a dropped feed's late answer does not come back")
        XCTAssertNil(h.store.episode(for: s))
    }

    func test_losingUltra_keepsTheShowcaseList_andTheResultsStayReadable() async throws {
        let h = try makeHarness()
        await loadList(h, ultra: true)
        XCTAssertTrue(h.store.isEnabled, "precondition: Ultra is on")

        h.store.handle(try ultraRequired(), startedIn: h.store.epoch)
        XCTAssertFalse(h.store.isEnabled, "precondition: the Ultra 402 turned Ultra off")
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl), "losing Ultra keeps the showcase list")

        let s = try subject()
        await h.fake.script(episode: .success(readyAnswer()))
        await h.store.loadEpisode(s)

        let episodeCalls = await h.fake.callCount(.episode)
        XCTAssertEqual(episodeCalls, 1, "the episode is read on the showcase path")
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "and its results are readable")
        XCTAssertTrue(h.store.episodes.isEmpty, "in the showcase cache, not Ultra's")
        XCTAssertTrue(h.store.showsResults(for: s))
    }

    // MARK: - The episode sheet's reads across a change while it is open
    //
    // The sheet's own code is private to a SwiftUI view that no test hosts, so these drive the store through the calls the sheet makes, in
    // its order (`loadUltraResults`: the podcast fresh, `UltraResultsLayout.shouldLoadEpisode`, then the episode), and assert the inputs
    // its body and task key read. The `.task(id:)` restart itself is SwiftUI's: `UltraSurfaceWiringTests` pins that the key gates on
    // `showsResults` and carries `isEnabled`, and that the load reads a showcase podcast's states outside the library.

    /// Losing Ultra with a showcase episode's sheet open. With Ultra on, the results were read into Ultra's cache; a session answer
    /// without Ultra empties it (`disable()`), so they leave the screen. The subject survives and the key's inputs change, so the reads
    /// run again, and on the showcase path they bring the results back without reopening the sheet.
    func test_Scenario_losingUltraWithAShowcaseSheetOpen_theSheetsReadsBringTheResultsBack() async throws {
        final class Flag: @unchecked Sendable { var fired = false }
        let h = try makeHarness()
        await loadList(h, ultra: true)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        await h.store.loadFeed(feedUrl: s.podcastUrl, fresh: true)
        XCTAssertTrue(UltraResultsLayout.shouldLoadEpisode(held: h.store.episode(for: s), request: nil), "precondition: the podcast's read says ready")
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "precondition: the results are on show")
        XCTAssertFalse(h.store.episodes.isEmpty, "precondition: with Ultra on they sit in Ultra's cache")
        XCTAssertTrue(h.store.showcaseEpisodes.isEmpty, "precondition: and not in the showcase cache")

        let redraw = Flag()
        withObservationTracking { _ = h.store.resultsSubject(s); _ = h.store.episode(for: s) } onChange: { redraw.fired = true }
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()

        // The middle state: the results are gone from the screen, but the subject and the reads survive.
        XCTAssertFalse(h.store.isEnabled, "the session answer turned Ultra off: the task key's first term changes")
        XCTAssertNil(h.store.episode(for: s), "disable() emptied Ultra's cache: the results leave the screen until the re-read")
        XCTAssertTrue(redraw.fired, "the sheet's body redraws")
        XCTAssertEqual(h.store.resultsSubject(s), s, "and still hands its subject to the keys and the reads")
        XCTAssertTrue(h.store.showsResults(for: s), "the showcase rule still opens the reads")
        XCTAssertTrue(h.store.isShowcase(feedKey: s.feedKey), "the podcast is read though it is not in the library")

        await h.store.loadFeed(feedUrl: s.podcastUrl, fresh: true)
        let request = s.keys.lazy.compactMap { h.store.requestIndex[$0] }.first
        XCTAssertTrue(UltraResultsLayout.shouldLoadEpisode(held: h.store.episode(for: s), request: request),
                      "the showcase podcast's read says the episode is ready")
        await h.store.loadEpisode(s)

        let held = try XCTUnwrap(h.store.episode(for: s), "the results are back without reopening the sheet")
        XCTAssertEqual(held.state, .ready)
        XCTAssertEqual(held.generation, 1, "carrying results, so the slot draws them again")
        XCTAssertTrue(h.store.episodes.isEmpty, "read on the showcase path, into the showcase cache")
        XCTAssertFalse(h.store.showcaseEpisodes.isEmpty)
        let feedCalls = await h.fake.callCount(.feedEpisodes)
        let episodeCalls = await h.fake.callCount(.episode)
        XCTAssertEqual(feedCalls, 2, "one podcast read with Ultra, one on the showcase path")
        XCTAssertEqual(episodeCalls, 2, "one episode read with Ultra, one on the showcase path")
    }

    /// The showcase list landing after the sheet opened (Review Focus 2). Before the list the body builds no subject, so the task key is
    /// "off" and nothing is read. The list landing redraws the body, which now builds the subject: the key flips, and the reads bring the
    /// results without reopening the sheet.
    func test_Scenario_theListLandingWithTheSheetOpen_startsTheReads_andTheResultsAppear() async throws {
        final class Flag: @unchecked Sendable { var fired = false }
        let h = try makeHarness()
        let s = try subject()
        signIn(h, ultra: false)
        XCTAssertNil(h.store.resultsSubject(s), "before the list: no subject, so the sheet's task key is \"off\"")
        XCTAssertFalse(h.store.showsResults(for: s))

        let redraw = Flag()
        withObservationTracking { _ = h.store.resultsSubject(s) } onChange: { redraw.fired = true }
        await h.fake.script(showcase: .success(Self.listed), feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        await h.store.refreshShowcase()

        XCTAssertTrue(redraw.fired, "the list landing redraws the sheet's body")
        XCTAssertEqual(h.store.resultsSubject(s), s, "which now builds the subject, so the task key leaves \"off\"")
        XCTAssertTrue(h.store.showsResults(for: s))

        await h.store.loadFeed(feedUrl: s.podcastUrl, fresh: true)
        let request = s.keys.lazy.compactMap { h.store.requestIndex[$0] }.first
        XCTAssertTrue(UltraResultsLayout.shouldLoadEpisode(held: h.store.episode(for: s), request: request),
                      "the showcase podcast's read says the episode is ready")
        await h.store.loadEpisode(s)
        let held = try XCTUnwrap(h.store.episode(for: s), "the results appear without reopening the sheet")
        XCTAssertEqual(held.state, .ready)
        XCTAssertEqual(held.generation, 1)
        let paid = await h.fake.paidCalls()
        XCTAssertEqual(paid, [], "an account without Ultra reaches the read routes only")
    }

    // MARK: - Routing: the library check and the two caches

    func test_loadFeed_skipsTheLibraryCheck_forAShowcaseFeedOnly() async throws {
        // Flag off: the showcase path.
        let off = try makeHarness()
        await loadList(off)
        await off.fake.script(feedEpisodes: .success(feedAnswer()))
        await off.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        var calls = await off.fake.callCount(.feedEpisodes)
        XCTAssertEqual(calls, 1, "flag off: a listed feed outside the library is read")
        XCTAssertNotNil(off.store.showcaseFeedReads[Self.listedKey], "into the showcase cache")
        XCTAssertTrue(off.store.feeds.isEmpty)
        await off.store.loadFeed(feedUrl: Self.otherUrl, fresh: true)
        calls = await off.fake.callCount(.feedEpisodes)
        XCTAssertEqual(calls, 1, "flag off: an unlisted feed sends nothing")

        // Flag on: today's path, with the library check skipped for the listed feed only.
        let on = try makeHarness()
        await loadList(on, ultra: true)
        await on.fake.script(feedEpisodes: .success(feedAnswer()))
        await on.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        calls = await on.fake.callCount(.feedEpisodes)
        XCTAssertEqual(calls, 1, "flag on: a listed feed outside the library is read")
        XCTAssertNotNil(on.store.feeds[Self.listedKey], "on the ordinary path, into Ultra's cache")
        XCTAssertTrue(on.store.showcaseFeedReads.isEmpty)
        await on.store.loadFeed(feedUrl: Self.otherUrl, fresh: true)
        calls = await on.fake.callCount(.feedEpisodes)
        XCTAssertEqual(calls, 1, "flag on: an unlisted feed outside the library still sends nothing")
    }

    func test_aShowcaseEpisodeRead402_dropsThatFeedOnly() async throws {
        let h = try makeHarness()
        await loadList(h, Self.listed + [UltraShowcaseFeed(feedUrl: Self.secondUrl, title: "Second Show")])
        let onA = try subject()
        let onB = try subject(feed: Self.secondUrl)
        await h.fake.script(feedEpisodes: .success(feedAnswer()))
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        await h.store.loadFeed(feedUrl: Self.secondUrl, fresh: false)
        XCTAssertNotNil(h.store.episode(for: onA), "precondition: A's rows are held")
        XCTAssertNotNil(h.store.episode(for: onB), "precondition: B's rows are held")

        await h.fake.script(episode: .failure(try ultraRequired()))
        await h.store.loadEpisode(onA)

        XCTAssertFalse(h.store.isShowcase(feedUrl: Self.listedUrl), "a refused read drops its feed from the session's list")
        XCTAssertNil(h.store.feed(forFeedUrl: Self.listedUrl), "and its podcast read")
        XCTAssertNil(h.store.episode(for: onA), "and its rows")
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.secondUrl), "the other listed feed stays")
        XCTAssertNotNil(h.store.feed(forFeedUrl: Self.secondUrl))
        XCTAssertNotNil(h.store.episode(for: onB))
        XCTAssertFalse(h.store.isEnabled)
    }

    func test_aTransportFailureOnAShowcaseRead_keepsTheFeed() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()))
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        XCTAssertNotNil(h.store.episode(for: s), "precondition: the rows are held")

        await h.fake.script(feedEpisodes: .failure(URLError(.timedOut)), episode: .failure(URLError(.notConnectedToInternet)))
        await h.store.loadEpisode(s)
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: true)

        let calls = await (h.fake.callCount(.episode), h.fake.callCount(.feedEpisodes))
        XCTAssertEqual(calls.0, 1, "precondition: the episode read was sent")
        XCTAssertEqual(calls.1, 2, "precondition: the second podcast read was sent")
        XCTAssertTrue(h.store.isShowcase(feedUrl: Self.listedUrl), "a transport failure keeps the feed listed")
        XCTAssertNotNil(h.store.feed(forFeedUrl: Self.listedUrl), "and its podcast read")
        XCTAssertNotNil(h.store.episode(for: s), "and its rows")
    }

    func test_aShowcaseEpisodeRead_holdsNothingForNotUnlocked_andSetsNoPollPace() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()

        await h.fake.script(episode: .success(nil))   // 404 not_unlocked
        await h.store.loadEpisode(s)
        var calls = await h.fake.callCount(.episode)
        XCTAssertEqual(calls, 1, "precondition: the episode was read")
        XCTAssertNil(h.store.episode(for: s), "a not_unlocked answer holds nothing")

        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: makeState("ep-412", Self.readyAudio, .processing),
                                                                 retryAfterSec: 30)))
        await h.store.loadEpisode(s)
        calls = await h.fake.callCount(.episode)
        XCTAssertEqual(calls, 2, "precondition: the episode was read again")
        XCTAssertEqual(h.store.episode(for: s)?.state, .processing, "precondition: the processing row is held")
        XCTAssertNil(h.store.pollAfterSec, "a showcase read never sets the poll's pace: no poll runs without Ultra")
    }

    func test_showcaseFilesChanged_firesOnFilesChanged() async throws {
        let h = try makeHarness()
        var fired = 0
        h.store.onFilesChanged = { fired += 1 }
        await loadList(h)
        let s = try subject()
        await h.fake.script(episode: .success(readyAnswer()))
        // The list landing is itself a change (see `test_theShowcaseList_firesOnFilesChanged_whenItsKeySetChanges_andOnlyThen`), so
        // this test counts from there.
        let afterList = fired

        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s)?.transcriptUrl, Self.transcriptUrl, "precondition: the results arrived")
        XCTAssertEqual(fired, afterList + 1, "a showcase ready row with results landed")

        let afterResults = fired
        h.store.accountDidChange(to: Self.otherAccount)
        XCTAssertNil(h.store.episode(for: s), "precondition: the account change emptied the rows")
        XCTAssertGreaterThan(fired, afterResults, "the rows went")
    }

    /// Scenario: an account without Ultra relaunches with a showcase episode restored as the loaded item. The chapters' seed load ran
    /// before the list arrived, so nothing was read and no held row changes when the list lands. The list's own key set is the change
    /// the chapters' re-check needs: the hook fires when the set changes (it lands, a later answer drops a feed, it is emptied), and not
    /// for an answer that names the same feeds or only retitles one.
    func test_theShowcaseList_firesOnFilesChanged_whenItsKeySetChanges_andOnlyThen() async throws {
        let h = try makeHarness()
        var fired = 0
        h.store.onFilesChanged = { fired += 1 }

        // The list lands: no row is held, and the hook fires once.
        await loadList(h)
        XCTAssertEqual(fired, 1, "the list landed: a showcase episode already loaded can now be read")

        // The same list asked again (a new session answer): the same key set, so nothing changed.
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        var asked = await h.fake.callCount(.showcase)
        XCTAssertEqual(asked, 2, "precondition: the list was asked again, so the unchanged answer really arrived")
        XCTAssertEqual(fired, 1, "an identical answer fires nothing")

        // The same feed, retitled: the key set is the same.
        await h.fake.script(showcase: .success([UltraShowcaseFeed(feedUrl: Self.listedUrl, title: "A New Title")]))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        asked = await h.fake.callCount(.showcase)
        XCTAssertEqual(asked, 3, "precondition: the third answer arrived")
        XCTAssertEqual(h.store.showcaseTitle(feedKey: Self.listedKey), "A New Title", "precondition: the title changed")
        XCTAssertEqual(fired, 1, "a retitled feed has the same key: nothing to re-resolve")

        // A feed joins the list.
        await h.fake.script(showcase: .success(Self.listed + [UltraShowcaseFeed(feedUrl: Self.secondUrl, title: "Second")]))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        XCTAssertEqual(h.store.showcaseFeeds.count, 2, "precondition: the second feed is listed")
        XCTAssertEqual(fired, 2, "a feed joined")

        // An answer that no longer names the first feed drops it.
        await h.fake.script(showcase: .success([UltraShowcaseFeed(feedUrl: Self.secondUrl, title: "Second")]))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        XCTAssertFalse(h.store.isShowcase(feedUrl: Self.listedUrl), "precondition: the first feed was dropped")
        XCTAssertEqual(fired, 3, "a feed left the list")

        // Emptied: the answer names nothing.
        await h.fake.script(showcase: .success([]))
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        XCTAssertTrue(h.store.showcaseFeeds.isEmpty, "precondition: the list is empty")
        XCTAssertEqual(fired, 4, "the list was emptied")

        // An empty list answered again changes nothing.
        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()
        XCTAssertEqual(fired, 4, "empty to empty is no change")
    }

    func test_aFailedListRead_emptiesTheList_andFiresOnFilesChanged() async throws {
        let h = try makeHarness()
        await loadList(h)
        var fired = 0
        h.store.onFilesChanged = { fired += 1 }
        await h.fake.script(showcase: .failure(UnscriptedShowcaseCall()))

        h.store.advisoryDidChange(isUltra: false, account: Self.account)
        await h.store.refreshShowcase()

        XCTAssertTrue(h.store.showcaseFeeds.isEmpty, "precondition: a failed list read is no showcase this session")
        XCTAssertEqual(fired, 1, "the list went, so a showcase episode that is loaded must be resolved again")
    }

    // MARK: - The read gates open for a showcase feed, and only for one

    func test_theReadGates_openForAShowcaseFeed_withTheFlagOff() async throws {
        let h = try makeHarness()
        await loadList(h)
        let ready = try JSONDecoder().decode(UltraEpisodeState.self, from: UltraFixtures.data("ultra-episode-ready-response"))
        await h.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))
        let s = try subject()
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        await h.store.loadEpisode(s)
        let item = queueItem()
        let d = descriptor()
        XCTAssertFalse(h.store.isEnabled, "precondition: the flag is off")
        XCTAssertNotNil(ready.transcriptUrl, "precondition: the fixture names a transcript")
        XCTAssertNotNil(ready.chaptersUrl, "precondition: the fixture names a chapters file")
        XCTAssertEqual(ready.measuredDurationSec, 3541, "precondition: the fixture measured the audio")
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "precondition: the results are held")

        XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: s), ready.transcriptUrl)
        XCTAssertEqual(h.store.ultraFileURL(kind: .chapters, subject: s), ready.chaptersUrl)
        XCTAssertTrue(h.store.ultraFilesMayExist(subject: s))
        XCTAssertEqual(h.store.ultraMeasuredDurationSec(subject: s), 3541)
        XCTAssertEqual(h.store.mark(for: s), .ready)
        XCTAssertTrue(h.store.servesUltraChapters(for: item))
        let choice = await h.store.ultraChapterChoice(for: item)
        XCTAssertEqual(choice?.url, ready.chaptersUrl)
        XCTAssertEqual(choice?.measuredDurationSec, 3541)
        let lookup = h.store.transcriptLookup()
        XCTAssertEqual(lookup.inputs(d).ultraURL, ready.transcriptUrl)
        XCTAssertTrue(lookup.mayExist(d))
        XCTAssertEqual(lookup.measuredDurationSec(d), 3541)
        XCTAssertNil(h.store.ratingTarget(for: s, kind: .summary), "read-only: no thumbs without Ultra")
        XCTAssertNil(lookup.ratingTarget(d), "read-only: no thumbs under the transcript either")

        // A gPodder profile: the list is still held, and every gate shuts.
        h.world.apiPresent = false
        let before = await (h.fake.callCount(.feedEpisodes), h.fake.callCount(.episode))
        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: s))
        XCTAssertNil(h.store.ultraFileURL(kind: .chapters, subject: s))
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: s))
        XCTAssertNil(h.store.ultraMeasuredDurationSec(subject: s))
        XCTAssertNil(h.store.mark(for: s))
        XCTAssertFalse(h.store.servesUltraChapters(for: item))
        let shut = await h.store.ultraChapterChoice(for: item)
        XCTAssertNil(shut)
        await h.store.prepareUltraFiles(subject: s)
        XCTAssertNil(lookup.inputs(d).ultraURL)
        XCTAssertFalse(lookup.mayExist(d))
        XCTAssertNil(lookup.measuredDurationSec(d))
        let after = await (h.fake.callCount(.feedEpisodes), h.fake.callCount(.episode))
        XCTAssertEqual(after.0, before.0, "no profile client: no podcast read")
        XCTAssertEqual(after.1, before.1, "no profile client: no episode read")
    }

    func test_theReadGates_stayShut_forAnUnlistedFeed_withTheFlagOff() async throws {
        let h = try makeHarness()
        await loadList(h)
        let elsewhere = try subject(feed: Self.otherUrl)
        let ready = try JSONDecoder().decode(UltraEpisodeState.self, from: UltraFixtures.data("ultra-episode-ready-response"))
        await h.fake.script(episode: .success(UltraEpisodeAnswer(state: ready, retryAfterSec: nil)))

        XCTAssertNil(h.store.ultraFileURL(kind: .transcript, subject: elsewhere))
        XCTAssertFalse(h.store.ultraFilesMayExist(subject: elsewhere))
        XCTAssertNil(h.store.ultraMeasuredDurationSec(subject: elsewhere))
        XCTAssertNil(h.store.mark(for: elsewhere))
        XCTAssertFalse(h.store.servesUltraChapters(for: queueItem(feed: Self.otherUrl)))
        let choice = await h.store.ultraChapterChoice(for: queueItem(feed: Self.otherUrl))
        XCTAssertNil(choice)
        XCTAssertFalse(h.store.transcriptLookup().mayExist(descriptor(feed: Self.otherUrl)))
        await h.store.prepareUltraFiles(subject: elsewhere)
        let calls = await (h.fake.callCount(.feedEpisodes), h.fake.callCount(.episode))
        XCTAssertEqual(calls.0, 0, "an unlisted feed is never read")
        XCTAssertEqual(calls.1, 0, "nor is its episode")
    }

    func test_servesUltraChapters_table() async throws {
        // flag, list, the item's podcast URL → serves
        let rows: [(name: String, ultra: Bool, list: Bool, feed: String, serves: Bool)] = [
            ("flag off, a listed feed", false, true, Self.listedUrl, true),
            ("flag off, the same feed spelled differently", false, true, "https://Feeds.Example.com:443/showcase.xml/", true),
            ("flag off, an unlisted feed", false, true, Self.otherUrl, false),
            ("flag off, no list", false, false, Self.listedUrl, false),
            ("EDGE: flag off, an item with no podcast URL", false, true, "", false),
            ("flag on, an unlisted feed", true, true, Self.otherUrl, true),
            ("flag on, no list", true, false, Self.listedUrl, true),
        ]
        for row in rows {
            let h = try makeHarness()
            await loadList(h, row.list ? Self.listed : [], ultra: row.ultra)
            XCTAssertEqual(h.store.servesUltraChapters(for: queueItem(feed: row.feed)), row.serves, row.name)
        }
        // A clip row is about the episode behind it.
        let h = try makeHarness()
        await loadList(h)
        let clip = try XCTUnwrap(QueueClip(id: "ultra-moment:m1", title: "A moment", startSec: 110, endSec: 420, parts: nil, episodeGuid: "ep-412"))
        let source = UltraRunSource(episodeGuid: "ep-412", podcastUrl: Self.listedUrl, audioUrl: Self.readyAudio, episodeTitle: "Episode",
                                    podcastTitle: "Show", artworkUrl: nil, durationSeconds: 3541)
        XCTAssertTrue(h.store.servesUltraChapters(for: QueueItem.clipRow(clip, source: source)), "a clip row of a listed episode")
    }

    func test_prepareUltraFiles_readsAShowcaseFeedsStates_whenNothingIsHeld() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        XCTAssertNil(h.store.episode(for: s), "precondition: no row is held, and a showcase episode has no /requests row")

        await h.store.prepareUltraFiles(subject: s)

        var counts = await (h.fake.callCount(.feedEpisodes), h.fake.callCount(.episode))
        XCTAssertEqual(counts.0, 1, "the podcast's states are read first, because no row is held")
        XCTAssertEqual(counts.1, 1, "then the ready row's results")
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1)
        XCTAssertEqual(h.store.ultraFileURL(kind: .transcript, subject: s), Self.transcriptUrl)

        await h.store.prepareUltraFiles(subject: s)
        counts = await (h.fake.callCount(.feedEpisodes), h.fake.callCount(.episode))
        XCTAssertEqual(counts.0, 1, "held results: nothing more is sent")
        XCTAssertEqual(counts.1, 1)

        // The same read with the flag ON, a listed feed and no row held: the podcast's states are read all the same. The read is
        // flag-independent, so an Ultra account's cold-launch chapters on a showcase episode take the same path.
        let on = try makeHarness()
        await loadList(on, ultra: true)
        XCTAssertTrue(on.store.isEnabled, "precondition: the flag is on")
        await on.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        XCTAssertNil(on.store.episode(for: s), "precondition: no row is held")

        await on.store.prepareUltraFiles(subject: s)

        let onCalls = await on.fake.callCount(.feedEpisodes)
        XCTAssertEqual(onCalls, 1, "flag on, a listed feed, no row held: the podcast's states are read once")
    }

    func test_prepareUltraFiles_readsNoPodcast_whenARowIsHeld_orTheFeedIsNotListed_orOffline() async throws {
        // A held ready row without results: only its episode is read.
        let held = try makeHarness()
        await loadList(held)
        let s = try subject()
        await held.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        await held.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        await held.store.prepareUltraFiles(subject: s)
        let counts = await (held.fake.callCount(.feedEpisodes), held.fake.callCount(.episode))
        XCTAssertEqual(counts.0, 1, "a held row: the podcast is not read again")
        XCTAssertEqual(counts.1, 1)

        // Another feed that is not listed: nothing.
        let unlisted = try makeHarness()
        await loadList(unlisted)
        await unlisted.fake.script(feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        await unlisted.store.prepareUltraFiles(subject: try subject(feed: Self.otherUrl))
        let none = await (unlisted.fake.callCount(.feedEpisodes), unlisted.fake.callCount(.episode))
        XCTAssertEqual(none.0, 0, "an unlisted feed")
        XCTAssertEqual(none.1, 0)

        // Offline: the connectivity guard comes before the podcast read.
        let defaults = try makeDefaults()
        let fake = ShowcaseFakeAPI()
        let settings = SettingsManager(defaults: defaults)
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        let offline = UltraStore(api: { () -> (any UltraAPI)? in fake }, library: { [] }, isConnected: { false },
                                 settingsManager: settings, subscriptionManager: SubscriptionManager(), scheduler: scheduler,
                                 defaults: defaults)
        scheduler.store = offline
        await fake.script(showcase: .success(Self.listed), feedEpisodes: .success(feedAnswer()), episode: .success(readyAnswer()))
        offline.advisoryDidChange(isUltra: false, account: Self.account)
        offline.accountDidChange(to: Self.account)
        await offline.refreshShowcase()
        XCTAssertTrue(offline.isShowcase(feedUrl: Self.listedUrl), "precondition: listed")
        await offline.prepareUltraFiles(subject: s)
        let offlineCounts = await (fake.callCount(.feedEpisodes), fake.callCount(.episode))
        XCTAssertEqual(offlineCounts.0, 0, "offline: nothing is sent")
        XCTAssertEqual(offlineCounts.1, 0)
    }

    func test_resultsSubject_buildsNothing_withoutTheFlagOrAList() async throws {
        var built = 0
        let listed = try subject()
        let unlisted = try subject(feed: Self.otherUrl)
        let h = try makeHarness()

        XCTAssertNil(h.store.resultsSubject({ built += 1; return listed }()))
        XCTAssertEqual(built, 0, "no flag and no list: the subject is never built")

        await loadList(h)
        XCTAssertEqual(h.store.resultsSubject({ built += 1; return listed }()), listed, "a listed feed shows its results")
        XCTAssertEqual(built, 1, "a list is held: the subject is built once")
        XCTAssertNil(h.store.resultsSubject({ built += 1; return unlisted }()), "an unlisted feed does not")
        XCTAssertEqual(built, 2)
        XCTAssertNil(h.store.resultsSubject(nil), "an episode with no subject has no results")

        let on = try makeHarness()
        await loadList(on, [], ultra: true)
        XCTAssertEqual(on.store.resultsSubject({ built += 1; return unlisted }()), unlisted, "Ultra on: every subject shows its results")
        XCTAssertEqual(built, 3)
    }

    // MARK: - What the card says: is the episode ready, and is its unlock free

    func test_showcaseEpisodeIsReady_isNilUntilARead_thenTheHeldState() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        XCTAssertNil(h.store.showcaseEpisodeIsReady(s), "nothing has answered: neither the podcast's states nor the episode's read")

        // The podcast's states answer, and name the episode ready.
        await h.fake.script(feedEpisodes: .success(feedAnswer()))
        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        XCTAssertEqual(h.store.showcaseEpisodeIsReady(s), true, "the podcast's read named it ready")

        // The same podcast read answered and does not name another episode: it is not ready (nothing held for it).
        let other = try subject(guid: "ep-999", audio: "https://cdn.example.com/999.mp3")
        XCTAssertNil(h.store.episode(for: other), "precondition: no row is held for the other episode")
        XCTAssertNotNil(h.store.feed(forFeedUrl: Self.listedUrl), "precondition: the podcast's read answered")
        XCTAssertEqual(h.store.showcaseEpisodeIsReady(other), false, "the podcast answered and the episode has no ready row")

        // A processing row is not ready.
        let processing = try makeHarness()
        await loadList(processing)
        await processing.fake.script(feedEpisodes: .success(feedAnswer(rows: [makeState("ep-412", Self.readyAudio, .processing)])))
        await processing.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        XCTAssertEqual(processing.store.showcaseEpisodeIsReady(s), false, "a processing row is held, and it is not ready")

        // The episode's own read answers first (the podcast's has not): a ready row is enough.
        let single = try makeHarness()
        await loadList(single)
        await single.fake.script(episode: .success(readyAnswer()))
        XCTAssertNil(single.store.showcaseEpisodeIsReady(s), "precondition: nothing yet")
        await single.store.loadEpisode(s)
        XCTAssertNil(single.store.feed(forFeedUrl: Self.listedUrl), "precondition: the podcast was not read")
        XCTAssertEqual(single.store.showcaseEpisodeIsReady(s), true, "the episode's read held a ready row")

        // A not_unlocked answer holds nothing, so it does not answer the question either.
        let notUnlocked = try makeHarness()
        await loadList(notUnlocked)
        await notUnlocked.fake.script(episode: .success(nil))
        await notUnlocked.store.loadEpisode(s)
        XCTAssertNil(notUnlocked.store.showcaseEpisodeIsReady(s), "a 404 not_unlocked read holds nothing: still unanswered")
    }

    func test_unlockIsFree_onlyForAnUltraAccountOnAShowcaseFeed() async throws {
        // flag, list, the feed read held for the subject's podcast (its `showcase` flag), the subject's podcast → free
        let rows: [(name: String, ultra: Bool, listed: Bool, read: Bool?, feed: String, free: Bool)] = [
            ("Ultra on, a listed feed", true, true, nil, Self.listedUrl, true),
            ("Ultra on, the same feed spelled differently", true, true, nil, "https://Feeds.Example.com:443/showcase.xml/", true),
            ("Ultra off, a listed feed: no unlock card draws, and the rule never says free", false, true, nil, Self.listedUrl, false),
            ("Ultra on, an unlisted feed, no read", true, false, nil, Self.otherUrl, false),
            ("Ultra on, an unlisted feed whose read says showcase", true, false, true, Self.otherUrl, true),
            ("Ultra on, an unlisted feed whose read says it is not", true, false, false, Self.otherUrl, false),
            ("EDGE: Ultra off, an unlisted feed whose read says showcase", false, false, true, Self.otherUrl, false),
        ]
        for row in rows {
            let h = try makeHarness(library: [Self.otherUrl])
            await loadList(h, row.listed ? Self.listed : [], ultra: row.ultra)
            if let read = row.read {
                let answer = UltraFeedEpisodes(following: false, episodes: [makeState("ep-412", Self.readyAudio, .available)],
                                               feed: UltraFeedInfo(supported: true, reason: nil), showcase: read)
                await h.fake.script(feedEpisodes: .success(answer))
                await h.store.loadFeed(feedUrl: row.feed, fresh: false)
                XCTAssertEqual(h.store.feed(forFeedUrl: row.feed)?.showcase, row.ultra ? read : nil,
                               "\(row.name): precondition: an Ultra account's read is held with the server's flag")
            }
            let subject = try XCTUnwrap(UltraSubject(podcastUrl: row.feed, guid: "ep-412", audioUrl: Self.readyAudio))
            XCTAssertEqual(h.store.isEnabled, row.ultra, "\(row.name): precondition: the flag")
            XCTAssertEqual(h.store.unlockIsFree(for: subject), row.free, row.name)
        }
    }

    /// `unlockIsFree` accepts the podcast read's own `showcase` flag, while the card's slot needs the session list. An Ultra account whose
    /// list has not landed (it is asked once per session answer, and the answer is slower than the sheet) is therefore told the unlock
    /// is free, and its unlock card says "Free" and goes straight through, with no showcase card above it. The server agrees: the read's
    /// flag is its own verdict, and it charges a showcase podcast 0. When the list lands naming the feed, the two draw together.
    func test_anUltraAccount_whoseListHasNotLanded_isToldTheUnlockIsFree_butNoShowcaseCardDraws() async throws {
        let h = try makeHarness(library: [Self.otherUrl])
        signIn(h, ultra: true)
        let answer = UltraFeedEpisodes(following: false, episodes: [makeState("ep-412", Self.readyAudio, .available)],
                                       feed: UltraFeedInfo(supported: true, reason: nil), showcase: true)
        await h.fake.script(feedEpisodes: .success(answer))
        await h.store.loadFeed(feedUrl: Self.otherUrl, fresh: false)
        let s = try subject(feed: Self.otherUrl)
        XCTAssertTrue(h.store.showcaseFeeds.isEmpty, "precondition: the list has not landed")

        XCTAssertTrue(h.store.unlockIsFree(for: s), "the card says Free and presses through with no confirmation, on the read's own flag")
        XCTAssertFalse(h.store.isShowcase(feedKey: s.feedKey), "the card's slot waits for the list: no showcase card above the unlock card")

        await h.fake.script(showcase: .success([UltraShowcaseFeed(feedUrl: Self.otherUrl, title: "Other Show")]))
        await h.store.refreshShowcase()
        XCTAssertTrue(h.store.isShowcase(feedKey: s.feedKey), "the list landed: the showcase card draws")
        XCTAssertTrue(h.store.unlockIsFree(for: s), "and the unlock stays free")
    }

    // MARK: - Read-only: no thumbs, no paid surface

    func test_aShowcaseRowHeldWithoutUltra_offersNoRating() async throws {
        let h = try makeHarness()
        let votes = UltraVoteBook(defaults: try makeDefaults(), account: { UltraShowcaseStoreTests.account })
        h.store.voteBook = votes
        await loadList(h)
        let s = try subject()
        let served = try JSONDecoder().decode(UltraEpisodeState.self, from: UltraFixtures.data("ultra-episode-feedback-response"))
        XCTAssertTrue(served.ratingsOpen, "precondition: the fixture says ratings are open")
        XCTAssertFalse(served.feedback?.isEmpty ?? true, "precondition: the fixture carries the listener's votes")
        // The podcast read's list form, with ratings open on the row, and then the single read from the fixture.
        var listForm = makeState("ep-412", Self.readyAudio, .ready, generation: 1)
        listForm.ratingsOpen = true
        await h.fake.script(feedEpisodes: .success(feedAnswer(rows: [listForm])),
                            episode: .success(UltraEpisodeAnswer(state: served, retryAfterSec: nil)))

        await h.store.loadFeed(feedUrl: Self.listedUrl, fresh: false)
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "precondition: the podcast read's row is held")
        for kind in UltraRatingKind.allCases {
            XCTAssertNil(UltraVoteTarget.forRating(subject: s, result: h.store.episode(for: s), kind: kind), "podcast read, \(kind)")
        }
        XCTAssertEqual(h.store.feed(forFeedUrl: Self.listedUrl)?.episodes.map(\.ratingsOpen), [false], "the held podcast read is closed too")

        await h.store.loadEpisode(s, fresh: true)
        XCTAssertNotNil(h.store.episode(for: s)?.summary, "precondition: the single read's results are held")
        XCTAssertNil(h.store.episode(for: s)?.feedback, "the served votes are not held")
        for kind in UltraRatingKind.allCases {
            XCTAssertNil(UltraVoteTarget.forRating(subject: s, result: h.store.episode(for: s), kind: kind), "single read, \(kind)")
            let target = try XCTUnwrap(UltraVoteTarget.make(subject: s, generation: 1, kind: kind))
            XCTAssertNil(votes.vote(for: target), "\(kind): a showcase read merges no vote into the book")
        }
    }

    func test_aLoadedList_opensNoPaidSurface() async throws {
        let h = try makeHarness()
        await loadList(h)
        let s = try subject()
        await h.fake.script(episode: .success(readyAnswer()))
        await h.store.loadEpisode(s)
        XCTAssertEqual(h.store.episode(for: s)?.generation, 1, "precondition: a showcase result is held")

        XCTAssertFalse(h.store.isEnabled)
        XCTAssertFalse(h.scheduler.isRunning, "no poll")
        XCTAssertNil(h.store.credits, "no allowance")
        XCTAssertEqual(h.store.notices, [])
        XCTAssertFalse(h.store.hasNew)
        XCTAssertNil(h.store.ratingTarget(for: s, kind: .summary), "no thumbs")
        XCTAssertEqual(h.store.attempts, [:])
        XCTAssertEqual(h.store.follows, [])
        XCTAssertNil(h.store.pollAfterSec)
        let paid = await h.fake.paidCalls()
        XCTAssertEqual(paid, [], "no unlock, request, allowance, follow or done-mark call")
    }

    // MARK: - Done marks: a read-only account records none

    private static let doneMoment = "ultra-moment:0f4c1c2e-7f6b-4c2a-9c3e-2b7d1f0a9e11"

    /// The outbox as the app root builds it, over the harness store's flag and account, on a suite of its own so the test can read the
    /// stored queue (`ultraPlayedOutbox_<account>`) raw.
    private func doneMarkOutbox(_ h: Harness) throws -> (outbox: UltraPlayedOutbox, defaults: UserDefaults) {
        let defaults = try makeDefaults()
        let store = h.store
        return (UltraPlayedOutbox(defaults: defaults, account: { store.account }, isEnabled: { store.isEnabled }), defaults)
    }

    /// A showcase moment or topic played to its end by an account without Ultra makes no `clips/played` mark: nothing is recorded into
    /// the outbox's stored queue (it would be sent later if the account got Ultra), and nothing is sent. With Ultra on the mark is
    /// recorded and posted as before, and with no client it is recorded and waits.
    func test_aFinishedClip_recordsNoDoneMark_withoutUltra_andSendsNothing_butWithUltraRecordsAndPosts() async throws {
        let rows: [(name: String, ultra: Bool, client: Bool, recorded: Bool, sent: Int)] = [
            ("showcase read, no Ultra", false, true, false, 0),
            ("showcase read, no Ultra, no client", false, false, false, 0),
            ("Ultra on", true, true, true, 1),
            ("Ultra on, no client: recorded and waits", true, false, true, 0),
        ]
        for row in rows {
            let h = try makeHarness()
            await loadList(h, ultra: row.ultra)
            let (outbox, defaults) = try doneMarkOutbox(h)
            XCTAssertEqual(h.store.isEnabled, row.ultra, "\(row.name): precondition: the flag")
            XCTAssertTrue(h.store.showsResults(for: try subject()), "\(row.name): precondition: the listed feed's results are readable")

            let posting = h.store.clipFinished(Self.doneMoment, account: Self.account, outbox: outbox, using: row.client ? h.fake : nil)
            await posting?.value

            XCTAssertEqual(defaults.data(forKey: "ultraPlayedOutbox_\(Self.account)") != nil, row.recorded, "\(row.name): the stored queue")
            XCTAssertEqual(outbox.pending.map(\.clipId), row.recorded ? [Self.doneMoment] : [], row.name)
            let sent = await h.fake.callCount(.clipPlayed)
            XCTAssertEqual(sent, row.sent, "\(row.name): clips/played calls")
        }
    }
}

// MARK: - The showcase card's words

/// The free example card's words: a table of the lines, then the catalog rules every showcase string answers to.
final class UltraShowcaseCopyTests: XCTestCase {

    private static let what = "YourPods Ultra adds a transcript, chapters, a summary, key points and moments to episodes you choose."
    private static let notReady = "This episode isn't ready yet."

    private static let showcaseKeys = [
        "ultra.showcase.heading", "ultra.showcase.what", "ultra.showcase.exampleNamed", "ultra.showcase.exampleUnnamed",
        "ultra.showcase.notReady", "ultra.showcase.allowanceNamed", "ultra.showcase.allowanceUnnamed", "ultra.showcase.about",
        "ultra.showcase.aboutHint", "ultra.showcase.seeExample",
    ]
    private static let cardKeys = ["ultra.card.free", "ultra.card.freeHint"]
    private static var allKeys: [String] { showcaseKeys + cardKeys }
    private static let languages = ["en", "de", "es", "fr", "it", "nl"]

    func test_lines_table() {
        // The rows are hasUltra x isReady x title. `named` is false for a title that is empty after trimming.
        let titles: [(title: String, named: Bool)] = [("Showcase Show", true), ("", false), ("  ", false)]
        var rows = 0
        for hasUltra in [true, false] {
            for isReady in [true, false, nil] as [Bool?] {
                for (title, named) in titles {
                    let expected: [String]
                    if hasUltra {
                        expected = [named ? "Showcase Show uses none of your allowance." : "This podcast uses none of your allowance."]
                    } else {
                        expected = [Self.what, named ? "Showcase Show is a free example." : "This podcast is a free example."]
                            + (isReady == false ? [Self.notReady] : [])
                    }
                    XCTAssertEqual(UltraShowcaseCopy.lines(hasUltra: hasUltra, isReady: isReady, title: title), expected,
                                   "hasUltra \(hasUltra), isReady \(String(describing: isReady)), title \"\(title)\"")
                    rows += 1
                }
            }
        }
        XCTAssertEqual(rows, 18, "two accounts, three readiness answers, three titles")
        XCTAssertEqual(UltraShowcaseCopy.lines(hasUltra: false, isReady: false, title: "Showcase Show"),
                       [Self.what, "Showcase Show is a free example.", Self.notReady], "the example")
        XCTAssertEqual(UltraShowcaseCopy.lines(hasUltra: false, isReady: nil, title: "  Padded Title \n"),
                       [Self.what, "Padded Title is a free example."], "a title is trimmed")
    }

    func test_seeExample_namesThePodcast() {
        XCTAssertEqual(UltraShowcaseCopy.seeExample(title: "Showcase Show"), "See a free example: Showcase Show")
    }

    func test_theWords_areTheCatalogsEnglish() {
        XCTAssertEqual(UltraShowcaseCopy.heading, "Free example")
        XCTAssertEqual(UltraShowcaseCopy.about, "About this podcast")
        XCTAssertEqual(UltraShowcaseCopy.aboutHint, "Opens the podcast's page.")
        XCTAssertEqual(UltraCardCopy.free, "Free")
        XCTAssertEqual(UltraCardCopy.freeHint, "Uses none of your allowance")
    }

    // MARK: The catalog

    private func repoFile(_ path: String) throws -> Data {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()
        url.deleteLastPathComponent()
        return try Data(contentsOf: url.appendingPathComponent(path))
    }

    private func catalogStrings() throws -> [String: Any] {
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: try repoFile("YourPods/YourPods/Localizable.xcstrings")) as? [String: Any])
        return try XCTUnwrap(catalog["strings"] as? [String: Any])
    }

    private func value(_ key: String, _ language: String, in strings: [String: Any]) -> String? {
        let entry = strings[key] as? [String: Any]
        let localizations = entry?["localizations"] as? [String: Any]
        let unit = (localizations?[language] as? [String: Any])?["stringUnit"] as? [String: Any]
        return unit?["value"] as? String
    }

    /// The conversion specifiers of a format string, in order (`%@`, `%lld`, `%d`...), with `%%` left out.
    private func specifiers(_ text: String) -> [String] {
        let pattern = #"%(?:[0-9]+\$)?(?:ll|l|h)?[@dDuUfFsS]"#
        let range = NSRange(text.startIndex..., in: text)
        return (try? NSRegularExpression(pattern: pattern))?.matches(in: text, range: range)
            .compactMap { Range($0.range, in: text).map { String(text[$0]) } } ?? []
    }

    func test_everyShowcaseKey_hasFiveTranslations_andTheSameSpecifiers() throws {
        let strings = try catalogStrings()
        for key in Self.allKeys {
            XCTAssertNotNil(strings[key], "\(key) is not in the app catalog")
            let english = try XCTUnwrap(value(key, "en", in: strings), "\(key): no English")
            XCTAssertFalse(english.isEmpty, "\(key): empty English")
            for language in ["de", "es", "fr", "it", "nl"] {
                let translated = value(key, language, in: strings)
                XCTAssertFalse(translated?.isEmpty ?? true, "\(key): no \(language) translation")
                XCTAssertNotEqual(translated, english, "\(key): \(language) is the English text")
                XCTAssertEqual(specifiers(translated ?? ""), specifiers(english), "\(key) (\(language)): the specifiers differ from English's")
            }
        }
        for key in ["ultra.showcase.exampleNamed", "ultra.showcase.allowanceNamed", "ultra.showcase.seeExample"] {
            XCTAssertEqual(specifiers(value(key, "en", in: strings) ?? ""), ["%@"], "\(key) takes the podcast's name, one string")
        }
    }

    func test_noShowcaseString_saysCreditOrAFigure() throws {
        let strings = try catalogStrings()
        let banned = ["credit", "beta", "hold", "expire", "refill", "top up"]
        var checked = 0
        for key in Self.allKeys {
            for language in Self.languages {
                let text = try XCTUnwrap(value(key, language, in: strings), "\(key) (\(language))")
                checked += 1
                for word in banned {
                    XCTAssertFalse(text.localizedCaseInsensitiveContains(word), "\(key) (\(language)) says \"\(word)\": \(text)")
                }
                XCTAssertNil(text.rangeOfCharacter(from: .decimalDigits), "\(key) (\(language)) carries a figure: \(text)")
                XCTAssertFalse(text.localizedCaseInsensitiveContains("sync"), "\(key) (\(language)) calls the showcase a Sync feature: \(text)")
            }
        }
        XCTAssertEqual(checked, Self.allKeys.count * Self.languages.count, "every key in all six languages")
    }

    /// The strings that name the allowance say it with the word the catalog already uses, never the language's word for credits.
    func test_theAllowanceStrings_useTheCatalogsAllowanceWord() throws {
        let strings = try catalogStrings()
        let word = ["en": "allowance", "de": "Kontingent", "es": "asignación", "fr": "quota", "it": "disponibilità", "nl": "bundel"]
        for key in ["ultra.showcase.allowanceNamed", "ultra.showcase.allowanceUnnamed", "ultra.card.freeHint"] {
            for (language, expected) in word {
                let text = try XCTUnwrap(value(key, language, in: strings), "\(key) (\(language))")
                XCTAssertTrue(text.localizedCaseInsensitiveContains(expected), "\(key) (\(language)) should say \(expected): \(text)")
            }
        }
    }

    /// The four French showcase strings with an apostrophe use the typographic one, as most of the catalog's other French Ultra strings do.
    func test_theFrenchShowcaseStrings_useTheTypographicApostrophe() throws {
        let strings = try catalogStrings()
        for key in ["ultra.showcase.notReady", "ultra.showcase.allowanceNamed", "ultra.showcase.allowanceUnnamed", "ultra.card.freeHint"] {
            let text = try XCTUnwrap(value(key, "fr", in: strings), "\(key) (fr)")
            XCTAssertFalse(text.contains("'"), "\(key) (fr) uses a straight apostrophe: \(text)")
            XCTAssertTrue(text.contains("\u{2019}"), "\(key) (fr) has no typographic apostrophe: \(text)")
        }
    }

    func test_everyKey_isReadWithStringLocalized_inItsCopyFile() throws {
        let showcase = try XCTUnwrap(String(data: try repoFile("YourPods/YourPods/Views/Ultra/UltraShowcaseCopy.swift"), encoding: .utf8))
        let card = try XCTUnwrap(String(data: try repoFile("YourPods/YourPods/Views/Ultra/UltraCardCopy.swift"), encoding: .utf8))
        for key in Self.showcaseKeys {
            XCTAssertTrue(showcase.contains("String(localized: \"\(key)\""), "\(key) must be read with String(localized:) in UltraShowcaseCopy")
        }
        for key in Self.cardKeys {
            XCTAssertTrue(card.contains("String(localized: \"\(key)\""), "\(key) must be read with String(localized:) in UltraCardCopy")
        }
    }
}

// MARK: - "About this podcast" opens the podcast's page

/// `NavigationState.openPodcastPage`: the library page when the podcast is followed (matched by feed key, so a differently spelled
/// URL still finds it), else the shared-podcast preview with Follow, else the failure alert.
@MainActor
final class UltraShowcaseNavigationTests: XCTestCase {

    /// Counts what it was asked to resolve, so a test can say "nothing was resolved".
    private final class CountingResolver: FeedResolving, @unchecked Sendable {
        let podcast: ResolvedPodcast?
        private(set) var asked: [String] = []
        init(podcast: ResolvedPodcast?) { self.podcast = podcast }
        func resolveFeed(_ feedUrl: String) async -> (podcast: ResolvedPodcast, episodes: [ResolvedEpisode])? {
            asked.append(feedUrl)
            guard let podcast else { return nil }
            return (podcast, [])
        }
    }

    private func router(_ resolver: CountingResolver, knownFeeds: Set<String> = []) -> sending DeepLinkRouter {
        DeepLinkRouter(resolver: resolver, isEpisodeKnown: { _ in false }, isPodcastKnown: { knownFeeds.contains($0) })
    }

    func test_openPodcastPage_opensTheLibraryPage_byFeedKey() async {
        let nav = NavigationState()
        nav.selectedTab = .home
        let resolver = CountingResolver(podcast: nil)
        let followed = Podcast(url: "https://FEEDS.example.com/showcase.xml/", title: "Showcase Show")
        let elsewhere = Podcast(url: "https://feeds.example.com/other.xml", title: "Other")

        await nav.openPodcastPage(feedUrl: "https://feeds.example.com/showcase.xml", subscriptions: [elsewhere, followed],
                                  router: router(resolver))

        XCTAssertTrue(nav.podcastToNavigate === followed, "the library podcast, though it is spelled differently")
        XCTAssertEqual(nav.selectedTab, .library, "the Library tab is opened")
        XCTAssertEqual(resolver.asked, [], "a followed podcast resolves nothing")
        XCTAssertNil(nav.pendingSharedPodcast)
        XCTAssertFalse(nav.deepLinkFailed)
    }

    func test_openPodcastPage_opensThePreview_forAPodcastNotFollowed() async {
        let nav = NavigationState()
        let resolver = CountingResolver(podcast: ResolvedPodcast(title: "Showcase Show", author: "Host", logoUrl: nil, description: "About"))
        let elsewhere = Podcast(url: "https://feeds.example.com/other.xml", title: "Other")

        await nav.openPodcastPage(feedUrl: "https://feeds.example.com/showcase.xml", subscriptions: [elsewhere], router: router(resolver))

        XCTAssertEqual(nav.pendingSharedPodcast?.feedUrl, "https://feeds.example.com/showcase.xml", "the preview sheet, with Follow")
        XCTAssertEqual(nav.pendingSharedPodcast?.title, "Showcase Show")
        XCTAssertNil(nav.podcastToNavigate, "no library page")
        XCTAssertFalse(nav.deepLinkFailed)
    }

    func test_openPodcastPage_saysItFailed_whenTheFeedCannotBeRead() async {
        let nav = NavigationState()
        let resolver = CountingResolver(podcast: nil)

        await nav.openPodcastPage(feedUrl: "https://feeds.example.com/showcase.xml", subscriptions: [], router: router(resolver))

        XCTAssertTrue(nav.deepLinkFailed, "the failure alert")
        XCTAssertNil(nav.pendingSharedPodcast)
        XCTAssertNil(nav.podcastToNavigate)
    }

    func test_EDGE_openPodcastPage_withNoFeedAddress_failsAndNeverMatchesAnotherNilKey() async {
        let nav = NavigationState()
        let resolver = CountingResolver(podcast: nil)
        // A library podcast whose own URL has no feed key must not be matched by an address that has none either.
        let keyless = Podcast(url: "", title: "Broken")

        await nav.openPodcastPage(feedUrl: "", subscriptions: [keyless], router: router(resolver))

        XCTAssertNil(nav.podcastToNavigate, "two nil keys are not a match")
        XCTAssertTrue(nav.deepLinkFailed, "an address with no key goes to the router, which cannot read it")
    }

    /// The link the Ultra offer will draw: `showcaseExample` names the podcast and its listed address, and the button opens it through
    /// `openPodcastPage`: the library page when the podcast is followed (a differently spelled address still finds it), else the preview.
    func test_theExampleOpensThroughOpenPodcastPage() async throws {
        let suite = "UltraShowcaseNavigationTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let fake = ShowcaseFakeAPI()
        await fake.script(showcase: .success([UltraShowcaseFeed(feedUrl: "https://feeds.example.com/showcase.xml", title: "Showcase Show")]))
        let scheduler = UltraRefreshScheduler(sleep: { _ in throw CancellationError() })
        let store = UltraStore(api: { () -> (any UltraAPI)? in fake }, library: { [] }, isConnected: { true },
                               settingsManager: SettingsManager(defaults: defaults), subscriptionManager: SubscriptionManager(),
                               scheduler: scheduler, defaults: defaults)
        scheduler.store = store
        store.advisoryDidChange(isUltra: false, account: "listener@example.com")
        store.accountDidChange(to: "listener@example.com")
        await store.refreshShowcase()
        let example = try XCTUnwrap(store.showcaseExample, "precondition: the list names an example")
        XCTAssertEqual(UltraShowcaseCopy.seeExample(title: example.title), "See a free example: Showcase Show")

        // Followed: the library page, by feed key.
        let followedNav = NavigationState()
        followedNav.selectedTab = .home
        let resolver = CountingResolver(podcast: nil)
        let followed = Podcast(url: "https://FEEDS.example.com/showcase.xml/", title: "Showcase Show")
        await followedNav.openPodcastPage(feedUrl: example.feedUrl, subscriptions: [followed], router: router(resolver))
        XCTAssertTrue(followedNav.podcastToNavigate === followed, "a followed example opens its library page")
        XCTAssertEqual(followedNav.selectedTab, .library)
        XCTAssertEqual(resolver.asked, [], "nothing is resolved for a followed podcast")

        // Not followed: the preview with Follow.
        let previewNav = NavigationState()
        let previewResolver = CountingResolver(podcast: ResolvedPodcast(title: "Showcase Show", author: "Host", logoUrl: nil, description: "About"))
        await previewNav.openPodcastPage(feedUrl: example.feedUrl, subscriptions: [], router: router(previewResolver))
        XCTAssertEqual(previewNav.pendingSharedPodcast?.feedUrl, "https://feeds.example.com/showcase.xml", "the preview, at the listed address")
        XCTAssertNil(previewNav.podcastToNavigate)
    }
}

// MARK: - The fake API

private struct UnscriptedShowcaseCall: Error {}

/// A scripted `UltraAPI` for the showcase rule: `showcase`, `feedEpisodes` and `episode` answer what the test scripts; every
/// other route is recorded and throws. `feedEpisodes` can be held open until the test releases it.
private actor ShowcaseFakeAPI: UltraAPI {
    enum Method: Hashable, Sendable { case showcase, feedEpisodes, episode, unlock, requests, credits, follows, follow, unfollow, clipPlayed }

    private(set) var calls: [Method] = []
    private var showcaseResult: Result<[UltraShowcaseFeed], Error> = .failure(UnscriptedShowcaseCall())
    private var feedEpisodesResult: Result<UltraFeedEpisodes, Error> = .failure(UnscriptedShowcaseCall())
    private var episodeResult: Result<UltraEpisodeAnswer?, Error> = .failure(UnscriptedShowcaseCall())
    private var holdingFeedEpisodes = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    /// What the next `showcase()` call answers once it is released; nil when no call is to be held.
    private var heldShowcaseAnswer: Result<[UltraShowcaseFeed], Error>?
    private var parkedShowcase: CheckedContinuation<Void, Never>?

    /// Sets the result of each method that is passed; the others keep what they had.
    func script(showcase: Result<[UltraShowcaseFeed], Error>? = nil,
                feedEpisodes: Result<UltraFeedEpisodes, Error>? = nil,
                episode: Result<UltraEpisodeAnswer?, Error>? = nil) {
        if let showcase { showcaseResult = showcase }
        if let feedEpisodes { feedEpisodesResult = feedEpisodes }
        if let episode { episodeResult = episode }
    }

    /// From now on `feedEpisodes` parks, after recording the call, until `releaseFeedEpisodes()`.
    func holdFeedEpisodes() { holdingFeedEpisodes = true }

    func releaseFeedEpisodes() {
        holdingFeedEpisodes = false
        for continuation in parked { continuation.resume() }
        parked = []
    }

    /// The next `showcase()` call, and only that one, parks after recording itself until `releaseHeldShowcase()`, then answers `result`.
    /// Later calls answer what `script(showcase:)` set, so a second read can finish while the first is out.
    func holdNextShowcase(thenAnswering result: Result<[UltraShowcaseFeed], Error>) { heldShowcaseAnswer = result }

    func releaseHeldShowcase() {
        parkedShowcase?.resume()
        parkedShowcase = nil
    }

    func callCount(_ method: Method) -> Int { calls.filter { $0 == method }.count }

    /// The routes only Ultra may reach.
    func paidCalls() -> [Method] { calls.filter { ![.showcase, .feedEpisodes, .episode].contains($0) } }

    func showcase() async throws -> [UltraShowcaseFeed] {
        calls.append(.showcase)
        if let held = heldShowcaseAnswer {
            heldShowcaseAnswer = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in parkedShowcase = continuation }
            return try held.get()
        }
        return try showcaseResult.get()
    }

    func feedEpisodes(feedUrl: String) async throws -> UltraFeedEpisodes {
        calls.append(.feedEpisodes)
        let result = feedEpisodesResult
        if holdingFeedEpisodes {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in parked.append(continuation) }
        }
        return try result.get()
    }

    func episode(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer? {
        calls.append(.episode)
        return try episodeResult.get()
    }

    func unlock(feedUrl: String, guid: String?, enclosureUrl: String?) async throws -> UltraEpisodeAnswer {
        calls.append(.unlock); throw UnscriptedShowcaseCall()
    }
    func requests(limit: Int) async throws -> UltraRequestsAnswer { calls.append(.requests); throw UnscriptedShowcaseCall() }
    func credits() async throws -> UltraCredits { calls.append(.credits); throw UnscriptedShowcaseCall() }
    func follows() async throws -> [UltraFollow] { calls.append(.follows); throw UnscriptedShowcaseCall() }
    func follow(feedUrl: String) async throws -> UltraFollow { calls.append(.follow); throw UnscriptedShowcaseCall() }
    func unfollow(feedUrl: String) async throws -> Bool { calls.append(.unfollow); throw UnscriptedShowcaseCall() }
    func clipPlayed(clipId: String, at: Date) async throws { calls.append(.clipPlayed); throw UnscriptedShowcaseCall() }
}
