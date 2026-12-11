import SwiftUI

/// Full-screen Now Playing view with artwork, progress, and controls.
/// Port of player_screen.dart.
struct PlayerView: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings
    @Environment(ChapterCoordinator.self) private var chapterCoordinator
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.macUnlockSheetHost) private var macUnlockHost
    // The run banner and the joined time line read the run through the optional key. The store's key is held only to pass on
    // with the run's, to the sheets below: a macOS sheet is a separate window that inherits no environment, so Up Next and the note
    // editor, which open episode pages with Ultra results, would read nil. Nothing here consults the store.
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.ultraRun) private var ultraRun
    /// The saved lists, by the optional key: nil (a Mac sheet window nobody seeded) draws no Add to Playlist item in the Share menu.
    @Environment(\.savedListLibrary) private var savedListLibrary
    // Read solely to re-inject into the Up Next sheet: a macOS sheet is a
    // separate window and inherits no @Observable environment, so QueueView
    // would trap reading a manager this view never held. Pinned by
    // MacSheetEnvironmentSweepTests.
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    @Environment(NavigationState.self) private var navigationState
    // QueueView draws an `OfflineBanner`, which reads NetworkMonitor — the
    // transitive read that makes this one easy to miss, since nothing in
    // QueueView's own body mentions it.
    @Environment(NetworkMonitor.self) private var networkMonitor
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var scrubber = SeekScrubber()
    @State private var showSpeedPicker = false
    @State private var showQueue = false
    @State private var showChapters = false
    @State private var showTranscript = false
    @State private var transcriptDescriptorPresentation = TranscriptDescriptorPresentationState()
    @State private var transcriptMetadataRefreshRevision = 0
    @State private var showAddNote = false
    /// Set to present the Markdown export sheet from the Share menu.
    @State private var exportSheetItem: EpisodeSheetItem?
    /// Set to present the Add to Playlist sheet from the Share menu.
    @State private var savedListSheetItem: SavedListSheetItem?
    /// Backs `currentEpisode`: resolves once per episode change instead of on every 2 Hz body re-evaluation.
    @State private var episodeCache = CurrentEpisodeResolutionCache()
    #if os(iOS)
    @State private var shareAnchor = SharePresentationAnchor()
    #endif
    
    var item: QueueItem? { playerManager.audioManager.currentItem }

    private var transcriptPresentationRequest: TranscriptPresentationRequest? {
        guard let item, let descriptor = TranscriptEpisodeDescriptor(queueItem: item) else { return nil }
        return TranscriptPresentationRequest(descriptor)
    }

    private var transcriptEpisode: TranscriptEpisodeDescriptor? {
        guard let request = transcriptPresentationRequest else { return nil }
        return transcriptDescriptorPresentation.descriptor(for: request)
    }
    
    /// Whether a run owns the player now: it is on and the engine's current item is one of its parts. The one gate: the run's
    /// surfaces, the hidden Transcript and the episode the controls name all follow it.
    private var runOwnsPlayer: Bool {
        guard let ultraRun, let item else { return false }
        return UltraResultsLayout.ownsPlayer(status: ultraRun.status, itemIsRunPart: item.isUltraRunPart)
    }

    /// The Controls menu's Stop Moment / Stop Topic: nil unless a run owns the player now, so the item is dimmed when there is nothing to stop.
    private var ultraStopCommand: UltraStopCommand? {
        guard let ultraRun, runOwnsPlayer, let run = ultraRun.run else { return nil }
        return UltraStopCommand(kind: run.kind) { ultraRun.stop() }
    }

    /// The episode Add Note acts on: the run's source while a run owns the player, else the current item (see the layout's helper).
    private var playerEpisode: UltraResultsLayout.PlayerEpisode? {
        item.map { UltraResultsLayout.playerEpisode(for: $0, runSource: ultraRun?.source, ownsPlayer: runOwnsPlayer) }
    }

    /// The stored episode the controls name, read from `episodeCache`: resolved at most once per guid change, never per 2 Hz
    /// position tick. The Share menu's links and its export read it.
    private var currentEpisode: Episode? {
        episodeCache.episode(forGuid: playerEpisode?.guid) {
            resolveCurrentEpisode()
        }
    }

    /// Resolves the stored episode for `playerEpisode.guid` (the run's source while a run owns the player: a part's id names no
    /// episode). The same lookup as the mini player's: one batched fetch, re-checked against the subscriptions, falling back to the
    /// engine's queue entry for an episode queued without subscribing. Only called from `currentEpisode`'s cache, so at most once per
    /// episode change.
    private func resolveCurrentEpisode() -> Episode? {
        guard let guid = playerEpisode?.guid else { return nil }
        return EpisodeDetailSheetHelper.resolveSubscribedEpisode(
            guid: guid,
            candidateEpisodes: podcastManager.episodes(withGuids: [guid]),
            subscriptions: podcastManager.subscriptions,
            fallbackQueueItem: item
        )
    }

    /// What a run that owns the player shows, as values: the run, where the joined time line stands, and the player to seek and stop.
    private struct RunSurface {
        let player: UltraRunPlayer
        let run: UltraRun
        let elapsed: TimeInterval
        let total: TimeInterval
    }

    /// The run that owns the player now, or nil when the player is the episode's own. Needs a live run AND the engine's current item
    /// being one of its parts (`runOwnsPlayer`); the position is the one this view already observes, so a player with no run reads
    /// nothing more.
    private func runSurface() -> RunSurface? {
        guard let ultraRun, runOwnsPlayer,
              let run = ultraRun.run,
              let progress = ultraRun.joinedProgress(filePosition: playerManager.currentPosition) else { return nil }
        return RunSurface(player: ultraRun, run: run, elapsed: progress.elapsed, total: progress.total)
    }

    /// The banner above the joined time line. During the jump the jump line stands in place of the time line: the
    /// time line keeps its room, hidden and out of the keyboard and VoiceOver, so the controls below do not move under a thumb.
    /// The run player speaks the note itself; this view posts nothing.
    @ViewBuilder
    private func runProgress(_ surface: RunSurface) -> some View {
        let run = surface.run
        let line = UltraResultsLayout.jumpLine(status: surface.player.status, showsJumpNote: surface.player.showsJumpNote,
                                               runClipId: run.clipId, ownClipIds: [run.clipId])
        VStack(spacing: 8) {
            UltraRunBanner(kind: run.kind, title: run.title, partText: surface.player.partText,
                           onStop: { surface.player.stop() })
            UltraRunTimeline(elapsed: surface.elapsed, total: surface.total, ticks: run.jumpTicks, kind: run.kind,
                             onSeek: { surface.player.seek(toJoined: $0) })
                .opacity(line == nil ? 1 : 0)
                .disabled(line != nil)
                .accessibilityHidden(line != nil)
                .overlay { UltraJumpNoteLine(line: line, alignment: .center) }
            // Under an Up Next clip the strip shows where the clip sits in the whole episode; the model is nil for a screen run and with no
            // known length. During a jump its playhead holds, as on the web.
            if let strip = UltraEpisodeMap.strip(origin: surface.player.origin, run: run, source: surface.player.source,
                                                 partIndex: surface.player.partIndex, isJumping: surface.player.isJumping,
                                                 loadedDuration: playerManager.currentDuration, filePosition: playerManager.currentPosition) {
                UltraEpisodeStrip(model: strip)
            }
            // The topic's or moment's times are Ultra's, measured on its copy of the episode: when the loaded file runs a different length
            // the times are approximate. A run owns the player here, so the loaded copy is this episode. Values already in hand: no store.
            if UltraTimelineShift.isShifted(loadedDuration: playerManager.currentDuration,
                                            measuredDurationSec: surface.player.source?.measuredDurationSec, loadedMatches: true) {
                Text(UltraResultsCopy.caveatApproximate)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let item {
                    playerContent(for: item)
                } else {
                    ContentUnavailableView(
                        "Nothing Playing",
                        systemImage: "play.circle",
                        description: Text("Select an episode to start listening.")
                    )
                }
            }
            #if os(iOS)
            .background(SharePresentationAnchorView(anchor: shareAnchor).allowsHitTesting(false))
            #endif
            // The full player is a sheet window on the Mac and inherits no focused scene value from the root: it publishes the gate too.
            .focusedSceneValue(\.ultraMenuEnabled, ultraStore?.isEnabled == true)
            .focusedSceneValue(\.ultraStopCommand, ultraStopCommand)
            .focusedSceneValue(\.focusedEpisode, currentEpisode)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Label(LocalizedStringResource("a11y.player.close", defaultValue: "Close Player"),
                              systemImage: "chevron.down")
                    }
                    .accessibilityLabel(String(localized: "a11y.player.close",
                                               defaultValue: "Close Player",
                                               comment: "VoiceOver name for the chevron that dismisses the full-screen player and returns to the app behind it."))
                    .macTooltip(String(localized: "a11y.player.close", defaultValue: "Close Player"))
                }
                ToolbarItem(placement: .primaryAction) {
                    shareMenu
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showQueue = true } label: {
                        Label(LocalizedStringResource("player.queue.open", defaultValue: "Up Next"),
                              systemImage: "list.bullet")
                    }
                    .accessibilityLabel(String(localized: "player.queue.open",
                                               defaultValue: "Up Next",
                                               comment: "VoiceOver name for the button on the full-screen player that opens the playback queue — the list of episodes that play after this one. Matches the 'Up Next' tab name; use the same wording as that tab."))
                    .macTooltip(String(localized: "player.queue.open", defaultValue: "Up Next"))
                }
            }
            .sheet(isPresented: $showQueue) {
                // The Ultra keys at the end of the chain: Up Next opens episode pages, whose results read them.
                //
                // QueueView owns its own NavigationStack (see
                // TabDestination.needsNavigationStack), so it is presented bare.
                // macOS sheets are separate windows and inherit no @Observable
                // environment — see AppEnvironmentModifier.swift.
                QueueView()
                    // The full player covers ContentView and this sheet covers the player, so ContentView's question
                    // would open two layers behind a Download tapped on a queue row. Before the `.environment(…)` chain.
                    .downloadNetworkPrompt()
                    .environment(playerManager)
                    .environment(podcastManager)
                    .environment(settings)
                    .environment(downloadManager)
                    .environment(navigationState)
                    .environment(networkMonitor)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.ultraRun, ultraRun)
                    .environment(\.savedListLibrary, savedListLibrary)
            }
            .sheet(isPresented: $showSpeedPicker) {
                SpeedPickerView()
                    .presentationDetents([.medium, .large])
                    .environment(settings)
                    .environment(playerManager)
                    // A macOS sheet inherits nothing: the tip row reads the library, and its Show Settings sheet re-reads these two keys.
                    .environment(podcastManager)
                    .environment(\.ultraStore, ultraStore)
                    .environment(\.savedListLibrary, savedListLibrary)
            }
            .sheet(isPresented: $showChapters) {
                ChapterListSheet(
                    chapters: chapterCoordinator.visibleChapters,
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
                }
                // macOS sheets are separate windows and inherit no @Observable
                // environment — see AppEnvironmentModifier.swift.
                .environment(playerManager)
                .environment(podcastManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                .environment(\.ultraVotes, chapterCoordinator.ultraVoteBook)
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
            }
            // The export of the episode the controls name: the one playing, so its chapters are the player's (not a run part's).
            .sheet(item: $exportSheetItem) { item in
                EpisodeExportSheet(episode: item.episode, playingChapters: runOwnsPlayer ? nil : chapterCoordinator.visibleChapters)
                    // macOS sheets are separate windows and inherit neither @Observable environments nor custom
                    // keys: see AppEnvironmentModifier.swift.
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
            // The row the player is playing, as a playlist item. macOS sheets inherit no custom key: see AppEnvironmentModifier.swift.
            .sheet(item: $savedListSheetItem) { item in
                AddToSavedListSheet(draft: item.draft)
                    .environment(\.savedListLibrary, savedListLibrary)
            }
            .sheet(isPresented: $showAddNote) {
                if let episode = playerEpisode {
                    // The editor opens the note's episode page, which reads both Ultra keys: seeded at the end of the chain. While a
                    // run owns the player the note is the run's source episode's (`playerEpisode`), never a part's.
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
                    .presentationDetents([.medium, .large])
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

    /// The web full player's Share menu: Share Episode, Share Podcast, Share Position, then Export as Markdown…. Every share names the
    /// episode the controls name (`playerEpisode`: the run's source while a run owns the player), never a run part. Share Position
    /// is the file position, which is episode time during a part. No clip swap here, as on the web full player.
    @ViewBuilder
    private var shareMenu: some View {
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

                // Enhanced share, directly after Share Episode, as on the web. The item decides whether it shows: the
                // player only hands it Share Episode's request, and asks the store nothing.
                let enhanced = ShareRequest(kind: .episode, podcastUrl: episode.podcastUrl, episodeUrl: episode.audioUrl,
                                            episodeGuid: episode.guid, startSec: nil, episodeTitle: episode.title,
                                            podcastTitle: episode.podcastTitle, episodeLink: currentEpisode?.link)
                #if os(iOS)
                EnhancedShareMenuItem(request: enhanced, anchor: shareAnchor)
                #else
                EnhancedShareMenuItem(request: enhanced)
                #endif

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

                // The export reads the stored episode, so it needs `currentEpisode`.
                if let current = currentEpisode {
                    Divider()

                    Button {
                        exportSheetItem = EpisodeSheetItem(episode: current)
                    } label: { Label(EpisodeExportCopy.shareMenuTitle, systemImage: "doc.text") }
                }

                // What the player is playing: the run's moment or topic while a run owns the player, else the current episode. No clip
                // while this device cannot queue clips (the clip menu's own guard), as for a showcase podcast's run played without Ultra
                // (read-only).
                if savedListLibrary != nil,
                   let draft = SavedListItemDraft.playing(item, run: ultraRun?.run, source: ultraRun?.source, runOwnsPlayer: runOwnsPlayer,
                                                          clipReadOnly: !playerManager.canQueueClips) {
                    Divider()

                    Button {
                        savedListSheetItem = SavedListSheetItem(draft: draft)
                    } label: { Label("Add to Playlist…", systemImage: "text.badge.plus") }
                }
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .accessibilityLabel("Share")
            .macTooltip("Share")
            .enhancedShareFeedLogin(podcastUrl: episode.podcastUrl)
        }
    }

    @ViewBuilder
    private func playerContent(for item: QueueItem) -> some View {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            // The system resolves the fold division. Both axes keep the complete controls eligible for a split.
            ArrangementView {
                PlayerArtworkSection(currentChapter: chapterCoordinator.currentChapter, artworkURL: item.displayArtworkUrl)
            } secondary: {
                ScrollView {
                    playerControls(for: item)
                }
            }
            .arrangementViewStyle(.split.axes([.horizontal, .vertical]))
        } else {
            fallbackPlayer(for: item)
        }
        #else
        fallbackPlayer(for: item)
        #endif
    }

    private func fallbackPlayer(for item: QueueItem) -> some View {
        // Measured inside NavigationStack, after system safe areas; never display or window bounds.
        GeometryReader { proxy in
            if PlayerLayout.preferredAxis(for: proxy.size, isAccessibilitySize: dynamicTypeSize.isAccessibilitySize) == .horizontal {
                HStack(spacing: 0) {
                    PlayerArtworkSection(currentChapter: chapterCoordinator.currentChapter, artworkURL: item.displayArtworkUrl)
                        .frame(maxWidth: .infinity)
                    ScrollView {
                        playerControls(for: item)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        // A scroll container offers unbounded height. Bound the pane before its geometry reader measures it.
                        PlayerArtworkSection(currentChapter: chapterCoordinator.currentChapter, artworkURL: item.displayArtworkUrl)
                            .frame(height: min(proxy.size.height, 332))
                        playerControls(for: item)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    /// Whether this window has room for the episode's notes under the controls (`PlayerLayout.hasRoomForNotes`).
    private var hasRoomForNotes: Bool {
        #if os(iOS)
        PlayerLayout.hasRoomForNotes(horizontalSizeClass: horizontalSizeClass)
        #else
        true
        #endif
    }

    private func playerControls(for item: QueueItem) -> some View {
        // The loaded show's distances, else the globals: one read per body pass for action, glyph and label.
        let skipBackwardSeconds = playerManager.audioManager.skipIntervals.backward
        let skipForwardSeconds = playerManager.audioManager.skipIntervals.forward
        // What Previous and Next do in a run: one read per body pass (it runs on every position tick), shared by both buttons.
        let runControls = runOwnsPlayer ? ultraRun?.controls : nil
        return VStack(spacing: 16) {
            // Title & Podcast
            VStack(spacing: 8) {
                Text(item.title)
                    .font(.title3.bold())
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)

                HStack(spacing: 6) {
                    Text(UltraResultsLayout.playerSubtitle(
                        for: item, runSource: ultraRun?.source, origin: ultraRun?.origin ?? .screen, ownsPlayer: runOwnsPlayer))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if item.privacyMode {
                        Image(systemName: "shield.checkered")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .accessibilityLabel("P3 Privacy Preserving Playback is active")
                    }
                }
            }
            .padding(.horizontal)

            // Progress: the run's joined time line while a moment or topic owns the player, the
            // episode's file scrubber otherwise.
            if let surface = runSurface() {
                runProgress(surface)
            } else {
                VStack(spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { scrubber.displayed(current: playerManager.currentPosition) },
                            set: { newValue in
                                if case .seek(let target) = scrubber.valueChanged(newValue) {
                                    playerManager.seek(to: target)
                                }
                            }
                        ),
                        in: 0...max(playerManager.currentDuration, 1),
                        onEditingChanged: { editing in
                            if case .seek(let target) = scrubber.editingChanged(editing, current: playerManager.currentPosition) {
                                playerManager.seek(to: target)
                            }
                        }
                    )
                    .tint(.accentColor)
                    .accessibilityLabel("Seek position")
                    .accessibilityValue(EpisodeAccessibility.progressValue(
                        position: Int(scrubber.displayed(current: playerManager.currentPosition)),
                        duration: Int(playerManager.currentDuration)
                    ))

                    HStack {
                        Text(formatTime(scrubber.displayed(current: playerManager.currentPosition)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        Text(DurationFormatting.remainingTimestamp(max(0, playerManager.currentDuration - scrubber.displayed(current: playerManager.currentPosition))))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 24)
            }

            // Clip affordance — empty unless a shared clip is
            // armed or has just ended on this episode.
            ClipPlaybackBanner(
                state: ClipPlaybackBanner.visibleState(playerManager.audioManager.clipState, for: item),
                onReplay: { playerManager.replayClip() },
                onPlayFullEpisode: { playerManager.playFullEpisode() }
            )
            .padding(.horizontal, 24)
            .padding(.top, 4)

            // Playback error banner
            PlaybackErrorBanner(errorMessage: playerManager.errorMessage) {
                if let item = playerManager.audioManager.currentItem {
                    Task {
                        await playerManager.audioManager.playEpisode(
                            item,
                            initialPosition: playerManager.currentPosition > 0 ? playerManager.currentPosition : nil
                        )
                    }
                }
            }

            // Controls
            PlayerFittingRow {
                Button { playerManager.skipToPrevious() } label: {
                    Image(systemName: "backward.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(UltraResultsCopy.previousControlLabel(runControls?.kind))
                .macTooltip(UltraResultsCopy.previousControlLabel(runControls?.kind))

                Button {
                    playerManager.seekRelative(seconds: -Double(skipBackwardSeconds))
                    TipsCenter.shared.record(.skipButtonTapped)
                } label: {
                    Image(systemName: WatchSkipIntervals.symbolName(for: skipBackwardSeconds, direction: .backward))
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Skip back \(skipBackwardSeconds) seconds")
                .macTooltip("Skip back \(skipBackwardSeconds) seconds")

                // Play/Pause (or Retry on error)
                if let errorMsg = playerManager.errorMessage, !errorMsg.isEmpty {
                    Button {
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
                            .font(.system(size: 60))
                            .foregroundStyle(.orange)
                            .motionPulse()
                    }
                    .accessibilityLabel("Retry playback")
                    .macTooltip("Retry playback")
                } else {
                    // `displaysPlaying`, not `isPlaying`: during a topic's jump the engine is paused and the button reads Pause.
                    Button { playerManager.togglePlayPause() } label: {
                        if playerManager.showsPlayLoading {
                            ProgressView()
                                .frame(width: 60, height: 60)
                        } else {
                            Image(systemName: playerManager.displaysPlaying ? "pause.circle.fill" : "play.circle.fill")
                                .font(.system(size: 60))
                        }
                    }
                    .accessibilityLabel(playerManager.showsPlayLoading ? "Loading" : (playerManager.displaysPlaying ? "Pause" : "Play"))
                    .macTooltip(playerManager.showsPlayLoading ? "Loading" : (playerManager.displaysPlaying ? "Pause" : "Play"))
                }

                Button {
                    playerManager.seekRelative(seconds: Double(skipForwardSeconds))
                    TipsCenter.shared.record(.skipButtonTapped)
                } label: {
                    Image(systemName: WatchSkipIntervals.symbolName(for: skipForwardSeconds, direction: .forward))
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Skip forward \(skipForwardSeconds) seconds")
                .macTooltip("Skip forward \(skipForwardSeconds) seconds")

                Button { playerManager.skipToNext() } label: {
                    Image(systemName: "forward.fill")
                        .font(.title2)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(UltraResultsCopy.nextControlLabel(runControls))
                .macTooltip(UltraResultsCopy.nextControlLabel(runControls))
            }
            .foregroundStyle(.primary)
            .padding(.vertical, 8)

            // Bottom actions
            PlayerFittingRow {
                Button { showSpeedPicker.toggle() } label: {
                    Text(DurationFormatting.speed(Double(playerManager.audioManager.playbackRate)))
                        .font(.subheadline.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .yourPodsGlass(role: .control, cornerRadius: 20)
                        .clipShape(Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(String(localized: "a11y.player.playbackSpeed",
                                           defaultValue: "Playback speed, \(DurationFormatting.spokenSpeed(Double(playerManager.audioManager.playbackRate)))",
                                           comment: "VoiceOver label for the speed button in the player. The argument is the spoken rate, e.g. '1.5 times'."))


                if !chapterCoordinator.visibleChapters.isEmpty {
                    Button { showChapters = true } label: {
                        Image(systemName: "book.pages")
                            .font(.title3)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Chapters")
                    .macTooltip("Chapters")
                }

                // Hidden while a run owns the player: the transcript would be keyed to a part, not to the episode.
                if !runOwnsPlayer && TranscriptButtonGate.isShown(descriptor: transcriptEpisode, presentation: transcriptPresentation) {
                    Button { showTranscript = true } label: {
                        Image(systemName: "text.quote")
                            .font(.title3)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Transcript")
                    .macTooltip("Transcript")
                }

                Button { showAddNote = true } label: {
                    Image(systemName: "note.text.badge.plus")
                        .font(.title3)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Add Note")
                .macTooltip("Add Note")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 8)

            // Tips 1 and 3 (per-show skip distances, sound options): rows below the controls, so they cover none of them, and
            // one at a time. The slot stores only the show's URL (`item` is this function's parameter, so no new playback
            // state is read).
            PlayerTipRows(podcastUrl: item.podcastUrl)
                .padding(.horizontal, 24)

            // The episode's notes where the controls leave their pane half empty (iPad, the unfolded Duo, the Mac). The episode the
            // controls name: the run's source while a run owns the player. `currentEpisode` is cached per episode.
            let notes = currentEpisode?.episodeDescription
            if PlayerLayout.showsNotes(hasRoom: hasRoomForNotes, notes: notes), let notes {
                PlayerShowNotesSection(notes: notes)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private var transcriptDescriptorTaskKey: String {
        guard let item = playerManager.audioManager.currentItem else { return "none" }
        return "\(item.podcastUrl)|\(item.id)|\(item.audioUrl)|\(item.transcriptUrl ?? "")|\(item.transcriptType ?? "")|\(transcriptMetadataRefreshRevision)"
    }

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
              context.episodeID == descriptor.id,
              context.audioURL == request.audioURL,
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

    private func formatTime(_ seconds: TimeInterval) -> String {
        DurationFormatting.timestamp(seconds)
    }
}

// Both artwork paths share this bounded, pane-local measurement. Padding is removed before measuring the usable size.
/// The episode's notes under the full player's controls where there is room. The HTML import runs in a task keyed on the notes, never in
/// `body`: it uses WebKit (see `EpisodeDetailSheet`'s first task), and the player's body runs on every position tick.
private struct PlayerShowNotesSection: View {
    let notes: String
    @State private var formatted: AttributedString?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("About This Episode")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let formatted {
                Text(formatted)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .environment(\.openURL, EpisodeDetailSheet.showNotesLinks)
            }
        }
        // A readable column, centered in a wide pane.
        .frame(maxWidth: 640, alignment: .leading)
        .frame(maxWidth: .infinity)
        .task(id: notes) {
            formatted = notes.htmlAttributedString().linkingBareAddresses()
        }
    }
}

private struct PlayerArtworkSection: View {
    let currentChapter: Chapter?
    let artworkURL: String?

    var body: some View {
        GeometryReader { proxy in
            mainArtwork(side: PlayerLayout.artworkSide(in: proxy.size))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    /// Player artwork: follows the current chapter when one has declared art,
    /// falling back to the episode's own artwork otherwise.
    ///
    /// Gated on `ChapterArtworkView.hasAnyDeclaredSource(for:)` — a cheap,
    /// non-IO field check — NOT `ChapterArtworkView.source(for:) != .none`,
    /// which does a synchronous disk read (`ChapterArtworkStore.image(forKey:)`)
    /// plus a 900px decode and an LRU-touch write on a cache miss. `body`
    /// re-evaluates on every position tick (~1/s) via `playerManager
    /// .currentPosition`, so calling `source(for:)` here would repeat that
    /// cost every second — exactly the bug already removed from the chapter
    /// list row body, at a strictly worse call site. `ChapterArtworkView`
    /// itself still resolves the real image asynchronously via `.task(id:)`.
    @ViewBuilder
    private func mainArtwork(side: CGFloat) -> some View {
        switch ChapterArtworkView.selection(forCurrentChapter: currentChapter) {
        case .chapter(let chapter):
            ChapterArtworkView(chapter: chapter, size: side, cornerRadius: 20)
                .shadow(radius: 20)
                .accessibilityElement()
                .accessibilityLabel("Chapter artwork: \(chapter.title)")
        case .episode:
            episodeArtwork(side: side)
        }
    }

    @ViewBuilder
    private func episodeArtwork(side: CGFloat) -> some View {
        CachedAsyncImage(url: URL(string: artworkURL ?? "")) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: 20)
                .fill(.ultraThinMaterial)
                .yourPodsGlassFill(cornerRadius: 20)
                .overlay {
                    Image(systemName: "waveform")
                        .font(.system(size: 80))
                        .foregroundStyle(.secondary)
                }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .shadow(radius: 20)
    }
}

/// Keep the full action sequence and touch targets when a pane cannot fit a transport or action row.
private struct PlayerFittingRow<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { content }
            VStack(spacing: 12) { content }
        }
        #if os(macOS)
        // An unstyled Mac button is a bordered push button, too wide for a transport row: the row fell back to a column.
        .buttonStyle(.plain)
        #endif
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Speed Picker

private struct SpeedPickerView: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// One ladder, shared with CarPlay's rate stepper and the mini-bar grid.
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

                speedGrid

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
    
    private var speedGrid: some View {
        let columns = [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 140 : 72), spacing: 12)]
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(speeds, id: \.self) { speed in
                speedButton(speed: speed)
            }
        }
        .padding()
    }
    
    private func speedButton(speed: Double) -> some View {
        let isSelected = abs(effectiveRate - speed) < 0.001
        return Button {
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
        // The chip marks the active speed with fill and text colour only, which
        // VoiceOver cannot see — the same gap the Library filter chips once
        // had. Say the state instead.
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
