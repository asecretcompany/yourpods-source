import XCTest
import SwiftData
import os
@testable import YourPods

/// The Ultra example the "Get started" card opens in the app: which showcase episode it opens,
/// when the in-app route exists at all (only for a followed showcase podcast, and never without a YourPods client), and how the card
/// leaves a Home shown in the hidden-destination sheet. Pure values and `NavigationState`, plus the library lookup against an
/// in-memory SwiftData store; no network and no real time.
@MainActor
final class GetStartedExampleTests: XCTestCase {

    private static let showcaseUrl = "https://feeds.example.com/showcase.xml"
    private static let showcase = UltraShowcaseFeed(feedUrl: showcaseUrl, title: "Showcase Show")

    // MARK: - The newest ready episode

    func test_newestReadyGuid() {
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let newest = Date(timeIntervalSince1970: 3_000)
        let table: [(why: String, candidates: [(guid: String, published: Date?)], ready: Set<String>, expected: String?)] = [
            ("the newest ready one wins", [("a", older), ("b", newer)], ["a", "b"], "b"),
            ("a newer episode that is not ready is skipped", [("a", older), ("b", newest)], ["a"], "a"),
            ("a missing date sorts oldest", [("a", nil), ("b", older)], ["a", "b"], "b"),
            ("only missing dates: the smallest guid", [("b", nil), ("a", nil)], ["a", "b"], "a"),
            ("a tie goes to the smallest guid", [("c", newer), ("a", newer), ("b", older)], ["a", "b", "c"], "a"),
            ("nothing ready", [("a", newer), ("b", newest)], [], nil),
            ("no candidates", [], ["a"], nil),
        ]
        for row in table {
            XCTAssertEqual(GetStartedExample.newestReadyGuid(row.candidates, ready: row.ready), row.expected, row.why)
        }
    }

    // MARK: - When the example opens in the app

    /// Ultra results draw only on library episodes, so the example opens in the app only when the showcase podcast is followed,
    /// matched by feed key, and the card then uses the library's own spelling of the address.
    func test_followedShowcase_matchesByFeedKey_andAnswersTheLibraryPodcast() {
        let followed = Podcast(url: "HTTPS://Feeds.Example.com/showcase.xml/", title: "Showcase Show")
        let other = Podcast(url: "https://feeds.example.com/other.xml", title: "Other")

        XCTAssertTrue(GetStartedExample.followedShowcase(Self.showcase, in: [other, followed]) === followed,
                      "a differently spelled address of the same feed is the followed showcase")
        XCTAssertNil(GetStartedExample.followedShowcase(Self.showcase, in: [other]), "not followed: the web example")
        XCTAssertNil(GetStartedExample.followedShowcase(nil, in: [other, followed]), "no showcase this session: the web example")
        XCTAssertNil(GetStartedExample.followedShowcase(UltraShowcaseFeed(feedUrl: "not a feed", title: "X"), in: [other, followed]),
                     "an address with no feed key matches nothing")
    }

    /// The in-app route is decided from `UltraStore.showcaseExample`, which answers nil without a YourPods client whatever list it
    /// holds. So a Vault or own-server listener, whose store has no client, never reaches the in-app path or its feed read.
    func test_inAppExample_isUnreachable_withoutAYourPodsClient() throws {
        let name = "GetStartedExampleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let followed = Podcast(url: Self.showcaseUrl, title: "Showcase Show")
        XCTAssertTrue(GetStartedExample.followedShowcase(Self.showcase, in: [followed]) === followed,
                      "positive control: a followed showcase opens in the app")

        let store = UltraStore(api: { nil }, library: { [] }, isConnected: { true },
                               settingsManager: SettingsManager(defaults: defaults), subscriptionManager: SubscriptionManager(),
                               scheduler: UltraRefreshScheduler(sleep: { _ in throw CancellationError() }), defaults: defaults)
        XCTAssertNil(GetStartedExample.followedShowcase(store.showcaseExample, in: [followed]),
                     "no YourPods client: no in-app example")
    }

    // MARK: - Leaving a modal Home

