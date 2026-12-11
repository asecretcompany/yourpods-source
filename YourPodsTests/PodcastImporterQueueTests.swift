// YourPodsTests/PodcastImporterQueueTests.swift
import XCTest
@testable import YourPods

/// The import's "Add", "Stop and cancel" and "One at a time" rules, and its end-of-queue sync rule.
@MainActor
final class PodcastImporterQueueTests: XCTestCase {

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

    private func makeImporter(_ answers: [String: GatedImportFetcher.Answer], gated: Set<String> = []) -> PodcastImporter {
        fetcher = GatedImportFetcher(answers: answers, gated: gated)
        return PodcastImporter(library: library, fetcher: fetcher, resolver: FakeAppleResolver(answers: [:]),
                               announce: { [weak self] in self?.announcements.append($0) })
    }

    private func url(_ name: String) -> String { "https://\(name).example.com/feed" }

    private func candidate(_ name: String, folder: String? = nil) -> ImportCandidate {
        ImportCandidate(feedURL: url(name), title: name, folder: folder, origin: .file(name: "subs.opml"))
    }

    private func answers(_ names: [String]) -> [String: GatedImportFetcher.Answer] {
        Dictionary(uniqueKeysWithValues: names.map { (url($0), importFeed($0, url: url($0))) })
    }

    private func checked(_ importer: PodcastImporter, _ candidates: [ImportCandidate]) async {
        importer.begin(candidates)
        await importer.waitForChecks()
    }

    // MARK: - Add

