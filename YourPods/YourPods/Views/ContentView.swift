import SwiftUI
import SwiftData

/// Root content view with tab navigation and persistent mini-player.
///
/// The TabView **always** renders immediately to prevent any black screen.
/// First-launch onboarding shows a profile setup sheet for new installs.
struct ContentView: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.modelContext) private var modelContext
    @Environment(\.episodeDragStore) private var episodeDragStore
    @Environment(\.podcastImporter) private var podcastImporter
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraRun) private var ultraRun
    @Environment(AudioManager.self) private var audioManager
    @Environment(DownloadManager.self) private var downloadManager
    // Read here only so the onboarding presentation below can hand it to a
    // macOS sheet window, which inherits no @Observable environment.
    @Environment(SubscriptionManager.self) private var subscriptionManager
    // Same reason: onboarding's gPodder path shows the unlock sheet.
    @Environment(EntitlementStore.self) private var entitlements
    // Same reason: the modal-destination sheet can host any hidden tab plus the
    // mini player, so it has to hand over every manager that subtree reads —
    // including the three this view never reads itself.
    @Environment(SleepTimerManager.self) private var sleepTimerManager
    @Environment(ChapterCoordinator.self) private var chapterCoordinator
    @Environment(NetworkMonitor.self) private var networkMonitor
    // Read through the optional key: a missing key reads nil
    // and hides Ultra, where a missing `@Observable` manager would trap in a macOS
    // sheet window.
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.announcementStore) private var announcementStore
    // Read only so the hidden-destination sheet can hand it on: a hidden Settings tab lands there, and its Ultra offer row and plan line
    // read it. Optional, like every read of it: a missing object traps a macOS sheet window, a missing optional reads nil.
    @Environment(UltraOfferModel.self) private var ultraOfferModel: UltraOfferModel?
    @Environment(\.savedListLibrary) private var savedListLibrary
    
    /// Show onboarding profile setup for fresh installs.
    @State private var showOnboarding = false
    @State private var showTranslationDisclosure = false
    /// Set when the review's Add closes the review sheet, and read by the sheet's `onDismiss`: `switchToLibrary()` presents the
    /// Library as a root sheet when its tab is hidden, and that can't happen while this sheet is still dismissing.
    @State private var showLibraryAfterReview = false
    #if os(iOS)
    /// Touching and holding the Home tab opens All Screens.
    @State private var showAllScreens = false
    /// The screen picked in All Screens, routed by the sheet's `onDismiss` (see `routeAllScreensPick()`).
    @State private var allScreensPick: TabDestination?
    /// The tab showing when the press began. The press's release still selects Home under the sheet, so closing All Screens
    /// without a pick goes back here.
    @State private var tabBeforeAllScreens: TabDestination?
    #endif

    /// The mini player's height as last laid out, published to the tab's
    /// content through `\.miniPlayerHeight` so each scroll view can reserve it.
    /// See `tabContentRoot(for:)` for why the bar's own safe-area inset cannot
    /// do this.
    @State private var measuredMiniPlayerHeight: CGFloat = 0
    
    var body: some View {
        @Bindable var nav = navigationState
        @Bindable var player = playerManager
        
        // ── TabView always renders — no black screen possible ──
        ZStack(alignment: .bottom) {
            TabView(selection: $nav.selectedTab) {
                ForEach(visibleTabs) { destination in
                    Tab(value: destination) {
                        tabContentRoot(for: destination)
                    } label: {
                        tabLabel(destination)
                    }
                    // New Ultra results are named with a word, never a dot. `hasNew` is the store's stored flag, so the
                    // tab bar does not observe the requests list, and it is false whenever Ultra is off.
                    .badge(destination == .ultra && ultraStore?.hasNew == true ? Text(UltraPageCopy.newMark) : nil)
                }
            }
            .id(settingsManager.tabBarDisplayMode)
            .adaptiveSidebarTabStyle()
            // The optional allowance ring sits in the sidebar's own chrome on iPad and Mac. The ring gates itself.
            .tabViewSidebarBottomBar { UltraGaugeRing(placement: .sidebar) }
            #if os(iOS)
            // Touch and hold Home for every screen. A sidebar already lists them all, so only a compact tab bar gets it.
            .background {
                if navigationPresentation.capacity != nil {
                    TabBarLongPressInstaller(homeIndex: visibleTabs.firstIndex(of: .home),
                                             installKey: "\(settingsManager.tabBarDisplayMode)|\(visibleTabs.map(\.rawValue))",
                                             onLongPressHome: {
                                                 tabBeforeAllScreens = navigationState.selectedTab
                                                 showAllScreens = true
                                             })
                }
            }
            #endif
        }
        // Ultra's notices (ready, failed, paused) show over whatever tab is up. It draws nothing unless Ultra is on and a notice waits.
        .overlay(alignment: .top) { UltraNoticeBanner() }
        .modifier(AutomaticSleepTimerNotice())
        .alert("Action Unavailable", isPresented: $player.listenerActionFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This action couldn't be completed. Please try again.")
        }
        .onChange(of: settingsManager.activeProfileId) { episodeDragStore?.invalidate() }
        // A separate handler: the line above is pinned by `EpisodeDragDropWiringGuardTests` in exactly that shape.
        .onChange(of: settingsManager.activeProfileId) {
            podcastImporter?.profileDidChange()     // cancels the review and the queue; releases held input
        }
        // ── Onboarding: show profile setup on fresh installs ──
        .task {
            if !settingsManager.hasCompletedOnboarding {
                showOnboarding = true
            }
            showTranslationDisclosure = TranslationDisclosurePolicy.shouldPresent(
                resolvedLocalization: TranslationDisclosurePolicy.resolvedLocalization(),
                hasCompletedOnboarding: settingsManager.hasCompletedOnboarding,
                seenLanguages: settingsManager.translationDisclosureSeenLanguages)
        }
        // ── Get started: the end of onboarding turns the checklist on. Everyone else is decided at launch, after the listening check. ──
        // The same handler opens the tips gate: one onboarding onChange, which GetStartedPlayedLatchTests reads.
        .onChange(of: settingsManager.hasCompletedOnboarding) { _, done in
            settingsManager.activateGetStartedIfEligible()
            TipsCenter.shared.setOnboardingComplete(done)
        }
        // ── Contextual tips: an automatic sleep timer or new-episode notifications turned on retire their tips; the library's
        // per-show settings are read by a view of their own, so this body does not observe the library. ──
        .onChange(of: settingsManager.sleepTimerAutoEnabled) { _, on in TipsCenter.shared.applyAutomaticSleepTimer(isOn: on) }
        .onChange(of: settingsManager.newEpisodeNotificationsEnabled) { _, on in TipsCenter.shared.applyNewEpisodeNotifications(isOn: on) }
        .background { TipsLibraryObserver() }
        // ── AI-translation disclosure: once per language, non-English only ──
        //
        // iOS relaunches the app when its Preferred Language changes, so this
        // `.task` runs again with the new localization resolved and the sheet
        // appears for a language the user has not yet been told about.
        .sheet(isPresented: $showTranslationDisclosure, onDismiss: {
            // Recorded on dismiss rather than on present: a user who force-quits
            // mid-sheet has not been told anything, and should be next launch.
            settingsManager.markTranslationDisclosureSeen(
                for: TranslationDisclosurePolicy.languageCode(
                    of: TranslationDisclosurePolicy.resolvedLocalization()))
        }) {
            TranslationDisclosureSheet(onChangeLanguage: {
                #if os(iOS)
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
                #endif
            })
        }
        // ── First-launch onboarding: multi-page flow ──
        #if os(iOS)
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView()
                .environment(settingsManager)
                .environment(podcastManager)
                .environment(navigationState)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(subscriptionManager)
                .environment(entitlements)
                .environment(\.episodeDragStore, episodeDragStore)
                .environment(\.podcastImporter, podcastImporter)
                .interactiveDismissDisabled()
        }
        #else
        .sheet(isPresented: $showOnboarding) {
            OnboardingView()
                .environment(settingsManager)
                .environment(podcastManager)
                .environment(navigationState)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(subscriptionManager)
                .environment(entitlements)
                .environment(\.episodeDragStore, episodeDragStore)
                .environment(\.podcastImporter, podcastImporter)
                .interactiveDismissDisabled()
                .frame(minWidth: 500, minHeight: 600)
        }
        #endif
        // ── Sync conflict resolution (shown when strategy = .ask) ──
        .sheet(isPresented: Binding(
            get: { !playerManager.pendingConflicts.isEmpty || !playerManager.pendingUrlRewrites.isEmpty },
            set: { if !$0 { playerManager.pendingConflicts.removeAll(); playerManager.pendingUrlRewrites.removeAll() } }
        )) {
            SyncConflictSheet()
                .environment(podcastManager)
                .environment(playerManager)
                .environment(settingsManager)
        }
        // A review opened from outside a source screen: Open in YourPods, Settings › Data, a Shortcut, a Mac drop.
        // Never during onboarding, which shows its own; never while a source screen is up, which shows it inline.
        // Library opens from `onDismiss`, not from `onAdded`: Add empties the review, which closes this sheet, and a
        // Library presented as a root sheet can't present over a sheet that is still on its way out.
        .sheet(isPresented: Binding(
            get: { podcastImporter?.review != nil && settingsManager.hasCompletedOnboarding
                   && podcastImporter?.isSourceScreenVisible == false },
            set: { if !$0 { podcastImporter?.cancelReview() } }
        ), onDismiss: {
            guard showLibraryAfterReview else { return }
            showLibraryAfterReview = false
            navigationState.switchToLibrary()
        }) {
            if let podcastImporter {
                ImportReviewView(importer: podcastImporter,
                                 onAdded: { showLibraryAfterReview = true },
                                 onCancel: { podcastImporter.cancelReview() })
                    // The source screen holds its review the same way: Cancel and Add are the only ways out, so a swipe
                    // or Esc can't drop a selection the listener is still making.
                    .interactiveDismissDisabled()
                    #if os(macOS)
                    .frame(minWidth: 520, minHeight: 600)
                    #endif
            }
        }
        // ── Deep-link share presentation ──
        .sheet(item: $nav.pendingSharedEpisode) { shared in
            SharedEpisodePreviewSheet(shared: shared, audioManager: audioManager, podcastManager: podcastManager,
                                      downloadManager: downloadManager, player: playerManager, settingsManager: settingsManager)
        }
        .sheet(item: $nav.pendingSharedPodcast) { shared in
            SharedPodcastPreviewSheet(shared: shared, podcastManager: podcastManager)
        }
        .sheet(item: $nav.deepLinkEpisode) { item in
            // The SAME resolution `.onOpenURL`'s isEpisodeKnown used to decide this sheet
            // should open. It must be the same function: when this walked the library
            // itself and the router used a fetch, the two could disagree — the router says
            // known, this finds nothing, and the user gets the dead-end "isn't available"
            // view instead of the episode they tapped. It is also a view body, re-evaluated
            // on every parent render while the sheet is up, in the scene-create window.
            if let ep = podcastManager.subscribedEpisode(guid: item.id) {
                EpisodeDetailSheet(episode: ep, clip: item.clip, playFrom: item.playFrom)
                    .environment(playerManager).environment(podcastManager).environment(downloadManager)
                    .environment(settingsManager).environment(navigationState)
                    .environment(\.transcriptPresentation, transcriptPresentation).modelContext(modelContext)
                    .environment(\.transcriptTools, transcriptTools)
                    .environment(\.episodeDragStore, episodeDragStore)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
            } else {
                NavigationStack {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle).foregroundStyle(.secondary)
                        Text("This episode isn't available.").font(.headline)
                        Text("It may have been removed from your library.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding()
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { nav.deepLinkEpisode = nil }
                    } }
                }
            }
        }
        .onChange(of: nav.knownPodcastFeedToOpen) { _, feed in
            navigationState.knownPodcastFeedToOpen = nil
            guard let feed, let podcast = podcastManager.subscriptions.first(where: { $0.url == feed }) else { return }
            navigationState.navigateToLibrary(podcast: podcast)
        }
        .alert("Couldn't open this share", isPresented: $nav.deepLinkFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The episode or podcast couldn't be loaded. It may have moved or the link may be invalid.")
        }
        // ── Keep NavigationState's notion of "what's rendered" in sync ──
        //
        // Publishing (not a bare assignment) so a layout edit that hides the
        // currently-selected tab also moves the selection — see
        // `NavigationState.publish(visibleDestinations:)`.
        .onAppear { navigationState.publish(visibleDestinations: visibleTabs, reason: .containerChange) }
        // A `yourpods://screen` link to Ultra opens only with Ultra: `.onOpenURL` asks this closure, which reads the optional key
        // here rather than the store at the app root (`UltraDarkGuardTests`).
        .onAppear { navigationState.isUltraEnabled = { [ultraStore] in ultraStore?.isEnabled ?? false } }
        .onChange(of: navigationPresentation) { navigationState.publish(visibleDestinations: visibleTabs, reason: .containerChange) }
        .onChange(of: nav.selectedTab) { navigationState.publish(visibleDestinations: visibleTabs, reason: .containerChange) }
        .onChange(of: settingsManager.navItemsLayout) { navigationState.publish(visibleDestinations: visibleTabs) }
        // The Ultra entry appears when `/auth/session` answers and vanishes on the
        // Ultra 402 or sign-out. `publish` already defers the selection move, which
        // is what keeps this off the 26.9 tab-bar crash path.
        .onChange(of: ultraStore?.isEnabled) { navigationState.publish(visibleDestinations: visibleTabs) }
        // The Mac menu's Ultra items exist only while this is true (`MacCommands` reads it as a focused value, never the store).
        .focusedSceneValue(\.ultraMenuEnabled, ultraStore?.isEnabled == true)
        // `publish` decides the tab move but does not apply it. Applying it in
        // the same commit as the layout change put a `TabView` selection move
        // (and, on the modal branch, a live `.sheet` dismissal) into the update
        // that is already rebuilding the tab bar's children — UIKit then ran a
        // `_UITabCrossFadeTransition` against items mid-rebuild and tripped the
        // `UINavigationBar layoutSubviews` assertion. That is the 26.9 crash.
        //
        // Hopped to a later turn rather than applied in this `.onChange` body:
        // running it here would fold the move straight back into the pass it
        // was split out of. Reachable with no interaction on this device —
        // `SettingsManager` applies an inbound `navItems` from sync.
        .onChange(of: nav.pendingSelection) { _, newValue in
            guard newValue != nil else { return }
            DispatchQueue.main.async { nav.applyPendingSelection() }
        }
        // A destination whose tab the user hid, reached programmatically —
        // Siri, a deep link, or an in-app action. Presented rather than
        // switched to, so the layout is respected and no entry point dead-ends.
        //
        // Injects every manager the destination subtree reads. This site used
        // to inject nothing, on the strength of a 2026-08-18 simulator run:
        // the full player opened from the mini player with only
        // `playerManager` + `settings` injected and did not trap, so ambient
        // environment was taken to reach `.sheet` content reliably.
        //
        // That observation was real but iOS-only, and this is the one sheet in
        // the app it was generalized to. On macOS — "Designed for iPad", i.e.
        // this same iOS binary on Apple Silicon — a sheet is a separate window
        // that inherits no `@Observable` environment, so the first
        // `@Environment(Manager.self)` read in the content traps. A crash
        // report from macOS 27.0 on 26.9.0 is exactly that: `SheetBridge
        // .contingentlyPresent` → `PresentationHostingController.init` →
        // `EnvironmentValues.subscript.getter` → `_assertionFailure`, on
        // `PlayerManager` — read first by both `QueueView` and, through
        // `tabContentRoot`'s safe-area inset, `NowPlayingBar`.
        //
        // The list is the union across every destination `go(to:)` can route
        // here plus the mini player, not just the three reachable today: a
        // destination becomes modal the moment a user hides its tab, and
        // `SettingsManager` applies an inbound `navItems` from sync, so which
        // ones land here is not a property of this file.
        // `MacSheetEnvironmentSweepTests` enforces the union; it could not see
        // this site at all until it learned to resolve `-> some View` helpers,
        // because the content here is a function call, not a `View(`.
        #if os(iOS)
        // ── All Screens: what touching and holding the Home tab opens. The pick is routed once this sheet has gone ──
        .sheet(isPresented: $showAllScreens, onDismiss: routeAllScreensPick) {
            AllScreensSheet(
                destinations: AllScreens.destinations(layout: settingsManager.navItemsLayout,
                                                      context: NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false)),
                selection: navigationState.modalDestination ?? tabBeforeAllScreens ?? navigationState.selectedTab,
                onPick: { pick in
                    allScreensPick = pick
                    showAllScreens = false
                })
                // The editor it opens reads these; a macOS-style sheet window inherits no @Observable environment.
                .environment(settingsManager)
                .environment(\.navigationPresentation, navigationPresentation)
                .environment(\.ultraStore, ultraStore)
                .environment(\.savedListLibrary, savedListLibrary)
        }
        #endif
        .sheet(item: $nav.modalDestination) { destination in
            modalDestinationContent(for: destination) { nav.modalDestination = nil }
                // Before the `.environment(…)` chain: the prompt reads SettingsManager from above itself, and this
                // sheet hosts Queue, Library and Add Podcasts, which can all start a download.
                .downloadNetworkPrompt()
                .presentationDragIndicator(.visible)
                .environment(settingsManager)
                .environment(podcastManager)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(navigationState)
                .environment(sleepTimerManager)
                .environment(subscriptionManager)
                .environment(chapterCoordinator)
                .environment(networkMonitor)
                // `SettingsView` can land here (a hidden Settings tab), and it reads the store to
                // hand to its Manage Profiles sheet.
                .environment(entitlements)
                .environment(\.episodeDragStore, episodeDragStore)
                // A macOS sheet inherits no environment, custom keys included. The hidden destinations hosted here present the
                // episode sheet (Queue, Library) and the player, which read both optional keys (`UltraSheetInjectionTests`).
                .environment(\.ultraStore, ultraStore)
                .environment(\.ultraRun, ultraRun)
                // A hidden Settings or Home destination draws the What's New card and the News from YourPods row from this store.
                .environment(\.announcementStore, announcementStore)
                // A hidden Settings tab loads the Ultra offer and draws its row and plan line from this model.
                .environment(ultraOfferModel)
                .environment(\.savedListLibrary, savedListLibrary)
                // A hidden Ultra page presents the episode sheet from a row and re-seeds both of these into it.
                .environment(\.transcriptPresentation, transcriptPresentation)
                .environment(\.transcriptTools, transcriptTools)
                .modelContext(modelContext)
                .environment(\.podcastImporter, podcastImporter)
                .environment(\.navigationPresentation, navigationPresentation)
                // A screen in this sheet that opens a root sheet (the Get started card's example episode) closes this one first: the
                // root presents one sheet at a time, so the episode is held until this content has gone. While the content is still on
                // screen after the sheet was asked to go, later requests are held too (`NavigationState.isClosingModal`).
                .onAppear { navigationState.modalDidAppear() }
                .onDisappear { navigationState.modalDidDisappear() }
        }
        // The main window's root. Each sheet above that offers Download installs its own: a question presented
        // from a view behind a sheet never appears.
        .downloadNetworkPrompt()
        .environment(\.navigationPresentation, navigationPresentation)
    }

    /// A hidden destination, presented as a sheet.
    ///
    /// Consults `TabDestination.needsNavigationStack` — the same rule
    /// `tabContentRoot(for:)` applies to the `TabView` child — instead of
    /// supplying a `NavigationStack` unconditionally. Six of the ten
    /// destinations wrap their own body in one already, and all three that
    /// anything actually routes here today (`.library`, `.upNext`,
    /// `.addPodcasts`) are among them, so the unconditional wrapper gave the
    /// sheet two stacked navigation bars.
    ///
    /// The Done button goes INSIDE the stack this function supplies rather than
    /// on the result of `tabContentRoot(for:)`: a `.toolbar` is collected by the
    /// nearest ENCLOSING navigation container, not by a stack in its own
    /// subtree, and inside a sheet there is no enclosing one — so a toolbar
    /// attached outside would simply never appear. A destination that owns its
    /// stack therefore owns its bar too, and the sheet's drag indicator (set at
    /// the call site, where it applies to both branches) is its dismissal.
    @ViewBuilder
    private func modalDestinationContent(for destination: TabDestination,
                                         dismiss: @escaping () -> Void) -> some View {
        if destination.needsNavigationStack {
            NavigationStack {
                tabContent(for: destination)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            AdaptiveToolbarButton(LocalizedStringResource("common.done", defaultValue: "Done",
                                          comment: "Button that closes a sheet the user is finished with."),
                                                  systemImage: "xmark", semantic: .close) {
                                dismiss()
                            }
                        }
                    }
            }
        } else {
            tabContentRoot(for: destination)
        }
    }
    
    #if os(iOS)
    /// Opens the screen picked in All Screens, after that sheet has gone. `go(to:)` presents a screen that isn't in the tab bar
    /// in a sheet of its own, and SwiftUI won't present that while All Screens is still up.
    private func routeAllScreensPick() {
        let before = tabBeforeAllScreens
        tabBeforeAllScreens = nil
        if let pick = allScreensPick {
            allScreensPick = nil
            navigationState.go(to: pick)
        } else if let before {
            navigationState.go(to: before)
        }
    }
    #endif

    // MARK: - Tab Bar Rendering

    /// Capacity follows the scene's width, independently of the native sidebar's visibility.
    private var navigationPresentation: NavigationPresentation {
        #if os(iOS)
        NavigationPresentation.resolve(isRegularWidth: horizontalSizeClass == .regular)
        #else
        .sidebar
        #endif
    }

    /// Both the container and NavigationState publish this exact projection.
    private var visibleTabs: [TabDestination] {
        #if os(iOS)
        RenderedTabs.forIOS(
            from: settingsManager.navItemsLayout,
            context: NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false),
            presentation: navigationPresentation, selection: navigationState.selectedTab)
        #else
        RenderedTabs.initialDestinations(
            from: settingsManager.navItemsLayout,
            context: NavLayout.RenderContext(ultra: ultraStore?.isEnabled ?? false))
        #endif
    }

    /// The bare destination view — never wrapped in a `NavigationStack`.
    ///
    /// `modalDestinationContent(for:dismiss:)` reuses this to present hidden
    /// destinations in a modal sheet that supplies its own `NavigationStack`;
    /// baking one in here would nest a stack
    /// inside that sheet's stack and break the back button. Callers that need a
    /// stack (the `TabView` loop below) add it themselves via
    /// `TabDestination.needsNavigationStack`.
    @ViewBuilder
    private func tabContent(for destination: TabDestination) -> some View {
        switch destination {
        case .home:        HomeView()
        case .library:     LibraryView()
        case .upNext:      QueueView()
        case .addPodcasts: PodcastSearchView()
        #if os(iOS)
        case .settings:    SettingsHomeView()
        #else
        case .settings:    SettingsView()
        #endif
        case .notes:       NotesView()
        case .downloads:   DownloadsView()
        case .history:     HistoryView()
        case .player:      PlayerView()
        // Reuses the Library's episode lens rather than duplicating a list: the
        // Favorites tab is the same rule (`LibraryEpisodeList.matches` with
        // `.favorites`) rendered as its own destination, so arrangement, search,
        // the empty state and every row affordance stay in one place.
        // The title is applied here rather than inside the view: every other
        // caller pushes it onto an existing stack that already has one, and only
        // this destination is a bare root.
        case .favorites:   LibraryEpisodeListView(filter: .favorites)
                               .navigationTitle(Text(TabDestination.favorites.title))
        // Reached only when `NavLayout.isRenderable` lets `.ultra` through, from the
        // tab or the sidebar, or modally through `modalDestinationContent`.
        case .ultra:       UltraPageView()
        // Drawn for every account. It owns no `NavigationStack`, so both presenters supply one
        // (`TabDestination.needsNavigationStack`), and it reads the library through `\.savedListLibrary`, which every
        // presenter, the Mac hidden-destination sheet included, seeds (`SavedListLibrarySeedTests`).
        case .lists:       SavedListsView()
        }
    }

    /// The `TabView` child: `tabContent` plus a `NavigationStack` when the
    /// destination doesn't already own one, with the mini player inset below it.
    ///
    /// The bar rides a bottom `safeAreaInset` on the tab's *content* rather than
    /// an overlay on the `TabView`, which is what puts it above the tab bar
    /// instead of below it, and what keeps it on screen through a push.
    ///
    /// **It does not, on its own, reserve scroll space.** An earlier build
    /// recorded that "scrollable content inside the tab gets that same inset, so
    /// a list's last row is reachable rather than stranded under the bar." That
    /// was wrong, and nothing tested it: the inset is applied *outside* a
    /// `NavigationStack`, and the stack does not carry it down to the scroll
    /// views inside. Every list in the app stranded its last two rows for
    /// several builds.
    /// Moving the inset inside the stack does reserve the space and costs the
    /// bar entirely on push, which is worse. So the reservation is the scroll
    /// view's own job — the measured height goes into the environment below and
    /// each vertical container applies `miniPlayerScrollInset()`. See
    /// `MiniPlayerInset` for the placements that were measured and rejected.
    ///
    /// Builds 18 and 19 got the position right by handing the bar to
    /// `tabViewBottomAccessory`, and paid for it — that slot clips to about 60pt
    /// and re-creates its content view around a presentation, which reset the
    /// state behind every one of the bar's sheets. This is the same position
    /// without the host. See `NowPlayingBarHostingGuardTests`.
    @ViewBuilder
    private func tabContentRoot(for destination: TabDestination) -> some View {
        Group {
            if destination.needsNavigationStack {
                NavigationStack { tabContent(for: destination) }
            } else {
                tabContent(for: destination)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if playerManager.currentEpisodeGuid != nil {
                NowPlayingBar().environment(\.ultraSharingEnabled, ultraStore?.isEnabled == true)
                    // Measured, not constant: the bar is 97pt normally and 107pt
                    // with a Chapters/Transcript row, and an earlier literal 90
                    // was wrong by 17pt against the taller shape.
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        measuredMiniPlayerHeight = height
                    }
                    .motionTransition(.move(edge: .bottom))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Mini player")
                    // A safe-area inset is ordered *before* the content it insets,
                    // so without this VoiceOver announced the mini player first —
                    // ahead of the whole screen — while it sits visually last.
                    // Reading order should follow visual order; a negative sort
                    // priority puts it back after the tab's content and before
                    // the tab bar, which is where it used to read.
                    .accessibilitySortPriority(-1)
            }
        }
        // Applied outside the stack so it reaches pushed screens too — the
        // environment flows where the safe-area inset does not.
        .environment(\.miniPlayerHeight, MiniPlayerInset.reserved(
            barHeight: measuredMiniPlayerHeight,
            isPlaying: playerManager.currentEpisodeGuid != nil
        ))
    }

    // MARK: - Tab Bar Display Mode

    @ViewBuilder
    private func tabLabel(_ destination: TabDestination) -> some View {
        switch RenderedTabs.labelMode(settingsManager.tabBarDisplayMode, presentation: navigationPresentation) {
        case .textOnly:
            Text(destination.title)
        case .iconOnly:
            Image(systemName: destination.systemImage)
                .accessibilityLabel(String(localized: destination.title))
        case .textAndIcon:
            Label { Text(destination.title) } icon: { Image(systemName: destination.systemImage) }
        }
    }

}
