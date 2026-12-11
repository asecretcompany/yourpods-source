import OSLog
import SwiftData
import SwiftUI

/// The content of `TabDestination.ultra` (the web's `UltraPage`): the allowance, what is being processed, the
/// podcasts set to automatic, what was unlocked recently, and the public preview's limits.
///
/// Dark gate: nothing is drawn unless the store is there and enabled. The store is read through the optional environment key,
/// so a Mac sheet window that was seeded nothing draws nothing instead of trapping. The body is keyed by the store's `epoch`, so when
/// the store is emptied for another account the rows drawn on this visit, and whatever else the body held, start afresh.
///
/// `needsNavigationStack` is true for `.ultra`, so both presenters supply the stack that shows the title; the page owns none.
struct UltraPageView: View {
    @Environment(\.ultraStore) private var ultraStore

    var body: some View {
        if let store = ultraStore, store.isEnabled {
            UltraPageBody().id(store.epoch)
        }
    }
}

/// The page itself, below the gate. Every read goes through the scheduler: a pull awaits `refreshNow()`, which applies the
/// scheduler's own offline, rate-limit and background guards. There is no Refresh button of its own on the Mac: the main window's
/// toolbar has one, and its sync ends in `scheduler.kick()`. The library is read once per body, as an index, and each row looks
/// itself up in it.
///
/// VoiceOver: the title and every section heading carry the header trait; the title and its "Public Preview" capsule read as one
/// element; each request row reads as one element (title, then podcast and state); the switches label themselves.
struct UltraPageBody: View {
    @Environment(\.ultraStore) private var ultraStore
    @Environment(\.savedListLibrary) private var savedListLibrary
    // A row opens its episode in a sheet and adds it to Up Next. The five managers the episode sheet needs are read as OPTIONALS,
    // so a Mac sheet window that was seeded nothing reads nil instead of trapping; a row's tap then fails gracefully with its inline line.
    @Environment(PodcastManager.self) private var podcastManager: PodcastManager?
    @Environment(PlayerManager.self) private var playerManager: PlayerManager?
    @Environment(DownloadManager.self) private var downloadManager: DownloadManager?
    @Environment(SettingsManager.self) private var settingsManager: SettingsManager?
    @Environment(NavigationState.self) private var navigationState: NavigationState?
    @Environment(\.transcriptPresentation) private var transcriptPresentation
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.ultraRun) private var ultraRun
    @Environment(\.modelContext) private var modelContext
    /// Every podcast drawn as automatic on this visit, in the order first drawn. One switched off keeps its row, off, until the page is
    /// left, so it can be switched back on (the web's `drawnFeeds`).
    @State private var drawnFeeds: [String] = []
    /// The episode sheet a row opened. A fresh item per tap (`EpisodeSheetItem`), so a second tap builds a fresh sheet.
    @State private var episodeSheet: EpisodeSheetItem?
    /// What a row said about its last tap, under the row, by request id. Cleared when the row is tapped again.
    @State private var rowNotes: [String: RowNote] = [:]
    /// The explanation of Ultra beside the listener's own sync, opened from the Ultra-only note's Learn more.
    @State private var showsUltraOnlyExplanation = false

    private static let log = Logger(subsystem: "com.yourpods", category: "ultra")

    /// A row's inline failure line.
    private enum RowNote {
        case cannotOpen, addFailed

        var text: String {
            switch self {
            case .cannotOpen: UltraPageCopy.cannotOpen
            case .addFailed: UltraPageCopy.addFailed
            }
        }
    }

    var body: some View {
        if let store = ultraStore {
            page(store)
        }
    }

    @ViewBuilder
    private func page(_ store: UltraStore) -> some View {
        let library = store.libraryIndex()
        let queued = playerManager?.queuedEpisodeGuids ?? []
        let sections = UltraPageSections.build(requests: store.requests, follows: store.follows, drawn: drawnFeeds,
                                               requestsLoaded: store.requestsLoaded, followsLoaded: store.followsLoaded)
        VStack(spacing: 0) {
            OfflineBanner()
            List {
                // The Ultra-only note: first, and only while the store serves the account used for Ultra only.
                if store.servesUltraOnly, let currentSync = ultraOnlySync {
                    Section {
                        UltraOnlyNote(note: UltraChoiceCopy.note(for: currentSync, device: SyncChoiceDevice.current)) {
                            showsUltraOnlyExplanation = true
                        }
                        .sheet(isPresented: $showsUltraOnlyExplanation) {
                            UltraOnlyExplanationSheet(currentSync: currentSync)
                        }
                    }
                }
                Section {
                    titleRow
                }
                if let credits = store.credits {
                    Section {
                        UltraCreditMeter(credits: credits)
                        Text(UltraPageCopy.note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } header: {
                        heading(UltraPageCopy.allowanceHeading)
                    }
                }
                if sections.firstVisit {
                    Section {
                        Text(UltraPageCopy.firstUnlock)
                        Text(UltraPageCopy.firstAuto)
                    } header: {
                        heading(UltraPageCopy.firstTitle)
                    }
                }
                if !sections.working.isEmpty {
                    Section {
                        ForEach(sections.working, id: \.id) { request in
                            requestRow(request, line: UltraPageCopy.workingLine(podcast: podcastName(request, library: library), request: request),
                                       inLibrary: listed(request, in: library), queued: queued, isNew: store.isNew(request))
                        }
                    } header: {
                        heading(UltraPageCopy.workingHeading)
                    }
                }
                if !sections.autoFeeds.isEmpty {
                    Section {
                        ForEach(sections.autoFeeds, id: \.self) { feedUrl in
                            autoRow(feedUrl, in: store, library: library)
                        }
                    } header: {
                        heading(UltraPageCopy.autoHeading)
                    }
                }
                if !sections.recent.isEmpty {
                    Section {
                        ForEach(sections.recent, id: \.id) { request in
                            requestRow(request, line: UltraPageCopy.recentLine(podcast: podcastName(request, library: library), request: request),
                                       inLibrary: listed(request, in: library), queued: queued, isNew: store.isNew(request))
                        }
                    } header: {
                        heading(UltraPageCopy.recentHeading)
                    }
                }
                Section {
                    UltraLimitsList()
                } header: {
                    heading(UltraPageCopy.betaHeading)
                }
            }
            .refreshable { await store.scheduler.refreshNow() }
            .miniPlayerScrollInset()
        }
        .navigationTitle(Text(TabDestination.ultra.title))
        // A notice's Open leaves a request id with the store (`requestOpen`). Keyed on the store's growing counter and on whether the
        // list has landed, never on the id this task clears (a task that edits its own id is cancelled and restarted): a page opened
        // before the list lands acts when it does, and a second Open of the same id acts again. The id is taken before anything awaits.
        .task(id: "\(store.openToken)|\(store.requestsLoaded)") {
            guard store.requestsLoaded, let id = store.takeRequestToOpen() else { return }
            guard let request = store.requests.first(where: { $0.id == id }) else {
                Self.log.notice("⟦ULTRA⟧ request to open dropped: no longer listed id=\(id, privacy: .public)")
                return
            }
            open(request)
        }
        .onChange(of: store.follows, initial: true) {
            drawnFeeds = UltraPageSections.drawn(drawnFeeds, adding: store.follows)
        }
        // A macOS sheet inherits no environment, custom keys included, so everything the episode page reads is seeded here
        // (`UltraSheetInjectionTests`, `EpisodeDetailSheetEnvironmentParityTests`).
        .sheet(item: $episodeSheet) { item in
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
    }

    /// What the listener's library stays with while the mode is in effect, from the coordinator (`settingsState`); nil otherwise, or in a
    /// window that was seeded no `PlayerManager`.
    private var ultraOnlySync: UltraChoiceOffer.CurrentSync? {
        guard case .ultraOnly(_, _, let currentSync)? = playerManager?.ultraMode?.settingsState else { return nil }
        return currentSync
    }

    /// "YourPods Ultra" with the "Public Preview" capsule beside it, one element for VoiceOver.
    private var titleRow: some View {
        HStack(spacing: 8) {
            Text(UltraPageCopy.name)
                .font(.title2.weight(.semibold))
            Text(UltraPageCopy.betaMark)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .accessibilityAddTraits(.isHeader)
    }

    /// Whether the request's podcast is in the library, by the index the body read once.
    private func listed(_ request: UltraRequest, in library: [String: String]) -> Bool {
        UltraFeedKey.key(request.feedUrl).map { library[$0] != nil } ?? false
    }

    /// A request: its title, then the line under it, then whatever its last tap said. A podcast in the library opens the local episode
    /// (one `Button`, whose label VoiceOver reads as one element) and offers Add to Up Next beside it. A podcast that left the library
    /// stays listed as plain text: its episode cannot be told from another feed's (the web opens a baseline sheet for any row).
    private func requestRow(_ request: UltraRequest, line: String, inLibrary: Bool, queued: Set<String>, isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if inLibrary {
                HStack(alignment: .center, spacing: 12) {
                    let isQueued = UltraPageSections.isQueued(request, queuedGuids: queued)
                    openButton(request, line: line, queued: isQueued, isNew: isNew)
                    queueControl(request, queued: isQueued)
                }
            } else {
                rowTexts(request, line: line, isNew: isNew)
                    .accessibilityElement(children: .combine)
            }
            if let note = rowNotes[request.id] {
                Text(note.text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The row's open button. While the episode is not queued it also carries the app's named "Add to Queue" action, so a VoiceOver user
    /// can add it from the row (the Actions rotor), as on every episode row.
    @ViewBuilder
    private func openButton(_ request: UltraRequest, line: String, queued: Bool, isNew: Bool) -> some View {
        let button = Button { open(request) } label: {
            rowTexts(request, line: line, isNew: isNew)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if queued {
            button
        } else {
            button.accessibilityAction(named: "Add to Queue") { addToQueue(request) }
        }
    }

    /// The title with the "New" word after it while the result is unopened (a word in a capsule, never colour alone), then the line. The
    /// row's one VoiceOver element reads them in that order: title, New, line.
    private func rowTexts(_ request: UltraRequest, line: String, isNew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(UltraPageCopy.rowTitle(request))
                    .multilineTextAlignment(.leading)
                if isNew {
                    Text(UltraPageCopy.newMark)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                        .fixedSize()
                }
            }
            Text(line)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
        }
    }

    /// The trailing control of a library row: "In Up Next" as a word once queued, otherwise Add to Queue.
    @ViewBuilder
    private func queueControl(_ request: UltraRequest, queued: Bool) -> some View {
        if queued {
            Label(UltraPageCopy.inUpNext, systemImage: "checkmark.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
        } else {
            Button { addToQueue(request) } label: {
                Image(systemName: "text.append")
                    .imageScale(.large)
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Add to Queue")
            .macTooltip("Add to Queue")
        }
    }

    /// The request's local episode: the bounded lookup (never a library walk), dropped when it belongs to another feed. nil when the
    /// episode is not on this device, or the managers were not seeded.
    private func resolveEpisode(_ request: UltraRequest) -> Episode? {
        guard let podcastManager else {
            Self.log.notice("⟦ULTRA⟧ row ignored: no PodcastManager in this window")
            return nil
        }
        guard let hit = podcastManager.episodeActionSync.resolveEpisode(guid: UltraPageSections.lookupGuid(request),
                                                                         audioUrlFallback: request.enclosureUrl) else {
            Self.log.notice("⟦ULTRA⟧ row \(request.id, privacy: .public): the episode is not on this device")
            return nil
        }
        guard UltraPageSections.resolvesToItsOwnFeed(podcastUrl: hit.podcast.url, requestFeedUrl: request.feedUrl) else {
            Self.log.notice("⟦ULTRA⟧ row \(request.id, privacy: .public): the lookup found another feed's copy, dropped")
            return nil
        }
        return hit.episode
    }

    private func open(_ request: UltraRequest) {
        rowNotes[request.id] = nil
        guard playerManager != nil, downloadManager != nil, settingsManager != nil, navigationState != nil else {
            Self.log.notice("⟦ULTRA⟧ row \(request.id, privacy: .public) ignored: a manager is not seeded in this window")
            say(.cannotOpen, for: request)
            return
        }
        guard let episode = resolveEpisode(request) else {
            say(.cannotOpen, for: request)
            return
        }
        episodeSheet = EpisodeSheetItem(episode: episode)
    }

    private func addToQueue(_ request: UltraRequest) {
        rowNotes[request.id] = nil
        guard let playerManager else {
            Self.log.notice("⟦ULTRA⟧ row \(request.id, privacy: .public) ignored: a manager is not seeded in this window")
            say(.addFailed, for: request)
            return
        }
        guard let episode = resolveEpisode(request) else {
            say(.addFailed, for: request)
            return
        }
        Task { @MainActor in
            do {
                if try await UltraPageSections.addToUpNext(episode, player: playerManager) { return }
                Self.log.notice("⟦ULTRA⟧ row \(request.id, privacy: .public): add did nothing, the episode is not in Up Next")
            } catch {
                Self.log.error("⟦ULTRA⟧ row \(request.id, privacy: .public): queue restore failed: \(String(describing: error), privacy: .public)")
            }
            say(.addFailed, for: request)
        }
    }

    /// Shows a row's failure line under it and announces it.
    private func say(_ note: RowNote, for request: UltraRequest) {
        rowNotes[request.id] = note
        AccessibilityNotification.Announcement(note.text).post()
    }

    /// The podcast a request row names: the library's title, else the server's `podcastTitle`, else the feed's host (item 7).
    private func podcastName(_ request: UltraRequest, library: [String: String]) -> String? {
        UltraPageSections.podcastName(library: UltraFeedKey.key(request.feedUrl).flatMap { library[$0] }, served: request.podcastTitle,
                                      feedUrl: request.feedUrl)
    }

    /// One Automatic row: its switch, named by the library title, else the server's `podcastTitle`, else the host (never the whole
    /// address, which can carry a private token; else the switch's own label), and under it this period's count once the allowance, and so the period, is known.
    private func autoRow(_ feedUrl: String, in store: UltraStore, library: [String: String]) -> some View {
        let listed = UltraFeedKey.key(feedUrl).flatMap { library[$0] }
        let served = store.follows.first { UltraFeedKey.key($0.feedUrl) == UltraFeedKey.key(feedUrl) }?.podcastTitle
        let why = UltraFollowGate.why(feed: store.feed(forFeedUrl: feedUrl)?.feed, inLibrary: listed != nil)
        return VStack(alignment: .leading, spacing: 4) {
            UltraFollowSwitch(feedUrl: feedUrl, label: UltraPageSections.podcastName(library: listed, served: served, feedUrl: feedUrl) ?? UltraPageCopy.autoLabel,
                              why: why, inLibrary: listed != nil)
            if let credits = store.credits {
                Text(UltraPageCopy.autoUsed(count: UltraFollowMath.usage(requests: store.requests, feedUrl: feedUrl, periodStart: credits.periodStart)))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
