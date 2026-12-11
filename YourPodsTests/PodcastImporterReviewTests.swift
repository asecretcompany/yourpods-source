// YourPodsTests/PodcastImporterReviewTests.swift
import XCTest
@testable import YourPods

/// The import's review: checking, de-duplication, Apple rows, held input, selection and the memory bound.
@MainActor
final class PodcastImporterReviewTests: XCTestCase {

    private var library: FakeImportLibrary!
    private var fetcher: GatedImportFetcher!
    private var announcements: [ImportAnnouncement] = []

    override func setUp() async throws {
        try await super.setUp()
        library = FakeImportLibrary()
        announcements = []
    }

    override func tearDown() async throws {
        library = nil
        fetcher = nil
        try await super.tearDown()
    }

    private func makeImporter(_ answers: [String: GatedImportFetcher.Answer], gated: Set<String> = [],
                              apple: [Int: AppleShowResolution] = [:],
                              resolver: (any AppleShowResolving)? = nil) -> PodcastImporter {
        fetcher = GatedImportFetcher(answers: answers, gated: gated)
        return PodcastImporter(library: library, fetcher: fetcher, resolver: resolver ?? FakeAppleResolver(answers: apple),
                               announce: { [weak self] in self?.announcements.append($0) })
    }

    /// Answers with no entry at all, as `AppleShowResolver` does for an ID it dropped (non-positive IDs).
    private struct SilentAppleResolver: AppleShowResolving {
        func resolve(_ ids: [Int]) async -> [Int: AppleShowResolution] { [:] }
    }

    private func writeTempFile(_ contents: String, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Data(contents.utf8).write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return file
    }

    private func url(_ name: String) -> String { "https://\(name).example.com/feed" }

    private func candidate(_ name: String, folder: String? = nil) -> ImportCandidate {
        ImportCandidate(feedURL: url(name), title: name, folder: folder, origin: .file(name: "subs.opml"))
    }

    private func statuses(_ importer: PodcastImporter) -> [String: ImportRowStatus] {
        Dictionary(uniqueKeysWithValues: (importer.review?.rows ?? []).map { ($0.candidate.title ?? "?", $0.status) })
    }

    func test_begin_checksEveryRow_andSectionsFollowTheFileWithUnfiledLast() async throws {
        let importer = makeImporter([
            url("a"): importFeed("Alpha", url: url("a"), author: "Ann"), url("b"): importFeed("Bravo", url: url("b")),
            url("c"): importFeed("Charlie", url: url("c")), url("d"): importFeed("Delta", url: url("d")),
        ])
        importer.begin([candidate("b", folder: "News"), candidate("a"), candidate("c", folder: "News"), candidate("d", folder: "Tech")])
        await importer.waitForChecks()

        let review = try XCTUnwrap(importer.review)
        XCTAssertEqual(review.sections().map(\.folder), ["News", "Tech", nil])
        XCTAssertEqual(review.sections()[0].rows.map(\.candidate.title), ["Bravo", "Charlie"], "the feed's own title replaces the file's")
        XCTAssertEqual(review.sections()[2].rows.first?.candidate.publisher, "Ann")
        XCTAssertEqual(review.totalCount, 4)
        XCTAssertEqual(review.checkedCount, 4)
        XCTAssertFalse(review.isChecking)
        XCTAssertEqual(review.selectedCount, 4)
        XCTAssertEqual(announcements, [.checkingFinished(ready: 4, cantAdd: 0)], "one announcement, not one per feed")
    }

    func test_inLibrary_byAddress_byNewFeedURL_andByPodcastGuid() async {
        library.feedURLs = [url("a"), url("moved")]
        library.guids = ["guid-c"]
        let importer = makeImporter([
            url("b"): importFeed("b", url: url("b"), newFeedUrl: url("moved")),
            url("c"): importFeed("c", url: url("c"), guid: "guid-c"),
            url("d"): importFeed("d", url: url("d")),
        ])
        importer.begin([candidate("a"), candidate("b"), candidate("c"), candidate("d")])
        await importer.waitForChecks()

        XCTAssertEqual(statuses(importer), ["a": .inLibrary, "b": .inLibrary, "c": .inLibrary, "d": .ready])
        let fetchedA = await fetcher.fetchCount(url("a"))
        XCTAssertEqual(fetchedA, 0, "a show already in the library isn't fetched")
        XCTAssertEqual(importer.review?.selectedCount, 1)
    }

