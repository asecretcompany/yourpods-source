import SwiftUI
import SwiftData
import OSLog

/// "Up Next" queue view with now playing, reorderable queue, episode dates, and % listened.
struct QueueView: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(SettingsManager.self) private var settingsManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.episodeDragStore) private var episodeDragStore
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.ultraRun) private var ultraRun
    @AppStorage("hasSeenQueueMessage") private var hasSeenQueueMessage = false
    @State private var showDismissableMessage = true
    @State private var itemToRemove: QueueItem?
    @State private var showRemovalDialog = false
    @State private var showSettings = false
    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var showRemoveAllConfirmation = false
    /// Whether TipKit allows tip 7: nil until asked. Its row is in the list only while true.
    @State private var upNextTipDisplayable: Bool?

    /// Resolve the Episode model from a QueueItem GUID.
    /// Searches subscriptions first, then falls back to creating a transient
    /// Episode from the QueueItem's data for full detail sheet display.
    private func resolveEpisode(for item: QueueItem) -> Episode? {
        return EpisodeDetailSheetHelper.resolveEpisodeForDisplay(
            guid: item.id,
            subscriptions: podcastManager.subscriptions,
            fallbackQueueItem: item
        )
    }
    
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // First-time message
                if QueueInfoBanner.isShown(hasSeen: hasSeenQueueMessage,
                                           dismissedThisSession: !showDismissableMessage,
                                           tipsEnabled: settingsManager.tipsEnabled) {
                    QueueInfoBanner {
                        withAnimation {
                            hasSeenQueueMessage = true
                        }
                    }
                }
                
                // Connectivity banner (informational — queue is local)
                OfflineBanner()

                List {
                    // Tip 7 (arranging Up Next), on iOS and the Mac: the list's first row, outside the sections, so it is
                    // neither moved nor deleted. A row, not a popover on Edit: a popover swallowed the first press outside it
                    // and covered the rows. Not above the list: a row there, directly under the navigation bar, dropped the
                    // large title when it grew in while Up Next was on screen. In the list only while TipKit allows the tip and
                    // it is not held back: a List gives even an empty row a cell.
                    if upNextTipDisplayable == true && !TipsCenter.shared.isHeldBack(tipID: UpNextGesturesTip().id, now: .now) {
                        YourPodsInlineTip(UpNextGesturesTip())
                            .padding(.horizontal)
                            // The tip draws its own card.
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }

                    // Now Playing section — the row itself is extracted into
                    // NowPlayingQueueRow (see its doc comment for why).
                    if let current = playerManager.audioManager.currentItem {
                        Section("Now Playing") {
                            NowPlayingQueueRow(
                                item: current,
                                resolveEpisode: resolveEpisode,
                                episodeSheetItem: $episodeSheetItem,
                                onDownloadTap: downloadAction,
                                onRemove: handleRemoveCurrentItem
                            )
                        }
                    }

                    // Up Next section
                    let upcoming = playerManager.audioManager.queue
                    Section("Up Next (\(upcoming.count))") {
                        if playerManager.audioManager.queueRestorationState == .failed {
                            ContentUnavailableView {
                                Label("Queue Unavailable", systemImage: "exclamationmark.triangle")
                            } description: {
                                Text("Your saved queue couldn't be loaded. Please try again.")
                            } actions: {
                                Button("Retry") {
                                    Task { try? await playerManager.audioManager.retryQueueRestoration() }
                                }
                                .accessibilityHint("Load your saved queue again")
                            }
                        } else if playerManager.audioManager.queueRestorationState == .loading {
                            ProgressView("Loading Queue…")
                        } else if upcoming.isEmpty {
                            ContentUnavailableView(
                                "Queue Empty",
                                systemImage: "text.append",
                                description: Text("Add episodes from your library or search.")
                            )
                        } else {
                            ForEach(upcoming) { item in
                                // A clip row shares its episode's audio URL and has neither a download nor a played state of its
                                // own, so it is a different row, not a variant of the episode's.
                                if item.isClipRow {
                                    UpNextClipRow(
                                        item: item,
                                        episodeSheetItem: $episodeSheetItem,
                                        onRemove: handleRemoveItem
                                    )
                                } else {
                                    // The mark is worked out here, in the list body, which reads neither playback position nor
                                    // `activeDownloads`: the row below reads downloads and re-runs on every progress tick.
                                    UpNextQueueRow(
                                        item: item,
                                        ultraMark: ultraStore?.mark(for: UltraSubject(queueItem: item)),
                                        resolveEpisode: resolveEpisode,
                                        episodeSheetItem: $episodeSheetItem,
                                        onDownloadTap: downloadAction,
                                        onRemove: handleRemoveItem
                                    )
                                }
                            }
                            .onDelete { indexSet in
                                // Convert IndexSet to items and handle removal
                                for idx in indexSet {
                                    let item = upcoming[idx]
                                    handleRemoveItem(item)
                                }
                            }
                            .adaptiveReorderable(legacyMove: { from, to in
                                playerManager.audioManager.moveQueueItems(from: from, to: to)
                                TipsCenter.shared.featureUsed(.upNextArranged)
                            })
                        }
                    }
                }
                .listStyle(.plain)
                // On the list, which is always there: tip 7's row is added only once the tip may show.
                .task(id: UpNextTipKey(count: playerManager.audioManager.queue.count, bannerGone: hasSeenQueueMessage)) {
                    TipsCenter.shared.setEligible(.upNext, UpNextTipEligibility.isEligible(
                        queueCount: playerManager.audioManager.queue.count, bannerGone: hasSeenQueueMessage))
                }
                .tipDisplayable(UpNextGesturesTip(), $upNextTipDisplayable)
                .adaptiveReorderContainer(for: QueueItem.self, itemID: \.id, isEnabled: true) { sourceIDs, destinationID in
                    let liveQueue = playerManager.audioManager.queue
                    let logger = Logger(subsystem: "com.yourpods", category: "queue")
                    guard let move = IdentityReorder.arguments(
                        moving: sourceIDs,
                        before: destinationID,
                        in: liveQueue.map(\.id)
                    ) else {
                        logger.debug("⟦reorder⟧ queue rejected sources=\(sourceIDs.count, privacy: .public) reason=stale-or-invalid-or-no-op")
                        return
                    }
                    playerManager.audioManager.moveQueueItems(from: move.from, to: move.to)
                    TipsCenter.shared.featureUsed(.upNextArranged)
                    logger.debug("⟦reorder⟧ queue accepted sources=\(sourceIDs.count, privacy: .public) queue=\(liveQueue.count, privacy: .public)")
                }
                // On the container, beside the reorder: on the Up Next Section it was the per-item
                // "drop onto this" form and, on the Mac, claimed the rows' own reorder drag.
                .adaptiveEpisodeDropTarget(queueIsEmpty: { playerManager.audioManager.queue.isEmpty }) { tokens, destination in
                    let logger = Logger(subsystem: "com.yourpods", category: "queue")
                    guard let store = episodeDragStore,
                          let sources = store.consume(tokens, profileID: settingsManager.activeProfileId) else {
                        logger.debug("⟦episode-drop⟧ rejected sources=\(tokens.count, privacy: .public) reason=invalid-session")
                        return
                    }
                    let destinationID: String?
                    switch destination {
                    case .before(let id): destinationID = id
                    case .end: destinationID = nil
                    }
                    let accepted = playerManager.acceptEpisodeDrop(sources, before: destinationID)
                    logger.debug("⟦episode-drop⟧ sources=\(tokens.count, privacy: .public) accepted=\(accepted, privacy: .public) queue=\(playerManager.audioManager.queue.count, privacy: .public) reason=dispatcher-verdict")
                }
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
            .navigationTitle("Up Next")
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
                #endif
                ToolbarItem(placement: .secondaryAction) {
                    if !playerManager.audioManager.queue.isEmpty || playerManager.audioManager.currentItem != nil {
                        Button(role: .destructive) {
                            showRemoveAllConfirmation = true
                        } label: {
                            Label("Clear Queue", systemImage: "trash")
                        }
                        .accessibilityLabel("Clear Queue")
                        .macTooltip("Clear Queue")
                        .accessibilityHint("Remove episodes from your Up Next queue")
                    }
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("Queue Settings", systemImage: "gearshape")
                    }
                    .macTooltip("Queue Settings")
                }
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    QueueSettingsSheet()
                        .environment(settingsManager)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { showSettings = false }
                            }
                        }
                }
            }
            .sheet(item: $episodeSheetItem) { item in
                EpisodeDetailSheet(episode: item.episode, upNextClip: item.upNextClip)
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
            .confirmationDialog(
                "Remove from Queue",
                isPresented: $showRemovalDialog,
                titleVisibility: .visible
            ) {
                Button("Remove") {
                    if let item = itemToRemove {
                        if playerManager.audioManager.currentItem?.id == item.id {
                            playerManager.removeCurrentEpisodeFromQueue()
                        } else {
                            playerManager.removeFromQueue(item)
                        }

                    }
                    itemToRemove = nil
                }
                if itemToRemove?.isClipRow == true {
                    // A clip is never "played": its own finished-with is Mark Done, which files the done mark and takes the row out.
                    Button(EpisodeAccessibility.Action.markDone) {
                        if let item = itemToRemove {
                            playerManager.markClipRowDone(item)
                        }
                        itemToRemove = nil
                    }
                } else {
                    Button("Remove & Mark as Played") {
                        if let item = itemToRemove {
                            if playerManager.audioManager.currentItem?.id == item.id {
                                playerManager.markCurrentEpisodeAsPlayed()
                            } else {
                                // The same route as the row's context menu and VoiceOver "Mark as Played":
                                // it sends the server tombstone and keeps the row's own audio URL, which a
                                // row with no local Episode (server-adopted, a preview) has no other source for.
                                playerManager.markQueuedEpisodeAsPlayed(item)
                            }

                        }
                        itemToRemove = nil
                    }
                }
                Button("Cancel", role: .cancel) {
                    itemToRemove = nil
                }
            } message: {
                if let item = itemToRemove, !item.isClipRow {
                    if playerManager.audioManager.currentItem?.id == item.id {
                        Text("Remove stops playback and keeps your place. Marking the episode as played continues with the next episode, if one is queued.")
                    } else {
                        Text("Both actions remove the episode from Up Next. Choose Remove to keep your listening progress.")
                    }
                }
            }
            .confirmationDialog(
                "Clear Queue",
                isPresented: $showRemoveAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear Up Next", role: .destructive) {
                    playerManager.clearUpNext()
                }
                if playerManager.audioManager.currentItem != nil {
                    Button("Clear Everything", role: .destructive) {
                        playerManager.clearAllQueue()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if playerManager.audioManager.currentItem != nil {
                    Text("\"Clear Up Next\" removes upcoming episodes. \"Clear Everything\" also stops playback and removes the current episode.")
                } else {
                    Text("This will remove all episodes from your Up Next queue.")
                }
            }
        }
    }
    
    /// Handle removing an item based on the user's queue removal preference.
    private func handleRemoveItem(_ item: QueueItem) {
        // `markQueuedEpisodeAsPlayed` refuses a clip row, so a clip row never reaches the switch below: its preference outcome is
        // Remove or Mark Done (`UpNextClipRowText.removal`), and "ask" asks.
        if item.isClipRow {
            switch UpNextClipRowText.removal(under: settingsManager.queueRemovalAction) {
            case .remove?:
                playerManager.removeClipRow(item)
            case .markDone?:
                playerManager.markClipRowDone(item)
            case nil:
                itemToRemove = item
                showRemovalDialog = true
            }
            return
        }
        switch settingsManager.queueRemovalAction {
        case .removeOnly:
            playerManager.removeFromQueue(item)
        case .removeAndMarkPlayed:
            playerManager.markQueuedEpisodeAsPlayed(item)
        case .ask:
            itemToRemove = item
            showRemovalDialog = true
        }
    }
    
    /// Handle removing the currently-playing item based on the user's queue removal preference.
    /// DECISION (2026-07-09): the two preferences intentionally diverge on playback —
    /// .removeAndMarkPlayed advances to the next Up Next episode (stops when Up Next is empty) ("episode consumed,
    /// keep going"), .removeOnly stops playback ("silence this", see
    /// removeCurrentEpisodeFromQueue). Keep this asymmetry deliberate.
    private func handleRemoveCurrentItem(_ item: QueueItem) {
        switch settingsManager.queueRemovalAction {
        case .removeOnly:
            playerManager.removeCurrentEpisodeFromQueue()
        case .removeAndMarkPlayed:
            playerManager.markCurrentEpisodeAsPlayed()
        case .ask:
            itemToRemove = item
            showRemovalDialog = true
        }
    }
    
    /// Handle download/remove download action for a queue item.
    private func downloadAction(for item: QueueItem) {
        if downloadManager.isDownloaded(item.id) {
            downloadManager.deleteDownload(guid: item.id)
        } else {
            requestDownload(DownloadRequest(queueItem: item), using: downloadManager)
        }
    }
}