    /// Home can be the hidden-destination sheet. The root's episode sheet can't present while that sheet is up, so the card closes
    /// it first and the episode opens once it has gone; with Home in a tab it opens at once.
    func test_openingTheExampleEpisode_fromAModalHome_closesTheSheetFirst() {
        let modal = NavigationState()
        modal.publish(visibleDestinations: [.library, .settings])
        modal.go(to: .home)
        XCTAssertEqual(modal.modalDestination, .home, "precondition: Home is presented modally")

        modal.applyClosingModal(.knownEpisode(guid: "g1"))
        XCTAssertNil(modal.modalDestination, "the Home sheet closes")
        XCTAssertNil(modal.deepLinkEpisode, "the episode waits until the Home sheet has gone")
        modal.modalDidDisappear()
        XCTAssertEqual(modal.deepLinkEpisode, GuidSheetItem(id: "g1"), "then the episode opens")
        modal.deepLinkEpisode = nil
        modal.modalDidDisappear()
        XCTAssertNil(modal.deepLinkEpisode, "it opens once")

        let tab = NavigationState()
        tab.publish(visibleDestinations: [.home, .library, .settings])
        tab.selectedTab = .home
        tab.applyClosingModal(.knownEpisode(guid: "g1"))
        XCTAssertEqual(tab.deepLinkEpisode, GuidSheetItem(id: "g1"), "Home in a tab: the episode opens at once")
        XCTAssertNil(tab.modalDestination)
    }

    /// With no ready episode the card opens the podcast's library page: Library is selected and the Home sheet closes, or, when
    /// Library is hidden too, Library takes Home's place in the sheet.
    func test_openingTheExamplePodcast_fromAModalHome_closesTheSheet() {
        let podcast = Podcast(url: Self.showcaseUrl, title: "Showcase Show")

        let libraryVisible = NavigationState()
        libraryVisible.publish(visibleDestinations: [.library, .settings])
        libraryVisible.selectedTab = .settings
        libraryVisible.go(to: .home)
        libraryVisible.navigateToLibraryClosingModal(podcast: podcast)
        XCTAssertEqual(libraryVisible.selectedTab, .library)
        XCTAssertNil(libraryVisible.modalDestination, "the Home sheet closes over the Library tab")
        XCTAssertTrue(libraryVisible.podcastToNavigate === podcast, "Library pushes the podcast's page")

        let libraryHidden = NavigationState()
        libraryHidden.publish(visibleDestinations: [.settings])
        libraryHidden.go(to: .home)
        libraryHidden.navigateToLibraryClosingModal(podcast: podcast)
        XCTAssertEqual(libraryHidden.modalDestination, .library, "a hidden Library takes Home's place in the sheet")
        XCTAssertTrue(libraryHidden.podcastToNavigate === podcast)
    }

    /// A presentation held for a sheet that never reports going must not fire on the next, unrelated sheet's dismissal: presenting a
    /// new hidden destination drops it.
    func test_aHeldEpisode_isDropped_whenAnotherSheetIsPresented() {
        let nav = NavigationState()
        nav.publish(visibleDestinations: [.library, .settings])
        nav.go(to: .home)
        nav.applyClosingModal(.knownEpisode(guid: "g1"))
        XCTAssertNil(nav.modalDestination, "precondition: the Home sheet closed with the episode held")

        nav.go(to: .downloads)
        XCTAssertEqual(nav.modalDestination, .downloads, "precondition: an unrelated sheet")
        nav.modalDidDisappear()
        XCTAssertNil(nav.deepLinkEpisode, "the held episode does not open when the unrelated sheet goes")
    }

    // MARK: - Opening the example in the app

    /// Parks a read until the test lets it go, so a test can act while a tap is in flight.
    @MainActor private final class Gate {
        var waiting: CheckedContinuation<Void, Never>?
        func wait() async { await withCheckedContinuation { waiting = $0 } }
        func release() { waiting?.resume(); waiting = nil }
    }

    @MainActor private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    /// `answers` is what each attempt at the library lookup returns, in order (the last repeats); `attempts` counts them.
    /// `gate` parks `loadFeed`; `lookupGate` parks the first lookup.
    private func steps(ready: Set<String> = ["a", "b"], answers: [NewestLibraryEpisode?] = [.episode(guid: "b")],
                       gate: Gate? = nil, lookupGate: Gate? = nil, attempts: Box<Int>? = nil,
                       live: @escaping @MainActor () -> Bool = { true },
                       asked: (@MainActor (String) -> Void)? = nil) -> GetStartedExampleOpening.Steps {
        GetStartedExampleOpening.Steps(
            loadFeed: { feed in asked?(feed); await gate?.wait() },
            readyGuids: { _ in ready },
            newest: { _ in
                let attempt = attempts?.value ?? 0
                attempts?.value += 1
                if let lookupGate, attempt == 0 { await lookupGate.wait() }
                return answers[min(attempt, answers.count - 1)]
            },
            podcastIsLive: live)
    }

