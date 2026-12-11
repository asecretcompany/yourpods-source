import SwiftUI
import SwiftData

/// Caches the Episode resolved for `NowPlayingBar.currentEpisode`, keyed by
/// `PlayerManager.currentEpisodeGuid`, so a 2Hz position-driven body
/// re-evaluation reads the cache instead of re-running episode resolution
/// on every tick (nine `currentEpisode` reads inside `NowPlayingBar
/// .body` — context menu Details/Hide, title tap, the hide accessibility
/// action's label and handler, the overflow menu's Details/Hide, and the
/// Share submenu's three `episodeLink` reads — each re-ran an O(podcasts ×
/// episodes) scan on every read before this fix).
///
/// A `final class`, not a value type, so a single instance can be held in
/// `@State` and mutated from `NowPlayingBar`'s non-mutating computed
/// properties (`currentEpisode`) without struct copy-on-write ceremony.
/// See `CurrentEpisodeResolutionCacheTests` for the call-count contract this
/// enforces.
final class CurrentEpisodeResolutionCache {
    private var resolvedGuid: String?
    private var resolvedEpisode: Episode?
    /// Whether `resolvedEpisode` was a PERSISTED SwiftData object at the
    /// moment it was cached (captured once, right when `resolve()` returns —
    /// see the doc comment below for why this can't be re-derived later from
    /// the episode's own state). `false` for a transient episode
    /// (`EpisodeDetailSheetHelper.transientEpisode`) or when nothing is cached.
    private var resolvedEpisodeWasPersisted = false

    /// Returns the cached episode if `guid` matches the last-resolved GUID
    /// AND that cached episode is still valid to hand back (see the
    /// liveness check below). Otherwise calls `resolve()` and caches the
    /// result. A nil `guid` (nothing playing) clears the cache and returns
    /// nil without calling `resolve()`.
    ///
    /// Two things are deliberately NOT cached as permanent:
    ///
    /// 1. **A nil resolution.** A guid can be resolvable-but-not-yet (e.g.
    ///    cold launch, where `body` can evaluate before subscriptions/
    ///    SwiftData have loaded) rather than unresolvable forever, and the
    ///    pre-fix behavior (re-resolving every 2Hz tick) self-healed that
    ///    automatically. So a nil retries on every read for the same guid —
    ///    bounded now by the batched fetch in
    ///    `NowPlayingBar.resolveCurrentEpisode`, not the old O(podcasts ×
    ///    episodes) scan.
    ///
    /// 2. **A cached episode that has since been DELETED from SwiftData.**
    ///    `Podcast.episodes` cascade-deletes (`Podcast.swift`), and
    ///    unsubscribing (`PodcastManager.removeSubscription`) does not stop
    ///    or touch playback — an episode from the just-unsubscribed podcast
    ///    can keep playing, with `currentEpisodeGuid` unchanged, while its
    ///    `Episode`/`Podcast` rows are deleted — synchronously, `delete()`
    ///    immediately followed by `safeSave()`, no `await` between them — out
    ///    from under the very reference this cache is holding. Reading a
    ///    `@Persisted` property (e.g. `.guid`, read by the Hide accessibility
    ///    action on every body pass — no tap or VoiceOver required) on a
    ///    deleted model traps in `_FullFutureBackingData.getValue`, an
    ///    uncatchable crash — the exact class this codebase already shipped
    ///    and fixed once, see `DeletedModelAccessCrashTests.swift`,
    ///    `Podcast.effectiveSettings`,
    ///    `EpisodeActionSyncService.buildEpisodeIndex`. The pre-fix
    ///    unmemoized property was immune (it re-scanned `subscriptions` —
    ///    already updated by the same unsubscribe call — fresh on every
    ///    read, so it could never observe a since-deleted episode at all);
    ///    memoizing across ticks is what makes a stale reference holdable,
    ///    so this cache must guard against it.
    ///
    ///    **This is NOT a plain `!isDeleted` (or `modelContext != nil`)
    ///    check at read time** — empirically verified
    ///    (`CurrentEpisodeResolutionCacheDeletedModelTests`): `isDeleted` is
    ///    `true` only in the narrow window between `delete()` and the next
    ///    `save()`. Once that save FLUSHES — which `removeSubscription` does
    ///    synchronously, well before this cache is ever read again —
    ///    `isDeleted` reverts to `false` AND `modelContext` becomes `nil`. At
    ///    that point the object is indistinguishable, by its own instance
    ///    state, from a transient episode that was simply never inserted
    ///    into any context (`modelContext == nil`, `isDeleted == false`,
    ///    always, for both). Neither flag alone, nor both together, tells
    ///    "always was transient" apart from "was persisted and is now gone"
    ///    once the delete has flushed — the state this cache will actually
    ///    observe every real time it matters, since production code never
    ///    reads it mid-transaction.
    ///
    ///    So provenance is captured explicitly, once, the instant a fresh
    ///    resolution comes back: `resolvedEpisodeWasPersisted =
    ///    (episode?.modelContext != nil)`. A freshly-fetched persisted
    ///    episode (e.g. from `PodcastManager.episodes(withGuids:)`) is
    ///    necessarily still live at that exact instant, so this reliably
    ///    tags it `true`; a transient episode is tagged `false`. On a later
    ///    read, a `true`-tagged episode must still show `modelContext != nil`
    ///    (plus `!isDeleted`, defensively, for the narrow pre-flush window
    ///    too) to be handed back — if its context has gone `nil`, it was
    ///    deleted-and-flushed, and the cache falls through to `resolve()`
    ///    instead of vending the dead reference. A `false`-tagged (transient)
    ///    episode skips this check entirely and is always still valid,
    ///    because it never had a context to lose.
    func episode(forGuid guid: String?, resolve: () -> Episode?) -> Episode? {
        guard let guid else {
            resolvedGuid = nil
            resolvedEpisode = nil
            resolvedEpisodeWasPersisted = false
            return nil
        }
        if guid == resolvedGuid, let resolvedEpisode {
            let stillLive = !resolvedEpisodeWasPersisted
                || (!resolvedEpisode.isDeleted && resolvedEpisode.modelContext != nil)
            if stillLive {
                return resolvedEpisode
            }
            // Falls through: was persisted at cache time and is no longer —
            // re-resolve rather than vend the now-dead reference.
        }
        let episode = resolve()
        resolvedGuid = guid
        resolvedEpisode = episode
        resolvedEpisodeWasPersisted = episode?.modelContext != nil
        return episode
    }
}