// MARK: - Queue Settings Sheet

private struct QueueSettingsSheet: View {
    @Environment(SettingsManager.self) private var settings
    
    var body: some View {
        Form {
            Section {
                Picker("On Queue Removal", selection: Binding(
                    get: { settings.queueRemovalAction },
                    set: { settings.queueRemovalAction = $0 }
                )) {
                    Text("Just Remove").tag(QueueRemovalAction.removeOnly)
                    Text("Remove & Mark Played").tag(QueueRemovalAction.removeAndMarkPlayed)
                    Text("Always Ask").tag(QueueRemovalAction.ask)
                }
            } header: {
                Label("Queue Management", systemImage: "list.bullet")
            } footer: {
                Text("Choose what happens when you remove an episode from the Up Next queue.")
            }
        }
        .navigationTitle("Queue Settings")
    }
}

// MARK: - Queue Info Banner

struct QueueInfoBanner: View {
    /// One-time banner shown to every account type, so the copy has to be
    /// accurate for all of them: gPodder/Nextcloud never sync the queue, Pro
    /// syncs it across devices and the web, and Vault Mode keeps it on-device.
    /// Exposed (not `private`) so the copy is covered by `QueueInfoBannerCopyTests`.
    static let title: LocalizedStringResource = "How Up Next Syncs"
    static let message: LocalizedStringResource = "gPodder and Nextcloud don't sync your Up Next queue between devices — only YourPods Pro syncs it across your devices and the web. Vault Mode, the local profile with no account, keeps Up Next on this device. Your listening progress still syncs with any sync account."

