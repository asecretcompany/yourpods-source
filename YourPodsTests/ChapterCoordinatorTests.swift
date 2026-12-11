import XCTest
@testable import YourPods

@MainActor
final class ChapterCoordinatorTests: XCTestCase {

    // MARK: - Fakes

    private struct FakeEmbedded: EmbeddedChapterProviding {
        let result: [Chapter]
        func chapters(for item: QueueItem) async -> [Chapter] { result }
    }

    private struct FakeFeed: FeedChapterProviding {
        let result: [Chapter]
        func chapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) async -> [Chapter] {
            result
        }
    }

    /// Counts calls and allows changing the result mid-test, so a test can
    /// prove the fetch chain did or didn't re-run, and that a retry can
    /// recover once a source starts returning real chapters. A genuine
    /// actor (not `@unchecked Sendable`) so both are race-free without any
    /// manual synchronization.
    private actor CountingEmbedded: EmbeddedChapterProviding {
        private var result: [Chapter]
        private(set) var callCount = 0
        init(result: [Chapter]) { self.result = result }
        func setResult(_ newResult: [Chapter]) { result = newResult }
        func chapters(for item: QueueItem) async -> [Chapter] {
            callCount += 1
            return result
        }
    }

    /// An `EmbeddedChapterProviding` fake whose calls can be independently
    /// suspended and resolved out of order, so tests can pin exact
    /// interleavings (two loads in flight at once, resolved in either
    /// order) without any real-time sleep. Calls for an item id NOT in
    /// `blocked` resolve immediately from `immediate`.
    ///
    /// Keyed by an incrementing call token rather than by item id: two
    /// calls for the SAME item id (e.g. an orphaned earlier attempt and a
    /// brand new later one, see `test_orphanedResponse_...`) must be
    /// resolvable independently — a dictionary keyed by id alone would
    /// silently drop the first call's continuation when the second call
    /// overwrote the slot, leaking it.
    private actor ControllableEmbedded: EmbeddedChapterProviding {
        private var nextToken = 0
        private var pending: [Int: CheckedContinuation<[Chapter], Never>] = [:]
        private(set) var callOrder: [(token: Int, itemId: String)] = []
        private var blocked: Set<String> = []
        private var immediate: [String: [Chapter]] = [:]

        var callCount: Int { callOrder.count }

        func block(_ id: String) { blocked.insert(id) }
        func setImmediate(_ id: String, _ chapters: [Chapter]) { immediate[id] = chapters }

        func chapters(for item: QueueItem) async -> [Chapter] {
            let token = nextToken
            nextToken += 1
            callOrder.append((token, item.id))
            guard blocked.contains(item.id) else {
                return immediate[item.id] ?? []
            }
            return await withCheckedContinuation { pending[token] = $0 }
        }

        /// Resolve the call at `index` (0-based, in call order) with `chapters`.
        /// Callers must guard on `assertReached` before calling this —
        /// indexing an unreached call traps the whole test bundle, not just
        /// the one test (see `assertReached`'s doc comment).
        func resolveCall(_ index: Int, with chapters: [Chapter]) {
            let token = callOrder[index].token
            pending[token]?.resume(returning: chapters)
            pending[token] = nil
        }

        /// Polls up to a bounded number of scheduler turns rather than
        /// looping forever, so a broken dedupe/coalescing regression fails
        /// fast and loud instead of hanging the run — this repo has no
        /// hosted CI to time that out, and an earlier version of this exact
        /// helper (unbounded `while callOrder.count < n { await Task.yield() }`)
        /// spun for ~110s against a real regression in this class before
        /// being caught only by manually killing the process.
        func waitForCallCount(_ n: Int, maxIterations: Int = 10_000) async -> Bool {
            var iterations = 0
            while callOrder.count < n {
                guard iterations < maxIterations else { return false }
                iterations += 1
                await Task.yield()
            }
            return true
        }
    }

    /// A cancellation-aware `EmbeddedChapterProviding` fake, standing in for
    /// `EmbeddedChapterExtractor`'s real AVFoundation `load(...)` calls
    /// (which DO observe Task cancellation per Apple's documented
    /// behavior — see that type's `withTimeout` doc comment). Polls for
    /// either cancellation or an explicit `finish(with:)` signal, bounded
    /// to 10k iterations so a broken build fails a `XCTAssertFalse`/
    /// `XCTAssertTrue` instead of hanging.
    private actor CancellationAwareEmbedded: EmbeddedChapterProviding {
        private(set) var sawCancellation = false
        private(set) var entered = false
        private var finishResult: [Chapter]?

        func finish(with chapters: [Chapter]) { finishResult = chapters }

        func chapters(for item: QueueItem) async -> [Chapter] {
            entered = true
            for _ in 0..<10_000 {
                if Task.isCancelled {
                    sawCancellation = true
                    return []
                }
                if let finishResult { return finishResult }
                await Task.yield()
            }
            return []
        }

        /// Polls up to a bounded number of scheduler turns for
        /// `chapters(for:)` to have actually started running, the same
        /// discipline as `ControllableEmbedded.waitForCallCount`: a fixed
        /// yield count either wastes time or, if too short on a slower
        /// run, makes the test flaky — this waits for the real event.
        func waitForEntry(maxIterations: Int = 10_000) async -> Bool {
            var iterations = 0
            while !entered {
                guard iterations < maxIterations else { return false }
                iterations += 1
                await Task.yield()
            }
            return true
        }
    }

    /// Turns `ControllableEmbedded.waitForCallCount`'s bounded result into a
    /// file/line-attributed test assertion AND a value callers must check.
    /// A failed `waitForCallCount` used to be asserted-and-ignored here,
    /// which let call sites fall through to `resolveCall(_:)` and index an
    /// unreached slot in `callOrder` — an out-of-bounds trap that crashes
    /// the whole test *bundle* (not just the failing test), silently
    /// losing every other test's result. Returning `Bool` forces every call
    /// site to `guard await assertReached(...) else { return }` instead.
    /// Deliberately NOT `@discardableResult`: that attribute is exactly
    /// what would let a future call site be written as a bare `await` with
    /// no compiler warning, reopening the same out-of-bounds-trap class
    /// this return value exists to close.
    private func assertReached(_ n: Int, on embedded: ControllableEmbedded,
                                file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let reached = await embedded.waitForCallCount(n)
        XCTAssertTrue(reached, "expected at least \(n) provider call(s)", file: file, line: line)
        return reached
    }

    /// Same shape as `assertReached`, for `CancellationAwareEmbedded`'s
    /// `waitForEntry`. Also deliberately not `@discardableResult`.
    private func assertEntered(_ embedded: CancellationAwareEmbedded,
                                file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let entered = await embedded.waitForEntry()
        XCTAssertTrue(entered, "expected the embedded fetch to start", file: file, line: line)
        return entered
    }

    private func makeItem(id: String = "guid-1") -> QueueItem {
        QueueItem(id: id, title: "Ep", podcastTitle: "Pod",
                  audioUrl: "https://e.g/ep.mp3", artworkUrl: nil,
                  durationSeconds: 3600, podcastUrl: "https://e.g/feed", pubDate: nil)
    }

    private func coordinator(embedded: [Chapter], feed: [Chapter]) -> ChapterCoordinator {
        ChapterCoordinator(embedded: FakeEmbedded(result: embedded),
                           feed: FakeFeed(result: feed))
    }

    // MARK: - Precedence

    func test_prefersEmbedded_overFeed() async {
        let sut = coordinator(
            embedded: [Chapter(startTime: 0, title: "Embedded", embeddedImageKey: "k")],
            feed: [Chapter(startTime: 0, title: "Feed", img: "https://e.g/f.jpg")])

        await sut.load(for: makeItem())

        XCTAssertEqual(sut.chapters.map(\.title), ["Embedded"])
    }

    func test_fallsBackToFeed_whenNoEmbedded() async {
        let sut = coordinator(
            embedded: [],
            feed: [Chapter(startTime: 0, title: "Feed", img: "https://e.g/f.jpg")])

        await sut.load(for: makeItem())

        XCTAssertEqual(sut.chapters.map(\.title), ["Feed"])
    }

    /// The titles-without-images trap: a feed supplying bare titles must not
    /// mask embedded chapters that carry art.
    func test_embeddedWithArt_beatsFeedTitlesWithoutArt() async {
        let sut = coordinator(
            embedded: [Chapter(startTime: 0, title: "E", embeddedImageKey: "k")],
            feed: [Chapter(startTime: 0, title: "F", img: nil)])

        await sut.load(for: makeItem())

        XCTAssertNotNil(sut.chapters.first?.embeddedImageKey)
    }

    func test_emptyWhenNoSourceHasChapters() async {
        let sut = coordinator(embedded: [], feed: [])

        await sut.load(for: makeItem())

        XCTAssertTrue(sut.chapters.isEmpty)
    }

    func test_clearsChapters_whenItemBecomesNil() async {
        let sut = coordinator(embedded: [Chapter(startTime: 0, title: "E")], feed: [])
        await sut.load(for: makeItem())
        XCTAssertFalse(sut.chapters.isEmpty)

        await sut.load(for: nil)

        XCTAssertTrue(sut.chapters.isEmpty)
        XCTAssertNil(sut.currentChapter)
    }

    // MARK: - Hidden chapters

    func test_visibleChaptersExcludesHidden_butChaptersRetainsThem() async {
        let sut = coordinator(embedded: [
            Chapter(startTime: 0, title: "Shown"),
            Chapter(startTime: 10, title: "Art only", isHidden: true),
            Chapter(startTime: 20, title: "Also shown"),
        ], feed: [])

        await sut.load(for: makeItem())

        XCTAssertEqual(sut.chapters.count, 3, "hidden chapters stay for time lookups")
        XCTAssertEqual(sut.visibleChapters.map(\.title), ["Shown", "Also shown"])
    }

    // MARK: - Cross-item switch clears immediately (not "hold until ready")

    /// A genuine switch to a DIFFERENT item must clear `chapters`
    /// synchronously, not hold the outgoing item's chapters until the new
    /// ones resolve. Blank is absent data; the outgoing item's chapters are
    /// WRONG data once attributed to the new item's identity — the
    /// coordinator indexes the new item's playback position against
    /// `chapters`, so holding A's array while B's clock runs would resolve
    /// `currentChapter`/`onChapterChanged` against the wrong episode's
    /// boundaries, driving wrong lock-screen artwork.
    func test_crossItemSwitch_clearsChaptersImmediately_ratherThanShowingWrongEpisode() async {
        let embedded = ControllableEmbedded()
        await embedded.setImmediate("A", [Chapter(startTime: 0, title: "A-chapter")])
        await embedded.block("B")
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))

        await sut.load(for: makeItem(id: "A"))
        XCTAssertEqual(sut.chapters.map(\.title), ["A-chapter"])

        let loadB = Task { await sut.load(for: makeItem(id: "B")) }
        guard await assertReached(2, on: embedded) else { return }

        XCTAssertTrue(sut.chapters.isEmpty,
                       "a genuine item switch must clear immediately, not show A's chapters while B is loading")

        await embedded.resolveCall(1, with: [Chapter(startTime: 0, title: "B-chapter")])
        await loadB.value

        XCTAssertEqual(sut.chapters.map(\.title), ["B-chapter"])
    }

    // MARK: - Same-item calls never blank chapters

    /// A same-id call for an item that already finished resolving with real
    /// chapters must never blank `chapters`, and must never refetch either
    /// — the "SwiftUI `.task` retrigger mid-playback" case that
    /// uninterrupted lock-screen artwork depends on. The `callCount` assertion
    /// is what actually pins `.resolved(producedChapters: true)` as
    /// terminal: without it, deleting the "already resolved with chapters"
    /// early-return would still leave `chapters` correct (a same-value
    /// refetch looks identical from the outside) while silently
    /// re-running a full AVAsset reload on every retrigger.
    ///
    /// The OTHER same-id path — joining an in-flight attempt — is covered
    /// by `test_concurrentLoads_forSameInFlightItem_coalesceIntoOneProviderCall`,
    /// not duplicated here: `chapters` can only be empty while joining (a
    /// resolution WITH chapters is terminal and never re-enters `.loading`
    /// for the same id), so a standalone "join must not blank chapters"
    /// assertion in that state would be unfalsifiable — true regardless of
    /// whether the join branch actually clears anything.
    func test_sameItemCall_alreadyResolvedWithChapters_neverBlanksOrRefetches() async {
        let resolvedEmbedded = CountingEmbedded(result: [Chapter(startTime: 0, title: "A-chapter")])
        let sut = ChapterCoordinator(embedded: resolvedEmbedded, feed: FakeFeed(result: []))
        let item = makeItem(id: "A")

        await sut.load(for: item)
        XCTAssertEqual(sut.chapters.map(\.title), ["A-chapter"])

        await sut.load(for: item)   // same id, already resolved — must be inert

        XCTAssertEqual(sut.chapters.map(\.title), ["A-chapter"],
                        "a same-id call for an already-resolved item must never blank chapters")
        let callCount = await resolvedEmbedded.callCount
        XCTAssertEqual(callCount, 1,
                        "an item that resolved WITH real chapters must never refetch — that resolution is terminal")
    }

    // MARK: - Bounded retry for an empty resolution

    /// An item that resolves to ZERO chapters must be retried on the next
    /// same-id call — up to `maxEmptyResolutionRetries`, within THIS visit
    /// — not marked chapter-less after a single attempt. Without this, one
    /// transient failure (the embedded extractor's 8s AVAsset timeout, then
    /// an equally-failed feed fetch) would hide chapters for an episode
    /// that genuinely has them for the rest of the visit — no retrigger,
    /// view reappearance, restore, or seek could recover it before the item
    /// changes away and back. Deliberately NOT named "...thenStopsPermanently":
    /// the budget is per-visit (`emptyRetryCount` resets on a genuine item
    /// switch, see `maxEmptyResolutionRetries`'s doc comment), not a
    /// lifetime verdict on the item. This directly replaces
    /// `test_repeatLoad_forItemWithNoChaptersAnywhere_doesNotRefetch` from
    /// an earlier round, whose "must not re-run the fetch chain" assertion
    /// is no longer correct: that was a real design reversal, not a rename.
    func test_emptyResolution_retries_upToBoundedLimit_thenStopsForThisVisit() async {
        let embedded = CountingEmbedded(result: [])
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        let item = makeItem(id: "A")

        // First attempt + the documented retry budget = the total number of
        // fetches a permanently-empty item should ever cost.
        let totalAttemptsBeforeExhaustion = 1 + ChapterCoordinator.maxEmptyResolutionRetries
        for _ in 0..<totalAttemptsBeforeExhaustion {
            await sut.load(for: item)
        }
        let countAtExhaustion = await embedded.callCount
        XCTAssertEqual(countAtExhaustion, totalAttemptsBeforeExhaustion,
                        "each call up to the retry budget should re-attempt the fetch chain")
        XCTAssertTrue(sut.chapters.isEmpty)

        // One more call beyond the budget must not fetch again.
        await sut.load(for: item)
        let countAfterBudgetExceeded = await embedded.callCount
        XCTAssertEqual(countAfterBudgetExceeded, countAtExhaustion,
                        "once the empty-resolution retry budget is exhausted, further calls must not refetch")
    }

    /// A retry within the budget must be able to RECOVER once the source
    /// starts returning real chapters — the actual point of allowing
    /// retries at all.
    func test_emptyResolution_retrySucceeds_ifChaptersBecomeAvailable() async {
        let embedded = CountingEmbedded(result: [])
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        let item = makeItem(id: "A")

        await sut.load(for: item)
        XCTAssertTrue(sut.chapters.isEmpty)

        await embedded.setResult([Chapter(startTime: 0, title: "Recovered")])
        await sut.load(for: item)   // within the retry budget

        XCTAssertEqual(sut.chapters.map(\.title), ["Recovered"],
                        "a retry within the empty-resolution budget must be able to recover once the source has real chapters")
    }

    /// A second call for the item CURRENTLY resolving (still in flight) must
    /// join that attempt rather than starting a second, redundant
    /// AVAsset/network fetch for the identical item — two `onItemChanged`
    /// firings in quick succession, or a restore/seek landing mid-fetch,
    /// should cost exactly one fetch, not two.
    func test_concurrentLoads_forSameInFlightItem_coalesceIntoOneProviderCall() async {
        let embedded = ControllableEmbedded()
        await embedded.block("A")
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        let item = makeItem(id: "A")

        let first = Task { await sut.load(for: item) }
        guard await assertReached(1, on: embedded) else { return }

        let second = Task { await sut.load(for: item) }

        // Bounded settle window: if coalescing were broken, a second
        // provider call would show up within a handful of scheduler turns.
        // This can only ever add ~200 yields, never hang.
        for _ in 0..<200 { await Task.yield() }
        let countBeforeResolve = await embedded.callCount
        XCTAssertEqual(countBeforeResolve, 1,
                        "a concurrent same-item load must coalesce onto the in-flight attempt, not spawn a second provider call")
        guard countBeforeResolve == 1 else { return }   // don't hang below on a known-broken build

        await embedded.resolveCall(0, with: [Chapter(startTime: 0, title: "A-chapter")])
        await first.value
        await second.value

        XCTAssertEqual(sut.chapters.map(\.title), ["A-chapter"])
    }

    // MARK: - Staleness across item switches

    /// A late response for an item we've since switched AWAY from must not
    /// clobber the current item's chapters. (Two in-flight loads for the
    /// SAME id can no longer happen — see the coalescing tests above — so
    /// the reachable staleness case is a cross-item one: A's fetch is still
    /// resolving when we switch to B; A's response arrives after B's.)
    func test_staleLoad_fromSupersededItem_doesNotClobberNewerItem() async {
        let embedded = ControllableEmbedded()
        await embedded.block("A")
        await embedded.block("B")
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))

        let loadA = Task { await sut.load(for: makeItem(id: "A")) }
        guard await assertReached(1, on: embedded) else { return }

        let loadB = Task { await sut.load(for: makeItem(id: "B")) }
        guard await assertReached(2, on: embedded) else { return }

        // Resolve the NEWER (current) item first...
        await embedded.resolveCall(1, with: [Chapter(startTime: 0, title: "B-chapter")])
        await loadB.value

        // ...then the OLDER, superseded item's response arrives late.
        await embedded.resolveCall(0, with: [Chapter(startTime: 0, title: "A-chapter")])
        await loadA.value

        XCTAssertEqual(sut.chapters.map(\.title), ["B-chapter"],
                        "a late response for an item we've switched away from must not clobber the current item's chapters")
    }

    /// A -> B -> A: the FIRST visit to A is still resolving in the
    /// background — orphaned, no longer tracked by the coordinator's
    /// in-flight task — once we move on to B. Coalescing only ever looks at
    /// the CURRENT in-flight attempt, so it can't see that orphaned one:
    /// returning to A starts a brand new, independent third attempt. Only
    /// generation comparison (not item-id comparison) can tell the orphaned
    /// first attempt's eventual, late response is stale once it arrives.
    func test_orphanedResponse_fromEarlierVisit_doesNotClobberLaterVisit_toSameItem() async {
        let embedded = ControllableEmbedded()
        await embedded.block("A")
        await embedded.block("B")
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))

        let loadA1 = Task { await sut.load(for: makeItem(id: "A")) }       // call 0
        guard await assertReached(1, on: embedded) else { return }

        let loadB = Task { await sut.load(for: makeItem(id: "B")) }        // call 1
        guard await assertReached(2, on: embedded) else { return }
        await embedded.resolveCall(1, with: [Chapter(startTime: 0, title: "B-chapter")])
        await loadB.value

        let loadA2 = Task { await sut.load(for: makeItem(id: "A")) }       // call 2 — independent of call 0
        guard await assertReached(3, on: embedded) else { return }
        await embedded.resolveCall(2, with: [Chapter(startTime: 0, title: "A-second-visit")])
        await loadA2.value

        XCTAssertEqual(sut.chapters.map(\.title), ["A-second-visit"])

        // The orphaned FIRST attempt at A finally resolves, late.
        await embedded.resolveCall(0, with: [Chapter(startTime: 0, title: "A-first-visit-stale")])
        await loadA1.value

        XCTAssertEqual(sut.chapters.map(\.title), ["A-second-visit"],
                        "an orphaned response from an earlier visit to the same item must not clobber a later visit")
    }

    // MARK: - Cancellation semantics (originator vs. joiner)

    /// The ORIGINATOR (the call that creates the shared fetch task) must
    /// have its own cancellation propagate into the fetch — the hard rule
    /// "awaiting a Task's value does NOT propagate cancellation"
    /// is exactly the gap an unstructured `Task {}` opens, which is why
    /// `load(for:)` wraps the originator's `await task.value` in
    /// `withTaskCancellationHandler`. This proves that wrapping actually
    /// works, not just that it compiles.
    func test_originatorCancellation_propagatesIntoEmbeddedFetch() async {
        let embedded = CancellationAwareEmbedded()
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        let item = makeItem(id: "A")

        let loadTask = Task { await sut.load(for: item) }
        guard await assertEntered(embedded) else { return }
        loadTask.cancel()
        await loadTask.value

        let sawCancellation = await embedded.sawCancellation
        XCTAssertTrue(sawCancellation,
                       "cancelling the originator's own task must propagate into the embedded fetch, not leave it running unstructured")
    }

    /// A JOINER's own cancellation must NOT cancel the shared fetch —
    /// otherwise a view tearing down while merely joining an in-flight
    /// attempt (not the one that started it) would cancel the fetch out
    /// from under the originator, or any other joiner, who may still need
    /// the result. See `load(for:)`'s doc comment for why only the
    /// originator installs `withTaskCancellationHandler`.
    func test_joinerCancellation_doesNotCancelSharedTask_forOriginatorOrOtherJoiners() async {
        let embedded = CancellationAwareEmbedded()
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        let item = makeItem(id: "A")

        let originator = Task { await sut.load(for: item) }
        guard await assertEntered(embedded) else { return }

        let joiner = Task { await sut.load(for: item) }
        for _ in 0..<20 { await Task.yield() }   // let it actually join
        joiner.cancel()
        for _ in 0..<20 { await Task.yield() }   // give a wrongly-wired cancellation a chance to land

        let sawCancellationAfterJoinerCancel = await embedded.sawCancellation
        XCTAssertFalse(sawCancellationAfterJoinerCancel,
                        "a joiner's own cancellation must not cancel the shared fetch out from under the originator")

        await embedded.finish(with: [Chapter(startTime: 0, title: "A-chapter")])
        await originator.value
        await joiner.value

        XCTAssertEqual(sut.chapters.map(\.title), ["A-chapter"],
                        "the originator must still receive a real result after an unrelated joiner cancels")
    }

    // MARK: - Real wiring (defect class: untested default-argument wiring)

    /// Pins the FEED leg of the default initializer's wiring:
    /// `ChapterService.shared`. `audioUrl: ""` makes
    /// `EmbeddedChapterExtractor.chapters(for:)` return `[]` via its own
    /// first guard without ever touching AVFoundation — fast and
    /// deterministic — which forces the coordinator down to the feed path,
    /// so a real "Wired" result can only come from
    /// `ChapterService.shared.fetchAllChapters` genuinely parsing the
    /// inline Podlove JSON below.
    ///
    /// This does NOT pin the embedded leg — swapping `init`'s `embedded:`
    /// default for a no-op provider would leave this test green, since its
    /// embedded call is engineered to return `[]` either way. See
    /// `test_defaultInit_wiresRealEmbeddedChapterExtractor` for that leg.
    func test_defaultInit_wiresRealFeedProvider() async {
        let sut = ChapterCoordinator()
        let podloveJSON = #"[{"startTime": 0.0, "title": "Wired", "img": null, "url": null}]"#
        let item = QueueItem(id: "wiring-check-feed", title: "Ep", podcastTitle: "Pod",
                              audioUrl: "", artworkUrl: nil, durationSeconds: 3600,
                              podcastUrl: "https://e.g/feed", pubDate: nil,
                              chaptersJSON: podloveJSON)

        await sut.load(for: item)

        XCTAssertEqual(sut.chapters.map(\.title), ["Wired"],
                        "default init must dispatch through the real ChapterService, not a stub")
    }

    /// Pins the EMBEDDED leg of the default initializer's wiring:
    /// `EmbeddedChapterExtractor.shared`, against the real, committed
    /// `chapters-id3.mp3` fixture (9 real CHAP frames — see
    /// `EmbeddedChapterExtractorTests`). Embedded is the precedence WINNER
    /// (`test_prefersEmbedded_overFeed`), so this is the more important leg
    /// to prove is really wired: `test_defaultInit_wiresRealFeedProvider`
    /// alone stays green even if `init`'s `embedded:` default were swapped
    /// for a no-op provider (confirmed by doing exactly that).
    ///
    /// `XCTUnwrap`, not `XCTSkip`, on the fixture lookup: this is the only
    /// test pinning the embedded (precedence-winning) leg, and
    /// `chapters-id3.mp3` is a fixture already committed to the repo and
    /// used by `EmbeddedChapterExtractorTests` — its absence would be a
    /// packaging defect, not a legitimate reason to silently skip the one
    /// test that would catch it.
    func test_defaultInit_wiresRealEmbeddedChapterExtractor() async throws {
        let bundle = Bundle(for: type(of: self))
        let fixtureURL = try XCTUnwrap(bundle.url(forResource: "chapters-id3", withExtension: "mp3"),
                                        "chapters-id3.mp3 must be a committed test fixture")
        let sut = ChapterCoordinator()
        var item = QueueItem(id: "wiring-check-embedded", title: "Ep", podcastTitle: "Pod",
                              audioUrl: "https://e.g/ep.mp3", artworkUrl: nil, durationSeconds: 3600,
                              podcastUrl: "https://e.g/feed", pubDate: nil)
        item.localFileUrl = fixtureURL

        await sut.load(for: item)

        XCTAssertEqual(sut.chapters.count, 9,
                        "default init must dispatch through the real EmbeddedChapterExtractor, not a stub")
    }

    // MARK: - Boundary events

    private func threeChapters() -> [Chapter] {
        [Chapter(startTime: 0, title: "One"),
         Chapter(startTime: 60, title: "Two"),
         Chapter(startTime: 120, title: "Three")]
    }

    func test_currentIndexTracksPosition() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem())

        let cases: [(position: TimeInterval, expected: Int?)] = [
            (0, 0), (30, 0), (59.9, 0), (60, 1), (61, 1), (119, 1), (120, 2), (5000, 2),
        ]

        for c in cases {
            sut.updatePosition(c.position)
            XCTAssertEqual(sut.currentIndex, c.expected, "position \(c.position)")
        }
    }

    /// EDGE: a first chapter starting after 0 leaves a gap with no chapter.
    func test_currentIndexNil_beforeFirstChapterStart() async {
        let sut = coordinator(embedded: [Chapter(startTime: 30, title: "Late")], feed: [])
        await sut.load(for: makeItem())

        sut.updatePosition(10)

        XCTAssertNil(sut.currentIndex)
        XCTAssertNil(sut.currentChapter)
    }

    func test_firesOnChapterChanged_onCrossing() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem())

        var fired: [String?] = []
        sut.onChapterChanged = { fired.append($0?.title) }

        sut.updatePosition(0)
        sut.updatePosition(60)
        sut.updatePosition(120)

        XCTAssertEqual(fired, ["One", "Two", "Three"])
    }

    /// Position ticks arrive ~1/s. Firing per tick would rebuild Now Playing
    /// artwork continuously — the event must be edge-triggered. Verified by
    /// deliberately breaking edge-triggering (dropping the `newIndex !=
    /// currentIndex` guard) and observing this go red.
    func test_doesNotFire_whenPositionMovesWithinChapter() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem())
        sut.updatePosition(0)

        var fireCount = 0
        sut.onChapterChanged = { _ in fireCount += 1 }

        sut.updatePosition(10)
        sut.updatePosition(20)
        sut.updatePosition(30)
        sut.updatePosition(59)

        XCTAssertEqual(fireCount, 0)
    }

    func test_firesOnBackwardCrossing() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem())
        sut.updatePosition(120)

        var fired: [String?] = []
        sut.onChapterChanged = { fired.append($0?.title) }

        sut.updatePosition(30)   // scrub back to chapter one

        XCTAssertEqual(fired, ["One"])
    }

    func test_firesNil_whenScrubbingBeforeFirstChapter() async {
        let sut = coordinator(embedded: [Chapter(startTime: 30, title: "Late")], feed: [])
        await sut.load(for: makeItem())
        sut.updatePosition(40)

        var fired: [String?] = []
        sut.onChapterChanged = { fired.append($0?.title) }

        sut.updatePosition(5)

        XCTAssertEqual(fired, [nil])
    }

    /// Hidden chapters carry art and must still be crossed into. Verified by
    /// deliberately swapping `chapters` for `visibleChapters` in the lookup
    /// and observing this go red.
    func test_hiddenChaptersParticipateInBoundaryEvents() async {
        let sut = coordinator(embedded: [
            Chapter(startTime: 0, title: "Shown"),
            Chapter(startTime: 60, title: "Art only", isHidden: true),
        ], feed: [])
        await sut.load(for: makeItem())
        sut.updatePosition(0)

        var fired: [String?] = []
        sut.onChapterChanged = { fired.append($0?.title) }

        sut.updatePosition(60)

        XCTAssertEqual(fired, ["Art only"])
    }

    func test_doesNotFire_whenNoChapters() async {
        let sut = coordinator(embedded: [], feed: [])
        await sut.load(for: makeItem())

        var fireCount = 0
        sut.onChapterChanged = { _ in fireCount += 1 }

        sut.updatePosition(10)
        sut.updatePosition(100)

        XCTAssertEqual(fireCount, 0)
    }

    // MARK: - Boundary events: defensive ordering

    /// Real providers (`EmbeddedChapterExtractor`, `ChapterService`) always
    /// return time-sorted chapters, but nothing in the type system enforces
    /// that contract, and `lastIndex(where:)` silently resolves the WRONG
    /// chapter on unsorted input — it picks by array position, not by time.
    /// "Correct" (startTime 30) is placed BEFORE "WrongIfUnsorted" (startTime
    /// 0) in the raw array on purpose: an unsorted `lastIndex` scan hits
    /// "WrongIfUnsorted" first (it's last in array order) and would return
    /// it, even though "Correct" is the chronologically current chapter at
    /// position 45. `ChapterNavigator` already defends against this exact
    /// hazard for the identical predicate (see its own internal `.sorted`).
    func test_updatePosition_resolvesCorrectly_evenWhenProviderReturnsUnsortedChapters() async {
        let sut = coordinator(embedded: [
            Chapter(startTime: 30, title: "Correct"),
            Chapter(startTime: 0, title: "WrongIfUnsorted"),
        ], feed: [])
        await sut.load(for: makeItem())

        sut.updatePosition(45)

        XCTAssertEqual(sut.currentChapter?.title, "Correct")
    }

    /// Two chapters sharing a startTime is unusual but not impossible in a
    /// malformed feed. `lastIndex` (not `firstIndex`) makes the tie-break
    /// deterministic — the later-declared entry wins — rather than silently
    /// depending on incidental array order once chapters are sorted. This is
    /// only a real guarantee, not an accident of small-array behavior,
    /// because `apply()` breaks ties EXPLICITLY on original array index
    /// rather than relying on `sorted(by:)`'s stability — which the standard
    /// library does not document or guarantee (see `apply()`'s comment).
    func test_currentIndex_tieBreaksTowardLaterDeclaredChapter_whenStartTimesMatch() async {
        let sut = coordinator(embedded: [
            Chapter(startTime: 60, title: "First declared"),
            Chapter(startTime: 60, title: "Second declared"),
        ], feed: [])
        await sut.load(for: makeItem())

        sut.updatePosition(60)

        XCTAssertEqual(sut.currentChapter?.title, "Second declared")
    }

    // MARK: - Boundary events: the two deferred items

    /// DEFERRED ITEM 1: a cross-item switch clears
    /// `chapters`/`currentIndex` synchronously in `load(for:)` but must also
    /// notify — otherwise an artwork consumer wired to `onChapterChanged`
    /// keeps showing the OUTGOING episode's chapter/art until the new item
    /// resolves. This also proves DEFERRED ITEM 2 doesn't double-fire:
    /// `apply()` resolving the new item's chapters must not re-announce nil
    /// a second time once the switch has already cleared it.
    func test_crossItemSwitch_firesNilExactlyOnce_notAgainWhenApplyResolves() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem(id: "A"))
        sut.updatePosition(30)   // currentIndex = 0 ("One")

        var fired: [String?] = []
        sut.onChapterChanged = { fired.append($0?.title) }

        await sut.load(for: makeItem(id: "B"))   // genuine switch; fakes resolve synchronously

        XCTAssertEqual(fired, [nil],
                        "must fire nil exactly once for the switch itself, not again when B's load resolves")
    }

    /// Firing nil when there was never a current chapter to begin with is
    /// exactly the noise the artwork consumer would otherwise have to
    /// filter back out — the switch must stay silent in that case.
    func test_crossItemSwitch_doesNotFire_whenLeavingWithNoCurrentChapter() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem(id: "A"))
        // no updatePosition call — currentIndex stays nil

        var fireCount = 0
        sut.onChapterChanged = { _ in fireCount += 1 }

        await sut.load(for: makeItem(id: "B"))

        XCTAssertEqual(fireCount, 0,
                        "switching away with no current chapter must not fire a redundant nil")
    }

    /// The item-becomes-nil clear (already implemented) must obey
    /// the same "actual transition only" rule as the other two clearing
    /// paths, for the same noise reason.
    func test_itemBecomesNil_firesNil_whenLeavingACurrentChapter() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem())
        sut.updatePosition(30)

        var fired: [String?] = []
        sut.onChapterChanged = { fired.append($0?.title) }

        await sut.load(for: nil)

        XCTAssertEqual(fired, [nil])
    }

    func test_itemBecomesNil_doesNotFire_whenNoCurrentChapter() async {
        let sut = coordinator(embedded: threeChapters(), feed: [])
        await sut.load(for: makeItem())
        // no updatePosition call — currentIndex stays nil

        var fireCount = 0
        sut.onChapterChanged = { _ in fireCount += 1 }

        await sut.load(for: nil)

        XCTAssertEqual(fireCount, 0)
    }

    // MARK: - Ultra's source

    /// Ultra's side as the store answers it: no choice while disabled, `[]` for a file while disabled, and a pick that moves the
    /// answer the way the store's one-off pick moves `preferred`. Counts every witness call, and can hold a call open so a test can
    /// cancel the load that is waiting on it.
    @MainActor
    private final class FakeUltra: UltraChapterSourceProviding {
        var isUltraEnabled = true
        func servesUltraChapters(for item: QueueItem) -> Bool { isUltraEnabled }
        var choice: UltraChapterChoice?
        var chapters: [Chapter]
        var holdChapters = false
        private var parkNext = false
        private var parked = false
        private(set) var choiceCalls = 0
        private(set) var ultraChaptersCalls = 0
        private(set) var fetchedURLs: [String] = []
        private(set) var chooseCalls: [(source: UltraSource, itemId: String)] = []
        /// What `ratingTarget(forItem:kind:)` answers for `.chapters`, in an observable box, so a tracked read of it re-runs when a test
        /// changes it, as a tracked read of the store's rows does.
        let rating = RatingAnswer()
        var voteBook: UltraVoteBook?
        private(set) var ratingTargetCalls = 0

        func ratingTarget(forItem item: QueueItem?, kind: UltraRatingKind) -> UltraVoteTarget? {
            ratingTargetCalls += 1
            return kind == .chapters ? rating.target : nil
        }

        init(choice: UltraChapterChoice? = nil, chapters: [Chapter] = []) {
            self.choice = choice
            self.chapters = chapters
        }

        /// Bounded, so a broken build fails an assertion instead of hanging.
        private func wait(while condition: () -> Bool) async {
            var spins = 0
            while condition(), spins < 10_000 {
                spins += 1
                await Task.yield()
            }
        }

        /// The next `ultraChapterChoice` call parks until `releaseChoice()`. It answers what the fake held when the call was made, as a
        /// store answering from the rows it held then would: a later change does not reach a call already in flight.
        func parkNextChoice() { parkNext = true }
        func releaseChoice() { parked = false }

        func ultraChapterChoice(for item: QueueItem) async -> UltraChapterChoice? {
            choiceCalls += 1
            let answer = isUltraEnabled ? choice : nil
            if parkNext {
                parkNext = false
                parked = true
                await wait(while: { parked })
            }
            return answer
        }

        func ultraChapters(url: String) async -> [Chapter] {
            ultraChaptersCalls += 1
            fetchedURLs.append(url)
            await wait(while: { holdChapters })
            return isUltraEnabled ? chapters : []
        }

        func chooseChapterSource(_ source: UltraSource, for item: QueueItem) {
            chooseCalls.append((source, item.id))
            choice = choice.map { UltraChapterChoice(url: $0.url, preferred: source == .ultra, measuredDurationSec: $0.measuredDurationSec) }
        }
    }

    /// `fileprivate`, not `private`: the `@Observable` macro adds a file-scope extension, which a `private` nested type refuses.
    @MainActor @Observable
    fileprivate final class RatingAnswer {
        var target: UltraVoteTarget?
    }

    /// Counts calls, like `CountingEmbedded`, for the feed leg.
    private actor CountingFeed: FeedChapterProviding {
        private let result: [Chapter]
        private(set) var callCount = 0
        private var parkNext = false
        private(set) var isParked = false
        init(result: [Chapter]) { self.result = result }
        /// The next call parks (bounded) until `release()`, so a test can cancel the load that is waiting on the feed.
        func parkNextCall() { parkNext = true }
        func release() { isParked = false }
        func chapters(chaptersUrl: String?, chaptersJSON: String?, description: String?) async -> [Chapter] {
            callCount += 1
            if parkNext {
                parkNext = false
                isParked = true
                var spins = 0
                while isParked, spins < 10_000 {
                    spins += 1
                    await Task.yield()
                }
            }
            return result
        }
    }

    private struct UltraRig {
        let sut: ChapterCoordinator
        let embedded: CountingEmbedded
        let feed: CountingFeed
        let ultra: FakeUltra?
        var embeddedCalls: Int { get async { await embedded.callCount } }
        var feedCalls: Int { get async { await feed.callCount } }
    }

    /// The tests keep `ultra` in a local for the whole test: the coordinator holds the provider weakly.
    private func ultraRig(embedded: [Chapter] = [], feed: [Chapter] = [], ultra: FakeUltra?) -> UltraRig {
        let embeddedFake = CountingEmbedded(result: embedded)
        let feedFake = CountingFeed(result: feed)
        let sut = ChapterCoordinator(embedded: embeddedFake, feed: feedFake)
        sut.setUltraProvider(ultra)
        return UltraRig(sut: sut, embedded: embeddedFake, feed: feedFake, ultra: ultra)
    }

    private func chapter(_ title: String) -> [Chapter] { [Chapter(startTime: 0, title: title)] }

    private func choice(preferred: Bool, file: String = "2c26b46b", measured: Int? = 3541) -> UltraChapterChoice {
        UltraChapterChoice(url: "https://cdn.yourpods.app/chapters/\(file).json", preferred: preferred, measuredDurationSec: measured)
    }

    /// An item the publisher gives chapters (a chapters file), so the switch has two sources to offer.
    private func publisherItem(id: String = "guid-1") -> QueueItem {
        var item = makeItem(id: id)
        item.chaptersUrl = "https://e.g/chapters.json"
        return item
    }

    private func remoteItem(id: String = "guid-1") -> QueueItem {
        var item = makeItem(id: id)
        item.localFileUrl = nil
        return item
    }

    /// Bounded poll for an async condition, never a real-time sleep.
    private func poll(maxIterations: Int = 10_000, until condition: () -> Bool) async -> Bool {
        var spins = 0
        while !condition() {
            guard spins < maxIterations else { return false }
            spins += 1
            await Task.yield()
        }
        return true
    }

    // MARK: Order of the sources

    func test_preferredUltra_beatsNonEmptyEmbedded_andRecordsTheSource() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), feed: chapter("Feed"), ultra: ultra)

        await r.sut.load(for: makeItem())

        XCTAssertEqual(r.sut.chapters.map(\.title), ["Ultra"])
        XCTAssertEqual(r.sut.source, .ultra)
        XCTAssertEqual(r.sut.ultraChoice, ultra.choice)
        XCTAssertEqual(ultra.fetchedURLs, [choice(preferred: true).url], "the file named by the choice")
        let embeddedCalls = await r.embeddedCalls
        let feedCalls = await r.feedCalls
        XCTAssertEqual(embeddedCalls, 0, "a non-empty preferred Ultra answer is final: the embedded read (AVAsset) never runs")
        XCTAssertEqual(feedCalls, 0)
    }

    func test_notPreferred_embeddedThenFeed_andUltraOnlyWhenBothAreEmpty() async {
        let rows: [(name: String, embedded: [Chapter], feed: [Chapter], ultra: [Chapter], title: [String], source: UltraSource?, ultraFetches: Int)] = [
            ("embedded wins", chapter("Embedded"), chapter("Feed"), chapter("Ultra"), ["Embedded"], .publisher, 0),
            ("feed when embedded is empty", [], chapter("Feed"), chapter("Ultra"), ["Feed"], .publisher, 0),
            ("Ultra only when both are empty", [], [], chapter("Ultra"), ["Ultra"], .ultra, 1),
            ("nothing anywhere", [], [], [], [], nil, 1),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: choice(preferred: false), chapters: row.ultra)
            let r = ultraRig(embedded: row.embedded, feed: row.feed, ultra: ultra)

            await r.sut.load(for: makeItem())

            XCTAssertEqual(r.sut.chapters.map(\.title), row.title, row.name)
            XCTAssertEqual(r.sut.source, row.source, row.name)
            XCTAssertEqual(ultra.ultraChaptersCalls, row.ultraFetches, "\(row.name): Ultra's file is fetched last, and only if it is needed")
            XCTAssertEqual(r.sut.ultraChoice, ultra.choice, "\(row.name): the answer is held whichever source won")
        }
    }

    func test_preferredUltraEmpty_fallsToEmbedded_thenFeed_andDoesNotAskUltraAgain() async {
        let rows: [(name: String, embedded: [Chapter], feed: [Chapter], title: [String], source: UltraSource?)] = [
            ("embedded", chapter("Embedded"), chapter("Feed"), ["Embedded"], .publisher),
            ("feed", [], chapter("Feed"), ["Feed"], .publisher),
            ("nothing", [], [], [], nil),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: choice(preferred: true), chapters: [])
            let r = ultraRig(embedded: row.embedded, feed: row.feed, ultra: ultra)

            await r.sut.load(for: makeItem())

            XCTAssertEqual(r.sut.chapters.map(\.title), row.title, row.name)
            XCTAssertEqual(r.sut.source, row.source, row.name)
            XCTAssertEqual(ultra.ultraChaptersCalls, 1, "\(row.name): a preferred file that came back empty is not fetched a second time at the end")
        }
    }

    func test_noProvider_keepsTodaysOrder() async {
        let rows: [(name: String, embedded: [Chapter], feed: [Chapter], title: [String], source: UltraSource?)] = [
            ("embedded first", chapter("Embedded"), chapter("Feed"), ["Embedded"], .publisher),
            ("then the feed", [], chapter("Feed"), ["Feed"], .publisher),
            ("then nothing", [], [], [], nil),
        ]
        for row in rows {
            let r = ultraRig(embedded: row.embedded, feed: row.feed, ultra: nil)

            await r.sut.load(for: publisherItem())

            XCTAssertEqual(r.sut.chapters.map(\.title), row.title, row.name)
            XCTAssertEqual(r.sut.source, row.source, row.name)
            XCTAssertNil(r.sut.ultraChoice, row.name)
            XCTAssertNil(r.sut.sourceSwitch(for: publisherItem()), "\(row.name): no provider, no switch")
        }
    }

    /// The `test_defaultInit_wiresRealFeedProvider` pattern: through the coordinator's own entry point, the fake's witness is the
    /// method that runs (a witness that does not match the protocol resolves to nothing and never runs).
    func test_theCoordinatorCallsTheFakesWitness() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(ultra: ultra)

        await r.sut.load(for: makeItem())

        XCTAssertEqual(ultra.choiceCalls, 1, "one ask per resolution")
        XCTAssertEqual(ultra.ultraChaptersCalls, 1)
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Ultra"], "and the coordinator used what it was told")
    }

    func test_setUltraProvider_holdsTheProviderWeakly() async {
        var ultra: FakeUltra? = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        weak let probe = ultra
        let sut = ChapterCoordinator(embedded: FakeEmbedded(result: chapter("Embedded")), feed: FakeFeed(result: []))
        sut.setUltraProvider(ultra)
        ultra = nil

        XCTAssertNil(probe, "the coordinator must not keep the store alive")
        await sut.load(for: makeItem())
        XCTAssertEqual(sut.chapters.map(\.title), ["Embedded"], "a provider that is gone reads as no provider")
        XCTAssertNil(sut.ultraChoice)
    }

    // MARK: Cold launch

    func test_coldLaunchSeed_withADisabledProvider_fetchesNoUltraFile() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        ultra.isUltraEnabled = false
        let r = ultraRig(embedded: chapter("Embedded"), feed: chapter("Feed"), ultra: ultra)
        let manager = AudioManager()
        manager.currentItem = remoteItem()
        manager.currentPosition = 0

        r.sut.attach(to: manager)
        let seeded = await poll { !r.sut.chapters.isEmpty }

        XCTAssertTrue(seeded, "the seed still resolves the restored item from the publisher's sources")
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Feed"], "undownloaded, so feed only")
        XCTAssertEqual(r.sut.source, .publisher)
        XCTAssertEqual(ultra.ultraChaptersCalls, 0, "a disabled store hands out no choice, so no Ultra file is fetched at launch")
        XCTAssertNil(r.sut.ultraChoice)
    }

    // MARK: Reload and the switch

    func test_reloadForSourceChange_reRunsAResolvedItem_andChooseFlipsTheSource() async {
        let ultra = FakeUltra(choice: choice(preferred: false), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        XCTAssertEqual(r.sut.source, .publisher, "precondition: the publisher's chapters are showing")
        var embeddedCalls = await r.embeddedCalls
        XCTAssertEqual(embeddedCalls, 1, "precondition: one resolution so far")

        await r.sut.choose(.ultra, for: item)

        XCTAssertEqual(ultra.chooseCalls.map(\.source), [.ultra])
        XCTAssertEqual(ultra.chooseCalls.map(\.itemId), [item.id])
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Ultra"], "the item resolved again, now with Ultra first")
        XCTAssertEqual(r.sut.source, .ultra)
        embeddedCalls = await r.embeddedCalls
        XCTAssertEqual(embeddedCalls, 1, "Ultra's answer is final, so the embedded read did not run again")

        await r.sut.choose(.publisher, for: item)

        XCTAssertEqual(ultra.chooseCalls.map(\.source), [.ultra, .publisher])
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"])
        XCTAssertEqual(r.sut.source, .publisher)
        embeddedCalls = await r.embeddedCalls
        XCTAssertEqual(embeddedCalls, 2, "an item that resolved WITH chapters is re-run by a source change, unlike a repeated load")
    }

    func test_reloadForSourceChange_forAnotherItem_isInert() async {
        let ultra = FakeUltra(choice: choice(preferred: false))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        await r.sut.load(for: makeItem(id: "A"))
        let asked = ultra.choiceCalls

        await r.sut.reloadForSourceChange(for: makeItem(id: "B"))

        XCTAssertEqual(ultra.choiceCalls, asked, "the loaded item is A")
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"])
    }

    /// The attempt a reload replaces is cancelled, and its late answer must not land over the fresh one (the A -> B -> A shape,
    /// within one item).
    func test_reloadForSourceChange_whileLoading_cancelsTheStaleAttempt_andOnlyTheFreshOneLands() async {
        let embedded = ControllableEmbedded()
        await embedded.block("A")
        let ultra = FakeUltra(choice: choice(preferred: false))
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        sut.setUltraProvider(ultra)
        let item = makeItem(id: "A")

        let first = Task { await sut.load(for: item) }
        guard await assertReached(1, on: embedded) else { return }
        let reload = Task { await sut.reloadForSourceChange(for: item) }
        guard await assertReached(2, on: embedded) else { return }

        await embedded.resolveCall(1, with: chapter("Fresh"))
        await reload.value
        await embedded.resolveCall(0, with: chapter("Stale"))
        await first.value

        XCTAssertEqual(sut.chapters.map(\.title), ["Fresh"], "the replaced attempt's late answer is discarded")
        XCTAssertEqual(sut.source, .publisher)
    }

    func test_sourceSwitch_isNil_withOneSource_andListsUltraThenPublisher_withBoth() async throws {
        // (name, the Ultra answer, whether the item gives the publisher chapters, expected switch)
        let rows: [(name: String, choice: UltraChapterChoice?, item: QueueItem, expectsSwitch: Bool)] = [
            ("Ultra only", choice(preferred: true), makeItem(), false),
            ("publisher only", nil, publisherItem(), false),
            ("neither", nil, makeItem(), false),
            ("both", choice(preferred: true), publisherItem(), true),
            ("both, Ultra not preferred", choice(preferred: false), publisherItem(), true),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: row.choice, chapters: chapter("Ultra"))
            let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
            await r.sut.load(for: row.item)

            let model = r.sut.sourceSwitch(for: row.item)

            XCTAssertEqual(model != nil, row.expectsSwitch, row.name)
            guard row.expectsSwitch else { continue }
            let shown = try XCTUnwrap(model, row.name)
            XCTAssertEqual(shown.available, [.ultra, .publisher], "\(row.name): Ultra first")
            XCTAssertEqual(shown.selected, r.sut.source, "\(row.name): the switch shows what the chapters hold")
            XCTAssertNil(r.sut.sourceSwitch(for: makeItem(id: "another")), "\(row.name): only the loaded item has a switch")
            XCTAssertNil(r.sut.sourceSwitch(for: nil), row.name)
        }
    }

    func test_sourceSwitch_onChoose_picksForTheItem() async throws {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        let model = try XCTUnwrap(r.sut.sourceSwitch(for: item))
        XCTAssertEqual(model.selected, .ultra, "precondition: Ultra is showing")

        model.onChoose(.publisher)
        let flipped = await poll { r.sut.source == .publisher }

        XCTAssertTrue(flipped, "the pick reloads the item with the publisher first")
        XCTAssertEqual(ultra.chooseCalls.map(\.source), [.publisher])
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"])
    }

    func test_clearingTheItem_orSwitchingItems_clearsTheSourceTheChoiceAndThePublisherFlag() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem(id: "A")

        await r.sut.load(for: item)
        XCTAssertEqual(r.sut.source, .ultra, "precondition")
        XCTAssertNotNil(r.sut.ultraChoice, "precondition")
        XCTAssertTrue(r.sut.publisherHasChapters, "precondition")

        // A cross-item switch clears them before the new item's answer arrives.
        ultra.parkNextChoice()
        let loadB = Task { await r.sut.load(for: makeItem(id: "B")) }
        let parked = await poll { ultra.choiceCalls == 2 }
        XCTAssertTrue(parked, "precondition: B's load is waiting on Ultra")
        XCTAssertNil(r.sut.source, "a cross-item switch clears the source")
        XCTAssertNil(r.sut.ultraChoice)
        XCTAssertFalse(r.sut.publisherHasChapters)
        ultra.releaseChoice()
        await loadB.value

        await r.sut.load(for: publisherItem(id: "C"))
        XCTAssertNotNil(r.sut.source, "precondition")
        await r.sut.load(for: nil)
        XCTAssertNil(r.sut.source, "an item that becomes nil clears the source")
        XCTAssertNil(r.sut.ultraChoice)
        XCTAssertFalse(r.sut.publisherHasChapters)
    }

    // MARK: publisherHasChapters

    private func sourceText(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    /// The text between the braces of the declaration that starts with `signature`, found by counting braces, with whole-line
    /// comments dropped so a comment never hides or fakes a statement.
    private func body(of signature: String, in text: String) throws -> String {
        let start = try XCTUnwrap(text.range(of: signature), "no `\(signature)` in the source")
        let open = try XCTUnwrap(text[start.lowerBound...].firstIndex(of: "{"), "`\(signature)` has no body")
        var depth = 0
        var index = open
        while index < text.endIndex {
            if text[index] == "{" { depth += 1 }
            if text[index] == "}" {
                depth -= 1
                if depth == 0 {
                    return String(text[text.index(after: open)..<index]).split(separator: "\n", omittingEmptySubsequences: false)
                        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
                }
            }
            index = text.index(after: index)
        }
        XCTFail("`\(signature)` is not closed")
        return ""
    }

    /// A static call cannot be counted through the feed fake, so this reads the source: the resolver's `publisherHasChapters(` runs
    /// once, in the path `apply` takes at the end of a resolution, and neither the position tick nor the switch calls it.
    func test_publisherHasChapters_isComputedOncePerResolution() throws {
        let file = try sourceText("YourPods/YourPods/State/ChapterCoordinator.swift")
        let code = file.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        let call = "UltraSourceResolver.publisherHasChapters("
        XCTAssertEqual(code.components(separatedBy: call).count - 1, 1, "the resolver's rule is evaluated at exactly one site")
        XCTAssertTrue(code.contains("private(set) var publisherHasChapters"), "and its result is stored, not recomputed on read")
        XCTAssertTrue(try body(of: "private func apply(", in: file).contains(call), "that site is the resolution's `apply`")
        let tick = try body(of: "func updatePosition(", in: file)
        XCTAssertTrue(tick.contains("setCurrentIndex"), "the scan found the position tick")
        XCTAssertFalse(tick.contains("publisherHasChapters"), "nothing about the publisher runs per tick")
        let switchBody = try body(of: "func sourceSwitch(for", in: file)
        XCTAssertTrue(switchBody.contains("UltraSourceSwitchModel("), "the scan found the switch")
        XCTAssertFalse(switchBody.contains(call), "the switch reads the stored flag")
    }

    func test_publisherHasChapters_followsTheItemsFields_andWhatTheResolutionFound() async {
        var described = makeItem()
        described.episodeDescription = "Notes\n00:00 Intro\n12:30 The interview\n"
        var withUrl = makeItem()
        withUrl.chaptersUrl = "https://e.g/chapters.json"
        // (name, item, embedded, feed, expected). The feed fake answers [] throughout, so the flag comes from the item's own fields
        // or from the embedded chapters; Ultra is not preferred, so it never gets ahead of the publisher's.
        let rows: [(name: String, item: QueueItem, embedded: [Chapter], feed: [Chapter], expected: Bool)] = [
            ("two timestamps in the description", described, [], [], true),
            ("a chapters file the feed could not read", withUrl, [], [], true),
            ("embedded chapters win, so the publisher has some", makeItem(), chapter("Embedded"), [], true),
            ("nothing from the publisher", makeItem(), [], [], false),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: choice(preferred: false), chapters: chapter("Ultra"))
            let r = ultraRig(embedded: row.embedded, feed: row.feed, ultra: ultra)

            await r.sut.load(for: row.item)

            XCTAssertEqual(r.sut.publisherHasChapters, row.expected, row.name)
        }
    }

    // MARK: A files change

    func test_resultsArrivingForTheLoadedItem_reloadsToUltra_whenWanted() async {
        let rows: [(name: String, embedded: [Chapter], answer: UltraChapterChoice, title: [String], source: UltraSource?)] = [
            ("preferred, over publisher chapters", chapter("Embedded"), choice(preferred: true), ["Ultra"], .ultra),
            ("not preferred, but nothing is showing", [], choice(preferred: false), ["Ultra"], .ultra),
        ]
        for row in rows {
            let ultra = FakeUltra()
            let r = ultraRig(embedded: row.embedded, ultra: ultra)
            let item = makeItem()
            await r.sut.load(for: item)
            XCTAssertEqual(r.sut.source, row.embedded.isEmpty ? nil : .publisher, "\(row.name): precondition")
            ultra.choice = row.answer
            ultra.chapters = chapter("Ultra")

            await r.sut.ultraFilesChanged(currentItem: item)

            XCTAssertEqual(r.sut.chapters.map(\.title), row.title, row.name)
            XCTAssertEqual(r.sut.source, row.source, row.name)
            XCTAssertEqual(r.sut.ultraChoice, row.answer, row.name)
        }
    }

    func test_anUnrelatedFilesChange_withTheSameAnswer_doesNotReload() async {
        // Every row ends resolved with the answer the fake gives again. The hook runs twice; no source is read again.
        let rows: [(name: String, answer: UltraChapterChoice?, embedded: [Chapter], ultraFile: [Chapter])] = [
            ("publisher chapters, no Ultra file", nil, chapter("Embedded"), []),
            ("publisher chapters, Ultra not preferred", choice(preferred: false), chapter("Embedded"), chapter("Ultra")),
            ("preferred Ultra file that came back empty", choice(preferred: true), chapter("Embedded"), []),
            ("nothing anywhere, Ultra not preferred", choice(preferred: false), [], []),
            ("Ultra showing", choice(preferred: true), chapter("Embedded"), chapter("Ultra")),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: row.answer, chapters: row.ultraFile)
            let r = ultraRig(embedded: row.embedded, ultra: ultra)
            let item = makeItem()
            await r.sut.load(for: item)
            let embeddedBefore = await r.embeddedCalls
            let feedBefore = await r.feedCalls
            let fetchesBefore = ultra.ultraChaptersCalls
            let shownBefore = r.sut.chapters.map(\.title)

            await r.sut.ultraFilesChanged(currentItem: item)
            await r.sut.ultraFilesChanged(currentItem: item)

            let embeddedAfter = await r.embeddedCalls
            let feedAfter = await r.feedCalls
            XCTAssertEqual(embeddedAfter, embeddedBefore, "\(row.name): the embedded (AVAsset) read did not run again")
            XCTAssertEqual(feedAfter, feedBefore, "\(row.name): nor the feed chain")
            XCTAssertEqual(ultra.ultraChaptersCalls, fetchesBefore, "\(row.name): nor Ultra's file")
            XCTAssertEqual(r.sut.chapters.map(\.title), shownBefore, row.name)
        }
    }

    func test_ultraEnded_whileShowingUltra_reloadsToThePublisher() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        XCTAssertEqual(r.sut.source, .ultra, "precondition")
        ultra.isUltraEnabled = false

        await r.sut.ultraFilesChanged(currentItem: item)

        XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"], "Ultra's chapters go with Ultra")
        XCTAssertEqual(r.sut.source, .publisher)
        XCTAssertNil(r.sut.ultraChoice)
        XCTAssertNil(r.sut.sourceSwitch(for: item), "and so does the switch")
    }

    func test_EDGE_aClientReinstall_keepsUltraChapters() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        XCTAssertEqual(r.sut.source, .ultra, "precondition")
        let embeddedBefore = await r.embeddedCalls
        // `disable()` then `reevaluate()`: the store is enabled again, and its rows are not re-read yet.
        ultra.choice = nil

        await r.sut.ultraFilesChanged(currentItem: item)

        XCTAssertEqual(r.sut.chapters.map(\.title), ["Ultra"], "an enabled store keeps the chapters it already handed out")
        XCTAssertEqual(r.sut.source, .ultra)
        let embeddedAfter = await r.embeddedCalls
        XCTAssertEqual(embeddedAfter, embeddedBefore)
        XCTAssertNotNil(r.sut.ultraChoice, "and the switch stays")
    }

    /// Chapter URLs are content-addressed, so a regenerated result arrives as a new URL. Showing Ultra's
    /// chapters must not keep the old ones up until the item changes.
    func test_ultraFilesChanged_whileShowingUltrasChapters_reloadsWhenTheChaptersFileMoved() async {
        let ultra = FakeUltra(choice: choice(preferred: true, file: "u1"), chapters: chapter("U1"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        XCTAssertEqual(r.sut.chapters.map(\.title), ["U1"], "precondition")
        ultra.choice = choice(preferred: true, file: "u2")      // content-addressed: new chapters, new URL
        ultra.chapters = chapter("U2")

        await r.sut.ultraFilesChanged(currentItem: item)

        XCTAssertEqual(r.sut.chapters.map(\.title), ["U2"])
        XCTAssertEqual(ultra.fetchedURLs.last, "https://cdn.yourpods.app/chapters/u2.json")
        XCTAssertEqual(r.sut.source, .ultra)
    }

    func test_aChoiceThatAppears_notPreferred_showsTheSwitch_withoutAReload() async throws {
        let ultra = FakeUltra()
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        XCTAssertNil(r.sut.sourceSwitch(for: item), "precondition: one source")
        let embeddedBefore = await r.embeddedCalls
        ultra.choice = choice(preferred: false)

        await r.sut.ultraFilesChanged(currentItem: item)

        let embeddedAfter = await r.embeddedCalls
        XCTAssertEqual(embeddedAfter, embeddedBefore, "no reload: the publisher's chapters keep showing")
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"])
        XCTAssertEqual(ultra.ultraChaptersCalls, 0)
        let model = try XCTUnwrap(r.sut.sourceSwitch(for: item), "but the listener can now choose")
        XCTAssertEqual(model.selected, .publisher)
        XCTAssertEqual(model.available, [.ultra, .publisher])

        // And the other way: the choice going away takes the switch with it, again without a reload.
        ultra.choice = nil
        await r.sut.ultraFilesChanged(currentItem: item)
        XCTAssertNil(r.sut.sourceSwitch(for: item))
        let embeddedEnd = await r.embeddedCalls
        XCTAssertEqual(embeddedEnd, embeddedBefore)
    }

    func test_ultraFilesChanged_forAnotherItem_doesNothing() async {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        await r.sut.load(for: makeItem(id: "A"))
        ultra.isUltraEnabled = false
        let asked = ultra.choiceCalls

        await r.sut.ultraFilesChanged(currentItem: makeItem(id: "B"))
        await r.sut.ultraFilesChanged(currentItem: nil)

        XCTAssertEqual(ultra.choiceCalls, asked, "the provider is not even asked")
        XCTAssertEqual(r.sut.source, .ultra, "and A is as it was")
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Ultra"])
    }

    /// The hook can land while the item's own load is still running: it waits for that load, and if the load turned out to be a
    /// switch to another item, it has nothing to do.
    func test_ultraFilesChanged_whileALoadRuns_waitsForIt_thenChecksTheItemAgain() async {
        let embedded = ControllableEmbedded()
        await embedded.block("A")
        await embedded.block("B")
        let ultra = FakeUltra(choice: choice(preferred: false))
        let sut = ChapterCoordinator(embedded: embedded, feed: FakeFeed(result: []))
        sut.setUltraProvider(ultra)

        let loadA = Task { await sut.load(for: makeItem(id: "A")) }
        guard await assertReached(1, on: embedded) else { return }
        let hook = Task { await sut.ultraFilesChanged(currentItem: makeItem(id: "A")) }
        for _ in 0..<200 { await Task.yield() }
        let loadB = Task { await sut.load(for: makeItem(id: "B")) }
        guard await assertReached(2, on: embedded) else { return }
        let askedByLoads = ultra.choiceCalls

        await embedded.resolveCall(0, with: [])
        await loadA.value
        await hook.value
        await embedded.resolveCall(1, with: chapter("B-chapter"))
        await loadB.value

        XCTAssertEqual(ultra.choiceCalls, askedByLoads, "the hook was for A, and the loaded item became B while it waited")
        XCTAssertEqual(sut.chapters.map(\.title), ["B-chapter"])
    }

    /// The ask can take a request; a load that begins and lands in that time holds a fresher answer than the one the hook is about to
    /// act on, and the hook must leave it alone.
    func test_ultraFilesChanged_whenALoadLandsWhileUltraAnswers_leavesTheFresherAnswerAlone() async {
        let ultra = FakeUltra()
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        let item = publisherItem()
        await r.sut.load(for: item)
        ultra.choice = choice(preferred: false, file: "stale")
        ultra.parkNextChoice()
        let hook = Task { await r.sut.ultraFilesChanged(currentItem: item) }
        let parked = await poll { ultra.choiceCalls == 2 }
        XCTAssertTrue(parked, "precondition: the hook is waiting on Ultra")

        // Meanwhile the item resolves again and learns the newer answer.
        ultra.choice = choice(preferred: false, file: "fresh")
        await r.sut.reloadForSourceChange(for: item)
        XCTAssertEqual(r.sut.ultraChoice, choice(preferred: false, file: "fresh"), "precondition")
        ultra.releaseChoice()
        await hook.value

        XCTAssertEqual(r.sut.ultraChoice, choice(preferred: false, file: "fresh"), "the answer the hook was given is older than the one held")
    }

    // MARK: Cancellation

    func test_aLoadCancelledWhileUltraIsAnswering_readsNoLaterSource_andTheNextLoadStartsFresh() async {
        // (name, how the fake parks the call, when the load is parked there, how it is released, files fetched by the cancelled load)
        let rows: [(name: String, hold: (FakeUltra) -> Void, parked: (FakeUltra) -> Bool, release: (FakeUltra) -> Void, fetches: Int)] = [
            ("the choice", { $0.parkNextChoice() }, { $0.choiceCalls == 1 }, { $0.releaseChoice() }, 0),
            ("the preferred file", { $0.holdChapters = true }, { $0.ultraChaptersCalls == 1 }, { $0.holdChapters = false }, 1),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: choice(preferred: true), chapters: [])
            let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
            let item = makeItem()
            row.hold(ultra)

            let load = Task { await r.sut.load(for: item) }
            guard await poll(until: { row.parked(ultra) }) else { XCTFail("\(row.name): the load never reached Ultra"); row.release(ultra); return }
            load.cancel()
            row.release(ultra)
            await load.value

            let embeddedCalls = await r.embeddedCalls
            let feedCalls = await r.feedCalls
            XCTAssertEqual(ultra.ultraChaptersCalls, row.fetches, "\(row.name): a cancelled load fetches no file it had not already asked for")
            XCTAssertEqual(embeddedCalls, 0, "\(row.name): a cancelled load starts no embedded (AVAsset) read")
            XCTAssertEqual(feedCalls, 0, "\(row.name): nor a feed fetch")
            XCTAssertTrue(r.sut.chapters.isEmpty, row.name)

            await r.sut.load(for: item)
            XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"], "\(row.name): the aborted attempt left the item free to load, not stuck loading")
        }
    }

    /// Ultra's file is the last resort, fetched after the feed. A load cancelled while it waits on the feed goes no further.
    func test_aLoadCancelledDuringTheFeed_doesNotFetchUltraAsALastResort() async {
        let ultra = FakeUltra(choice: choice(preferred: false), chapters: chapter("Ultra"))
        let r = ultraRig(ultra: ultra)
        await r.feed.parkNextCall()

        let load = Task { await r.sut.load(for: makeItem()) }
        var spins = 0
        while await !r.feed.isParked, spins < 10_000 {
            spins += 1
            await Task.yield()
        }
        let parked = await r.feed.isParked
        XCTAssertTrue(parked, "precondition: the load is waiting on the feed")
        load.cancel()
        await r.feed.release()
        await load.value

        XCTAssertEqual(ultra.ultraChaptersCalls, 0, "a cancelled load fetches no last-resort file")
        XCTAssertTrue(r.sut.chapters.isEmpty)
        await r.sut.load(for: makeItem())
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Ultra"], "and the item is free to load again")
    }

    // MARK: A reload keeps the current chapter

    /// Three chapters at 0, 60 and 120 s whose titles say which source they came from.
    private func chaptersTitled(_ prefix: String) -> [Chapter] {
        [Chapter(startTime: 0, title: "\(prefix)1"), Chapter(startTime: 60, title: "\(prefix)2"), Chapter(startTime: 120, title: "\(prefix)3")]
    }

    /// `apply` resets the current chapter, and the position tick that would set it again may be a long time off (paused) or up to half
    /// a second away (playing). A reload that was not asked for by a play or a seek therefore re-reads the position itself, as
    /// `pollPosition` does after a load: the lock-screen art never reverts to the episode art for a chapter that is still current.
    func test_aSameItemReload_keepsTheCurrentChapter_withoutWaitingForATick() async throws {
        // (name, Ultra's answer before the change, what changes, the chapter that is current after it)
        let rows: [(name: String, initial: UltraChapterChoice?, change: (ChapterCoordinator, FakeUltra, QueueItem) async -> Void,
                    before: String, after: String)] = [
            ("the listener picks Ultra", choice(preferred: false),
             { sut, _, item in await sut.choose(.ultra, for: item) }, "E2", "U2"),
            ("Ultra's results arrive and Ultra is wanted", nil,
             { [self] sut, ultra, item in ultra.choice = choice(preferred: true); await sut.ultraFilesChanged(currentItem: item) }, "E2", "U2"),
            ("Ultra ends while its chapters show", choice(preferred: true),
             { sut, ultra, item in ultra.isUltraEnabled = false; await sut.ultraFilesChanged(currentItem: item) }, "U2", "E2"),
        ]
        for row in rows {
            let ultra = FakeUltra(choice: row.initial, chapters: chaptersTitled("U"))
            let r = ultraRig(embedded: chaptersTitled("E"), ultra: ultra)
            let manager = AudioManager()
            r.sut.attach(to: manager)
            let item = publisherItem()
            manager.currentItem = item
            manager.currentPosition = 90
            await r.sut.load(for: item)
            r.sut.updatePosition(90)   // the one tick; nothing after this one
            XCTAssertEqual(r.sut.currentChapter?.title, row.before, "\(row.name): precondition")
            var fired: [String?] = []
            r.sut.onChapterChanged = { fired.append($0?.title) }

            await row.change(r.sut, ultra, item)

            XCTAssertEqual(r.sut.currentChapter?.title, row.after, "\(row.name): the chapter at 90 s comes from the new chapters")
            let last = try XCTUnwrap(fired.last, "\(row.name): the reload announced nothing")
            XCTAssertEqual(last, row.after, "\(row.name): the last announcement is the current chapter, not 'none'")
        }
    }

    /// The position is the audio manager's current item's. While another item is current (`playEpisode` assigns it early, before
    /// `onItemChanged` fires), that position is not this item's, so nothing is seeded from it.
    func test_aSameItemReload_doesNotSeedFromAnotherItemsPosition() async {
        let ultra = FakeUltra(choice: choice(preferred: false), chapters: chaptersTitled("U"))
        let r = ultraRig(embedded: chaptersTitled("E"), ultra: ultra)
        let manager = AudioManager()
        r.sut.attach(to: manager)
        let item = publisherItem(id: "A")
        manager.currentItem = item
        manager.currentPosition = 90
        await r.sut.load(for: item)
        r.sut.updatePosition(90)
        XCTAssertEqual(r.sut.currentChapter?.title, "E2", "precondition")
        manager.currentItem = makeItem(id: "B")
        manager.currentPosition = 130

        await r.sut.choose(.ultra, for: item)

        XCTAssertEqual(r.sut.chapters.map(\.title), ["U1", "U2", "U3"], "the reload itself ran for A")
        XCTAssertNil(r.sut.currentChapter, "B's 130 s is not a position in A")
    }

    // MARK: Remote embedded reads

    /// A restored, undownloaded item must not trigger HTTP range reads of its audio at launch, and a files change at launch is
    /// still launch. The preferred Ultra answer comes back empty, so the chain reaches the embedded step.
    func test_EDGE_ultraFilesChangedAtLaunch_forARestoredRemoteItem_performsNoRemoteEmbeddedRead() async {
        let ultra = FakeUltra()
        let r = ultraRig(embedded: chapter("Embedded"), feed: chapter("Feed"), ultra: ultra)
        let item = remoteItem()
        await r.sut.load(for: item, allowRemoteEmbeddedRead: false)   // the cold-launch seed
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Feed"], "precondition: seeded from the feed")
        ultra.choice = choice(preferred: true)
        ultra.chapters = []

        await r.sut.ultraFilesChanged(currentItem: item)

        XCTAssertEqual(ultra.ultraChaptersCalls, 1, "precondition: the reload ran and asked Ultra's file first")
        let embeddedCalls = await r.embeddedCalls
        XCTAssertEqual(embeddedCalls, 0, "the reload keeps the seed's opt-out: no remote embedded read for a restored item that is not playing")
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Feed"])
    }

    func test_ultraFilesChanged_afterPlayAskedForTheItem_mayReadTheRemoteEmbedded() async {
        let ultra = FakeUltra()
        let r = ultraRig(embedded: chapter("Embedded"), feed: chapter("Feed"), ultra: ultra)
        let item = remoteItem()
        await r.sut.load(for: item, allowRemoteEmbeddedRead: false)   // the seed resolves from the feed and is terminal
        await r.sut.load(for: item)                                   // Play: a no-op for chapters, but the item is now playing
        let beforeChange = await r.embeddedCalls
        XCTAssertEqual(beforeChange, 0, "precondition: Play did not re-run a resolved item")
        ultra.choice = choice(preferred: true)
        ultra.chapters = []

        await r.sut.ultraFilesChanged(currentItem: item)

        let embeddedCalls = await r.embeddedCalls
        XCTAssertEqual(embeddedCalls, 1, "once the item is playing the reload reads the embedded chapters, as the play path does")
        XCTAssertEqual(r.sut.chapters.map(\.title), ["Embedded"])
    }

    // MARK: The thumbs under Ultra's chapters

    private static let chaptersTarget = UltraVoteTarget(feedUrl: "https://feeds.example.com/show.xml", guid: "guid-1", enclosureUrl: nil,
                                                        generation: 1, kind: .chapters)

    /// Review Focus 6. The players' chapter sheets are rebuilt on every playback tick, so they read a stored, tracked target: it
    /// follows the provider (a 403 that closes ratings, a read that opens them) with no new chapter resolution, it is there only
    /// while Ultra's chapters are the ones loaded, and it goes with the item.
    func test_theChaptersThumbsTarget_isTrackedForUltrasChaptersOnly_andFollowsTheProviderWithoutAResolution() async throws {
        let ultra = FakeUltra(choice: choice(preferred: true), chapters: chapter("Ultra"))
        ultra.rating.target = Self.chaptersTarget
        let suite = "ChapterCoordinatorTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let book = UltraVoteBook(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), account: { nil })
        ultra.voteBook = book
        let r = ultraRig(embedded: chapter("Embedded"), ultra: ultra)
        XCTAssertNil(r.sut.ultraRatingTarget, "nothing loaded")
        XCTAssertTrue(r.sut.ultraVoteBook === book, "the book comes through the provider")

        await r.sut.load(for: makeItem())
        XCTAssertEqual(r.sut.source, .ultra, "precondition")
        XCTAssertEqual(r.sut.ultraRatingTarget, Self.chaptersTarget)

        let choicesBefore = ultra.choiceCalls
        ultra.rating.target = nil                                   // a 403 ratings_closed, or Ultra ending
        let closed = await poll { r.sut.ultraRatingTarget == nil }
        XCTAssertTrue(closed, "the thumbs went with the provider's answer")
        ultra.rating.target = Self.chaptersTarget                   // a later read says ratingsOpen
        let reopened = await poll { r.sut.ultraRatingTarget == Self.chaptersTarget }
        XCTAssertTrue(reopened, "and came back with it")
        XCTAssertEqual(ultra.choiceCalls, choicesBefore, "no chapter resolution ran for either")

        await r.sut.load(for: nil)
        XCTAssertNil(r.sut.ultraRatingTarget, "the item went, and its thumbs with it")

        // The publisher's chapters on screen: no chapters thumbs, and the provider is not asked.
        let publisherFirst = FakeUltra(choice: choice(preferred: false), chapters: chapter("Ultra"))
        publisherFirst.rating.target = Self.chaptersTarget
        let p = ultraRig(embedded: chapter("Embedded"), ultra: publisherFirst)
        await p.sut.load(for: makeItem())
        XCTAssertEqual(p.sut.source, .publisher, "precondition")
        XCTAssertNil(p.sut.ultraRatingTarget)
        XCTAssertEqual(publisherFirst.ratingTargetCalls, 0)
    }

    /// Asked once per resolution and never on a tick: `updatePosition` is a hot path (`UltraHotPathGuardTests`).
    func test_theChaptersThumbsTarget_isTrackedOncePerResolution_andNeverPerTick() async throws {
        let ultra = FakeUltra(choice: choice(preferred: true),
                              chapters: [Chapter(startTime: 0, title: "A"), Chapter(startTime: 60, title: "B")])
        ultra.rating.target = Self.chaptersTarget
        let r = ultraRig(ultra: ultra)
        await r.sut.load(for: makeItem())
        XCTAssertEqual(ultra.ratingTargetCalls, 1, "one tracked read for the resolution")
        for second in stride(from: 0.0, through: 120, by: 0.5) { r.sut.updatePosition(second) }
        for _ in 0..<50 { _ = r.sut.ultraRatingTarget }
        XCTAssertEqual(ultra.ratingTargetCalls, 1, "a tick, or a read of the target, asks the provider nothing")

        let file = try sourceText("YourPods/YourPods/State/ChapterCoordinator.swift")
        let code = file.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertEqual(code.components(separatedBy: "chaptersRating.track").count - 1, 1, "tracked at one site")
        XCTAssertTrue(try body(of: "private func trackChaptersRating(", in: file).contains("chaptersRating.track"))
        XCTAssertTrue(try body(of: "private func apply(", in: file).contains("trackChaptersRating(for: item)"), "started by the resolution")
        XCTAssertTrue(try body(of: "private func clearResolution(", in: file).contains("chaptersRating.stop()"), "stopped when the item goes")
        for signature in ["func updatePosition(", "func sourceSwitch(for"] {
            let text = try body(of: signature, in: file)
            XCTAssertFalse(text.contains("chaptersRating") || text.contains("ultraRatingTarget") || text.contains("ratingTarget("),
                           "`\(signature)` reads no thumbs target")
        }
    }
}
