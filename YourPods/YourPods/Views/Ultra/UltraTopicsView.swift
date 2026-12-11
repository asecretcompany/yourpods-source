import SwiftUI
import OSLog

/// The topics of an unlocked episode, a port of the web's `UltraTopics.tsx`: a row per topic, with "See all N" when the
/// All section shows only the first few. `topics` is already the drawable ones (`UltraResultsLayout.drawableTopics`).
///
/// Above the rows, Save as Playlist saves every topic of the episode, not only the ones shown, as a new playlist
/// (`saveTopicsAsSavedList`). It is drawn when at least two topics build a run and the rows' queue menu would draw, so never on a
/// showcase podcast's results read without Ultra (`\.ultraShowcaseReadOnly`). It is disabled and
/// reads "Saved to Playlists" while a live playlist holds exactly those topics (`savedListHoldsTopics`), which the library says, so it
/// holds when the listener leaves and comes back, and it returns if they delete that playlist.
struct UltraTopicsView: View {
    let episode: Episode
    let topics: [UltraTopic]
    var limit: Int?
    var onSeeAll: (() -> Void)?
    /// The length Ultra measured for the episode, handed to the rows' run sources so a run can say its times are approximate.
    var measuredDurationSec: Int? = nil
    /// The saved playlists, or nil where none was injected (the button is not drawn then).
    @Environment(\.savedListLibrary) private var savedListLibrary
    /// Read the optional way: a window that injects no player draws no button rather than trapping.
    @Environment(PlayerManager.self) private var playerManager: PlayerManager?
    /// True on a showcase podcast's results read without Ultra (the episode sheet's results slot sets it): read-only, so no button.
    @Environment(\.ultraShowcaseReadOnly) private var showcaseReadOnly
    /// True while a save waits for the library to load, so a second press cannot make a second playlist. Whether the topics are already
    /// saved is not kept here: it is read from the library (`savedListHoldsTopics`).
    @State private var isSaving = false
    @State private var showingLimitAlert = false

    private static let log = Logger(subsystem: "com.yourpods", category: "lists")

    var body: some View {
        let shown = limit.map { Array(topics.prefix($0)) } ?? topics
        let source = UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec)
        let offersSave = topicsOfferSaveAsPlaylist(topics: topics, source: source, hasLibrary: savedListLibrary != nil,
                                                   clipDeclarationSwitch: playerManager?.clipDeclarationSwitch() ?? false,
                                                   showcaseReadOnly: showcaseReadOnly)
        VStack(alignment: .leading, spacing: 16) {
            if offersSave, let savedListLibrary, let source {
                saveAsPlaylistButton(library: savedListLibrary, source: source)
            }
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, topic in
                UltraTopicRow(episode: episode, topic: topic, number: index + 1, measuredDurationSec: measuredDurationSec)
            }
            if shown.count < topics.count, let onSeeAll {
                Button(UltraResultsCopy.seeAll(count: topics.count), action: onSeeAll)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .alert("Playlist Limit Reached", isPresented: $showingLimitAlert) {
            Button("OK") {}
        } message: {
            Text("You have 100 playlists. Delete one to make another.")
        }
    }

    /// The Save as Playlist button. Greyed while a save is out, while a live playlist already holds these topics (it then reads "Saved to
    /// Playlists"; deleting that playlist brings the button back), and while this device cannot queue clips, as the rows' "+" menu,
    /// whose Add to Playlist item it mirrors, is.
    private func saveAsPlaylistButton(library: SavedListLibrary, source: UltraRunSource) -> some View {
        let isSaved = savedListHoldsTopics(library.lists, topics: topics, source: source)
        return Button {
            saveAsPlaylist(library: library, source: source)
        } label: {
            Label(isSaved ? "Saved to Playlists" : "Save as Playlist", systemImage: isSaved ? "checkmark" : "text.badge.plus")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isSaved || isSaving || playerManager?.canQueueClips != true)
    }

