import SwiftUI
import os

/// Sheet displaying the chapter list for the current episode.
/// Highlights the current chapter and allows seeking to any chapter start.
struct ChapterListSheet: View {
    let chapters: [Chapter]
    let currentPosition: TimeInterval
    /// The Ultra / Publisher switch, drawn above the list when it has two or more versions to pick between. Nil for a listener without Ultra,
    /// and whenever only one version exists. Declared before `onSeek`, with a default, so every existing call site compiles unchanged.
    var sourceSwitch: UltraSourceSwitchModel? = nil
    /// The caveat that ends the list while Ultra's chapters are the ones shown (their times can be a few seconds off where ads are
    /// inserted). The caller says when: this sheet consults no store.
    var ultraCaveat: UltraCaveatView? = nil
    /// The thumbs that rate Ultra's chapters, drawn after the caveat. The caller says when: this sheet consults no store.
    var ultraRating: UltraRatingRow? = nil
    /// Whether a tap on a row starts the shown episode instead of seeking the playing one. The episode page says so when its
    /// episode is not the loaded one; the players, whose chapters are always the playing episode's, leave it off.
    var tapStartsEpisode = false
    /// The episode the chapters belong to, for a note added from a row. Without it the note belongs to the playing item, which
    /// is right for the players and wrong for any other episode's page.
    var noteEpisode: TranscriptEpisodeDescriptor? = nil
    /// Display-only titles by start. Notes and seeking always use the chapter's own title.
    var titleOverlay: [Double: String] = [:]
    let onSeek: (Chapter) -> Void
    
    @Environment(\.dismiss) private var dismiss
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager
    /// Read only to hand on to the note editor, whose episode link opens the episode page
    /// in its own macOS sheet window.
    @Environment(DownloadManager.self) private var downloadManager
    @Environment(SettingsManager.self) private var settings
    @Environment(NavigationState.self) private var navigationState
    @State private var noteChapter: Chapter? = nil
    private static let logger = Logger(subsystem: "com.yourpods", category: "player")
    
    /// Index of the chapter currently playing.
    private var currentIndex: Int? {
        chapters.lastIndex(where: { $0.startTime <= currentPosition })
    }
    
    /// Whether any row's artwork slot should be reserved at all. Checked
    /// once per `body` evaluation (below), not per row: reading it from
    /// inside `chapterRow`/`chapterImage` instead would re-scan the whole
    /// `chapters` array once per row, turning one O(n) scan into O(n²).
    ///
    /// Checks raw `Chapter` fields rather than `ChapterArtworkView.
    /// source(for:)` deliberately — `source(for:)` calls
    /// `ChapterArtworkStore.image(forKey:)`, the same synchronous
    /// disk-touching store lookup `ChapterArtworkView` moved off its own
    /// `body` path (see its doc comments) to avoid repeating it on every
    /// re-evaluation. Calling it here, once per chapter, on every
    /// `ChapterListSheet` body evaluation (which happens on every
    /// position-tick while this sheet is open, since `currentIndex` reads
    /// `currentPosition`) would reintroduce that same class of cost, just
    /// relocated up a level. A metadata-only check — does this chapter have
    /// *any* image field set — is sufficient for a layout decision and
    /// never touches the cache or disk.
    ///
    /// Not `private`, and `static`: it reads no instance state (only its
    /// `chapters` parameter), and `ChapterArtworkViewTests` exercises it
    /// directly with literal chapter arrays to pin the layout decision
    /// without needing to render `ChapterListSheet` itself (which would
    /// need `PodcastManager`/`PlayerManager` injected — see the wiring
    /// tests' doc comment).
    static func anyChapterHasArt(in chapters: [Chapter]) -> Bool {
        chapters.contains { $0.embeddedImageKey != nil || !($0.img ?? "").isEmpty }
    }