/// Persistent mini-player bar shown at the bottom of the screen.
/// Clean layout: artwork | title (+ chapter) | skip-back | play/pause | skip-fwd | ⋯ menu
/// Tapping artwork or title opens the episode detail view.
struct NowPlayingBar: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings
    @Environment(SleepTimerManager.self) private var sleepTimer
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.modelContext) private var modelContext
    @Environment(ChapterCoordinator.self) private var chapterCoordinator
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.ultraSharingEnabled) private var ultraSharingEnabled
    @Environment(\.macUnlockSheetHost) private var macUnlockHost
    // Read only to re-inject into the full-player presentation below: PlayerView
    // now opens Up Next, and QueueView draws an OfflineBanner that reads this.
    @Environment(NetworkMonitor.self) private var networkMonitor
    @State private var showFullPlayer = false
    @State private var episodeSheetItem: EpisodeSheetItem?
    @State private var showSpeedPicker = false
    #if os(iOS)
    @State private var shareAnchor = SharePresentationAnchor()
    #endif
    @State private var showSleepTimer = false
    @State private var showChapters = false
    @State private var showTranscript = false

    /// The scrub preview on the progress band: the fraction of the bar under the finger, nil when none is showing. The bar's
    /// height and fill and both time labels read only this. It is gesture state because the system resets gesture state when
    /// it cancels a gesture (a sheet presents, a call comes in, a system edge swipe takes over), where `onEnded` never runs.
    @GestureState private var seekPreview: Double? = nil
    /// The same preview, kept for the release: `onEnded` can't count on the gesture state still being set, so it reads this
    /// and `seekDragStart`. It outlives a cancelled gesture, so it only counts for the gesture that began at `seekDragStart`.
    @State private var seekScrubLatch: Double?
    /// Where the seek drag in progress began: a different start is a new gesture.
    @State private var seekDragStart: CGPoint?
    @State private var transcriptDescriptorPresentation = TranscriptDescriptorPresentationState()
    @State private var transcriptMetadataRefreshRevision = 0
    @State private var showAddNote = false
    /// Set to present the Markdown export sheet from the Share… submenu.
    @State private var exportSheetItem: EpisodeSheetItem?

    /// Backs `currentEpisode` — resolves once per `currentEpisodeGuid`
    /// change instead of on every 2Hz body re-evaluation.
    @State private var episodeCache = CurrentEpisodeResolutionCache()

    /// Chapters for the currently playing item, owned by `ChapterCoordinator`
    /// rather than fetched independently here — see the
    /// coordinator's own doc comment for the full embedded → feed fallback
    /// chain and why it ranks embedded chapters first.
    private var chapters: [Chapter] { chapterCoordinator.visibleChapters }

    private var transcriptPresentationRequest: TranscriptPresentationRequest? {
        guard let item = playerManager.audioManager.currentItem,
              let descriptor = TranscriptEpisodeDescriptor(queueItem: item) else { return nil }
        return TranscriptPresentationRequest(descriptor)
    }

    private var transcriptEpisode: TranscriptEpisodeDescriptor? {
        guard let request = transcriptPresentationRequest else { return nil }
        return transcriptDescriptorPresentation.descriptor(for: request)
    }

    /// The current Episode model for the QueueItem GUID, read from
    /// `episodeCache` — resolved at most once per `currentEpisodeGuid`
    /// change, not on every one of `body`'s nine reads of this
    /// property per 2Hz position tick. See `resolveCurrentEpisode()` for
    /// the actual resolution logic and `CurrentEpisodeResolutionCacheTests`
    /// for the call-count contract.
    private var currentEpisode: Episode? {
        episodeCache.episode(forGuid: playerEpisode?.guid) {
            resolveCurrentEpisode()
        }
    }

    /// Resolve the Episode for `playerEpisode.guid` (the engine's current item, or the run's source episode while a run owns the
    /// player: a part's id names no episode, so Details, Hide and the share link would act on a made-up one). Prefers
    /// `PodcastManager.episodes(withGuids:)` — one batched FetchDescriptor —
    /// over `EpisodeDetailSheetHelper.resolveEpisodeForDisplay`'s O(podcasts
    /// × episodes) linear scan of every subscription, but that fetch
    /// is unscoped (whole-store, no profile filter), so
    /// `EpisodeDetailSheetHelper.resolveSubscribedEpisode` re-checks each
    /// candidate against `podcastManager.subscriptions` before accepting it —
    /// see that function's doc comment for why an unscoped fetch is a real,
    /// reachable widening (a podcast can be disassociated from the active
    /// profile without its rows being deleted) and not just a hypothetical.
    /// Falls back to synthesizing a transient Episode from the QueueItem
    /// when no candidate belongs to a subscribed podcast (e.g. queued from
    /// search without subscribing) — see
    /// `EpisodeDetailSheetHelper.transientEpisode`, the same branch-2
    /// fallback `resolveEpisodeForDisplay` itself uses, so non-subscribed
    /// episodes still get the full detail sheet.
    ///
    /// Only called from `episodeCache.episode(forGuid:resolve:)` above — at
    /// most once per `currentEpisodeGuid` change, never per read.
    private func resolveCurrentEpisode() -> Episode? {
        guard let guid = playerEpisode?.guid else { return nil }
        return EpisodeDetailSheetHelper.resolveSubscribedEpisode(
            guid: guid,
            candidateEpisodes: podcastManager.episodes(withGuids: [guid]),
            subscriptions: podcastManager.subscriptions,
            fallbackQueueItem: playerManager.audioManager.currentItem
        )
    }

    /// Current chapter based on playback position.
    private var currentChapter: Chapter? {
        guard !chapters.isEmpty else { return nil }
        let pos = playerManager.currentPosition
        return chapters.last(where: { $0.startTime <= pos })
    }

    /// Mini-player thumbnail: the current chapter's own art when the chapter
    /// declares one, otherwise the episode's artwork. Routes through the shared
    /// `ChapterArtworkView.selection` gate — reading the coordinator's owned
    /// `currentChapter` rather than recomputing selection here — so the
    /// thumbnail swaps in lockstep with the full-screen player's main artwork.
    @ViewBuilder
    private func miniPlayerArtwork(episodeArtworkUrl: String?) -> some View {
        switch ChapterArtworkView.selection(forCurrentChapter: chapterCoordinator.currentChapter) {
        case .chapter(let chapter):
            ChapterArtworkView(chapter: chapter, size: 44, cornerRadius: 6)
        case .episode:
            CachedAsyncImage(url: URL(string: episodeArtworkUrl ?? "")) { image in
                image.resizable().aspectRatio(contentMode: .fill)
            } placeholder: {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary)
            }
        }
    }

    /// Inset from the screen edges, and the matching corner radius, that make
    /// the bar read as a floating capsule rather than a docked strip.
    ///
    /// Unconditional, on every platform and every OS version. Builds 18 and 19
    /// collapsed both to zero on iOS 26, where the system hosted the bar and
    /// supplied its own inset and shape; `ContentView` draws the bar everywhere
    /// again, so the geometry is ours everywhere. There is no host left to
    /// disagree with.
    private static let floatingInset: CGFloat = 10
    private static let floatingCornerRadius: CGFloat = 20

    /// Whether a run owns the player now: it is on and the engine's current item is one of its parts. The one gate: the run banner,
    /// the hidden Transcript and the episode the controls name all follow it.
    private var runOwnsPlayer: Bool {
        guard let ultraRun, let item = playerManager.audioManager.currentItem else { return false }
        return UltraResultsLayout.ownsPlayer(status: ultraRun.status, itemIsRunPart: item.isUltraRunPart)
    }

    /// The Up Next row the playing clip came from, for the Details paths: Details then opens the episode sheet led by that clip.
    /// Nil unless an Up Next run owns the player and its row is still listed. Called only inside button actions, never in `body`
    /// (the bar's body runs on every position tick).
    private func currentUpNextClipRow() -> QueueItem? {
        guard let ultraRun, runOwnsPlayer else { return nil }
        return UltraResultsLayout.upNextClipRow(origin: ultraRun.origin, queue: playerManager.audioManager.queue)
    }

    /// The Controls menu's Stop Moment / Stop Topic: nil unless a run owns the player now, so the item is dimmed when there is nothing to stop.
    private var ultraStopCommand: UltraStopCommand? {
        guard let ultraRun, runOwnsPlayer, let run = ultraRun.run else { return nil }
        return UltraStopCommand(kind: run.kind) { ultraRun.stop() }
    }

    /// The episode the controls name (Add Note, Share, Details, Hide): the run's source while a run owns the player, else the current
    /// item (see the layout's helper). Cheap per tick: one status read, and the item is read only for a live run.
    private var playerEpisode: UltraResultsLayout.PlayerEpisode? {
        playerManager.audioManager.currentItem.map {
            UltraResultsLayout.playerEpisode(for: $0, runSource: ultraRun?.source, ownsPlayer: runOwnsPlayer)
        }
    }

    /// The clip's own time line while an Up Next clip owns the player: the progress line, the time
    /// labels and the seek bar run over its length, not the episode file's. Nil for a screen run (its bar stays in file time)
    /// and for every other player, which then reads nothing more than it did.
    private var upNextClipTimeline: (elapsed: TimeInterval, total: TimeInterval)? {
        guard let ultraRun, runOwnsPlayer else { return nil }
        return UltraResultsLayout.upNextTimeline(
            origin: ultraRun.origin,
            progress: ultraRun.joinedProgress(filePosition: playerManager.currentPosition))
    }

    /// Seeks the progress line to `seconds` of its own time line: joined time for a clip, file time otherwise.
    private func seekBar(to seconds: TimeInterval, clipTimeline: (elapsed: TimeInterval, total: TimeInterval)?) {
        if clipTimeline != nil {
            ultraRun?.seek(toJoined: seconds)
        } else {
            playerManager.seek(to: seconds)
        }
    }

    /// A VoiceOver step or a Mac arrow on the progress line. A clip steps 15 s inside itself; anything else steps by the skip
    /// intervals, as before.
    private func stepBar(_ direction: UltraAdjustDirection, clipTimeline: (elapsed: TimeInterval, total: TimeInterval)?,
                         skipBackward: Int, skipForward: Int) {
        if let clipTimeline {
            ultraRun?.seek(toJoined: UltraResultsLayout.adjustedSeek(elapsed: clipTimeline.elapsed, total: clipTimeline.total,
                                                                    direction: direction))
        } else {
            playerManager.seekRelative(seconds: SeekStep.seconds(direction == .increment ? .forward : .backward,
                                                                 skipBack: skipBackward, skipForward: skipForward))
        }
    }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .caption2) private var timeLabelHeight: CGFloat = 18

    static func controlsLayout(for size: DynamicTypeSize) -> AnyLayout {
        size.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
    }

    private var seekRegionHeight: CGFloat {
        #if os(iOS)
        max(44, timeLabelHeight + 8)
        #else
        timeLabelHeight + 6
        #endif
    }

    var body: some View {
        if let item = playerManager.audioManager.currentItem {
            // The loaded show's distances, else the globals: one read per body pass for action, glyph and label.
            let skipBackwardSeconds = playerManager.audioManager.skipIntervals.backward
            let skipForwardSeconds = playerManager.audioManager.skipIntervals.forward
            let clipTimeline = upNextClipTimeline
            let barPosition = clipTimeline?.elapsed ?? playerManager.currentPosition
            let barDuration = clipTimeline?.total ?? playerManager.currentDuration
            VStack(spacing: 0) {
                // Clip affordance: one short row, only while a shared
                // clip is armed or has just ended. This instance owns the VoiceOver
                // announcement, because the mini player is present whenever anything is
                // loaded — the full player is not.
                let clipState = ClipPlaybackBanner.visibleState(playerManager.audioManager.clipState, for: item)
                if clipState != .none {
                    ClipPlaybackBanner(
                        state: clipState,
                        compact: true,
                        announcesEnd: true,
                        onReplay: { playerManager.replayClip() },
                        onPlayFullEpisode: { playerManager.playFullEpisode() }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                // The run banner (Ultra): while a moment or topic owns the player, its compact caption and Stop sit with
                // today's top rows. The thin progress bar below stays in file time. A clip's own banner draws nothing for a
                // part (its bound hands off), so the two never stack.
                if let ultraRun, let run = ultraRun.run, runOwnsPlayer {
                    UltraRunBanner(kind: run.kind, title: run.title, partText: ultraRun.partText, compact: true,
                                   onStop: { ultraRun.stop() })
                        .padding(.leading, 12)
                        .padding(.trailing, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // Interactive seek bar
                GeometryReader { geo in
                    let currentProgress = PlayerManager.playbackProgress(
                        position: barPosition,
                        duration: barDuration
                    )
                    let displayProgress = seekPreview ?? currentProgress

                    let displayPosition = seekPreview.map { $0 * barDuration } ?? barPosition
                    let rightToLeft = layoutDirection == .rightToLeft

                    VStack(spacing: 0) {
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.secondary.opacity(0.2))
                            Rectangle().fill(Color.accentColor)
                                .frame(width: geo.size.width * displayProgress)
                        }
                        .frame(height: seekPreview != nil ? 6 : 3)

                        HStack {
                            Text(PlayerManager.formatTimestamp(displayPosition))
                            Spacer()
                            Text(DurationFormatting.remainingTimestamp(max(0, barDuration - displayPosition)))
                        }
                        .font(.caption2.monospacedDigit())
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .frame(maxHeight: .infinity)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: MiniPlayerSeekGesture.minimumDistance)
                            .updating($seekPreview) { value, preview, _ in
                                preview = MiniPlayerSeekGesture.nextPreview(
                                    previous: preview, translation: value.translation, locationX: value.location.x,
                                    width: geo.size.width, duration: barDuration, rightToLeft: rightToLeft)
                            }
                            .onChanged { value in
                                // A new gesture starts unlatched, even after one the system cancelled before its end.
                                if value.startLocation != seekDragStart {
                                    seekDragStart = value.startLocation
                                    seekScrubLatch = nil
                                }
                                seekScrubLatch = MiniPlayerSeekGesture.nextPreview(
                                    previous: seekScrubLatch, translation: value.translation, locationX: value.location.x,
                                    width: geo.size.width, duration: barDuration, rightToLeft: rightToLeft)
                            }
                            .onEnded { value in
                                let scrubbing = seekScrubLatch != nil && value.startLocation == seekDragStart
                                seekScrubLatch = nil
                                seekDragStart = nil
                                guard let target = MiniPlayerSeekGesture.seekTarget(
                                    scrubbing: scrubbing, translation: value.translation, locationX: value.location.x,
                                    width: geo.size.width, duration: barDuration, rightToLeft: rightToLeft) else { return }
                                seekBar(to: target, clipTimeline: clipTimeline)
                            }
                    )
                }
                .frame(height: seekRegionHeight)
                .accessibilityElement()
                .accessibilityLabel("Playback progress")
                .accessibilityValue(EpisodeAccessibility.progressValue(
                    position: Int(barPosition),
                    duration: Int(barDuration)
                ))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:
                        stepBar(.increment, clipTimeline: clipTimeline, skipBackward: skipBackwardSeconds, skipForward: skipForwardSeconds)
                    case .decrement:
                        stepBar(.decrement, clipTimeline: clipTimeline, skipBackward: skipBackwardSeconds, skipForward: skipForwardSeconds)
                    @unknown default:
                        break
                    }
                }
                #if os(macOS)
                // Keyboard path: with focus (Tab under Full Keyboard Access), left and right seek
                // by the configured Skip Back and Skip Forward intervals.
                .focusable()
                .onMoveCommand { direction in
                    switch direction {
                    case .left:
                        stepBar(.decrement, clipTimeline: clipTimeline, skipBackward: skipBackwardSeconds, skipForward: skipForwardSeconds)
                    case .right:
                        stepBar(.increment, clipTimeline: clipTimeline, skipBackward: skipBackwardSeconds, skipForward: skipForwardSeconds)
                    default:
                        break
                    }
                }
                #endif
                
                let metadata = HStack(spacing: 10) {
                    // Artwork (tapping opens the full player — its big chapter
                    // artwork is the point; the title tap below opens details).
                    // The thumbnail itself now follows the current chapter's art
                    // when the chapter declares one, falling back to episode art
                    // via the same gate the full-screen player uses.
                    Button {
                        showFullPlayer = true
                    } label: {
                        miniPlayerArtwork(episodeArtworkUrl: item.displayArtworkUrl)
                            .frame(width: 44, height: 44)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement()
                    .accessibilityLabel("Open full player")
                    .accessibilityAddTraits(.isButton)
                    #if os(macOS)
                    .accessibilityHint("Opens the full player with chapter artwork and controls")
                    #else
                    .accessibilityHint("Double tap, to open the full player with chapter artwork and controls")
                    #endif
                    .macTooltip("Open full player")
                    .contextMenu {
                        if let ep = currentEpisode {
                            Button {
                                episodeSheetItem = EpisodeSheetItem(episode: ep, upNextClip: currentUpNextClipRow())
                            } label: {
                                Label("Details", systemImage: "info.circle")
                            }
                            
                            Button {
                                podcastManager.toggleHidden(episode: ep)
                            } label: {
                                Label(
                                    podcastManager.episodeActionSync.isHidden(guid: ep.guid) ? "Unhide" : "Hide",
                                    systemImage: podcastManager.episodeActionSync.isHidden(guid: ep.guid) ? "eye" : "eye.slash"
                                )
                            }
                        }
                    }
                    
                    // Title + podcast (clicking opens episode details); the current chapter's
                    // name is its own control beneath them.
                    VStack(alignment: .leading, spacing: 1) {
                        Button {
                            if let ep = currentEpisode {
                                episodeSheetItem = EpisodeSheetItem(episode: ep, upNextClip: currentUpNextClipRow())
                            } else {
                                showFullPlayer = true
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title)
                                    .font(.caption.bold())
                                    .lineLimit(1)
                                Text(UltraResultsLayout.playerSubtitle(
                                    for: item, runSource: ultraRun?.source, origin: ultraRun?.origin ?? .screen, ownsPlayer: runOwnsPlayer))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(EpisodeAccessibility.nowPlayingLabel(
                            title: item.title,
                            podcastTitle: UltraResultsLayout.playerSubtitle(
                                for: item, runSource: ultraRun?.source, origin: ultraRun?.origin ?? .screen, ownsPlayer: runOwnsPlayer,
                                separator: EpisodeAccessibility.listSeparator),
                            isPlaying: playerManager.displaysPlaying
                        ))
                        .accessibilityAddTraits(.isButton)
                        #if os(macOS)
                        .accessibilityHint("Shows episode details")
                        #else
                        .accessibilityHint("Double tap, to show episode details")
                        #endif
                        .accessibilityAction(named: EpisodeAccessibility.hideActionName(
                            isHidden: currentEpisode.map {
                                podcastManager.episodeActionSync.isHidden(guid: $0.guid)
                            } ?? false
                        )) {
                            if let ep = currentEpisode {
                                podcastManager.toggleHidden(episode: ep)
                            }
                        }
                        .macTooltip("Details")

                        // Chapter indicator
                        if let chapter = currentChapter {
                            Button {
                                if !chapters.isEmpty {
                                    showChapters = true
                                }
                            } label: {
                                Text(chapter.title)
                                    .font(.system(size: 9))
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                let transport = HStack(spacing: 10) {
                    // Playback controls
                    HStack(spacing: 18) {
                        // Skip back
                        Button {
                            playerManager.seekRelative(seconds: -Double(skipBackwardSeconds))
                            TipsCenter.shared.record(.skipButtonTapped)
                        } label: {
                            Image(systemName: WatchSkipIntervals.symbolName(for: skipBackwardSeconds, direction: .backward))
                                .font(.body)
                                .macTouchTarget(horizontal: 9)
                        }
                        .accessibilityLabel("Skip back \(skipBackwardSeconds) seconds")
                        .macTooltip("Skip back \(skipBackwardSeconds) seconds")
                        
                        // Play/Pause (or Retry on error)
                        if let errorMsg = playerManager.errorMessage, !errorMsg.isEmpty {
                            Button {
                                // Retry: re-run playEpisode from scratch with fresh URL
                                if let item = playerManager.audioManager.currentItem {
                                    Task {
                                        await playerManager.audioManager.playEpisode(
                                            item,
                                            initialPosition: playerManager.currentPosition > 0 ? playerManager.currentPosition : nil
                                        )
                                    }
                                }
                            } label: {
                                Image(systemName: "arrow.clockwise.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.orange)
                                    .motionPulse()
                                    .macTouchTarget(horizontal: 9)
                            }
                            .accessibilityLabel("Retry playback")
                            .macTooltip("Retry playback")
                        } else {
                            // `displaysPlaying`, not `isPlaying`: during a topic's jump the engine is paused and the button reads Pause.
                            Button { playerManager.togglePlayPause() } label: {
                                Group {
                                    if playerManager.showsPlayLoading {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Image(systemName: playerManager.displaysPlaying ? "pause.fill" : "play.fill")
                                            .font(.title2)
                                    }
                                }
                                .macTouchTarget(horizontal: 9)
                            }
                            .accessibilityLabel(playerManager.showsPlayLoading ? "Loading" : (playerManager.displaysPlaying ? "Pause" : "Play"))
                            .macTooltip(playerManager.showsPlayLoading ? "Loading" : (playerManager.displaysPlaying ? "Pause" : "Play"))
                        }
                        
                        // Skip forward
                        Button {
                            playerManager.seekRelative(seconds: Double(skipForwardSeconds))
                            TipsCenter.shared.record(.skipButtonTapped)
                        } label: {
                            Image(systemName: WatchSkipIntervals.symbolName(for: skipForwardSeconds, direction: .forward))
                                .font(.body)
                                .macTouchTarget(horizontal: 9)
                        }
                        .accessibilityLabel("Skip forward \(skipForwardSeconds) seconds")
                        .macTooltip("Skip forward \(skipForwardSeconds) seconds")

                        // AirPlay / Bluetooth output picker.
                        // The VoiceOver label is set once, on the platform view inside
                        // RoutePickerView ("Audio output"); SwiftUI surfaces
                        // that element, so we do NOT add a second .accessibilityLabel
                        // here (a redundant one produces a phantom second VoiceOver stop).
                        RoutePickerView()
                            .frame(width: 28, height: 28)
                            .macTooltip(RoutePickerView.voiceOverLabel)
                    }
                    .foregroundStyle(.primary)
                    
                    // The optional allowance ring: its own view and its own gate, so this 2 Hz body only places it.
                    UltraGaugeRing(placement: .miniPlayer)

                    // Overflow menu (replaces secondary controls row)
                    overflowMenu
                }

                let layout = Self.controlsLayout(for: dynamicTypeSize)
                layout {
                    metadata.frame(maxWidth: .infinity, alignment: .leading)
                    transport
                }
                .padding(.leading, 12)
                .padding(.trailing, 16)
                .padding(.top, 8)
                .padding(.bottom, (!chapters.isEmpty || hasTranscript) ? 4 : 8)
                
                // Chapters & Transcript quick-access row
                if !chapters.isEmpty || hasTranscript {
                    HStack(spacing: 8) {
                        if !chapters.isEmpty {
                            Button {
                                showChapters = true
                            } label: {
                                Label("Chapters (\(chapters.count))", systemImage: "list.bullet.indent")
                                    .font(.system(size: 10, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .yourPodsGlass(role: .floatingChrome, cornerRadius: 20)
                                    .clipShape(Capsule())
                                    .macTouchTarget(horizontal: 4, vertical: 6)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.primary)
                        }
                        
                        if hasTranscript {
                            Button {
                                showTranscript = true
                            } label: {
                                Label("Transcript", systemImage: "text.quote")
                                    .font(.system(size: 10, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .yourPodsGlass(role: .floatingChrome, cornerRadius: 20)
                                    .clipShape(Capsule())
                                    .macTouchTarget(horizontal: 4, vertical: 6)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.primary)
                        }
                        
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                }
            }
            .frame(maxWidth: 640)
            .yourPodsGlass(role: .floatingChrome, cornerRadius: Self.floatingCornerRadius)
            // The glass draws a rounded background, but nothing was clipping the
            // VStack to it — so the seek bar, a full-width Rectangle at the top
            // of the stack, kept its square corners and overhung the capsule on
            // both sides. Clip the content to the same shape the glass paints.
            .clipShape(RoundedRectangle(cornerRadius: Self.floatingCornerRadius, style: .continuous))
            .padding(.horizontal, Self.floatingInset)
            .padding(.bottom, Self.floatingInset)
            .frame(maxWidth: .infinity)
            #if os(iOS)
            .background(SharePresentationAnchorView(anchor: shareAnchor).allowsHitTesting(false))
            #endif
            // With nothing else focused, the Episode menu acts on what is playing. `currentEpisode`
            // is cached per episode, so this read is free on the 2 Hz body.
            .focusedSceneValue(\.focusedEpisode, currentEpisode)
            .focusedSceneValue(\.ultraStopCommand, ultraStopCommand)
            // Episode detail sheet (mini player tap)
            .sheet(item: $episodeSheetItem) { item in
                EpisodeDetailSheet(episode: item.episode, upNextClip: item.upNextClip)
                    .environment(playerManager)
                    .environment(podcastManager)
                    .environment(downloadManager)
                    .environment(settings)
                    .environment(navigationState)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptTools, transcriptTools)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .environment(\.macUnlockSheetHost, macUnlockHost)
                    .modelContext(modelContext)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showFullPlayer) {
                PlayerView()
                    .environment(playerManager)
                    .environment(settings)
                    .environment(podcastManager)
                    .environment(chapterCoordinator)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptTools, transcriptTools)
                    .environment(\.macUnlockSheetHost, macUnlockHost)
                    // PlayerView now presents Up Next, so its own reads grew by
                    // these three — a macOS window inherits none of them, and
                    // QueueView's OfflineBanner is what pulls NetworkMonitor in.
                    .environment(downloadManager)
                    .environment(navigationState)
                    .environment(networkMonitor)
                    // The Ultra notice banner (an overlay of the root, under this cover) reads the flag to hold its clock. The player sets
                    // and clears it itself: a bar-level reset would fire when the bar's destination is deselected with the player still up.
                    .onAppear { navigationState.isFullPlayerPresented = true }
                    .onDisappear { navigationState.isFullPlayerPresented = false }
            }
            #else
            // The run banner is drawn by the player, in a window of its own on the Mac: it needs the optional key seeded.
            .sheet(isPresented: $showFullPlayer) {
                PlayerView()
                    .environment(playerManager)
                    .environment(settings)
                    .environment(podcastManager)
                    .environment(chapterCoordinator)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptTools, transcriptTools)
                    .environment(\.macUnlockSheetHost, macUnlockHost)
                    .environment(downloadManager)
                    .environment(navigationState)
                    .environment(networkMonitor)
                    // The Ultra notice banner (an overlay of the root, under this cover) reads the flag to hold its clock. The player sets
                    // and clears it itself: a bar-level reset would fire when the bar's destination is deselected with the player still up.
                    .onAppear { navigationState.isFullPlayerPresented = true }
                    .onDisappear { navigationState.isFullPlayerPresented = false }
            }
            #endif
            .sheet(isPresented: $showSpeedPicker) {
                SpeedPickerSheet()
                    .presentationDetents([.medium, .large])
                    .environment(settings)
                    .environment(playerManager)
                    // A macOS sheet inherits nothing: the tip row reads the library, and its Show Settings sheet re-reads these two keys.
                    .environment(podcastManager)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, savedListLibrary)
            }
            .sheet(isPresented: $showSleepTimer) {
                SleepTimerSheet(offersEndOfEpisode: !runOwnsPlayer)
                    .environment(sleepTimer)
                    .environment(settings)
                    .presentationDetents([.medium, .large])
                    .presentationBackground(.regularMaterial)
            }
            .sheet(isPresented: $showChapters) {
                ChapterListSheet(
                    chapters: chapters,
                    currentPosition: playerManager.currentPosition,
                    sourceSwitch: chapterCoordinator.sourceSwitch(for: playerManager.audioManager.currentItem),
                    ultraCaveat: chapterCoordinator.source == .ultra
                        ? UltraCaveatView(times: true, approximate: UltraTimelineShift.isShifted(
                            loadedDuration: playerManager.currentDuration,
                            measuredDurationSec: chapterCoordinator.ultraChoice?.measuredDurationSec, loadedMatches: true))
                        : nil,
                    ultraRating: chapterCoordinator.source == .ultra
                        ? chapterCoordinator.ultraRatingTarget.map { UltraRatingRow(target: $0, shownLanguage: nil) }
                        : nil
                ) { chapter in
                    playerManager.seek(to: chapter.startTime)
                    showChapters = false
                }
                // macOS sheets are separate windows and inherit no @Observable
                // environment — see AppEnvironmentModifier.swift.
                .environment(playerManager)
                .environment(podcastManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                .environment(\.ultraVotes, chapterCoordinator.ultraVoteBook)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
            }
            .sheet(isPresented: $showTranscript) {
                TranscriptListSheet(
                    transcript: nil,
                    episode: transcriptEpisode,
                    episodeTitle: transcriptEpisode?.episodeTitle ?? "",
                    podcastTitle: transcriptEpisode?.podcastTitle ?? "",
                    currentEpisode: { transcriptEpisode },
                    currentPosition: playerManager.currentPosition,
                    onSeek: { request, item in
                        guard let request, isCurrentTranscriptRequest(request) else { return }
                        playerManager.seek(to: item.start)
                        showTranscript = false
                    },
                    onDownload: { request in Task { await downloadTranscriptEpisode(replacing: false, request: request) } },
                    onDownloadAgain: { request in Task { await downloadTranscriptEpisode(replacing: true, request: request) } }
                )
                .environment(playerManager)
                .environment(podcastManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                .environment(\.transcriptPresentation, transcriptPresentation)
                .environment(\.transcriptTools, transcriptTools)
                .environment(\.macUnlockSheetHost, macUnlockHost)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
            }
            // The export of the episode the controls name: the one playing, so its chapters are the player's (not a run part's).
            .sheet(item: $exportSheetItem) { item in
                EpisodeExportSheet(episode: item.episode, playingChapters: runOwnsPlayer ? nil : chapters)
                    // macOS sheets are separate windows and inherit neither @Observable environments nor custom
                    // keys — see AppEnvironmentModifier.swift.
                    .environment(settings)
                    .environment(podcastManager)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, savedListLibrary)
                    .environment(\.transcriptPresentation, transcriptPresentation)
                    .environment(\.transcriptTools, transcriptTools)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    #endif
            }
            .sheet(isPresented: $showAddNote) {
                if let episode = playerEpisode {
                    // The editor opens the note's episode page, which reads both Ultra keys: seeded at the end of the chain (a Mac
                    // sheet window inherits neither). While a run owns the player the note is the run's source episode's.
                    AddEditNoteSheet(
                        episodeUrl: episode.audioUrl,
                        podcastUrl: episode.podcastUrl,
                        episodeGuid: episode.guid,
                        timestampSec: playerManager.currentPosition,
                        podcastTitle: episode.podcastTitle,
                        episodeTitle: episode.title,
                        artUrl: episode.artworkUrl,
                        durationSec: playerManager.currentDuration > 0 ? playerManager.currentDuration : nil,
                        transcriptUrl: episode.transcriptUrl
                    )
                    .environment(podcastManager)
                    .environment(playerManager)
                    .environment(downloadManager)
                    .environment(settings)
                    .environment(navigationState)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    #endif
                }
            }
            .task(id: transcriptDescriptorTaskKey) {
                await resolveTranscriptDescriptor()
            }
            .onChange(of: podcastManager.isRefreshing) { wasRefreshing, isRefreshing in
                if wasRefreshing && !isRefreshing { transcriptMetadataRefreshRevision &+= 1 }
            }
        }
    }
    
    // MARK: - Overflow Menu
    
    private var overflowMenu: some View {
        Menu {
            // Speed
            Button {
                showSpeedPicker = true
            } label: {
                Label(String(localized: "player.speedMenuItem",
                             defaultValue: "Speed: \(DurationFormatting.speed(Double(playerManager.audioManager.playbackRate)))",
                             comment: "Menu item opening the playback-speed picker. The argument is the current rate, e.g. '1.5×'."),
                      systemImage: "gauge.with.needle")
            }
            
            // Trim Silence — transient, like speed: applies to the episode
            // playing now. The persistent choice lives in the podcast's
            // Listening Profile and in Settings.
            Button {
                playerManager.audioManager.skipSilenceEnabled.toggle()
                TipsCenter.shared.record(.soundOptionToggled)
            } label: {
                if playerManager.audioManager.skipSilenceEnabled {
                    Label("Trim Silence: On", systemImage: "waveform.path")
                } else {
                    Label("Trim Silence: Off", systemImage: "waveform.path")
                }
            }

            // Volume Boost — same transient model.
            Button {
                playerManager.audioManager.volumeBoostEnabled.toggle()
                TipsCenter.shared.record(.soundOptionToggled)
            } label: {
                if playerManager.audioManager.volumeBoostEnabled {
                    Label("Volume Boost: On", systemImage: "speaker.wave.3")
                } else {
                    Label("Volume Boost: Off", systemImage: "speaker.wave.3")
                }
            }
            
            // Sleep Timer
            Button {
                showSleepTimer = true
            } label: {
                if sleepTimer.stopAfterCurrentEpisode {
                    Label("Sleep: DriftOff Mode", systemImage: "moon.zzz.fill")
                } else if sleepTimer.isActive {
                    Label("Sleep: \(sleepTimer.formattedRemaining)", systemImage: "moon.zzz.fill")
                } else {
                    Label("Sleep Timer", systemImage: "moon.zzz")
                }
            }
            
            Divider()
            
            // Chapters (if available)
            if !chapters.isEmpty {
                Button {
                    showChapters = true
                } label: {
                    Label("Chapters (\(chapters.count))", systemImage: "list.bullet.indent")
                }
            }
            
            // Episode Details
            if let ep = currentEpisode {
                Button {
                    episodeSheetItem = EpisodeSheetItem(episode: ep, upNextClip: currentUpNextClipRow())
                } label: {
                    Label("Episode Details", systemImage: "info.circle")
                }
            }

            // Add Note
            Button {
                showAddNote = true
            } label: {
                Label("Add Note", systemImage: "note.text.badge.plus")
            }
            
            // Mark as Played
            Button(role: .destructive) {
                playerManager.markCurrentEpisodeAsPlayed()
            } label: {
                Label("Mark as Played", systemImage: "checkmark.circle")
            }
            
            // Hide/Unhide
            if let ep = currentEpisode {
                Button {
                    podcastManager.toggleHidden(episode: ep)
                } label: {
                    Label(
                        podcastManager.episodeActionSync.isHidden(guid: ep.guid) ? "Unhide" : "Hide",
                        systemImage: podcastManager.episodeActionSync.isHidden(guid: ep.guid) ? "eye" : "eye.slash"
                    )
                }
            }
            
            Divider()
            
            // Share sub-menu: the episode the controls name (the run's source while a run owns the player), never a part.
            if let episode = playerEpisode {
                Menu {
                    Button {
                        Task { @MainActor in
                            let outcome = await ShareLinkBuilder.shared.makeItems(for: ShareRequest(
                                kind: .episode, podcastUrl: episode.podcastUrl,
                                episodeUrl: episode.audioUrl, episodeGuid: episode.guid, startSec: nil,
                                episodeTitle: episode.title, podcastTitle: episode.podcastTitle,
                                episodeLink: currentEpisode?.link))
                            #if os(iOS)
                            SharePresenter.present(outcome, from: shareAnchor)
                            #else
                            SharePresenter.present(outcome)
                            #endif
                        }
                    } label: { Label("Share Episode", systemImage: "waveform") }

                    Button {
                        Task { @MainActor in
                            let outcome = await ShareLinkBuilder.shared.makeItems(for: ShareRequest(
                                kind: .podcast, podcastUrl: episode.podcastUrl,
                                episodeUrl: nil, episodeGuid: nil, startSec: nil,
                                episodeTitle: nil, podcastTitle: episode.podcastTitle,
                                episodeLink: currentEpisode?.podcast?.website))
                            #if os(iOS)
                            SharePresenter.present(outcome, from: shareAnchor)
                            #else
                            SharePresenter.present(outcome)
                            #endif
                        }
                    } label: { Label("Share Podcast", systemImage: "antenna.radiowaves.left.and.right") }

                    // While a run owns the player the position is a part's file time, so the item shares the run's clip
                    // instead (a link, or the episode at the clip's first part).
                    if ultraSharingEnabled, runOwnsPlayer, let run = ultraRun?.run, let runSource = ultraRun?.source {
                        let first = run.parts.first?.startSec ?? 0
                        let last = run.parts.last?.endSec ?? first
                        Button {
                            #if os(iOS)
                            ClipSharePresenter.share(run: run, source: runSource, episodeLink: currentEpisode?.link, from: shareAnchor)
                            #else
                            ClipSharePresenter.share(run: run, source: runSource, episodeLink: currentEpisode?.link)
                            #endif
                        } label: {
                            Label(ClipShareCopy.menuTitle(range: QueueClipText.range(startSec: first, endSec: last)),
                                  systemImage: "scissors")
                        }
                    } else {
                        Button {
                            Task { @MainActor in
                                let outcome = await ShareLinkBuilder.shared.makeItems(for: ShareRequest(
                                    kind: .episode, podcastUrl: episode.podcastUrl,
                                    episodeUrl: episode.audioUrl, episodeGuid: episode.guid,
                                    startSec: Int(playerManager.currentPosition),
                                    episodeTitle: episode.title, podcastTitle: episode.podcastTitle,
                                    episodeLink: currentEpisode?.link))
                                #if os(iOS)
                                SharePresenter.present(outcome, from: shareAnchor)
                                #else
                                SharePresenter.present(outcome)
                                #endif
                            }
                        } label: { Label("Share Position", systemImage: "clock") }
                    }

                    // The export reads the stored episode, not the player's queue item, so it needs `currentEpisode`.
                    if let current = currentEpisode {
                        Divider()

                        Button {
                            exportSheetItem = EpisodeSheetItem(episode: current)
                        } label: { Label(EpisodeExportCopy.shareMenuTitle, systemImage: "doc.text") }
                    }
                } label: {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.bold())
                .foregroundStyle(.primary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More Actions")
        .macTooltip("More Actions")
    }
    
    /// Whether the current episode has a transcript available.
    private var hasTranscript: Bool {
        // Hidden while a run owns the player: the transcript would be keyed to a part, not to the episode.
        !runOwnsPlayer && TranscriptButtonGate.isShown(descriptor: transcriptEpisode, presentation: transcriptPresentation)
    }
    
    private var transcriptDescriptorTaskKey: String {
        guard let item = playerManager.audioManager.currentItem else { return "none" }
        return "\(item.podcastUrl)|\(item.id)|\(item.audioUrl)|\(item.transcriptUrl ?? "")|\(item.transcriptType ?? "")|\(transcriptMetadataRefreshRevision)"
    }

    @MainActor
    private func resolveTranscriptDescriptor() async {
        guard let item = playerManager.audioManager.currentItem,
              let snapshot = TranscriptEpisodeDescriptor(queueItem: item) else {
            transcriptDescriptorPresentation.invalidate()
            return
        }
        let request = TranscriptPresentationRequest(snapshot)
        let resolver = transcriptPresentation?.episodeResolver
        await transcriptDescriptorPresentation.resolve(for: request) {
            if let resolver, let live = try? await resolver.descriptor(for: snapshot.id) { return live }
            return snapshot
        }
    }

    private func isCurrentTranscriptRequest(_ request: TranscriptPresentationRequest) -> Bool {
        guard let lifetimeRequest = transcriptPresentationRequest,
              let descriptor = transcriptDescriptorPresentation.descriptor(for: lifetimeRequest),
              lifetimeRequest.hasSamePlaybackSource(as: request) else { return false }
        return transcriptDescriptorPresentation.permitsAction(for: request, descriptor: descriptor)
    }

    private func downloadTranscriptEpisode(replacing: Bool, request: TranscriptPresentationRequest?) async {
        guard let request, isCurrentTranscriptRequest(request),
              let lifetimeRequest = transcriptPresentationRequest,
              let descriptor = transcriptDescriptorPresentation.descriptor(for: lifetimeRequest),
              let item = playerManager.audioManager.currentItem,
              request.episodeID.feedURL == item.podcastUrl, request.episodeID.guid == item.id,
              request.audioURL == item.audioUrl,
              let resolver = transcriptPresentation?.episodeResolver else { return }
        let identity = PlaybackEpisodeIdentity(feedURL: descriptor.id.feedURL, guid: descriptor.id.guid)
        guard let context = try? await resolver.transcriptDownloadContext(for: identity),
              isCurrentTranscriptRequest(request),
              TranscriptPresentationRequest(descriptor) == request,
              context.episodeID == descriptor.id, context.audioURL == request.audioURL,
              let currentItem = playerManager.audioManager.currentItem,
              currentItem.podcastUrl == request.episodeID.feedURL,
              currentItem.id == request.episodeID.guid,
              currentItem.audioUrl == request.audioURL else { return }
        let audioURL = context.audioURL
        let privacyMode = context.privacyModeOverride ?? settings.p3Enabled
        let headers = downloadManager.authHeaderResolver(descriptor.id.feedURL).map { ["Authorization": $0] }
        let downloadRequest = DownloadRequest(guid: descriptor.id.guid, audioUrl: audioURL, authHeaders: headers,
            privacyMode: privacyMode, podcastUrl: descriptor.id.feedURL, record: DownloadRecord(queueItem: currentItem))
        if replacing {
            downloadManager.redownload(downloadRequest)
        } else {
            requestDownload(downloadRequest, using: downloadManager)
        }
    }
}

// MARK: - Speed Picker (Mini Player version)

private struct SpeedPickerSheet: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// One ladder, shared with CarPlay's rate stepper and the full player grid.
    let speeds: [Double] = AudioManager.availableRates.map(Double.init)

    /// The rate actually playing. The grid must highlight the *effective* rate,
    /// never `settings.playbackSpeed` — that value is only the DEFAULT for shows
    /// with no speed of their own, and the grid applies to the playing episode only;
    /// the show's own speed is set in Podcast Settings.
    /// Reading the default here is how this ships looking broken: the grid would
    /// highlight a cell you are not playing at whenever a show overrides it, or
    /// whenever the transient player nudge is in effect.
    private var effectiveRate: Double { Double(playerManager.audioManager.playbackRate) }
    
    var body: some View {
        ScrollView {
            VStack {
                Text("Playback Speed")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.top)

                let columns = [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 140 : 72), spacing: 12)]
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(speeds, id: \.self) { speed in
                        let isSelected = abs(effectiveRate - speed) < 0.001
                        Button {
                            playerManager.setPlaybackRate(Float(speed))
                            TipsCenter.shared.record(.speedPicked)
                        } label: {
                            Text(DurationFormatting.speed(speed))
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(isSelected ? Color.accentColor : Color.gray.opacity(0.2))
                                .foregroundColor(isSelected ? .white : .primary)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        // Fill and text colour are the only "selected" cue here, and
                        // VoiceOver sees neither — same fix as the Library filter chips.
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding()

                // Tip 2 (this speed is for this episode): a row under the speeds, so none of them moves when it appears; empty
                // while no tip shows. Stores only the show's URL.
                SpeedForEpisodeTipRow(podcastUrl: playerManager.audioManager.loadedPodcastUrl)
                    .padding(.horizontal)

                #if os(macOS)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .padding(.bottom)
                #endif
            }

        }
    }
}

/// Whether a gesture on the mini player's progress band commits a seek, and to what time. The band is 44 pt tall on iOS and
/// covers both time labels, so on iOS only a deliberate, mostly sideways drag seeks: a tap, or a swipe that is mostly up or down,
/// commits nothing. On the Mac a click on the bar seeks, as it always has.
enum MiniPlayerSeekGesture {
    /// Whether this platform needs a drag before a release seeks: iOS yes, the Mac no.
    #if os(iOS)
    static let requiresScrub = true
    #else
    static let requiresScrub = false
    #endif

    /// The drag gesture's own threshold: on iOS the system's drag distance (SwiftUI's `DragGesture` default), so a tap never
    /// starts a seek and never reaches the gesture. On the Mac a click starts one, as before.
    static var minimumDistance: CGFloat { requiresScrub ? scrubDistance : 0 }

    /// How far sideways a drag moves before it is a scrub: the system's drag distance.
    static let scrubDistance: CGFloat = 10

    /// Whether a movement this far is a scrub: past the threshold, and more sideways than up or down.
    static func isScrub(_ translation: CGSize, requiresScrub: Bool = requiresScrub) -> Bool {
        guard requiresScrub else { return true }
        return abs(translation.width) >= scrubDistance && abs(translation.width) > abs(translation.height)
    }

    /// One step of the preview a drag shows: the fraction of the bar under the finger once the drag is a scrub, nil before that
    /// and whenever the length is unknown. It latches: given a `previous` preview it stays, even if the finger comes back to its
    /// start or turns up and down, so a release commits exactly what was showing. A tap or a vertical swipe never shows one.
    /// - Parameter previous: the preview this same drag showed before, nil if none.
    static func nextPreview(previous: Double?, translation: CGSize, locationX: CGFloat, width: CGFloat, duration: TimeInterval,
                            rightToLeft: Bool, requiresScrub: Bool = requiresScrub) -> Double? {
        guard duration.isFinite, duration > 0,
              previous != nil || isScrub(translation, requiresScrub: requiresScrub) else { return nil }
        return fraction(atX: locationX, width: width, rightToLeft: rightToLeft)
    }

    /// The fraction of the bar at `x`, clamped, mirrored right to left.
    static func fraction(atX x: CGFloat, width: CGFloat, rightToLeft: Bool) -> Double {
        guard width > 0 else { return 0 }
        let fraction = min(1, max(0, x / width))
        return rightToLeft ? 1 - fraction : fraction
    }

    /// The time a release commits, or nil for none.
    /// - Parameter scrubbing: whether this gesture already became a scrub while it moved (the preview is showing).
    static func seekTarget(scrubbing: Bool, translation: CGSize, locationX: CGFloat, width: CGFloat,
                           duration: TimeInterval, rightToLeft: Bool, requiresScrub: Bool = requiresScrub) -> TimeInterval? {
        guard duration.isFinite, duration > 0,
              scrubbing || isScrub(translation, requiresScrub: requiresScrub) else { return nil }
        return fraction(atX: locationX, width: width, rightToLeft: rightToLeft) * duration
    }
}
