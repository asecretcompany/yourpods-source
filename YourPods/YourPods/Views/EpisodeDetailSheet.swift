import SwiftUI
import SwiftData
import os
// Concurrency-safety: the framework's session is not Sendable and its `prepareTranslation()` runs off the main actor. The session is
// valid only inside the `.translationTask` closure's main-actor turn, is wrapped by `AppleSessionTranslator` and never stored or
// shared, and nothing else touches it while `prepareTranslation()` is awaited.
@preconcurrency import Translation

/// Detail sheet shown when tapping an episode. Displays artwork, description, and action buttons.
struct EpisodeDetailSheet: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(\.requestDownload) private var requestDownload
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.macUnlockSheetHost) private var macUnlockHost
    /// The Ultra store, by the optional key: nil (Vault, gPodder, a Mac sheet window nobody seeded) draws and loads nothing Ultra.
    @Environment(\.ultraStore) private var ultraStore
    /// The saved lists, by the optional key: nil (a Mac sheet window nobody seeded) draws no Add to Playlist item in the Share menu.
    @Environment(\.savedListLibrary) private var savedListLibrary
    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")
    private static let shareLog = Logger(subsystem: "com.yourpods", category: "share")
    private static let getStartedLog = Logger(subsystem: "com.yourpods", category: "getStarted")
    private static let transcriptLog = Logger(subsystem: "com.yourpods", category: "transcript")
    private static let translationLog = Logger(subsystem: "com.yourpods", category: "translation")
    
    private let originalEpisode: Episode
    private let settingsOverride: PodcastSettings?
    @State private var refreshedEpisode: Episode?
    #if os(iOS)
    @State private var shareAnchor = SharePresentationAnchor()
    #endif
    @State private var snapshotRevision = 0
    @State private var actionTask: Task<Void, Never>?
    @State private var actionRequest = UUID()
    @State private var isVisible = false
    /// This sheet instance's entry in the Ultra store's open-sheet set (`registerUltraSheet`): one token per instance, so a repeated
    /// appearance (a Mac window shown again) registers the same entry and a disappearance removes exactly this one.
    @State private var sheetToken = UUID()
    @State private var snapshotIsAvailable = false
    /// The episode and show the last successful note lookup found, so a save is only news when it deletes one.
    @State private var linkedIDs: (episode: PersistentIdentifier, podcast: PersistentIdentifier)?
    var episode: Episode { refreshedEpisode ?? originalEpisode }
    /// Whether the opened episode was a stored row. After a delete is saved the model reports `isDeleted == false` and
    /// no context, so provenance is captured at open (`EpisodeExportLiveness`). A snapshot sheet's `refreshedEpisode`
    /// is transient and cannot be deleted.
    @State private var wasStored: Bool
    /// True once a sync deleted the episode this sheet opened on.
    private var episodeIsGone: Bool {
        EpisodeExportLiveness.isGone(wasStored: wasStored, isDeleted: originalEpisode.isDeleted,
                                     hasContext: originalEpisode.modelContext != nil)
    }

    private var transcriptPresentationRequest: TranscriptPresentationRequest? {
        guard let descriptor = TranscriptEpisodeDescriptor(episode: episode) else { return nil }
        return TranscriptPresentationRequest(descriptor)
    }

    private var transcriptEpisode: TranscriptEpisodeDescriptor? {
        guard let request = transcriptPresentationRequest else { return nil }
        return transcriptDescriptorPresentation.descriptor(for: request)
    }
    /// Set when this sheet was opened from a clip share: the sheet then
    /// leads with a Play Clip button for that range.
    let clip: PlaybackClipRange?
    /// Set when this sheet was opened from a timestamp link: the sheet then leads with a
    /// Play from button for that position. Nothing plays until it is chosen.
    let playFrom: Int?
    /// Set when this sheet was opened from an Up Next clip row: the sheet then leads with a section for that clip, above the
    /// episode's own page. The section reads its own environment; nothing else in the sheet changes.
    let upNextClip: QueueItem?

    @State private var scrubber = SeekScrubber()
    @State private var showChapters = false
    @State private var showTranscript = false
    @State private var showShareOptions = false
    @State private var showAddNote = false
    /// Set to present the Markdown export sheet from the Share menu.
    @State private var exportSheetItem: EpisodeSheetItem?
    /// Set to present the Add to Playlist sheet over this one.
    @State private var savedListSheetItem: SavedListSheetItem?
    @State private var chapters: [Chapter]
    /// Ultra's chapters for this episode, fetched by `ultraChapters(for:)` once the tracked inputs name its file. Empty without the flag.
    @State private var ultraChapterList: [Chapter] = []
    /// What decides which chapters show: the one-off pick, the podcast's and the global source settings, and the address of Ultra's chapters
    /// file. This sheet re-renders on every playback tick while its episode plays and the settings are read from the store, so they are held
    /// here and recomputed only when one of them changes. `body`, `ultraChaptersKey` and `ultraShownChapters` read the stored `value`, never the
    /// store.
    @State private var chapterSourceInputs = TrackedValue<TranscriptSourceInputs>()
    /// The length Ultra measured for this episode, for the Chapters sheet's "times are approximate" line. Held and tracked like the inputs
    /// above, for the same reason: the sheet's content is rebuilt on every playback tick, and the store is not read there.
    @State private var chapterMeasured = TrackedValue<Int>()
    @State private var transcriptDescriptorPresentation = TranscriptDescriptorPresentationState()
    @State private var transcriptMetadataRefreshRevision = 0
    @State private var formattedDescription: AttributedString?
    /// This page's translation: what the Translate bar shows and what the title, notes, chapters and Ultra text draw. Display only.
    @State private var translation = EpisodeTranslationModel()
    /// The engine's configuration for the pair being translated; setting it (or invalidating it) runs `.translationTask`.
    @State private var translationConfig: TranslationSession.Configuration?
    /// The translated notes, rendered in a task like `formattedDescription`; nil draws the original notes.
    @State private var translatedDescription: AttributedString?
    /// True once the first `.task` has the chapters and the formatted notes, so the translation reads what the page shows.
    @State private var textLoaded = false
    /// True from the free example card's About tap until the podcast's page has been asked for: a second tap in that window does nothing.
    @State private var isOpeningAbout = false
    /// True from the example note's Add My Shows press until Add Podcasts has been asked for: a second press in that window does nothing.
    @State private var isOpeningAddMyShows = false
    /// Whether the Get started example note is drawn: read once, when the showcase card appears (see `ultraShowcaseCard(for:)`).
    @State private var exampleNoteIsOn = false
    /// What the example note is told, one instance for the sheet's life so the note compares equal across playback ticks.
    @State private var exampleNoteInput = GetStartedExampleNoteInput()
    
    init(episode: Episode, settingsOverride: PodcastSettings? = nil, clip: PlaybackClipRange? = nil, playFrom: Int? = nil, upNextClip: QueueItem? = nil) {
        self.originalEpisode = episode
        _wasStored = State(initialValue: episode.modelContext != nil)
        self.settingsOverride = settingsOverride
        self.clip = clip
        self.playFrom = playFrom
        self.upNextClip = upNextClip
        _chapters = State(initialValue: [])
    }
    
    /// Snapshot-only preparation; explicit arguments keep the actor boundary testable
    /// without reading an uninstalled SwiftUI view's Environment or State.
    ///
    /// The lookup gives up whenever any save lands while it is suspended, so it is tried again (a few times) before
    /// the action is dropped; `onSnapshot` receives the value the action ran on.
    @MainActor @discardableResult
    static func performSnapshotAction(episode: Episode, settings: PodcastSettings,
                                      podcast: PodcastManager, using lookup: NoteEpisodeLookup? = nil,
                                      onSnapshot: @MainActor (NoteEpisodeSnapshot) -> Void = { _ in },
                                      action: @MainActor (Episode, PodcastSettings) -> Void) async -> Bool {
        let guid = episode.guid
        guard let feed = episode.podcastUrl, !feed.isEmpty, !Task.isCancelled,
              let snapshot = await NoteEpisodeLink.resolving({ await podcast.noteEpisodeSnapshot(guid: guid, using: lookup) }),
              !Task.isCancelled, snapshot.guid == guid, snapshot.podcastURL == feed else { return false }
        onSnapshot(snapshot)
        action(snapshot.displayEpisode(), snapshot.settings)
        return true
    }

    private func performEpisodeAction(_ action: @escaping @MainActor (Episode, PodcastSettings?) -> Void) {
        guard let settingsOverride else {
            action(episode, nil) // Ordinary managed-model callers keep their existing path.
            return
        }
        guard isVisible else { return }
        actionTask?.cancel()
        let request = UUID()
        actionRequest = request
        actionTask = Task {
            defer { if actionRequest == request { actionTask = nil } }
            await Self.performSnapshotAction(episode: originalEpisode, settings: settingsOverride,
                                             podcast: podcastManager) { fresh, settings in
                action(fresh, settings)
            }
        }
    }

    private var snapshotActions: SnapshotEpisodeActions? {
        guard settingsOverride != nil else { return nil }
        return SnapshotEpisodeActions(
            canPerform: { isVisible && snapshotIsAvailable && actionTask == nil },
            playNext: {
                performEpisodeAction { episode, settings in
                    playerManager.addToQueue(episode, playNext: true, settingsOverride: settings)
                }
            }, addToQueue: {
                performEpisodeAction { episode, settings in
                    playerManager.addToQueue(episode, settingsOverride: settings)
                }
            }, markPlayed: {
                performEpisodeAction { episode, _ in
                    EpisodeDetailSheetHelper.markPlayed(episode, player: playerManager, podcast: podcastManager)
                }
            })
    }

    private func playFromDetails() {
        performEpisodeAction { episode, settings in
            // PlayerManager owns relisten bookkeeping. Decide from the fresh
            // played flag, so an old Replay label cannot zero unfinished progress.
            playerManager.playEpisode(episode, position: episode.isPlayed ? 0 : nil, settingsOverride: settings)
            dismiss()
        }
    }

    /// Starts this episode at `seconds` from a tapped transcript line or chapter. It goes the way Play does, through the
    /// fresh snapshot, but leaves the sheet open: the listener is still reading.
    private func startEpisode(at seconds: TimeInterval) {
        performEpisodeAction { episode, settings in
            playerManager.playEpisode(episode, position: seconds, settingsOverride: settings)
        }
    }

    /// The Play from button. The decision is the shared timestamp-link helper's: a `true` answer starts the episode at
    /// `seconds` through the same path as Play Episode, and a second tap during a load re-aims that start instead of losing a
    /// seek. Otherwise the loaded episode moves, and resumes if it was paused, because a button named Play that left the player
    /// silent would read as broken. Unlike `startEpisode(at:)` both branches close the sheet: the listener chose to listen.
    private func playFromTimestamp(_ seconds: Int) {
        guard PlayFromOffer.isOffered(seconds: seconds, durationSeconds: episode.durationSeconds) else {
            Self.shareLog.debug("Skipped Play from: \(seconds, privacy: .public) s is not inside the episode")
            return
        }
        let target = TimeInterval(seconds)
        if EpisodeDetailSheetHelper.tapStartsEpisode(isShownEpisodeCurrent: isCurrentlyPlaying, isInEpisodeTransition: playerManager.audioManager.isInEpisodeTransition) {
            performEpisodeAction { episode, settings in
                playerManager.playEpisode(episode, position: target, settingsOverride: settings)
                dismiss()
            }
        } else {
            playerManager.seek(to: target)
            if !playerManager.isPlaying { playerManager.play() }
            dismiss()
        }
    }

    private var isCurrentlyPlaying: Bool {
        episode.guid == playerManager.currentEpisodeGuid
    }

    /// Playback as a 0...1 fraction: the unit this slider works in.
    private var playbackFraction: Double {
        PlayerManager.playbackProgress(
            position: playerManager.currentPosition,
            duration: playerManager.currentDuration
        )
    }
    
    var body: some View {
        if episodeIsGone {
            // A sync deleted the episode: close before any read of the deleted model (the documented trap class).
            Color.clear.onAppear { dismiss() }
        } else {
        // Built once per update, behind the store's read rule (Ultra is on, or the podcast is a showcase podcast), and handed to
        // the slot, both keys and both tasks.
        let subject = ultraStore?.resultsSubject(ultraSubject)
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    // The Up Next clip this sheet was opened from leads, then the episode's own page
                    if let upNextClip {
                        UpNextClipCardSection(row: upNextClip, results: subject.flatMap { ultraResults(for: $0) })
                    }

                    // Episode Artwork
                    artworkSection
                    
                    // Title & metadata, with the Translate bar under them
                    metadataSection
                    if TranslationBar.hasContent(translation) {
                        TranslationBar(model: translation)
                    }
                    
                    // Playback scrubber (if this is the playing episode)
                    if isCurrentlyPlaying {
                        playbackSection
                    } else if episode.listenedSeconds > 0 {
                        // Static progress for non-playing episode
                        staticProgressSection
                    }
                    
                    Divider()
                    
                    // Action buttons
                    actionButtonsSection
                    
                    // The free example card of a showcase podcast: every account, read-only, with a link to the podcast's page
                    ultraShowcaseCard(for: subject)

                    // Ultra unlock card: only for an enabled, connected store
                    ultraUnlockCard(for: subject)

                    // Chapters & Transcript buttons (appears when data is loaded by .task)
                    chaptersTranscriptSection
                    
                    Divider()
                    
                    // Episode description, or the Ultra results in its place
                    resultsOrDescription(for: subject)
                        // The translated Ultra text for the results' rows; nil shows the originals.
                        .environment(\.ultraTextOverlay, translation.showsTranslation ? translation.ultraOverlay : nil)
                        // The thumbs read the book from the store this sheet holds (a Mac sheet window inherits no environment).
                        .environment(\.ultraVotes, ultraStore?.voteBook)
                        // Results on show without Ultra are a showcase podcast's, and read-only: no clip "+" below.
                        .environment(\.ultraShowcaseReadOnly, ultraStore?.isEnabled != true)
                }
                .padding()
            }
            .task {
                // Yield to ensure view update completes before mutating state
                try? await Task.sleep(for: .milliseconds(50))
                
                // Fetch chapters: URL → inline Podlove JSON → description.
                // This is a browsing surface for possibly-unplayed episodes,
                // so it stays feed-only by design (no embedded AVAsset
                // parsing) — fetchAllChapters already implements the full
                // feed-source chain in one call, including the inline
                // `chaptersJSON` source the old hand-rolled chain here used
                // to skip entirely (a bug fix: Podlove-only feeds
                // showed no chapters).
                chapters = await ChapterService.shared.fetchAllChapters(
                    chaptersUrl: episode.chaptersUrl,
                    chaptersJSON: episode.chaptersJSON,
                    description: episode.episodeDescription)
                // Pre-compute the HTML attributed string for the description.
                // This MUST happen in .task (not in the view body) because
                // NSAttributedString(data:options:.html) internally uses WebKit,
                // which crashes with an assertion failure when invoked during
                // iOS snapshot callbacks (FBSSceneSnapshotAction).
                if let desc = episode.episodeDescription {
                    formattedDescription = desc.htmlAttributedString().linkingBareAddresses()
                }
                textLoaded = true
            }
            .task(id: transcriptDescriptorTaskKey) { await resolveTranscriptDescriptor() }
            .task(id: ultraTaskKey(for: subject)) { await loadUltraResults(for: subject) }
            .task(id: translationTaskKey(for: subject)) { await loadTranslation(for: subject) }
            .task(id: translation.loadRevision) {
                // WebKit-backed: only ever in a task, never in body (see the first task's comment). The revision moves when the
                // shown translation changes, so nothing here is compared on a playback tick.
                translatedDescription = EpisodeDetailSheetHelper.translatedNotes(html: translation.translated?.descriptionHtml) { $0.htmlAttributedString().linkingBareAddresses() }
            }
            .translationTask(translationConfig) { session in
                await translation.run(using: AppleSessionTranslator(session: session), prepare: { try await session.prepareTranslation() })
            }
            .onChange(of: translation.requestCount) { _, _ in startTranslationSession() }
            .onChange(of: translation.completedCount) { _, _ in
                AccessibilityNotification.Announcement(TranslationCopy.done(TranslationCopy.languageName(translation.target))).post()
            }
            .onChange(of: translation.phase) { _, phase in
                if phase == .failed { AccessibilityNotification.Announcement(TranslationCopy.failed).post() }
                if phase == .unavailable { AccessibilityNotification.Announcement(TranslationCopy.unavailable).post() }
            }
            .task(id: ultraRetryKey(for: subject)) { await rereadWhileRetrying(for: subject) }
            .task(id: ultraChaptersKey(for: subject)) { await ultraChapters(for: subject) }
            // Starts the tracking (and starts it again when the episode's identity changes). The tracked closure reads the flag first, so
            // turning Ultra on recomputes it.
            .onChange(of: subject?.keys.first?.raw, initial: true) { trackChapterSourceInputs(for: subject) }
            .onChange(of: podcastManager.isRefreshing) { wasRefreshing, isRefreshing in
                if wasRefreshing && !isRefreshing { transcriptMetadataRefreshRevision &+= 1 }
            }
            // Only a save that can change the lookup restarts it (views-player-4): the sheet used to rescan the
            // episode table for every save in the process while open.
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
                .map { @Sendable notification in NoteEpisodeLink.SaveSummary(userInfo: notification.userInfo) }
                .receive(on: DispatchQueue.main)) { summary in
                if settingsOverride != nil, NoteEpisodeLink.saveAffects(linked: linkedIDs, summary: summary) {
                    snapshotRevision &+= 1
                }
            }
            .task(id: snapshotRevision) {
                guard let settingsOverride else { return }
                if linkedIDs == nil { snapshotIsAvailable = false }
                var found: NoteEpisodeSnapshot?
                let available = await Self.performSnapshotAction(episode: originalEpisode, settings: settingsOverride,
                                                                 podcast: podcastManager, onSnapshot: { found = $0 }) { fresh, _ in
                    refreshedEpisode = fresh
                }
                guard !Task.isCancelled else { return }
                snapshotIsAvailable = available
                linkedIDs = found.map { (episode: $0.episodeID, podcast: $0.podcastID) }
            }
            .onAppear {
                isVisible = true
                registerUltraSheet(open: true, for: subject)
                // `onDisappear` stopped the tracking and cleared the inputs, and `initial: true` above does not run again for a window that
                // comes back (the Mac sheet). Without them a later pick would do nothing.
                if chapterSourceInputs.value == nil { trackChapterSourceInputs(for: subject) }
            }
            .onDisappear {
                isVisible = false
                registerUltraSheet(open: false, for: subject)
                actionRequest = UUID()
                actionTask?.cancel()
                actionTask = nil
                chapterSourceInputs.stop()
                chapterMeasured.stop()
            }
            .navigationTitle("Episode Details")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
            .sheet(isPresented: $showChapters) {
                let shown = ultraShownChapters(for: subject)
                ChapterListSheet(
                    chapters: shown.chapters,
                    currentPosition: isCurrentlyPlaying ? playerManager.currentPosition : TimeInterval(episode.listenedSeconds),
                    sourceSwitch: shown.sourceSwitch,
                    ultraCaveat: shown.isUltra
                        ? UltraCaveatView(times: true, approximate: UltraTimelineShift.isShifted(
                            loadedDuration: playerManager.currentDuration, measuredDurationSec: chapterMeasured.value,
                            loadedMatches: isCurrentlyPlaying))
                        : nil,
                    ultraRating: shown.isUltra
                        ? ultraStore?.ratingTarget(for: subject, kind: .chapters).map {
                            UltraRatingRow(target: $0, shownLanguage: translation.showsTranslation && !translation.chapterTitleOverlay.isEmpty ? translation.target : nil)
                        }
                        : nil,
                    tapStartsEpisode: EpisodeDetailSheetHelper.tapStartsEpisode(
                        isShownEpisodeCurrent: isCurrentlyPlaying,
                        isInEpisodeTransition: playerManager.audioManager.isInEpisodeTransition),
                    noteEpisode: TranscriptEpisodeDescriptor(episode: episode),
                    titleOverlay: translation.showsTranslation ? translation.chapterTitleOverlay : [:]
                ) { chapter in
                    if EpisodeDetailSheetHelper.tapStartsEpisode(
                        isShownEpisodeCurrent: isCurrentlyPlaying,
                        isInEpisodeTransition: playerManager.audioManager.isInEpisodeTransition) {
                        startEpisode(at: chapter.startTime)
                    } else {
                        playerManager.seek(to: chapter.startTime)
                    }
                }
                // macOS sheets are separate windows and inherit no @Observable
                // environment — see AppEnvironmentModifier.swift.
                .environment(playerManager)
                .environment(podcastManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                .environment(\.ultraVotes, ultraStore?.voteBook)
            }
            .sheet(isPresented: $showTranscript) {
                TranscriptListSheet(
                    transcript: nil,
                    episode: transcriptEpisode,
                    episodeTitle: transcriptEpisode?.episodeTitle ?? "",
                    podcastTitle: transcriptEpisode?.podcastTitle ?? "",
                    currentEpisode: { transcriptEpisode },
                    currentPosition: isCurrentlyPlaying ? playerManager.currentPosition : TimeInterval(episode.listenedSeconds),
                    onSeek: { request, item in
                        guard let request, isCurrentTranscriptRequest(request), isCurrentlyPlaying else { return }
                        playerManager.seek(to: item.start)
                    },
                    onDownload: { request in Task { await downloadTranscriptEpisode(replacing: false, request: request) } },
                    onDownloadAgain: { request in Task { await downloadTranscriptEpisode(replacing: true, request: request) } },
                    onStart: { request, item in
                        guard isCurrentTranscriptRequest(request) else {
                            Self.transcriptLog.debug("Skipped a transcript start: the line's episode is no longer the one this page shows")
                            return
                        }
                        startEpisode(at: item.start)
                    }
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
            .sheet(item: $exportSheetItem) { item in
                EpisodeExportSheet(episode: item.episode, playingChapters: ultraShownChapters(for: subject).chapters)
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
            .sheet(item: $savedListSheetItem) { item in
                AddToSavedListSheet(draft: item.draft)
                    // macOS sheets are separate windows and inherit no custom key: see AppEnvironmentModifier.swift.
                    .environment(\.savedListLibrary, savedListLibrary)
            }
            .sheet(isPresented: $showAddNote) {
                AddEditNoteSheet(
                    episodeUrl: episode.audioUrl ?? "",
                    podcastUrl: episode.podcastUrl ?? "",
                    episodeGuid: episode.guid,
                    timestampSec: isCurrentlyPlaying ? playerManager.currentPosition : TimeInterval(episode.listenedSeconds),
                    podcastTitle: episode.podcastTitle,
                    episodeTitle: episode.title,
                    artUrl: episode.imageUrl ?? episode.podcast?.logoUrl,
                    durationSec: episode.durationSeconds.map { TimeInterval($0) },
                    transcriptUrl: episode.transcriptUrl,
                    linksToEpisode: false
                )
                .environment(podcastManager)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
            }

            #if os(macOS)
            .frame(minWidth: 500, minHeight: 500)
            #endif
        }
        #if os(iOS)
        .background(SharePresentationAnchorView(anchor: shareAnchor).allowsHitTesting(false))
        #endif
        .focusedSceneValue(\.focusedEpisode, episode)
        .focusedSceneValue(\.snapshotEpisodeActions, snapshotActions)
        // This sheet is its own presentation root. The Download tile is a child (`DownloadActionButton`) so it
        // receives the action this installs, not the presenter's.
        .downloadNetworkPrompt()
        }
    }
    
    // MARK: - Playback Section (live seek bar)
    
    private var playbackSection: some View {
        VStack(spacing: 8) {
            // The loaded show's distances, else the globals: one read per body pass for action, glyph and label.
            let skipBackwardSeconds = playerManager.audioManager.skipIntervals.backward
            let skipForwardSeconds = playerManager.audioManager.skipIntervals.forward
            // Seek slider
            Slider(
                value: Binding(
                    get: { scrubber.displayed(current: playbackFraction) },
                    set: { newValue in
                        if case .seek(let fraction) = scrubber.valueChanged(newValue) {
                            playerManager.seek(to: fraction * playerManager.currentDuration)
                        }
                    }
                ),
                in: 0...1,
                onEditingChanged: { editing in
                    if case .seek(let fraction) = scrubber.editingChanged(editing, current: playbackFraction) {
                        playerManager.seek(to: fraction * playerManager.currentDuration)
                    }
                }
            )
            .tint(.accentColor)
            .accessibilityLabel("Seek position")
            .accessibilityValue(EpisodeAccessibility.progressValue(
                position: Int(scrubber.displayed(current: playbackFraction) * playerManager.currentDuration),
                duration: Int(playerManager.currentDuration)
            ))
            
            // Time labels
            HStack {
                let displayPosition = scrubber.displayed(current: playbackFraction) * playerManager.currentDuration
                let remaining = playerManager.currentDuration - displayPosition
                
                Text(PlayerManager.formatTimestamp(displayPosition))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(DurationFormatting.remainingTimestamp(max(0, remaining)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            
            // Playback controls
            HStack(spacing: 32) {
                Button {
                    playerManager.seekRelative(seconds: -Double(skipBackwardSeconds))
                    TipsCenter.shared.record(.skipButtonTapped)
                } label: {
                    Image(systemName: WatchSkipIntervals.symbolName(for: skipBackwardSeconds, direction: .backward))
                        .font(.title2)
                }
                .accessibilityLabel("Skip back \(skipBackwardSeconds) seconds")
                .macTooltip("Skip back \(skipBackwardSeconds) seconds")
                
                Button { playerManager.togglePlayPause() } label: {
                    Image(systemName: playerManager.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 50))
                }
                .accessibilityLabel(playerManager.isPlaying ? "Pause" : "Play")
                .macTooltip(playerManager.isPlaying ? "Pause" : "Play")
                
                Button {
                    playerManager.seekRelative(seconds: Double(skipForwardSeconds))
                    TipsCenter.shared.record(.skipButtonTapped)
                } label: {
                    Image(systemName: WatchSkipIntervals.symbolName(for: skipForwardSeconds, direction: .forward))
                        .font(.title2)
                }
                .accessibilityLabel("Skip forward \(skipForwardSeconds) seconds")
                .macTooltip("Skip forward \(skipForwardSeconds) seconds")
            }
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 8)
    }
    
    // MARK: - Static Progress (for non-playing but partially listened)
    
    private var staticProgressSection: some View {
        VStack(spacing: 4) {
            ProgressView(value: episode.listenProgress)
                .tint(.accentColor)
            
            HStack {
                Text(PlayerManager.formatTimestamp(TimeInterval(episode.listenedSeconds)))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if let total = episode.durationSeconds {
                    let remaining = max(0, total - episode.listenedSeconds)
                    Text(DurationFormatting.remainingTimestamp(TimeInterval(remaining)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 8)
    }
    
    // MARK: - Artwork
    
    private var artworkSection: some View {
        let imageUrl = episode.imageUrl ?? episode.podcast?.logoUrl
        return CachedAsyncImage(url: URL(string: imageUrl ?? "")) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            RoundedRectangle(cornerRadius: 16)
                .fill(.ultraThinMaterial)
                .yourPodsGlassFill(cornerRadius: 16)
                .overlay {
                    Image(systemName: "waveform")
                        .font(.system(size: 60))
                        .foregroundStyle(.secondary)
                }
        }
        .frame(maxWidth: 280, maxHeight: 280)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 12)
    }
    
    // MARK: - Metadata
    
    private var metadataSection: some View {
        VStack(spacing: 8) {
            Text(translation.showsTranslation ? TranslationOverlay.title(episode.title, translation.translated) : episode.title)
                .font(.title3.bold())
                .multilineTextAlignment(.center)
            
            if let podcastTitle = episode.podcastTitle {
                let subscribedPodcast = EpisodeDetailSheetHelper.findSubscribedPodcast(
                    podcastUrl: episode.podcastUrl,
                    subscriptions: podcastManager.subscriptions
                )
                if let subscribedPodcast {
                    Button {
                        dismiss()
                        // Small delay to let the sheet dismiss before navigating
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            navigationState.navigateToLibrary(podcast: subscribedPodcast)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(podcastTitle)
                                .font(.subheadline)
                                .foregroundStyle(Color.accentColor)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(Color.accentColor.opacity(0.7))
                        }
                    }
                    .accessibilityLabel("Go to \(podcastTitle)")
                    .accessibilityHint("Opens this podcast in your library")
                } else {
                    Text(podcastTitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            
            // Season / Episode / Type badges
            HStack(spacing: 8) {
                if let seasonNum = episode.seasonNumber {
                    // A feed's episode number is a parsed `Double` ("1e300" parses), and `Int(_:)` traps on one out of range.
                    let epNum = episode.episodeNumber.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:))
                    let label = episode.episodeDisplay
                        ?? (epNum.map { "S\(seasonNum)E\($0)" } ?? "Season \(seasonNum)")
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.12))
                        .foregroundStyle(.indigo)
                        .clipShape(Capsule())
                } else if let epNum = episode.episodeNumber.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:)) {
                    Text(episode.episodeDisplay ?? "Episode \(epNum)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.12))
                        .foregroundStyle(.indigo)
                        .clipShape(Capsule())
                }
                
                if let seasonName = episode.seasonName {
                    Text(seasonName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                if let type = episode.episodeType, type != "full" {
                    Text(type.capitalized)
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(type == "trailer" ? Color.orange.opacity(0.15) : Color.purple.opacity(0.15))
                        .foregroundStyle(type == "trailer" ? .orange : .purple)
                        .clipShape(Capsule())
                }
                
                if episode.explicit == true {
                    Text("Explicit")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.red.opacity(0.12))
                        .foregroundStyle(.red)
                        .clipShape(Capsule())
                }
            }

            // Hosts and guests from the feed's podcast:person credits
            FeedPersonsView(json: episode.personsJSON, style: .episode)
            
            HStack(spacing: 16) {
                if let pubDate = episode.pubDate {
                    Label(pubDate.formatted(date: .abbreviated, time: .omitted), systemImage: "calendar")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                if let duration = episode.durationSeconds {
                    Label(PlayerManager.formatDuration(TimeInterval(duration)), systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
    
    // MARK: - Action Buttons
    
    /// Share Episode's request, which the Enhanced share item sends with `enhanced: true`: the whole episode.
    private var enhancedShareRequest: ShareRequest {
        ShareRequest(kind: .episode, podcastUrl: episode.podcastUrl ?? "", episodeUrl: episode.audioUrl, episodeGuid: episode.guid,
                     startSec: nil, episodeTitle: episode.title, podcastTitle: episode.podcastTitle ?? "", episodeLink: episode.link)
    }

    private var actionButtonsSection: some View {
        let isCurrentlyPlaying = episode.guid == playerManager.currentEpisodeGuid
        let isDownloaded = downloadManager.isDownloaded(episode.guid)
        let activeDownload = downloadManager.activeDownloads[episode.guid]
        // A failed download's entry is never removed (only success is,
        // in DownloadManager), so "busy" must mean actively
        // downloading — not merely "has an entry" — or the button stays
        // disabled and the spinner never clears once a download fails.
        let isDownloading = EpisodeDownloadHelper.isDownloadInProgress(activeDownload)
        let isDownloadFailed = EpisodeDownloadHelper.isDownloadFailed(activeDownload)

        return VStack(spacing: 12) {
            // A clip share leads with the clip it shared. The ordinary
            // play button stays below it, unchanged.
            if let clip {
                Button {
                    performEpisodeAction { episode, settings in
                        playerManager.playClip(episode, range: clip, settingsOverride: settings)
                        dismiss()
                    }
                } label: {
                    Label(ClipCopy.playClipTitle(clip), systemImage: "scissors")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                // A custom label: without `.plain` macOS draws its button bezel around it.
                .buttonStyle(.plain)
                .accessibilityLabel(ClipCopy.playClipAccessibilityLabel(clip, episodeTitle: episode.title))
            }

            // A timestamp link leads with Play from. A clip share leads with its clip instead,
            // and the ordinary play button below stays unchanged.
            if let playFrom, clip == nil, PlayFromOffer.isOffered(seconds: playFrom, durationSeconds: episode.durationSeconds) {
                Button {
                    playFromTimestamp(playFrom)
                } label: {
                    Label("Play from \(PlayerManager.formatTimestamp(TimeInterval(playFrom)))", systemImage: "clock")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                // A custom label: without `.plain` macOS draws its button bezel around it.
                .buttonStyle(.plain)
                .accessibilityLabel(PlayFromCopy.accessibilityLabel(seconds: playFrom))
            }

            // Primary play button
            if episode.isPlayed {
                // Replay: reset progress and play from start
                Button {
                    playFromDetails()
                } label: {
                    Label("Replay Episode", systemImage: "arrow.counterclockwise")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                // A custom label: without `.plain` macOS draws its button bezel around it.
                .buttonStyle(.plain)
            } else {
                Button {
                    playFromDetails()
                } label: {
                    Label(
                        isCurrentlyPlaying ? "Now Playing" : "Play Episode",
                        systemImage: isCurrentlyPlaying ? "speaker.wave.2.fill" : "play.fill"
                    )
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                // A custom label: without `.plain` macOS draws its button bezel around it.
                .buttonStyle(.plain)
                .disabled(isCurrentlyPlaying)
            }
            
            // Secondary actions row
            HStack(spacing: 12) {
                ActionButton(title: "Play Next", icon: "text.insert") {
                    performEpisodeAction { episode, settings in
                        playerManager.addToQueue(episode, playNext: true, settingsOverride: settings)
                        dismiss()
                    }
                }
                
                ActionButton(title: "Queue", icon: "text.append") {
                    performEpisodeAction { episode, settings in
                        playerManager.addToQueue(episode, settingsOverride: settings)
                        dismiss()
                    }
                }

                DownloadActionButton(isDownloaded: isDownloaded, isBusy: isDownloading, isFailed: isDownloadFailed) { requestDownload in
                    performEpisodeAction { episode, settingsOverride in
                        if downloadManager.isDownloaded(episode.guid) {
                            downloadManager.deleteDownload(guid: episode.guid)
                        } else if let request = DownloadRequest.make(episode: episode, p3Default: settings.p3Enabled,
                                                                      privacyOverride: settingsOverride?.privacyMode) {
                            requestDownload(request, using: downloadManager)
                        }
                    }
                }

                ActionButton(title: "Played", icon: "checkmark") {
                    performEpisodeAction { episode, _ in
                        EpisodeDetailSheetHelper.markPlayed(episode, player: playerManager, podcast: podcastManager)
                        dismiss()
                    }
                }
                
                let isHidden = podcastManager.episodeActionSync.isHidden(guid: episode.guid)
                ActionButton(
                    title: isHidden ? "Unhide" : "Hide",
                    icon: isHidden ? "eye" : "eye.slash"
                ) {
                    performEpisodeAction { episode, _ in
                        podcastManager.toggleHidden(episode: episode)
                        dismiss()
                    }
                }
                
                Menu {
                    Button {
                        Task { @MainActor in
                            let outcome = await ShareLinkBuilder.shared.makeItems(for: ShareRequest(
                                kind: .episode, podcastUrl: episode.podcastUrl ?? "",
                                episodeUrl: episode.audioUrl, episodeGuid: episode.guid, startSec: nil,
                                episodeTitle: episode.title, podcastTitle: episode.podcastTitle ?? "",
                                episodeLink: episode.link))
                            #if os(iOS)
                            SharePresenter.present(outcome, from: shareAnchor)
                            #else
                            SharePresenter.present(outcome)
                            #endif
                        }
                    } label: { Label("Share Episode", systemImage: "waveform") }

                    // Enhanced share, directly after Share Episode, as on the web. The item decides whether it shows.
                    #if os(iOS)
                    EnhancedShareMenuItem(request: enhancedShareRequest, anchor: shareAnchor)
                    #else
                    EnhancedShareMenuItem(request: enhancedShareRequest)
                    #endif

                    Button {
                        Task { @MainActor in
                            let outcome = await ShareLinkBuilder.shared.makeItems(for: ShareRequest(
                                kind: .podcast, podcastUrl: episode.podcastUrl ?? "",
                                episodeUrl: nil, episodeGuid: nil, startSec: nil,
                                episodeTitle: nil, podcastTitle: episode.podcastTitle ?? "",
                                episodeLink: episode.podcast?.website))
                            #if os(iOS)
                            SharePresenter.present(outcome, from: shareAnchor)
                            #else
                            SharePresenter.present(outcome)
                            #endif
                        }
                    } label: { Label("Share Podcast", systemImage: "antenna.radiowaves.left.and.right") }

                    if isCurrentlyPlaying {
                        Button {
                            Task { @MainActor in
                                let outcome = await ShareLinkBuilder.shared.makeItems(for: ShareRequest(
                                    kind: .episode, podcastUrl: episode.podcastUrl ?? "",
                                    episodeUrl: episode.audioUrl, episodeGuid: episode.guid,
                                    startSec: Int(playerManager.currentPosition),
                                    episodeTitle: episode.title, podcastTitle: episode.podcastTitle ?? "",
                                    episodeLink: episode.link))
                                #if os(iOS)
                                SharePresenter.present(outcome, from: shareAnchor)
                                #else
                                SharePresenter.present(outcome)
                                #endif
                            }
                        } label: { Label("Share Position", systemImage: "clock") }
                    }

                    Divider()

                    Button {
                        exportSheetItem = EpisodeSheetItem(episode: episode)
                    } label: { Label(EpisodeExportCopy.shareMenuTitle, systemImage: "doc.text") }

                    if savedListLibrary != nil {
                        Button {
                            // The Add to Playlist sheet opens over this one; this sheet stays open under it.
                            performEpisodeAction { episode, _ in
                                savedListSheetItem = SavedListSheetItem(episode: episode, library: savedListLibrary)
                            }
                        } label: { Label("Add to Playlist…", systemImage: "text.badge.plus") }
                        .accessibilityLabel("Add to Playlist")
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.title3)
                        Text("Share")
                            .font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(.quaternary)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .enhancedShareFeedLogin(podcastUrl: episode.podcastUrl)
            }
        }
    }
    
    // MARK: - Chapters & Transcript
    
    private var chaptersTranscriptSection: some View {
        HStack(spacing: 12) {
            if !chapters.isEmpty || !ultraChapterList.isEmpty {
                ActionButton(title: "Chapters", icon: "book.pages") {
                    showChapters = true
                }
            }
            if TranscriptButtonGate.isShown(descriptor: transcriptEpisode, presentation: transcriptPresentation) {
                ActionButton(title: "Transcript", icon: "text.quote") {
                    showTranscript = true
                }
            }
            ActionButton(title: "Add Note", icon: "note.text.badge.plus") {
                showAddNote = true
            }
        }
    }

    private var transcriptDescriptorTaskKey: String {
        let feed = episode.podcastUrl ?? episode.podcast?.url ?? ""
        return "\(feed)|\(episode.guid)|\(episode.audioUrl ?? "")|\(episode.transcriptUrl ?? "")|\(episode.transcriptType ?? "")|\(transcriptMetadataRefreshRevision)"
    }

    @MainActor
    private func resolveTranscriptDescriptor() async {
        guard let snapshot = TranscriptEpisodeDescriptor(episode: episode) else {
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
              let resolver = transcriptPresentation?.episodeResolver else { return }
        let identity = PlaybackEpisodeIdentity(feedURL: descriptor.id.feedURL, guid: descriptor.id.guid)
        guard let context = try? await resolver.transcriptDownloadContext(for: identity),
              isCurrentTranscriptRequest(request),
              TranscriptPresentationRequest(descriptor) == request,
              context.episodeID == descriptor.id, context.audioURL == request.audioURL else { return }
        let audioURL = context.audioURL
        let privacyMode = settingsOverride?.privacyMode ?? context.privacyModeOverride ?? settings.p3Enabled
        let headers = downloadManager.authHeaderResolver(descriptor.id.feedURL).map { ["Authorization": $0] }
        let downloadRequest = DownloadRequest(guid: descriptor.id.guid, audioUrl: audioURL, authHeaders: headers,
            privacyMode: privacyMode, podcastUrl: descriptor.id.feedURL, record: DownloadRecord(episode: episode))
        if replacing {
            downloadManager.redownload(downloadRequest)
        } else {
            requestDownload(downloadRequest, using: downloadManager)
        }
    }
    
    // MARK: - Ultra results

    /// This episode as the Ultra store keys it; nil when it has no audio address or its podcast has no feed key.
    private var ultraSubject: UltraSubject? {
        UltraSubject(episode: episode)
    }

    /// The results the store holds for this episode: ready, and carrying results (the web's `hasUltraResults`). Nil with the
    /// store absent, or without Ultra unless the podcast is a showcase podcast, which is what leaves today's description on
    /// screen for everyone else without Ultra.
    private func ultraResults(for subject: UltraSubject) -> UltraEpisodeState? {
        guard let store = ultraStore, store.showsResults(for: subject),
              let held = store.episode(for: subject), held.state == .ready, held.generation != nil else { return nil }
        return held
    }

    /// Whether the publisher's notes have anything to show (the Show notes tab exists only then).
    private var hasShowNotes: Bool {
        guard let description = episode.episodeDescription else { return false }
        return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Today's description, or the Ultra results in its place, with the description inside them as the show notes. `subject` is
    /// nil unless the store is enabled and the episode has one.
    @ViewBuilder
    private func resultsOrDescription(for subject: UltraSubject?) -> some View {
        if let subject, let result = ultraResults(for: subject) {
            // The length is the held result's own (no further store read), compared with the copy the player has loaded when it is this episode.
            UltraEpisodeResultsView(
                episode: episode, subject: subject, result: result, hasNotes: hasShowNotes,
                // Ultra's own chapters, the sheet's list, listed on All. A press plays as the Chapters sheet's does, and also resumes a
                // loaded, paused episode, as the web's playEpisodeFrom does; neither branch closes the sheet.
                ultraChapters: ultraChapterList,
                chapterTitles: translation.showsTranslation ? translation.chapterTitleOverlay : [:],
                // The chapters thumbs' language, the Chapters sheet's rule: the translation's while translated chapter titles show.
                chapterShownLanguage: translation.showsTranslation && !translation.chapterTitleOverlay.isEmpty ? translation.target : nil,
                chapterStartsEpisode: EpisodeDetailSheetHelper.tapStartsEpisode(isShownEpisodeCurrent: isCurrentlyPlaying, isInEpisodeTransition: playerManager.audioManager.isInEpisodeTransition),
                onPlayChapter: { chapter in
                    if EpisodeDetailSheetHelper.tapStartsEpisode(isShownEpisodeCurrent: isCurrentlyPlaying, isInEpisodeTransition: playerManager.audioManager.isInEpisodeTransition) {
                        startEpisode(at: chapter.startTime)
                    } else {
                        playerManager.seek(to: chapter.startTime)
                        if !playerManager.isPlaying { playerManager.play() }
                    }
                },
                // The language each section is shown in, for its thumbs (per section, as on the web); nil while the originals show.
                shownLanguages: UltraShownLanguages.shown(translation.showsTranslation ? translation.translated?.ultra : nil, in: translation.target),
                approximate: UltraTimelineShift.isShifted(
                    loadedDuration: playerManager.currentDuration, measuredDurationSec: result.measuredDurationSec,
                    loadedMatches: isCurrentlyPlaying)
            ) {
                descriptionSection
            }
        } else {
            descriptionSection
        }
    }

    /// The free example card, directly above the unlock card: drawn for any account once the episode's podcast is one
    /// of the session's showcase podcasts, whether or not Ultra is on, and for nothing else. It is told its lines (which depend on the
    /// account, on whether the episode is known to be ready, and on the listed podcast name) and the About action, and holds no store.
    /// Nothing is sent here: the card is a pure draw, and the reads stay in `loadUltraResults`.
    @ViewBuilder
    private func ultraShowcaseCard(for subject: UltraSubject?) -> some View {
        if let store = ultraStore, let subject, store.isShowcase(feedKey: subject.feedKey) {
            // While the Get started card is on, a note above the card says this podcast is an example.
            // It is drawn from `exampleNoteIsOn`, which the card's `.onAppear` sets once: this body runs on every playback tick while the
            // episode plays, and the Get started record is four `UserDefaults` reads, so it is not read here. The note is told its
            // words through one reference for the same reason (`GetStartedExampleNoteInSheet`): a tick then leaves it alone, and its own
            // reads don't run. The title and Ultra are written into it only when they change.
            if exampleNoteIsOn {
                GetStartedExampleNoteInSheet(input: exampleNoteInput)
            }
            UltraShowcaseCard(lines: UltraShowcaseCopy.lines(hasUltra: store.isEnabled, isReady: store.showcaseEpisodeIsReady(subject),
                                                             title: store.showcaseTitle(feedKey: subject.feedKey)),
                              onAbout: { aboutPodcast() })
                .onChange(of: store.showcaseTitle(feedKey: subject.feedKey)) { _, newTitle in exampleNoteInput.showTitle = newTitle }
                .onChange(of: store.isEnabled) { _, enabled in exampleNoteInput.hasUltra = enabled }
                .onAppear {
                    exampleNoteInput.showTitle = store.showcaseTitle(feedKey: subject.feedKey)
                    exampleNoteInput.hasUltra = store.isEnabled
                    exampleNoteInput.addMyShows = { addMyShows() }
                    exampleNoteIsOn = settings.getStarted.status == .active
                    // Showing the example is the Get started card's "See the Example" step, whichever way the listener got here.
                    settings.markGetStartedSawExample()
                }
        }
    }

    /// The example note's Add My Shows: the sheet closes first, and Add Podcasts opens after the same 0.3 s hop as `aboutPodcast()`, so
    /// the navigation does not land on a sheet still dismissing. The closing-modal route, so that a hidden-destination sheet this page was
    /// opened over closes too, instead of the tab switching behind it.
    ///
    /// A second press while Add Podcasts is still opening does nothing. It would not repeat harmlessly: when Add Podcasts is a hidden
    /// destination, the first call presents it as a sheet, and the second finds it already shown and closes that sheet again.
    private func addMyShows() {
        guard !isOpeningAddMyShows else {
            Self.getStartedLog.debug("⟦GETSTARTED⟧ Add My Shows ignored: Add Podcasts is already opening")
            return
        }
        isOpeningAddMyShows = true
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            navigationState.goClosingModal(to: .addPodcasts)
            isOpeningAddMyShows = false
        }
    }

    /// Opens the episode's podcast: the sheet closes first and the page opens after the metadata link's 0.3 s delay, so the navigation
    /// does not land on a sheet still dismissing. The library page when the podcast is followed, else the preview with Follow.
    ///
    /// The address is read before the sheet closes: a refresh or an unsubscribe can delete the episode in the 0.3 s gap, and reading the
    /// model then is the deleted-model trap (the body guards with `episodeIsGone` for the same reason). A second tap while the page is
    /// still opening does nothing, so the page is not read and presented twice.
    private func aboutPodcast() {
        guard !isOpeningAbout else {
            Self.log.debug("⟦ULTRA⟧ About ignored: the podcast's page is already opening")
            return
        }
        isOpeningAbout = true
        let feedUrl = episode.podcastUrl ?? ""
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            Task {
                await navigationState.openPodcastPage(feedUrl: feedUrl, subscriptions: podcastManager.subscriptions,
                                                      router: .live(podcastManager: podcastManager))
                isOpeningAbout = false
            }
        }
    }

    /// The unlock card, between the action buttons and the chapters row: drawn for an enabled store that is connected and
    /// an episode that has a subject (offline the card draws nothing). The card decides `.hidden` itself, because that needs its
    /// memory of having seen the episode unready; the `.id` on the episode's first key starts that memory afresh for each episode.
    /// Nothing is sent here: the card's button is the only caller of `unlock`, and the reads stay in `loadUltraResults`.
    @ViewBuilder
    private func ultraUnlockCard(for subject: UltraSubject?) -> some View {
        if let store = ultraStore, store.isEnabled, store.isConnected, let subject {
            UltraUnlockCard(subject: subject, durationSec: episode.durationSeconds,
                            feed: ultraCardFeed(for: subject, in: store))
                .id(subject.keys.first?.raw ?? "")
        }
    }

    /// What the card is told about the podcast, as the store decides it (`UltraStore.cardFeed`): the store's read for a library podcast
    /// (nil until it arrives, which keeps the card hidden), else a locally built supported value, so nothing is sent for a browsed
    /// podcast before the tap. In Ultra-only mode a library podcast whose read is withheld is treated as browsed once
    /// the lists have landed, so its episodes can still be unlocked.
    private func ultraCardFeed(for subject: UltraSubject, in store: UltraStore) -> UltraFeedInfo? {
        // This walks the in-memory library on each body pass: no I/O, bounded by the library's size, only for a listener with Ultra, and
        // not the audio engine's hot path. It is not cached because a cached answer would need its own invalidation as the library changes.
        let inLibrary = podcastManager.subscriptions.contains(where: { UltraFeedKey.key($0.url) == subject.feedKey })
        return store.cardFeed(for: subject, inLibrary: inLibrary)
    }

    /// Tells the Ultra store this sheet is on screen (or gone), so a result that lands for its episode is marked opened and never
    /// announced by the banner: the card already says so. The close branch comes first and asks nothing: a sheet whose store went off
    /// while it was open must still remove its token, or that episode would stay silenced when Ultra comes back. The open branch is
    /// behind the flag (`UltraDarkGuardTests.registrationViolations`). Runs on appear and disappear only, never per tick.
    private func registerUltraSheet(open: Bool, for subject: UltraSubject?) {
        guard open else {
            ultraStore?.sheetClosed(token: sheetToken)
            return
        }
        guard let subject, let store = ultraStore, store.isEnabled else {
            Self.log.debug("⟦ULTRA⟧ sheet: not registered (store off or no subject)")
            return
        }
        store.sheetOpened(subject, token: sheetToken)
        store.markOpened(subject)
    }

    /// Changes with the flag, the episode and connectivity: the reads start when Ultra turns on or the network comes back, and
    /// run once more when the episode becomes ready while the sheet is open. It is "off" until `showsResults(for:)` says
    /// yes, so a showcase list that lands after the sheet opened starts the reads; and it carries the flag, so losing Ultra on
    /// a showcase episode runs them again on the showcase path, since `disable()` emptied Ultra's rows. The last term is whether the held
    /// episode is ready. It flips once per readiness (nothing held, available, processing or failed to ready, a cache-hit unlock that
    /// answers ready directly included) and never when the results land, since the state stays ready then. The restart costs one
    /// extra podcast read when the episode's row is unknown at first render, and one per unlock that finishes while the sheet is
    /// open; the results load once (`shouldLoadEpisode` loads them on ready, `loadEpisode` returns at once for held results). It
    /// carries no generation: each answer would restart the reads. Never on a playback tick. In Ultra-only mode it also carries whether
    /// the podcast's states may be read (`mayLookUpFeed`, one set lookup), so a read withheld while the lists were loading runs once they
    /// name the podcast, or once a tap makes it the listener's; with the mode absent that term is always true.
    private func ultraTaskKey(for subject: UltraSubject?) -> String {
        guard let store = ultraStore, let subject, store.showsResults(for: subject) else { return "off" }
        return "\(store.isEnabled)|\(subject.keys.first?.raw ?? "")|\(store.isConnected)|\(store.episode(for: subject)?.state == .ready)|\(store.mayLookUpFeed(feedKey: subject.feedKey))"
    }

    /// Changes only with the read rule, the episode and whether a re-run is pending. Not the generation: each answer would restart
    /// the 15 s wait.
    private func ultraRetryKey(for subject: UltraSubject?) -> String {
        guard let store = ultraStore, let subject, store.showsResults(for: subject),
              store.episode(for: subject)?.topicsRetrying == true else { return "off" }
        return "retrying|\(subject.keys.first?.raw ?? "")"
    }

    /// The reads behind the results, only while the store shows this episode's results (Ultra is on, or
    /// the podcast is a showcase podcast): the podcast's states when the podcast is in the library or is a showcase podcast
    /// (fresh at every open), then the episode's results when the podcast's read or the request list says it is ready. Held results
    /// are not fetched again. Every guard that fires is logged.
    @MainActor
    private func loadUltraResults(for subject: UltraSubject?) async {
        guard let store = ultraStore, let subject, store.showsResults(for: subject), store.isConnected else {
            Self.log.debug("⟦ULTRA⟧ sheet: no reads (store off, no subject or offline)")
            return
        }
        // This task reruns when the episode turns ready while the sheet is open, so a result that lands under the listener's eyes is not
        // "New" afterwards, and a sheet that was already open when Ultra turned on registers now (`onAppear` found no subject). The
        // registration is idempotent through the token, and still marks. Guarded on `isVisible && !Task.isCancelled`: `onDisappear`
        // cancels this task but its synchronous prefix still runs, and a registration after the close would leak the token and silence
        // this episode's notice until relaunch.
        if isVisible && !Task.isCancelled { registerUltraSheet(open: true, for: subject) }
        if podcastManager.subscriptions.contains(where: { UltraFeedKey.key($0.url) == subject.feedKey }) || store.isShowcase(feedKey: subject.feedKey) {
            await store.loadFeed(feedUrl: subject.podcastUrl, fresh: true)
        } else {
            Self.log.debug("⟦ULTRA⟧ sheet: the podcast is not in the library, so its states are not read")
        }
        guard !Task.isCancelled else {
            Self.log.debug("⟦ULTRA⟧ sheet: reads cancelled after the podcast's")
            return
        }
        let request = subject.keys.lazy.compactMap { store.requestIndex[$0] }.first
        guard UltraResultsLayout.shouldLoadEpisode(held: store.episode(for: subject), request: request) else {
            Self.log.debug("⟦ULTRA⟧ sheet: no read of the episode's results (nothing says it is ready)")
            return
        }
        await store.loadEpisode(subject)
    }

    /// While a re-run of the topics is pending (`topicsRetrying`), reads the episode again, never faster than every 15 s, until
    /// the flag goes. Offline or rate limited the read is skipped and the wait goes on. The task ends with the sheet.
    @MainActor
    private func rereadWhileRetrying(for subject: UltraSubject?) async {
        guard let store = ultraStore, let subject, store.showsResults(for: subject) else {
            Self.log.debug("⟦ULTRA⟧ sheet: no re-read (store off or no subject)")
            return
        }
        while !Task.isCancelled, store.episode(for: subject)?.topicsRetrying == true {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, store.showsResults(for: subject) else {
                Self.log.debug("⟦ULTRA⟧ sheet: re-read ended (cancelled or store off)")
                return
            }
            guard store.isConnected, !store.isRateLimited else {
                Self.log.debug("⟦ULTRA⟧ sheet: re-read skipped (offline or rate limited), waiting again")
                continue
            }
            Self.log.debug("⟦ULTRA⟧ sheet: re-reading the episode while a re-run is pending")
            await store.loadEpisode(subject, fresh: true)
        }
    }

    // MARK: - Translation

    /// The language the listener translates into: their pick in Settings, else the device's own.
    private var translationTarget: String {
        TranslationLanguage.target(chosen: settings.translateTargetLanguageRaw)
    }

    /// Changes when the text is ready, the target or Always translate changes, Ultra's results arrive or run again, or the shown chapters
    /// change: each makes the translation worth loading again. A short string and never a digest of the text, since the sheet re-renders
    /// on every playback tick; `ultraShownChapters(for:)` reads the tracked inputs only, so it is safe here.
    private func translationTaskKey(for subject: UltraSubject?) -> String {
        let generation = subject.flatMap { ultraResults(for: $0)?.generation }
        let shown = ultraShownChapters(for: subject)
        return "\(textLoaded)|\(translationTarget)|\(settings.translateAuto)|\(generation.map(String.init) ?? "-")|\(shown.chapters.count)|\(shown.isUltra)"
    }

    /// Hands the page's text to the translation model: what it saved for this episode, and with Always translate on, a new job for an
    /// installed pair. It reads Ultra's results only through `ultraResults(for:)`, which checks the flag first, and sends nothing.
    @MainActor
    private func loadTranslation(for subject: UltraSubject?) async {
        guard textLoaded else {
            Self.translationLog.debug("Translation: not loaded yet — the page is still reading its chapters and notes")
            return
        }
        let shown = ultraShownChapters(for: subject)
        await translation.load(library: podcastManager.translations, ref: TranslationEpisodeRef(episode: episode),
                               source: EpisodeTextSource(episode: episode, chapters: shown.chapters,
                                                         ultra: subject.flatMap { ultraResults(for: $0) }),
                               target: translationTarget, auto: settings.translateAuto)
    }

    /// Turns the model's job into a session configuration: a new pair gets a new configuration, and the same pair is invalidated so
    /// `.translationTask` runs again. The model bumps `requestCount` for each job, Always translate's re-queue included.
    private func startTranslationSession() {
        guard let request = translation.request else {
            Self.translationLog.debug("Translation: no session started — the model has no job waiting")
            return
        }
        let source = request.source.map { Locale.Language(identifier: $0) }
        let target = Locale.Language(identifier: request.target)
        switch EpisodeDetailSheetHelper.configurationStep(
            current: translationConfig.map { EpisodeDetailSheetHelper.LanguagePair(source: $0.source, target: $0.target) },
            wanted: EpisodeDetailSheetHelper.LanguagePair(source: source, target: target)) {
        case .invalidate:
            translationConfig?.invalidate()
        case .replace:
            translationConfig = TranslationSession.Configuration(source: source, target: target)
        }
    }

    /// Opens a link in the show notes only when its scheme is one the web opens; anything else is discarded, and only the
    /// scheme is logged, never the address. One action for the type: the closure captures nothing from a page, and a computed
    /// property would hand the large notes `Text` a new action on every body pass, which runs with each playback tick. The show page's
    /// description opens its links through this same action.
    static let showNotesLinks = OpenURLAction { url in
        guard EpisodeDetailSheetHelper.allowsShowNotesLink(url) else {
            Self.translationLog.debug("Show notes: a link was not opened; its scheme is \(url.scheme ?? "none", privacy: .public)")
            return .discarded
        }
        return .systemAction
    }

    // MARK: - Ultra's chapters (ultra sources)

    /// Changes with the episode and the address of Ultra's chapters file, both read from the tracked inputs: no store read, so it is cheap on
    /// every playback tick. "off" without the flag, a subject or a file.
    private func ultraChaptersKey(for subject: UltraSubject?) -> String {
        guard let subject, let url = chapterSourceInputs.value?.ultraURL else { return "off" }
        return "\(subject.keys.first?.raw ?? "")|\(url)"
    }

    /// Fetches Ultra's chapters file for the address the tracked inputs hold, only while the store shows this episode's results (Ultra is
    /// on, or the podcast is a showcase podcast); with neither, no subject or no address the list is emptied. The file is plain
    /// JSON read by its address, so nothing is sent to Ultra here. Every guard that fires is logged.
    @MainActor
    private func ultraChapters(for subject: UltraSubject?) async {
        guard let store = ultraStore, let subject, store.showsResults(for: subject),
              let url = chapterSourceInputs.value?.ultraURL else {
            Self.log.debug("⟦ULTRA⟧ sheet: no Ultra chapters (store off, no subject or no file)")
            if !ultraChapterList.isEmpty { ultraChapterList = [] }
            return
        }
        let fetched = await ChapterService.shared.fetchUltraChapters(url: url)
        guard !Task.isCancelled, store.showsResults(for: subject) else {
            Self.log.debug("⟦ULTRA⟧ sheet: Ultra chapters dropped (cancelled or store off)")
            return
        }
        ultraChapterList = fetched
    }

    /// Starts the tracked chapter-source inputs for this episode. The closure runs once, and again whenever something it read changes, never
    /// on a playback tick. It reads the read rule first (`showsResults(for:)`: the flag, or the podcast being a showcase podcast) and
    /// answers nil without it (or without a subject), so turning Ultra on or off, or the showcase list changing, recomputes it. A subject
    /// that arrives later (the list landing) restarts the tracking through the body's `onChange` of its identity. This is the one place the
    /// sheet reads the store's source state.
    @MainActor
    private func trackChapterSourceInputs(for subject: UltraSubject?) {
        guard let store = ultraStore else {
            Self.log.debug("⟦ULTRA⟧ sheet: no chapter source inputs (no store)")
            chapterSourceInputs.stop()
            chapterMeasured.stop()
            return
        }
        chapterSourceInputs.track { [weak store] in
            guard let s = store, let subject, s.showsResults(for: subject) else { return nil }
            let settings = s.sourceSettings(kind: .chapters, feedUrl: subject.podcastUrl)
            return TranscriptSourceInputs(episodeChoice: s.sourceChoice(kind: .chapters, subject: subject),
                                          podcastOverride: settings.podcastOverride, global: settings.global,
                                          ultraURL: s.ultraFileURL(kind: .chapters, subject: subject))
        }
        // The length Ultra measured, for the Chapters sheet's approximate-times line. Same rule: the read rule first, then one store read
        // that runs again only when the row changes.
        chapterMeasured.track { [weak store] in
            guard let s = store, let subject, s.showsResults(for: subject) else { return nil }
            return s.ultraMeasuredDurationSec(subject: subject)
        }
    }

    /// The chapters the Chapters sheet shows, whether they are Ultra's (the caveat) and, with two versions, the switch. Reads the tracked
    /// inputs only (no store reader), because the sheet's content is rebuilt on every playback tick. Without the flag, a subject or tracked
    /// inputs the publisher's chapters show as they always did. The switch's `onChoose` holds the pick in the store for the session, a write
    /// that runs on a tap; the tracked inputs then change and the list follows.
    private func ultraShownChapters(for subject: UltraSubject?) -> (chapters: [Chapter], isUltra: Bool, sourceSwitch: UltraSourceSwitchModel?) {
        guard let subject, let inputs = chapterSourceInputs.value else { return (chapters, false, nil) }
        return Self.ultraShownChapters(publisher: chapters, ultra: ultraChapterList, inputs: inputs) { [weak store = ultraStore] pick in
            guard let store else {
                Self.log.debug("⟦ULTRA⟧ sheet: chapters pick dropped (no store)")
                return
            }
            store.chooseSource(kind: .chapters, subject: subject, source: pick)
        }
    }

    /// The rule behind `ultraShownChapters(for:)`, apart from the sheet so it can be tested: the resolver picks the version from the
    /// listener's pick and settings and from which versions have chapters, the switch is offered when both do, and Ultra's hidden chapters
    /// stay out of the list.
    static func ultraShownChapters(publisher: [Chapter], ultra: [Chapter], inputs: TranscriptSourceInputs,
                                   onChoose: @escaping @MainActor (UltraSource) -> Void)
        -> (chapters: [Chapter], isUltra: Bool, sourceSwitch: UltraSourceSwitchModel?) {
        let has = UltraSourceAvailability(ultra: !ultra.isEmpty, publisher: !publisher.isEmpty)
        let resolved = UltraSourceResolver.resolve(kind: .chapters, episodeChoice: inputs.episodeChoice,
                                                   podcastOverride: inputs.podcastOverride, global: inputs.global, has: has)
        let available = UltraSourceResolver.available(has, kind: .chapters)
        let isUltra = resolved == .ultra
        let shown = (isUltra ? ultra : publisher).filter { !$0.isHidden }
        let sourceSwitch = available.count >= 2
            ? UltraSourceSwitchModel(selected: resolved ?? .publisher, available: available, onChoose: onChoose) : nil
        return (shown, isUltra, sourceSwitch)
    }

    // MARK: - Description
    
    private var descriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("About This Episode")
                .font(.headline)
            
            if let description = episode.episodeDescription {
                if let translatedNotes = EpisodeDetailSheetHelper.translatedNotesToDraw(
                    translatedDescription, showsTranslation: translation.showsTranslation,
                    hasNotes: description.contains(where: { !$0.isWhitespace })) {
                    // The translated notes (pre-computed in .task), only while the episode still has notes of its own
                    Text(translatedNotes)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .environment(\.openURL, Self.showNotesLinks)
                } else if let formattedDescription {
                    // Rich HTML rendering (pre-computed in .task)
                    Text(formattedDescription)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .environment(\.openURL, Self.showNotesLinks)
                } else {
                    // Lightweight fallback until .task completes
                    Text(description.strippingHTML())
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                Text("No description available.")
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .italic()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Reusable Action Button

/// The Download tile. A child of the sheet on purpose: an `@Environment` read sees the environment above
/// the view that declares it, so a read in `EpisodeDetailSheet` itself would receive the presenter's
/// `requestDownload` and the cellular question would open behind this sheet. This view sits below the
/// sheet's own `.downloadNetworkPrompt()`, which opens it in front.
private struct DownloadActionButton: View {
    @Environment(\.requestDownload) private var requestDownload
    let isDownloaded: Bool
    let isBusy: Bool
    let isFailed: Bool
    let perform: (DownloadRequestAction) -> Void

    var body: some View {
        ActionButton(
            title: isDownloaded ? "Downloaded" : "Download",
            icon: isDownloaded ? "checkmark.circle.fill" : "arrow.down.circle",
            isBusy: isBusy,
            isFailed: isFailed
        ) { perform(requestDownload) }
    }
}

private struct ActionButton: View {
    let title: LocalizedStringKey
    let icon: String
    /// When true, the icon is replaced by a spinner and the button is disabled
    /// (used by Download to show work is in progress).
    var isBusy: Bool = false
    /// When true, the previous attempt failed (used by Download to show a
    /// distinct failure glyph). The button stays enabled — DownloadManager's
    /// own retry path (`downloadEpisode`, guarded on `status != .failed`)
    /// only re-fires because this state is no longer folded into `isBusy`.
    var isFailed: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                // Fixed height so swapping the icon for a spinner doesn't
                // resize the button and shift the action grid.
                Group {
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else if isFailed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.red)
                    } else {
                        Image(systemName: icon)
                            .font(.title3)
                    }
                }
                .frame(height: 22)
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.gray.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .foregroundStyle(.primary)
        .disabled(isBusy)
        .accessibilityValue(isBusy ? "Downloading" : (isFailed ? "Download failed. Retry" : ""))
    }
}
