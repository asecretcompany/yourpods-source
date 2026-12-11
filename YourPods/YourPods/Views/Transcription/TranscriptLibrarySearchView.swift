import SwiftUI

/// One saved-content utility. Opening it never discovers, fetches or backfills transcripts. The Mac shows it in its own window;
/// iPhone and iPad show it in a page sheet (`TranscriptSearchSheet`).
struct TranscriptLibrarySearchView: View {
    let composition: MacTranscriptUIComposition
    let sourceMetadata: DownloadSourceMetadataStore
    let episodeResolver: PlaybackEpisodeResolver?
    let checkedSources: VerifiedLocalAudioSnapshot

    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    /// The fallback only when no transcript tools are injected; every scene that shows this view injects them.
    @Environment(MacUnlockPresenter.self) private var unlockPresenter: MacUnlockPresenter?
    @Environment(\.transcriptTools) private var transcriptTools
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismiss) private var dismiss
    /// Whether the stack layout has pushed the passage reader: set by the listener's pick, not by the model.
    @State private var showsPassage = false
    #endif
    @State private var model: TranscriptSearchWindowModel?
    @State private var exportController: TranscriptExportController?
    @State private var exportWindowID = UUID()
    @State private var exportPanelID: UUID?
    @State private var query = ""
    @State private var exportInputs = TranscriptSearchExportInputs()
    @State private var isVisible = false
    @State private var localeRevision: UInt64 = 0
    @FocusState private var queryIsFocused: Bool

    private var sceneContext: TranscriptSearchWindowContext {
        TranscriptSearchWindowContext(isUnlocked: transcriptTools?.isMacUnlocked ?? false, isVisible: isVisible,
            preferenceRevision: composition.preferenceRevision, localeRevision: localeRevision,
            generatedRevision: composition.transcriptGenerator?.transcriptRevision ?? 0,
            publisherRevision: composition.publisherIndexer?.transcriptRevision ?? 0,
            sourceRevision: downloadManager.settledSourceRevision)
    }

    /// What fences an export. A transcript saved for some other episode changes neither the selection nor its
    /// export, and `selectionRevision` already moves when the selected passage itself is replaced.
    private var exportOwnershipContext: TranscriptSearchWindowContext {
        var context = sceneContext
        context.generatedRevision = 0
        context.publisherRevision = 0
        return context
    }

    private var savedLoadContext: TranscriptSearchWindowContext {
        var context = sceneContext
        // A download event withdraws activation; it is not a saved-record read trigger.
        context.sourceRevision = 0
        return context
    }

    var body: some View {
        platformChrome
            .background(exportPanel)
            // On the scene's root, outside any navigation stack: pushing the passage reader must not close the search.
            .onAppear {
                exportInputs.windowRevision &+= 1
                exportInputs.isVisible = true
                isVisible = true
                queryIsFocused = true
            }
            .onDisappear {
                exportInputs.isVisible = false
                exportInputs.windowRevision &+= 1
                isVisible = false
                exportController?.invalidate()
                model?.close()
            }
            // Nothing promises this notification on main, and the action is the view's (MainQueueCallbackGuardTests).
            .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in
                localeRevision &+= 1
                exportInputs.localeRevision = localeRevision
            }
            .onChange(of: downloadManager.settledSourceRevision) { _, revision in
                exportController?.invalidate()
                model?.updateSourceRevision(revision)
            }
            .onChange(of: exportOwnershipContext) { _, _ in exportController?.invalidate() }
            .onChange(of: transcriptTools?.macUnlockRevision ?? 0) { _, _ in exportController?.invalidate() }
            .onChange(of: model?.selectionRevision) { _, _ in exportController?.invalidate() }
            .onChange(of: query) { _, typed in
                exportInputs.query = typed
                exportController?.invalidate()
            }
            .task(id: savedLoadContext) {
                let ownedModel: TranscriptSearchWindowModel
                if let model {
                    ownedModel = model
                } else {
                    ownedModel = makeModel()
                    model = ownedModel
                    await ownedModel.updateQuery(query)
                }
                if exportController == nil { exportController = makeExportController(ownedModel) }
                await ownedModel.updateContext(sceneContext)
            }
            .task(id: query) { await model?.updateQuery(query) }
    }

    @ViewBuilder private var platformChrome: some View {
        #if os(macOS)
        gatedContent
            .frame(minWidth: 800, minHeight: 520)
        #else
        NavigationStack {
            gatedContent
                .navigationTitle(String(localized: "Transcript Search", defaultValue: "Transcript Search"))
                .inlineNavigationBarTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                    }
                }
                .navigationDestination(isPresented: passageIsPushed) {
                    if let model {
                        passageReader(model)
                            .navigationTitle(String(localized: "Transcript"))
                            .inlineNavigationBarTitle()
                    }
                }
        }
        #endif
    }

    #if os(iOS)
    private var layout: TranscriptSearchLayout { TranscriptSearchLayout.mode(horizontalSizeClass: horizontalSizeClass) }

    /// Pushed only in the stack layout, and popped when the selection goes away (a new query, a reload).
    private var passageIsPushed: Binding<Bool> {
        Binding(get: { showsPassage && layout == .stack && model?.selectedPassage != nil },
                set: { showsPassage = $0 })
    }
    #endif

    private var gatedContent: some View {
        VStack(spacing: 0) {
            if transcriptTools?.isMacUnlocked ?? false {
                searchContent
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "text.magnifyingglass").font(.largeTitle).accessibilityHidden(true)
                    Text(String(localized: "Transcript Search", defaultValue: "Transcript Search"))
                        .font(.title2)
                    Text(String(localized: "transcript.search.unlockDescription",
                        defaultValue: "Mac Extras enables search across transcripts saved on this Mac. Episode transcripts remain free to read and search."))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button(String(localized: "macUnlock.title", defaultValue: "Mac Extras")) {
                        if let transcriptTools { transcriptTools.requestMacUnlock() }
                        else { unlockPresenter?.requestMacUnlock(from: .transcriptSearchWindow) }
                    }
                    .accessibilityHint(String(localized: "a11y.transcript.search.unlock",
                        defaultValue: "Unlock Mac features to search transcripts saved on this Mac."))
                }
                .padding(36)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var searchContent: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField(String(localized: "transcript.search.query", defaultValue: "Search saved transcripts"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($queryIsFocused)
                    .accessibilityLabel(String(localized: "a11y.transcript.search.query", defaultValue: "Search saved transcripts"))
                    .accessibilityHint(TranscriptDeviceCopy.searchQueryHint(.current))
                if model?.isSearching == true {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(String(localized: "transcript.search.searching", defaultValue: "Searching saved transcripts…"))
                }
            }
            .padding(14)
            Divider()
            if model?.isLoading == true {
                ProgressView(String(localized: "transcript.search.loading", defaultValue: "Loading saved transcripts…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model?.failure != nil {
                VStack(spacing: 12) {
                    Text(String(localized: "transcript.search.loadFailed", defaultValue: "Saved transcripts could not be loaded. Try again."))
                    retryButton
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let model {
                if model.unreadableRecordCount > 0 {
                    HStack {
                        Text(String(localized: "transcript.search.partial",
                            defaultValue: "Some saved transcripts could not be read. Available transcripts are still searchable."))
                            .foregroundStyle(.secondary)
                        Spacer()
                        retryButton
                    }.padding(12)
                    Divider()
                }
                resultsAndPassage(model)
            } else {
                ProgressView(String(localized: "transcript.search.loading", defaultValue: "Loading saved transcripts…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func resultsAndPassage(_ model: TranscriptSearchWindowModel) -> some View {
        #if os(macOS)
        HSplitView {
            resultList(model)
                .frame(minWidth: 260, idealWidth: 320)
            passageReader(model)
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        #else
        switch layout {
        case .stack:
            resultList(model)
        case .sideBySide:
            HStack(spacing: 0) {
                resultList(model)
                    .frame(width: 320)
                Divider()
                passageReader(model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #endif
    }

    private var retryButton: some View {
        Button(String(localized: "Try Again")) { Task { await model?.retry() } }
            .accessibilityLabel(String(localized: "Try Again"))
            .accessibilityHint(String(localized: "a11y.transcript.search.retry", defaultValue: "Load saved transcripts again."))
    }

    @ViewBuilder
    private func resultList(_ model: TranscriptSearchWindowModel) -> some View {
        if model.savedRecordCount == 0 {
            VStack(spacing: 12) {
                Text(String(localized: "transcript.search.empty", defaultValue: "No Saved Transcripts"))
                    .font(.headline)
                Text(TranscriptDeviceCopy.saveGuidance(.current))
                    .foregroundStyle(.secondary)
            }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if query.count < TranscriptSearchHelper.minimumQueryLength {
            Text(String(localized: "transcript.search.minimum", defaultValue: "Enter at least two characters to search saved transcripts."))
                .foregroundStyle(.secondary).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.results.isEmpty {
            Text(String(localized: "transcript.search.noMatches", defaultValue: "No matching passages."))
                .foregroundStyle(.secondary).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                resultRows(model)
                if model.hasMoreMatches {
                    Divider()
                    Text(Self.truncatedMessage(limit: model.results.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func resultRows(_ model: TranscriptSearchWindowModel) -> some View {
        #if os(macOS)
        List(selection: Binding(get: { model.selectedResultID }, set: { id in
            guard let id, let result = model.results.first(where: { $0.id == id }) else { return }
            model.select(result)
        })) {
            ForEach(model.results) { result in
                resultRow(result)
                    .padding(.vertical, 5)
                    .tag(result.id)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Self.resultAccessibilityLabel(result))
                    .accessibilityHint(String(localized: "a11y.transcript.search.result.hint",
                        defaultValue: "Open this saved passage without changing playback."))
            }
        }
        .listStyle(.sidebar)
        #else
        List {
            ForEach(model.results) { result in
                // The stack layout pushes the passage, so only the side-by-side layout marks the open row.
                let isOpen = layout == .sideBySide && model.selectedResultID == result.id
                Button {
                    if model.select(result) { showsPassage = true }
                } label: {
                    resultRow(result)
                        .foregroundStyle(.primary)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .listRowBackground(isOpen ? Color.accentColor.opacity(0.14) : nil)
                .accessibilityLabel(Self.resultAccessibilityLabel(result))
                .accessibilityHint(String(localized: "a11y.transcript.search.result.hint",
                    defaultValue: "Open this saved passage without changing playback."))
                .accessibilityAddTraits(isOpen ? .isSelected : [])
            }
        }
        .listStyle(.plain)
        #endif
    }

    private func resultRow(_ result: TranscriptSearchResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(result.episode.episodeTitle).font(.headline)
            Text(result.episode.podcastTitle).font(.caption).foregroundStyle(.secondary)
            Text(result.cue.text).lineLimit(3)
        }
    }

    private static func truncatedMessage(limit: Int) -> String {
        String(localized: "transcript.search.truncated",
               defaultValue: "Showing the first \(limit) matching passages. Type more to narrow the list.",
               comment: "Footer under the Transcript Search results when more passages matched than are listed. Argument 1 is how many are listed.")
    }

    @ViewBuilder
    private func passageReader(_ model: TranscriptSearchWindowModel) -> some View {
        if let passage = model.selectedPassage {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(passage.record.episode.episodeTitle).font(.title2).textSelection(.enabled)
                    Text(passage.record.episode.podcastTitle).foregroundStyle(.secondary)
                    Text(passage.record.source == .generatedOnThisMac
                        ? TranscriptDeviceCopy.generatedSource(.current) : String(localized: "From Podcast"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(String(localized: "Play from here", defaultValue: "Play from here")) {
                        Task { await model.playSelection() }
                    }
                    .disabled(TranscriptSearchResult(episode: passage.record.episode,
                        cue: passage.record.cues[passage.cueIndex], cueIndex: passage.cueIndex,
                        source: passage.record.source, inputSource: passage.record.inputSource).seekPosition == nil)
                    .accessibilityLabel(String(localized: "a11y.transcript.search.play", defaultValue: "Play from here"))
                    .accessibilityHint(String(localized: "a11y.transcript.search.play.hint", defaultValue: "Start this episode at the selected passage."))
                    if let exportController {
                        TranscriptExportControls(controller: exportController, requestMacUnlock: {
                            if let transcriptTools { transcriptTools.requestMacUnlock() }
                            else { unlockPresenter?.requestMacUnlock(from: .transcriptSearchWindow) }
                        })
                    }
                    Spacer()
                }
                if let message = activationMessage(model.activationResult, passage: passage) {
                    Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(passage.record.cues.enumerated()), id: \.offset) { index, cue in
                                let row = Text(cue.text)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(index == passage.cueIndex ? Color.accentColor.opacity(0.14) : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .textSelection(.enabled)
                                    .id(index)
                                if index == passage.cueIndex {
                                    row.accessibilityLabel(Self.selectedPassageAccessibilityLabel(cue.text))
                                        .accessibilityAddTraits(.isSelected)
                                } else {
                                    row
                                }
                            }
                        }
                    }
                    .task(id: PassageScrollIdentity(passage)) {
                        proxy.scrollTo(passage.cueIndex, anchor: .center, reduceMotion: reduceMotion)
                    }
                }
            }.padding(18)
        } else {
            Text(String(localized: "transcript.search.choosePassage", defaultValue: "Select a passage to read its saved transcript."))
                .foregroundStyle(.secondary).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func activationMessage(_ result: TranscriptActivationResult?, passage: TranscriptSavedPassage) -> String? {
        let cue = passage.record.cues[passage.cueIndex]
        if TranscriptSearchResult(episode: passage.record.episode, cue: cue, cueIndex: passage.cueIndex,
            source: passage.record.source, inputSource: passage.record.inputSource).seekPosition == nil {
            return String(localized: "transcript.search.untimed", defaultValue: "This transcript has no usable timing. You can still read it.")
        }
        switch result {
        case .sourceChanged:
            return String(localized: "transcript.search.sourceChanged", defaultValue: "The episode audio has changed. You can still read this saved transcript.")
        case .episodeUnavailable:
            return String(localized: "transcript.search.episodeUnavailable", defaultValue: "This episode is no longer available in your library. You can still read its saved transcript.")
        case .queueCollision:
            return String(localized: "transcript.search.queueCollision", defaultValue: "Another podcast has an episode with the same identifier in playback or Up Next. Finish or remove it before playing this passage.")
        case .superseded:
            return String(localized: "transcript.search.superseded", defaultValue: "Playback was cancelled because the request changed.")
        case .locked:
            return String(localized: "transcript.search.unlockDescription", defaultValue: "Mac Extras enables search across transcripts saved on this Mac. Episode transcripts remain free to read and search.")
        case .untimed:
            return String(localized: "transcript.search.untimed", defaultValue: "This transcript has no usable timing. You can still read it.")
        case .accepted, .none: return nil
        }
    }

    private static func resultAccessibilityLabel(_ result: TranscriptSearchResult) -> String {
        String(format: String(localized: "a11y.transcript.search.result", defaultValue: "%1$@, %2$@, %3$@"),
            result.episode.episodeTitle, result.episode.podcastTitle, result.cue.text)
    }

    private static func selectedPassageAccessibilityLabel(_ text: String) -> String {
        String(format: String(localized: "a11y.transcript.search.passage", defaultValue: "Selected passage: %@."), text)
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

    private func makeExportController(_ model: TranscriptSearchWindowModel) -> TranscriptExportController {
        let transcriptTools = self.transcriptTools
        let composition = self.composition
        let downloads = downloadManager
        let exportInputs = self.exportInputs
        let windowID = exportWindowID
        return TranscriptExportController(currentContext: { [weak model] in
            let live = TranscriptSearchWindowContext(isUnlocked: transcriptTools?.isMacUnlocked ?? false,
                isVisible: exportInputs.isVisible, preferenceRevision: composition.preferenceRevision,
                localeRevision: exportInputs.localeRevision,
                generatedRevision: composition.transcriptGenerator?.transcriptRevision ?? 0,
                publisherRevision: composition.publisherIndexer?.transcriptRevision ?? 0,
                sourceRevision: downloads.settledSourceRevision)
            var ownership = TranscriptExportOwnership(windowID: windowID)
            ownership.windowRevision = exportInputs.windowRevision
            ownership.gateRevision = transcriptTools?.macUnlockRevision ?? 0
            ownership.sourceRevision = live.sourceRevision
            ownership.preferenceRevision = live.preferenceRevision
            ownership.selectionRevision = model?.selectionRevision ?? 0
            let record = model?.context == live && model?.query == exportInputs.query && model?.isLoading == false
                ? model?.selectedPassage?.record : nil
            return .init(ownership: ownership, isVisible: live.isVisible, isUnlocked: live.isUnlocked, record: record)
        }, format: TranscriptExportController.formatSnapshot)
    }

    private func makeModel() -> TranscriptSearchWindowModel {
        let ownership = TranscriptSearchPlayOwnership()
        let audio = playerManager.audioManager
        let player = playerManager
        let downloadManager = self.downloadManager
        let transcriptTools = self.transcriptTools
        let composition = self.composition
        let checkedSources = self.checkedSources
        let sourceMetadata = self.sourceMetadata
        let episodeResolver = self.episodeResolver
        let visibleBinding = $isVisible
        let queryBinding = $query
        let localeBinding = $localeRevision
        // Capture the scene's live value bindings, without retaining its model State through self.
        let currentContext: @MainActor () -> TranscriptSearchWindowContext = {
            TranscriptSearchWindowContext(isUnlocked: transcriptTools?.isMacUnlocked ?? false, isVisible: visibleBinding.wrappedValue,
                preferenceRevision: composition.preferenceRevision, localeRevision: localeBinding.wrappedValue,
                generatedRevision: composition.transcriptGenerator?.transcriptRevision ?? 0,
                publisherRevision: composition.publisherIndexer?.transcriptRevision ?? 0,
                sourceRevision: downloadManager.settledSourceRevision)
        }
        let router = TranscriptSearchPlaybackRouter(
            resolveLocalAudio: { episode in
                do {
                    try await downloadManager.waitForSettledSources()
                    try Task.checkCancellation()
                    await checkedSources.refresh(files: downloadManager.downloadedFiles)
                    try Task.checkCancellation()
                    guard let url = downloadManager.localUrl(for: episode.id.guid) else { return .missing }
                    guard let identity = try await sourceMetadata.verifiedIdentity(guid: episode.id.guid, fileURL: url) else { return .sourceMismatch }
                    try Task.checkCancellation()
                    guard identity.podcastURL == episode.id.feedURL else { return .sourceConflict }
                    guard identity.originalAudioURL == episode.audioURL else { return .sourceMismatch }
                    return .available(url)
                } catch { return .sourceMismatch }
            },
            currentInputIdentity: { checkedSources.identity(for: $0) },
            loadPlaybackSnapshot: { id in try? await episodeResolver?.playbackSnapshot(for: id) },
            activateSnapshotAtWithFence: { snapshot, position, localAudio, routerFence in
                let sceneFence = ownership.sceneFence
                return player.playTranscriptResult(snapshot, at: position, localAudio: localAudio,
                    requiringCurrentRequest: { sceneFence() && routerFence() })
            },
            checkedInputIdentity: { checkedSources.identity(for: $0) },
            context: {
                let model = ownership.model
                return TranscriptPlaybackRequestContext(isUnlocked: transcriptTools?.isMacUnlocked ?? false,
                    isVisible: visibleBinding.wrappedValue && (model?.context.isVisible ?? false), query: queryBinding.wrappedValue,
                    corpusRevision: model?.corpusRevision ?? 0,
                    sourcePreferenceRevision: composition.preferenceRevision,
                    sourceRevision: downloadManager.settledSourceRevision,
                    gateRevision: model?.gateRevision ?? 0, commandRevision: audio.macPlaybackCommandRevision,
                    current: audio.currentItem, queue: audio.queue,
                    isSourceSettled: downloadManager.sourcesAreSettled)
            })
        let model = TranscriptSearchWindowModel(loadSnapshot: {
            await composition.bootstrapIfNeeded()
            try Task.checkCancellation()
            guard let library = composition.libraryStore else { throw TranscriptSearchLoadFailure.unavailable }
            return try await library.loadSnapshot()
        }, prepareCorpus: { try TranscriptLibrarySearch.prepare(records: $0.records) },
            match: { TranscriptLibrarySearch.findMatches(query: $0, in: $1, limit: TranscriptLibrarySearch.displayLimit + 1) },
            activate: { result, fence in
                ownership.sceneFence = fence
                guard fence() else { return .superseded }
                let outcome = await router.activate(result)
                guard fence() else { return .superseded }
                return outcome
            }, currentContext: currentContext, isCurrentQuery: { queryBinding.wrappedValue == $0 })
        ownership.model = model
        return model
    }
}

private enum TranscriptSearchLoadFailure: Error { case unavailable }

/// Export availability runs during body evaluation, when a binding kept by the controller can read its original
/// value instead of the current view state. Update these inputs at the scene events, before invalidating export.
@MainActor private final class TranscriptSearchExportInputs {
    var query = ""
    var isVisible = false
    var localeRevision: UInt64 = 0
    var windowRevision: UInt64 = 0
}

/// Carries the scene's supplied fence into the router's synchronous canonical scheduling boundary.
@MainActor private final class TranscriptSearchPlayOwnership {
    weak var model: TranscriptSearchWindowModel?
    var sceneFence: @MainActor () -> Bool = { false }
}

private struct PassageScrollIdentity: Hashable {
    let episodeID: TranscriptEpisodeID
    let source: TranscriptRecordSource
    let createdAt: Date
    let cueIndex: Int
    init(_ passage: TranscriptSavedPassage) {
        episodeID = passage.record.episode.id
        source = passage.record.source
        createdAt = passage.record.createdAt
        cueIndex = passage.cueIndex
    }
}

/// How Transcript Search arranges its results and the passage reader on iPhone and iPad.
enum TranscriptSearchLayout {
    case stack, sideBySide

    /// A regular-width sheet (an iPad page sheet) shows the list beside the passage; anything narrower pushes the passage.
    static func mode(horizontalSizeClass: UserInterfaceSizeClass?) -> TranscriptSearchLayout {
        horizontalSizeClass == .regular ? .sideBySide : .stack
    }
}
