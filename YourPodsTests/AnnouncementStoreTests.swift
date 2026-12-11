import XCTest
import Synchronization
@testable import YourPods

/// The What's New and News fetcher, and what the app sends. It asks the fetch gate on
/// every refresh and makes no request of any kind when the gate says no; otherwise it fetches each file at most once per 24 hours,
/// with a short back-off after a failure, as a plain GET with nothing but the frozen third-party User-Agent, through a session that
/// keeps no cookies, credentials or cache. Only an HTTP 200 whose body decodes as a usable file replaces the last good copy, which
/// is cached on disk per language.
@MainActor
final class AnnouncementStoreTests: XCTestCase {

    // MARK: - Fixtures

    private static let start = ISO8601DateFormatter().date(from: "2026-12-05T12:00:00Z") ?? .distantPast

    private static let optedIn = AnnouncementGateInputs(firebaseSignedIn: false, ultraOnlyModeStored: false, activeServerHost: nil,
                                                        newsFromYourPodsOptIn: true)
    private static let noAccountNoOptIn = AnnouncementGateInputs(firebaseSignedIn: false, ultraOnlyModeStored: false,
                                                                 activeServerHost: nil, newsFromYourPodsOptIn: false)

    /// A What's New file the server answers with: one 26.11.0 release, so it is told apart from the 26.9.0 snapshot.
    private static let serverWhatsNew = Data(
        (#"{"schema":1,"locale":"en","releases":[{"version":"26.11.0","url":"https://yourpods.app/whats-new/#v26-11-0","#
            + #""highlights":[{"id":"26.11.0-x","icon":"*","title":"T","description":"D","platforms":["ios","mac"]}]}]}"#).utf8)
    private static let serverNews = Data(
        (#"{"version":"https://jsonfeed.org/version/1.1","items":[{"id":"2026-12-01-n1","url":"https://yourpods.app/news/#2026-12-01-n1","#
            + #""title":"T","content_text":"X","date_published":"2026-12-01T00:00:00Z"}]}"#).utf8)
    private static let notFoundPage = Data("<html><body>404 Not Found</body></html>".utf8)

    private var cacheDirectory: URL!
    private var snapshotData: Data?
    private var gate = AnnouncementStoreTests.optedIn
    private var language = "en"
    private var now = AnnouncementStoreTests.start
    /// The server copy's release, so a fetched copy is served; a test about the snapshot's release sets 26.9.0.
    private var appVersion = "26.11.0"

    override func setUp() async throws {
        try await super.setUp()
        cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("AnnouncementStoreTests-\(UUID().uuidString)")
        snapshotData = try ServerFixtures.data("whats-new-contract")
        gate = Self.optedIn
        language = "en"
        now = Self.start
        appVersion = "26.11.0"
        XCTAssertEqual(NewsFeed.decode(Self.serverNews)?.items.count, 1, "the server's news decodes to one item, so comparing it means something")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: cacheDirectory)
        try await super.tearDown()
    }

    private func makeStore(_ transport: any AnnouncementTransport) -> AnnouncementStore {
        let snapshot = snapshotData
        return AnnouncementStore(gateInputs: { [unowned self] in self.gate }, languageCode: { [unowned self] in self.language },
                                 transport: transport, cache: AnnouncementCache(directory: cacheDirectory),
                                 snapshot: { _ in snapshot }, now: { [unowned self] in self.now }, appVersion: appVersion)
    }

    private func answeringBoth() async -> FakeAnnouncementTransport {
        let transport = FakeAnnouncementTransport()
        await transport.answer("whats-new.json", .status(200, Self.serverWhatsNew))
        await transport.answer("news.json", .status(200, Self.serverNews))
        return transport
    }

    private var snapshotFile: WhatsNewFile? { snapshotData.flatMap(WhatsNewFile.decode) }
    private var serverWhatsNewFile: WhatsNewFile? { WhatsNewFile.decode(Self.serverWhatsNew) }
    private var serverNewsFeed: NewsFeed? { NewsFeed.decode(Self.serverNews) }

    // MARK: - URLs

    func test_urls_perAppLanguage() {
        let rows: [(language: String, whatsNew: String, news: String)] = [
            ("en", "https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"),
            ("en-GB", "https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"),
            ("de", "https://yourpods.app/de-de/whats-new.json", "https://yourpods.app/de-de/news.json"),
            ("de-AT", "https://yourpods.app/de-de/whats-new.json", "https://yourpods.app/de-de/news.json"),
            ("fr", "https://yourpods.app/fr/whats-new.json", "https://yourpods.app/fr/news.json"),
            ("fr-CA", "https://yourpods.app/fr/whats-new.json", "https://yourpods.app/fr/news.json"),
            ("it", "https://yourpods.app/it/whats-new.json", "https://yourpods.app/it/news.json"),
            ("es", "https://yourpods.app/es/whats-new.json", "https://yourpods.app/es/news.json"),
            ("es-419", "https://yourpods.app/es/whats-new.json", "https://yourpods.app/es/news.json"),
            ("nl", "https://yourpods.app/nl/whats-new.json", "https://yourpods.app/nl/news.json"),
            ("NL_be", "https://yourpods.app/nl/whats-new.json", "https://yourpods.app/nl/news.json"),
            // Any other app language reads English.
            ("pt-BR", "https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"),
            ("ja", "https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"),
            ("", "https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"),
        ]
        for row in rows {
            XCTAssertEqual(AnnouncementRequests.url(for: .whatsNew, languageCode: row.language)?.absoluteString, row.whatsNew, row.language)
            XCTAssertEqual(AnnouncementRequests.url(for: .news, languageCode: row.language)?.absoluteString, row.news, row.language)
        }
    }

    // MARK: - Request shape (quoted to the site for its privacy text)

    /// Both requests are plain GETs of the two public files, with no query, no body, no conditional or auth header, and no header
    /// but `User-Agent`, which is the frozen third-party string, not the versioned first-party one (the request does not reveal the
    /// build), and `Accept-Language`, set to the one language of the file requested so that URLSession does not send the device's
    /// whole preferred-language list: the header says nothing the path does not. Read off the requests the store actually handed the
    /// transport, in English and in German.
    func test_requestShape_plainGET_onlyUserAgentAndTheFilesLanguage() async {
        XCTAssertNotEqual(HTTPUserAgent.thirdParty, HTTPUserAgent.firstParty, "the check below must be able to tell them apart")
        let rows: [(language: String, header: String, urls: [String])] = [
            ("en-GB", "en", ["https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"]),
            ("de-AT", "de", ["https://yourpods.app/de-de/whats-new.json", "https://yourpods.app/de-de/news.json"]),
            ("fr", "fr", ["https://yourpods.app/fr/whats-new.json", "https://yourpods.app/fr/news.json"]),
            ("pt-BR", "en", ["https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"]),
        ]
        for row in rows {
            try? FileManager.default.removeItem(at: cacheDirectory)
            language = row.language
            let transport = await answeringBoth()
            await makeStore(transport).refreshIfDue()
            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.url?.absoluteString }, row.urls, row.language)
            for request in requests {
                let name = "\(row.language): \(request.url?.absoluteString ?? "?")"
                XCTAssertEqual(request.httpMethod, "GET", name)
                XCTAssertEqual(request.allHTTPHeaderFields ?? [:], ["User-Agent": HTTPUserAgent.thirdParty, "Accept-Language": row.header], name)
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), name)
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"), name)
                XCTAssertNil(request.value(forHTTPHeaderField: "If-Modified-Since"), name)
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), name)
                XCTAssertNil(request.url?.query, name)
                XCTAssertNil(request.url?.fragment, name)
                XCTAssertNil(request.httpBody, name)
                XCTAssertNil(request.httpBodyStream, name)
                XCTAssertFalse(request.httpShouldHandleCookies, name)
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData, name)
            }
        }
    }

    /// The session is a dedicated ephemeral one that stores no cookies, credentials or responses and adds no headers of its own.
    /// Pinned on the factory and on the production transport's own session, which is built from it.
    func test_sessionConfiguration_ephemeral_noCookiesCredentialsOrCache() {
        let configurations: [(name: String, configuration: URLSessionConfiguration)] = [
            ("factory", AnnouncementRequests.sessionConfiguration()),
            ("production transport", URLSessionAnnouncementTransport().session.configuration),
        ]
        for (name, configuration) in configurations {
            XCTAssertNil(configuration.identifier, "\(name): not a background session")
            XCTAssertNil(configuration.httpCookieStorage, name)
            XCTAssertFalse(configuration.httpShouldSetCookies, name)
            XCTAssertEqual(configuration.httpCookieAcceptPolicy, .never, name)
            XCTAssertNil(configuration.urlCredentialStorage, name)
            XCTAssertNil(configuration.urlCache, name)
            XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData, name)
            XCTAssertTrue((configuration.httpAdditionalHeaders ?? [:]).isEmpty, "\(name): no session-wide headers")
            XCTAssertEqual(configuration.timeoutIntervalForResource, 60, "\(name): a trickling answer cannot hold a refresh for days")
        }
        XCTAssertFalse(URLSessionAnnouncementTransport().session === URLSession.shared, "never the shared session")
    }

    // MARK: - The gate

    func test_gateClosed_makesNoRequest_servesTheSnapshot_andNoNews_evenWithACache() async throws {
        // A cache from an earlier, allowed fetch.
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile, "control: the allowed fetch served the server's copy")
        XCTAssertEqual(store.news, serverNewsFeed, "control: the allowed fetch served news")
        let before = await transport.requests.count
        XCTAssertEqual(before, 2)

        gate = Self.noAccountNoOptIn
        now = now.addingTimeInterval(48 * 3600)
        await store.refreshIfDue()
        let after = await transport.requests.count
        XCTAssertEqual(after, before, "no request of any kind when the gate is closed")
        XCTAssertEqual(store.whatsNew, snapshotFile, "the bundled snapshot, not the cached copy")
        XCTAssertNil(store.news, "news is only for listeners who may fetch: the cached copy is not served")

        // A fresh store on the same cache (a relaunch) serves the same.
        let relaunched = makeStore(transport)
        await relaunched.refreshIfDue()
        XCTAssertEqual(relaunched.whatsNew, snapshotFile)
        XCTAssertNil(relaunched.news)
        let afterRelaunch = await transport.requests.count
        XCTAssertEqual(afterRelaunch, before)
    }

    func test_gateClosed_withNoSnapshot_servesNothing() async {
        snapshotData = nil
        gate = Self.noAccountNoOptIn
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertNil(store.whatsNew)
        XCTAssertNil(store.news)
        let count = await transport.requests.count
        XCTAssertEqual(count, 0)
    }

    /// The invariant under the Get Started promise: for every combination where the isolation note shows and the opt-in is off,
    /// `refreshIfDue()` records zero requests. Control: the same store with the opt-in on records two.
    func test_wheneverTheIsolationNoteShows_andOptInIsOff_refreshMakesNoRequest() async {
        let rows = IsolationNoteRow.all.filter { $0.noteShows && !$0.optIn }
        XCTAssertEqual(IsolationNoteRow.all.count, IsolationNoteRow.expectedCount)
        XCTAssertGreaterThan(rows.count, 0, "no row shows the note, so the invariant proves nothing")
        var violations: [String] = []
        for row in rows {
            gate = AnnouncementGateInputs(firebaseSignedIn: row.firebase, ultraOnlyModeStored: row.ultraOnly, activeServerHost: row.host,
                                          newsFromYourPodsOptIn: false)
            let transport = await answeringBoth()
            await makeStore(transport).refreshIfDue()
            let count = await transport.requests.count
            if count != 0 { violations.append("\(count) request(s): " + row.description) }
        }
        XCTAssertTrue(violations.isEmpty, "\(violations.count) violations, first: \(violations.prefix(3).joined(separator: " | "))")

        let first = rows[0]
        gate = AnnouncementGateInputs(firebaseSignedIn: first.firebase, ultraOnlyModeStored: first.ultraOnly, activeServerHost: first.host,
                                      newsFromYourPodsOptIn: true)
        let transport = await answeringBoth()
        await makeStore(transport).refreshIfDue()
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "control: with the opt-in on the same listener fetches both files")
    }

    /// The gate is asked at request time on every refresh, never remembered: turning the opt-in off stops the next request.
    func test_turningTheOptInOff_betweenTwoDueRefreshes_stopsTheSecond() async {
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        let first = await transport.requests.count
        XCTAssertEqual(first, 2)

        gate = Self.noAccountNoOptIn
        now = now.addingTimeInterval(25 * 3600)      // both files are due again
        await store.refreshIfDue()
        let second = await transport.requests.count
        XCTAssertEqual(second, 2, "no request after the opt-in went off")
        XCTAssertNil(store.news)

        gate = Self.optedIn
        await store.refreshIfDue()
        let third = await transport.requests.count
        XCTAssertEqual(third, 4, "control: on again, the due files are fetched")
    }

    /// The gate is asked again before every request and before a result is used: the opt-in turned off while the first request is
    /// in flight stops the second request, and the first answer is neither served nor cached.
    func test_theGateClosingMidRefresh_stopsTheNextRequest_andDropsTheAnswer() async throws {
        let transport = await answeringBoth()
        await transport.holdFirstRequest()
        let store = makeStore(transport)
        let requested = expectation(description: "the first request is in flight")
        await transport.onRequest { count in if count == 1 { requested.fulfill() } }
        let refresh = Task { await store.refreshIfDue() }
        await fulfillment(of: [requested], timeout: 5)
        gate = Self.noAccountNoOptIn
        await transport.release()
        await refresh.value
        let count = await transport.requests.count
        XCTAssertEqual(count, 1, "no request after the gate closed")
        XCTAssertEqual(store.whatsNew, snapshotFile, "the answer that arrived after the gate closed is not served")
        XCTAssertNil(store.news)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent("en/whats-new.json").path),
                       "nor cached")
    }

    /// With What's New off on Home the card and its news are hidden, so nothing is fetched: no request on a refresh or a
    /// foreground, even with the fetch gate open. On again, the next foreground fetches.
    func test_whatsNewOffOnHome_makesNoRequest_andOnAgainTheNextForegroundFetches() async throws {
        var off = Self.optedIn
        off.showWhatsNewOnHome = false
        XCTAssertTrue(off.mayFetch, "the fetch gate itself is open: only the Home switch is off")
        gate = off
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        await store.appBecameActive()?.value
        let whileOff = await transport.requests.count
        XCTAssertEqual(whileOff, 0, "no request while What's New is off on Home")

        gate = Self.optedIn
        now = now.addingTimeInterval(60)
        await store.appBecameActive()?.value
        let afterOn = await transport.requests.count
        XCTAssertEqual(afterOn, 2, "on again: the next foreground fetches both files")
    }

    /// The Home switch is read from the same settings as the rest of the gate's inputs.
    func test_gateInputs_carryTheHomeSwitch() throws {
        let suite = "AnnouncementStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        XCTAssertTrue(AnnouncementGateInputs.read(from: settings).showWhatsNewOnHome, "on by default")
        settings.showWhatsNewOnHome = false
        XCTAssertFalse(AnnouncementGateInputs.read(from: settings).showWhatsNewOnHome)
    }

    // MARK: - The gate decides at read time

    /// Turning News from YourPods off (or signing out, or switching to Vault) hides news and the fetched What's New at once, with no
    /// refresh and no request; turning it on again serves the held copies.
    func test_theGateClosing_withNoRefresh_hidesNewsAtOnce() async {
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.news, serverNewsFeed, "control: news is served while the gate is open")

        gate = Self.noAccountNoOptIn
        XCTAssertNil(store.news, "no news the moment the gate closes")
        XCTAssertEqual(store.whatsNew, snapshotFile, "and the snapshot, not the fetched copy")
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "no request was made to get there")

        gate = Self.optedIn
        XCTAssertEqual(store.news, serverNewsFeed, "open again: the held copy, still without a refresh")
    }

    /// The bundled snapshot is served before the first refresh, whether or not the gate is open.
    func test_theSnapshot_isServedBeforeTheFirstRefresh() {
        for open in [true, false] {
            gate = open ? Self.optedIn : Self.noAccountNoOptIn
            let store = makeStore(FakeAnnouncementTransport())
            XCTAssertEqual(store.whatsNew, snapshotFile, "gate open: \(open)")
            XCTAssertNil(store.news, "gate open: \(open)")
        }
    }

    /// The gate closing while the fetched bytes are being written: the answer is not published, not served once the gate opens, and
    /// not served by the next refresh either when that refresh's own fetch fails: nothing written while the gate was closed is left
    /// on disk for it to read.
    func test_theGateClosingDuringTheCacheWrite_publishesNothing() async {
        let transport = FakeAnnouncementTransport()
        await transport.answer("whats-new.json", .status(404, Self.notFoundPage))
        await transport.answer("news.json", .status(200, Self.serverNews))
        let snapshot = snapshotData
        let gateSwitch = GateSwitch(Self.optedIn)
        let cache = AnnouncementCache(directory: cacheDirectory, didWrite: {
            await MainActor.run { gateSwitch.inputs = AnnouncementStoreTests.noAccountNoOptIn }
        })
        let store = AnnouncementStore(gateInputs: { gateSwitch.inputs }, languageCode: { "en" }, transport: transport,
                                      cache: cache, snapshot: { _ in snapshot }, now: { [unowned self] in self.now },
                                      appVersion: appVersion)
        await store.refreshIfDue()
        XCTAssertNil(store.news)
        gateSwitch.inputs = Self.optedIn
        XCTAssertNil(store.news, "the answer that finished writing after the gate closed was never published")

        await transport.answer("news.json", .status(404, Self.notFoundPage))
        now = now.addingTimeInterval(60)
        await store.refreshIfDue()
        let requested = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(requested, ["whats-new.json", "news.json", "news.json"], "control: news was not stamped, so it was asked again")
        XCTAssertNil(store.news, "the next refresh failed, and the bytes written while the gate was closed are not served")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent("en/news.json").path),
                       "nor left in the cache")
    }

    /// An answer written while the gate closed never replaces the last good copy on disk: after a relaunch whose fetch fails, the
    /// copy fetched and stamped earlier is served, not the dropped one.
    func test_anAnswerWrittenWhileTheGateClosed_neverReplacesTheLastGoodCopy() async throws {
        let transport = await answeringBoth()
        let snapshot = snapshotData
        let gateSwitch = GateSwitch(Self.optedIn)
        let cache = AnnouncementCache(directory: cacheDirectory, didWrite: {
            await MainActor.run { gateSwitch.closeIfAsked(to: AnnouncementStoreTests.noAccountNoOptIn) }
        })
        func store(_ transport: FakeAnnouncementTransport) -> AnnouncementStore {
            AnnouncementStore(gateInputs: { gateSwitch.inputs }, languageCode: { "en" }, transport: transport, cache: cache,
                              snapshot: { _ in snapshot }, now: { [unowned self] in self.now }, appVersion: appVersion)
        }
        await store(transport).refreshIfDue()
        XCTAssertEqual(try Data(contentsOf: cacheDirectory.appendingPathComponent("en/news.json")), Self.serverNews,
                       "control: the first answer was cached")

        let later = Data((#"{"version":"https://jsonfeed.org/version/1.1","items":[{"id":"2026-12-02-later","#
            + #""url":"https://yourpods.app/news/","title":"Later","content_text":"Y"}]}"#).utf8)
        XCTAssertNotNil(NewsFeed.decode(later))
        await transport.answer("whats-new.json", .status(404, Self.notFoundPage))
        await transport.answer("news.json", .status(200, later))
        now = now.addingTimeInterval(25 * 3600)
        gateSwitch.closesOnNextWrite = true
        await store(transport).refreshIfDue()
        XCTAssertFalse(gateSwitch.closesOnNextWrite, "control: the later news answer reached the write, and the gate closed there")
        gateSwitch.inputs = Self.optedIn

        let failing = FakeAnnouncementTransport()
        now = now.addingTimeInterval(60)
        let relaunched = store(failing)
        await relaunched.refreshIfDue()
        let attempted = await failing.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertTrue(attempted.contains("news.json"), "control: news was due again and its fetch failed")
        XCTAssertEqual(relaunched.news, serverNewsFeed, "the copy fetched while the gate was open, not the one written after it closed")
        XCTAssertEqual(try Data(contentsOf: cacheDirectory.appendingPathComponent("en/news.json")), Self.serverNews)
    }

    /// A refresh stuck on a request does not hold back the gate closing: news goes at once.
    func test_aStuckRefresh_doesNotHoldBackTheGateClosing() async {
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.news, serverNewsFeed)

        now = now.addingTimeInterval(25 * 3600)
        await transport.holdNextRequest()
        let requested = expectation(description: "the second refresh's first request is in flight")
        await transport.onRequest { count in if count == 3 { requested.fulfill() } }
        let refresh = Task { await store.refreshIfDue() }
        await fulfillment(of: [requested], timeout: 5)
        gate = Self.noAccountNoOptIn
        XCTAssertNil(store.news, "gone while the refresh is still waiting on its request")
        await transport.release()
        await refresh.value
        XCTAssertNil(store.news)
    }

    /// A refresh asked for while one runs is not lost: the running one goes round again (here, for the language the app switched to).
    func test_aRefreshAskedWhileOneRuns_isRunWhenItEnds() async {
        let transport = await answeringBoth()
        await transport.holdFirstRequest()
        let store = makeStore(transport)
        let requested = expectation(description: "the first request is in flight")
        await transport.onRequest { count in if count == 1 { requested.fulfill() } }
        let first = Task { await store.refreshIfDue() }
        await fulfillment(of: [requested], timeout: 5)
        language = "de"
        await store.refreshIfDue()              // returns at once: one is running
        await transport.release()
        await first.value
        let urls = await transport.requests.map { $0.url?.absoluteString ?? "?" }
        XCTAssertEqual(urls, ["https://yourpods.app/whats-new.json", "https://yourpods.app/news.json",
                              "https://yourpods.app/de-de/whats-new.json", "https://yourpods.app/de-de/news.json"])
    }

    /// In the app the gate reads observed settings, so a view reading `news` is told when News from YourPods goes off.
    func test_readingNews_tracksTheSettingsTheGateReads() async throws {
        let suite = "AnnouncementStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.newsFromYourPodsOptIn = true
        let transport = await answeringBoth()
        let store = AnnouncementStore(gateInputs: { AnnouncementGateInputs.read(from: settings) }, languageCode: { "en" },
                                      transport: transport, cache: AnnouncementCache(directory: cacheDirectory),
                                      now: { [unowned self] in self.now }, appVersion: appVersion)
        await store.refreshIfDue()
        XCTAssertEqual(store.news, serverNewsFeed)
        let changed = expectation(description: "a reader of news is told the gate changed")
        withObservationTracking { _ = store.news } onChange: { changed.fulfill() }
        settings.newsFromYourPodsOptIn = false
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertNil(store.news)
    }

    /// A Firebase sign-out can close the gate with no other input changing: Delete My Account for a YourPods profile that is not
    /// the active one (the active profile stays a gPodder one, so `activeProfileId` is untouched), or a sign-out the Firebase SDK
    /// forces. The app's auth-state relay reports it (`SettingsManager.firebaseUserDidChange()`), so a reader of `news` is told and
    /// news goes at once.
    func test_aFirebaseSignOut_alone_tellsAReaderOfNews() async throws {
        let suite = "AnnouncementStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ServerProfile(name: "Home server", baseUrl: "https://gpodder.example/")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profile.id, forKey: "activeProfileId")
        let uid = FirebaseUIDBox("uid")
        let settings = SettingsManager(defaults: defaults, firebaseUID: { uid.value })
        let transport = await answeringBoth()
        let store = AnnouncementStore(gateInputs: { AnnouncementGateInputs.read(from: settings) }, languageCode: { "en" },
                                      transport: transport, cache: AnnouncementCache(directory: cacheDirectory),
                                      now: { [unowned self] in self.now }, appVersion: appVersion)
        await store.refreshIfDue()
        XCTAssertEqual(store.news, serverNewsFeed, "control: signed in to Firebase, so the gate is open")
        XCTAssertFalse(settings.newsFromYourPodsOptIn, "control: the Firebase user is the only open input")

        let told = expectation(description: "a reader of news is told the sign-out closed the gate")
        withObservationTracking { _ = store.news } onChange: { told.fulfill() }
        uid.value = nil
        settings.firebaseUserDidChange()
        await fulfillment(of: [told], timeout: 1)
        XCTAssertNil(store.news)
    }

    /// The gate closing while the second file is in flight drops that answer but keeps the first file's success: once open again,
    /// the first file is not fetched again within its day, in this process or after a relaunch.
    func test_theGateClosingMidRefresh_keepsTheStampOfWhatAlreadySucceeded() async {
        let transport = await answeringBoth()
        await transport.holdRequest(number: 2)
        let store = makeStore(transport)
        let requested = expectation(description: "the news request is in flight")
        await transport.onRequest { count in if count == 2 { requested.fulfill() } }
        let refresh = Task { await store.refreshIfDue() }
        await fulfillment(of: [requested], timeout: 5)
        gate = Self.noAccountNoOptIn
        await transport.release()
        await refresh.value

        gate = Self.optedIn
        now = now.addingTimeInterval(60)
        await store.refreshIfDue()
        var paths = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(paths, ["whats-new.json", "news.json", "news.json"], "only the dropped file is fetched again")

        let relaunched = makeStore(transport)
        await relaunched.refreshIfDue()
        paths = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(paths.count, 3, "the stamps were saved to disk too")
    }

    func test_gateInputs_areReadFromTheSameSettingsTheGetStartedCardReads() throws {
        let suite = "AnnouncementStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(AnnouncementGateInputs.read(from: SettingsManager(defaults: defaults)), Self.noAccountNoOptIn)

        let profile = ServerProfile(name: "Sync", baseUrl: "https://SYNC.yourpods.app:8443/api/2")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "serverProfiles")
        defaults.set(profile.id, forKey: "activeProfileId")
        let settings = SettingsManager(defaults: defaults, firebaseUID: { "uid" })
        settings.ultraOnlyProfileID = "ultra-profile"
        settings.newsFromYourPodsOptIn = true
        XCTAssertEqual(AnnouncementGateInputs.read(from: settings),
                       AnnouncementGateInputs(firebaseSignedIn: true, ultraOnlyModeStored: true,
                                              activeServerHost: UltraAccountResolver.host(of: settings.activeProfile?.baseUrl),
                                              newsFromYourPodsOptIn: true))
        XCTAssertEqual(AnnouncementGateInputs.read(from: settings).activeServerHost, "sync.yourpods.app")
    }

    // MARK: - A fetched copy without this build's release

    /// The site publishes a release only once that build is on the App Store, so a fetched or cached file can lack the release the
    /// bundled snapshot has. Highlights then come from the snapshot; a fetched file that has this build's release wins.
    func test_preferredWhatsNew_table() throws {
        let snapshot = try XCTUnwrap(snapshotFile)            // 26.9.0
        let server = try XCTUnwrap(serverWhatsNewFile)        // 26.11.0
        let rows: [(why: String, fetched: WhatsNewFile?, snapshot: WhatsNewFile?, version: String, expected: WhatsNewFile?)] = [
            ("fetched has this release", server, snapshot, "26.11.0", server),
            ("fetched has it, compared numerically", server, snapshot, "26.11", server),
            ("fetched lacks it, the snapshot has it", server, snapshot, "26.9.0", snapshot),
            ("neither has it: the snapshot", server, snapshot, "27.1.0", snapshot),
            ("fetched lacks it, no snapshot", server, nil, "26.9.0", nil),
            ("nothing fetched", nil, snapshot, "26.11.0", snapshot),
            ("both have it: the fetched copy", snapshot, snapshot, "26.9.0", snapshot),
        ]
        for row in rows {
            XCTAssertEqual(AnnouncementStore.preferredWhatsNew(fetched: row.fetched, snapshot: row.snapshot, appVersion: row.version),
                           row.expected, row.why)
        }
    }

    func test_aFetchedCopyWithoutThisBuildsRelease_doesNotHideTheSnapshot_freshOrCached() async {
        appVersion = "26.9.0"                                   // the snapshot's release, not the server copy's
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "control: both files were fetched")
        XCTAssertEqual(store.whatsNew, snapshotFile, "freshly fetched copy lacks 26.9.0: the snapshot")
        XCTAssertEqual(store.news, serverNewsFeed, "news is unaffected")

        let relaunched = makeStore(FakeAnnouncementTransport())
        await relaunched.refreshIfDue()
        XCTAssertEqual(relaunched.whatsNew, snapshotFile, "cached copy lacks 26.9.0: the snapshot")

        appVersion = "26.11.0"
        let current = makeStore(FakeAnnouncementTransport())
        await current.refreshIfDue()
        XCTAssertEqual(current.whatsNew, serverWhatsNewFile, "control: a cached copy with this build's release is served")
    }

    // MARK: - At most once a day

    func test_aSuccess_isNotRepeatedWithin24Hours() async {
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile)
        XCTAssertEqual(store.news, serverNewsFeed)

        let rows: [(after: TimeInterval, total: Int)] = [(60, 2), (23 * 3600 + 3599, 2), (24 * 3600, 4), (24 * 3600 + 60, 4)]
        for row in rows {
            now = Self.start.addingTimeInterval(row.after)
            await store.refreshIfDue()
            let count = await transport.requests.count
            XCTAssertEqual(count, row.total, "after \(row.after)s")
        }
        XCTAssertEqual(AnnouncementStore.successInterval, 24 * 3600)
    }

    func test_twoOverlappingRefreshes_requestEachFileOnce() async {
        let transport = await answeringBoth()
        await transport.holdFirstRequest()
        let store = makeStore(transport)
        let requested = expectation(description: "the first refresh made its first request")
        await transport.onRequest { count in if count == 1 { requested.fulfill() } }
        let first = Task { await store.refreshIfDue() }
        await fulfillment(of: [requested], timeout: 5)
        await store.refreshIfDue()              // while the first is still waiting on its request
        await transport.release()
        await first.value
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "2 requests, not 4")
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile)
    }

    // MARK: - Failures keep the last good copy

    func test_aFailedFetch_keepsTheLastGoodCopy_elseTheSnapshot() async {
        typealias Answer = FakeAnnouncementTransport.Answer
        let failures: [(why: String, whatsNew: Answer, news: Answer)] = [
            ("offline", .failure(URLError(.notConnectedToInternet)), .failure(URLError(.notConnectedToInternet))),
            ("404 with an HTML body", .status(404, Self.notFoundPage), .status(404, Self.notFoundPage)),
            ("500 with a valid body", .status(500, Self.serverWhatsNew), .status(500, Self.serverNews)),
            ("203 with a valid body: only 200 is accepted", .status(203, Self.serverWhatsNew), .status(203, Self.serverNews)),
            ("200 that is not JSON", .status(200, Self.notFoundPage), .status(200, Self.notFoundPage)),
            ("200 with the wrong schema or version", .status(200, Data(#"{"schema":2,"locale":"en","releases":[]}"#.utf8)),
             .status(200, Data(#"{"version":"https://jsonfeed.org/version/1","items":[]}"#.utf8))),
            ("200 with the other file's shape", .status(200, Self.serverNews), .status(200, Self.serverWhatsNew)),
        ]
        for failure in failures {
            // No good copy yet: the snapshot, and no news.
            try? FileManager.default.removeItem(at: cacheDirectory)
            now = Self.start
            let failing = FakeAnnouncementTransport()
            await failing.answer("whats-new.json", failure.whatsNew)
            await failing.answer("news.json", failure.news)
            let fresh = makeStore(failing)
            await fresh.refreshIfDue()
            XCTAssertEqual(fresh.whatsNew, snapshotFile, "\(failure.why): no good copy yet, so the snapshot")
            XCTAssertNil(fresh.news, "\(failure.why): no good copy of news yet")

            // A good copy from an earlier day survives the failure.
            try? FileManager.default.removeItem(at: cacheDirectory)
            let good = await answeringBoth()
            await makeStore(good).refreshIfDue()
            now = Self.start.addingTimeInterval(25 * 3600)
            let store = makeStore(failing)
            await store.refreshIfDue()
            let attempted = await failing.requests.count
            XCTAssertEqual(attempted, 4, "\(failure.why): both files were due and attempted")
            XCTAssertEqual(store.whatsNew, serverWhatsNewFile, "\(failure.why): the last good What's New")
            XCTAssertEqual(store.news, serverNewsFeed, "\(failure.why): the last good news")
        }
    }

    // MARK: - Redirects

    /// The production session refuses every redirect: its delegate completes each with nil, so the 3xx itself is the answer, which is
    /// not a 200 and so a failure like any other.
    func test_theProductionSession_refusesEveryRedirect() throws {
        let transport = URLSessionAnnouncementTransport()
        XCTAssertTrue(transport.session.delegate is AnnouncementRedirectRefusal, "the production session has the refusing delegate")
        let delegate = AnnouncementRedirectRefusal()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let from = try XCTUnwrap(URL(string: "https://yourpods.app/news.json"))
        let targets = ["https://evil.example/news.json", "http://yourpods.app/news.json", "https://yourpods.app/de-de/news.json"]
        for target in targets {
            let to = try XCTUnwrap(URL(string: target))
            let response = try XCTUnwrap(HTTPURLResponse(url: from, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target]))
            var followed: URLRequest? = URLRequest(url: from)
            delegate.urlSession(session, task: session.dataTask(with: from), willPerformHTTPRedirection: response,
                                newRequest: URLRequest(url: to)) { followed = $0 }
            XCTAssertNil(followed, "a redirect to \(target) is refused")
        }
    }

    /// The 256 KB cap stops the download itself, through the production session (a `URLProtocol` stands in for yourpods.app inside
    /// it): an answer that declares a larger `Content-Length` is refused as soon as its headers arrive, and one with no length is
    /// cancelled once the cap is passed. Neither exchange ever ends on its own, so a reader that waited for the whole body would
    /// sit there until the session timed out. Both are failures, so the files back off.
    func test_theBodyCap_stopsTheDownload_throughTheProductionSession() async throws {
        let stopped = expectation(description: "both downloads are stopped")
        stopped.expectedFulfillmentCount = 2
        stopped.assertForOverFulfill = false
        AnnouncementStubProtocol.reset(["whats-new.json": .declaresOversizedLength,
                                        "news.json": .sendsWithoutLengthThenStalls(bytes: AnnouncementStore.maximumBodyBytes + 64 * 1024)],
                                       onStop: { _ in stopped.fulfill() })
        defer { AnnouncementStubProtocol.reset([:]) }
        let transport = URLSessionAnnouncementTransport(configuration: AnnouncementStubProtocol.configuration())
        defer { transport.session.invalidateAndCancel() }
        let store = makeStore(transport)
        let ended = expectation(description: "the refresh ends without waiting for either exchange to finish")
        let refresh = Task {
            await store.refreshIfDue()
            ended.fulfill()
        }
        await fulfillment(of: [ended, stopped], timeout: 10)
        transport.session.invalidateAndCancel()         // lets a reader that is still waiting end, so the test can
        await refresh.value
        XCTAssertEqual(store.whatsNew, snapshotFile, "the oversized What's New is not served")
        XCTAssertNil(store.news, "nor the oversized news")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent("en/news.json").path), "nor cached")
        XCTAssertEqual(AnnouncementStubProtocol.loaded.map(\.lastPathComponent), ["whats-new.json", "news.json"])
        now = now.addingTimeInterval(60)
        await store.refreshIfDue()
        XCTAssertEqual(AnnouncementStubProtocol.loaded.count, 2, "both were failures: they back off")
    }

    /// The production session's async path really refuses a redirect: each file answers 302 to its own path with a query, and the
    /// address it points to answers a valid 200 that `AnnouncementRequests.isAnswer` would accept. Control: a session without the
    /// refusing delegate follows the redirect and the answer is served. The production session never asks for the address, serves
    /// nothing, and backs off.
    func test_theProductionSession_refusesARedirect_onItsAsyncPath() async throws {
        let behaviours: [String: AnnouncementStubProtocol.Behaviour] = ["whats-new.json": .redirectsToItself(body: Self.serverWhatsNew),
                                                                        "news.json": .redirectsToItself(body: Self.serverNews)]
        defer { AnnouncementStubProtocol.reset([:]) }

        AnnouncementStubProtocol.reset(behaviours)
        let following = URLSession(configuration: AnnouncementStubProtocol.configuration())
        defer { following.invalidateAndCancel() }
        let control = makeStore(RedirectFollowingAnnouncementTransport(session: following))
        await control.refreshIfDue()
        XCTAssertEqual(control.news, serverNewsFeed, "control: a session that follows the redirect serves its answer")
        XCTAssertTrue(AnnouncementStubProtocol.loaded.contains { $0.query == "followed=1" }, "control: the redirect was followed")

        try? FileManager.default.removeItem(at: cacheDirectory)
        AnnouncementStubProtocol.reset(behaviours)
        let transport = URLSessionAnnouncementTransport(configuration: AnnouncementStubProtocol.configuration())
        defer { transport.session.invalidateAndCancel() }
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(AnnouncementStubProtocol.loaded.map(\.absoluteString),
                       ["https://yourpods.app/whats-new.json", "https://yourpods.app/news.json"], "the redirect target is never asked for")
        XCTAssertNil(store.news, "nothing is served")
        XCTAssertEqual(store.whatsNew, snapshotFile)
        now = now.addingTimeInterval(60)
        await store.refreshIfDue()
        XCTAssertEqual(AnnouncementStubProtocol.loaded.count, 2, "a refused redirect is a failure: it backs off")
    }

    /// An answer whose final URL is not the file asked for (another host, http, another path) is a failure, whatever the session did.
    func test_anAnswerFromAnotherAddress_isAFailure() async throws {
        let others = ["https://evil.example/news.json", "http://yourpods.app/news.json", "https://yourpods.app/de-de/news.json",
                      "https://cdn.yourpods.app/news.json", "https://yourpods.app:8443/news.json"]
        for other in others {
            try? FileManager.default.removeItem(at: cacheDirectory)
            now = Self.start
            let transport = FakeAnnouncementTransport()
            await transport.answer("whats-new.json", .status(200, Self.serverWhatsNew))
            await transport.answer("news.json", .answeredFrom(try XCTUnwrap(URL(string: other)), Self.serverNews))
            let store = makeStore(transport)
            await store.refreshIfDue()
            XCTAssertNil(store.news, "\(other): not served")
            XCTAssertEqual(store.whatsNew, serverWhatsNewFile, "\(other): control, the file from the right address is served")
            now = Self.start.addingTimeInterval(60)
            await store.refreshIfDue()
            let count = await transport.requests.count
            XCTAssertEqual(count, 2, "\(other): a failure, so it backs off for an hour")
        }
    }

    /// These files are a few kilobytes; a body over 256 KB is refused like any other bad answer, even when it would decode.
    func test_aBodyOver256KB_isAFailure_evenWhenItDecodes() async throws {
        let padding = String(repeating: "x", count: 256 * 1024)
        let big = Data((#"{"schema":1,"locale":"en","padding":""# + padding + #"","releases":[{"version":"26.11.0","#
            + #""url":"https://yourpods.app/whats-new/#v26-11-0","highlights":[{"id":"26.11.0-x","icon":"*","title":"T","#
            + #""description":"D","platforms":["ios","mac"]}]}]}"#).utf8)
        XCTAssertNotNil(WhatsNewFile.decode(big), "control: the body is a usable file")
        XCTAssertGreaterThan(big.count, AnnouncementStore.maximumBodyBytes)
        XCTAssertEqual(AnnouncementStore.maximumBodyBytes, 256 * 1024)
        let transport = FakeAnnouncementTransport()
        await transport.answer("whats-new.json", .status(200, big))
        await transport.answer("news.json", .status(200, Self.serverNews))
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.whatsNew, snapshotFile, "the oversized copy is not served")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent("en/whats-new.json").path),
                       "nor cached")
        XCTAssertEqual(store.news, serverNewsFeed, "control: the other file is unaffected")
    }

    /// A body is decoded once, off the main actor (`AnnouncementStore.decode(_:as:)`, `@concurrent`): the fetch and the cached
    /// read both go through it, and the answer is never decoded a second time to publish it. The snapshot is decoded once, at load.
    func test_bodiesAreDecodedOnce_offTheMainActor() throws {
        let source = String(SourceScanning.masked(try String(contentsOf: SourceScanning.repoRoot()
            .appendingPathComponent("YourPods/YourPods/State/AnnouncementStore.swift"), encoding: .utf8)))
        let compact = source.filter { !$0.isWhitespace }
        XCTAssertTrue(compact.contains("@concurrentnonisolatedstaticfuncdecode(_data:Data,asfile:AnnouncementFile)async->DecodedAnnouncement?"),
                      "one decoder, off the main actor")
        XCTAssertEqual(source.components(separatedBy: "WhatsNewFile.decode(").count - 1, 1, "What's New is decoded only in decode(_:as:)")
        XCTAssertEqual(source.components(separatedBy: "NewsFeed.decode(").count - 1, 1, "News is decoded only in decode(_:as:)")
        XCTAssertEqual(source.components(separatedBy: ".flatMap(WhatsNewFile.decode)").count - 1, 1,
                       "and the snapshot, once, where it is loaded")
    }

    func test_aFailure_backsOff_beforeTryingAgain() async {
        let transport = FakeAnnouncementTransport()
        await transport.answer("whats-new.json", .failure(URLError(.timedOut)))
        await transport.answer("news.json", .failure(URLError(.timedOut)))
        let store = makeStore(transport)
        await store.refreshIfDue()
        let rows: [(after: TimeInterval, total: Int)] = [(60, 2), (3599, 2), (3600, 4), (3660, 4), (7200, 6)]
        for row in rows {
            now = Self.start.addingTimeInterval(row.after)
            await store.refreshIfDue()
            let count = await transport.requests.count
            XCTAssertEqual(count, row.total, "after \(row.after)s")
        }
        XCTAssertEqual(AnnouncementStore.failureBackoff, 3600)
    }

    /// Each file keeps its own clock: one failing does not refetch the other, which waits its 24 hours.
    func test_oneFileFailing_retriesOnlyThatFile() async {
        let transport = FakeAnnouncementTransport()
        await transport.answer("whats-new.json", .status(200, Self.serverWhatsNew))
        await transport.answer("news.json", .status(404, Self.notFoundPage))
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile)
        XCTAssertNil(store.news)

        await transport.answer("news.json", .status(200, Self.serverNews))
        now = Self.start.addingTimeInterval(3600)
        await store.refreshIfDue()
        let paths = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(paths, ["whats-new.json", "news.json", "news.json"])
        XCTAssertEqual(store.news, serverNewsFeed)
    }

    // MARK: - Foreground and background

    /// Active, inactive, active (Control Center, a banner) asks twice while one refresh runs: the store holds that one refresh, so
    /// going to the background cancels the request actually in flight, and its answer is neither published nor stamped.
    func test_aSecondActive_keepsTheRunningRefresh_andBackgroundCancelsIt() async throws {
        let transport = await answeringBoth()
        await transport.holdFirstRequest()
        let store = makeStore(transport)
        let requested = expectation(description: "the first request is in flight")
        await transport.onRequest { count in if count == 1 { requested.fulfill() } }
        let first = try XCTUnwrap(store.appBecameActive(), "the first active starts a refresh")
        await fulfillment(of: [requested], timeout: 5)
        let second = try XCTUnwrap(store.appBecameActive(), "a second active hands back the running refresh")
        XCTAssertTrue(first == second, "one refresh, not two")
        store.appWentToBackground()
        await transport.release()
        await first.value
        XCTAssertNil(store.news, "the answer that arrived after the cancel is not published")
        XCTAssertEqual(store.whatsNew, snapshotFile)
        now = now.addingTimeInterval(60)
        let next = try XCTUnwrap(store.appBecameActive(), "back in the foreground: a new refresh")
        XCTAssertFalse(next == first)
        await next.value
        let paths = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(paths, ["whats-new.json", "whats-new.json", "news.json"], "nothing was stamped, so both are due again")
    }

    /// Two backgrounds with no `.active` between (a scene goes inactive, background, then background again) keep the refresh the
    /// first one cancelled, so the next foreground still waits for it to wind down and then refreshes, rather than losing its
    /// refresh to the one-at-a-time rule.
    func test_aSecondBackground_keepsTheCancelledRefresh_soTheNextForegroundStillRefreshes() async throws {
        let transport = await answeringBoth()
        await transport.holdFirstRequest()
        let store = makeStore(transport)
        let requested = expectation(description: "the first request is in flight")
        await transport.onRequest { count in if count == 1 { requested.fulfill() } }
        let first = try XCTUnwrap(store.appBecameActive())
        await fulfillment(of: [requested], timeout: 5)
        store.appWentToBackground()
        store.appWentToBackground()
        now = now.addingTimeInterval(60)
        let next = try XCTUnwrap(store.appBecameActive(), "back in the foreground: a new refresh")
        for _ in 0..<5 { await Task.yield() }       // the new refresh gets its turn while the cancelled one still waits
        await transport.release()
        await first.value
        await next.value
        let paths = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(paths, ["whats-new.json", "whats-new.json", "news.json"], "the next foreground refreshed both files")
        XCTAssertEqual(store.news, serverNewsFeed)
    }

    /// Turning News from YourPods off cancels the refresh in flight (not only drops its answer), and the next foreground with the
    /// switch on again refreshes.
    func test_turningNewsOff_cancelsTheRefreshInFlight() async throws {
        let transport = await answeringBoth()
        await transport.holdFirstRequest()
        let store = makeStore(transport)
        let requested = expectation(description: "the first request is in flight")
        await transport.onRequest { count in if count == 1 { requested.fulfill() } }
        let refresh = try XCTUnwrap(store.appBecameActive())
        await fulfillment(of: [requested], timeout: 5)
        gate = Self.noAccountNoOptIn
        store.newsFromYourPodsTurnedOff()
        XCTAssertTrue(refresh.isCancelled, "the refresh in flight is cancelled")
        await transport.release()
        await refresh.value
        XCTAssertNil(store.news)

        gate = Self.optedIn
        now = now.addingTimeInterval(60)
        let next = try XCTUnwrap(store.appBecameActive())
        XCTAssertFalse(next == refresh, "a new refresh, not the cancelled one")
        await next.value
        let paths = await transport.requests.map { $0.url?.lastPathComponent ?? "?" }
        XCTAssertEqual(paths, ["whats-new.json", "whats-new.json", "news.json"], "on again: nothing was stamped, both are fetched")
    }

    func test_cancellation_keepsTheCopy_andDoesNotBackOff() async {
        let transport = FakeAnnouncementTransport()
        await transport.answer("whats-new.json", .cancelled)
        await transport.answer("news.json", .cancelled)
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.whatsNew, snapshotFile)
        let first = await transport.requests.count
        XCTAssertEqual(first, 1, "a cancelled refresh stops: the second file is not requested")

        await transport.answer("whats-new.json", .status(200, Self.serverWhatsNew))
        await transport.answer("news.json", .status(200, Self.serverNews))
        now = Self.start.addingTimeInterval(60)
        await store.refreshIfDue()
        let second = await transport.requests.count
        XCTAssertEqual(second, 3, "a cancellation is not a failure: the next refresh tries at once")
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile)
    }

    func test_aCancelledTask_makesNoRequest() async {
        let transport = await answeringBoth()
        let store = makeStore(transport)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await store.refreshIfDue()
        }
        await task.value
        let count = await transport.requests.count
        XCTAssertEqual(count, 0)
    }

    // MARK: - The disk cache

    func test_theLastGoodBytes_areCachedOnDisk_andServedAfterARelaunch() async throws {
        await makeStore(await answeringBoth()).refreshIfDue()

        let files = try FileManager.default.contentsOfDirectory(at: cacheDirectory.appendingPathComponent("en"),
                                                                includingPropertiesForKeys: nil).map(\.lastPathComponent).sorted()
        XCTAssertTrue(files.contains("whats-new.json") && files.contains("news.json"), "cached files: \(files)")
        XCTAssertEqual(try Data(contentsOf: cacheDirectory.appendingPathComponent("en/whats-new.json")), Self.serverWhatsNew)

        // Relaunch within the day: served from disk with no request.
        let quiet = FakeAnnouncementTransport()
        let relaunched = makeStore(quiet)
        await relaunched.refreshIfDue()
        let count = await quiet.requests.count
        XCTAssertEqual(count, 0)
        XCTAssertEqual(relaunched.whatsNew, serverWhatsNewFile)
        XCTAssertEqual(relaunched.news, serverNewsFeed)
    }

    /// The clocks and the last good copies are kept in memory as well, so a disk that refuses writes neither refetches on every
    /// foreground nor drops the fetched copy back to the snapshot.
    func test_aCacheThatCannotBeWritten_stillHoldsTheClocksAndTheCopyInMemory() async throws {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let blocker = cacheDirectory.appendingPathComponent("blocker")
        try Data("a file, not a folder".utf8).write(to: blocker)
        let unwritable = blocker.appendingPathComponent("Announcements")
        let transport = await answeringBoth()
        let snapshot = snapshotData
        let store = AnnouncementStore(gateInputs: { [unowned self] in self.gate }, languageCode: { "en" }, transport: transport,
                                      cache: AnnouncementCache(directory: unwritable, stateDirectory: unwritable),
                                      snapshot: { _ in snapshot }, now: { [unowned self] in self.now }, appVersion: appVersion)
        await store.refreshIfDue()
        now = now.addingTimeInterval(60)
        await store.refreshIfDue()
        let count = await transport.requests.count
        XCTAssertEqual(count, 2, "2 requests, not 4: the clocks held in memory")
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile, "the fetched copy held in memory, not the snapshot")
        XCTAssertEqual(store.news, serverNewsFeed)
    }

    /// The clocks live apart from the cached bytes (Application Support in the app), so a purge of the cache folder does not make
    /// the next foreground fetch again.
    func test_purgingTheCachedBytes_doesNotResetTheClocks() async throws {
        let stateDirectory = cacheDirectory.appendingPathComponent("state")
        let bytesDirectory = cacheDirectory.appendingPathComponent("bytes")
        let snapshot = snapshotData
        func store(_ transport: FakeAnnouncementTransport) -> AnnouncementStore {
            AnnouncementStore(gateInputs: { [unowned self] in self.gate }, languageCode: { "en" }, transport: transport,
                              cache: AnnouncementCache(directory: bytesDirectory, stateDirectory: stateDirectory),
                              snapshot: { _ in snapshot }, now: { [unowned self] in self.now }, appVersion: appVersion)
        }
        await store(await answeringBoth()).refreshIfDue()
        try FileManager.default.removeItem(at: bytesDirectory)
        now = now.addingTimeInterval(60)
        let relaunched = FakeAnnouncementTransport()
        let afterPurge = store(relaunched)
        await afterPurge.refreshIfDue()
        let count = await relaunched.requests.count
        XCTAssertEqual(count, 0, "fetched a minute ago: not due, though the bytes were purged")
        XCTAssertEqual(afterPurge.whatsNew, snapshotFile)
    }

    func test_aCachedFileThatNoLongerDecodes_isNotServed() async throws {
        await makeStore(await answeringBoth()).refreshIfDue()
        try Data("garbage".utf8).write(to: cacheDirectory.appendingPathComponent("en/whats-new.json"))
        try Data("garbage".utf8).write(to: cacheDirectory.appendingPathComponent("en/news.json"))

        let relaunched = makeStore(FakeAnnouncementTransport())
        await relaunched.refreshIfDue()
        XCTAssertEqual(relaunched.whatsNew, snapshotFile, "re-validated on read: the snapshot instead")
        XCTAssertNil(relaunched.news)
    }

    /// The cache and the clocks are kept per language: after a switch the other language's copy is not served, and its fetch is due.
    func test_aLanguageSwitch_neitherServesNorWaitsOnTheOtherLanguagesCopy() async {
        let transport = await answeringBoth()
        let store = makeStore(transport)
        await store.refreshIfDue()
        XCTAssertEqual(store.whatsNew, serverWhatsNewFile)

        language = "de"
        await transport.answer("whats-new.json", .status(404, Self.notFoundPage))
        await transport.answer("news.json", .status(404, Self.notFoundPage))
        now = Self.start.addingTimeInterval(60)
        await store.refreshIfDue()
        let urls = await transport.requests.map { $0.url?.absoluteString ?? "?" }
        XCTAssertEqual(Array(urls.suffix(2)), ["https://yourpods.app/de-de/whats-new.json", "https://yourpods.app/de-de/news.json"])
        XCTAssertEqual(store.whatsNew, snapshotFile, "the English copy is not served in German")
        XCTAssertNil(store.news)
    }
}