    /// Makes the playlist from every topic and tells the listener: VoiceOver announces a save, and the 100-playlist limit is an alert.
    /// The library is read first when a launch left it unread (R24), or a save would see no playlists and slip past the limit. That
    /// read can also show that these topics were saved before, and then nothing is made. Any other refusal has no words of its own
    /// and is logged.
    private func saveAsPlaylist(library: SavedListLibrary, source: UltraRunSource) {
        let title = episode.title
        // A VoiceOver action on a disabled control may still reach this handler.
        guard !isSaving, !savedListHoldsTopics(library.lists, topics: topics, source: source),
              playerManager?.canQueueClips == true else { return }
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            if !library.isLoaded { await library.load() }
            guard library.isLoaded else {
                Self.log.error("Save as Playlist: the playlists could not be read, so nothing was saved")
                return
            }
            guard !savedListHoldsTopics(library.lists, topics: topics, source: source) else {
                Self.log.debug("Save as Playlist: a playlist already holds these topics, so nothing was saved")
                return
            }
            switch saveTopicsAsSavedList(topics: topics, source: source, episodeTitle: title, library: library) {
            case .success:
                AccessibilityNotification.Announcement(UltraTopicsSaveCopy.saved).post()
            case .failure(.tooManyLists):
                showingLimitAlert = true
            case .failure(let error):
                Self.log.error("Save as Playlist was refused: \(String(describing: error), privacy: .public)")
            }
        }
    }
}

// MARK: - Save as Playlist

/// Whether the topics section offers Save as Playlist: at least two of `topics` build a run (one is a playlist the "+" menu
/// already makes), and the queue menu on each row would draw, which takes a source and the clip declaration switch. A window that
/// holds no playlist library offers nothing, and neither does a showcase podcast's results read without Ultra (`showcaseReadOnly`,
/// The sync contract), whose rows draw no "+". Counts every topic it is given, so the caller hands it the full list, never the
/// `limit`-trimmed slice.
func topicsOfferSaveAsPlaylist(topics: [UltraTopic], source: UltraRunSource?, hasLibrary: Bool, clipDeclarationSwitch: Bool,
                               showcaseReadOnly: Bool) -> Bool {
    guard hasLibrary, source != nil, clipDeclarationSwitch, !showcaseReadOnly else { return false }
    return topics.filter { UltraRun(topic: $0) != nil }.count >= 2
}

/// Whether one of `lists` is already a save of these topics: a live playlist whose rows, in order, are exactly the topics that build a
/// run (`UltraRun(topic:)`), compared by `SavedListRules.rowKey` of the episode's audio and each topic's clip id in lowercase, the way
/// `SavedListItemDraft.clip` stores it. A playlist holding only some of them, more than them, or them in another order is not a save
/// of them, so the listener's own edit re-enables the button. Derived from the library every time the view draws, never kept in view
/// state, so it holds across leaving the tab and coming back, and across a relaunch, and it clears when the playlist is deleted.
///
/// Cheap: at most 100 lists, each turned away by its row count before any key is built.
func savedListHoldsTopics(_ lists: [SavedList], topics: [UltraTopic], source: UltraRunSource) -> Bool {
    var seen = Set<String>()
    let keys = topics.compactMap { topic in
        UltraRun(topic: topic).map { SavedListRules.rowKey(episodeUrl: source.audioUrl, clipId: $0.clipId.lowercased()) }
    }.filter { seen.insert($0).inserted }
    guard !keys.isEmpty else { return false }
    return lists.contains { list in
        !list.deletedLocally && list.items.count == keys.count
            && zip(list.items, keys).allSatisfy { SavedListRules.rowKey(episodeUrl: $0.episodeUrl, clipId: $0.clip?.id) == $1 }
    }
}

/// Saves every topic of one episode as one new playlist: the topics that build a run (`UltraRun(topic:)`), in the order given, so
/// the caller hands it the episode's full topics, never the `limit`-trimmed slice. The playlist is named after the episode: its title
/// cut to 120 code points, or "New Playlist" when nothing usable is left, and that includes a title holding U+0000, which
/// `SavedListRules.nameFrom` keeps and `SavedListLibrary.create` would refuse. It makes one `create`.
/// - Returns: the new playlist, or the library's refusal (`.tooManyLists` at 100 playlists).
@MainActor
func saveTopicsAsSavedList(topics: [UltraTopic], source: UltraRunSource, episodeTitle: String, library: SavedListLibrary) -> Result<SavedList, SavedListError> {
    let drafts = topics.compactMap { topic in
        UltraRun(topic: topic).map { SavedListItemDraft.clip($0, source: source) }
    }
    let fallback = String(localized: "New Playlist")
    let name = SavedListRules.normalizedName(SavedListRules.nameFrom(episodeTitle: episodeTitle, fallback: fallback)) ?? fallback
    do throws(SavedListError) {
        return .success(try library.create(name: name, drafts: drafts))
    } catch {
        return .failure(error)
    }
}