    /// Whether the banner is on screen: not yet seen, not dismissed this session, and tips are on. "Don't Show Tips" covers
    /// this banner too, though it keeps its own "seen" flag.
    static func isShown(hasSeen: Bool, dismissedThisSession: Bool, tipsEnabled: Bool) -> Bool {
        !hasSeen && !dismissedThisSession && tipsEnabled
    }

    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(.blue)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title)
                    .font(.subheadline.bold())
                Text(Self.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("Dismiss")
            .macTooltip("Dismiss")
        }
        .padding()
        .background(Color.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}

// MARK: - Now Playing Queue Row

/// Wraps the Now Playing row's `QueueItemRow`, its progress calculation, and
/// its context menu / VoiceOver actions. Reading `playerManager.currentPosition`
/// and `playerManager.currentDuration` here — rather than inline in
/// `QueueView.body` — scopes those reads to this view's own tracked `body`
/// call instead of the parent's. `currentPosition` is reassigned every 0.5s by
/// `AudioManager`'s periodic time observer (`AudioManager.swift:402-413`), so
/// before this extraction, `QueueView.body` — which holds the `List` and its
/// `ForEach` over the (possibly 1,400-item) Up Next queue — re-evaluated and
/// re-diffed the whole queue at 2Hz during playback. After, only this row's
/// body re-runs at that cadence.
///
/// This does NOT eliminate all periodic re-rendering of `QueueView.body`:
/// it still opens with `if let current = playerManager.audioManager
/// .currentItem`, and `currentItem` is itself reassigned by
/// `PlayerManager.updateLocalProgress`, throttled to at most once per 5
/// seconds (`PlayerManager.swift:908`). So this fix cuts the List's per-tick
/// re-diffing frequency from ~2Hz to ~0.2Hz (roughly a 10x reduction, not
/// full elimination). Fully removing that remaining cadence would mean
/// moving the `if let` itself into a child view too, as was done for
/// `HomeView`'s `NowPlayingSection` — this fix is scoped to only the
/// `currentPosition`/`currentDuration` reads, so the `if let` stays in
/// `QueueView.body`.
private struct NowPlayingQueueRow: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager
    let item: QueueItem
    let resolveEpisode: (QueueItem) -> Episode?
    @Binding var episodeSheetItem: EpisodeSheetItem?
    let onDownloadTap: (QueueItem) -> Void
    let onRemove: (QueueItem) -> Void

    var body: some View {
        // See UpNextQueueRow: one pair of decisions feeding the menu label, its
        // glyph and the VoiceOver action name.
        let isDownloaded = downloadManager.isDownloaded(item.id)
        let isDownloadFailed = EpisodeDownloadHelper.isDownloadFailed(downloadManager.activeDownloads[item.id])

        QueueItemRow(
            item: item,
            isNowPlaying: true,
            progress: PlayerManager.playbackProgress(
                position: playerManager.currentPosition,
                duration: playerManager.currentDuration
            ),
            onActivate: showDetails
        )

        .contextMenu {
            Button {
                showDetails()
            } label: {
                Label("Details", systemImage: "info.circle")
            }
            Divider()
            Button {
                onDownloadTap(item)
            } label: {
                Label(
                    isDownloaded ? "Remove Download" : (isDownloadFailed ? "Retry Download" : "Download"),
                    systemImage: isDownloaded ? "trash" : (isDownloadFailed ? "arrow.clockwise.circle" : "arrow.down.circle")
                )
            }
            Button(role: .destructive) {
                onRemove(item)
            } label: {
                Label("Remove from Queue", systemImage: "minus.circle")
            }
            Button {
                playerManager.markCurrentEpisodeAsPlayed()
            } label: {
                Label("Mark as Played", systemImage: "checkmark.circle")
            }
            // The episode is resolved when the button is pressed, not while the menu is built: this builder
            // runs on every evaluation of the row's body.
            Button {
                if let ep = resolveEpisode(item) {
                    podcastManager.toggleHidden(episode: ep)
                }
            } label: {
                let isHidden = podcastManager.episodeActionSync.isHidden(guid: item.id)
                Label(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash")
            }
        }
        // MARK: VoiceOver - Now Playing
        .accessibilityAction(named: "Details") {
            showDetails()
        }
        // Failure-aware for the same reason as UpNextQueueRow's, and all-literal
        // for the same reason.
        .accessibilityAction(named: isDownloaded ? "Remove Download" : (isDownloadFailed ? "Retry Download" : "Download")) {
            onDownloadTap(item)
        }
        .accessibilityAction(named: "Remove from Queue") {
            onRemove(item)
        }
        .accessibilityAction(named: "Mark as Played") {
            playerManager.markCurrentEpisodeAsPlayed()
        }
        .accessibilityAction(named: podcastManager.episodeActionSync.isHidden(guid: item.id) ? "Unhide" : "Hide") {
            if let ep = resolveEpisode(item) {
                podcastManager.toggleHidden(episode: ep)
            }
        }
        #if os(macOS)
        .onDeleteCommand { onRemove(item) }
        #endif
    }

    /// Opens the playing episode's detail sheet. The click, the context menu's Details and the
    /// VoiceOver "Details" action all run this.
    private func showDetails() {
        if let ep = resolveEpisode(item) {
            episodeSheetItem = EpisodeSheetItem(episode: ep)
        }
    }
}

