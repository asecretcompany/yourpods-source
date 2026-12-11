import SwiftUI
import os

enum NavigationPublicationReason { case layoutChange, containerChange }

/// Shared navigation state for cross-tab programmatic navigation.
@Observable
final class NavigationState {
    var selectedTab: TabDestination

    init() {
        let startPage = UserDefaults.standard.string(forKey: "defaultStartPage") ?? "home"
        selectedTab = TabDestination.forStartPage(startPage)
    }

    /// Seeds `selectedTab` (and `visibleDestinations`) from the real,
    /// already-known visible tab set at cold launch — used only by
    /// `YourPodsApp`, which can compute that set from `SettingsManager` before
    /// constructing this type.
    ///
    /// This is deliberately a *different* initializer from the plain `init()`
    /// above rather than that one calling `resolvedStartTab` with a default
    /// empty array: `ContentView`'s `.onAppear` publishes `visibleDestinations`
    /// too late for launch (`TabView` has already rendered by then), but
    /// `TabDestination.resolvedStartTab` treats an *empty* `visible` as "the
    /// user hid everything" and falls back to `.settings` — see
    /// `TabDestinationTests.test_resolvedStartTab_returnsSettings_whenNothingIsVisible`.
    /// Calling it with `[]` here would open every cold launch on Settings.
    /// Callers must pass the real set, never a placeholder.
    init(startPage: String, visible: [TabDestination]) {
        selectedTab = TabDestination.resolvedStartTab(startPage: startPage, visible: visible)
        visibleDestinations = visible
    }

    /// Set by the migration flow to trigger profile management after migration.
    var showProfileManagement = false
    /// Message to show in the post-migration alert.
    var migrationAlertMessage: String?

    /// Podcast to navigate to in the Library tab (set by EpisodeDetailSheet podcast link).
    var podcastToNavigate: Podcast?

    /// A Library lens Home asked us to open (set by a section's "See All").
    /// One-shot: `LibraryView` consumes it and clears it, the same shape as
    /// `knownPodcastFeedToOpen`.
    var libraryFilterToApply: LibraryView.LibraryFilter?

    /// Edit › Find on the Mac asked Library to focus its search field. One-shot: `LibraryView`
    /// consumes it through `consumeLibrarySearchRequest`, which clears it and expires a stale one.
    var librarySearchRequested = false
    /// When Edit › Find raised `librarySearchRequested`; nil with no request pending.
    private(set) var librarySearchRequestedAt: Date?

    /// A podcast name Search should look for, set by the import's Can't Add list.
    /// One-shot: `PodcastSearchView` takes it and clears it.
    var searchQueryToApply: String?

    #if os(macOS)
    /// Controls › Open Player waits for the live main scene before changing its sheet binding.
    /// With no window open, the scene will discard this request once it is older than Find's lifetime.
    private(set) var openPlayerRequestedAt: Date?
    #endif

    /// The tabs `ContentView` is actually drawing right now.
    ///
    /// Empty until the first render — `NavigationRoute.route(to:visible:)`
    /// treats that as "visible" so early navigation is not spuriously modal,
    /// and `publish(visibleDestinations:)` below applies the same reading so it
    /// never reconciles `selectedTab` against a set that simply hasn't arrived
    /// yet.
    var visibleDestinations: [TabDestination] = []

    /// A destination presented as a sheet because its tab is hidden. Presenting one drops the requests the closing-modal calls still
    /// hold: if the closed sheet never reported going, they must not fire when this unrelated one goes. (`modalDidDisappear()` takes
    /// the held requests out before it runs them, so one that presents a hidden destination drops none behind it.)
    var modalDestination: TabDestination? {
        didSet {
            if modalDestination != nil, !heldAfterModal.isEmpty {
                Self.logger.notice("⟦NAV⟧ \(self.heldAfterModal.count, privacy: .public) held request(s) dropped: another sheet was presented")
                heldAfterModal = []
            }
        }
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "navigation")

    /// Whether the full player opened from the mini player is on screen. `NowPlayingBar` keeps it in step with its own presentation
    /// (it sets neither `modalDestination` nor an Ultra sheet token), so `UltraNoticeBanner` can hold a notice's clock while the
    /// player covers the root. A plain flag with no store dependency; the banner only reads it.
    var isFullPlayerPresented = false

