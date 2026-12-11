import Foundation
import Observation
import OSLog

struct TranscriptSearchWindowContext: Equatable, Sendable {
    var isUnlocked = false
    var isVisible = false
    var preferenceRevision: UInt64 = 0
    var localeRevision: UInt64 = 0
    var generatedRevision: UInt64 = 0
    var publisherRevision: UInt64 = 0
    var sourceRevision: UInt64 = 0
}

struct TranscriptSavedPassage: Sendable {
    let record: TranscriptRecord
    let cueIndex: Int
}

enum TranscriptSearchWindowFailure: Equatable, Sendable { case loadingFailed }

/// Owns copied saved content, its derived warm corpus and every suspended publication.
@Observable @MainActor
final class TranscriptSearchWindowModel {
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcript")
    private static let transcriptionLogger = Logger(subsystem: "com.yourpods", category: "transcription")
    private(set) var context = TranscriptSearchWindowContext()
    private(set) var query = ""
    private(set) var corpusRevision: UInt64 = 0
    private(set) var requestRevision: UInt64 = 0
    private(set) var gateRevision: UInt64 = 0
    private(set) var results: [TranscriptSearchResult] = []
    private(set) var selectedPassage: TranscriptSavedPassage?
    /// Changes with selected immutable snapshots, including clearing and same-revision corpus publication.
    private(set) var selectionRevision: UInt64 = 0
    private(set) var unreadableRecordCount = 0
    /// Whether the query matched more passages than `results` lists.
    private(set) var hasMoreMatches = false
    private(set) var isLoading = false
    private(set) var isSearching = false
    private(set) var failure: TranscriptSearchWindowFailure?
    private(set) var activationResult: TranscriptActivationResult?
    private(set) var savedRecordCount = 0
    var selectedResultID: String? { selectedResult?.id }
    /// Whether the saved transcripts and their prepared corpus are in memory. For tests.
    var holdsCorpus: Bool { snapshot != nil || corpus != nil }

    @ObservationIgnored private let loadSnapshot: @MainActor () async throws -> TranscriptLibrarySnapshot
    @ObservationIgnored private let prepareCorpus: @Sendable (TranscriptLibrarySnapshot) async throws -> TranscriptSearchCorpus
    @ObservationIgnored private let match: @Sendable (String, TranscriptSearchCorpus) async -> [TranscriptSearchResult]
    @ObservationIgnored private let activate: @MainActor (TranscriptSearchResult, @escaping @MainActor () -> Bool) async -> TranscriptActivationResult
    @ObservationIgnored private let currentContext: (@MainActor () -> TranscriptSearchWindowContext)?
    @ObservationIgnored private let isCurrentQuery: @MainActor (String) -> Bool
    @ObservationIgnored private let resultLimit: Int
    @ObservationIgnored private var snapshot: TranscriptLibrarySnapshot?
    @ObservationIgnored private var corpus: TranscriptSearchCorpus?
    @ObservationIgnored private var selectedResult: TranscriptSearchResult?
    @ObservationIgnored private var loadToken: UUID?
    @ObservationIgnored private var matchToken: UUID?
    @ObservationIgnored private var activationToken: UUID?
    @ObservationIgnored private var loadTask: Task<TranscriptLibrarySnapshot, any Error>?
    @ObservationIgnored private var preparationTask: Task<TranscriptSearchCorpus, any Error>?
    @ObservationIgnored private var matchTask: Task<[TranscriptSearchResult], Never>?
    @ObservationIgnored private var sourceRematchTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshToken: UUID?
    @ObservationIgnored private var refreshAgain = false

    init(loadSnapshot: @escaping @MainActor () async throws -> TranscriptLibrarySnapshot,
         prepareCorpus: @escaping @Sendable (TranscriptLibrarySnapshot) async throws -> TranscriptSearchCorpus,
         match: @escaping @Sendable (String, TranscriptSearchCorpus) async -> [TranscriptSearchResult],
         activate: @escaping @MainActor (TranscriptSearchResult, @escaping @MainActor () -> Bool) async -> TranscriptActivationResult,
         currentContext: (@MainActor () -> TranscriptSearchWindowContext)? = nil,
         isCurrentQuery: @escaping @MainActor (String) -> Bool = { _ in true },
         resultLimit: Int = TranscriptLibrarySearch.displayLimit) {
        self.loadSnapshot = loadSnapshot
        self.prepareCorpus = prepareCorpus
        self.match = match
        self.activate = activate
        self.currentContext = currentContext
        self.isCurrentQuery = isCurrentQuery
        self.resultLimit = max(resultLimit, 1)
    }