// MARK: - Clip Row Text

/// The words and the small decisions of an Up Next clip row, apart from the view so they can be tested.
///
/// Internal, not private, for `UpNextClipRowTests`; the row itself is private to this file.
enum UpNextClipRowText {
    /// "{start}–{end} · {length} · {episode} · {podcast}". Joins are built here with a middle dot and need no catalog key. An
    /// empty part (a pulled row that never knew its episode's title) is left out rather than leaving a dangling dot. An episode
    /// row has no clip detail.
    static func detail(_ item: QueueItem) -> String {
        guard let clip = item.queueClip else { return "" }
        return [QueueClipText.range(clip), QueueClipText.length(clip), item.title, item.podcastTitle]
            .filter { !$0.isEmpty }
            .joined(separator: " \u{00B7} ")
    }

    /// The small pill's word: "Topic" or "Moment", by the row's kind. Two keys, one `String(localized:)` per arm, so each is
    /// extracted and translated on its own.
    static func badge(_ kind: QueueClip.Kind) -> String {
        switch kind {
        case .topic:
            String(localized: "queue.clip.badge.topic", defaultValue: "Topic",
                   comment: "Small pill on an Up Next row that marks it as a topic: one subject an episode tells, in one to six stretches, made by Ultra and played on its own. A badge that grows with its text, but keep it one short word. The same word as the player's 'Topic · …' banner.")
        case .moment:
            String(localized: "queue.clip.badge.moment", defaultValue: "Moment",
                   comment: "Small pill on an Up Next row that marks it as a moment: one short highlight of an episode, made by Ultra, played on its own. A badge that grows with its text, but keep it one short word. The same word as the player's 'Moment · …' banner.")
        }
    }

    /// What a click, tap or VoiceOver activation of a clip row does.
    enum Activation: Equatable { case play, details }

    /// The same rule as the playing episode row (`NowPlayingQueueRow` opens Details): the row whose run plays now opens the episode
    /// sheet, where the clip's button reads Pause or Resume. Any other row plays its clip.
    static func activation(isPlaying: Bool) -> Activation {
        isPlaying ? .details : .play
    }

    /// The line a failed clip row shows (its banner), and what VoiceOver reads as its value.
    static var cannotPlay: String {
        String(localized: "queue.clip.cannotPlay", defaultValue: "This clip can't play here",
               comment: "Spoken by VoiceOver when a clip in Up Next cannot be played. A clip the listener tapped leaves its row and the player as they were; a clip that Next or the end of an episode reached is skipped, and playback goes on to the next episode.")
    }

    /// What the driver says about one row.
    struct Marks: Equatable {
        /// The row's run plays now: the row is marked and stays in the list.
        var isPlaying: Bool
        /// The row could not play in this session: it says so, until the session ends.
        var cannotPlay: Bool
    }

    /// Derived from the driver's own state (`playingRowId`, `failedRowIds`), never timed: the line stays as long as the driver
    /// holds the row as failed.
    static func marks(rowId: String, playingRowId: String?, failedRowIds: Set<String>) -> Marks {
        Marks(isPlaying: playingRowId == rowId, cannotPlay: failedRowIds.contains(rowId))
    }

    enum Removal: Equatable {
        case remove
        case markDone
    }

    /// What taking a clip row out of Up Next does under the listener's removal preference; nil means ask. "Remove and mark
    /// played" has no clip meaning (a clip is not played), and its clip counterpart is Mark Done, as `clearAllQueue` already
    /// treats it.
    static func removal(under action: QueueRemovalAction) -> Removal? {
        switch action {
        case .removeOnly: .remove
        case .removeAndMarkPlayed: .markDone
        case .ask: nil
        }
    }
}