    /// A tab move `publish` decided on but deliberately did **not** apply.
    ///
    /// `publish` runs from `ContentView`'s `.onChange(of:
    /// settingsManager.navItemsLayout)` — the same value that decides which
    /// children the `TabView` renders. Writing `selectedTab` from inside that
    /// change put the tab set and the selection into one commit, and on the
    /// modal branch a live `.sheet` dismissal as well. The 26.9 crash report is
    /// UIKit running a `_UITabCrossFadeTransition` against a tab bar whose
    /// items are mid-rebuild, tripping the `UINavigationBar layoutSubviews`
    /// ObjC assertion.
    ///
    /// So the decision and its application are split across two update passes.
    /// `ContentView` observes this and calls `applyPendingSelection()`. For one
    /// frame `selectedTab` can name a tab that is no longer rendered; SwiftUI
    /// falls back to the first child, which is a survivable blip and not a
    /// crash.
    private(set) var pendingSelection: TabDestination?

    /// Publish the tabs `ContentView` is actually drawing, and move
    /// `selectedTab` off one that is no longer among them.
    ///
    /// Called from `ContentView`'s `.onAppear` and its
    /// `.onChange(of: settingsManager.navItemsLayout)`, so this runs both at
    /// first render and any time the user edits the layout mid-session — not
    /// only at cold launch, which `init(startPage:visible:)` seeds separately
    /// before this type is even on screen.
    ///
    /// Nothing used to reconcile this at all: a `selectedTab` naming a
    /// destination with no matching `.tag` was reachable both at cold launch
    /// and mid-session. A simulator run observed SwiftUI silently
    /// falling back to the first rendered tab when that happened — undocumented
    /// behavior, not a safeguard this app can rely on.
    ///
    /// An empty `destinations` means "not published yet" (or never will be, on
    /// this call path) rather than "nothing is visible", so it never yanks
    /// `selectedTab` off a real tab — same reading `NavigationRoute` gives an
    /// empty `visible`.
    func publish(visibleDestinations destinations: [TabDestination], reason: NavigationPublicationReason = .layoutChange) {
        visibleDestinations = destinations
        guard !destinations.isEmpty else { return }

        // A destination presented modally *because* its tab was hidden now has
        // a real tab again. Take the user to the tab and drop the sheet, rather
        // than leaving them in a modal copy of a screen that is now one tap
        // away with nothing signalling the world changed.
        //
        // The tab bar editor is NOT the only route here, which an earlier
        // version of this comment claimed: `SettingsManager` applies an inbound
        // `navItems` from sync, so another device's layout edit reaches this
        // branch with no interaction on this device at all. That is why the
        // deferral below is not optional — the crash it prevents is reachable
        // while the user is doing nothing.
        //
        // Scoped to a destination that became visible: dismissing on every
        // publish would close the sheet the moment any unrelated layout edit
        // landed, and the empty-set guard above keeps a not-yet-published set
        // from reading as "still hidden".
        if reason == .layoutChange, let modal = modalDestination, destinations.contains(modal) {
            // The sheet dismissal is the change the user asked for and stays in
            // this commit; the tab move is deferred (see `pendingSelection`).
            modalDestination = nil
            pendingSelection = modal
            return
        }

        guard !destinations.contains(selectedTab) else {
            // Nothing structural to reconcile. Clear any stale decision rather
            // than leaving it to fire a tab move the user never asked for.
            pendingSelection = nil
            return
        }
        pendingSelection = destinations.first ?? TabDestination.pinned
    }

    /// Apply the tab move `publish` deferred, on a later update pass.
    ///
    /// Idempotent and safe to call when nothing is pending — `ContentView`
    /// drives it from an `.onChange`, which can fire for an unrelated reason.
    func applyPendingSelection() {
        guard let pending = pendingSelection else { return }
        pendingSelection = nil
        selectedTab = pending
    }

    /// Honor a navigation request: switch tabs, or present the destination
    /// modally when the user has hidden its tab.
    func go(to destination: TabDestination) {
        switch NavigationRoute.route(to: destination, visible: visibleDestinations) {
        case .switchTab(let tab):        selectedTab = tab
        case .presentModally(let tab):   modalDestination = tab
        }
    }

