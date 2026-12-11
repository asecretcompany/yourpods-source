import SwiftUI
import SwiftData
import os

/// Episode list for a specific podcast. Port of episode_list_screen.dart.
struct PodcastDetailView: View {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.dismiss) private var dismiss
    private static let ultraLog = Logger(subsystem: "com.yourpods", category: "ultra")
    let podcast: Podcast
    /// Whether the show was a stored row when the page opened. After a delete is saved the model reports
    /// `isDeleted == false` and no context, so provenance is captured at open (`EpisodeExportLiveness`).
    @State private var wasStored: Bool

    init(podcast: Podcast) {
        self.podcast = podcast
        _wasStored = State(initialValue: podcast.modelContext != nil)
    }

    /// True for an account without Ultra whose session's showcase list names this podcast. The keyed task below
    /// runs again when this flips, so a list that lands after the page opened still starts the read. An Ultra account's page already
    /// reads its states through `UltraAutoChip`. The body reads this on every pass, so the cheap `mayShowResults` check comes before
    /// the one that parses the podcast's URL: a Vault or gPodder profile's page parses nothing.
    private var showcaseStatesKey: Bool {
        ultraStore?.isEnabled != true && ultraStore?.mayShowResults == true && ultraStore?.isShowcase(feedUrl: podcast.url) == true
    }

    /// Reads a showcase podcast's episode states, so its rows can draw their marks. Held states are not read again. Every guard that
    /// fires is logged.
    @MainActor
    private func loadShowcaseStates() async {
        // A sync may delete the show between the task being keyed and it running: never read the model's URL then.
        guard !podcastIsGone, showcaseStatesKey, let store = ultraStore else {
            Self.ultraLog.debug("⟦ULTRA⟧ podcast page: no showcase states read (Ultra is on, not a showcase podcast, or the show is gone)")
            return
        }
        await store.loadFeed(feedUrl: podcast.url, fresh: false)
        Self.ultraLog.debug("⟦ULTRA⟧ podcast page: showcase states read")
    }

    /// True once a sync (a remote unsubscribe) deleted the show this page opened on.
    private var podcastIsGone: Bool {
        EpisodeExportLiveness.isGone(wasStored: wasStored, isDeleted: podcast.isDeleted,
                                     hasContext: podcast.modelContext != nil)
    }
    
    @State private var showSettings = false
    /// Whether TipKit allows tip 5 now: its inline row is in the list only then (an empty list row still draws a cell).
    @State private var settingsTipDisplayable = false
    @State private var isRefreshing = false
    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var savedListSheetItem: SavedListSheetItem?
    @State private var showMarkAllConfirmation = false
    @State private var showHideOlderConfirmation = false
    @State private var episodeToDeleteDownload: Episode?
    @State private var isDescriptionExpanded = false
    /// The description rendered with its links, and the description it was rendered from. Computed in a task because the render
    /// is WebKit-backed.
    @State private var formattedDescription: (source: String, text: AttributedString)?
    @AppStorage("skipDeleteDownloadConfirmation") private var skipDeleteConfirmation = false
    @AppStorage("showHiddenEpisodes") private var showHidden = false

    /// Multi-select mode, entered from the toolbar's Select button.
    @State private var isSelecting = false
    /// Chosen episodes, by guid. Guids rather than `Episode` so a feed refresh
    /// that re-materialises the models mid-selection cannot strand a stale
    /// object reference in the set.
    @State private var selectedGuids: Set<String> = []
    @State private var showBulkUnhideConfirmation = false
    /// Bumped after every bulk action so the undo row re-reads the durable
    /// store. `BulkActionUndoStore` is backed by `UserDefaults`, which SwiftUI
    /// does not observe.
    @State private var undoRevision = 0
    
    private var hiddenCount: Int {
        podcastManager.episodeActionSync.hiddenGuids(for: podcast).count
    }

    /// Hidden-ness lives in `EpisodeActionSyncService`, not on the model.
    private func isEpisodeHidden(_ ep: Episode) -> Bool {
        podcastManager.episodeActionSync.isHidden(guid: ep.guid)
    }

    /// This podcast's chosen episode order, with "never chosen" resolved to the
    /// app-wide default so an upgrade reorders nothing.
    private var sortOrder: EpisodeSortOrder {
        podcast.effectiveSettings.resolvedEpisodeSortOrder
    }

    /// The most recent reversible action for this podcast.
    ///
    /// Reads `undoRevision` so the row refreshes after an action lands.
    private var pendingUndo: BulkActionUndo? {
        _ = undoRevision
        return podcastManager.mostRecentBulkAction(for: podcast)
    }

    private func selectedEpisodes(from episodes: [Episode]) -> [Episode] {
        episodes.filter { selectedGuids.contains($0.guid) }
    }

    /// Leaves selection mode and clears the selection.
    private func endSelection() {
        isSelecting = false
        selectedGuids.removeAll()
    }

    /// Runs a bulk action, then leaves selection mode and refreshes the undo row.
    private func performBulk(_ action: () -> Void) {
        action()
        undoRevision += 1
        endSelection()
    }

    /// Applies the Hide Played / Show Hidden visibility rules to an
    /// already-computed episode list. Takes `allEpisodes` as a parameter
    /// (rather than reading a stored/computed property) so callers control how
    /// often the expensive filter+sort behind it re-runs — see the
    /// comment on `body`.
    private func computeVisibleEpisodes(from allEpisodes: [Episode]) -> [Episode] {
        EpisodeVisibility.visible(
            allEpisodes,
            hidePlayed: settingsManager.hidePlayedEpisodes,
            showHidden: showHidden,
            isHidden: isEpisodeHidden
        )
    }

    /// The toolbar's gear, which opens this show's Podcast Settings.
    private var settingsGearButton: some View {
        Button { showSettings = true } label: {
            Label("Podcast Settings", systemImage: "gearshape")
        }
        .accessibilityLabel("Podcast Settings")
        .macTooltip("Podcast Settings")
    }

    var body: some View {
        if podcastIsGone {
            // A sync deleted the show: close before any read of the deleted model (the documented trap class).
            Color.clear.onAppear { dismiss() }
        } else {
            // `allEpisodes`/`playedCount`/`unplayedCount`/`visibleEpisodes`
            // used to be computed properties, each re-running (or, for playedCount/
            // unplayedCount/visibleEpisodes, re-triggering via allEpisodes) the full
            // `podcast.episodes.filter{!$0.isStale}.sorted(by: episodesByFeedOrder)`
            // on every access. Measured (source-site enumeration, following the
            // chain through each property's own internal re-reads, in the common
            // case of a podcast with both played and unplayed episodes): 18 full
            // filter+sort passes over the episode relationship per single render —
            // not the audit brief's approximate "~8x" (which only counted textual
            // `allEpisodes` call sites, not the multiplicative chain through the
            // other three properties, nor which sites actually run during a render
            // vs. only on a later tap). unplayedCount was the worst offender: each
            // of its 5 in-body reference sites re-ran allEpisodes.count *and*
            // playedCount (which itself re-ran allEpisodes) — 2 full sorts per
            // reference, ×5. Bind each once here instead; every reference below
            // (including inside the confirmationDialog closures, which run on every
            // render regardless of isPresented — confirmed empirically, not
            // assumed) now just reads the local.
            // Sorted by this podcast's own chosen order rather than always
            // newest-first. `.newestFirst` is bit-identical to the previous
            // `episodesByFeedOrder` call, so a library that has never chosen sees
            // no change.
            let allEpisodes = EpisodeOrdering.sorted(
                podcast.episodes.filter { !$0.isStale },
                by: sortOrder
            )
            let playedCount = EpisodeVisibility.playedCount(allEpisodes, isHidden: isEpisodeHidden)
            // Two counts, because the two actions do not target the same set, and
            // a button that names a number it will not act on is the bug this
            // branch exists to fix.
            //
            // This replaces a single `unplayedCount = allEpisodes.count - playedCount`
            // that both buttons shared. It was a *display* figure derived from the
            // visible played count, so it counted hidden episodes — fine for "how
            // much of this show is left", wrong for either action, and it is not
            // displayed anywhere.
            //
            //  - Mark All as Played touches every episode that is not already
            //    played, hidden or not; a hidden-and-played episode counted as
            //    unplayed under the old figure (it is excluded from `playedCount`)
            //    but the action would skip it.
            //  - Hide All Unplayed additionally skips episodes already hidden — and
            //    must, or re-hiding them would bank them into the undo record as
            //    "was visible", so a later Undo would reveal episodes the user
            //    shelved by hand long before this action.
            let markableCount = allEpisodes.filter { !$0.isPlayed }.count
            let hideableCount = allEpisodes.filter { !$0.isPlayed && !isEpisodeHidden($0) }.count
            let visibleEpisodes = computeVisibleEpisodes(from: allEpisodes)
            // Read once per render, not once per visible row. Up Next only: the
            // playing row is read by each row, so the ~5 s position tick re-runs rows, not this body.
            let upNext = playerManager.upNextEpisodeGuids
            // Tip 5 (a show's own settings): a popover on the gear where the gear always stays in the toolbar, a row at the top
            // of the page where it can collapse into the overflow (iOS 27 and later). Both open the gear's own sheet.
            let tipPlacement = TipPlacement.forCollapsibleToolbarItem(toolbarCanCollapse: TipPlacement.toolbarCanCollapse)
            let openSettings = $showSettings

            List {
                if tipPlacement == .inline && settingsTipDisplayable && !PodcastSettingsTipRow.isHeldBack {
                    PodcastSettingsTipRow { openSettings.wrappedValue = true }
                        // The tip draws its own card.
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                // Podcast header
                Section {
                    HStack(spacing: 16) {
                        ZStack(alignment: .bottomTrailing) {
                            CachedAsyncImage(url: URL(string: podcast.logoUrl ?? "")) { image in
                                image.resizable().aspectRatio(contentMode: .fill)
                            } placeholder: {
                                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                            }
                            .frame(width: 100, height: 100)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        
                            if podcast.requiresAuth {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(4)
                                    .background(Color.orange, in: Circle())
                                    .offset(x: 4, y: 4)
                            }
                        }
                    
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(podcast.title)
                                    .font(.headline)
                                if podcast.requiresAuth {
                                    Image(systemName: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                            }
                            if let author = podcast.author {
                                Text(author)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if let publisher = podcast.publisher, publisher != podcast.author {
                                Text(String(localized: "podcast.byPublisher",
                                            defaultValue: "by \(publisher)",
                                            comment: "Attribution under a podcast title, as in 'by NPR'. Argument 1 is the publisher name and is never translated. German renders this as 'von NPR'."))
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            HStack(spacing: 6) {
                                Text("\(allEpisodes.count) episodes")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                if playedCount > 0 {
                                    Text(verbatim: "·")
                                        .foregroundStyle(.tertiary)
                                    Text("\(playedCount) played")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            }
                        
                            // Metadata badges
                            metadataBadges
                        }
                    }
                
                    // Podcast description (tap to expand). Selectable, and its links open through the show notes' filter. The
                    // stripped text shows until the task's HTML render lands.
                    if let desc = podcast.podcastDescription, !desc.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Group {
                                if let formattedDescription, formattedDescription.source == desc {
                                    Text(formattedDescription.text)
                                } else {
                                    Text(desc.strippingHTML())
                                }
                            }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(isDescriptionExpanded ? nil : 4)
                                .textSelection(.enabled)
                                .environment(\.openURL, EpisodeDetailSheet.showNotesLinks)
                                .animation(.easeInOut(duration: 0.2), value: isDescriptionExpanded)
                        
                            Button {
                                withAnimation { isDescriptionExpanded.toggle() }
                            } label: {
                                Text(isDescriptionExpanded ? "Show Less" : "Show More")
                                    .font(.caption.bold())
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        .task(id: desc) {
                            // WebKit-backed: only ever in a task, never in body. The header is a List row, whose task starts
                            // again each time it scrolls back into view, so an unchanged description is not rendered again.
                            guard formattedDescription?.source != desc else { return }
                            formattedDescription = (desc, desc.showDescriptionAttributedString())
                        }
                    }
                
                    // Hosts and guests from the feed's podcast:person credits
                    FeedPersonsView(json: podcast.personsJSON, style: .podcast)

                    // Podcast links section
                    podcastLinksSection
                
                    // V4V info card
                    if podcast.supportsValue4Value {
                        Label {
                            Text("This show supports Value4Value (⚡ Lightning). Direct listener support via compatible apps.")
                                .font(.caption)
                        } icon: {
                            Image(systemName: "bolt.fill")
                                .foregroundStyle(.yellow)
                        }
                        .padding(10)
                        .background(Color.yellow.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                
                    // Live badge
                    if podcast.hasLiveItem {
                        liveItemBanner
                    }

                    // Ultra: whether new episodes are processed automatically; a press opens the settings, where the switch is.
                    // Gated here as well as in the chip, so a browsed podcast gets no empty row.
                    if ultraStore?.isEnabled == true, ultraStore?.isInLibrary(feedUrl: podcast.url) == true {
                        UltraAutoChip(feedUrl: podcast.url) { showSettings = true }
                    }
                }
            
                // Controls
                Section {
                    Toggle(isOn: Bindable(settingsManager).hidePlayedEpisodes) {
                        Label("Hide Played", systemImage: "eye.slash")
                    }
                
                    if hiddenCount > 0 {
                        Toggle(isOn: $showHidden) {
                            Label("Show Hidden (\(hiddenCount))", systemImage: "eye")
                        }
                    }
                
                    if hiddenCount > 0 {
                        Button {
                            showBulkUnhideConfirmation = true
                        } label: {
                            Label("Unhide All Episodes (\(hiddenCount))", systemImage: "eye.fill")
                        }
                        .accessibilityHint("Makes every hidden episode of this podcast visible again.")
                    }

                    if hideableCount > 0 {
                        Button(role: .destructive) {
                            showHideOlderConfirmation = true
                        } label: {
                            // Named for what it does. It was "Hide Older Episodes",
                            // which has no age component at all — the action hides
                            // every unplayed episode regardless of when it aired.
                            Label("Hide All Unplayed Episodes (\(hideableCount))", systemImage: "eye.slash.fill")
                        }
                    }
                
                    if markableCount > 0 {
                        Button(role: .destructive) {
                            showMarkAllConfirmation = true
                        } label: {
                            // `markableCount`, not `allEpisodes.count`. The action
                            // only touches episodes that are not already played, so
                            // the old label overcounted by exactly `playedCount` —
                            // on a mostly-played show it promised to change ten
                            // times as many episodes as it would.
                            Label("Mark All as Played (\(markableCount))", systemImage: "checkmark.circle.fill")
                        }
                    } else {
                        HStack {
                            Label("All Episodes Played", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Spacer()
                        }
                    }

                    // Durable undo, rather than a toast that is gone before a user
                    // realises what a mis-tap did. Survives relaunch, and is scoped
                    // to this podcast so a newer action on another show can never
                    // be offered here.
                    if let undo = pendingUndo {
                        Button {
                            podcastManager.undoBulkAction(undo)
                            undoRevision += 1
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Undo")
                                    Text(undo.undoDescription)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "arrow.uturn.backward")
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Undo. \(undo.undoDescription)")
                        .accessibilityHint("Restores every affected episode to the state it had before that action.")
                    }
                }
            
                // Episodes
                Section("\(visibleEpisodes.count) episodes") {
                    ForEach(visibleEpisodes) { episode in
                        let isHidden = podcastManager.episodeActionSync.isHidden(guid: episode.guid)
                        DownloadObservingEpisodeRow(
                            episode: episode,
                            isDownloaded: downloadManager.isDownloaded(episode.guid),
                            isHidden: isHidden,
                            isFavorite: podcastManager.episodeActionSync.isFavorite(guid: episode.guid),
                            isInUpNext: upNext.contains(episode.guid),
                            ultraMark: ultraStore?.mark(for: UltraSubject(episode: episode)),
                            isSelecting: isSelecting,
                            isSelected: selectedGuids.contains(episode.guid),
                            onDownloadTap: { downloadAction(episode) },
                            onMenuAction: { action in handleMenuAction(action, episode: episode) },
                            onTap: {
                                if isSelecting {
                                    if selectedGuids.contains(episode.guid) {
                                        selectedGuids.remove(episode.guid)
                                    } else {
                                        selectedGuids.insert(episode.guid)
                                    }
                                } else {
                                    episodeSheetItem = EpisodeSheetItem(episode: episode)
                                }
                            },
                            swipeLeading: settingsManager.episodeSwipeLeading,
                            swipeTrailing: settingsManager.episodeSwipeTrailing
                        )
                        .opacity(isHidden && showHidden ? 0.5 : 1.0)
                        // The long-press context menu lives inside
                        // DownloadObservingEpisodeRow: its Download item has to name
                        // the action the tap will perform, which means reading
                        // `activeDownloads` — and this closure is part of `body`'s
                        // tracked scope.
                    }
                }
            }
            .miniPlayerScrollInset()
            .navigationTitle(podcast.title)
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker(selection: Binding(
                            get: { sortOrder },
                            set: { podcastManager.setEpisodeSortOrder($0, for: podcast) }
                        )) {
                            ForEach(EpisodeSortOrder.allCases) { order in
                                Label(String(localized: order.title), systemImage: order.systemImage)
                                    .tag(order)
                            }
                        } label: {
                            Text("Sort Episodes")
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Sort Episodes", systemImage: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort Episodes")
                    .macTooltip("Sort Episodes")
                    .accessibilityValue(String(localized: sortOrder.title))
                    .accessibilityHint("Chooses the order episodes are listed in for this podcast.")
                }
                .prioritizeToolbarAction()
                ToolbarItem(placement: .primaryAction) {
                    AdaptiveToolbarButton(isSelecting ? "Done" : "Select",
                                          systemImage: isSelecting ? "checkmark" : "checkmark.circle",
                                          semantic: .action) {
                        if isSelecting { endSelection() } else { isSelecting = true }
                    }
                    .accessibilityLabel(isSelecting ? "Done selecting" : "Select episodes")
                    .accessibilityHint(isSelecting
                                       ? "Leaves selection mode and clears the selection."
                                       : "Lets you choose several episodes and act on them together.")
                }
                .prioritizeToolbarAction()
                ToolbarItem(placement: .primaryAction) {
                    if tipPlacement == .popover {
                        settingsGearButton.podcastSettingsTipPopover { openSettings.wrappedValue = true }
                    } else {
                        settingsGearButton
                    }
                }
                .prioritizeToolbarAction(false)
            }
            .safeAreaInset(edge: .bottom) {
                if isSelecting {
                    selectionActionBar(visibleEpisodes: visibleEpisodes)
                }
            }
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
            .task(id: showcaseStatesKey) { await loadShowcaseStates() }
            // A visit to this show's page counts toward tip 5: once per page opened, not per render.
            .task(id: podcast.url) { TipsCenter.shared.record(.showPageVisited) }
            .podcastSettingsTipDisplayable($settingsTipDisplayable)
            .sheet(isPresented: $showSettings) {
                PodcastSettingsSheet(podcast: podcast)
                    // A macOS sheet inherits nothing: the Ultra section of the sheet reads the store's flag, and the
                    // Archive on Complete switch reads the global default.
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .environment(settingsManager)
            }
            .sheet(item: $episodeSheetItem) { item in
                EpisodeDetailSheet(episode: item.episode)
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
            .sheet(item: $savedListSheetItem) { item in
                AddToSavedListSheet(draft: item.draft)
                    .environment(\.savedListLibrary, savedListLibrary)
            }
            .confirmationDialog(
                "Mark All as Played",
                isPresented: $showMarkAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("Mark \(markableCount) Episodes as Played", role: .destructive) {
                    performBulk { podcastManager.markAllEpisodesAsPlayed(for: podcast) }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                // Both the count and the last sentence were wrong. The action only
                // touches unplayed episodes, and it *is* undoable now — the old
                // copy told users the opposite of the truth about their own data.
                Text("This will mark the \(markableCount) unplayed episodes as fully played and sync to the server. You can reverse this with Undo.")
            }
            .confirmationDialog(
                "Delete Download?",
                isPresented: Binding(
                    get: { episodeToDeleteDownload != nil },
                    set: { if !$0 { episodeToDeleteDownload = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let ep = episodeToDeleteDownload {
                        downloadManager.deleteDownload(guid: ep.guid)
                        episodeToDeleteDownload = nil
                    }
                }
                Button("Delete & Don't Ask Again", role: .destructive) {
                    skipDeleteConfirmation = true
                    if let ep = episodeToDeleteDownload {
                        downloadManager.deleteDownload(guid: ep.guid)
                        episodeToDeleteDownload = nil
                    }
                }
                Button("Cancel", role: .cancel) { episodeToDeleteDownload = nil }
            } message: {
                Text("This will remove the downloaded episode from your device.")
            }
            .confirmationDialog(
                "Hide All Unplayed Episodes",
                isPresented: $showHideOlderConfirmation,
                titleVisibility: .visible
            ) {
                Button("Hide \(hideableCount) Unplayed Episodes", role: .destructive) {
                    performBulk {
                        // Already-hidden episodes are excluded: re-hiding them
                        // would bank them into the undo record as "was visible",
                        // so a later undo would reveal episodes the user had
                        // shelved by hand long before this action.
                        let unplayed = allEpisodes.filter { !$0.isPlayed && !isEpisodeHidden($0) }
                        podcastManager.hideEpisodes(unplayed)
                    }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This will hide all \(hideableCount) unplayed episodes from this podcast. They won't appear in your feed but can be shown again with the Show Hidden toggle, or reversed with Undo.")
            }
            .confirmationDialog(
                "Unhide All Episodes",
                isPresented: $showBulkUnhideConfirmation,
                titleVisibility: .visible
            ) {
                Button("Unhide \(hiddenCount) Episodes") {
                    performBulk {
                        podcastManager.unhideEpisodes(allEpisodes.filter(isEpisodeHidden))
                    }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This will bring all \(hiddenCount) hidden episodes back into this podcast's list.")
            }
        }
    }

    // MARK: - Multi-Select Action Bar

    /// Actions for the current selection.
    ///
    /// Every action is scoped to the selection and reversible via the undo row
    /// above — which is why these are not behind confirmation dialogs the way
    /// the whole-podcast actions are.
    @ViewBuilder
    private func selectionActionBar(visibleEpisodes: [Episode]) -> some View {
        let chosen = selectedEpisodes(from: visibleEpisodes)
        let allVisibleSelected = !visibleEpisodes.isEmpty && chosen.count == visibleEpisodes.count

        VStack(spacing: 8) {
            HStack {
                Button(allVisibleSelected ? "Deselect All" : "Select All") {
                    if allVisibleSelected {
                        selectedGuids.removeAll()
                    } else {
                        selectedGuids = Set(visibleEpisodes.map(\.guid))
                    }
                }
                .font(.subheadline)

                Spacer()

                Text("\(chosen.count) selected")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Self.selectionCountLabel(chosen.count))
            }

            HStack(spacing: 12) {
                // Hints are applied here rather than passed into
                // `selectionAction`: a hint arriving as a parameter is opaque to
                // `LocalizationAccessibilityGuardTests`, which can only see that
                // the argument is not a literal. Keeping each one at its call
                // site keeps it scannable — and the alternative, allowlisting a
                // name as generic as `hint`, is exactly the hole that guard
                // exists to close.
                selectionAction("Played", systemImage: "checkmark.circle",
                                enabled: chosen.contains { !$0.isPlayed }) {
                    podcastManager.markEpisodesAsPlayed(chosen.filter { !$0.isPlayed }, for: podcast)
                }
                .accessibilityHint("Marks the selected episodes as fully played.")

                selectionAction("Unplayed", systemImage: "circle",
                                enabled: chosen.contains(where: \.isPlayed)) {
                    podcastManager.markEpisodesAsUnplayed(chosen.filter(\.isPlayed), for: podcast)
                }
                .accessibilityHint("Clears the played state of the selected episodes.")

                selectionAction("Hide", systemImage: "eye.slash",
                                enabled: chosen.contains { !isEpisodeHidden($0) }) {
                    podcastManager.hideEpisodes(chosen.filter { !isEpisodeHidden($0) })
                }
                .accessibilityHint("Hides the selected episodes from this podcast's list.")

                selectionAction("Unhide", systemImage: "eye",
                                enabled: chosen.contains(where: isEpisodeHidden)) {
                    podcastManager.unhideEpisodes(chosen.filter(isEpisodeHidden))
                }
                .accessibilityHint("Brings the selected hidden episodes back into the list.")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// "N episodes selected", for VoiceOver.
    ///
    /// One key carrying real plural variations rather than a bare interpolation
    /// — VoiceOver read "1 episodes selected" from the latter, and a `%lld`
    /// string with no plural rules forces every language onto English's
    /// one/other split. Goes through `String(localized:)`, which is what earns
    /// it a place in `LocalizationAccessibilityGuardTests.approvedProducers`.
    static func selectionCountLabel(_ count: Int) -> String {
        String(localized: "podcast.selection.countSelected",
               defaultValue: "\(count) episodes selected",
               comment: "VoiceOver announcement for the multi-select bar on a podcast's episode list. Argument 1 is how many episodes the user has chosen.")
    }

    /// One action button in the selection bar.
    ///
    /// Disabled when it would change nothing — "Unhide" over a selection with
    /// nothing hidden would otherwise bank an undo entry for a no-op and push
    /// the undo row's real entry out of reach.
    @ViewBuilder
    private func selectionAction(
        _ titleKey: LocalizedStringKey,
        systemImage: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            performBulk(action)
        } label: {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .imageScale(.large)
                Text(titleKey)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
        .disabled(!enabled)
    }
    
    private func downloadAction(_ episode: Episode) {
        if downloadManager.isDownloaded(episode.guid) {
            if skipDeleteConfirmation {
                downloadManager.deleteDownload(guid: episode.guid)
            } else {
                episodeToDeleteDownload = episode
            }
        } else if EpisodeDownloadHelper.shouldStartDownload(for: downloadManager.activeDownloads[episode.guid]),
                  // This used to check
                  // `activeDownloads[episode.guid] == nil` directly, which is
                  // always false for a `.failed` entry (only success removes
                  // one in DownloadManager) — so once the button
                  // unlocked for a failed download, every tap, context-menu
                  // action, and VoiceOver custom action still dead-ended
                  // here silently. `shouldStartDownload` matches
                  // DownloadManager.downloadEpisode's own re-entrancy guard
                  // (`existing.status != .failed`) so this can't disagree.
                  let request = DownloadRequest.make(episode: episode, p3Default: settingsManager.p3Enabled) {
            requestDownload(request, using: downloadManager)
        }
    }
    
    private func handleMenuAction(_ action: EpisodeMenuAction, episode: Episode) {
        switch action {
        case .play:
            playerManager.playEpisode(episode, position: EpisodePlayHelper.startPosition(isPlayed: episode.isPlayed))
        case .favorite:
            podcastManager.toggleFavorite(episode: episode)
        case .playNext:
            playerManager.addToQueue(episode, playNext: true)
        case .addToQueue:
            playerManager.addToQueue(episode)
        case .removeFromQueue:
            // Find the matching QueueItem by GUID and remove it
            if let item = playerManager.audioManager.queue.first(where: { $0.id == episode.guid }) {
                playerManager.removeFromQueue(item)
            } else if playerManager.audioManager.currentItem?.id == episode.guid {
                playerManager.removeCurrentEpisodeFromQueue()
            }
        case .download:
            downloadAction(episode)
        case .markPlayed:
            if let podcastUrl = episode.podcastUrl {
                if episode.isPlayed {
                    podcastManager.markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                } else if EpisodeDetailSheetHelper.shouldUsePlayerManager(
                    episodeGuid: episode.guid,
                    currentEpisodeGuid: playerManager.currentEpisodeGuid
                ) {
                    // Currently playing: mark played + advance the queue
                    playerManager.markCurrentEpisodeAsPlayed()
                } else {
                    podcastManager.markEpisodeAsPlayed(podcastUrl: podcastUrl, episodeGuid: episode.guid)
                }
            }
        case .hide:
            podcastManager.toggleHidden(episode: episode)
        case .details:
            episodeSheetItem = EpisodeSheetItem(episode: episode)
        case .addToPlaylist:
            savedListSheetItem = SavedListSheetItem(episode: episode, library: savedListLibrary)
        }
    }
}

// MARK: - Podcast Metadata Badges

extension PodcastDetailView {
    @ViewBuilder
    private var metadataBadges: some View {
        let hasBadges = podcast.explicit != nil || !podcast.categories.isEmpty || podcast.isComplete || podcast.showType == "serial"
        if hasBadges {
            HStack(spacing: 6) {
                if podcast.explicit == true {
                    // U+1F174 NEGATIVE SQUARED LATIN CAPITAL LETTER E — the
                    // glyph is the badge, so it is verbatim, and VoiceOver
                    // reads the label rather than the character's Unicode name.
                    Text(verbatim: "🅴")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.red.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .accessibilityLabel("Explicit")
                }
                
                ForEach(podcast.categories, id: \.self) { cat in
                    Text(cat)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.1))
                        .foregroundStyle(.blue)
                        .clipShape(Capsule())
                }
                
                if podcast.isComplete {
                    Label(String(localized: "podcast.badge.complete",
                                 defaultValue: "Complete",
                                 comment: "Badge on a podcast that has finished publishing and will get no further episodes. The ADJECTIVE describing a finished series, never a verb telling the user to complete something."),
                          systemImage: "checkmark.seal.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                }
                
                if podcast.showType == "serial" {
                    Label(String(localized: "podcast.badge.serial",
                                 defaultValue: "Serial",
                                 comment: "Badge on a podcast meant to be heard in order from episode 1, as opposed to episodic. Describes the show's format."),
                          systemImage: "list.number")
                        .font(.caption2)
                        .foregroundStyle(.indigo)
                }
            }
        }
    }
    
    @ViewBuilder
    private var liveItemBanner: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(podcast.liveItemStatus?.uppercased() ?? "LIVE")
                    .font(.caption.bold())
                    .foregroundStyle(.red)
                if let start = podcast.liveItemStart {
                    Text("Scheduled: \(start.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            
            Spacer()
            
            if let linkStr = podcast.liveItemContentLink, let url = URL(string: linkStr) {
                Link(destination: url) {
                    Label(String(localized: "podcast.action.openWebsite",
                                 defaultValue: "Watch",
                                 comment: "Opens a video podcast's website in the browser. The VERB 'to watch' — never the noun meaning a wristwatch or Apple Watch."),
                          systemImage: "arrow.up.right")
                        .font(.caption.bold())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.red)
            }
        }
        .padding(10)
        .background(Color.red.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
    
    @ViewBuilder
    private var podcastLinksSection: some View {
        let hasLinks = podcast.website != nil || podcast.fundingUrl != nil || podcast.language != nil || podcast.copyright != nil
        if hasLinks {
            VStack(alignment: .leading, spacing: 8) {
                // Website
                if let websiteStr = podcast.website, let url = URL(string: websiteStr) {
                    Link(destination: url) {
                        Label {
                            Text(url.host ?? websiteStr)
                                .lineLimit(1)
                        } icon: {
                            Image(systemName: "globe")
                        }
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                    }
                }
                
                // Funding link
                if let fundingUrlStr = podcast.fundingUrl, let url = URL(string: fundingUrlStr) {
                    Link(destination: url) {
                        Label(
                            podcast.fundingLabel ?? "Support This Show",
                            systemImage: "heart.fill"
                        )
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.pink)
                    }
                }
                
                // RSS feed URL
                if let feedUrl = URL(string: podcast.url) {
                    Link(destination: feedUrl) {
                        Label("RSS Feed", systemImage: "dot.radiowaves.up.forward")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                    }
                }
                
                // Language + Copyright row
                HStack(spacing: 12) {
                    if let lang = podcast.language {
                        Label(lang.uppercased(), systemImage: "globe.americas")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let copyright = podcast.copyright {
                        Label {
                            Text(copyright)
                                .lineLimit(1)
                        } icon: {
                            Image(systemName: "c.circle")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            // One menu for the whole card: the card is one List row, and SwiftUI hoists a menu on a row inside it to the card, so a
            // menu on each row made a long press on RSS Feed copy the website.
            .contextMenu {
                if let websiteStr = podcast.website, let url = URL(string: websiteStr) {
                    copyLinkButton(url, title: String(localized: "podcast.copyWebsiteLink", defaultValue: "Copy Website Link",
                                                      comment: "Context menu item on the show page's links. Copies the show's full website address to the clipboard."))
                }
                if let feedUrl = URL(string: podcast.url) {
                    copyLinkButton(feedUrl, title: String(localized: "podcast.copyFeedLink", defaultValue: "Copy RSS Feed Link",
                                                          comment: "Context menu item on the show page's links. Copies the show's RSS feed address to the clipboard. Keep 'RSS' as is."))
                }
            }
        }
    }

    /// A links-card menu item that copies the full address; the website row shows only its host.
    private func copyLinkButton(_ url: URL, title: String) -> some View {
        Button {
            Clipboard.copy(url.absoluteString, what: "podcast link")
        } label: {
            Label(title, systemImage: "doc.on.doc")
        }
    }
}

// MARK: - Download-Observing Row Wrapper

/// Wraps `EpisodeRow`, reading `DownloadManager.activeDownloads` itself instead
/// of `PodcastDetailView.body`'s `ForEach` closure reading it once per row.
///
/// `activeDownloads` is mutated at download-progress-tick frequency
/// (`DownloadManager.swift:341`). Reading it directly inside
/// `PodcastDetailView.body` invalidated the *entire* parent body on every tick
/// — `body` is one tracked scope, and `ForEach`'s row closure is part of that
/// same call, not a separately-tracked one — forcing the full filter+sort,
/// header counts, and `visibleEpisodes` to re-run on every tick regardless of
/// which row (if any) was actually downloading. Making this a genuinely
/// separate `View`-conforming type gives it its own tracked `body` call, so a
/// tick no longer forces `PodcastDetailView.body` itself to re-run.
///
/// This does NOT isolate the observation to just the downloading row: under
/// `@Observable`, the dependency is tracked on the `activeDownloads` property
/// itself, not the subscripted key, so every row instance's body still
/// re-renders on every tick. True per-row isolation would need a different
/// storage shape in `DownloadManager` (e.g. one `@Observable` per episode) —
/// out of scope for this fix. The win here is narrower but real: a tick's cost
/// is now bounded to re-rendering the (cheap) row views, not re-running the
/// parent's expensive per-pass work.
private struct DownloadObservingEpisodeRow: View {
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(PlayerManager.self) private var playerManager
    /// Optional key, read only to decide whether the long-press menu offers Add to Playlist.
    @Environment(\.savedListLibrary) private var savedListLibrary
    let episode: Episode
    let isDownloaded: Bool
    let isHidden: Bool
    let isFavorite: Bool
    let isInUpNext: Bool
    let ultraMark: UltraMarkState?
    let isSelecting: Bool
    let isSelected: Bool
    let onDownloadTap: () -> Void
    let onMenuAction: (EpisodeMenuAction) -> Void
    let onTap: () -> Void
    let swipeLeading: EpisodeSwipeAction?
    let swipeTrailing: EpisodeSwipeAction?

    /// Read here, in the row's own scope, so the ~5 s position tick re-runs rows and not the parent's body (audit 11.3).
    private var isPlaying: Bool { playerManager.currentEpisodeGuid == episode.guid }
    /// Up Next or playing now: the same value the parent used to pass.
    private var isInQueue: Bool { isInUpNext || isPlaying }

    var body: some View {
        // Busy means actively downloading, not "has an entry" — a failed
        // entry is never removed (by DownloadManager), so mirroring
        // `!= nil` left the spinner + disabled control forever.
        let activeDownload = downloadManager.activeDownloads[episode.guid]
        let isDownloadFailed = EpisodeDownloadHelper.isDownloadFailed(activeDownload)
        if isSelecting {
            // The row's own controls are inert while selecting: a click, Space or Return anywhere on
            // the row toggles the checkbox instead of playing, downloading, or opening the detail
            // sheet.
            Button { onTap() } label: {
                HStack(spacing: 12) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .imageScale(.large)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    row(activeDownload: activeDownload, isDownloadFailed: isDownloadFailed)
                        .allowsHitTesting(false)
                        #if os(macOS)
                        // `allowsHitTesting(false)` is pointer-only: the inner buttons would still
                        // take keyboard focus and fire.
                        .disabled(true)
                        #endif
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            #if os(macOS)
            .accessibilityHint(isSelected ? "Deselects this episode." : "Selects this episode.")
            #else
            .accessibilityHint(isSelected ? "Double tap to deselect." : "Double tap to select.")
            #endif
        } else {
            row(activeDownload: activeDownload, isDownloadFailed: isDownloadFailed)
                .contextMenu { contextMenuItems(isDownloadFailed: isDownloadFailed) }
        }
    }

    @ViewBuilder
    private func row(activeDownload: DownloadTask?, isDownloadFailed: Bool) -> some View {
        EpisodeRow(
            episode: episode,
            isPlaying: isPlaying,
            isDownloaded: isDownloaded,
            isDownloading: EpisodeDownloadHelper.isDownloadInProgress(activeDownload),
            isDownloadFailed: isDownloadFailed,
            isHidden: isHidden,
            isInQueue: isInQueue,
            isFavorite: isFavorite,
            ultraMark: ultraMark,
            onDownloadTap: onDownloadTap,
            onMenuAction: onMenuAction,
            onTap: onTap,
            swipeLeading: swipeLeading,
            swipeTrailing: swipeTrailing
        )
    }

    /// Moved here from `PodcastDetailView.body`'s ForEach closure: the Download
    /// item must name the action the tap performs, and the only way to know
    /// that is `activeDownloads` — a read the parent's tracked scope cannot
    /// afford. Not offered in selection mode, where a long press would
    /// otherwise act on one episode while the user is choosing several.
    @ViewBuilder
    private func contextMenuItems(isDownloadFailed: Bool) -> some View {
        Group {
            Button { onMenuAction(.play) } label: {
                Label("Play", systemImage: "play.fill")
            }
            Button { onMenuAction(.playNext) } label: {
                Label("Play Next", systemImage: "text.insert")
            }
            if isInQueue {
                Button { onMenuAction(.removeFromQueue) } label: {
                    Label("Remove from Queue", systemImage: "minus.circle")
                }
            } else {
                Button { onMenuAction(.addToQueue) } label: {
                    Label("Add to Queue", systemImage: "text.append")
                }
            }
            // The same action the row's ⋯ menu sends, handled by the page's one Add to Playlist sheet. Drawn only while the
            // window holds the library (a Mac sheet nobody seeded does not).
            if savedListLibrary != nil {
                Button { onMenuAction(.addToPlaylist) } label: {
                    Label("Add to Playlist…", systemImage: "text.badge.plus")
                }
            }
            Divider()
            Button { onMenuAction(.download) } label: {
                Label(
                    EpisodeDownloadHelper.downloadLabel(isDownloaded: isDownloaded, isFailed: isDownloadFailed),
                    systemImage: EpisodeDownloadHelper.downloadIcon(isDownloaded: isDownloaded, isFailed: isDownloadFailed)
                )
            }
            Button { onMenuAction(.markPlayed) } label: {
                Label(
                    episode.isPlayed ? "Mark as Unplayed" : "Mark as Played",
                    systemImage: episode.isPlayed ? "circle" : "checkmark.circle"
                )
            }
            Divider()
            Button { onMenuAction(.hide) } label: {
                Label(
                    isHidden ? "Unhide" : "Hide",
                    systemImage: isHidden ? "eye" : "eye.slash"
                )
            }
            Divider()
            Button { onMenuAction(.details) } label: {
                Label("Details", systemImage: "info.circle")
            }
        }
    }
}