/// The "Topic" or "Moment" pill on an Up Next clip row. Its width is its text's: no fixed width, and `fixedSize` so a longer word
/// (Italian "Argomento", Dutch "Onderwerp") or an accessibility text size grows the pill instead of truncating or overlapping the
/// title.
/// The row puts it below the title at accessibility sizes.
struct UpNextClipBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(.quaternary))
            .fixedSize()
    }
}

// MARK: - Up Next Row

/// One Up Next row, and everything the user can do to it.
///
/// Extracted from `QueueView.queueItemView(for:)` for the same reason
/// `NowPlayingQueueRow` was extracted from `QueueView.body`, and it is the same
/// reason twice: **a `@ViewBuilder` method of `QueueView` is not a child view.**
/// Its `@Observable` reads are tracked against `QueueView.body` — the body
/// evaluation they happen inside — and `body` holds the `List` and its `ForEach`
/// over the (possibly 1,400-item) queue. So the `activeDownloads` read this
/// row's download affordance needs would have re-invalidated the whole parent on
/// every download progress tick if it had been added where the affordance used
/// to live. Here it is tracked against one row's own body.
///
/// `QueueViewDownloadStateTests` enforces the boundary by scanning the whole of
/// `struct QueueView`, not just its `body`, precisely because the old method sat
/// outside `body`'s braces while costing exactly as much as a read inside them.
private struct UpNextQueueRow: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager
    let item: QueueItem
    /// What Ultra says about this episode. Handed in by the list: this body reads `activeDownloads`, so it must not work it out.
    let ultraMark: UltraMarkState?
    let resolveEpisode: (QueueItem) -> Episode?
    @Binding var episodeSheetItem: EpisodeSheetItem?
    let onDownloadTap: (QueueItem) -> Void
    let onRemove: (QueueItem) -> Void

    /// Plays this queued episode now and keeps what was playing at the front of Up Next. The click,
    /// the context menu's Play and the VoiceOver "Play" action all run this one body.
    private func play() {
        let player = playerManager
        guard let live = player.queue.first(where: { $0.matchesExactSource(item) }) else { return }
        player.playExplicitQueueItem(live, preserveCurrent: true,
            requiringCurrentRequest: { player.queue.contains { $0.matchesExactSource(live) } })
    }

    #if os(macOS)
    /// Whether this row is the first or last of Up Next: O(1), so `body` can ask on every tick.
    private var isFirst: Bool { playerManager.audioManager.queue.first?.id == item.id }
    private var isLast: Bool { playerManager.audioManager.queue.last?.id == item.id }

    /// Moves this row one place in Up Next. The index is found when the action runs, not in `body`.
    private func move(_ direction: RowMove.Direction) {
        let audio = playerManager.audioManager
        guard let index = audio.queue.firstIndex(where: { $0.id == item.id }),
              let step = RowMove.arguments(at: index, direction, count: audio.queue.count) else { return }
        audio.moveQueueItems(from: step.from, to: step.to)
        TipsCenter.shared.featureUsed(.upNextArranged)
    }
    #endif

    var body: some View {
        // Both decisions, once, so the menu label, its glyph and the VoiceOver
        // action name can never disagree about what a tap will do.
        let isDownloaded = downloadManager.isDownloaded(item.id)
        let isDownloadFailed = EpisodeDownloadHelper.isDownloadFailed(downloadManager.activeDownloads[item.id])

        QueueItemRow(item: item, ultraMark: ultraMark, onActivate: play)
            .contextMenu {
                Button {
                    play()
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                Button {
                    playerManager.audioManager.moveToTop(item)
                    TipsCenter.shared.featureUsed(.upNextArranged)
                } label: {
                    Label("Play Next", systemImage: "text.insert")
                }
                Divider()
                Button {
                    onDownloadTap(item)
                } label: {
                    // Failure-aware, and all-literal on purpose — see the
                    // VoiceOver action below.
                    Label(
                        isDownloaded ? "Remove Download" : (isDownloadFailed ? "Retry Download" : "Download"),
                        systemImage: isDownloaded ? "trash" : (isDownloadFailed ? "arrow.clockwise.circle" : "arrow.down.circle")
                    )
                }
                Button(role: .destructive) {
                    onRemove(item)
                } label: {
                    Label("Remove from Queue", systemImage: "minus.circle")
                }
                Button {
                    playerManager.markQueuedEpisodeAsPlayed(item)
                } label: {
                    Label("Mark as Played", systemImage: "checkmark.circle")
                }
                // The episode is resolved when the button is pressed, not while the menu is built: this builder
                // runs on every evaluation of the row's body.
                Button {
                    if let ep = resolveEpisode(item) {
                        podcastManager.toggleHidden(episode: ep)
                    }
                } label: {
                    let isHidden = podcastManager.episodeActionSync.isHidden(guid: item.id)
                    Label(isHidden ? "Unhide" : "Hide", systemImage: isHidden ? "eye" : "eye.slash")
                }
                #if os(macOS)
                if !isFirst {
                    Button { move(.up) } label: { Label("Move Up", systemImage: "arrow.up") }
                }
                if !isLast {
                    Button { move(.down) } label: { Label("Move Down", systemImage: "arrow.down") }
                }
                #endif
                Divider()
                Button {
                    if let ep = resolveEpisode(item) {
                        episodeSheetItem = EpisodeSheetItem(episode: ep)
                    }
                } label: {
                    Label("Details", systemImage: "info.circle")
                }
            }
            // MARK: VoiceOver - Queue Items
            .accessibilityAction(named: "Play") {
                play()
            }
            .accessibilityAction(named: "Play Next") {
                playerManager.audioManager.moveToTop(item)
                TipsCenter.shared.featureUsed(.upNextArranged)
            }
            // "Download" after a declined 401 names an action the user already
            // took. `EpisodeDownloadHelper.accessibilityActionName` takes one
            // Bool and has no failed variant, so the ternary is local, matching
            // the shipped precedent at EpisodeRow.swift:90. Every branch
            // must stay a bare literal: a Text(...) branch or any computed
            // String binds .accessibilityAction's @_disfavoredOverload and is
            // silently never translated (LocalizationAccessibilityGuardTests).
            .accessibilityAction(named: isDownloaded ? "Remove Download" : (isDownloadFailed ? "Retry Download" : "Download")) {
                onDownloadTap(item)
            }
            .accessibilityAction(named: "Remove from Queue") {
                onRemove(item)
            }
            .accessibilityAction(named: "Mark as Played") {
                playerManager.markQueuedEpisodeAsPlayed(item)
            }
            .accessibilityAction(named: podcastManager.episodeActionSync.isHidden(guid: item.id) ? "Unhide" : "Hide") {
                if let ep = resolveEpisode(item) {
                    podcastManager.toggleHidden(episode: ep)
                }
            }
            .accessibilityAction(named: "Details") {
                if let ep = resolveEpisode(item) {
                    episodeSheetItem = EpisodeSheetItem(episode: ep)
                }
            }
            #if os(macOS)
            .modifier(QueueRowKeyboard(canMoveUp: !isFirst, canMoveDown: !isLast,
                                       onRemove: { onRemove(item) }, onMove: move))
            .modifier(MacQueueReorderGrip(isVisible: !isFirst || !isLast))
            #endif
    }
}