    func updateContext(_ context: TranscriptSearchWindowContext) async {
        let previous = self.context
        guard previous != context else {
            // The same context again with nothing loaded: the call that applied it was cancelled mid-load and left the
            // load unfinished. A sheet's `.onAppear` restarts the view's `.task(id:)` just after its first load starts.
            guard context.isVisible, context.isUnlocked, corpus == nil, failure == nil else { return }
            Self.transcriptionLogger.info("Transcript search reloads saved transcripts left unloaded by a cancelled caller")
            await reload()
            return
        }
        self.context = context
        if previous.isUnlocked != context.isUnlocked { gateRevision &+= 1 }
        invalidateActivation()
        guard context.isVisible, context.isUnlocked else {
            cancelWork()
            clearResults()
            failure = nil
            // Every saved transcript, and the corpus prepared from them, leave memory with the window.
            // Showing it again loads them, as a first show does.
            snapshot = nil
            corpus = nil
            return
        }
        let contentChanged = previous.generatedRevision != context.generatedRevision
            || previous.publisherRevision != context.publisherRevision
        let needsLoad = !previous.isVisible || !previous.isUnlocked
            || previous.preferenceRevision != context.preferenceRevision
            || previous.localeRevision != context.localeRevision
        if needsLoad {
            await reload()
        } else if contentChanged {
            // A transcript was saved. What is open stays open; the replacement is swapped in when it is ready.
            if corpus != nil, !isLoading { await refreshInBackground() } else { await reload() }
        } else if previous.sourceRevision != context.sourceRevision {
            // Source events withdraw pending playback authorization; saved text is still readable.
            rematchAfterSourceChange()
        }
    }

    /// Source events do not restart the saved-record loader or its in-memory preparation.
    func updateSourceRevision(_ revision: UInt64) {
        guard context.sourceRevision != revision else { return }
        context.sourceRevision = revision
        invalidateActivation()
        rematchAfterSourceChange()
    }

    func updateQuery(_ query: String) async {
        sourceRematchTask?.cancel()
        sourceRematchTask = nil
        await matchQuery(query)
    }

    private func matchQuery(_ query: String) async {
        self.query = query
        matchTask?.cancel()
        matchTask = nil
        invalidateActivation()
        clearResults()
        requestRevision &+= 1
        let token = UUID()
        matchToken = token
        let ownedContext = context
        let ownedRevision = corpusRevision
        guard context.isVisible, context.isUnlocked, !isLoading,
              query.count >= TranscriptSearchHelper.minimumQueryLength, let corpus else {
            isSearching = false
            return
        }
        isSearching = true
        let match = self.match
        let task = Task.detached { await match(query, corpus) }
        matchTask = task
        let hits = await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        guard matchToken == token, context == ownedContext,
              (currentContext?() ?? context) == ownedContext,
              isCurrentQuery(query), corpusRevision == ownedRevision else { return }
        matchTask = nil
        isSearching = false
        guard !Task.isCancelled, !task.isCancelled else { return }
        publish(hits)
    }

    /// The list is bounded: a common two-letter query would otherwise hand the main actor and the list a row
    /// for most cues of the library on every keystroke. One extra hit from the matcher is enough to know more exist.
    private func publish(_ hits: [TranscriptSearchResult]) {
        hasMoreMatches = hits.count > resultLimit
        results = hasMoreMatches ? Array(hits.prefix(resultLimit)) : hits
    }

    func retry() async {
        guard context.isVisible, context.isUnlocked else { return }
        await reload()
    }