    private func isPage(_ outcome: GetStartedExampleOpening.Outcome) -> Bool {
        if case .page = outcome { return true }
        return false
    }

    /// The lookup answered: that episode opens (and the card marks the step). It answered "none in the library": the page.
    func test_opening_answersTheEpisode_orThePageWhenNoneIsInTheLibrary() async {
        let asked = Box<[String]>([])
        let opening = GetStartedExampleOpening()
        let episode = await opening.open(feedUrl: Self.showcaseUrl, steps: steps(asked: { asked.value.append($0) }))
        XCTAssertEqual(episode, .episode(guid: "b"))
        XCTAssertEqual(asked.value, [Self.showcaseUrl], "the podcast's states are read once, for its own address")
        XCTAssertFalse(opening.isOpening, "done")

        let none = await opening.open(feedUrl: Self.showcaseUrl, steps: steps(answers: [NewestLibraryEpisode.noneInLibrary]))
        XCTAssertTrue(isPage(none), "none in the library: the page, got \(none)")
        let nothingReady = await opening.open(feedUrl: Self.showcaseUrl, steps: steps(ready: []))
        XCTAssertTrue(isPage(nothingReady), "nothing ready: the page, got \(nothingReady)")
    }

    /// An interrupted lookup (a save landed during it) is tried again, and its answer counts.
    func test_opening_retriesAnInterruptedLookup() async {
        let attempts = Box(0)
        let opening = GetStartedExampleOpening()
        let answer = await opening.open(feedUrl: Self.showcaseUrl,
                                        steps: steps(answers: [nil, .episode(guid: "b")], attempts: attempts))
        XCTAssertEqual(answer, .episode(guid: "b"))
        XCTAssertEqual(attempts.value, 2)
    }

    /// Interrupted on every attempt: the newest is unknown, so the page opens (the card marks nothing).
    func test_opening_opensThePage_whenTheLookupIsNeverAnswered() async {
        let attempts = Box(0)
        let opening = GetStartedExampleOpening()
        let answer = await opening.open(feedUrl: Self.showcaseUrl, steps: steps(answers: [nil], attempts: attempts))
        XCTAssertTrue(isPage(answer), "never answered: the page, got \(answer)")
        XCTAssertEqual(attempts.value, 3, "three attempts, as NoteEpisodeLink.resolving makes")
    }

    // MARK: - The library lookup (NoteEpisodeLookup.newestEpisode)