// MARK: - Up Next Clip Row

/// One clip (a moment or a topic of an Ultra episode) as its own Up Next row.
///
/// A sibling of `UpNextQueueRow` and a separate struct, for the same reason that one was extracted: it reads the driver's
/// observed state (`playingRowId`, `failedRowIds`) itself, so a change there re-renders this row's body, not `QueueView.body`
/// and its list. It reads `upNextDriver` through the player, which holds it unobserved and sets it once at app start; the
/// driver's own properties are what is tracked. With no driver (a preview, a test) it draws as an idle row.
///
/// What it leaves out on purpose: Download, Hide and Mark as Played. A clip shares its episode's audio URL and has no file,
/// no hidden state and no played state of its own; its finished-with is Mark Done. Details opens the clip's episode, resolved
/// by the row's episode fields and never by the clip id.
private struct UpNextClipRow: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.ultraStore) private var ultraStore
    #if os(iOS)
    @State private var shareAnchor = SharePresentationAnchor()
    #endif
    let item: QueueItem
    @Binding var episodeSheetItem: EpisodeSheetItem?
    let onRemove: (QueueItem) -> Void

    /// Whether Share is offered: only while Ultra is on (a Mac sheet window nobody seeded reads no store, so it offers none).
    private var canShare: Bool { ultraStore?.isEnabled == true }

    /// Shares the clip as a link, else as the episode at the clip's first part. Nothing happens for a row that cannot play.
    private func shareClip() {
        guard canShare, let clip = item.queueClip, let run = UltraRun(queueClip: clip),
              let source = UltraRunSource(queueItem: item) else { return }
        let link = EpisodeDetailSheetHelper.resolveEpisodeForDisplay(
            guid: item.queueClip?.episodeGuid ?? item.audioUrl,
            subscriptions: podcastManager.subscriptions,
            fallbackQueueItem: item.episodeOfClip
        )?.link
        #if os(iOS)
        ClipSharePresenter.share(run: run, source: source, episodeLink: link, from: shareAnchor)
        #else
        ClipSharePresenter.share(run: run, source: source, episodeLink: link)
        #endif
    }

    /// Plays this clip now. The tap is a tapped entry (`preserveCurrent: true`), which parks what was playing; the clip
    /// router decides the rest (`AudioManager.playEpisode`). The click, the context menu's Play and the VoiceOver "Play" of a row that is not
    /// playing run this.
    private func playClip() {
        Task {
            await playerManager.audioManager.playEpisode(item, initialPosition: 0, preserveCurrent: true)
        }
    }

    /// Opens the clip's episode, resolved when the action runs, not while the menu is built.
    private func showDetails() {
        if let episode = EpisodeDetailSheetHelper.resolveEpisodeForDisplay(
            guid: item.queueClip?.episodeGuid ?? item.audioUrl,
            subscriptions: podcastManager.subscriptions,
            fallbackQueueItem: item.episodeOfClip
        ) {
            episodeSheetItem = EpisodeSheetItem(episode: episode, upNextClip: item)
        }
    }

    /// The row's own tap: the playing row opens Details, every other row plays (`UpNextClipRowText.activation`). The playing row's
    /// context menu and rotor leave Play out (`EpisodeAccessibility.clipRowActions(isPlaying:)`), so no path restarts a playing clip.
    private func activate(isPlaying: Bool) {
        switch UpNextClipRowText.activation(isPlaying: isPlaying) {
        case .play: playClip()
        case .details: showDetails()
        }
    }

    /// The one place an action's effect lives, so the context menu, the VoiceOver actions and the keyboard cannot disagree.
    private func perform(_ action: EpisodeAccessibility.ClipRowAction) {
        switch action {
        case .play: playClip()
        case .playNext:
            playerManager.playNextClipRow(item)
            TipsCenter.shared.featureUsed(.upNextArranged)
        case .markDone: playerManager.markClipRowDone(item)
        case .removeFromQueue: onRemove(item)
        case .share: shareClip()
        case .details: showDetails()
        }
    }

    #if os(macOS)
    /// Whether this row is the first or last of Up Next: O(1), so `body` can ask on every tick.
    private var isFirst: Bool { playerManager.audioManager.queue.first?.id == item.id }
    private var isLast: Bool { playerManager.audioManager.queue.last?.id == item.id }

    /// Moves this row one place in Up Next. The index is found when the action runs, not in `body`.
    private func move(_ direction: RowMove.Direction) {
        let audio = playerManager.audioManager
        guard let index = audio.queue.firstIndex(where: { $0.id == item.id }),
              let step = RowMove.arguments(at: index, direction, count: audio.queue.count) else { return }
        audio.moveQueueItems(from: step.from, to: step.to)
        TipsCenter.shared.featureUsed(.upNextArranged)
    }
    #endif

    /// The title and its badge: side by side, and stacked (title first, badge below) at accessibility sizes, where the title needs the width.
    private var titleLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
    }

    var body: some View {
        let driver = playerManager.upNextDriver
        let kind = item.queueClip?.kind ?? .moment
        let marks = UpNextClipRowText.marks(rowId: item.id, playingRowId: driver?.playingRowId,
                                            failedRowIds: driver?.failedRowIds ?? [])

        Button { activate(isPlaying: marks.isPlaying) } label: {
            HStack(spacing: 12) {
                CachedAsyncImage(url: URL(string: item.artworkUrl ?? "")) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 3) {
                    titleLayout {
                        Text(item.upNextTitle)
                            .font(.subheadline.bold())
                            .foregroundColor(marks.isPlaying ? .accentColor : .primary)
                            .lineLimit(2)
                        UpNextClipBadge(text: UpNextClipRowText.badge(kind))
                    }

                    Text(UpNextClipRowText.detail(item))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    if marks.cannotPlay {
                        // Text as well as a glyph: the state never rests on colour alone.
                        Label {
                            Text(UpNextClipRowText.cannotPlay)
                                .foregroundStyle(.secondary)
                        } icon: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundColor(.red)
                        }
                        .font(.caption2)
                    }
                }

                Spacer()

                if marks.isPlaying {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundColor(.accentColor)
                        .font(.caption)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .background(SharePresentationAnchorView(anchor: shareAnchor).allowsHitTesting(false))
        #endif
        .contextMenu {
            // The playing row has no Play, as the playing episode row has none: Play restarts the clip from part 1, paused or not.
            if !marks.isPlaying {
                Button { perform(.play) } label: {
                    Label("Play", systemImage: "play.fill")
                }
            }
            Button { perform(.playNext) } label: {
                Label("Play Next", systemImage: "text.insert")
            }
            Divider()
            Button { perform(.markDone) } label: {
                Label(EpisodeAccessibility.ClipRowAction.markDone.name, systemImage: "checkmark.circle")
            }
            Button(role: .destructive) { perform(.removeFromQueue) } label: {
                Label("Remove from Queue", systemImage: "minus.circle")
            }
            #if os(macOS)
            if !isFirst {
                Button { move(.up) } label: { Label("Move Up", systemImage: "arrow.up") }
            }
            if !isLast {
                Button { move(.down) } label: { Label("Move Down", systemImage: "arrow.down") }
            }
            #endif
            Divider()
            if canShare {
                Button { perform(.share) } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
            Button { perform(.details) } label: {
                Label("Details", systemImage: "info.circle")
            }
        }
        // MARK: VoiceOver - Clip Row
        // One element. The glyphs and the badge are folded into the label ("Topic: …" or "Moment: …"); a playing row says so as a trait, and a
        // failed row says why as its value. The value is an all-literal ternary on purpose: the literal is the catalog key, and
        // a computed String would bind `.accessibilityValue`'s `@_disfavoredOverload` and never be translated.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EpisodeAccessibility.clipRowLabel(
            isTopic: kind == .topic,
            clipTitle: item.upNextTitle,
            length: item.queueClip.map(QueueClipText.length) ?? "",
            episodeTitle: item.title,
            podcastTitle: item.podcastTitle
        ))
        .accessibilityValue(marks.cannotPlay ? "queue.clip.cannotPlay" : "")
        #if os(iOS)
        .accessibilityHint(marks.isPlaying ? "Double tap to show details" : "Double tap to play")
        #endif
        .accessibilityAddTraits(marks.isPlaying ? [.isButton, .isSelected] : .isButton)
        .accessibilityActions {
            ForEach(EpisodeAccessibility.clipRowActions(isPlaying: marks.isPlaying), id: \.self) { action in
                // Share is offered only while Ultra is on, like the context menu's.
                if action != .share || canShare {
                    Button(action.name) { perform(action) }
                }
            }
        }
        #if os(macOS)
        .modifier(QueueRowKeyboard(canMoveUp: !isFirst, canMoveDown: !isLast,
                                   onRemove: { onRemove(item) }, onMove: move))
        .modifier(MacQueueReorderGrip(isVisible: !isFirst || !isLast))
        #endif
    }
}

