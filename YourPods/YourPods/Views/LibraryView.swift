import SwiftUI
import SwiftData
import OSLog

/// Library screen showing all subscribed podcasts with reorder, filter, and management.
struct LibraryView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    /// At accessibility sizes the empty state drops its icon: with the import action under it, the taller state pushed the icon over the filter chips.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.podcastImporter) private var podcastImporter
    @State private var searchText = ""
    @State private var isSearchPresented = false
    @State private var isEditing = false
    @State private var showManageGroups = false
    /// Manage Groups opens with the genre preview already asked: the groups tip's "Organize by Genre".
    @State private var manageGroupsOpensGenrePreview = false
    @State private var moveToGroupPodcast: Podcast? = nil
    @State private var showNoGroupsAlert = false
    /// The shared import sheet, opened from the empty Library's "Import from Another App".
    @State private var showImport = false
    /// A podcast with downloads that is being unsubscribed: the Keep Downloads? question is about to ask
    /// what to do with them.
    @State private var pendingUnsubscribe: PendingUnsubscribe?
#if os(macOS)
    /// The podcast the Delete key, the context menu or the VoiceOver action asked to unsubscribe
    /// from; the confirmation dialog acts on it.
    @State private var podcastToUnsubscribe: Podcast?
    @State private var showUnsubscribeDialog = false
