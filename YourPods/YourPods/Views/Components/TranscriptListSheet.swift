import SwiftUI
import os
#if os(iOS)
import UIKit
#endif

/// Sheet displaying the transcript for the current episode.
/// Highlights the current segment and allows seeking to any segment start.
/// Includes search to find text within the transcript.
struct TranscriptListSheet: View {
    let transcript: Transcript?
    let episode: TranscriptEpisodeDescriptor?
    let episodeTitle: String
    let podcastTitle: String
    private let currentExportEpisode: @MainActor () -> TranscriptEpisodeDescriptor?
    let currentPosition: TimeInterval
    let onSeek: (TranscriptPresentationRequest?, TranscriptItem) -> Void
    let onDownload: (TranscriptPresentationRequest?) -> Void
    let onDownloadAgain: (TranscriptPresentationRequest?) -> Void
    let onStart: ((TranscriptPresentationRequest, TranscriptItem) -> Void)?

    init(transcript: Transcript?, episode: TranscriptEpisodeDescriptor? = nil,
         episodeTitle: String = "", podcastTitle: String = "",
         currentEpisode: (@MainActor () -> TranscriptEpisodeDescriptor?)? = nil,
         currentPosition: TimeInterval, onSeek: @escaping (TranscriptPresentationRequest?, TranscriptItem) -> Void,
         onDownload: @escaping (TranscriptPresentationRequest?) -> Void = { _ in },
         onDownloadAgain: @escaping (TranscriptPresentationRequest?) -> Void = { _ in },
         onStart: ((TranscriptPresentationRequest, TranscriptItem) -> Void)? = nil) {
        self.transcript = transcript
        self.episode = episode
        self.episodeTitle = episodeTitle.isEmpty ? episode?.episodeTitle ?? "" : episodeTitle
        self.podcastTitle = podcastTitle.isEmpty ? episode?.podcastTitle ?? "" : podcastTitle
        currentExportEpisode = currentEpisode ?? { episode }
        self.currentPosition = currentPosition
        self.onSeek = onSeek
        self.onDownload = onDownload
        self.onDownloadAgain = onDownloadAgain
        self.onStart = onStart
        _access = State(initialValue: Self.makeAccess())
    }

    /// The reader's access. The publisher's transcript and Ultra's JSON file both come through the shared transcript service; Ultra's
    /// file never changes at its address, so its loader asks for the immutable cache. This is the one place either loader is built.
    static func makeAccess() -> TranscriptSourceAccess {
        TranscriptSourceAccess(generator: nil,
            publisherLoader: { await TranscriptService.shared.fetchTranscript(url: $0, type: $1) },
            ultraLoader: { await TranscriptService.shared.fetchTranscript(url: $0, type: "application/json", immutable: true) })
    }