/// yourpods.app inside a real `URLSession`, registered through the configuration's `protocolClasses`, so a test drives the
/// production transport and its delegate rather than a fake. Answers by file name; records what was loaded and what was stopped.
final class AnnouncementStubProtocol: URLProtocol {
    enum Behaviour: Sendable {
        /// HTTP 200 declaring a `Content-Length` of 10 MB, then nothing more: the exchange never ends on its own.
        case declaresOversizedLength
        /// HTTP 200 with no `Content-Length` and `bytes` of body, then nothing more: the exchange never ends on its own.
        case sendsWithoutLengthThenStalls(bytes: Int)
        /// A 302 to the same path with `?followed=1`, which answers HTTP 200 with `body`. A followed redirect lands on the file's
        /// own path, so `AnnouncementRequests.isAnswer` would accept it: only refusing the redirect keeps it out.
        case redirectsToItself(body: Data)
    }

    private struct State {
        var behaviours: [String: Behaviour] = [:]
        var loaded: [URL] = []
        var onStop: (@Sendable (String) -> Void)?
    }

    private static let state = Mutex(State())

    static func reset(_ behaviours: [String: Behaviour], onStop: (@Sendable (String) -> Void)? = nil) {
        state.withLock { $0 = State(behaviours: behaviours, loaded: [], onStop: onStop) }
    }