    /// Visibility is withdrawn synchronously before any deferred canonical playback can run. The saved transcripts and their
    /// corpus leave memory with the window or sheet, as they do on hide; showing it again loads them.
    func close() {
        context.isVisible = false
        requestRevision &+= 1
        invalidateActivation()
        cancelWork()
        clearResults()
        failure = nil
        snapshot = nil
        corpus = nil
    }

    @discardableResult func select(_ result: TranscriptSearchResult) -> Bool {
        selectionRevision &+= 1
        invalidateActivation()
        selectedPassage = nil
        selectedResult = nil
        guard context.isVisible, context.isUnlocked, (currentContext?() ?? context) == context,
              isCurrentQuery(query), !isLoading,
              results.contains(where: { Self.samePassage($0, result) }),
              let passage = savedPassage(for: result) else { return false }
        selectedPassage = passage
        selectedResult = result
        return true
    }

    /// The saved record behind a result, only while it still holds exactly the cue the result showed.
    private func savedPassage(for result: TranscriptSearchResult) -> TranscriptSavedPassage? {
        guard let record = snapshot?.records.first(where: {
            Self.sameDescriptor($0.episode, result.episode) && $0.source == result.source
                && $0.inputSource == result.inputSource
        }), record.cues.indices.contains(result.cueIndex),
        Self.sameCue(record.cues[result.cueIndex], result.cue) else { return nil }
        return TranscriptSavedPassage(record: record, cueIndex: result.cueIndex)
    }

    func playSelection() async -> TranscriptActivationResult {
        guard context.isUnlocked else { return .locked }
        guard context.isVisible, let selectedResult else { return .superseded }
        guard selectedResult.seekPosition != nil else {
            activationResult = .untimed
            return .untimed
        }
        let token = UUID()
        activationToken = token
        activationResult = nil
        let ownedContext = context
        let ownedQuery = query
        let ownedRequest = requestRevision
        let ownedCorpus = corpusRevision
        let fence: @MainActor () -> Bool = { [weak self] in
            guard let self, !Task.isCancelled else { return false }
            return self.activationToken == token && self.context == ownedContext
                && (self.currentContext?() ?? self.context) == ownedContext && self.isCurrentQuery(ownedQuery)
                && self.context.isVisible && self.context.isUnlocked && self.query == ownedQuery
                && self.requestRevision == ownedRequest && self.corpusRevision == ownedCorpus
                && self.selectedResult.map { Self.samePassage($0, selectedResult) } == true
        }
        let outcome = await activate(selectedResult, fence)
        guard fence() else { return .superseded }
        activationResult = outcome
        return outcome
    }