#endif
    
    // Episode search
    @State private var searchDescriptions = false
    @State private var episodeSearchResults: [EpisodeSearchResult] = []
    @State private var showAllEpisodeResults = false
    @State private var episodeDetailItem: Episode? = nil
    
    // Multi-select for bulk move to group
    @State private var isSelectingForGroup = false
    @State private var selectedPodcasts: Set<String> = []  // Podcast URLs (unique ID)
    @State private var showBulkMoveSheet = false
    
    // Group collapse state — tracks which group IDs are collapsed
    @State private var collapsedGroups: Set<String> = []
    
    // Programmatic navigation path for cross-tab deep linking
    @State private var libraryPath = NavigationPath()
    
    enum LibraryFilter: String, CaseIterable {
        case all = "All"
        case groups = "Groups"
        case downloaded = "Downloaded"
        case unplayed = "Unplayed"
        case inProgress = "In Progress"
        case favorites = "Favorites"

        /// The filter the Library shows: a stored Groups with no groups left (the last group was
        /// deleted, or the profile changed) shows All, and anything else is itself. The stored
        /// value is not touched, so Groups returns once a group exists again.
        func shown(hasGroups: Bool) -> LibraryFilter {
            self == .groups && !hasGroups ? .all : self
        }

        /// The chips rendered `filter.rawValue` directly, and a raw value is a
        /// plain `String` — so the five filter names never entered the catalog
        /// and showed in English in every language, including inside the
        /// "No episodes match the … filter." message that interpolates one.
        ///
        /// The raw values stay English: they are persisted and compared.
        var displayName: String {
            switch self {
            case .all:
                String(localized: "library.filter.all", defaultValue: "All",
                       comment: "Library filter chip showing every podcast, with no filtering. Sits beside Groups, Downloaded, Unplayed and In Progress; keep it short — these are small pills in a horizontal row.")
            case .groups:
                String(localized: "library.filter.groups", defaultValue: "Groups",
                       comment: "Library filter chip switching to the user's own collections of podcasts. A group is a user-made collection, not a folder and not a playlist. Keep it short — these are small pills in a horizontal row.")
            case .downloaded:
                String(localized: "library.filter.downloaded", defaultValue: "Downloaded",
                       comment: "Library filter chip limiting the list to podcasts with downloaded episodes. A completed state, not an instruction. Keep it short — these are small pills in a horizontal row.")
            case .unplayed:
                String(localized: "library.filter.unplayed", defaultValue: "Unplayed",
                       comment: "Library filter chip limiting the list to podcasts with episodes the user has not listened to. Keep it short — these are small pills in a horizontal row.")
            case .inProgress:
                String(localized: "library.filter.inProgress", defaultValue: "In Progress",
                       comment: "Library filter chip limiting the list to episodes the user has started but not finished. Keep it short — these are small pills in a horizontal row.")
            case .favorites:
                String(localized: "library.filter.favorites", defaultValue: "Favorites",
                       comment: "Library filter chip limiting the list to episodes the user has starred. A saved list the user curates by hand — not 'most played' and not a recommendation. Keep it short — these are small pills in a horizontal row.")
            }
        }
    }
    
    /// The filter the Library shows, remembered in `SettingsManager.libraryFilter`. `groups` is a
    /// `UserDefaults` read plus a JSON decode, and this is read many times per body, so it is
    /// consulted only when the stored filter is Groups.
    private var filterMode: LibraryFilter {
        let stored = settingsManager.libraryFilter
        return stored == .groups ? stored.shown(hasGroups: !groups.isEmpty) : stored
    }

    /// Current profile's groups, loaded from UserDefaults.
    private var groups: [PodcastGroup] {
        _ = podcastManager.groupLibraryRevision
        guard let profileId = settingsManager.activeProfileId else { return [] }
        return PodcastGroup.loadGroups(forProfileId: profileId)
    }
    
    var filteredSubscriptions: [Podcast] {
        var podcasts = podcastManager.subscriptions
        
        // Text search
        if !searchText.isEmpty {
            podcasts = podcasts.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
        }
        
        // Category filter (groups mode handled separately in body).
        //
        // A show qualifies when any of its episodes matches the filter, using the
        // very same per-episode rule the episode lens applies — see
        // `LibraryEpisodeList.matches`. Spelling the three cases out separately here
        // is what let the hide check drift: Unplayed excluded shelved episodes and
        // Downloaded / In Progress did not.
        //
        // `filterMode` is a `UserDefaults` read, so it is read once here and the per-episode
        // closure uses the local.
        let filter = filterMode
        switch filter {
        case .all, .groups:
            break
        case .downloaded, .unplayed, .inProgress, .favorites:
            podcasts = podcasts.filter { podcast in
                podcast.episodes.contains {
                    LibraryEpisodeList.matches($0, filter: filter,
                                               isDownloaded: downloadManager.isDownloaded,
                                               isHidden: isEpisodeGuidHidden,
                                               isFavorite: isEpisodeGuidFavorite)
                }
            }
        }

        // Ordering is applied last, and never writes: `LibrarySort` reads
        // `sortOrder` for Custom and leaves it untouched for every other mode,
        // so a trip through A–Z cannot destroy a hand-built order. Drag-reorder
        // is disabled outside Custom for the same reason (see the Sort By
        // picker), which keeps `reorderSubscriptions`'s index arithmetic
        // operating on the one ordering that matches `sortOrder`.
        return LibrarySort.sorted(podcasts, by: settingsManager.librarySortOrder)
    }

    /// Groups is podcast-only, so it forces the podcast lens regardless of the stored preference.
    private var effectiveLens: LibraryLens {
        filterMode == .groups ? .podcasts : settingsManager.libraryLens
    }

    /// Whether the search query is long enough to trigger episode search.
    private var isEpisodeSearchActive: Bool {
        searchText.count >= LibrarySearchService.minimumQueryLength
    }

    var body: some View {
        let opensGenrePreview = $manageGroupsOpensGenrePreview
        let manageGroups = $showManageGroups
        // Read here, not only in the sheet's closure: a value read only there is captured stale when it is set in the same
        // action that presents the sheet, and Manage Groups would open without the genre preview.
        let sheetOpensGenrePreview = manageGroupsOpensGenrePreview
        NavigationStack(path: $libraryPath) {
            VStack(spacing: 0) {
                // An import's progress, then its summary.
                if let podcastImporter {
                    ImportProgressBanner(
                        importer: podcastImporter,
                        onSearch: { navigationState.searchForPodcast(named: $0) },
                        addWithPassword: { url, username, password in
                            try await podcastManager.addSubscription(url: url, username: username, password: password)
                        })
                }
                // Filter bar
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(LibraryFilter.allCases, id: \.self) { filter in
                            // Only show Groups pill if there are groups
                            if filter == .groups && groups.isEmpty { EmptyView() }
                            else {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        settingsManager.libraryFilter = filter
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        if filter == .groups {
                                            Image(systemName: "folder.fill")
                                                .font(.caption2)
                                        }
                                        Text(filter.displayName)
                                    }
                                    .font(.subheadline.weight(filterMode == filter ? .bold : .regular))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(
                                        filterMode == filter
                                            ? Color.accentColor.opacity(0.15)
                                            : Color.gray.opacity(0.1)
                                    )
                                    .foregroundColor(filterMode == filter ? .accentColor : .primary)
                                    .clipShape(Capsule())
                                }
                                // The chip marks the active filter with weight and colour
                                // only, which VoiceOver cannot see; say the state instead.
                                .accessibilityAddTraits(filterMode == filter ? .isSelected : [])
                            }
                        }
                        
                        // "Search Details" pill — only visible when search is active
                        if isEpisodeSearchActive {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    searchDescriptions.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: searchDescriptions ? "text.magnifyingglass" : "text.magnifyingglass")
                                        .font(.caption2)
                                    Text("Search Details")
                                }
                                .font(.subheadline.weight(searchDescriptions ? .bold : .regular))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(
                                    searchDescriptions
                                        ? Color.orange.opacity(0.15)
                                        : Color.gray.opacity(0.1)
                                )
                                .foregroundColor(searchDescriptions ? ContrastPreference.chipText(.orange, contrast: contrast) : .primary)
                                .clipShape(Capsule())
                            }
                            .motionTransition(.opacity.combined(with: .scale(scale: 0.8)))
                            .accessibilityLabel("Search Details")
                            #if os(macOS)
                            .accessibilityHint(searchDescriptions ? "Searching episode descriptions. Turns this off." : "Also searches episode descriptions.")
                            #else
                            .accessibilityHint(searchDescriptions ? "Searching episode descriptions. Tap to disable." : "Tap to also search episode descriptions.")
                            #endif
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                }

                // Tips 6 (new-episode notifications) and 8 (groups), one at a time: rows under the filter bar, above the list.
                // Above the filter bar, a drawn tip hid the large title. Tip 8 is a row, not a popover on View Options: that
                // popover never presented. Empty while neither is showing.
                LibraryTipRows {
                    opensGenrePreview.wrappedValue = true
                    manageGroups.wrappedValue = true
                }
                .padding(.horizontal)
                
                // Connectivity banner
                OfflineBanner {
                    Task {
                        let strategy = settingsManager.syncConflictStrategy
                        let conflicts = await podcastManager.refreshAndSync(
                            playerManager: playerManager,
                            downloadManager: downloadManager,
                            settingsManager: settingsManager,
                            strategy: strategy
                        )
                        playerManager.deliverConflicts(conflicts, strategy: strategy)
                    }
                }
                
                if filterMode == .groups {
                    groupedListView
                } else if effectiveLens == .episodes {
                    LibraryEpisodeListView(filter: filterMode, searchText: searchText)
                } else {
                    flatListView
                }
            }
            .navigationTitle("Library")
            .searchable(text: $searchText, isPresented: $isSearchPresented, prompt: "Search podcasts & episodes")
            .onChange(of: navigationState.librarySearchRequested, initial: true) { _, requested in
                guard requested else { return }
                if navigationState.consumeLibrarySearchRequest() { isSearchPresented = true }
            }
            .task(id: "\(searchText)-\(searchDescriptions)") {
                // Debounced episode search
                guard searchText.count >= LibrarySearchService.minimumQueryLength else {
                    episodeSearchResults = []
                    showAllEpisodeResults = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                episodeSearchResults = LibrarySearchService.searchEpisodes(
                    query: searchText,
                    subscriptions: podcastManager.subscriptions,
                    includeDescriptions: searchDescriptions
                )
                showAllEpisodeResults = false
            }
            .onChange(of: searchText) { _, newValue in
                if newValue.isEmpty {
                    episodeSearchResults = []
                    showAllEpisodeResults = false
                }
            }
            .toolbar {
                if isSelectingForGroup {
                    ToolbarItem(placement: .automatic) {
                        AdaptiveToolbarButton("Done", systemImage: "checkmark", semantic: .action) {
                            isSelectingForGroup = false
                            selectedPodcasts.removeAll()
                        }
                    }
                } else {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            navigationState.switchToAddPodcasts()
                        } label: {
                            Label("Add Podcast", systemImage: "plus")
                        }
                        .accessibilityLabel(String(localized: "Add Podcast",
                                                   comment: "VoiceOver name for the Library toolbar button that opens podcast search and feed-URL entry."))
                        .macTooltip(String(localized: "Add Podcast"))
                    }
                    .prioritizeToolbarAction()

                    ToolbarItem(placement: .automatic) {
                        NavigationLink(value: "notes") {
                            Label("Notes", systemImage: "note.text")
                        }
                        .accessibilityLabel("Notes")
                        .macTooltip("Notes")
                    }
                    .prioritizeToolbarAction(false)

                    // Downloads ships hidden in the tab-bar editor — the phone's
                    // five slots are spoken for — so without an entry point here
                    // the screen is reachable only by editing the tab bar or
                    // digging through Settings → Storage. `switchToDownloads()`
                    // presents it modally when its tab is hidden, which is the
                    // case for anyone who has not turned it on.
                    ToolbarItem(placement: .automatic) {
                        Button {
                            navigationState.switchToDownloads()
                        } label: {
                            Label(LocalizedStringResource("library.downloads.button", defaultValue: "Downloads"),
                                  systemImage: "arrow.down.circle")
                        }
                        .accessibilityLabel(String(localized: "library.downloads.button",
                                                   defaultValue: "Downloads",
                                                   comment: "VoiceOver name for the Library toolbar button that opens the Downloads screen, listing every episode saved on this device."))
                        .macTooltip(String(localized: "library.downloads.button", defaultValue: "Downloads"))
                    }
                    .prioritizeToolbarAction(false)

                    // Playlists, like Downloads, ships hidden in the phone's tab bar (sixth in the seed order). Without this a
                    // listener who adds to a playlist cannot find it again; `switchToLists()` presents it modally while its tab
                    // is hidden.
                    ToolbarItem(placement: .automatic) {
                        Button {
                            navigationState.switchToLists()
                        } label: {
                            Label("Playlists", systemImage: "music.note.list")
                        }
                        .accessibilityLabel("Playlists")
                        .macTooltip("Playlists")
                    }
                    .prioritizeToolbarAction(false)

                    ToolbarItem(placement: .automatic) {
                        Menu {
                            // Lens toggle — hidden while Groups (podcast-only) is active.
                            if filterMode != .groups {
                                Picker("View", selection: Bindable(settingsManager).libraryLens) {
                                    Label("Podcasts", systemImage: "square.stack").tag(LibraryLens.podcasts)
                                    Label("Episodes", systemImage: "list.bullet").tag(LibraryLens.episodes)
                                }
                                .pickerStyle(.inline)
                            }

                            if effectiveLens == .episodes {
                                // Episode-lens: arrangement picker only.
                                Picker("Arrange By", selection: Bindable(settingsManager).libraryEpisodeArrangement) {
                                    ForEach(EpisodeArrangement.allCases, id: \.self) { arr in
                                        Text(arr.displayName).tag(arr)
                                    }
                                }
                                .pickerStyle(.inline)
                            } else {
                                // Podcast-lens: sort, then management actions.
                                Picker("Sort By", selection: Bindable(settingsManager).librarySortOrder) {
                                    ForEach(LibrarySortOrder.allCases, id: \.self) { order in
                                        Text(order.displayName).tag(order)
                                    }
                                }
                                .pickerStyle(.inline)

#if os(iOS)
                                Divider()

                                Button {
                                    isEditing.toggle()
                                } label: {
                                    Label(isEditing ? "Done Reordering" : "Reorder", systemImage: "arrow.up.arrow.down")
                                }
                                // Dragging writes `sortOrder`, which only the
                                // Custom sort reads — so reordering while sorted
                                // A–Z would accept the drag and visibly change
                                // nothing. Disabled rather than hidden, so the
                                // affordance stays where the user expects it and
                                // the Sort By picker directly above explains why
                                // it is unavailable.
                                .disabled(settingsManager.librarySortOrder != .custom)
#endif

                                Divider()

                                Button {
                                    showManageGroups = true
                                } label: {
                                    Label("Create Group", systemImage: "folder.badge.plus")
                                }

                                Button {
                                    if groups.isEmpty {
                                        showNoGroupsAlert = true
                                    } else {
                                        isSelectingForGroup = true
                                        selectedPodcasts.removeAll()
                                    }
                                } label: {
                                    Label("Move to Group", systemImage: "folder")
                                }
                            }

#if os(iOS)
                            if let transcriptTools {
                                Divider()

                                Button {
                                    transcriptTools.openTranscriptSearch()
                                } label: {
                                    Label(String(localized: "Transcript Search", defaultValue: "Transcript Search"),
                                          systemImage: "text.magnifyingglass")
                                }
                                // The same hint the reader's Tools menu gives this action (TranscriptListSheet).
                                .accessibilityHint(TranscriptDeviceCopy.searchQueryHint(.current))
                            }
#endif
                        } label: {
                            Label(LocalizedStringResource("a11y.library.options", defaultValue: "View Options"),
                                  systemImage: "ellipsis.circle")
                        }
                        .accessibilityLabel(String(localized: "a11y.library.options",
                                                   defaultValue: "View Options",
                                                   comment: "VoiceOver name for the Library toolbar menu holding the Podcasts/Episodes view toggle, the sort order, and the management actions."))
                        .macTooltip(String(localized: "a11y.library.options", defaultValue: "View Options"))
                    }
                    .prioritizeToolbarAction()
                }
            }
            .navigationDestination(for: Podcast.self) { podcast in
                PodcastDetailView(podcast: podcast)
            }
            .navigationDestination(for: String.self) { route in
                if route == "notes" {
                    NotesView()
                }
            }
            .overlay {
                // Podcast-lens empty state only. The episode lens shows its own "No Episodes"
                // ContentUnavailableView, so suppress this one there to avoid two overlapping
                // empty states when the library is empty. (effectiveLens is forced to .podcasts
                // under Groups, so Groups behavior is unchanged.)
                if podcastManager.subscriptions.isEmpty && effectiveLens == .podcasts {
                    ContentUnavailableView {
                        if dynamicTypeSize.isAccessibilitySize {
                            Label("No Podcasts", systemImage: "waveform").labelStyle(.titleOnly)
                        } else {
                            Label("No Podcasts", systemImage: "waveform")
                        }
                    } description: {
                        emptyLibraryHint
                    } actions: {
                        // Hidden when this window has no importer (a macOS sheet inherits no environment): the sheet would be empty.
                        if podcastImporter != nil {
                            Button {
                                showImport = true
                            } label: {
                                Label(ImportStrings.importFromAnotherApp, systemImage: "square.and.arrow.down")
                                    .frame(minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityHint(ImportStrings.opensImportScreen)
                        }
                    }
                }
            }
            .importSourceSheet(isPresented: $showImport)
            // Tip 8 (groups): eligible with enough followed shows and no group; any group retires it.
            .task(id: GroupsTipKey(followed: podcastManager.subscriptions.count, groups: groups.count)) {
                let verdict = GroupsTipEligibility.verdict(followedShows: podcastManager.subscriptions.count, groupCount: groups.count)
                TipsCenter.shared.setEligible(.groups, verdict == .eligible)
                if verdict == .retire { TipsCenter.shared.featureUsed(.groups) }
            }
            .sheet(isPresented: $showManageGroups, onDismiss: { manageGroupsOpensGenrePreview = false }) {
                ManageGroupsView(opensGenrePreview: sheetOpensGenrePreview)
                    .environment(settingsManager)
                    .environment(podcastManager)
            }
            .sheet(item: $moveToGroupPodcast) { podcast in
                MoveToGroupSheet(podcast: podcast, groups: groups)
                    .environment(podcastManager)
            }
            .sheet(isPresented: $showBulkMoveSheet) {
                BulkMoveToGroupSheet(
                    podcasts: podcastManager.subscriptions.filter { selectedPodcasts.contains($0.url) },
                    groups: groups
                ) {
                    isSelectingForGroup = false
                    selectedPodcasts.removeAll()
                }
                .environment(podcastManager)
            }
            .alert("No Groups Yet", isPresented: $showNoGroupsAlert) {
                Button("Create Group") { showManageGroups = true }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("Create a group first, then you can move podcasts into it.")
            }
            // Multi-select floating button
            .overlay(alignment: .bottom) {
                if isSelectingForGroup && !selectedPodcasts.isEmpty {
                    Button {
                        showBulkMoveSheet = true
                    } label: {
                        Label("Move \(selectedPodcasts.count) Selected", systemImage: "folder")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    // A custom label: without `.plain` macOS draws its button bezel around it.
                    .buttonStyle(.plain)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .motionTransition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isSelectingForGroup)
            .animation(.easeInOut(duration: 0.2), value: selectedPodcasts.count)
            .sheet(item: $episodeDetailItem) { episode in
                // macOS sheets are separate windows that do NOT inherit @Observable
                // environments — inject everything EpisodeDetailSheet reads (mirrors
                // the HomeView / QueueView / PodcastDetailView call sites).
                EpisodeDetailSheet(episode: episode)
                    .environment(playerManager)
                    .environment(podcastManager)
                    .environment(downloadManager)
                    .environment(settingsManager)
                    .environment(navigationState)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptTools, transcriptTools)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .modelContext(modelContext)
            }
            .confirmationDialog("Keep Downloads?",
                                isPresented: Binding(get: { pendingUnsubscribe != nil },
                                                     set: { if !$0 { pendingUnsubscribe = nil } }),
                                titleVisibility: .visible,
                                presenting: pendingUnsubscribe) { pending in
                Button("Keep Downloads") { unsubscribe(pending, downloads: .keep) }
                Button("Delete Downloads", role: .destructive) { unsubscribe(pending, downloads: .delete) }
                Button("Cancel", role: .cancel) { }
            } message: { pending in
                Text("Keep the episodes you downloaded from \(pending.title), or delete them?")
            }
#if os(macOS)
            .confirmationDialog(
                "Unsubscribe from \(unsubscribeName)?",
                isPresented: $showUnsubscribeDialog,
                titleVisibility: .visible
            ) {
                Button("Unsubscribe", role: .destructive) {
                    if let podcast = podcastToUnsubscribe {
                        Task { if await podcastManager.removeSubscription(podcast) { ultraStore?.scheduler.kick() } }
                    }
                    podcastToUnsubscribe = nil
                }
                Button("Cancel", role: .cancel) {
                    podcastToUnsubscribe = nil
                }
            }
#endif
            .onAppear {
                handlePendingPodcastNavigation()
                applyPendingLibraryFilter()
            }
            .onChange(of: navigationState.podcastToNavigate) { _, podcast in
                if podcast != nil {
                    handlePendingPodcastNavigation()
                }
            }
            .onChange(of: navigationState.libraryFilterToApply) { _, requested in
                if requested != nil {
                    applyPendingLibraryFilter()
                }
            }
        }
    }

    /// The empty-library hint: the iOS text says Tap, the Mac's says Click.
    private var emptyLibraryHint: Text {
        #if os(macOS)
        return Text("Click + to search and add podcasts.")
        #else
        return Text("Tap + to search and add podcasts.")
        #endif
    }

    /// Consume `navigationState.podcastToNavigate` and push it onto the library nav stack.
    private func handlePendingPodcastNavigation() {
        guard let podcast = navigationState.podcastToNavigate else { return }
        navigationState.podcastToNavigate = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            libraryPath.append(podcast)
        }
    }

    /// Consume `navigationState.libraryFilterToApply` and switch to that lens.
    ///
    /// Also called from `.onAppear`, not just `.onChange`: `openLibrary(filter:)`
    /// sets `libraryFilterToApply` and `selectedTab` in the same call, and
    /// `TabView` mounts this view's `.onChange` modifier only once it becomes
    /// the selected tab — by then the value has already transitioned from `nil`
    /// to the requested filter, so `.onChange` alone never observes the change
    /// and this had no effect until `.onAppear` also drained it. Same shape as
    /// `handlePendingPodcastNavigation`.
    private func applyPendingLibraryFilter() {
        guard let requested = navigationState.libraryFilterToApply else { return }
        settingsManager.libraryFilter = requested
        navigationState.libraryFilterToApply = nil
    }

    // MARK: - Flat List (All / Downloaded / Unplayed / In Progress)
    
    private var flatListView: some View {
        List {


            // Podcast matches. Filtered and sorted once per render, not once per use: the sort reads every
            // podcast's episode list.
            let ordered = filteredSubscriptions
            if isEpisodeSearchActive && !ordered.isEmpty {
                Section {
                    ForEach(ordered) { podcast in
                        podcastRow(podcast)
                    }
                } header: {
                    Text("Podcasts")
                }
            } else if !isEpisodeSearchActive {
                ForEach(ordered, id: \.url) { podcast in
                    if isSelectingForGroup {
                        selectableRow(podcast)
                    } else {
                        podcastRow(podcast, movableWithin: ordered)
                    }
                }
                .onDelete { indexSet in
                    for idx in indexSet {
                        let podcast = ordered[idx]
                        if podcastManager.hasDownloads(of: podcast) {
                            pendingUnsubscribe = PendingUnsubscribe(podcast)
                        } else {
                            Task { if await podcastManager.removeSubscription(podcast) { ultraStore?.scheduler.kick() } }
                        }
                    }
                }
                .adaptiveReorderable(legacyMove: { from, to in
                    podcastManager.reorderSubscriptions(from: from, to: to, filteredList: ordered)
                })
            }
            
            // Episode matches
            if isEpisodeSearchActive && !episodeSearchResults.isEmpty {
                Section {
                    let displayResults = showAllEpisodeResults
                        ? episodeSearchResults
                        : Array(episodeSearchResults.prefix(10))
                    ForEach(displayResults, id: \.episode.guid) { result in
                        Button {
                            episodeDetailItem = result.episode
                        } label: {
                            EpisodeSearchRow(result: result)
                        }
                        .buttonStyle(.plain)
                        .adaptiveEpisodeDragSource { .episode(result.episode) }
                    }
                    if !showAllEpisodeResults && episodeSearchResults.count > 10 {
                        Button {
                            withAnimation { showAllEpisodeResults = true }
                        } label: {
                            Text("Show All \(episodeSearchResults.count) Results")
                                .font(.subheadline)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                } header: {
                    HStack {
                        Text("Episodes")
                        Spacer()
                        Text(episodeSearchResults.count, format: .number)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .adaptiveReorderContainer(
            for: Podcast.self, itemID: \.url,
            isEnabled: settingsManager.librarySortOrder == .custom
                && !isEpisodeSearchActive && !isSelectingForGroup && filterMode != .groups
        ) { sourceIDs, destinationID in
            let logger = Logger(subsystem: "com.yourpods", category: "library")
            guard settingsManager.librarySortOrder == .custom,
                  !isEpisodeSearchActive, !isSelectingForGroup, filterMode != .groups else {
                logger.debug("⟦reorder⟧ library rejected reason=unavailable")
                return
            }
            let ordered = filteredSubscriptions
            guard let move = IdentityReorder.arguments(
                moving: sourceIDs, before: destinationID, in: ordered.map(\.url)
            ) else {
                logger.debug("⟦reorder⟧ library rejected reason=stale-or-invalid-or-no-op")
                return
            }
            podcastManager.reorderSubscriptions(from: move.from, to: move.to, filteredList: ordered)
            logger.debug("⟦reorder⟧ library accepted")
        }
        .miniPlayerScrollInset()
        #if os(iOS)
        .environment(\.editMode, .constant(isEditing ? .active : .inactive))
        #endif
        .refreshable {
            let strategy = settingsManager.syncConflictStrategy
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                strategy: strategy
            )
            playerManager.deliverConflicts(conflicts, strategy: strategy)
        }
    }
    
    // MARK: - Grouped List
    
    private var groupedListView: some View {
        List {
            // Manage Groups button
            Button {
                showManageGroups = true
            } label: {
                Label("Manage Groups", systemImage: "folder.badge.gearshape")
                    .foregroundStyle(Color.accentColor)
            }
            
            // Grouped sections
            let visible = filteredSubscriptions
            // A show under a folder this profile does not hold is listed under Ungrouped, not dropped.
            let grouping = PodcastGroup.grouping(of: visible, groups: groups)
            ForEach(groups) { group in
                let groupPodcasts = grouping.byGroup[group.id] ?? []
                if !groupPodcasts.isEmpty || !searchText.isEmpty {
                    Section {
                        if !collapsedGroups.contains(group.id) {
                            ForEach(groupPodcasts) { podcast in
                                if isSelectingForGroup {
                                    selectableRow(podcast)
                                } else {
                                    podcastRow(podcast)
                                }
                            }
                        }
                    } header: {
                        groupHeader(group: group, count: groupPodcasts.count)
                    }
                }
            }
            
            // Ungrouped section
            let ungrouped = grouping.ungrouped
            if !ungrouped.isEmpty {
                Section {
                    if !collapsedGroups.contains("_ungrouped") {
                        ForEach(ungrouped) { podcast in
                            if isSelectingForGroup {
                                selectableRow(podcast)
                            } else {
                                podcastRow(podcast)
                            }
                        }
                    }
                } header: {
                    groupHeader(
                        group: PodcastGroup(id: "_ungrouped", name: "Ungrouped", iconName: "tray"),
                        count: ungrouped.count
                    )
                }
            }
        }
        .listStyle(.plain)
        .miniPlayerScrollInset()
        .refreshable {
            let strategy = settingsManager.syncConflictStrategy
            let conflicts = await podcastManager.refreshAndSync(
                playerManager: playerManager,
                downloadManager: downloadManager,
                settingsManager: settingsManager,
                strategy: strategy
            )
            playerManager.deliverConflicts(conflicts, strategy: strategy)
        }
    }
    
    // MARK: - Group Header
    
    @ViewBuilder
    private func groupHeader(group: PodcastGroup, count: Int) -> some View {
        let isUngrouped = group.id == "_ungrouped"
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if collapsedGroups.contains(group.id) {
                    collapsedGroups.remove(group.id)
                } else {
                    collapsedGroups.insert(group.id)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: collapsedGroups.contains(group.id) ? "chevron.right" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
                
                Image(systemName: group.iconName ?? "folder.fill")
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
                
                Text(group.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                
                // Decoration around a number: the parentheses are not a
                // sentence, and `.number` is what localizes the digits.
                Text(verbatim: "(\(count.formatted(.number)))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                
                Spacer()
            }
        }
        .textCase(nil)
        .accessibilityValue(collapsedGroups.contains(group.id) ? "Collapsed" : "Expanded")
        .accessibilityAddTraits(.isHeader)
        .contextMenu {
            if !isUngrouped {
                let idx = groups.firstIndex(where: { $0.id == group.id })
                
                if let idx, idx > 0 {
                    Button {
                        moveGroup(group, direction: .up)
                    } label: {
                        Label("Move Up", systemImage: "arrow.up")
                    }
                }
                
                if let idx, idx < groups.count - 1 {
                    Button {
                        moveGroup(group, direction: .down)
                    } label: {
                        Label("Move Down", systemImage: "arrow.down")
                    }
                }
            }
        }
    }
    
    private enum MoveDirection { case up, down }
    
    private func moveGroup(_ group: PodcastGroup, direction: MoveDirection) {
        guard let profileId = settingsManager.activeProfileId else { return }
        var mutableGroups = PodcastGroup.loadGroups(forProfileId: profileId)
        guard let idx = mutableGroups.firstIndex(where: { $0.id == group.id }) else { return }
        
        let targetIdx = direction == .up ? idx - 1 : idx + 1
        guard mutableGroups.indices.contains(targetIdx) else { return }
        
        mutableGroups.swapAt(idx, targetIdx)
        for i in mutableGroups.indices {
            mutableGroups[i].sortOrder = i
        }
        PodcastGroup.saveGroups(mutableGroups, forProfileId: profileId)
        podcastManager.groupLibraryDidChange()
    }
    
    // MARK: - Selectable Row (Multi-select mode)
    
    private func selectableRow(_ podcast: Podcast) -> some View {
        Button {
            if selectedPodcasts.contains(podcast.url) {
                selectedPodcasts.remove(podcast.url)
            } else {
                selectedPodcasts.insert(podcast.url)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selectedPodcasts.contains(podcast.url) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selectedPodcasts.contains(podcast.url) ? Color.accentColor : Color.secondary)
                
                PodcastRow(podcast: podcast, unplayedCount: unplayedCount(podcast))
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedPodcasts.contains(podcast.url) ? .isSelected : [])
    }

    /// Answers the Keep Downloads? question. The show is looked up live: a sync can have removed it while the
    /// question was open, and then there is nothing left to unsubscribe from.
    private func unsubscribe(_ pending: PendingUnsubscribe, downloads: UnsubscribeDownloads) {
        guard let podcast = podcastManager.subscriptions.first(where: { $0.url == pending.url }) else { return }
        Task { if await podcastManager.removeSubscription(podcast, downloads: downloads) { ultraStore?.scheduler.kick() } }
    }

    // MARK: - Context Menu

#if os(macOS)
    /// The title in the confirmation dialog; a plain identifier keeps the interpolation a simple
    /// `%@` for the catalog.
    private var unsubscribeName: String { podcastToUnsubscribe?.title ?? "" }

    private func askToUnsubscribe(_ podcast: Podcast) {
        if podcastManager.hasDownloads(of: podcast) {
            pendingUnsubscribe = PendingUnsubscribe(podcast)
        } else {
            podcastToUnsubscribe = podcast
            showUnsubscribeDialog = true
        }
    }

    /// Moves a podcast one place in the Library's custom order. The index is found when the action
    /// runs, against the live list.
    private func movePodcast(_ podcast: Podcast, _ direction: RowMove.Direction) {
        let ordered = filteredSubscriptions
        guard let index = ordered.firstIndex(where: { $0.url == podcast.url }),
              let step = RowMove.arguments(at: index, direction, count: ordered.count) else { return }
        podcastManager.reorderSubscriptions(from: step.from, to: step.to, filteredList: ordered)
    }
#endif

    /// The directions a row can move: only on the Mac, only in the flat list, only in Custom order.
    private func availableMoves(for podcast: Podcast, within ordered: [Podcast]?) -> [RowMove.Direction] {
#if os(macOS)
        guard let ordered, settingsManager.librarySortOrder == .custom,
              let index = ordered.firstIndex(where: { $0.url == podcast.url }) else { return [] }
        return RowMove.available(at: index, count: ordered.count)
#else
        return []
#endif
    }

    /// One subscription: opens the podcast, with its context menu. On the Mac it also takes the
    /// keyboard and VoiceOver actions: Delete asks to unsubscribe, ⌥↑ and ⌥↓ move it when the list
    /// is in Custom order.
    @ViewBuilder
    private func podcastRow(_ podcast: Podcast, movableWithin ordered: [Podcast]? = nil) -> some View {
        let moves = availableMoves(for: podcast, within: ordered)
        NavigationLink(value: podcast) {
            PodcastRow(podcast: podcast, unplayedCount: unplayedCount(podcast))
        }
        .contextMenu { podcastContextMenu(podcast, moves: moves) }
#if os(macOS)
        .modifier(PodcastRowKeyboard(moves: moves,
                                     onUnsubscribe: { askToUnsubscribe(podcast) },
                                     onMove: { movePodcast(podcast, $0) }))
#endif
    }

    @ViewBuilder
    private func podcastContextMenu(_ podcast: Podcast, moves: [RowMove.Direction] = []) -> some View {
        // Group actions
        if groups.isEmpty {
            Button {
                showManageGroups = true
            } label: {
                Label("New Group…", systemImage: "folder.badge.plus")
            }
        } else {
            Button {
                moveToGroupPodcast = podcast
            } label: {
                Label("Move to Group…", systemImage: "folder")
            }
            
            Button {
                showManageGroups = true
            } label: {
                Label("New Group…", systemImage: "folder.badge.plus")
            }
            
            // A show under a folder this profile does not hold (removed elsewhere, or another profile's) is listed as ungrouped,
            // so it is not offered a removal.
            if PodcastGroup.effectiveGroupId(podcast.groupId, knownGroupIds: Set(groups.map(\.id))) != nil {
                Button {
                    podcastManager.setGroupFromUser(nil, for: [podcast])
                } label: {
                    Label("Remove from Group", systemImage: "folder.badge.minus")
                }
            }
        }
        
#if os(iOS)
        Divider()

        // Reorder
        Button {
            isEditing.toggle()
        } label: {
            Label(isEditing ? "Done Reordering" : "Reorder Library", systemImage: "arrow.up.arrow.down")
        }
#else
        if !moves.isEmpty {
            Divider()
            if moves.contains(.up) {
                Button { movePodcast(podcast, .up) } label: { Label("Move Up", systemImage: "arrow.up") }
            }
            if moves.contains(.down) {
                Button { movePodcast(podcast, .down) } label: { Label("Move Down", systemImage: "arrow.down") }
            }
        }
        Divider()
        Button(role: .destructive) { askToUnsubscribe(podcast) } label: {
            Label("Unsubscribe", systemImage: "minus.circle")
        }
#endif
    }
    
    /// Count unplayed episodes since markedPlayedBefore, ignoring shelved ones.
    private func unplayedCount(_ podcast: Podcast) -> Int {
        podcast.episodes.filter { EpisodeFilterPredicate.isUnplayed($0, isHidden: isEpisodeHidden) }.count
    }

    /// Hidden-ness lives in `EpisodeActionSyncService`, not on the model.
    private func isEpisodeHidden(_ ep: Episode) -> Bool {
        isEpisodeGuidHidden(ep.guid)
    }

    /// GUID-keyed twin of `isEpisodeHidden`, for the shared filter rule.
    private func isEpisodeGuidFavorite(_ guid: String) -> Bool {
        podcastManager.episodeActionSync.isFavorite(guid: guid)
    }

    /// GUID-keyed twin of `isEpisodeHidden`, for the shared filter rule.
    private func isEpisodeGuidHidden(_ guid: String) -> Bool {
        podcastManager.episodeActionSync.isHidden(guid: guid)
    }
}

// MARK: - Subviews

struct PodcastRow: View {
    @Environment(\.colorSchemeContrast) private var contrast
    let podcast: Podcast
    let unplayedCount: Int
    
    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                CachedAsyncImage(url: URL(string: podcast.logoUrl ?? "")) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                        .overlay {
                            Image(systemName: "waveform")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                
                if podcast.requiresAuth {
                    Image(systemName: "lock.fill")
                        .accessibilityHidden(true)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .padding(3)
                        .background(Color.orange, in: Circle())
                        .offset(x: 4, y: 4)
                }
            }
            
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(podcast.title)
                        .font(.body.bold())
                        .lineLimit(1)
                    
                    if podcast.explicit == true {
                        Text(String(localized: "badge.explicit.short",
                                    defaultValue: "E",
                                    comment: "One- or two-character badge marking explicit content, shown in a small red pill beside a title. Keep it as short as possible — the pill does not grow. English uses 'E'; use whatever short form your language's store convention uses."))
                            .accessibilityHidden(true)
                            .font(.system(size: 8, weight: .black))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.12))
                            .foregroundStyle(ContrastPreference.chipText(.red, contrast: contrast))
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                    }
                    
                    if podcast.isComplete {
                        Image(systemName: "checkmark.seal.fill")
                            .accessibilityHidden(true)
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                    
                    if unplayedCount > 0 {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                }
                
                if let author = podcast.author {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                
                HStack(spacing: 4) {
                    if unplayedCount > 0 {
                        Text("\(unplayedCount) unplayed")
                            .foregroundStyle(Color.accentColor)
                        Text(verbatim: "•")
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    Text("\(podcast.episodes.filter { !$0.isStale }.count) total")
                        .foregroundStyle(.tertiary)
                }
                .font(.caption2)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// A show about to be unsubscribed whose downloads need a decision. The question stays open while a sync can run,
/// and a sync that removes the show deletes its model, which a dialog holding the `Podcast` would then read when it
/// draws. So the title and URL are read when the question is asked.
private struct PendingUnsubscribe {
    let url: String
    let title: String

    init(_ podcast: Podcast) {
        url = podcast.url
        title = podcast.title
    }
}

#if os(macOS)
/// The Mac keyboard and VoiceOver path for a Library podcast row. Delete asks to unsubscribe (the
/// dialog confirms), ⌥↑ and ⌥↓ move the row when the list is in Custom order, and the same are named
/// VoiceOver actions, the moves offered only when they can happen.
private struct PodcastRowKeyboard: ViewModifier {
    let moves: [RowMove.Direction]
    let onUnsubscribe: () -> Void
    let onMove: (RowMove.Direction) -> Void

    func body(content: Content) -> some View {
        content
            .onDeleteCommand(perform: onUnsubscribe)
            // Arrow keys also carry .numericPad and .function, so never compare modifiers with ==. Mask to the four user modifiers.
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .option,
                      moves.contains(.up) else { return .ignored }
                onMove(.up)
                return .handled
            }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .option,
                      moves.contains(.down) else { return .ignored }
                onMove(.down)
                return .handled
            }
            .accessibilityActions {
                Button("Unsubscribe", action: onUnsubscribe)
                if moves.contains(.up) { Button("Move Up") { onMove(.up) } }
                if moves.contains(.down) { Button("Move Down") { onMove(.down) } }
            }
    }
}
#endif

// MARK: - Move to Group Sheet

private struct MoveToGroupSheet: View {
    let podcast: Podcast
    let groups: [PodcastGroup]
    @Environment(\.dismiss) private var dismiss
    @Environment(PodcastManager.self) private var podcastManager
    
    var body: some View {
        NavigationStack {
            List {
                // Ungrouped option
                Button {
                    podcastManager.setGroupFromUser(nil, for: [podcast])
                    dismiss()
                } label: {
                    HStack {
                        Label("Ungrouped", systemImage: "tray")
                        Spacer()
                        if PodcastGroup.effectiveGroupId(podcast.groupId, knownGroupIds: Set(groups.map(\.id))) == nil {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                
                ForEach(groups) { group in
                    Button {
                        podcastManager.setGroupFromUser(group.id, for: [podcast])
                        dismiss()
                    } label: {
                        HStack {
                            Label(group.name, systemImage: group.iconName ?? "folder.fill")
                            Spacer()
                            if podcast.groupId == group.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Move to Group")
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Cancel", systemImage: "xmark", semantic: .cancel) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Bulk Move to Group Sheet

private struct BulkMoveToGroupSheet: View {
    let podcasts: [Podcast]
    let groups: [PodcastGroup]
    let onComplete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(PodcastManager.self) private var podcastManager
    
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(String(localized: "library.selection.podcastCount",
                                defaultValue: "\(podcasts.count) podcasts selected",
                                comment: "How many podcasts the user has selected in the library's multi-select mode. Argument 1 is the count. Plural rules live in the catalog."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                
                Section("Choose a Group") {
                    ForEach(groups) { group in
                        Button {
                            movePodcasts(to: group)
                        } label: {
                            Label(group.name, systemImage: group.iconName ?? "folder.fill")
                        }
                    }
                }
            }
            .navigationTitle("Move to Group")
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Cancel", systemImage: "xmark", semantic: .cancel) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
    
    private func movePodcasts(to group: PodcastGroup) {
        podcastManager.setGroupFromUser(group.id, for: podcasts)
        dismiss()
        onComplete()
    }
}

// MARK: - Episode Search Row

struct EpisodeSearchRow: View {
    let result: EpisodeSearchResult
    
    var body: some View {
        HStack(spacing: 12) {
            // Episode artwork
            CachedAsyncImage(url: URL(string: result.episode.imageUrl ?? result.episode.podcast?.logoUrl ?? "")) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                    .overlay {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            
            VStack(alignment: .leading, spacing: 3) {
                Text(result.episode.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                
                if let podcastTitle = result.episode.podcastTitle {
                    Text(podcastTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                
                HStack(spacing: 6) {
                    if let pubDate = result.episode.pubDate {
                        Text(pubDate.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    
                    if result.matchType == .description {
                        Text("description match")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }
                
                // Snippet for description matches
                if let snippet = result.snippet {
                    Text(snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .italic()
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(searchResultAccessibilityLabel)
    }
    
    /// Named for what it labels, not for the modifier it feeds: the guard's
    /// approved-producer list is matched by prefix, and a bare
    /// `accessibilityLabel` would wave through any same-named variable
    /// elsewhere in this 1,000-line file.
    private var searchResultAccessibilityLabel: String {
        var parts = [result.episode.title]
        if let podcastTitle = result.episode.podcastTitle {
            parts.append(String(localized: "a11y.activity.fromPodcast",
                                defaultValue: "from \(podcastTitle)",
                                comment: "VoiceOver: names the show an episode belongs to. The argument is the podcast title."))
        }
        if result.matchType == .description {
            parts.append(String(localized: "a11y.search.matchedInDescription",
                                defaultValue: "matched in episode description",
                                comment: "VoiceOver: this search result matched the episode's description rather than its title."))
        }
        return parts.joined(separator: EpisodeAccessibility.listSeparator)
    }
}