#if os(macOS)
/// A drag surface beside the playback button, which handles mouse-down inside its own bounds.
private struct MacQueueReorderGrip: ViewModifier {
    let isVisible: Bool

    func body(content: Content) -> some View {
        let gripWidth: CGFloat = 32
        content
            .padding(.trailing, isVisible ? gripWidth : 0)
            .overlay(alignment: .trailing) {
                if isVisible {
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.secondary)
                        .frame(width: gripWidth, height: 44)
                        .contentShape(Rectangle())
                        .accessibilityHidden(true)
                }
            }
    }
}

/// The Mac keyboard and VoiceOver path for an Up Next row. Delete removes it (the caller routes
/// through the user's removal preference, so "ask" still asks). ⌥↑ and ⌥↓ move it. The same moves
/// are named VoiceOver actions, offered only when they can happen: an action that silently does
/// nothing is worse than none. The keys fire when the row's Button has focus, which is Tab under
/// Full Keyboard Access (a real-Mac check).
private struct QueueRowKeyboard: ViewModifier {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onRemove: () -> Void
    let onMove: (RowMove.Direction) -> Void

    func body(content: Content) -> some View {
        content
            .onDeleteCommand(perform: onRemove)
            // Arrow keys also carry .numericPad and .function, so never compare modifiers with ==. Mask to the four user modifiers.
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .option, canMoveUp else { return .ignored }
                onMove(.up)
                return .handled
            }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.command, .control, .option, .shift]) == .option, canMoveDown else { return .ignored }
                onMove(.down)
                return .handled
            }
            .accessibilityActions {
                if canMoveUp { Button("Move Up") { onMove(.up) } }
                if canMoveDown { Button("Move Down") { onMove(.down) } }
            }
    }
}
#endif

// MARK: - Queue Item Row