    init(transcript: Transcript?, episode: TranscriptEpisodeDescriptor? = nil,
         episodeTitle: String = "", podcastTitle: String = "",
         currentEpisode: (@MainActor () -> TranscriptEpisodeDescriptor?)? = nil,
         currentPosition: TimeInterval, onSeek: @escaping (TranscriptItem) -> Void,
         onDownload: @escaping () -> Void = {}, onDownloadAgain: @escaping () -> Void = {}) {
        self.init(transcript: transcript, episode: episode, episodeTitle: episodeTitle, podcastTitle: podcastTitle,
                  currentEpisode: currentEpisode, currentPosition: currentPosition,
                  onSeek: { _, item in onSeek(item) },
                  onDownload: { _ in onDownload() },
                  onDownloadAgain: { _ in onDownloadAgain() })
    }
    
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    /// Read only to hand on to the note editor, whose episode link opens the episode page
    /// in its own macOS sheet window.
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.macUnlockSheetHost) private var macUnlockHost
    #if os(iOS)
    @Environment(\.transcriptPowerReader) private var transcriptPowerReader
    @State private var powerState = TranscriptPowerState(isOnBattery: false, isLowPowerMode: false)
    /// Transcript Search presents from this sheet: a root sheet requested while the reader is up queues behind it.
    @State private var showsTranscriptSearch = false
    #endif
    @State private var searchText = ""
    @State private var currentMatchIndex = 0
    /// Indices of transcript items matching the search query. Cached, not
    /// computed: the search reads every line of the transcript, and as a computed
    /// property it ran several times per visible row on every playback tick (this
    /// sheet re-renders twice a second while playing). `refreshMatches` updates it
    /// only when the query or the transcript changes.
    @State private var matchingIndices: [Int] = []
    /// The cue ids of `matchingIndices`, so a render marks rows by id instead of building a set per tick.
    @State private var matchingIDs: Set<UUID> = []
    @State private var searchTask: Task<Void, Never>?
    @State private var timelineCache = TranscriptTimelineCache()
    /// The line Add Note is open on, with the episode it was asked for. One value, so the sheet's content never reads a second
    /// `@State` that was still empty when the sheet first opened (it drew an empty box on the Mac).
    @State private var noteTranscriptItem: TranscriptNoteTarget? = nil
    @State private var access: TranscriptSourceAccess
    /// The live notes on the episode shown that quote part of the transcript, loaded by the keyed task below.
    @State private var episodeNotes: [TranscriptNoteHighlight] = []
    /// Which line each of those notes highlights. Held, not computed: the sheet re-renders twice a second while playing, and the map
    /// is rebuilt only when the notes or the transcript change (`recomputeNoteHighlights`).
    @State private var noteHighlights: [UUID: TranscriptNoteHighlight] = [:]
    /// Bumped when a note sheet closes, so the highlights are read again. A note that sync merges while the reader is open shows
    /// when it is reopened.
    @State private var notesRevision = 0
    @State private var editingNote: Annotation?
    /// What decides which transcript opens: the one-off pick, the podcast's and the global source settings, and Ultra's file address.
    /// This sheet re-renders on every playback tick and the provider reads the store, so the inputs are held here and recomputed only
    /// when one of them changes. `body`, `loadKey` and `selectedSource` read the stored `value`, never the provider.
    @State private var sourceInputs = TrackedValue<TranscriptSourceInputs>()
    /// The length Ultra measured for the episode shown, for the caveat's "times are approximate" sentence. Tracked with the inputs above
    /// and for the same reason: `body` reads the stored `value`, never the provider.
    @State private var ultraMeasured = TrackedValue<Int>()
    /// The target of the thumbs under an Ultra transcript, held like the measured length: computed in the tracking helper, never in body.
    @State private var ultraRatingTarget = TrackedValue<UltraVoteTarget>()
    @State private var exportController: TranscriptExportController?
    @State private var exportWindowID = UUID()
    @State private var exportWindowRevision: UInt64 = 0
    @State private var isExportVisible = false
    @State private var exportPanelID: UUID?
    /// The podcast's own transcript file, fetched by Save Podcast's Transcript File and waiting on its save panel.
    @State private var originalSave: PendingOriginalTranscriptSave?
    @State private var originalSaveFailed = false

    private var episodePresentationRequest: TranscriptPresentationRequest? {
        episode.map(TranscriptPresentationRequest.init)
    }

    /// The listener's one-off pick on the episode shown. The store holds it per episode until relaunch, so the sheet staying open across
    /// an auto-advance never carries it to the next episode: that one starts from the settings again.
    private var selectedSource: UltraSource? { sourceInputs.value?.episodeChoice }

    private var currentPlaybackPresentationRequest: TranscriptPresentationRequest? {
        guard let item = playerManager.audioManager.currentItem,
              let descriptor = TranscriptEpisodeDescriptor(queueItem: item) else { return nil }
        return TranscriptPresentationRequest(descriptor)
    }

    private var accessMatchesEpisode: Bool {
        guard let request = episodePresentationRequest, let key = access.currentKey else { return false }
        return key.episodeID == request.episodeID && key.audioURL == request.audioURL &&
            key.publisherURL == request.transcriptURL && key.publisherType == request.transcriptType
    }

    private var displayedTranscript: Transcript? {
        guard episode != nil else { return transcript }
        guard accessMatchesEpisode else { return nil }
        return access.transcript
    }

    private var hasTranscriptControls: Bool {
        transcriptTools != nil || (accessMatchesEpisode && access.availableSources.count > 1)
            || (episode != nil && transcriptPresentation?.actionOwner != nil)
            || (episode != nil && transcriptPresentation?.transcriptGenerator != nil)
            || (episode != nil && transcriptPresentation?.bootstrapContributesControls == true)
    }

    private var loadKey: TranscriptSourceLoadKey? {
        guard let episode else { return nil }
        return TranscriptSourceLoadKey(episode: episode,
            preferenceRevision: transcriptPresentation?.preferenceRevision ?? 0,
            transcriptRevision: transcriptPresentation?.transcriptGenerator?.transcriptRevision ?? 0,
            generatorAvailable: transcriptPresentation?.transcriptGenerator != nil,
            selectedSource: nil, inputs: sourceInputs.value)
    }

    private static let logger = Logger(subsystem: "com.yourpods", category: "transcript")

    /// Whether a load task whose key was built with `keyed` inputs should stand down because the next update re-keys it.
    ///
    /// The first `body` of an appearance builds the key before `track` has run, so `keyed` is nil. `track` then runs synchronously on
    /// the same appearance, `value` becomes `provider`'s answer, and the very next update builds a different key and replaces the task.
    /// A load started under the first key is cancelled at once, after it has already put a request on the wire. So the first run holds
    /// when its key had no inputs and the provider answers now: the restart that follows is guaranteed.
    ///
    /// `provider` nil keeps a conformer that never answers (a test, a context with no lookup) loading on its first run, because its
    /// key never changes. The guard is deliberately this narrow: a general `fresh != keyed` test would strand the reader when a
    /// recompute returns to the keyed value (A to B to A) and produces no restart.
    static func waitsForTrackedInputs(keyed: TranscriptSourceInputs?, provider: TranscriptSourceInputs?) -> Bool {
        keyed == nil && provider != nil
    }

    /// The players' readers follow the playing episode and never start one; the episode page shows one episode and passes `onStart`.
    private var readerFollowsPlayback: Bool { onStart == nil }

    /// Whether the note editor stays open when the reader's episode changes. The editor edits a note by id and needs no episode, so
    /// a reader that follows playback keeps it open through an auto-advance (closing it would lose the text being typed). A reader
    /// fixed to one episode (the episode page) closes it only when it moves to a different episode than the note's. No episode
    /// (nil) is not a move.
    static func noteEditorSurvivesEpisodeChange(noteEpisodeURL: String, newRequest: TranscriptPresentationRequest?,
                                                readerFollowsPlayback: Bool) -> Bool {
        if readerFollowsPlayback { return true }
        guard let newRequest else { return true }
        return newRequest.audioURL == noteEpisodeURL
    }

    private var readinessEventKey: TranscriptReadinessEventKey? {
        guard let episode else { return nil }
        let generator = transcriptPresentation?.transcriptGenerator
        return TranscriptReadinessEventKey(
            episodeID: episode.id,
            audioURL: episode.audioURL,
            feedLanguage: episode.feedLanguage,
            publisherURL: episode.transcriptURL,
            publisherType: episode.transcriptType,
            downloadRevision: downloadManager.settledDownloadRevision,
            provenanceRevision: downloadManager.settledSourceRevision,
            downloadInitializationRevision: downloadManager.initializationRevision,
            isDownloaded: downloadManager.isDownloaded(episode.id.guid),
            generatorAvailable: generator != nil,
            speechIsAvailable: generator?.speechIsAvailable ?? false,
            activeEpisodeID: transcriptPresentation?.actionOwner?.activeEpisodeID,
            languageRevision: generator?.transcriptRevision ?? 0)
    }
    
    /// The VoiceOver label for one line: when it starts, who says it when the file names a speaker, and the words. The name is spoken
    /// with every line, while it is drawn only where the speaker changes.
    static func cueAccessibilityLabel(time: String, speaker: String?, text: String) -> String {
        if let speaker, !speaker.isEmpty {
            return String(localized: "a11y.transcript.cueWithSpeaker", defaultValue: "\(time), \(speaker): \(text)",
                          comment: "VoiceOver label for one transcript line whose speaker is known. Argument 1 is the timecode it starts at, 2 the speaker's name, 3 the spoken text.")
        }
        return String(localized: "a11y.transcript.cue", defaultValue: "\(time), \(text)",
                      comment: "VoiceOver label for one transcript line. Argument 1 is the timecode it starts at, 2 the spoken text.")
    }

    /// Index of the segment playing at `position`: `start` inclusive, `end`
    /// exclusive, the later segment where two overlap, and `nil` in a gap.
    static func currentIndex(in items: [TranscriptItem], at position: TimeInterval) -> Int? {
        TranscriptTimeline.currentIndex(in: items, at: position)
    }
    
    var body: some View {
        // Computed once per render, not once per row, and without a pass over the transcript: this view
        // re-renders on every playback tick, and the current-segment lookup goes through an index that is
        // rebuilt only when the transcript changes (`TranscriptTimelineIndex`, same rules as
        // `Self.currentIndex`, which the tests hold it to).
        let visibleTranscript = displayedTranscript
        let items = visibleTranscript?.items ?? []
        let currentIndex = timelineCache.currentIndex(in: items, at: currentPosition)
        let currentID = currentIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil }
        let currentMatchID = matchingIndices.indices.contains(currentMatchIndex)
            && items.indices.contains(matchingIndices[currentMatchIndex])
            ? items[matchingIndices[currentMatchIndex]].id : nil
        // What a tap on a line does is decided here, once per render, and handed to each row for its hint: a row that read the
        // player or the checked input itself would do that work per row on every tick. The Button's action still reads them
        // fresh at tap time. A reader without `onStart` (the players') never reads the player here at all.
        let startsOnTap = onStart != nil && accessMatchesEpisode && access.startsEpisodeOnTap(
            playback: currentPlaybackPresentationRequest,
            playbackIsLoading: playerManager.audioManager.isInEpisodeTransition, canStart: true)
        // Whether a line's menu offers Copy Transcript: decided here once per render, as Save Transcript's state is, not per row.
        // The tap decides again (`copyTranscript()`).
        let offersCopyTranscript = TranscriptCopy.action(for: exportController?.availability(for: .markdown)) != nil
        NavigationStack {
            ScrollViewReader { proxy in
                Group {
                    if let visibleTranscript, !visibleTranscript.items.isEmpty {
                        ScrollView {
                            if hasTranscriptControls {
                                transcriptControls(showsExport: true)
                                    .padding()
                            }
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(visibleTranscript.items) { item in
                                    transcriptRow(
                                        item: item,
                                        request: episodePresentationRequest,
                                        isCurrent: item.id == currentID,
                                        isMatch: matchingIDs.contains(item.id),
                                        isCurrentMatch: item.id == currentMatchID,
                                        startsOnTap: startsOnTap,
                                        highlight: noteHighlights[item.id],
                                        offersCopyTranscript: offersCopyTranscript
                                    )
                                    .id(item.id)
                                }
                            }
                            .padding(.horizontal)
                            if accessMatchesEpisode && access.loadedSource == .ultra {
                                UltraCaveatView(times: true, speakers: access.hasSpeakers,
                                                approximate: UltraTimelineShift.isShifted(
                                                    loadedDuration: playerManager.currentDuration,
                                                    measuredDurationSec: ultraMeasured.value,
                                                    loadedMatches: isPlayingThisEpisode))
                                    .padding()
                                // The thumbs that rate this transcript while the server has ratings open. The Ultra transcript is never shown
                                // translated here. The book comes from the provider: a Mac reader window inherits no environment.
                                if let target = ultraRatingTarget.value {
                                    UltraRatingRow(target: target, shownLanguage: nil)
                                        .environment(\.ultraVotes, transcriptPresentation?.ultraVoteBook())
                                        .padding(.horizontal)
                                }
                            }
                        }
                        .onChange(of: currentIndex) { _, newIndex in
                            if searchText.isEmpty, let newIndex, newIndex < visibleTranscript.items.count {
                                proxy.scrollTo(visibleTranscript.items[newIndex].id, anchor: .center, reduceMotion: reduceMotion)
                            }
                        }
                        .onAppear {
                            if let currentIndex, currentIndex < visibleTranscript.items.count {
                                proxy.scrollTo(visibleTranscript.items[currentIndex].id, anchor: .center)
                            }
                        }
                    } else {
                        emptyTranscriptState
                    }
                }
                .onChange(of: currentMatchIndex) { _, _ in scrollToCurrentMatch(proxy: proxy) }
                .onChange(of: searchText) { _, _ in refreshMatches(proxy: proxy, debounced: true) }
                .onChange(of: access.contentRevision) { _, _ in refreshMatches(proxy: proxy) }
                .onChange(of: access.contentRevision) { _, _ in recomputeNoteHighlights() }
                .onChange(of: episodePresentationRequest) { _, newRequest in
                    refreshMatches(proxy: proxy)
                    if let note = editingNote, !Self.noteEditorSurvivesEpisodeChange(
                        noteEpisodeURL: note.episodeUrl, newRequest: newRequest, readerFollowsPlayback: readerFollowsPlayback) {
                        Self.logger.debug("Closed the note editor: the reader moved to another episode")
                        editingNote = nil
                    }
                    guard noteTranscriptItem?.request != newRequest else { return }
                    noteTranscriptItem = nil
                }
            }
            .navigationTitle("Transcript")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .searchable(text: $searchText, prompt: "Search transcript")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
                if let transcriptTools {
                    ToolbarItem(placement: .automatic) {
                        Menu(String(localized: "Transcript Tools", defaultValue: "Transcript Tools")) {
                            Button(String(localized: "Transcript Search", defaultValue: "Transcript Search")) {
                                #if os(iOS)
                                showsTranscriptSearch = true
                                #else
                                transcriptTools.openTranscriptSearch()
                                #endif
                            }
                            .accessibilityHint(TranscriptDeviceCopy.searchQueryHint(.current))
                            #if os(macOS)
                            Button(String(localized: "captions.title", defaultValue: "Live Captions")) {
                                transcriptTools.openLiveCaptions()
                            }
                            #endif
                            Divider()
                            // Markdown with timestamps by default, and the podcast's own file in
                            // whatever format it publishes, saying so. Both are Mac Extras on macOS only.
                            Button(String(localized: "transcript.save.markdown", defaultValue: "Save Transcript…")) {
                                saveTranscript()
                            }
                            .disabled(!canSaveTranscript)
                            .accessibilityHint(String(localized: "transcript.save.markdown.hint",
                                defaultValue: "Saves this transcript as a Markdown file with timestamps."))
                            // An Ultra transcript is never exported: `canSaveTranscript` is false for it, so the item is
                            // disabled, and this says why, as the export controls do.
                            if exportController?.availability(for: .markdown) == .ultraSource {
                                Text(String(localized: "transcript.export.ultraUnavailable",
                                    defaultValue: "Ultra transcripts can't be exported.",
                                    comment: "Shown in place of the transcript export controls while an Ultra transcript is open. Plain text that VoiceOver reads as it is; there is no Mac Extras offer. 'Ultra' is a product name and is not translated."))
                            }
                            if let url = episode?.transcriptURL, !url.isEmpty {
                                Button(String(localized: "transcript.save.original", defaultValue: "Save Podcast’s Transcript File…")) {
                                    saveOriginal(url: url, type: episode?.transcriptType, tools: transcriptTools)
                                }
                                .accessibilityHint(String(localized: "transcript.save.original.note",
                                    defaultValue: "Saves the file exactly as the podcast provides it, in its own format."))
                                Text(String(localized: "transcript.save.original.note",
                                    defaultValue: "Saves the file exactly as the podcast provides it, in its own format."))
                            }
                        }
                        .accessibilityLabel(String(localized: "Transcript Tools", defaultValue: "Transcript Tools"))
                    }
                }
                
                // Match navigation — shown when there are search results
                if !matchingIndices.isEmpty {
                    ToolbarItem(placement: .automatic) {
                        HStack(spacing: 8) {
                            Text("\(currentMatchIndex + 1) of \(matchingIndices.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Match \(currentMatchIndex + 1) of \(matchingIndices.count)")
                            
                            Button {
                                currentMatchIndex = TranscriptSearchHelper.previousMatchIndex(
                                    current: currentMatchIndex,
                                    totalMatches: matchingIndices.count
                                )
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.caption.weight(.semibold))
                            }
                            .accessibilityLabel("Previous match")
                            .macTooltip("Previous match")
                            
                            Button {
                                currentMatchIndex = TranscriptSearchHelper.nextMatchIndex(
                                    current: currentMatchIndex,
                                    totalMatches: matchingIndices.count
                                )
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.semibold))
                            }
                            .accessibilityLabel("Next match")
                            .macTooltip("Next match")
                        }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 450, minHeight: 400)
            #endif
        }
        .background(exportPanel)
        .background(originalSavePanel)
        .background(unlockSheetHost)
        .speechModelQuestion(owner: transcriptPresentation?.actionOwner, surface: .reader)
        .onAppear {
            exportWindowRevision &+= 1
            isExportVisible = true
            if exportController == nil, let transcriptTools { exportController = makeExportController(transcriptTools) }
            // `onDisappear` stopped the tracking and cleared the inputs, and `initial: true` below does not run again for a window that
            // comes back (the Mac reader). Without them a later pick would do nothing.
            if sourceInputs.value == nil { trackSourceInputs() }
            #if os(iOS)
            powerState = transcriptPowerReader.read()
            #endif
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            powerState = transcriptPowerReader.read()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name.NSProcessInfoPowerStateDidChange)
            .receive(on: DispatchQueue.main)) { _ in
            powerState = transcriptPowerReader.read()
        }
        .onChange(of: episodePresentationRequest) { _, _ in
            transcriptPresentation?.actionOwner?.dismissModelQuestion(from: .reader)
        }
        #endif
        .onChange(of: loadKey) { _, _ in exportController?.invalidate() }
        .onChange(of: access.contentRevision) { _, _ in exportController?.invalidate() }
        .onChange(of: transcriptTools?.macUnlockRevision) { _, _ in exportController?.invalidate() }
        .onChange(of: episodePresentationRequest) { _, _ in exportController?.invalidate() }
        .onChange(of: episodePresentationRequest, initial: true) { _, _ in
            // Starts on open and restarts on an auto-advance.
            trackSourceInputs()
        }
        #if os(iOS)
        .sheet(isPresented: $showsTranscriptSearch) {
            TranscriptSearchSheet()
                .environment(playerManager)
                .environment(downloadManager)
        }
        #endif
        // The note editor's host is this view, not the transcript list: the editor edits a note by id and needs no episode, so a reload
        // that empties the list (or an episode change) must not tear it down with `editingNote` still set.
        .sheet(item: $editingNote, onDismiss: { notesRevision &+= 1 }) { note in
            AddEditNoteSheet.editing(note)
                .environment(podcastManager)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $noteTranscriptItem, onDismiss: { notesRevision &+= 1 }) { target in
            let item = target.item
            if target.request == episodePresentationRequest,
               accessMatchesEpisode,
               let displayedEpisode = episode,
               TranscriptPresentationRequest(displayedEpisode) == target.request {
                AddEditNoteSheet(
                    episodeUrl: displayedEpisode.audioURL,
                    podcastUrl: displayedEpisode.id.feedURL,
                    episodeGuid: displayedEpisode.id.guid,
                    timestampSec: item.start,
                    podcastTitle: displayedEpisode.podcastTitle,
                    episodeTitle: displayedEpisode.episodeTitle,
                    artUrl: displayedEpisode.artworkURL,
                    durationSec: displayedEpisode.durationSeconds.map(TimeInterval.init),
                    transcriptUrl: displayedEpisode.transcriptURL,
                    transcriptText: item.text,
                    transcriptStartSec: item.start,
                    transcriptEndSec: item.end
                )
                .environment(podcastManager)
                .environment(playerManager)
                .environment(downloadManager)
                .environment(settings)
                .environment(navigationState)
                .presentationDetents([.medium, .large])
            }
        }
        .task(id: loadKey) { [keyedInputs = sourceInputs.value] in
            guard let episode else { return }
            // `keyedInputs` is what this task's key was built with. A live read here is already the tracked value by the time the body
            // runs, so it could never show that the key is stale.
            if Self.waitsForTrackedInputs(keyed: keyedInputs, provider: transcriptPresentation?.transcriptSourceInputs(for: episode)) {
                Self.logger.debug("Transcript load waits for the tracked source inputs")
                return
            }
            access.setGenerator(transcriptPresentation?.transcriptGenerator)
            let presentation = transcriptPresentation
            access.setSavedRecordLoader { id, source in
                await presentation?.savedRecord(for: id, source: source)
            }
            access.setPublisherRecorder { episode, cues in
                await presentation?.recordOpenedPublisher(episode, cues: cues)
            }
            // Reads Ultra's results when the store holds none, so there is a file to open. This task is its one caller. Loading them
            // changes `loadKey` while this body is still running, so SwiftUI cancels and restarts the task: the check below ends the
            // first run and the second finds the file. That restart is expected; it is not debounced.
            await presentation?.prepareUltraFiles(for: episode)
            guard !Task.isCancelled else { return }
            // Read again, so a file `prepare` just loaded is used without waiting for the key to change.
            let inputs = presentation?.transcriptSourceInputs(for: episode)
            _ = await access.load(episode,
                preferGenerated: transcriptPresentation?.preferGeneratedOnThisMac ?? false,
                preferenceRevision: transcriptPresentation?.preferenceRevision ?? 0,
                transcriptRevision: transcriptPresentation?.transcriptGenerator?.transcriptRevision ?? 0,
                selectedSource: nil, inputs: inputs)
            guard !Task.isCancelled else { return }
            await access.updateReadiness(for: episode)
        }
        .task(id: TranscriptNotesKey(audioURL: episode?.audioURL, revision: notesRevision)) {
            // One keyed read of this episode's notes on open and after a note sheet closes (never in `body`, never per tick).
            episodeNotes = episode.flatMap { podcastManager.annotationService?.transcriptHighlights(episodeUrl: $0.audioURL) } ?? []
            recomputeNoteHighlights()
        }
        .task(id: readinessEventKey) {
            guard let episode, access.currentKey == loadKey, !access.isLoading else { return }
            access.setGenerator(transcriptPresentation?.transcriptGenerator)
            await access.updateReadiness(for: episode)
        }
        .onDisappear {
            searchTask?.cancel()
            isExportVisible = false
            exportWindowRevision &+= 1
            exportController?.invalidate()
            access.invalidate()
            sourceInputs.stop()
            ultraMeasured.stop()
            ultraRatingTarget.stop()
        }
    }

    @ViewBuilder private var exportPanel: some View {
        if let controller = exportController, let presentation = controller.presentation {
            let presentationID = presentation.id
            Color.clear.frame(width: 0, height: 0)
                .fileExporter(isPresented: Binding(get: { exportPanelID == presentationID },
                    set: { if !$0 { exportPanelID = nil } }), document: presentation.document,
                    contentType: TranscriptExportDocument.contentType(for: presentation.format),
                    defaultFilename: String(localized: "Transcript") + "." + presentation.format.fileExtension) { result in
                        controller.complete(presentationID: presentationID, result: result.map { [$0] })
                    }
                .onAppear { exportPanelID = presentationID }
                .onDisappear { if exportPanelID == presentationID { exportPanelID = nil } }
                .id(presentationID)
        }
    }

    /// Starts (or restarts) the tracked source inputs, the tracked measured length and the thumbs' target for the episode shown. The closures
    /// hold the provider and the descriptor, not the view.
    private func trackSourceInputs() {
        sourceInputs.track { [presentation = transcriptPresentation, episode] in
            episode.flatMap { presentation?.transcriptSourceInputs(for: $0) }
        }
        ultraMeasured.track { [presentation = transcriptPresentation, episode] in
            episode.flatMap { presentation?.ultraMeasuredDuration(for: $0) }
        }
        ultraRatingTarget.track { [presentation = transcriptPresentation, episode] in
            episode.flatMap { presentation?.ultraRatingTarget(for: $0) }
        }
    }

    @ViewBuilder private var originalSavePanel: some View {
        if let pending = originalSave {
            let ext = pending.format.fileExtension
            Color.clear.frame(width: 0, height: 0)
                .fileExporter(isPresented: Binding(get: { originalSave?.id == pending.id },
                    set: { if !$0, originalSave?.id == pending.id { originalSave = nil } }),
                    document: pending.document,
                    contentType: TranscriptExportDocument.contentType(forExtension: ext),
                    defaultFilename: String(localized: "Transcript") + "." + ext) { _ in
                        if originalSave?.id == pending.id { originalSave = nil }
                    }
                .id(pending.id)
        }
    }

    /// Save Transcript…: Markdown with timestamps through the same export as the Export Transcript menu.
    private var canSaveTranscript: Bool {
        guard let availability = exportController?.availability(for: .markdown) else { return false }
        return availability == .available || availability == .locked
    }

    private func saveTranscript() {
        guard let exportController else { return }
        guard exportController.availability(for: .markdown) != .locked else { return requestUnlock() }
        Task { await exportController.prepare(as: .markdown) }
    }

    /// Copy Transcript, from a line's menu: decided again at tap time, as Save Transcript is. It copies the lines as the reader
    /// shows them, asks for Mac Extras where Save would, and never copies an Ultra transcript.
    private func copyTranscript() {
        switch TranscriptCopy.action(for: exportController?.availability(for: .markdown)) {
        case .copy:
            Clipboard.copy(TranscriptCopy.text(of: displayedTranscript?.items ?? [], speakers: access.speakerLabels), what: "transcript")
        case .unlock:
            requestUnlock()
        case nil:
            Self.logger.debug("Copy Transcript: no longer offered for this transcript; nothing copied")
        }
    }

    /// Save Podcast's Transcript File…: the host's bytes, fetched fresh, saved under their own format's extension.
    private func saveOriginal(url: String, type: String?, tools: any TranscriptToolsProviding) {
        guard tools.isMacUnlocked else { return requestUnlock() }
        originalSaveFailed = false
        Task {
            guard let file = await TranscriptService.shared.originalFile(url: url, type: type) else {
                originalSaveFailed = true
                return
            }
            originalSave = PendingOriginalTranscriptSave(document: TranscriptExportDocument(payload: file.data),
                                                         format: file.format)
        }
    }

    private func makeExportController(_ tools: any TranscriptToolsProviding) -> TranscriptExportController {
        let access = self.access
        let provider = transcriptPresentation
        let currentEpisode = currentExportEpisode
        let visible = $isExportVisible
        let windowRevision = $exportWindowRevision
        let tracked = sourceInputs
        let windowID = exportWindowID
        return TranscriptExportController(currentContext: { [weak access] in
            var ownership = TranscriptExportOwnership(windowID: windowID)
            ownership.windowRevision = windowRevision.wrappedValue
            ownership.gateRevision = tools.macUnlockRevision
            ownership.sourceRevision = access?.exportSourceRevision ?? 0
            ownership.preferenceRevision = provider?.preferenceRevision ?? 0
            ownership.selectionRevision = access?.contentRevision ?? 0
            var record: TranscriptRecord?
            if let episode = currentEpisode(), let access, !access.isLoading {
                let liveKey = TranscriptSourceLoadKey(episode: episode,
                    preferenceRevision: provider?.preferenceRevision ?? 0,
                    transcriptRevision: provider?.transcriptGenerator?.transcriptRevision ?? 0,
                    generatorAvailable: provider?.transcriptGenerator != nil,
                    selectedSource: nil, inputs: tracked.value)
                if access.currentKey == liveKey, let captured = access.exportRecord,
                   captured.episode.episodeTitle == episode.episodeTitle, captured.episode.podcastTitle == episode.podcastTitle {
                    record = captured
                }
            }
            return .init(ownership: ownership, isVisible: visible.wrappedValue, isUnlocked: tools.isMacUnlocked, record: record,
                         isUltraSource: access?.loadedSource == .ultra)
        }, format: TranscriptExportController.formatSnapshot)
    }
    
    // MARK: - Note highlights

    /// Rebuilds the line-to-note map from the notes and the transcript on screen. Runs when either changes, never from `body`.
    private func recomputeNoteHighlights() {
        let map = TranscriptNoteHighlights.map(items: displayedTranscript?.items ?? [], notes: episodeNotes)
        if map != noteHighlights { noteHighlights = map }
    }

    /// Opens the note's editor. The note is looked up when tapped, so an edit or delete since the highlights were read is seen.
    private func openNote(_ highlight: TranscriptNoteHighlight) {
        guard let note = podcastManager.annotationService?.annotation(id: highlight.annotationId) else {
            Self.logger.debug("Highlighted note \(highlight.annotationId) is gone; nothing to open")
            notesRevision &+= 1
            return
        }
        editingNote = note
    }

    // MARK: - Search
    
    /// Re-runs the search. Resets to the first match only when the results
    /// changed, so a keystroke that keeps the same matches keeps your place.
    ///
    /// The pass runs off the main actor and a newer request cancels it (transcripts-6); typing is
    /// debounced so a burst of keystrokes searches once.
    private func refreshMatches(proxy: ScrollViewProxy, debounced: Bool = false) {
        searchTask?.cancel()
        searchTask = nil
        guard let transcript = displayedTranscript else {
            applyMatches([], proxy: proxy)
            return
        }
        let query = searchText
        guard query.count >= TranscriptSearchHelper.minimumQueryLength else {
            applyMatches([], proxy: proxy)
            return
        }
        searchTask = Task { @MainActor in
            if debounced {
                try? await Task.sleep(for: TranscriptSearchHelper.debounce)
                guard !Task.isCancelled else { return }
            }
            guard let found = await TranscriptSearchHelper.findMatchesOffMain(query: query, in: transcript),
                  !Task.isCancelled else { return }
            applyMatches(found, proxy: proxy)
        }
    }

    private func applyMatches(_ newMatches: [Int], proxy: ScrollViewProxy) {
        guard let transcript = displayedTranscript else {
            matchingIndices = []
            matchingIDs = []
            currentMatchIndex = 0
            return
        }
        guard newMatches != matchingIndices else { return }
        matchingIndices = newMatches
        matchingIDs = Set(newMatches.compactMap { transcript.items.indices.contains($0) ? transcript.items[$0].id : nil })
        currentMatchIndex = 0
        if !newMatches.isEmpty {
            scrollToCurrentMatch(proxy: proxy)
        }
    }

    // MARK: - Scroll to Match
    
    private func scrollToCurrentMatch(proxy: ScrollViewProxy) {
        guard !matchingIndices.isEmpty,
              currentMatchIndex < matchingIndices.count else { return }
        let itemIndex = matchingIndices[currentMatchIndex]
        guard let transcript = displayedTranscript, itemIndex < transcript.items.count else { return }
        proxy.scrollTo(transcript.items[itemIndex].id, anchor: .center, reduceMotion: reduceMotion)
    }

    @ViewBuilder
    private var emptyTranscriptState: some View {
        VStack(spacing: 12) {
            if access.isLoading && accessMatchesEpisode {
                ProgressView()
                    .accessibilityLabel(String(localized: "transcription.loading", defaultValue: "Loading transcript"))
            } else {
                switch episode.map({ TranscriptEmptyHeadline.make(transcriptURL: $0.transcriptURL) }) ?? .noneYet {
                case .notSuppliedByPodcast:
                    Text(String(localized: "transcript.empty.notSupplied", defaultValue: "Transcript Not Supplied by Podcast",
                                comment: "Headline of the transcript screen when the podcast's feed offers no transcript for this episode."))
                        .font(.headline)
                case .noneYet:
                    Text(String(localized: "No Transcript Yet", defaultValue: "No Transcript Yet"))
                        .font(.headline)
                }
                // Nothing to export yet, so no Mac Extras export caption either.
                transcriptControls(showsExport: false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    /// Whether the audio the player has loaded is this episode's: what the timing notice and the "times are approximate" sentence ask.
    private var isPlayingThisEpisode: Bool {
        currentPlaybackPresentationRequest.map {
            episodePresentationRequest?.hasSamePlaybackSource(as: $0) ?? false
        } ?? false
    }

    /// The note under a generated transcript's controls about seeking (transcripts-3).
    private func timingNotice(for episode: TranscriptEpisodeDescriptor) -> TranscriptTimingNotice {
        TranscriptTimingNotice.notice(
            loadedSource: access.loadedSource,
            recordedInput: access.loadedRecord?.inputSource,
            isPlayingThisEpisode: isPlayingThisEpisode,
            currentInput: transcriptPresentation?.checkedInputSource(
                for: episode, currentItem: playerManager.audioManager.currentItem))
    }

    @ViewBuilder
    private func transcriptControls(showsExport: Bool) -> some View {
        VStack(spacing: 10) {
            if originalSaveFailed {
                Text(String(localized: "transcript.save.original.failed",
                    defaultValue: "The podcast’s transcript file could not be downloaded. Try again later."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if showsExport, transcriptTools != nil, let exportController {
                TranscriptExportControls(controller: exportController, requestMacUnlock: { requestUnlock() })
            }
            if accessMatchesEpisode, let episode {
                switch timingNotice(for: episode) {
                case .audioChanged:
                    Text(String(localized: "transcript.reader.timingChanged",
                        defaultValue: "The downloaded audio has changed. This saved transcript remains readable, but its timings cannot be used to seek."))
                        .foregroundStyle(.secondary)
                case .needsDownloadedPlayback:
                    Text(String(localized: "transcript.reader.timingNeedsDownload",
                        defaultValue: "Seeking from this transcript needs the episode to play from its download.",
                        comment: "Shown under a transcript generated on this Mac while its episode is playing from the stream instead of the downloaded file. The transcript's timings only match the downloaded audio, so lines cannot be used to seek."))
                        .foregroundStyle(.secondary)
                case .none:
                    EmptyView()
                }
            }
            if accessMatchesEpisode, let episode, let owner = transcriptPresentation?.actionOwner,
               let generator = transcriptPresentation?.transcriptGenerator {
                if owner.activeEpisodeID == episode.id {
                    TranscriptGenerationProgressRow(progress: generator.generationProgress, reduceMotion: reduceMotion)
                    // Say that the sheet can be closed: the job is app-owned and keeps going.
                    Text(String(localized: "transcript.generating.canClose",
                                defaultValue: "You can close this. Transcription keeps going, and Settings › Transcription shows its progress.",
                                comment: "Under the transcription progress bar on the Mac transcript screen. 'Settings › Transcription' names the app's own Settings pane: use the catalog's translations of Settings and Transcription."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(String(localized: "Cancel Transcription", defaultValue: "Cancel Transcription"), role: .destructive) {
                        owner.cancel(episodeID: episode.id)
                    }
                    .accessibilityLabel(String(localized: "Cancel Transcription", defaultValue: "Cancel Transcription"))
                    .accessibilityHint(String(localized: "a11y.transcript.cancel",
                                               defaultValue: "Cancel transcript generation for this episode."))
                } else if owner.activeEpisodeID != nil {
                    Text(String(localized: "Another Transcript Is Being Generated", defaultValue: "Another Transcript Is Being Generated"))
                } else if owner.lastError != nil, owner.lastAttemptedEpisode?.id == episode.id {
                    Text(String(localized: "Transcription Failed", defaultValue: "Transcription Failed"))
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Try Again")) {
                        owner.request(episode, from: .reader)
                    }
                    .accessibilityLabel(String(localized: "Try Again"))
                    .accessibilityHint(String(localized: "a11y.transcript.generate",
                                               defaultValue: "Generate a transcript from this downloaded episode."))
                } else if displayedTranscript == nil || !access.availableSources.contains(.generatedOnThisMac) {
                    readinessActions(owner: owner, episode: episode)
                }
            } else if episode != nil, let presentation = transcriptPresentation, presentation.showsGeneratorPreparation {
                if let failure = presentation.bootstrapFailure {
                    Text(failure).foregroundStyle(.secondary)
                    Button(String(localized: "Try Again")) {
                        Task { await presentation.bootstrapIfNeeded() }
                    }
                    .accessibilityLabel(String(localized: "Try Again"))
                    .accessibilityHint(String(localized: "a11y.transcript.retry",
                                               defaultValue: "Try again to prepare transcript generation."))
                } else if presentation.isBootstrapping {
                    ProgressView(String(localized: "transcription.preparing", defaultValue: "Preparing transcription…"))
                }
            }
            sourcePicker
        }
    }

    /// A locked entry point's request for Mac Unlock. It presents from inside this sheet when the app has
    /// given it a host, because a root-level sheet requested while this one is attached queues behind it:
    /// the tap looks dead, and the presenter stays occupied until this sheet closes. Without a host it
    /// falls back to the app-level callback, as before.
    private func requestUnlock() {
        if let host = macUnlockHost,
           let context = TranscriptUnlockRouting.requestedContext(sheetHostAvailable: true) {
            host.presenter.requestMacUnlock(from: context)
        } else {
            transcriptTools?.requestMacUnlock()
        }
    }

    @ViewBuilder private var unlockSheetHost: some View {
        if let host = macUnlockHost {
            Color.clear.frame(width: 0, height: 0)
                .macUnlockSheet(context: .transcriptSheet, presenter: host.presenter, purchases: host.purchases, entitlements: host.entitlements)
        }
    }

    @ViewBuilder
    private func readinessActions(owner: TranscriptGenerationActionOwner,
                                   episode: TranscriptEpisodeDescriptor) -> some View {
        switch access.readiness {
        case .some(.ready):
            VStack(spacing: 6) {
                Text(TranscriptDeviceCopy.generateToStart(.current))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(String(localized: "Generate Transcript", defaultValue: "Generate Transcript")) {
                    owner.request(episode, from: .reader)
                }
                .accessibilityLabel(String(localized: "Generate Transcript", defaultValue: "Generate Transcript"))
                .accessibilityHint(String(localized: "a11y.transcript.generate",
                                           defaultValue: "Generate a transcript from this downloaded episode."))
                #if os(iOS)
                if TranscriptPowerNotePolicy.showsBesideGenerate(device: .current, power: powerState) {
                    Text(TranscriptDeviceCopy.powerNote(.current))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                #endif
            }
        case .some(.downloadRequired):
            VStack(spacing: 6) {
                Text(TranscriptDeviceCopy.downloadToStart(.current))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                TranscriptDownloadButton(guid: episode.id.guid) { onDownload(TranscriptPresentationRequest(episode)) }
            }
        case .some(.downloadSourceMismatch):
            VStack(spacing: 6) {
                Text(String(localized: "Episode Download Changed", defaultValue: "The downloaded audio has changed for this episode."))
                Button(String(localized: "Download Episode Again", defaultValue: "Download Episode Again")) {
                    onDownloadAgain(TranscriptPresentationRequest(episode))
                }
                    .accessibilityLabel(String(localized: "Download Episode Again", defaultValue: "Download Episode Again"))
                    .accessibilityHint(String(localized: "a11y.transcript.downloadAgain",
                                               defaultValue: "Download this episode again, replacing its saved audio."))
            }
        case .some(.downloadSourceConflict):
            Text(String(localized: "Episode Download Belongs to Another Podcast", defaultValue: "The downloaded audio belongs to another podcast."))
        case .some(.missingFeedLanguage):
            Text(String(localized: "Transcript Language Required"))
        case .some(.unsupportedLanguage):
            Text(String(localized: "Transcript Language Not Supported"))
        case .some(.speechUnavailable):
            Text(String(localized: "Speech Recognition Is Unavailable"))
        case .some(.busy), .some(.installingLanguageAsset):
            Text(String(localized: "Preparing Speech Recognition", defaultValue: "Preparing Speech Recognition"))
        case .none:
            EmptyView()
        }
    }

    /// The sources the picker can offer, in the order it lists them.
    private static let sourceOrder: [TranscriptReaderSource] = [.ultra, .publisher, .generatedOnThisMac]

    @ViewBuilder
    private var sourcePicker: some View {
        if accessMatchesEpisode, access.availableSources.count > 1 {
            Picker(String(localized: "Transcript Source", defaultValue: "Transcript Source"),
                   selection: Binding(get: { access.loadedSource }, set: { pick in
                       guard let pick, let episode, pick.ultraSource != selectedSource else { return }
                       // The store holds the pick for this episode until relaunch. It writes no setting; the tracked inputs change,
                       // and the new key reloads the transcript.
                       transcriptPresentation?.chooseUltraSource(pick.ultraSource, kind: .transcript, for: episode)
                       access.invalidate()
                       exportController?.invalidate()
                   })) {
                ForEach(Self.sourceOrder.filter { access.availableSources.contains($0) }, id: \.self) { source in
                    switch source {
                    case .ultra:
                        Text(String(localized: "ultra.source.ultra", defaultValue: "Ultra",
                                    comment: "Picker option for the transcript made by Ultra, beside From Podcast and Generated on This Mac. 'Ultra' is a product name and is not translated."))
                            .tag(Optional(source))
                    case .publisher:
                        Text(String(localized: "From Podcast", defaultValue: "From Podcast"))
                            .tag(Optional(source))
                    case .generatedOnThisMac:
                        Text(TranscriptDeviceCopy.generatedSource(.current))
                            .tag(Optional(source))
                    }
                }
            }
            .accessibilityLabel(String(localized: "Transcript Source", defaultValue: "Transcript Source"))
            .accessibilityValue(String(localized: "a11y.transcript.source",
                                       defaultValue: "Transcript source: \(access.loadedSource == .ultra ? String(localized: "ultra.source.ultra") : access.loadedSource == .generatedOnThisMac ? TranscriptDeviceCopy.generatedSource(.current) : String(localized: "From Podcast"))."))
            .accessibilityHint(access.availableSources.contains(.ultra) ? "a11y.transcript.source.hintUltra" : "a11y.transcript.source.hint")
        }
    }
    
    // MARK: - Transcript Row

    /// The row's horizontal layout, shared with the note button so its text lines up under the line's words.
    private static let timestampColumnWidth: CGFloat = 50
    private static let timestampGap: CGFloat = 10
    private static let rowInset: CGFloat = 8
    private static let noteLeadingInset: CGFloat = rowInset + timestampColumnWidth + timestampGap

    @ViewBuilder
    private func transcriptRow(item: TranscriptItem, request: TranscriptPresentationRequest?,
                               isCurrent: Bool, isMatch: Bool, isCurrentMatch: Bool, startsOnTap: Bool,
                               highlight: TranscriptNoteHighlight?, offersCopyTranscript: Bool) -> some View {
        let noteTint = highlight.map { TranscriptNoteHighlights.tint(for: $0.colorName) }
        // The note button is the line Button's sibling, not part of it: the line keeps its own label, hint and tap.
        VStack(alignment: .leading, spacing: 0) {
        Button {
            guard let request, accessMatchesEpisode else { return }
            switch access.tapAction(
                cue: TranscriptCue(item: item), playback: currentPlaybackPresentationRequest,
                currentInput: episode.flatMap { transcriptPresentation?.checkedInputSource(
                    for: $0, currentItem: playerManager.audioManager.currentItem) },
                playbackIsLoading: playerManager.audioManager.isInEpisodeTransition, canStart: onStart != nil) {
            case .seek: onSeek(request, item)
            case .start: onStart?(request, item)
            case .none: return
            }
        } label: {
            HStack(alignment: .top, spacing: Self.timestampGap) {
                Text(formatTime(item.start))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                    .frame(width: Self.timestampColumnWidth, alignment: .trailing)
                
                VStack(alignment: .leading, spacing: 2) {
                    if let name = access.speakerLabels[item.id] {
                        Text(name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(item.text)
                        .font(.subheadline)
                        .foregroundStyle(foregroundColor(isCurrent: isCurrent, isMatch: isMatch, isCurrentMatch: isCurrentMatch))
                        .fontWeight(isCurrent || isCurrentMatch ? .semibold : .regular)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, Self.rowInset)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(backgroundColor(isCurrent: isCurrent, isMatch: isMatch, isCurrentMatch: isCurrentMatch, noteTint: noteTint))
            )
            .overlay(alignment: .leading) {
                if let noteTint {
                    RoundedRectangle(cornerRadius: 1.5).fill(noteTint).frame(width: 3)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                guard let request = episodePresentationRequest,
                      accessMatchesEpisode else { return }
                noteTranscriptItem = TranscriptNoteTarget(item: item, request: request)
            } label: {
                Label("Add Note", systemImage: "note.text.badge.plus")
            }
            if let highlight {
                Button {
                    openNote(highlight)
                } label: {
                    Label("Edit Note", systemImage: "square.and.pencil")
                }
            }
            // The line stays a Button so a tap still jumps; copying lives here instead (selectable text, 2026-12-06).
            Button {
                Clipboard.copy(item.text, what: "transcript line")
            } label: {
                Label(String(localized: "transcript.copyLine", defaultValue: "Copy Line",
                             comment: "Context menu item on one line of an episode's transcript. Copies that line's words to the clipboard."),
                      systemImage: "doc.on.doc")
            }
            if offersCopyTranscript {
                Button {
                    copyTranscript()
                } label: {
                    Label(String(localized: "transcript.copyTranscript", defaultValue: "Copy Transcript",
                                 comment: "Context menu item on a line of an episode's transcript. Copies the whole transcript, every line, to the clipboard."),
                          systemImage: "doc.on.clipboard")
                }
                .accessibilityHint(String(localized: "transcript.copyTranscript.hint", defaultValue: "Copies every line, without timestamps.",
                                                  comment: "VoiceOver hint for Copy Transcript, a context menu item on a transcript line. The copy has no timestamps; Save Transcript is the way to get them."))
            }
        }
        .accessibilityLabel(Self.cueAccessibilityLabel(time: formatTime(item.start), speaker: item.speaker, text: item.text))
        #if os(macOS)
        .accessibilityHint(startsOnTap ? (isCurrentMatch ? "a11y.transcript.cue.start.currentMatchHint" : isMatch ? "a11y.transcript.cue.start.matchHint" : "a11y.transcript.cue.start.hint") : (isCurrentMatch ? "Current search match. Jumps to this point in the episode." : isMatch ? "Search match. Jumps to this point in the episode." : "Jumps to this point in the episode."))
        #else
        .accessibilityHint(startsOnTap ? (isCurrentMatch ? "a11y.transcript.cue.start.currentMatchHint" : isMatch ? "a11y.transcript.cue.start.matchHint" : "a11y.transcript.cue.start.hint") : (isCurrentMatch ? "Current search match. Double tap to seek." : isMatch ? "Search match. Double tap to seek." : "Double tap to seek."))
        #endif
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityValue(highlight != nil ? "a11y.transcript.cue.hasNote" : "")
        if let highlight {
            noteButton(highlight, tint: noteTint ?? .purple)
        }
        }
    }

    /// The start of a highlighted line's note, under the line. Tapping it opens the note's editor.
    private func noteButton(_ highlight: TranscriptNoteHighlight, tint: Color) -> some View {
        Button {
            openNote(highlight)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "note.text")
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(TranscriptNoteHighlights.excerpt(highlight.noteText))
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            // Under the line's words: past the timestamp column and the gap, plus the row's own inset.
            .padding(.leading, Self.noteLeadingInset)
            .padding(.trailing, Self.rowInset)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "a11y.transcript.note", defaultValue: "Note: \(highlight.noteText)",
                                   comment: "VoiceOver label of the button under a highlighted transcript line. Argument 1 is the full text of the note."))
        .accessibilityHint("a11y.transcript.note.hint")
    }
    
    // MARK: - Row Colors
    
    private func foregroundColor(isCurrent: Bool, isMatch: Bool, isCurrentMatch: Bool) -> Color {
        if isCurrentMatch { return .orange }
        if isMatch { return .orange.opacity(0.8) }
        if isCurrent { return .accentColor }
        return .primary
    }
    
    /// The search and current-line fills win over a note's tint.
    private func backgroundColor(isCurrent: Bool, isMatch: Bool, isCurrentMatch: Bool, noteTint: Color?) -> Color {
        if isCurrentMatch { return .orange.opacity(0.15) }
        if isMatch { return .orange.opacity(0.06) }
        if isCurrent { return .accentColor.opacity(0.08) }
        return noteTint?.opacity(0.08) ?? .clear
    }
    
    private func formatTime(_ seconds: Double) -> String {
        DurationFormatting.timestamp(seconds)
    }
}

/// What the transcript sheet needs to present Mac Unlock from inside itself.
///
/// A root-level sheet requested while a descendant's sheet is attached is queued behind it: it appears only
/// after the transcript sheet closes, the tap looks dead, and the presenter stays occupied (blocking the
/// Settings and menu-bar requests) until then. A `.sheet` attached inside the transcript sheet presents at once.
struct MacUnlockSheetHost {
    let presenter: MacUnlockPresenter
    let purchases: any MacUnlockPurchaseProviding
    /// The Mac Extras sheet shows sync status beside the purchase; a Mac sheet inherits no environment.
    let entitlements: EntitlementStore
}

private struct MacUnlockSheetHostKey: EnvironmentKey {
    static var defaultValue: MacUnlockSheetHost? { nil }
}

extension EnvironmentValues {
    /// Seeded at the Mac main window and passed on by the views that present the transcript sheet. `nil`
    /// elsewhere, including on iOS, which has no Mac Unlock.
    var macUnlockSheetHost: MacUnlockSheetHost? {
        get { self[MacUnlockSheetHostKey.self] }
        set { self[MacUnlockSheetHostKey.self] = newValue }
    }
}

/// Which Mac Unlock presentation a locked entry point inside the transcript sheet asks for.
enum TranscriptUnlockRouting {
    /// The sheet's own context when it can host one; `nil` means ask the app-level callback instead.
    static func requestedContext(sheetHostAvailable: Bool) -> MacUnlockPresentationContext? {
        sheetHostAvailable ? .transcriptSheet : nil
    }
}

/// A transcription under way: a waveform that moves while the work starts up, then a bar that fills with the audio
/// transcribed so far and, once it can be measured, the time left (the bar bounced back and forth
/// until real progress began).
struct TranscriptGenerationProgressRow: View {
    let progress: TranscriptGenerationProgress?
    /// The caller's Reduce Motion: the waveform holds still when it is on.
    let reduceMotion: Bool

    var body: some View {
        if let progress, let fraction = progress.fractionCompleted {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: fraction)
                    .accessibilityLabel(progress.localizedAccessibilityDescription)
                HStack {
                    Text(progress.localizedPhaseDescription)
                    Spacer()
                    if let left = progress.estimatedSecondsRemaining {
                        Text(DurationFormatting.remaining(left))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .symbolEffect(.variableColor.iterative,
                                  isActive: MotionPreference.allowsLoopingEffects(reduceMotion: reduceMotion))
                    .accessibilityHidden(true)
                Text(progress?.localizedPhaseDescription
                     ?? String(localized: "Generating Transcript", defaultValue: "Generating Transcript"))
            }
        }
    }
}

/// A fetched podcast transcript file waiting on its save panel.
private struct PendingOriginalTranscriptSave: Identifiable {
    let id = UUID()
    let document: TranscriptExportDocument
    let format: TranscriptFormat
}

/// The Download control under the "transcribe on your Mac" note. It reads the download itself, so the ring moves
/// with every progress tick without the sheet re-reading readiness.
private struct TranscriptDownloadButton: View {
    @Environment(DownloadManager.self) private var downloadManager
    let guid: String
    let action: () -> Void

    var body: some View {
        switch TranscriptDownloadControl.make(downloadManager.activeDownloads[guid]) {
        case .button:
            Button(String(localized: "Download"), action: action)
                .accessibilityLabel(String(localized: "Download"))
                .accessibilityHint(String(localized: "a11y.transcript.download",
                                           defaultValue: "Download the episode to generate its transcript."))
        case .progress(let fraction):
            // One element: VoiceOver reads "Downloading" with the ring's own percentage.
            HStack(spacing: 8) {
                if let fraction {
                    ProgressView(value: fraction).progressViewStyle(.circular)
                } else {
                    ProgressView().progressViewStyle(.circular)
                }
                Text(String(localized: "Downloading"))
                    .foregroundStyle(.secondary)
            }
            .controlSize(.small)
            .accessibilityElement(children: .combine)
        }
    }
}

/// What the transcript screen says when it has no transcript to show.
enum TranscriptEmptyHeadline: Equatable {
    /// The feed names no transcript for this episode.
    case notSuppliedByPodcast
    /// The feed names one, and it isn't here yet.
    case noneYet

    static func make(transcriptURL: String?) -> TranscriptEmptyHeadline {
        (transcriptURL ?? "").isEmpty ? .notSuppliedByPodcast : .noneYet
    }
}

/// The Download control on the transcript screen: a button, then a ring that fills as the episode downloads.
enum TranscriptDownloadControl: Equatable {
    case button
    /// How far the download has got; `nil` while there is nothing to measure yet.
    case progress(Double?)

    /// A failed attempt offers the button again; a finished one stays a full ring until readiness moves on.
    static func make(_ task: DownloadTask?) -> TranscriptDownloadControl {
        guard let task, task.status != .failed else { return .button }
        if task.status == .completed { return .progress(1) }
        return .progress(task.bytesExpected > 0 ? task.progress : nil)
    }
}

/// What the reader's notes task reloads on: the episode shown, and a count bumped when a note sheet closes.
private struct TranscriptNotesKey: Hashable {
    let audioURL: String?
    let revision: Int
}

/// A transcript line Add Note was asked for, and the episode it belongs to.
struct TranscriptNoteTarget: Identifiable {
    let item: TranscriptItem
    let request: TranscriptPresentationRequest
    var id: UUID { item.id }
}