    /// Every URL loaded, in order, the followed address of a redirect included.
    static var loaded: [URL] { state.withLock { $0.loaded } }

    /// The production session's configuration, answered by this stub.
    static func configuration() -> URLSessionConfiguration {
        let configuration = AnnouncementRequests.sessionConfiguration()
        configuration.protocolClasses = [AnnouncementStubProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let behaviour = Self.state.withLock { state -> Behaviour? in
            state.loaded.append(url)
            return state.behaviours[url.lastPathComponent]
        }
        func respond(_ status: Int, _ headers: [String: String] = [:], to answered: URL? = nil) -> HTTPURLResponse? {
            let response = HTTPURLResponse(url: answered ?? url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            if let response { client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            return response
        }
        switch behaviour {
        case .declaresOversizedLength:
            _ = respond(200, ["Content-Length": "\(10 * 1024 * 1024)", "Content-Type": "application/json"])
        case .sendsWithoutLengthThenStalls(let count):
            _ = respond(200, ["Content-Type": "application/json"])
            client.urlProtocol(self, didLoad: Data(repeating: 0x20, count: count))
        case .redirectsToItself(let body):
            if url.query == nil {
                guard let target = URL(string: url.absoluteString + "?followed=1"),
                      let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                                     headerFields: ["Location": target.absoluteString]) else { return }
                client.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
                client.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
                client.urlProtocolDidFinishLoading(self)
            } else {
                _ = respond(200, ["Content-Type": "application/json"])
                client.urlProtocol(self, didLoad: body)
                client.urlProtocolDidFinishLoading(self)
            }
        case nil:
            _ = respond(404)
            client.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        let name = request.url?.lastPathComponent ?? "?"
        Self.state.withLock { $0.onStop }?(name)
    }
}

/// A transport on a session with no delegate, so it follows redirects: the control for the production session's refusal.
struct RedirectFollowingAnnouncementTransport: AnnouncementTransport {
    let session: URLSession

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

/// The Firebase UID a test's `SettingsManager` reads, settable from the test.
final class FirebaseUIDBox: Sendable {
    private let uid: Mutex<String?>
    init(_ uid: String?) { self.uid = Mutex(uid) }
    var value: String? {
        get { uid.withLock { $0 } }
        set { uid.withLock { $0 = newValue } }
    }
}

/// The gate's inputs, settable from a `@Sendable` test seam (a main-actor class is Sendable).
@MainActor final class GateSwitch {
    var inputs: AnnouncementGateInputs
    /// `closeIfAsked(to:)` closes the gate once, on the next call, when this is set.
    var closesOnNextWrite = false
    init(_ inputs: AnnouncementGateInputs) { self.inputs = inputs }

    func closeIfAsked(to closed: AnnouncementGateInputs) {
        guard closesOnNextWrite else { return }
        closesOnNextWrite = false
        inputs = closed
    }
}

/// A transport that records every request and answers by file name, without a network.
actor FakeAnnouncementTransport: AnnouncementTransport {
    enum Answer: Sendable {
        case status(Int, Data)
        /// A 200 whose final URL is not the one asked for, as after a followed redirect.
        case answeredFrom(URL, Data)
        case failure(URLError)
        case cancelled
    }

    private(set) var requests: [URLRequest] = []
    private var answers: [String: Answer] = [:]
    /// The 1-based number of the request that waits until `release()`.
    private var heldRequestNumber: Int?
    private var held: [CheckedContinuation<Void, Never>] = []
    private var requestObserver: (@Sendable (Int) -> Void)?

    func answer(_ fileName: String, _ answer: Answer) { answers[fileName] = answer }

    /// The first request waits until `release()`.
    func holdFirstRequest() { heldRequestNumber = 1 }

    /// The request with this 1-based number waits until `release()`.
    func holdRequest(number: Int) { heldRequestNumber = number }

    /// The next request waits until `release()`.
    func holdNextRequest() { heldRequestNumber = requests.count + 1 }

    func release() {
        held.forEach { $0.resume() }
        held = []
    }

    /// Called with the running count after each request is recorded.
    func onRequest(_ observer: @escaping @Sendable (Int) -> Void) { requestObserver = observer }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        requestObserver?(requests.count)
        if requests.count == heldRequestNumber {
            await withCheckedContinuation { held.append($0) }
        }
        guard let url = request.url else { throw URLError(.badURL) }
        switch answers[url.lastPathComponent] ?? .status(404, Data()) {
        case .status(let code, let body):
            guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (body, response)
        case .answeredFrom(let finalURL, let body):
            guard let response = HTTPURLResponse(url: finalURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil) else {
                throw URLError(.badServerResponse)
            }
            return (body, response)
        case .failure(let error):
            throw error
        case .cancelled:
            throw CancellationError()
        }
    }
}