    var body: some View {
        // Computed once here, not inside chapterRow/chapterImage — see
        // anyChapterHasArt's doc comment. `current` likewise: read per row, the
        // `currentIndex` scan ran once per chapter on every playback tick.
        let showsArtSlot = Self.anyChapterHasArt(in: chapters)
        let current = currentIndex
        NavigationStack {
            List {
                if let sourceSwitch, sourceSwitch.available.count >= 2 {
                    UltraSourceSwitch(model: sourceSwitch)
                        .listRowSeparator(.hidden)
                }
                // `id: \.offset`, not `\.element.id` — `Chapter.id` is
                // `startTime`, and two chapters can legitimately share a
                // start time (the extractor has an explicit tie-break for
                // this case; see ChapterCoordinatorTests
                // .test_currentIndex_tieBreaksTowardLaterDeclaredChapter_whenStartTimesMatch).
                // Equal-`id` rows collide as ForEach identities. The array
                // index is unique per render and carries no other meaning,
                // so it's a safe substitute here.
                ForEach(Array(chapters.enumerated()), id: \.offset) { index, chapter in
                    chapterRow(chapter: chapter, isCurrent: index == current, showsArtSlot: showsArtSlot)
                }
                if let ultraCaveat {
                    ultraCaveat
                        .listRowSeparator(.hidden)
                }
                if let ultraRating {
                    ultraRating
                        .listRowSeparator(.hidden)
                }
            }
            .navigationTitle("Chapters")
            #if os(iOS)
            .inlineNavigationBarTitle()
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
            #if os(macOS)
            .frame(minWidth: 450, minHeight: 400)
            #endif
        }
        .sheet(item: $noteChapter) { chapter in
            Group {
                if let shown = noteEpisode {
                    noteSheet(chapter: chapter, episodeUrl: shown.audioURL, podcastUrl: shown.id.feedURL,
                              episodeGuid: shown.id.guid, podcastTitle: shown.podcastTitle, episodeTitle: shown.episodeTitle,
                              artUrl: shown.artworkURL, durationSec: shown.durationSeconds.map(TimeInterval.init),
                              transcriptUrl: shown.transcriptURL)
                } else if !tapStartsEpisode, let item = playerManager.audioManager.currentItem {
                    noteSheet(chapter: chapter, episodeUrl: item.audioUrl, podcastUrl: item.podcastUrl,
                              episodeGuid: item.id, podcastTitle: item.podcastTitle, episodeTitle: item.title,
                              artUrl: item.artworkUrl,
                              durationSec: playerManager.currentDuration > 0 ? playerManager.currentDuration : nil,
                              transcriptUrl: item.transcriptUrl)
                } else {
                    // The playing item went away between the tap and this sheet building: nothing to note on.
                    // Close the sheet rather than leave it empty (on the Mac that is a window with no Done button).
                    Color.clear.onAppear {
                        Self.logger.debug("Closed an empty chapter note sheet: no episode left to note on")
                        noteChapter = nil
                    }
                }
            }
            .environment(podcastManager)
            .environment(playerManager)
            .environment(downloadManager)
            .environment(settings)
            .environment(navigationState)
            .presentationDetents([.medium, .large])
        }
    }

    private func noteSheet(chapter: Chapter, episodeUrl: String, podcastUrl: String, episodeGuid: String,
                           podcastTitle: String, episodeTitle: String, artUrl: String?, durationSec: TimeInterval?,
                           transcriptUrl: String?) -> AddEditNoteSheet {
        AddEditNoteSheet(
            episodeUrl: episodeUrl,
            podcastUrl: podcastUrl,
            episodeGuid: episodeGuid,
            timestampSec: chapter.startTime,
            podcastTitle: podcastTitle,
            episodeTitle: episodeTitle,
            artUrl: artUrl,
            durationSec: durationSec,
            transcriptUrl: transcriptUrl,
            chapterTitle: chapter.title,
            chapterStartSec: chapter.startTime
        )
    }

    /// Opens the note editor for a chapter. An episode page whose episode has no descriptor (no podcast on it) has no episode to
    /// file the note under, and the playing item is not it, so nothing opens.
    private func addNote(for chapter: Chapter) {
        if noteEpisode == nil && tapStartsEpisode {
            Self.logger.debug("Skipped chapter note: the shown episode is not the playing one and has no descriptor")
            return
        }
        noteChapter = chapter
    }

    // MARK: - Chapter Row
    
    @ViewBuilder
    private func chapterRow(chapter: Chapter, isCurrent: Bool, showsArtSlot: Bool) -> some View {
        Button {
            onSeek(chapter)
        } label: {
            HStack(spacing: 12) {
                if showsArtSlot {
                    chapterImage(chapter: chapter)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(TranslationOverlay.chapterTitle(for: chapter, in: titleOverlay) ?? chapter.title)
                        .font(.subheadline)
                        .fontWeight(isCurrent ? .bold : .regular)
                        .foregroundColor(isCurrent ? .accentColor : .primary)
                        .lineLimit(2)
                    
                    Text(formatTime(chapter.startTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                
                Spacer()
                
                if isCurrent {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                }
            }
        }
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.08) : Color.clear)
        .accessibilityHint(tapStartsEpisode ? "a11y.chapter.start.hint" : "a11y.chapter.seek.hint")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .contextMenu {
            Button {
                addNote(for: chapter)
            } label: {
                Label("Add Note", systemImage: "note.text.badge.plus")
            }
        }
    }
    
    @ViewBuilder
    private func chapterImage(chapter: Chapter) -> some View {
        ChapterArtworkView(chapter: chapter, size: 40, cornerRadius: 4)
            // Decorative here: the row's title and timestamp already carry
            // the information, so a label would make VoiceOver read it
            // twice. The standalone player artwork gets a real label.
            .accessibilityHidden(true)
    }
    
    private func formatTime(_ seconds: Double) -> String {
        DurationFormatting.timestamp(seconds)
    }
}