    /// `go(to:)` for a request made from a screen shown in the hidden-destination sheet (Settings, when its tab is hidden). A visible tab
    /// is selected behind the sheet, which would stay open on top of it, so the sheet closes; a destination that is hidden too is
    /// presented in that same sheet in place of the screen, and stays.
    ///
    /// While the sheet is still going (`isClosingModal`) the move waits until it has gone, behind any request held before it.
    func goClosingModal(to destination: TabDestination) {
        guard !isClosingModal else {
            heldAfterModal.append(.destination(destination))
            Self.logger.info("⟦NAV⟧ move held: the sheet is still going (\(self.heldAfterModal.count, privacy: .public) waiting)")
            return
        }
        let shown = modalDestination
        go(to: destination)
        if modalDestination == shown { modalDestination = nil }
    }

    func switchToAddPodcasts() {
        go(to: .addPodcasts)
    }

    /// Where onboarding lands after an import's Add.
    func switchToLibrary() {
        go(to: .library)
    }

    /// Search, prefilled with a show's name. A nil name (an Apple show Apple couldn't name) opens Search with
    /// the field cleared: the query is `""`, because Search keeps its field and results between visits.
    func searchForPodcast(named name: String?) {
        searchQueryToApply = name ?? ""
        go(to: .addPodcasts)
    }

    /// Open the Downloads screen.
    ///
    /// Routed through `go(to:)` rather than a plain tab switch because Downloads
    /// ships hidden — the phone's five tab slots are spoken for — so for most
    /// users this presents modally rather than selecting a tab. That is the
    /// whole reason Library can offer the entry point at all.
    func switchToDownloads() {
        go(to: .downloads)
    }

    /// Open the Playlists screen.
    ///
    /// Routed through `go(to:)` for the reason `switchToDownloads()` is: Playlists is sixth in the seed order, so on the phone its
    /// tab ships hidden and this presents it modally.
    func switchToLists() {
        go(to: .lists)
    }

    /// Open the full player from the Mac's Controls menu.
    ///
    /// The Mac's live main scene consumes the menu request before routing, so closing the window
    /// cannot leave a stale Player sheet for the next window. Other platforms route immediately.
    func openPlayer(now: Date = .now) {
        #if os(macOS)
        openPlayerRequestedAt = now
        #else
        go(to: .player)
        #endif
    }

    #if os(macOS)
    /// Consume once before touching the modal binding. Uses the Find request's two-second expiry.
    @discardableResult
    func consumeOpenPlayerRequest(isMainWindowVisible: Bool, now: Date = .now) -> Bool {
        guard isMainWindowVisible else { return false }
        let requestedAt = openPlayerRequestedAt
        openPlayerRequestedAt = nil
        guard let requestedAt,
              now.timeIntervalSince(requestedAt) <= Self.librarySearchRequestLifetime else { return false }
        go(to: .player)
        return true
    }
    #endif

    /// Navigate to a podcast's detail page in the Library.
    /// Queues the push, then routes — the queued podcast survives either route.
    func navigateToLibrary(podcast: Podcast) {
        podcastToNavigate = podcast
        go(to: .library)
    }

    /// Open a podcast's page from a feed address (the free example card's "About this podcast"): the library page when the podcast is
    /// followed, found by feed key so a differently spelled address (letter case, a default port, a trailing slash) still finds it,
    /// and then nothing is resolved. Any other podcast goes through the router as a shared podcast link: the preview sheet with Follow,
    /// or the failure alert when its feed cannot be read. An address with no feed key matches no subscription. The router is `sending`:
    /// resolving a feed runs off the main actor, and the router holds a resolver that is not `Sendable`.
    @MainActor
    func openPodcastPage(feedUrl: String, subscriptions: [Podcast], router: sending DeepLinkRouter) async {
        if let key = UltraFeedKey.key(feedUrl), let followed = subscriptions.first(where: { UltraFeedKey.key($0.url) == key }) {
            navigateToLibrary(podcast: followed)
            return
        }
        apply(await router.resolve(.podcast(feed: feedUrl)))
    }

    /// `navigateToLibrary(podcast:)` for a request made from a screen shown in the hidden-destination sheet (a modal Home): Library is
    /// selected and that sheet closes, or, when Library is hidden too, Library takes the screen's place in the sheet.
    func navigateToLibraryClosingModal(podcast: Podcast) {
        podcastToNavigate = podcast
        goClosingModal(to: .library)
    }