    /// Load a replacement library while the current one stays on screen, then swap it in.
    ///
    /// Joins a refresh already in flight instead of starting another: however many saves land while it runs,
    /// the library is read once more afterwards, not once per save. The work belongs to the model, not to the
    /// caller, so the view restarting its task for the next revision does not cancel it.
    private func refreshInBackground() async {
        if let refreshTask {
            refreshAgain = true
            await refreshTask.value
            return
        }
        let token = UUID()
        refreshToken = token
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.refreshAgain = false
                await self.refreshOnce(token: token)
            } while self.refreshAgain && self.refreshToken == token && !Task.isCancelled
            if self.refreshToken == token {
                self.refreshTask = nil
                self.refreshToken = nil
            }
        }
        refreshTask = task
        await task.value
    }

    private func refreshOnce(token: UUID) async {
        let ownedContext = context
        let ownedQuery = query
        let load = self.loadSnapshot
        let prepare = self.prepareCorpus
        let match = self.match
        let loading = Task { try await load() }
        do {
            let loaded = try await withTaskCancellationHandler { try await loading.value } onCancel: { loading.cancel() }
            try Task.checkCancellation()
            guard ownsRefresh(token, context: ownedContext) else { return }
            let preparing = Task.detached { try await prepare(loaded) }
            let prepared = try await withTaskCancellationHandler { try await preparing.value } onCancel: { preparing.cancel() }
            try Task.checkCancellation()
            guard ownsRefresh(token, context: ownedContext) else { return }
            var hits: [TranscriptSearchResult]?
            if ownedQuery.count >= TranscriptSearchHelper.minimumQueryLength {
                let matching = Task.detached { await match(ownedQuery, prepared) }
                hits = await withTaskCancellationHandler { await matching.value } onCancel: { matching.cancel() }
                try Task.checkCancellation()
                guard ownsRefresh(token, context: ownedContext) else { return }
            }
            swapIn(loaded, prepared, hits: hits, forQuery: ownedQuery)
        } catch {
            guard ownsRefresh(token, context: ownedContext) else { return }
            // The window keeps what it was showing; the next saved transcript or reopening tries again.
            Self.logger.error("Saved transcripts could not be refreshed in the background")
        }
    }

    /// The refreshed library replaces the shown one in one step: corpus, results and the open passage together.
    private func swapIn(_ loaded: TranscriptLibrarySnapshot, _ prepared: TranscriptSearchCorpus,
                        hits: [TranscriptSearchResult]?, forQuery ownedQuery: String) {
        let openResult = selectedResult
        let openPassage = selectedPassage
        matchTask?.cancel(); matchTask = nil; matchToken = nil
        sourceRematchTask?.cancel(); sourceRematchTask = nil
        isSearching = false
        invalidateActivation()
        snapshot = loaded
        corpus = prepared
        corpusRevision = loaded.revision
        savedRecordCount = loaded.records.count
        unreadableRecordCount = loaded.unreadableRecordCount
        requestRevision &+= 1
        if query == ownedQuery {
            publish(hits ?? [])
            // The passage being read stays open while the record behind it still holds the same cue. The
            // selection revision, which fences exports, moves only when what is selected actually changed.
            if let openResult, let passage = savedPassage(for: openResult) {
                selectedPassage = passage
                selectedResult = openResult
                if !Self.sameRecordContent(openPassage?.record, passage.record) { selectionRevision &+= 1 }
            } else {
                selectedPassage = nil
                selectedResult = nil
                if openPassage != nil { selectionRevision &+= 1 }
            }
        } else {
            // The query changed while the replacement was loading: the settled query owns the results.
            selectionRevision &+= 1
            let settled = query
            Task { [weak self] in await self?.updateQuery(settled) }
        }
    }

    private static func sameRecordContent(_ lhs: TranscriptRecord?, _ rhs: TranscriptRecord) -> Bool {
        guard let lhs else { return false }
        return lhs.source == rhs.source && lhs.createdAt == rhs.createdAt && lhs.inputSource == rhs.inputSource
            && lhs.languageIdentifier == rhs.languageIdentifier && lhs.cues == rhs.cues
            && sameDescriptor(lhs.episode, rhs.episode)
    }

    private func ownsRefresh(_ token: UUID, context captured: TranscriptSearchWindowContext) -> Bool {
        let live = currentContext?() ?? context
        return refreshToken == token && !Task.isCancelled && context.isVisible && context.isUnlocked
            && live.isVisible && live.isUnlocked
            && context.preferenceRevision == captured.preferenceRevision
            && context.localeRevision == captured.localeRevision
            && live.preferenceRevision == captured.preferenceRevision
            && live.localeRevision == captured.localeRevision
    }

    private func reload() async {
        cancelWork()
        clearResults()
        invalidateActivation()
        corpus = nil
        requestRevision &+= 1
        let token = UUID()
        loadToken = token
        let ownedContext = context
        failure = nil
        isLoading = true
        let load = self.loadSnapshot
        let task = Task { try await load() }
        loadTask = task
        do {
            let snapshot = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard ownsLoad(token, context: ownedContext), !task.isCancelled else { return }
            loadTask = nil
            let prepare = self.prepareCorpus
            let worker = Task.detached { try await prepare(snapshot) }
            preparationTask = worker
            let prepared = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            guard ownsLoad(token, context: ownedContext), !worker.isCancelled else { return }
            preparationTask = nil
            self.snapshot = snapshot
            selectionRevision &+= 1
            corpus = prepared
            corpusRevision = snapshot.revision
            savedRecordCount = snapshot.records.count
            unreadableRecordCount = snapshot.unreadableRecordCount
            isLoading = false
            await updateQuery(query)
        } catch {
            guard ownsLoad(token, context: ownedContext) else { return }
            loadTask = nil
            preparationTask = nil
            isLoading = false
            if !(error is CancellationError), !Task.isCancelled {
                failure = .loadingFailed
            }
        }
    }

    private func invalidateActivation() {
        activationToken = nil
        activationResult = nil
    }

    private func rematchAfterSourceChange() {
        let needsReplacement = isSearching || sourceRematchTask != nil
        sourceRematchTask?.cancel()
        sourceRematchTask = nil
        matchTask?.cancel()
        matchTask = nil
        matchToken = nil
        isSearching = false
        requestRevision &+= 1
        // Finished saved-text results/passages remain readable; replace only cancelled work.
        guard needsReplacement, context.isVisible, context.isUnlocked, !isLoading, corpus != nil,
              query.count >= TranscriptSearchHelper.minimumQueryLength else { return }
        let ownedContext = context
        let ownedQuery = query
        sourceRematchTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.context == ownedContext,
                  (self.currentContext?() ?? self.context) == ownedContext,
                  self.query == ownedQuery, self.isCurrentQuery(ownedQuery) else { return }
            await self.matchQuery(ownedQuery)
            if !Task.isCancelled { self.sourceRematchTask = nil }
        }
    }

    private func ownsLoad(_ token: UUID, context captured: TranscriptSearchWindowContext) -> Bool {
        let live = currentContext?() ?? context
        return loadToken == token && live.isVisible && live.isUnlocked
            && live.preferenceRevision == captured.preferenceRevision
            && live.localeRevision == captured.localeRevision
            && live.generatedRevision == captured.generatedRevision
            && live.publisherRevision == captured.publisherRevision
            && context.isVisible && context.isUnlocked
            && context.isVisible == captured.isVisible && context.isUnlocked == captured.isUnlocked
            && context.preferenceRevision == captured.preferenceRevision
            && context.localeRevision == captured.localeRevision
            && context.generatedRevision == captured.generatedRevision
            && context.publisherRevision == captured.publisherRevision
    }

    private func clearResults() {
        selectionRevision &+= 1
        results = []
        hasMoreMatches = false
        selectedPassage = nil
        selectedResult = nil
    }

    private func cancelWork() {
        refreshToken = nil
        refreshAgain = false
        refreshTask?.cancel()
        refreshTask = nil
        loadToken = nil
        matchToken = nil
        loadTask?.cancel()
        preparationTask?.cancel()
        matchTask?.cancel()
        sourceRematchTask?.cancel()
        loadTask = nil
        preparationTask = nil
        matchTask = nil
        sourceRematchTask = nil
        isLoading = false
        isSearching = false
    }

    private static func samePassage(_ lhs: TranscriptSearchResult, _ rhs: TranscriptSearchResult) -> Bool {
        lhs.cueIndex == rhs.cueIndex && lhs.source == rhs.source && lhs.inputSource == rhs.inputSource
            && sameDescriptor(lhs.episode, rhs.episode) && sameCue(lhs.cue, rhs.cue)
    }

    private static func sameCue(_ lhs: TranscriptCue, _ rhs: TranscriptCue) -> Bool {
        Data(lhs.text.utf8) == Data(rhs.text.utf8) && lhs.start.bitPattern == rhs.start.bitPattern
            && lhs.duration.bitPattern == rhs.duration.bitPattern
    }

    private static func sameDescriptor(_ lhs: TranscriptEpisodeDescriptor, _ rhs: TranscriptEpisodeDescriptor) -> Bool {
        lhs.id == rhs.id && lhs.audioURL == rhs.audioURL && lhs.transcriptURL == rhs.transcriptURL
            && lhs.transcriptType == rhs.transcriptType && lhs.episodeTitle == rhs.episodeTitle
            && lhs.podcastTitle == rhs.podcastTitle && lhs.feedLanguage == rhs.feedLanguage
            && lhs.durationSeconds == rhs.durationSeconds && lhs.publishedAt == rhs.publishedAt
            && lhs.artworkURL == rhs.artworkURL
    }
}