    /// The later of two rows that turn out to be the same show is removed, whichever check finishes first.
    func test_aLaterDuplicate_isRemoved_whicheverFinishesFirst() async {
        let importer = makeImporter([
            url("x"): importFeed("x", url: url("x"), guid: "same"),
            url("y"): importFeed("y", url: url("y"), guid: "same"),
        ], gated: [url("x")])
        importer.begin([candidate("x"), candidate("y")])
        await importWaitUntil("y checked") { importer.review?.rows.contains { $0.candidate.title == "y" && $0.status == .ready } == true }
        await fetcher.release(url("x"))
        await importer.waitForChecks()

        XCTAssertEqual(importer.review?.rows.map(\.candidate.title), ["x"])
    }

    func test_aSecondBegin_mergesIntoTheOpenReview_withoutDuplicates() async {
        let importer = makeImporter([url("a"): importFeed("a", url: url("a")), url("b"): importFeed("b", url: url("b")),
                                     url("c"): importFeed("c", url: url("c"))])
        importer.begin([candidate("a"), candidate("b")])
        importer.begin([candidate("b"), candidate("c")])
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.map(\.candidate.title), ["a", "b", "c"])
    }

    func test_inputBeforeAProfile_isHeld_andOpensWhenOneExists() async {
        library.activeProfileId = nil
        let importer = makeImporter([url("a"): importFeed("a", url: url("a"))])
        importer.begin([candidate("a")])
        XCTAssertNil(importer.review)
        XCTAssertTrue(importer.hasHeldInput)

        library.activeProfileId = "profile-1"
        importer.profileDidChange()
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.map(\.status), [.ready])
        XCTAssertFalse(importer.hasHeldInput)
    }

    func test_appleRows_takeApplesAnswer() async {
        let show = { (id: Int, feed: String?) in
            AppleShow(id: id, feedUrl: feed, collectionName: "Apple \(id)", artistName: "Maker", artworkUrl600: "https://img/\(id).jpg")
        }
        let importer = makeImporter([url("one"): importFeed("One", url: url("one"))], apple: [
            1: .found(show(1, url("one"))), 2: .notFound(show(2, nil)), 3: .notFound(nil), 4: .unreachable,
        ])
        importer.begin([1, 2, 3, 4].map { ImportCandidate(appleID: $0, origin: .link) })
        await importer.waitForChecks()

        let rows = importer.review?.rows ?? []
        XCTAssertEqual(rows.map(\.status), [.ready, .failed(.notFound), .failed(.notFound), .failed(.unreachable)])
        guard rows.count == 4 else { return XCTFail("expected 4 rows, got \(rows.count)") }
        XCTAssertEqual(rows[0].candidate.feedURL, url("one"))
        XCTAssertEqual(rows[1].candidate.title, "Apple 2", "Apple's name stays, so Search can be prefilled")
        XCTAssertNil(rows[2].candidate.title, "no name to show; the view says it couldn't identify the show")
    }

    func test_failedRows_cantBeTicked() async {
        let importer = makeImporter([url("a"): importFeed("a", url: url("a"))])
        importer.begin([candidate("a"), candidate("gone"),
                        ImportCandidate(title: "https://open.spotify.com/show/x", origin: .link, problem: .unsupportedLink(.spotify))])
        await importer.waitForChecks()
        let failedIDs = importer.review?.cantAddRows.map(\.id) ?? []
        XCTAssertEqual(failedIDs.count, 2)
        for id in failedIDs { importer.toggle(id) }
        importer.selectAll()
        XCTAssertEqual(importer.review?.selectedCount, 1)
        XCTAssertTrue(importer.review?.cantAddRows.allSatisfy { !$0.isSelected } ?? false)
        XCTAssertEqual(importer.review?.sections().flatMap(\.rows).count, 1, "Can't Add rows are listed apart")
    }

    func test_selection_search_andFolderTicks() async {
        let importer = makeImporter([url("a"): importFeed("Alpha", url: url("a")), url("b"): importFeed("Bravo", url: url("b"))])
        importer.begin([candidate("a", folder: "News"), candidate("b")])
        await importer.waitForChecks()

        importer.setSearchText("alp")
        XCTAssertEqual(importer.review?.sections().flatMap(\.rows).map(\.candidate.title), ["Alpha"])
        importer.setSearchText("")
        importer.selectNone()
        XCTAssertEqual(importer.review?.selectedCount, 0)
        importer.setFolder("News", selected: true)
        XCTAssertEqual(importer.review?.rows.filter(\.isSelected).map(\.candidate.title), ["Alpha"])
    }

    /// The memory bound: parsed feeds for the first 150 ready shows only.
    func test_EDGE_151Shows_keepsOnly150ParsedFeeds() async {
        let names = (0...150).map { "s\($0)" }
        let importer = makeImporter(Dictionary(uniqueKeysWithValues: names.map { (url($0), importFeed($0, url: url($0))) }))
        importer.begin(names.map { candidate($0) })
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.filter { $0.status == .ready }.count, 151)
        XCTAssertEqual(importer.cachedFeedCount, PodcastImporter.parsedFeedLimit)
    }

    func test_credentials_areDroppedWhenTheFeedMovesToAnotherHost() async {
        let moved = "https://elsewhere.example.org/feed"
        let importer = makeImporter([url("a"): importFeed("a", url: url("a"), newFeedUrl: moved),
                                     moved: importFeed("a", url: moved)])
        var input = candidate("a")
        input.credentials = FeedCredentials(username: "u", password: "p")
        importer.begin([input])
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.first?.candidate.feedURL, moved)
        XCTAssertNil(importer.review?.rows.first?.candidate.credentials)
    }

    func test_fileProblems_openAnEmptyReviewSayingWhy() {
        let importer = makeImporter([:])
        importer.open(.problem(.notOPML), fileName: "page.html")
        XCTAssertEqual(importer.review?.fileProblem, .notOPML)
        XCTAssertEqual(importer.review?.origin, .file(name: "page.html"))
        importer.cancelReview()
        importer.openLinks("nothing useful here", origin: .link)
        XCTAssertEqual(importer.review?.fileProblem, .noPodcasts)
    }

    func test_cancelReview_dropsEverything() async {
        let importer = makeImporter([url("a"): importFeed("a", url: url("a"))])
        importer.begin([candidate("a")])
        await importer.waitForChecks()
        importer.cancelReview()
        XCTAssertNil(importer.review)
        XCTAssertEqual(importer.cachedFeedCount, 0)
    }

    // MARK: - Redirects, missing IDs and cancelled checks

    /// A password follows a show only as far as the redirect policy allows: never to another host, never down
    /// from https to http. `ImportFeedCheck` sends no header on such a move; the stored row must not keep one either.
    func test_credentials_followTheRedirectPolicy_whenTheFeedMoves() async {
        let cases: [(name: String, from: String, to: String, kept: Bool)] = [
            ("same host, https to https", "https://a.example.com/feed", "https://a.example.com/new", true),
            ("same host, http up to https", "http://a.example.com/feed", "https://a.example.com/new", true),
            ("same host, https down to http", "https://a.example.com/feed", "http://a.example.com/new", false),
            ("another host", "https://a.example.com/feed", "https://b.example.org/feed", false),
        ]
        for row in cases {
            let importer = makeImporter([row.from: importFeed("a", url: row.from, newFeedUrl: row.to),
                                         row.to: importFeed("a", url: row.to)])
            var input = ImportCandidate(feedURL: row.from, title: "a", origin: .link)
            input.credentials = FeedCredentials(username: "u", password: "p")
            importer.begin([input])
            await importer.waitForChecks()
            XCTAssertEqual(importer.review?.rows.first?.candidate.feedURL, row.to, row.name)
            XCTAssertEqual(importer.review?.rows.first?.candidate.credentials != nil, row.kept, row.name)
            importer.cancelReview()
        }
    }

    /// An ID Apple's resolver left out (a non-positive ID has no key) is a Can't Add row, never a vanished one.
    func test_anAppleID_theResolverLeftOut_becomesACantAddRow_notFound() async {
        let importer = makeImporter([:], resolver: SilentAppleResolver())
        importer.begin([0, -1, 7].map { ImportCandidate(appleID: $0, origin: .link) })
        await importer.waitForChecks()

        XCTAssertEqual(importer.review?.rows.map(\.status), [.failed(.notFound), .failed(.notFound), .failed(.notFound)])
        XCTAssertEqual(importer.review?.cantAddRows.count, 3)
        XCTAssertEqual(announcements, [.checkingFinished(ready: 0, cantAdd: 3)])
    }

    /// `ImportFeedCheck` reports a cancelled check as `.unreachable`. When the check task is cancelled
    /// while the row's job is still live, that must not be applied: the row isn't a Can't Add row.
    func test_aCheckCancelledMidFlight_isNotAppliedAsUnreachable_andNothingIsAnnounced() async {
        let importer = makeImporter([url("a"): .failure(CancellationError())], gated: [url("a")])
        importer.begin([candidate("a")])
        await importWaitUntil("a's fetch to start") { await self.fetcher.isWaiting(self.url("a")) }

        importer.checkTask?.cancel()
        await importer.waitForChecks()

        XCTAssertEqual(statuses(importer), ["a": .checking], "a cancelled check says nothing about the show")
        XCTAssertTrue(importer.review?.cantAddRows.isEmpty ?? false)
        XCTAssertTrue(announcements.isEmpty, "a cancelled check announces nothing")
    }

    /// A profile change mid-check drops the old review and applies nothing from the cancelled check. That
    /// check, winding down, leaves the next import's check task and its one announcement alone.
    func test_aProfileChangeMidCheck_dropsTheReview_andTheCancelledCheckLeavesTheNextOneAlone() async {
        let importer = makeImporter([url("a"): .failure(CancellationError()), url("z"): importFeed("z", url: url("z"))],
                                    gated: [url("a"), url("z")])
        importer.begin([candidate("a")])
        await importWaitUntil("a's fetch to start") { await self.fetcher.isWaiting(self.url("a")) }
        let cancelled = importer.checkTask

        library.activeProfileId = "profile-2"
        importer.profileDidChange()
        XCTAssertNil(importer.review)
        importer.begin([candidate("z")])
        await importWaitUntil("z's fetch to start") { await self.fetcher.isWaiting(self.url("z")) }
        let next = importer.checkTask
        XCTAssertNotNil(next)
        XCTAssertNotEqual(next, cancelled)

        await cancelled?.value    // the old check winds down while the new one is mid-flight
        XCTAssertEqual(importer.checkTask, next, "the cancelled check doesn't clear the new check task")
        XCTAssertEqual(statuses(importer), ["z": .checking], "nothing from the cancelled check reaches the new review")
        XCTAssertTrue(announcements.isEmpty)

        await fetcher.release(url("z"))
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.map(\.status), [.ready])
        XCTAssertEqual(announcements, [.checkingFinished(ready: 1, cantAdd: 0)])
    }

    // MARK: - Files

    func test_openFile_readsTheFile_thenOpensItsReview() async throws {
        let file = try writeTempFile(#"""
        <?xml version="1.0"?><opml version="2.0"><body><outline text="News">
        <outline type="rss" text="a" xmlUrl="\#(url("a"))"/></outline></body></opml>
        """#, name: "subs.opml")
        let importer = makeImporter([url("a"): importFeed("a", url: url("a"))])
        await importer.openFile(at: file)
        await importer.waitForChecks()

        XCTAssertEqual(importer.review?.origin, .file(name: "subs.opml"))
        XCTAssertEqual(importer.review?.rows.map(\.status), [.ready])
        XCTAssertEqual(importer.review?.rows.first?.candidate.folder, "News")
    }

    func test_openFile_aFileThatIsNotOPML_opensAnEmptyReviewSayingWhy() async throws {
        let file = try writeTempFile("<!doctype html><html></html>", name: "page.html")
        let importer = makeImporter([:])
        await importer.openFile(at: file)
        XCTAssertEqual(importer.review?.fileProblem, .notOPML)
        XCTAssertEqual(importer.review?.origin, .file(name: "page.html"))
    }

    // MARK: - Parsed-feed byte budget (audit 09.18)

    func test_parsedFeedCache_stopsAtTheByteBudget_andStillReviewsEveryShow() async {
        let names = ["a", "b", "c"]
        let notes = String(repeating: "x", count: 6_000)
        fetcher = GatedImportFetcher(answers: Dictionary(uniqueKeysWithValues: names.map { name in
            (url(name), GatedImportFetcher.Answer.feed(ParsedPodcast(title: name),
                [ParsedEpisode(guid: name + "#1", title: "Episode", description: notes, audioUrl: url(name) + "/1.mp3")]))
        }))
        let importer = PodcastImporter(library: library, fetcher: fetcher, resolver: FakeAppleResolver(answers: [:]),
                                       parsedFeedByteBudget: 10_000)
        importer.begin(names.map { candidate($0) })
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.filter { $0.status == .ready }.count, 3, "every show is still reviewed")
        XCTAssertEqual(importer.cachedFeedCount, 1, "only what fits the byte budget keeps its parsed episodes")
    }
}