    /// A request held until the hidden-destination sheet has gone, in the order it came.
    private enum HeldRequest {
        case outcome(DeepLinkOutcome)
        case action(@MainActor () -> Void)
        case destination(TabDestination)
    }

    /// Requests waiting for the hidden-destination sheet to go: the root presents one sheet at a time, so a sheet asked for while that
    /// one is up, or still animating out, would not appear. Not observed: only `modalDidDisappear()` runs them.
    @ObservationIgnored private var heldAfterModal: [HeldRequest] = []

    /// Whether the hidden-destination sheet's content is on screen: set by its `onAppear`, cleared by its `onDisappear`, the same
    /// callbacks on every platform and for every way the sheet goes (swipe-down, Done, a closing request, a layout change, another
    /// destination in its place). A plain flag rather than a count: if SwiftUI ever reports the two out of step, the worst case is
    /// today's behaviour (a request runs at once), never a request held for good.
    @ObservationIgnored private var modalContentOnScreen = false

    /// The hidden-destination sheet is going: nothing is presented any more, but its content has not yet gone. A request from a
    /// closing-modal call waits until it has.
    var isClosingModal: Bool { modalContentOnScreen && modalDestination == nil }

    /// Holds `request` when the hidden-destination sheet is up (closing it) or still going, and says whether it did.
    private func holdForModal(_ request: HeldRequest, _ name: String) -> Bool {
        if modalDestination != nil {
            heldAfterModal.append(request)
            modalDestination = nil
            Self.logger.info("⟦NAV⟧ \(name, privacy: .public) held: closing the sheet first")
            return true
        }
        guard isClosingModal else { return false }
        heldAfterModal.append(request)
        Self.logger.info("⟦NAV⟧ \(name, privacy: .public) held: the sheet is still going (\(self.heldAfterModal.count, privacy: .public) waiting)")
        return true
    }

    /// `apply(_:)` for a request made from a screen shown in the hidden-destination sheet. With no such sheet the outcome applies at
    /// once; otherwise the sheet closes and the outcome applies when it has gone (`modalDidDisappear()`), after any request that came
    /// before it.
    func applyClosingModal(_ outcome: DeepLinkOutcome) {
        guard !holdForModal(.outcome(outcome), "outcome") else { return }
        apply(outcome)
    }

    /// Runs `action` now when no hidden-destination sheet is up or going; otherwise closes that sheet if it is up and runs `action`
    /// once it has gone (`modalDidDisappear()`), after any request that came before it. For a request from a screen in that sheet
    /// whose result the root presents, such as the import review Add Podcasts opens for links: the root presents one sheet at a
    /// time. Returns whether `action` ran now.
    @MainActor @discardableResult
    func performClosingModal(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard !holdForModal(.action(action), "action") else { return false }
        action()
        return true
    }

    /// The hidden-destination sheet's content is on screen (its `onAppear`).
    @MainActor
    func modalDidAppear() {
        modalContentOnScreen = true
    }

    /// The hidden-destination sheet's content has gone (its `onDisappear`): runs every held request once, in the order they came.
    @MainActor
    func modalDidDisappear() {
        modalContentOnScreen = false
        guard !heldAfterModal.isEmpty else { return }
        let requests = heldAfterModal
        heldAfterModal = []
        Self.logger.info("⟦NAV⟧ the sheet has gone: running \(requests.count, privacy: .public) held request(s)")
        for request in requests {
            switch request {
            case .outcome(let outcome): apply(outcome)
            case .action(let action): action()
            case .destination(let destination): goClosingModal(to: destination)
            }
        }
    }

    /// Open the Library on a given lens.
    func openLibrary(filter: LibraryView.LibraryFilter) {
        libraryFilterToApply = filter
        go(to: .library)
    }

    /// Open the Library with its search field focused (the Mac's Edit › Find).
    func requestLibrarySearch(now: Date = .now) {
        librarySearchRequested = true
        librarySearchRequestedAt = now
        go(to: .library)
    }

    /// How long a Find request stays valid, in seconds.
    static let librarySearchRequestLifetime: TimeInterval = 2