    private func store() throws -> ModelContainer {
        try ModelContainer(for: Podcast.self, Episode.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    /// The newest library episode of this podcast among the ready guids: a newer episode that is not ready is skipped, a ready
    /// guid the library lacks is ignored, a ready guid only another podcast holds is not chosen, and a missing date is oldest.
    func test_newestEpisode_isThisPodcastsNewestReadyLibraryEpisode() async throws {
        let container = try store()
        let context = container.mainContext
        let showcase = Podcast(url: Self.showcaseUrl, title: "Showcase")
        let other = Podcast(url: "https://feeds.example.com/other.xml", title: "Other")
        context.insert(showcase)
        context.insert(other)
        for (guid, day) in [("old", 1.0), ("mid", 2.0), ("notReady", 3.0)] {
            context.insert(Episode(guid: guid, title: guid, pubDate: Date(timeIntervalSince1970: day * 86_400), podcast: showcase))
        }
        context.insert(Episode(guid: "undated", title: "undated", podcast: showcase))
        context.insert(Episode(guid: "otherShowOnly", title: "other show", pubDate: Date(timeIntervalSince1970: 9 * 86_400),
                               podcast: other))
        XCTAssertTrue(context.safeSave())
        let lookup = NoteEpisodeLookup(container: container)

        let answer = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID,
                                                    amongGuids: ["old", "mid", "undated", "otherShowOnly", "absent"])
        XCTAssertEqual(answer, .episode(guid: "mid"))
        let undatedOnly = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID, amongGuids: ["undated", "absent"])
        XCTAssertEqual(undatedOnly, .episode(guid: "undated"), "an undated episode still counts when it is the only one")
        let absent = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID, amongGuids: ["absent", "otherShowOnly"])
        XCTAssertEqual(absent, NewestLibraryEpisode.noneInLibrary, "nothing of this podcast's in the library")
    }

    /// The card opens the episode by guid, and the episode sheet resolves a guid to the earliest-ranked followed show holding it.
    /// So a ready guid that another podcast in the library also holds (a mirrored or premium copy of the feed) is not a candidate:
    /// the newest unshared one wins, and with none left the answer is "none in the library" (the page).
    func test_newestEpisode_skipsAGuidAnotherPodcastAlsoHolds() async throws {
        let container = try store()
        let context = container.mainContext
        let showcase = Podcast(url: Self.showcaseUrl, title: "Showcase")
        let mirror = Podcast(url: "https://feeds.example.com/showcase-premium.xml", title: "Showcase (premium)")
        context.insert(mirror)
        context.insert(showcase)
        context.insert(Episode(guid: "older", title: "older", pubDate: Date(timeIntervalSince1970: 86_400), podcast: showcase))
        context.insert(Episode(guid: "shared", title: "newest", pubDate: Date(timeIntervalSince1970: 5 * 86_400), podcast: showcase))
        context.insert(Episode(guid: "shared", title: "mirror copy", pubDate: Date(timeIntervalSince1970: 5 * 86_400), podcast: mirror))
        XCTAssertTrue(context.safeSave())
        let lookup = NoteEpisodeLookup(container: container)

        let answer = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID, amongGuids: ["older", "shared"])
        XCTAssertEqual(answer, .episode(guid: "older"), "the shared newest is skipped; the next-newest unshared one wins")
        let onlyShared = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID, amongGuids: ["shared"])
        XCTAssertEqual(onlyShared, NewestLibraryEpisode.noneInLibrary, "the only ready guid is shared: none")
    }

    private actor ResultGate {
        private var arrived = false
        private var arrival: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?
        func hold() async {
            await withCheckedContinuation { continuation in
                release = continuation
                arrived = true
                arrival?.resume(); arrival = nil
            }
        }
        func waitForArrival() async {
            if arrived { return }
            await withCheckedContinuation { arrival = $0 }
        }
        func open() { release?.resume(); release = nil }
    }

    /// `PodcastManager.newestLibraryEpisode` gives up (nil, so the caller retries) as `noteEpisodeSnapshot` does: on a save while
    /// it is suspended, on cancellation, and when the podcast is no longer a live subscription; otherwise it answers.
    func test_newestLibraryEpisode_givesUp_onASaveCancellationOrALostPodcast() async throws {
        for action in ["save", "cancel", "unsubscribe", "delete-podcast", "current"] {
            let container = try store()
            let context = container.mainContext
            let showcase = Podcast(url: Self.showcaseUrl, title: "Showcase")
            context.insert(showcase)
            context.insert(Episode(guid: "ready", title: "Ready", pubDate: Date(timeIntervalSince1970: 86_400), podcast: showcase))
            XCTAssertTrue(context.safeSave())
            let manager = PodcastManager(modelContext: context)
            manager.subscriptions = [showcase]
            let gate = ResultGate()
            let lookup = NoteEpisodeLookup(container: container, beforeReturn: { await gate.hold() })
            let showcaseID = showcase.persistentModelID
            let task = Task { await manager.newestLibraryEpisode(inPodcast: showcaseID, amongGuids: ["ready"], using: lookup) }
            await gate.waitForArrival()
            switch action {
            case "save":
                context.insert(Podcast(url: "https://feeds.example.com/unrelated.xml", title: "Unrelated"))
                XCTAssertTrue(context.safeSave())
            case "cancel": task.cancel()
            case "unsubscribe": manager.subscriptions = []
            case "delete-podcast": context.delete(showcase)
            default: break
            }
            await gate.open()
            let result = await task.value
            if action == "current" {
                XCTAssertEqual(result, .episode(guid: "ready"))
            } else {
                XCTAssertNil(result, action)
            }
        }
    }

    func test_newestEpisode_withNothingReady_answersNone_withoutFetching() async throws {
        let container = try store()
        let fetches = OSAllocatedUnfairLock(initialState: 0)
        let lookup = NoteEpisodeLookup(container: container, onFetch: { _ in fetches.withLock { $0 += 1 } })
        let showcase = Podcast(url: Self.showcaseUrl, title: "Showcase")
        container.mainContext.insert(showcase)
        XCTAssertTrue(container.mainContext.safeSave())
        let answer = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID, amongGuids: [])
        XCTAssertEqual(answer, NewestLibraryEpisode.noneInLibrary)
        XCTAssertEqual(fetches.withLock { $0 }, 0)
    }

    /// More ready guids than one `IN` list: the lookup reads them in batches, off the main actor, and still finds the newest.
    func test_newestEpisode_readsInBatches_offTheMainActor() async throws {
        let container = try store()
        let context = container.mainContext
        let showcase = Podcast(url: Self.showcaseUrl, title: "Showcase")
        context.insert(showcase)
        for index in 0..<5 {
            context.insert(Episode(guid: "g\(index)", title: "E\(index)", pubDate: Date(timeIntervalSince1970: Double(index) * 86_400),
                                   podcast: showcase))
        }
        XCTAssertTrue(context.safeSave())
        let fetches = OSAllocatedUnfairLock(initialState: [Bool]())
        let lookup = NoteEpisodeLookup(container: container, onFetch: { main in fetches.withLock { $0.append(main) } })
        let answer = try await lookup.newestEpisode(inPodcast: showcase.persistentModelID,
                                                    amongGuids: ["g0", "g1", "g2", "g3", "g4"], batchSize: 2)
        XCTAssertEqual(answer, .episode(guid: "g4"))
        XCTAssertEqual(fetches.withLock { $0 }, [false, false, false], "three batches of at most two, all off the main actor")
    }

    /// One tap at a time: a second tap while the first is reading is refused, and the button shows the first one working.
    func test_opening_refusesASecondTap_whileTheFirstIsInFlight() async {
        let gate = Gate()
        let opening = GetStartedExampleOpening()
        let first = Task { await opening.open(feedUrl: Self.showcaseUrl, steps: steps(gate: gate)) }
        while gate.waiting == nil { await Task.yield() }
        XCTAssertTrue(opening.isOpening, "the first tap is in flight")
        let second = await opening.open(feedUrl: Self.showcaseUrl, steps: steps())
        XCTAssertEqual(second, .busy)
        gate.release()
        let answer = await first.value
        XCTAssertEqual(answer, .episode(guid: "b"))
        XCTAssertFalse(opening.isOpening)
    }

    /// The listener moved on (the card left the screen, or the card opened one of its own sheets): the read's answer is dropped.
    func test_opening_dropsTheAnswer_whenTheCardLeaves() async {
        let gate = Gate()
        let opening = GetStartedExampleOpening()
        let first = Task { await opening.open(feedUrl: Self.showcaseUrl, steps: steps(gate: gate)) }
        while gate.waiting == nil { await Task.yield() }
        opening.cancel()
        XCTAssertFalse(opening.isOpening, "the button is free again")
        gate.release()
        let answer = await first.value
        guard case .dropped = answer else { return XCTFail("expected dropped, got \(answer)") }
    }

    /// Cancelling a started tap (the card left, or presented its own sheet) cancels its task: no retry runs and
    /// nothing is performed, so no late answer can close a sheet or open an episode.
    /// Two taps in the same pass, before the first task has run: the second is busy at once, and `cancel()` still reaches the
    /// first task, so its late answer is never performed.
    func test_start_twoTapsInOnePass_secondIsBusy_andCancelReachesTheFirst() async {
        let gate = Gate()
        let performed = Box<[GetStartedExampleOpening.Outcome]>([])
        let opening = GetStartedExampleOpening()
        let first = opening.start(feedUrl: Self.showcaseUrl, steps: steps(gate: gate), perform: { performed.value.append($0) })
        opening.start(feedUrl: Self.showcaseUrl, steps: steps(), perform: { performed.value.append($0) })
        XCTAssertEqual(performed.value, [.busy], "the second tap is busy before the first task has run")
        XCTAssertTrue(opening.isOpening, "the first tap is in flight from the moment it starts")
        while gate.waiting == nil { await Task.yield() }
        opening.cancel()
        gate.release()
        await first.value
        XCTAssertEqual(performed.value, [.busy], "the first task was cancelled: its answer is not performed")
    }

    func test_cancel_stopsTheRemainingLookups_andPerformsNothing() async {
        let lookupGate = Gate()
        let attempts = Box(0)
        let performed = Box<GetStartedExampleOpening.Outcome?>(nil)
        let opening = GetStartedExampleOpening()
        let task = opening.start(feedUrl: Self.showcaseUrl,
                                 steps: steps(answers: [nil, .episode(guid: "b")], lookupGate: lookupGate, attempts: attempts),
                                 perform: { performed.value = $0 })
        while lookupGate.waiting == nil { await Task.yield() }
        opening.cancel()
        lookupGate.release()
        await task.value
        XCTAssertEqual(attempts.value, 1, "no retry after the cancel")
        XCTAssertNil(performed.value, "nothing performed after the cancel")
        XCTAssertFalse(opening.isOpening)
    }

    /// A sync during the read can unfollow (and delete) the podcast: then nothing opens.
    func test_opening_dropsTheAnswer_whenThePodcastIsGoneAfterTheRead() async {
        let live = Box(true)
        let gate = Gate()
        let opening = GetStartedExampleOpening()
        let first = Task { await opening.open(feedUrl: Self.showcaseUrl, steps: steps(gate: gate, live: { live.value })) }
        while gate.waiting == nil { await Task.yield() }
        live.value = false
        gate.release()
        let answer = await first.value
        guard case .dropped = answer else { return XCTFail("expected dropped, got \(answer)") }
    }

    // MARK: - Ultra's price for the "later" line

    /// Asked of StoreKit at most once per launch, whatever it answers, however often the card appears.
    func test_ultraPriceForTheLaterLine_isAskedOncePerLaunch_evenWhenStoreKitHasNone() async throws {
        let name = "GetStartedExampleTests.price.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }

        let none = FakeAppStoreClient()
        let store = EntitlementStore(defaults: defaults, appStore: none, channel: .appStore)
        await store.loadLaunchUltraCardPrice()
        await store.loadLaunchUltraCardPrice()
        XCTAssertNil(store.launchUltraCardPrice)
        XCTAssertEqual(none.state.withLock { $0.priceRequests }, [UltraPurchasePolicy.productID],
                       "one request, though StoreKit had no price")

        let priced = FakeAppStoreClient()
        priced.state.withLock { $0.prices[UltraPurchasePolicy.productID] = "$1.00" }
        let pricedStore = EntitlementStore(defaults: defaults, appStore: priced, channel: .appStore)
        await pricedStore.loadLaunchUltraCardPrice()
        await pricedStore.loadLaunchUltraCardPrice()
        XCTAssertEqual(pricedStore.launchUltraCardPrice, "$1.00")
        XCTAssertEqual(priced.state.withLock { $0.priceRequests }.count, 1, "a second appearance does not ask again")
    }

    /// A request the card's task cancelled (the card went away mid-request) is not an answer: the next appearance asks again.
    func test_ultraPriceForTheLaterLine_isNotLatched_byACancelledRequest() async throws {
        let name = "GetStartedExampleTests.cancelledPrice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let client = FakeAppStoreClient()
        let store = EntitlementStore(defaults: defaults, appStore: client, channel: .appStore)

        let cancelled = Task { await store.loadLaunchUltraCardPrice() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(store.launchUltraCardPrice)

        client.state.withLock { $0.prices[UltraPurchasePolicy.productID] = "$1.00" }
        await store.loadLaunchUltraCardPrice()
        XCTAssertEqual(store.launchUltraCardPrice, "$1.00", "asked again after the cancelled request")
    }

    // MARK: - VoiceOver

    /// The web example's button says it opens in the browser; every other button reads its title.
    func test_webExampleButton_saysItOpensInTheBrowser() {
        let web = GetStartedCopy.actionAccessibilityLabel(.openUltraExampleOnWeb)
        XCTAssertTrue(web.contains(GetStartedCopy.actionTitle(.openUltraExampleOnWeb)), web)
        XCTAssertTrue(web.contains(GetStartedCopy.ultraExampleOpensInBrowser), web)
        for action in [GetStartedAction.findPodcasts, .importFromAnotherApp, .openLibrary, .seeHow, .seeExampleInApp, .openUltra] {
            XCTAssertEqual(GetStartedCopy.actionAccessibilityLabel(action), GetStartedCopy.actionTitle(action), "\(action)")
        }
    }
}