/// The words Save as Playlist speaks. The body is one `String(localized:)`, so it may feed `AccessibilityNotification.Announcement`.
enum UltraTopicsSaveCopy {
    /// What VoiceOver says after the topics were saved as a playlist.
    static var saved: String {
        String(localized: "savedLists.saveTopics.saved", defaultValue: "Saved as a playlist",
               comment: "Spoken by VoiceOver after the listener saves every topic of an episode as a new playlist, from the Save as Playlist button above the topics. Spoken, so it must sound complete. 'Playlist' is the user-made, ordered list of episodes; see the 'Playlists' string, which is not the Queue (Up Next).")
    }
}

/// One topic: the title (a check mark once it is done), the length and parts, the summary line, an icon-only Play/Pause, and
/// below them the live block while the run is this topic's or the failure block when it failed. A failed run is spoken by the run player, once,
/// whichever rows are on screen; the row only draws the block.
struct UltraTopicRow: View {
    let episode: Episode
    let topic: UltraTopic
    /// The topic's place in the full drawable list, 1-based: its lane's number on the map.
    let number: Int
    /// The length Ultra measured for the episode: the run source carries it to the run block.
    var measuredDurationSec: Int? = nil
    @Environment(\.ultraRun) private var ultraRun
    /// The translated title and summary when the page shows a translation; nil shows the originals. The run, the Up Next clip and the
    /// share below are built from the original topic.
    @Environment(\.ultraTextOverlay) private var overlay

    var body: some View {
        let state = UltraResultsLayout.rowRun(clipId: topic.id, runClipId: ultraRun?.screenRunClipId, status: ultraRun?.status ?? .idle)
        let title = overlay?.topicTitles[topic.id] ?? topic.title
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        UltraTopicBadge(number: number)
                        Text(title)
                            .font(.headline)
                        if topic.played {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(UltraResultsCopy.played)
                        }
                    }
                    Text(UltraResultsLayout.topicMeta(totalSec: UltraResultsLayout.topicLength(topic.parts), parts: topic.parts.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let summary = topic.summary {
                        Text(overlay?.topicSummaries[topic.id] ?? summary)
                            .textSelection(.enabled)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let why = topic.why { UltraWhyLine(text: why) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // One element for the text, so VoiceOver reads the title, "Played", the meta line, the summary and the why together.
                .accessibilityElement(children: .combine)
                if ultraRun != nil, UltraRun(topic: topic) != nil, UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec) != nil {
                    UltraRowPlayButton(state: state, kind: .topic, title: title) {
                        ultraRun?.press(state, run: UltraRun(topic: topic), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                    }
                }
                UltraClipQueueMenu(run: UltraRun(topic: topic), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec))
                UltraClipShareButton(run: UltraRun(topic: topic), source: UltraRunSource(episode: episode, measuredDurationSec: measuredDurationSec),
                                     episodeLink: episode.link)
            }
            if state.isLive {
                UltraRunLiveBlock(episode: episode)
            }
            if state == .failed {
                UltraRunFailureBlock(episode: episode, kind: .topic)
            }
        }
    }
}

/// Where the topics would be, when the service gave up on them: the heading, the line, and Try again, or "Trying again" while a
/// second attempt runs (web: the omitted section). Try again is `store.unlock(subject)`: the route answers a ready episode at once
/// and queues the re-run. The button is disabled, not hidden, offline, rate-limited or while its own call is out. A try that does
/// not go through says so under the button, VoiceOver speaks it when it appears, and the next tap clears it.
struct UltraTopicsNoticeView: View {
    let subject: UltraSubject
    let notice: UltraTopicsNotice
    @Environment(\.ultraStore) private var ultraStore
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(UltraResultsCopy.topicsHeading)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(UltraResultsCopy.topicsOmitted)
                .font(.subheadline)
            if notice == .retrying {
                Text(UltraResultsCopy.retrying)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if let store = ultraStore, store.isEnabled {
                Button(UltraResultsCopy.tryAgain) {
                    failed = false
                    Task { @MainActor in
                        await store.unlock(subject)
                        failed = UltraResultsLayout.tryAgainFailed(refusal: store.attempt(for: subject)?.refusal,
                                                                    rateLimited: store.isRateLimited)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!store.isConnected || store.isRateLimited || store.attempt(for: subject)?.submitting == true)
                if failed {
                    Text(UltraResultsCopy.tryAgainFailed)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: failed) { _, nowFailed in
            if nowFailed { AccessibilityNotification.Announcement(UltraResultsCopy.tryAgainFailed).post() }
        }
    }
}