    /// Takes the pending Find request, and says whether the Library should open its search field.
    /// It always clears the request. It returns true only if one was pending and was raised within
    /// `librarySearchRequestLifetime` of `now`. The request expires because with no main window
    /// open nothing consumes it, and a window opened minutes later must not open the field by itself.
    func consumeLibrarySearchRequest(now: Date = .now) -> Bool {
        let requestedAt = librarySearchRequestedAt
        let wasRequested = librarySearchRequested
        librarySearchRequested = false
        librarySearchRequestedAt = nil
        guard wasRequested, let requestedAt else { return false }
        return now.timeIntervalSince(requestedAt) <= Self.librarySearchRequestLifetime
    }

    // MARK: - Deep-link share presentation

    /// Preview sheets for not-followed shared content (root view observes these).
    var pendingSharedEpisode: SharedEpisode?
    var pendingSharedPodcast: SharedPodcast?
    /// Known (followed) shared episode → present the real EpisodeDetailSheet at root.
    var deepLinkEpisode: GuidSheetItem?
    /// Known podcast deep link → ContentView routes to Library.
    var knownPodcastFeedToOpen: String?
    /// A deep link couldn't be resolved → ContentView shows a brief alert.
    var deepLinkFailed = false

    /// Apply a router outcome to the presentation state.
    func apply(_ outcome: DeepLinkOutcome) {
        switch outcome {
        case .knownEpisode(let guid, let clip, let playFrom):
            deepLinkEpisode = GuidSheetItem(id: guid, clip: clip, playFrom: playFrom)
        case .previewEpisode(let s):    pendingSharedEpisode = s
        case .knownPodcast(let feed):   knownPodcastFeedToOpen = feed
        case .previewPodcast(let s):    pendingSharedPodcast = s
        case .failed:                   deepLinkFailed = true
        case .screen(let screen):       open(screen)
        case .ignored:                  break
        }
    }

    /// Whether onboarding is complete: a `yourpods://screen` link does nothing until it is (`open(_:)`). `YourPodsApp` wires it to
    /// `SettingsManager.hasCompletedOnboarding`; a `NavigationState` built in a test or a preview counts onboarding as done.
    @ObservationIgnored var isOnboardingComplete: () -> Bool = { true }

    /// Whether this account has YourPods Ultra, asked by `.onOpenURL` when a link arrives so that a `yourpods://screen` link to
    /// Ultra opens only with Ultra (`DeepLinkRouter.isUltraEnabled`). `ContentView`, which reads the optional Ultra environment key,
    /// wires it when it appears; until then, and in a test or a preview, it answers false, so an unwired state never opens Ultra.
    @ObservationIgnored var isUltraEnabled: @MainActor () -> Bool = { false }

    /// Open an allow-listed screen from a `yourpods://screen` link, through `go(to:)`, so a screen hidden from the tab bar opens in
    /// a sheet.
    ///
    /// Such a link can come from anywhere, so it never disturbs a listener mid-task: it does nothing, and is not held for later,
    /// before onboarding completes (the onboarding cover is up) or while the hidden-destination sheet is up or still going (it would
    /// replace that sheet, and Settings opened there would lose its edits). Share links do not pass through here and are unchanged.
    func open(_ screen: DeepLinkScreen) {
        guard isOnboardingComplete() else {
            Self.logger.notice("⟦NAV⟧ screen link \(screen.rawValue, privacy: .public) ignored: onboarding is not complete")
            return
        }
        guard modalDestination == nil, !isClosingModal else {
            Self.logger.notice("⟦NAV⟧ screen link \(screen.rawValue, privacy: .public) ignored: a sheet is up; it is left in place")
            return
        }
        switch screen {
        case .downloads: switchToDownloads()
        case .ultra:     go(to: .ultra)
        }
        Self.logger.notice("⟦NAV⟧ screen link opened \(screen.rawValue, privacy: .public)")
    }
}

/// Identity wrapper so a known-episode deep-link guid can drive `.sheet(item:)`.
/// `clip` carries an honored clip bound through to the episode sheet's Play Clip button, and
/// `playFrom` a timestamp through to its Play from button.
struct GuidSheetItem: Identifiable, Equatable {
    let id: String
    var clip: PlaybackClipRange? = nil
    var playFrom: Int? = nil
}