    func test_add_queuesTheTickedRowsInListOrder_withTheirFolders_thenSyncsOnce() async {
        let importer = makeImporter(answers(["a", "b"]))
        await checked(importer, [candidate("a", folder: "News"), candidate("b")])
        importer.add()
        XCTAssertNil(importer.review, "Add closes the review")
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("a"), url("b")])
        XCTAssertEqual(library.added.map { $0.folder }, ["News", nil])
        XCTAssertEqual(library.added.map { $0.sortOrder }, [0, 1])
        XCTAssertEqual(importer.progress, ImportProgress(added: 2, processed: 2, total: 2, isFinished: true))
        XCTAssertEqual(library.syncCount, 1)
        XCTAssertEqual(announcements.last, .queueFinished(added: 2, cantAdd: 0))
    }

    func test_untickedRows_areNotAdded_andTheirFeedsAreDropped() async throws {
        let importer = makeImporter(answers(["a", "b"]))
        await checked(importer, [candidate("a"), candidate("b")])
        importer.toggle(try XCTUnwrap(importer.review?.rows.last?.id))
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [url("a")])
        XCTAssertEqual(importer.cachedFeedCount, 0)
    }

    func test_cantAddRows_goToTheCantAddList() async {
        let importer = makeImporter(answers(["a"]))
        await checked(importer, [candidate("a"), candidate("gone")])
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(importer.attention.map(\.problem), [.notFound])
        XCTAssertEqual(importer.attention.first?.candidate.title, "gone")
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 1))
    }

    /// Continue on an all-failure review calls `add()` with nothing ticked. The failures go to Can't Add,
    /// the runner makes one empty pass and finishes the banner with them. This is a characterization test: it passes
    /// before the fix, because `add()` already did the right thing. What was missing was a way to reach it (the button).
    func test_anAddWithNothingTicked_butCantAddRows_finishesItsBannerWithThoseRows() async {
        let importer = makeImporter([:])
        await checked(importer, [candidate("gone"), candidate("gone2")])
        XCTAssertEqual(importer.review?.selectedCount, 0)
        XCTAssertEqual(importer.review?.cantAddRows.count, 2, "every row failed its check")

        importer.add()
        await importer.waitForQueue()

        XCTAssertEqual(importer.attention.count, 2)
        XCTAssertEqual(importer.progress, ImportProgress(added: 0, processed: 0, total: 0, isFinished: true))
        XCTAssertEqual(announcements.last, .queueFinished(added: 0, cantAdd: 2))
        XCTAssertEqual(library.syncCount, 0, "nothing was added, so nothing is sent")
        XCTAssertTrue(library.addedURLs.isEmpty)
    }

    func test_cancel_addsNothing_andSyncsNothing() async {
        let importer = makeImporter(answers(["a"]))
        await checked(importer, [candidate("a")])
        importer.cancelReview()
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [])
        XCTAssertEqual(library.syncCount, 0)
        XCTAssertNil(importer.progress)
    }

    func test_aShowStillCheckingAtAdd_isAddedWhenItsCheckFinishes() async {
        let importer = makeImporter(answers(["a", "b"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }
        await fetcher.release(url("b"))
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [url("a"), url("b")])
    }

    // MARK: - Stop and profile switch

    func test_stop_keepsWhatWasAdded_andSendsItsAdds() async {
        let importer = makeImporter(answers(["a", "b"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }

        importer.stop()
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [url("a")])
        XCTAssertTrue(importer.queue.isEmpty)
        XCTAssertEqual(importer.progress?.isFinished, true)
        await importWaitUntil("the sync that sends a's add") { self.library.syncCount == 1 }
        await fetcher.release(url("b"))
    }

    private func overrides(speed: Double) -> PodcastSettings {
        var settings = PodcastSettings()
        settings.playbackSpeed = speed
        return settings
    }

    private func queueFinishedCount() -> Int {
        announcements.filter { if case .queueFinished = $0 { return true } else { return false } }.count
    }

    /// Stop lets the show being added finish: it is stored and gets
    /// its settings and folder, the rest of the queue is dropped, and one sync sends the adds once that show is done.
    func test_stopDuringAnAdd_letsThatShowFinishWithItsFolderAndSettings_dropsTheRest_andSyncsOnceAfterIt() async throws {
        library.gatedAdds = [url("b")]
        let importer = makeImporter(answers(["a", "b", "c"]))
        var b = candidate("b", folder: "News")
        b.settings = overrides(speed: 1.5)
        await checked(importer, [candidate("a"), b, candidate("c")])
        importer.add()
        await importWaitUntil("b's add is in flight") { self.library.isAddWaiting(self.url("b")) }
        XCTAssertEqual(library.addedURLs, [url("a")])

        let run = importer.runTask
        importer.stop()
        XCTAssertTrue(importer.queue.isEmpty, "the rest of the queue is dropped")
        XCTAssertEqual(importer.progress?.isFinished, true)
        XCTAssertEqual(library.syncCount, 0, "nothing is sent while the show in flight is still being added")

        library.releaseAdd(url("b"))
        await run?.value

        XCTAssertEqual(library.addedURLs, [url("a"), url("b")], "b finished, and c was dropped")
        let stored = try XCTUnwrap(library.added.last)
        XCTAssertEqual(stored.folder, "News")
        XCTAssertEqual(stored.settings, b.settings)
        XCTAssertFalse(stored.wasCancelled, "a cancelled add is stored without its settings, folder and auto-hide")
        XCTAssertEqual(library.addedAtSync, [[url("a"), url("b")]], "one sync, after b was added, sends both adds")
        XCTAssertEqual(importer.progress, ImportProgress(added: 2, processed: 2, total: 3, isFinished: true),
                       "the finished show counts")
        XCTAssertEqual(queueFinishedCount(), 0, "a stopped queue is not announced as finished")
        XCTAssertNil(importer.runTask, "the runner has exited")
    }

    /// With nothing in flight, Stop is immediate: the runner is only waiting on a check, so it wakes, adds nothing
    /// more, sends what was added with one sync and leaves without an announcement.
    func test_stopWhileTheRunnerWaitsOnACheck_stopsAtOnce_addsNothingMore_andSyncsOnce() async {
        let importer = makeImporter(answers(["a", "b"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }

        importer.stop()
        await importer.waitForQueue()
        await fetcher.release(url("b"))    // b's check ends after Stop and is dropped
        await importer.waitForChecks()

        XCTAssertEqual(library.addedURLs, [url("a")], "no extra add")
        XCTAssertEqual(library.syncCount, 1)
        XCTAssertEqual(importer.progress, ImportProgress(added: 1, processed: 1, total: 2, isFinished: true))
        XCTAssertEqual(queueFinishedCount(), 0)
        XCTAssertNil(importer.runTask)
    }

    /// Nothing is running, so nothing will send the adds but Stop itself.
    func test_EDGE_stopWithNoRunner_sendsWhatWasAddedItself() async {
        let importer = makeImporter(answers(["a"]))
        await checked(importer, [candidate("a")])
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(library.syncCount, 1)

        importer.stop()
        await importWaitUntil("Stop's own sync") { self.library.syncCount == 2 }
    }

    /// Stop, then Add again before the show in flight is done: that show finishes with its folder and settings but
    /// counts on the banner it started under, the new shows get a banner of their own, and the same runner takes them.
    func test_stopThenAFreshAdd_beforeTheShowInFlightFinishes_countsOnlyTheNewShows() async throws {
        library.gatedAdds = [url("b")]
        let importer = makeImporter(answers(["a", "b", "c"]))
        var b = candidate("b", folder: "News")
        b.settings = overrides(speed: 1.5)
        await checked(importer, [candidate("a"), b])
        importer.add()
        await importWaitUntil("b's add is in flight") { self.library.isAddWaiting(self.url("b")) }
        let run = importer.runTask
        importer.stop()

        await checked(importer, [candidate("c")])
        importer.add()
        XCTAssertEqual(importer.progress, ImportProgress(added: 0, processed: 0, total: 1, isFinished: false),
                       "a new banner, not the stopped one's totals")
        XCTAssertEqual(importer.runTask, run, "the runner finishing b takes the new queue: there is no second runner")

        library.releaseAdd(url("b"))
        await run?.value
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("a"), url("b"), url("c")], "b finishes first, then the new show")
        let stored = try XCTUnwrap(library.added.first { $0.url == url("b") })
        XCTAssertEqual(stored.folder, "News")
        XCTAssertEqual(stored.settings, b.settings)
        XCTAssertFalse(stored.wasCancelled)
        XCTAssertEqual(importer.progress, ImportProgress(added: 1, processed: 1, total: 1, isFinished: true),
                       "b is not counted on the new banner")
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 0))
        XCTAssertEqual(queueFinishedCount(), 1)
        XCTAssertEqual(library.addedAtSync, [[url("a"), url("b")], [url("a"), url("b"), url("c")]],
                       "b's adds are sent as soon as it is done, then the new queue's")
        XCTAssertNil(importer.runTask)
    }

    /// Continue makes a zero-item Add reachable. Stop, then an Add with nothing ticked,
    /// starts a banner of its own (total 0) while the show in flight finishes under the old one. When the runner is done
    /// it must finish that banner: it used to return at `guard !stopped` and leave "Adding podcasts · 0 of 0" up for good.
    func test_stopThenAZeroItemAdd_finishesTheNewBanner_whenTheShowInFlightIsDone() async {
        library.gatedAdds = [url("b")]
        let importer = makeImporter(answers(["a", "b"]))
        await checked(importer, [candidate("a"), candidate("b")])
        importer.add()
        await importWaitUntil("b's add is in flight") { self.library.isAddWaiting(self.url("b")) }
        let run = importer.runTask
        importer.stop()

        await checked(importer, [candidate("gone")])    // a review in which every row failed
        importer.add()
        XCTAssertEqual(importer.progress, ImportProgress(added: 0, processed: 0, total: 0, isFinished: false),
                       "a banner of its own, while b is still being added under the stopped one")
        XCTAssertEqual(importer.runTask, run, "the runner finishing b is the only runner")

        library.releaseAdd(url("b"))
        await run?.value
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("a"), url("b")], "b finished, and is not counted on the new banner")
        XCTAssertEqual(importer.progress, ImportProgress(added: 0, processed: 0, total: 0, isFinished: true),
                       "the new banner finishes")
        XCTAssertEqual(announcements.last, .queueFinished(added: 0, cantAdd: 1))
        XCTAssertEqual(queueFinishedCount(), 1, "the stopped banner was never announced")
        XCTAssertEqual(cantAddTitles(importer), ["gone"])
        XCTAssertNil(importer.runTask)
    }

    func test_EDGE_profileSwitchMidQueue_stopsAndSkipsTheEndSync() async {
        let importer = makeImporter(answers(["a", "b"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }

        library.activeProfileId = "profile-2"
        importer.profileDidChange()
        await fetcher.release(url("b"))
        await importer.waitForQueue()
        for _ in 0..<200 { await Task.yield() }

        XCTAssertEqual(library.addedURLs, [url("a")], "nothing more is added")
        XCTAssertEqual(library.syncCount, 0, "no end sync runs for the old profile")
        XCTAssertNil(importer.progress)
        XCTAssertTrue(importer.queue.isEmpty)
    }

    /// `activeProfileId` is read live, so it flips before the view layer calls `profileDidChange()`: the runner's own
    /// compare is the guard in that window.
    func test_EDGE_profileChangesBeforeAnyNotice_theRunnerStopsAtTheNextShow() async {
        let importer = makeImporter(answers(["a", "b"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }

        library.activeProfileId = "profile-2"    // no profileDidChange()
        let run = importer.runTask
        await fetcher.release(url("b"))
        await run?.value

        XCTAssertEqual(library.addedURLs, [url("a")], "nothing more is added under the other profile")
        XCTAssertEqual(library.syncCount, 0, "no end sync runs for the old profile")
        XCTAssertFalse(announcements.contains { if case .queueFinished = $0 { return true } else { return false } })
    }

    /// A second Add while the queue is still running joins it: the totals accumulate,
    /// everything is added in order, and the end announces once.
    func test_aSecondAdd_whileTheQueueRuns_joinsIt() async {
        let importer = makeImporter(answers(["a", "b", "c"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }

        // The first batch's check is still running, so c waits its turn behind b: Add takes it while it's checking.
        importer.begin([candidate("c")])
        importer.add()
        XCTAssertEqual(importer.progress?.total, 3, "the second batch joins the running queue's total")
        XCTAssertEqual(importer.queue.count, 2)

        await fetcher.release(url("b"))
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [url("a"), url("b"), url("c")])
        XCTAssertEqual(importer.progress, ImportProgress(added: 3, processed: 3, total: 3, isFinished: true))
        XCTAssertEqual(announcements.filter { if case .queueFinished = $0 { return true } else { return false } },
                       [.queueFinished(added: 3, cantAdd: 0)], "one announcement for the whole queue")
        XCTAssertEqual(library.syncCount, 1)
    }

    /// `stop()` resets the runner, so the next Add starts a new queue instead of waiting on a stopped one.
    func test_afterStop_aFreshAddRunsAndFinishes() async {
        let importer = makeImporter(answers(["a", "b", "c"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }
        importer.stop()
        await importWaitUntil("the sync that sends a's add") { self.library.syncCount == 1 }
        // Stop ended the check (no review was open) and its gate released itself; releasing it here keeps b's fetch finished.
        await fetcher.release(url("b"))
        await importer.waitForChecks()

        await checked(importer, [candidate("c")])
        importer.add()
        XCTAssertEqual(importer.progress, ImportProgress(added: 0, processed: 0, total: 1, isFinished: false),
                       "a new queue, not the stopped one's totals")
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [url("a"), url("c")], "b was dropped by Stop and is not added late")
        XCTAssertEqual(importer.progress, ImportProgress(added: 1, processed: 1, total: 1, isFinished: true))
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 0))
        XCTAssertEqual(library.syncCount, 2, "Stop's sync, then the new queue's")
    }

    /// Final review m8: Dismiss on a stopped banner while a show is still being added. That show's later failure belonged to
    /// the banner that is gone, so it is logged and dropped, not listed on a Can't Add with no banner (the next import's Add
    /// would then clear it without a word).
    func test_stopThenDismiss_aLateFailure_isNotListedOnABannerThatIsGone() async {
        library.gatedAdds = [url("b")]
        library.failingAdds = [url("b")]    // the store refuses b once it is released
        let importer = makeImporter(answers(["a", "b"]))
        await checked(importer, [candidate("a"), candidate("b")])
        importer.add()
        await importWaitUntil("b's add is in flight") { self.library.isAddWaiting(self.url("b")) }
        let run = importer.runTask
        importer.stop()
        importer.dismissProgress()
        XCTAssertNil(importer.progress, "a stopped banner is finished, so it can be dismissed")

        library.releaseAdd(url("b"))
        await run?.value

        XCTAssertTrue(importer.attention.isEmpty, "b's failure belongs to the dismissed banner")
        XCTAssertNil(importer.progress)
        XCTAssertEqual(library.addedURLs, [url("a")])
    }

    // MARK: - Stop and unticking end the checking

    /// Twelve feeds, all gated, so a full window of `fetchWidth` is in flight and the rest wait for a slot.
    private func beginGatedTwelve() async -> (importer: PodcastImporter, names: [String]) {
        let names = (0..<12).map { "s\($0)" }
        let importer = makeImporter(answers(names), gated: Set(names.map { url($0) }))
        importer.begin(names.map { candidate($0) })
        await importWaitUntil("a full window is being fetched") { await self.fetcher.fetched.count == PodcastImporter.fetchWidth }
        return (importer, names)
    }

    /// Stop used to leave the checking running: every feed still waiting for a slot was downloaded and parsed, then thrown
    /// away. After Stop on a 500-show file that is hundreds of megabytes the listener asked not to spend.
    func test_stop_endsTheChecking_soNoFeedThatWasWaitingForASlotIsDownloaded() async {
        let (importer, names) = await beginGatedTwelve()
        importer.add()
        let check = importer.checkTask
        importer.stop()
        for name in names { await fetcher.release(url(name)) }
        await check?.value
        await importer.waitForQueue()

        let fetched = await fetcher.fetched.count
        XCTAssertLessThanOrEqual(fetched, PodcastImporter.fetchWidth, "the two feeds waiting for a slot were never fetched")
        XCTAssertEqual(check?.isCancelled, true, "Stop cancels the checking when no review is open")
        XCTAssertNil(importer.checkTask)
        XCTAssertTrue(library.addedURLs.isEmpty)
    }

    /// Unticked rows' feeds are discarded: one that hasn't started is never fetched. The ones already in
    /// flight can't be recalled, so they are the most that is fetched.
    func test_untickingRows_beforeAdd_stopsTheirFeedsThatHaveNotStarted() async throws {
        let (importer, names) = await beginGatedTwelve()
        let rows = try XCTUnwrap(importer.review?.rows)
        for row in rows[4...] { importer.toggle(row.id) }    // s4...s11: s10 and s11 are still waiting for a slot
        importer.add()
        for name in names { await fetcher.release(url(name)) }
        await importer.waitForQueue()

        let fetched = await fetcher.fetched
        XCTAssertEqual(Set(fetched), Set(names.prefix(PodcastImporter.fetchWidth).map { url($0) }),
                       "only the window that was already in flight was fetched")
        XCTAssertEqual(fetched.count, PodcastImporter.fetchWidth)
        XCTAssertEqual(library.addedURLs, names.prefix(4).map { url($0) }, "the four that stayed ticked were added")
    }

    // MARK: - A queued show whose check ends after Add

    func test_aQueuedShow_thatFailsItsCheck_goesToCantAdd_andTheRestStillRuns() async {
        let importer = makeImporter(answers(["a"]), gated: [url("b")])    // b has no answer: a 404
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }
        await fetcher.release(url("b"))
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("a")])
        XCTAssertEqual(importer.attention.map(\.problem), [.notFound])
        XCTAssertEqual(importer.attention.first?.candidate.title, "b")
        XCTAssertEqual(importer.progress, ImportProgress(added: 1, processed: 2, total: 2, isFinished: true))
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 1))
    }

    /// Matched on the GUID, which only `finish` compares: the runner's own check is by address, so a swap of that
    /// arm shows here as the show being added.
    func test_aQueuedShow_theLibraryGotMeanwhile_isSkippedQuietly() async {
        var feeds = answers(["a"])
        feeds[url("b")] = importFeed("b", url: url("b"), guid: "g-b")
        let importer = makeImporter(feeds, gated: [url("b")])
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }
        library.guids.insert("g-b")    // a sync brought the show in while it was queued, under another address
        await fetcher.release(url("b"))
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("a")], "b is not added a second time")
        XCTAssertTrue(importer.attention.isEmpty, "a show the library already has is not a problem")
        XCTAssertEqual(importer.progress, ImportProgress(added: 1, processed: 2, total: 2, isFinished: true))
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 0))
    }

    /// A show queued while it was still checking and then unreachable: once the queue is done it isn't "queued" any
    /// more, so Try Again reviews it instead of calling it In library.
    func test_tryAgain_reviewsAShowThatWasQueuedAndThenFailed() async {
        let importer = makeImporter(answers(["a"]), gated: [url("b")])
        await fetcher.setAnswer(.failure(RSSError.httpError(503)), for: url("b"))
        importer.begin([candidate("a"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added") { self.library.addedURLs == [self.url("a")] }
        await fetcher.release(url("b"))
        await importer.waitForQueue()
        XCTAssertEqual(importer.attention.map(\.problem), [.unreachable])

        await fetcher.setAnswer(importFeed("b", url: url("b")), for: url("b"))
        importer.retryUnreachable()
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.map(\.status), [.ready], "Try Again reviews the show again")
    }

    // MARK: - A show past the parsed-feed bound, fetched again at its turn

    /// 151 shows where `s150` is the last to finish its check, so it is the one past the bound and is fetched again
    /// at its turn. Gating it until the other 150 are parsed makes that independent of finishing order.
    private func checkedPast150(_ importer: PodcastImporter, credentials: FeedCredentials? = nil) async {
        var candidates = (0..<150).map { candidate("s\($0)") }
        var last = candidate("s150")
        last.credentials = credentials
        candidates.append(last)
        importer.begin(candidates)
        await importWaitUntil("150 feeds parsed") { importer.cachedFeedCount == 150 }
        await fetcher.release(url("s150"))
        await importer.waitForChecks()
    }

    private var past150Answers: [String: GatedImportFetcher.Answer] { answers((0...150).map { "s\($0)" }) }

    func test_aShowFetchedAgainAtItsTurn_keepsItsPasswordOnlyWhereTheRedirectRuleAllows() async {
        let credentials = FeedCredentials(username: "u", password: "p")
        let cases: [(name: String, moved: String, keeps: Bool)] = [
            ("same host", "https://s150.example.com/moved", true),
            ("another host", "https://elsewhere.example.net/feed", false),
            ("https down to http", "http://s150.example.com/feed", false),
        ]
        for c in cases {
            library = FakeImportLibrary()
            let importer = makeImporter(past150Answers, gated: [url("s150")])
            await checkedPast150(importer, credentials: credentials)
            // The feed moved after the review, so its second check ends at another address.
            await fetcher.setAnswer(importFeed("s150", url: url("s150"), newFeedUrl: c.moved), for: url("s150"))
            await fetcher.setAnswer(importFeed("s150 moved", url: c.moved), for: c.moved)
            importer.add()
            await importer.waitForQueue()

            XCTAssertEqual(library.added.last?.url, c.moved, c.name)
            XCTAssertEqual(library.added.last?.credentials, c.keeps ? credentials : nil, c.name)
        }
    }

    /// A profile switch still cancels everything at once: the fetch says nothing about the show.
    func test_aReFetchCancelledByAProfileSwitch_isNotACantAddRow() async {
        let importer = makeImporter(past150Answers, gated: [url("s150")])
        await checkedPast150(importer)
        await fetcher.regate(url("s150"))
        await fetcher.setAnswer(.failure(CancellationError()), for: url("s150"))
        importer.add()
        await importWaitUntil("s150 is fetched again") { await self.fetcher.isWaiting(self.url("s150")) }

        let stale = importer.runTask
        library.activeProfileId = "profile-2"
        importer.profileDidChange()
        await stale?.value    // the cancelled runner finishes before we look

        XCTAssertTrue(importer.attention.isEmpty, "a cancelled fetch says nothing about the show")
        XCTAssertEqual(library.addedURLs.count, 150)
    }

    /// Stop lets the show being added finish, and fetching it again at its turn is part of adding it: it is added,
    /// or it lands in Can't Add for a real failure.
    func test_stopDuringAReFetch_letsTheShowFinish() async {
        let cases: [(name: String, answer: GatedImportFetcher.Answer, adds: Int, attention: [ImportProblem])] = [
            ("reachable", importFeed("s150", url: url("s150")), 151, []),
            ("a real failure", .failure(RSSError.httpError(503)), 150, [.unreachable]),
        ]
        for c in cases {
            library = FakeImportLibrary()
            let importer = makeImporter(past150Answers, gated: [url("s150")])
            await checkedPast150(importer)
            await fetcher.regate(url("s150"))
            await fetcher.setAnswer(c.answer, for: url("s150"))
            importer.add()
            await importWaitUntil("\(c.name): s150 is fetched again") { await self.fetcher.isWaiting(self.url("s150")) }

            let run = importer.runTask
            importer.stop()
            await fetcher.release(url("s150"))
            await run?.value

            XCTAssertEqual(library.addedURLs.count, c.adds, c.name)
            XCTAssertEqual(library.added.last?.wasCancelled, false, c.name)
            XCTAssertEqual(importer.attention.map(\.problem), c.attention, c.name)
        }
    }

    // MARK: - The end sync

    func test_theEndSync_runsOnce_andOnceMoreOnlyWhenAddsAreStillPendingOnASyncedProfile() async {
        let cases: [(name: String, hasClient: Bool, clears: Bool, syncs: Int)] = [
            ("Vault", false, false, 1),
            ("synced, push confirmed", true, true, 1),
            ("synced, push missed: exactly one more", true, false, 2),
        ]
        for c in cases {
            library = FakeImportLibrary()
            library.hasSyncClient = c.hasClient
            library.syncClearsPending = c.clears
            let importer = makeImporter(answers(["a"]))
            await checked(importer, [candidate("a")])
            importer.add()
            await importer.waitForQueue()
            XCTAssertEqual(library.syncCount, c.syncs, c.name)
        }
    }

    // MARK: - Edges

    func test_EDGE_sameFileTwice_everyRowInLibrary_addDisabled() async {
        let importer = makeImporter(answers(["a", "b"]))
        await checked(importer, [candidate("a"), candidate("b")])
        importer.add()
        await importer.waitForQueue()

        await checked(importer, [candidate("a"), candidate("b")])
        XCTAssertEqual(importer.review?.rows.map(\.status), [.inLibrary, .inLibrary])
        XCTAssertEqual(importer.review?.selectedCount, 0, "Add is disabled at zero")
    }

    func test_showsPast150_areFetchedAgainAtTheirTurn() async {
        let names = (0...150).map { "s\($0)" }
        let importer = makeImporter(answers(names))
        await checked(importer, names.map { candidate($0) })
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs.count, 151)
        let fetches = await fetcher.fetched.count
        XCTAssertEqual(fetches, 152, "151 checks, plus one fetch for the show past the bound")
    }

    func test_credentials_reachTheLibrary() async {
        let importer = makeImporter(answers(["a"]))
        var input = candidate("a")
        input.credentials = FeedCredentials(username: "u", password: "p")
        await checked(importer, [input])
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(library.added.first?.credentials, FeedCredentials(username: "u", password: "p"))
    }

    // MARK: - Can't Add

    func test_tryAgain_opensTheUnreachableShowsAsANewReview() async {
        let importer = makeImporter([url("a"): .failure(RSSError.httpError(503))])
        await checked(importer, [candidate("a")])
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(importer.attention.map(\.problem), [.unreachable])

        await fetcher.setAnswer(importFeed("a", url: url("a")), for: url("a"))
        importer.retryUnreachable()
        await importer.waitForChecks()
        XCTAssertEqual(importer.attention.map(\.problem), [.unreachable], "the row stays on Can't Add until its review is Added")
        XCTAssertEqual(importer.review?.rows.map(\.status), [.ready])

        importer.add()
        await importer.waitForQueue()
        XCTAssertTrue(importer.attention.isEmpty, "Add took the retried row off Can't Add, once")
        XCTAssertEqual(library.addedURLs, [url("a")])
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 0))
    }

    func test_dismissing_theBannerAndOneRow() async throws {
        let importer = makeImporter(answers(["a"]))
        await checked(importer, [candidate("a"), candidate("gone"), candidate("gone2")])
        importer.add()
        await importer.waitForQueue()
        importer.dismissAttention(try XCTUnwrap(importer.attention.first?.id))
        XCTAssertEqual(importer.attention.count, 1)
        importer.dismissProgress()
        XCTAssertNil(importer.progress)
        XCTAssertTrue(importer.attention.isEmpty)
    }

    // MARK: - The finish line describes one import

    private func cantAddTitles(_ importer: PodcastImporter) -> [String] {
        importer.attention.compactMap { $0.candidate.title }
    }

    /// The banner, its count and its Can't Add list describe one import. An Add that starts a new banner replaces the old
    /// one, so a Can't Add row left by the import before it is neither counted against this one nor read out for it.
    /// The second row of the table pins the order: this import's own failure is added after the old rows are cleared.
    func test_aFreshAdd_afterAFinishedImport_countsOnlyItsOwnCantAddRows() async {
        let cases: [(second: [String], announced: ImportAnnouncement, titles: [String])] = [
            (["b", "c"], .queueFinished(added: 2, cantAdd: 0), []),
            (["b", "gone2"], .queueFinished(added: 1, cantAdd: 1), ["gone2"]),
        ]
        for (second, announced, titles) in cases {
            library = FakeImportLibrary()
            announcements = []
            let importer = makeImporter(answers(["a", "b", "c"]))
            await checked(importer, [candidate("a"), candidate("gone")])
            importer.add()
            await importer.waitForQueue()
            XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 1), "import A, then \(second)")
            XCTAssertEqual(importer.progress?.isFinished, true, "import A's banner is still up: it was not dismissed")

            importer.isShowingAttention = true    // the Can't Add list was open when the next import was added
            await checked(importer, second.map { candidate($0) })
            importer.add()
            await importer.waitForQueue()
            XCTAssertEqual(announcements.last, announced, "import B \(second)")
            XCTAssertEqual(cantAddTitles(importer), titles, "import B \(second)")
            XCTAssertFalse(importer.isShowingAttention, "the old banner's Can't Add list closes with it, import B \(second)")
        }
    }

    /// An Add that joins a run still in flight is the same import, so the failure already in Can't Add stays and counts,
    /// like `progress.added` does. This one passes without the fix: it is the guard against clearing too much.
    func test_anAddThatJoinsARunningQueue_keepsTheEarlierCantAddRows() async {
        let importer = makeImporter(answers(["a", "b", "c"]), gated: [url("b")])
        importer.begin([candidate("a"), candidate("gone"), candidate("b")])
        await importWaitUntil("b is being fetched") { await self.fetcher.isWaiting(self.url("b")) }
        importer.add()
        await importWaitUntil("a added, gone in Can't Add") {
            self.library.addedURLs == [self.url("a")] && self.cantAddTitles(importer) == ["gone"]
        }

        importer.begin([candidate("c")])
        importer.add()
        XCTAssertEqual(importer.progress?.isFinished, false, "the second Add joined the running queue")
        XCTAssertEqual(cantAddTitles(importer), ["gone"], "joining the run doesn't clear its Can't Add rows")

        await fetcher.release(url("b"))
        await importer.waitForQueue()
        XCTAssertEqual(library.addedURLs, [url("a"), url("b"), url("c")])
        XCTAssertEqual(announcements.filter { if case .queueFinished = $0 { return true } else { return false } },
                       [.queueFinished(added: 3, cantAdd: 1)], "one announcement for the whole run, with its failure")
        XCTAssertEqual(cantAddTitles(importer), ["gone"])
    }

    /// Try Again continues the import it came from: the review it opens is a retry, so its Add starts a new run without
    /// clearing the old banner's other Can't Add rows. They stay, and the finish counts them with the retried show's result.
    func test_tryAgain_thenAdd_keepsTheOldBannersOtherCantAddRows() async {
        let importer = makeImporter([url("down"): .failure(RSSError.httpError(503))])
        await checked(importer, [candidate("down"), candidate("gone")])
        importer.add()
        await importer.waitForQueue()
        XCTAssertEqual(importer.attention.map(\.problem), [.unreachable, .notFound])
        XCTAssertEqual(announcements.last, .queueFinished(added: 0, cantAdd: 2))

        await fetcher.setAnswer(importFeed("down", url: url("down")), for: url("down"))
        importer.retryUnreachable()
        await importer.waitForChecks()
        importer.add()
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("down")])
        XCTAssertEqual(importer.attention.map(\.problem), [.notFound], "the notFound row is still on the banner")
        XCTAssertEqual(cantAddTitles(importer), ["gone"])
        XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 1), "the finish counts the row that stayed")
    }

    /// A retry that fails again goes back on the list once, beside the rows that stayed.
    func test_tryAgain_thenAdd_aShowThatFailsAgainIsListedOnce() async {
        let importer = makeImporter([url("down"): .failure(RSSError.httpError(503))])
        await checked(importer, [candidate("down"), candidate("gone")])
        importer.add()
        await importer.waitForQueue()

        importer.retryUnreachable()
        await importer.waitForChecks()
        importer.add()
        await importer.waitForQueue()

        XCTAssertEqual(importer.attention.map(\.problem), [.notFound, .unreachable])
        XCTAssertEqual(announcements.last, .queueFinished(added: 0, cantAdd: 2))
    }

    /// Try Again used to take the retried rows off Can't Add before its review existed, so Cancel left them
    /// on neither list and the banner's count dropped. They stay until the retry review is Added.
    func test_tryAgain_thenCancel_leavesCantAddAsItWas() async {
        let importer = makeImporter([url("down"): .failure(RSSError.httpError(503))])
        await checked(importer, [candidate("down"), candidate("gone")])
        importer.add()
        await importer.waitForQueue()
        let before = importer.attention
        XCTAssertEqual(before.map(\.problem), [.unreachable, .notFound])

        await fetcher.setAnswer(importFeed("down", url: url("down")), for: url("down"))
        importer.retryUnreachable()
        await importer.waitForChecks()
        XCTAssertEqual(importer.review?.rows.map(\.status), [.ready], "the retry review is open")
        XCTAssertEqual(importer.attention, before, "the retried row is still listed while its review is open")
        importer.cancelReview()

        XCTAssertEqual(importer.attention, before, "Cancel puts nothing away: both rows are still on Can't Add")
        XCTAssertEqual(importer.attention.count, 2, "and the banner's count is unchanged")
        XCTAssertEqual(importer.progress?.isFinished, true)
    }

    /// Anything that isn't a retry is a fresh import: new input merged into an open retry review makes it one, so the old
    /// banner's rows are replaced as usual.
    func test_tryAgain_thenNewInputInTheSameReview_isAFreshImport() async {
        var feeds = answers(["b"])
        feeds[url("down")] = .failure(RSSError.httpError(503))
        let importer = makeImporter(feeds)
        await checked(importer, [candidate("down"), candidate("gone")])
        importer.add()
        await importer.waitForQueue()

        importer.retryUnreachable()
        await importer.waitForChecks()
        await checked(importer, [candidate("b")])    // pasted into the review the retry opened
        importer.add()
        await importer.waitForQueue()

        XCTAssertEqual(library.addedURLs, [url("b")])
        XCTAssertEqual(cantAddTitles(importer), ["down"], "the old notFound row was replaced, the retried show failed again")
    }

    // MARK: - A late failure stays with its own run

    /// Stop lets the show in flight finish, and a fresh Add can start a new banner before it does. A show that then fails
    /// (its re-fetch, or the store refusing it) belongs to the banner it started under, which is gone: it is not listed on,
    /// or counted against, the new banner.
    func test_aLateFailure_afterStopAndAFreshAdd_doesNotLandOnTheNewBanner() async {
        let cases: [(name: String, prepare: () async -> Void, inFlight: () async -> Bool, fail: () async -> Void)] = [
            ("its re-fetch fails", {
                await self.fetcher.regate(self.url("s150"))
                await self.fetcher.setAnswer(.failure(RSSError.httpError(503)), for: self.url("s150"))
            }, { await self.fetcher.isWaiting(self.url("s150")) }, { await self.fetcher.release(self.url("s150")) }),
            ("the store refuses it", {
                self.library.gatedAdds = [self.url("s150")]
                self.library.failingAdds = [self.url("s150")]
            }, { self.library.isAddWaiting(self.url("s150")) }, { self.library.releaseAdd(self.url("s150")) }),
        ]
        for c in cases {
            library = FakeImportLibrary()
            announcements = []
            var feeds = past150Answers
            feeds[url("new")] = importFeed("new", url: url("new"))
            let importer = makeImporter(feeds, gated: [url("s150")])
            await checkedPast150(importer)
            await c.prepare()
            importer.add()
            await importWaitUntil("\(c.name): s150 is in flight") { await c.inFlight() }

            let run = importer.runTask
            importer.stop()
            await checked(importer, [candidate("new")])
            importer.add()    // a new banner, while s150 is still being added under the old one
            await c.fail()
            await run?.value
            await importer.waitForQueue()

            XCTAssertEqual(library.addedURLs.count, 151, "\(c.name): s150 failed, the new show was added")
            XCTAssertEqual(importer.attention.map(\.problem), [], "\(c.name): the old show's failure is not on the new banner")
            XCTAssertEqual(importer.progress, ImportProgress(added: 1, processed: 1, total: 1, isFinished: true), c.name)
            XCTAssertEqual(announcements.last, .queueFinished(added: 1, cantAdd: 0), c.name)
        }
    }
}