/// The Up Next / Now Playing row.
///
/// **Why this view reads `DownloadManager.activeDownloads` itself.** Up Next is
/// where `QueueView.downloadAction` starts a download, and it was the only
/// download entry point in the app that rendered none of the resulting state —
/// `PodcastDetailView`, `LibraryEpisodeListView` and `EpisodeDetailSheet` all go
/// through `EpisodeDownloadHelper`, while this file read only
/// `downloadManager.isDownloaded(item.id)`. So a protected episode whose stored
/// password is now wrong: the user taps Download, `handleDownloadCompleted`
/// correctly declines the 401 and marks the task `.failed`, and the row does not
/// change at all. The tap looks like it did nothing.
///
/// The read lives *here*, in the row, and deliberately not in `QueueView.body`:
/// `activeDownloads` is mutated at download-progress-tick frequency
/// (`DownloadManager.urlSession(_:downloadTask:didWriteData:…)`), and
/// `QueueView.body` holds the `List` and its `ForEach` over the (possibly
/// 1,400-item) queue, so a read up there would re-invalidate the whole parent on
/// every tick — exactly the cost the per-row scoping removed. This mirrors
/// `PodcastDetailView`'s `DownloadObservingEpisodeRow`, including its caveat:
/// under `@Observable` the dependency is tracked on the `activeDownloads`
/// property, not the subscripted key, so every row's (cheap) body still re-runs
/// on a tick. What it buys is that the parent's does not.
struct QueueItemRow: View {
    @Environment(DownloadManager.self) private var downloadManager
    let item: QueueItem
    var isNowPlaying: Bool = false
    var progress: Double = 0
    /// What Ultra says about this episode, or nil. `UpNextQueueRow` works it out once per body; the row never asks a store, and
    /// the Now Playing row gets none.
    var ultraMark: UltraMarkState? = nil
    /// What a click, Space or Return on the row does: play the episode (Up Next) or open the
    /// playing one's details (Now Playing). A Button, not a tap gesture, so the keyboard and Voice
    /// Control reach it.
    let onActivate: () -> Void

    /// The date, the duration and Ultra's mark. A queue row asks for it twice, with the mark and without, so a width that cannot hold
    /// the mark gives up the pill and keeps the date.
    @ViewBuilder
    private func metadataLine(showsMark: Bool) -> some View {
        HStack(spacing: 8) {
            // Publication date
            if let pubDate = item.pubDate {
                Text(pubDate, style: .date)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            
            // Duration / Remaining
            if let duration = item.durationSeconds, duration > 0 {
                if isNowPlaying {
                    let listened = Int(progress * 100)
                    Text(DurationFormatting.percentListened(listened))
                        .font(.caption2.bold())
                        .foregroundColor(.accentColor)
                } else if item.positionSeconds > 0 {
                    let remaining = duration - item.positionSeconds
                    Text(DurationFormatting.remaining(TimeInterval(remaining)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(PlayerManager.formatDuration(TimeInterval(duration)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            // Ultra mark: a text pill that renders whole or not at all.
            if showsMark, let ultraMark {
                UltraMark(state: ultraMark)
            }
        }
    }

    /// With a mark: the line with it, then without it, held to one line. Without one: the one line this row always drew.
    @ViewBuilder
    private var metadata: some View {
        if ultraMark != nil {
            ViewThatFits(in: .horizontal) {
                metadataLine(showsMark: true)
                metadataLine(showsMark: false)
            }
            .lineLimit(1)
        } else {
            metadataLine(showsMark: false)
        }
    }

    var body: some View {
        let activeDownload = downloadManager.activeDownloads[item.id]
        let isDownloading = EpisodeDownloadHelper.isDownloadInProgress(activeDownload)
        let isDownloadFailed = EpisodeDownloadHelper.isDownloadFailed(activeDownload)

        Button(action: onActivate) {
        HStack(spacing: 12) {
            // Artwork
            CachedAsyncImage(url: URL(string: item.displayArtworkUrl ?? "")) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            }
            .frame(width: 50, height: 50)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.subheadline.bold())
                    .foregroundColor(isNowPlaying ? .accentColor : .primary)
                    .lineLimit(2)
                
                Text(item.podcastTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                
                metadata
            }
            
            Spacer()

            // Download state. Same glyph vocabulary as `EpisodeRow`'s download
            // button so the two screens never disagree about what a failed
            // download looks like. Not a control: the row's Button
            // plays the episode, and the download/retry action lives in the
            // context menu and the VoiceOver action beside it.
            if isDownloading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            } else if isDownloadFailed {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(.red)
                    .font(.caption)
                    .accessibilityHidden(true)
            }

            if isNowPlaying {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundColor(.accentColor)
                    .font(.caption)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // MARK: VoiceOver Accessibility
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(EpisodeAccessibility.queueItemLabel(
            title: item.title,
            podcastTitle: item.podcastTitle,
            durationSeconds: item.durationSeconds,
            positionSeconds: item.positionSeconds,
            isNowPlaying: isNowPlaying,
            progress: progress,
            ultraSpoken: ultraMark.map(UltraMark.spoken)
        ))
        // The glyph above is `accessibilityHidden` because this row is one
        // `accessibilityElement(children: .ignore)`; the state it shows reaches
        // VoiceOver here instead. All-literal ternary on purpose — an
        // interpolated or computed String binds `.accessibilityValue`'s
        // `@_disfavoredOverload` and is never translated
        // (`LocalizationAccessibilityGuardTests`). Both keys already exist,
        // reused from `EpisodeDetailSheet` so the two screens say the same word.
        .accessibilityValue(isDownloading ? "Downloading" : (isDownloadFailed ? "Download failed. Retry" : ""))
        #if os(macOS)
        .accessibilityHint(isNowPlaying ? "Shows episode details" : "Plays the episode")
        #else
        .accessibilityHint(isNowPlaying ? "Double tap to show details" : "Double tap to play")
        #endif
        .accessibilityAddTraits(isNowPlaying ? [.isButton, .isSelected] : .isButton)
    }
}
