// YourPods/YourPods/Services/Import/PodcastImporter.swift
import Foundation
import Observation
import os

/// The one importer every entry point talks to: the review, the add queue and Can't Add.
/// It reaches the library only through `ImportLibrary`.
@MainActor
@Observable
final class PodcastImporter {
    /// Feeds checked at once: the same window as `PodcastManager.maxConcurrentFetches`.
    static let fetchWidth = 10
    /// Parsed feeds kept for the review; shows past this are fetched again at their turn.
    static let parsedFeedLimit = 150
    /// The parsed episodes kept for the review are bounded by size as well as by count: 64 MiB, approximate.
    static let defaultParsedFeedByteBudget = 64 * 1_024 * 1_024
    private let parsedFeedByteBudget: Int

    var review: ImportReview?
    var queue: [ImportQueueItem] = []
    var progress: ImportProgress?
    var attention: [ImportAttentionItem] = []
    /// The source screen shows the review inline while it's on screen, so the root doesn't stack a second sheet.
    var isSourceScreenVisible = false
    /// Drives the Can't Add sheet the banner opens.
    var isShowingAttention = false

    var hasHeldInput: Bool { !held.isEmpty }
    var cachedFeedCount: Int { cachedFeeds.count }

    let library: any ImportLibrary
    let fetcher: any ImportFeedFetching
    let resolver: any AppleShowResolving
    let announce: @MainActor (ImportAnnouncement) -> Void
    let logger = Logger(subsystem: "com.yourpods", category: "import")

    /// Input that arrived before a profile existed (a file opened on a fresh install).
    @ObservationIgnored private var held: [(candidates: [ImportCandidate], recoveredCount: Int?)] = []
    /// Rows still to be checked, or being checked, by id. A queued row keeps its job after the review closes.
    @ObservationIgnored var jobs: [UUID: ImportCandidate] = [:]
    @ObservationIgnored var pendingChecks: [UUID] = []
    @ObservationIgnored var cachedFeeds: [UUID: ImportedFeed] = [:]
    @ObservationIgnored var readyKeys: [UUID: Set<String>] = [:]
    @ObservationIgnored var queuedIDs: Set<UUID> = []
    @ObservationIgnored var queuedKeys: Set<String> = []
    @ObservationIgnored var outcomes: [UUID: QueueOutcome] = [:]
    @ObservationIgnored var waiters: [UUID: CheckedContinuation<QueueOutcome, Never>] = [:]
    @ObservationIgnored var checkTask: Task<Void, Never>?
    @ObservationIgnored var runTask: Task<Void, Never>?
    /// Set by Stop while a runner exists. The runner finishes the show it is adding, sends the adds with one sync and
    /// doesn't announce a finish. The runner clears it, and a new runner starts with it clear.
    @ObservationIgnored var stopRequested = false
    /// Counts the banners started. A show that was being added under an earlier banner is never counted on a newer one.
    @ObservationIgnored var progressGeneration = 0

    /// What the add queue gets for one row.
    enum QueueOutcome: Sendable {
        case ready(ImportCandidate)
        case alreadyInLibrary
        case failed(ImportProblem, ImportCandidate)
        case cancelled
    }

    init(library: any ImportLibrary, fetcher: any ImportFeedFetching, resolver: any AppleShowResolving,
         parsedFeedByteBudget: Int = PodcastImporter.defaultParsedFeedByteBudget,
         announce: @escaping @MainActor (ImportAnnouncement) -> Void = { _ in }) {
        self.parsedFeedByteBudget = parsedFeedByteBudget
        self.library = library
        self.fetcher = fetcher
        self.resolver = resolver
        self.announce = announce
    }

    // MARK: - Input

    /// Opens a review, or merges into the open one without duplicates. Held when there's no profile yet.
    func begin(_ candidates: [ImportCandidate], recoveredCount: Int? = nil, isRetry: Bool = false) {
        guard library.activeProfileId != nil else {
            held.append((candidates, recoveredCount))
            logger.info("Import: holding \(candidates.count) show(s) until a profile exists")
            return
        }
        var current = review ?? ImportReview(origin: candidates.first?.origin ?? .link, isRetry: isRetry)
        if !isRetry { current.isRetry = false }    // anything but a retry is a fresh import, even merged into a retry review
        if let recoveredCount { current.recoveredCount = (current.recoveredCount ?? 0) + recoveredCount }
        current.fileProblem = nil
        var known = Set(current.rows.flatMap { inputKeys($0.candidate).union(readyKeys[$0.id] ?? []) })
        let inLibrary = libraryKeys().union(queuedKeys)
        for candidate in candidates {
            let keys = inputKeys(candidate)
            if !keys.isEmpty, !keys.isDisjoint(with: known) { continue }
            known.formUnion(keys)
            if let problem = candidate.problem ?? (keys.isEmpty ? .notFound : nil) {
                current.rows.append(ImportRow(id: candidate.id, candidate: candidate, status: .failed(problem), isSelected: false))
            } else if !keys.isDisjoint(with: inLibrary) {
                current.rows.append(ImportRow(id: candidate.id, candidate: candidate, status: .inLibrary, isSelected: false))
            } else {
                current.rows.append(ImportRow(id: candidate.id, candidate: candidate, status: .checking, isSelected: true))
                jobs[candidate.id] = candidate
                pendingChecks.append(candidate.id)
            }
        }
        review = current
        startChecking()
    }

    func open(_ outcome: ImportFileOutcome, fileName: String) {
        switch outcome {
        case .candidates(let candidates, let recoveredCount):
            begin(candidates, recoveredCount: recoveredCount)
        case .problem(let problem):
            logger.info("Import: a file gave nothing to review")
            // A bad second file doesn't disturb an open review.
            guard review == nil, library.activeProfileId != nil else { return }
            review = ImportReview(origin: .file(name: fileName), fileProblem: problem)
        }
    }

    /// Reads off the main actor, then opens the review.
    func openFile(at url: URL) async {
        let outcome = await Task.detached(priority: .userInitiated) { ImportFileReader.read(fileAt: url) }.value
        open(outcome, fileName: url.lastPathComponent)
    }

    func openLinks(_ text: String, origin: ImportOrigin) {
        let candidates = ImportLinkReader.read(text, origin: origin)
        guard !candidates.isEmpty else {
            if review == nil, library.activeProfileId != nil {
                review = ImportReview(origin: origin, fileProblem: .noPodcasts)
            }
            return
        }
        begin(candidates)
    }

    func releaseHeldInput() {
        guard library.activeProfileId != nil, !held.isEmpty else { return }
        let input = held
        held = []
        for batch in input { begin(batch.candidates, recoveredCount: batch.recoveredCount) }
    }

    // MARK: - Selection

    func toggle(_ id: UUID) {
        updateRow(id) { row in if row.isSelectable { row.isSelected.toggle() } }
    }

    func selectAll() {
        updateRows { row in if row.isSelectable { row.isSelected = true } }
    }

    func selectNone() {
        updateRows { $0.isSelected = false }
    }

    func setFolder(_ folder: String?, selected: Bool) {
        updateRows { row in if row.candidate.folder == folder, row.isSelectable { row.isSelected = selected } }
    }

    func setSearchText(_ text: String) {
        review?.searchText = text
    }

    /// Cancel on the review: nothing is added and every parsed feed is dropped.
    func cancelReview() {
        guard let current = review else { return }
        for row in current.rows {
            jobs[row.id] = nil
            cachedFeeds[row.id] = nil
        }
        pendingChecks.removeAll { jobs[$0] == nil }
        readyKeys = [:]
        review = nil
        if queue.isEmpty {
            checkTask?.cancel()
            checkTask = nil
        }
    }

    /// A profile switch cancels the review and the queue, runs no sync, then releases any held input.
    func profileDidChange() {
        checkTask?.cancel()
        checkTask = nil
        runTask?.cancel()
        runTask = nil
        resumeWaiters()
        review = nil
        queue = []
        progress = nil
        attention = []
        isShowingAttention = false
        jobs = [:]
        pendingChecks = []
        cachedFeeds = [:]
        readyKeys = [:]
        queuedIDs = []
        queuedKeys = []
        outcomes = [:]
        releaseHeldInput()
    }

    /// Returns when checking has finished.
    func waitForChecks() async {
        while let task = checkTask {
            await task.value
            if checkTask == task { return }
        }
    }

    /// Returns when the add queue has finished.
    func waitForQueue() async {
        while let task = runTask {
            await task.value
            if runTask == task { return }
        }
    }

    // MARK: - Checking

    private func startChecking() {
        guard checkTask == nil, !pendingChecks.isEmpty else { return }
        checkTask = Task { [weak self] in
            await self?.drainChecks()
        }
    }

    private func drainChecks() async {
        while !pendingChecks.isEmpty, !Task.isCancelled {
            let ids = pendingChecks
            pendingChecks.removeAll()
            await resolveAppleRows(ids)
            await checkFeeds(ids)
        }
        guard !Task.isCancelled else { return }    // a cancel already reset `checkTask`
        checkTask = nil
        if let current = review, !current.rows.isEmpty, !current.isChecking {
            announce(.checkingFinished(ready: current.rows.filter { $0.status == .ready }.count,
                                       cantAdd: current.cantAddRows.count))
        }
    }

    /// One Apple lookup for every row in the batch that has only an Apple ID.
    private func resolveAppleRows(_ ids: [UUID]) async {
        let appleIDs = ids.compactMap { id -> Int? in
            guard let job = jobs[id], job.feedURL == nil else { return nil }
            return job.appleID
        }
        guard !appleIDs.isEmpty else { return }
        let resolved = await resolver.resolve(appleIDs)
        guard !Task.isCancelled else { return }
        for id in ids {
            guard var job = jobs[id], job.feedURL == nil, let appleID = job.appleID else { continue }
            // An ID the resolver left out has no key (it drops non-positive IDs), and asking again can't help.
            let (show, failure) = Self.appleOutcome(resolved[appleID] ?? .notFound(nil))
            job.title = show?.collectionName ?? job.title
            job.publisher = show?.artistName ?? job.publisher
            job.artworkURL = show?.artworkUrl600 ?? job.artworkURL
            job.feedURL = failure == nil ? show?.feedUrl : nil
            jobs[id] = job
            updateRow(id) { $0.candidate = job }
            if let failure { finish(id, with: .failure(failure)) }
        }
    }

    private struct CheckJob: Sendable {
        let id: UUID
        let feedURL: String
        let credentials: FeedCredentials?
    }

    /// Feeds checked `fetchWidth` at a time; each result is applied on the main actor as it lands.
    private func checkFeeds(_ ids: [UUID]) async {
        let work = ids.compactMap { id -> CheckJob? in
            guard let job = jobs[id], let feedURL = job.feedURL else { return nil }
            return CheckJob(id: id, feedURL: feedURL, credentials: job.credentials)
        }
        guard !work.isEmpty else { return }
        let fetcher = self.fetcher
        await withTaskGroup(of: (UUID, Result<ImportedFeed, ImportProblem>).self) { group in
            var remaining = work[...]
            for job in remaining.prefix(Self.fetchWidth) {
                group.addTask {
                    (job.id, await ImportFeedCheck.check(feedURL: job.feedURL, credentials: job.credentials, fetcher: fetcher))
                }
            }
            remaining = remaining.dropFirst(Self.fetchWidth)
            while let next = await group.next() {
                // `ImportFeedCheck` reports a cancelled check as `.unreachable`. That says nothing about the show,
                // so a cancelled check is never applied: it must not become a Can't Add row.
                if Task.isCancelled {
                    group.cancelAll()
                    continue
                }
                finish(next.0, with: next.1)
                // A row that lost its job (unticked at Add, dropped by Stop or Cancel) is never fetched: its place goes
                // to the next row that still wants one.
                while let job = remaining.popFirst() {
                    guard jobs[job.id] != nil else { continue }
                    group.addTask {
                        (job.id, await ImportFeedCheck.check(feedURL: job.feedURL, credentials: job.credentials, fetcher: fetcher))
                    }
                    break
                }
            }
        }
    }

    /// Applies one row's check to its review row, or hands it to the queue when the row was already added.
    private func finish(_ id: UUID, with result: Result<ImportedFeed, ImportProblem>) {
        guard var candidate = jobs.removeValue(forKey: id) else { return }
        let queued = queuedIDs.contains(id)
        guard queued || rowIndex(id) != nil else {    // unticked and gone: dropped
            logger.debug("Import: a check finished for a row that is gone")
            return
        }

        switch result {
        case .failure(let problem):
            updateRow(id) { $0.candidate = candidate; $0.status = .failed(problem); $0.isSelected = false }
            if queued { deliver(.failed(problem, candidate), to: id) }

        case .success(let feed):
            let inputURL = candidate.feedURL
            // A password never follows a show to another host, or down from https to http: the same rule
            // `ImportFeedCheck` and every redirect apply (`RedirectAuthPolicy`).
            if candidate.credentials != nil, let inputURL,
               !RedirectAuthPolicy.allowsAuthHeader(from: URL(string: inputURL), to: URL(string: feed.feedURL)) {
                candidate.credentials = nil
                logger.info("Import: a show moved, so its saved sign-in was not kept")
            }
            candidate.feedURL = feed.feedURL
            if !feed.podcast.title.isEmpty { candidate.title = feed.podcast.title }
            candidate.publisher = feed.podcast.author ?? feed.podcast.publisher ?? candidate.publisher
            candidate.artworkURL = feed.podcast.logoUrl ?? candidate.artworkURL
            var keys: Set<String> = [feed.feedURL]
            if let inputURL { keys.insert(inputURL) }
            if let moved = feed.podcast.newFeedUrl, !moved.isEmpty { keys.insert(moved) }
            if let guid = feed.podcast.podcastGuid, !guid.isEmpty { keys.insert("guid:" + guid) }

            if !keys.isDisjoint(with: libraryKeys()) || (!queued && !keys.isDisjoint(with: queuedKeys)) {
                updateRow(id) { $0.candidate = candidate; $0.status = .inLibrary; $0.isSelected = false }
                if queued { deliver(.alreadyInLibrary, to: id) }
                return
            }
            if queued {
                queuedKeys.formUnion(keys)
                cacheParsedFeed(feed, for: id)
                deliver(.ready(candidate), to: id)
                return
            }
            // A later row repeating an earlier one goes, whichever finished first.
            if let other = readyKeys.first(where: { !$0.value.isDisjoint(with: keys) })?.key {
                logger.debug("Import: dropped a later duplicate of a show already in the review")
                if (rowIndex(other) ?? .max) < (rowIndex(id) ?? .max) {
                    removeRow(id)
                    return
                }
                removeRow(other)
            }
            readyKeys[id] = keys
            cacheParsedFeed(feed, for: id)
            updateRow(id) { $0.candidate = candidate; $0.status = .ready }
        }
    }

    /// Keeps a show's parsed episodes for the review while both bounds hold: `parsedFeedLimit` shows and
    /// `parsedFeedByteBudget` bytes. A show past either is fetched again at its turn.
    private func cacheParsedFeed(_ feed: ImportedFeed, for id: UUID) {
        guard cachedFeeds.count < Self.parsedFeedLimit else { return }
        let cachedBytes = cachedFeeds.values.reduce(0) { $0 + $1.approximateBytes }
        guard cachedBytes + feed.approximateBytes <= parsedFeedByteBudget else {
            logger.debug("Import: parsed-feed cache is at its size budget; this show is fetched again at its turn")
            return
        }
        cachedFeeds[id] = feed
    }

    // MARK: - Queue hand-off

    func deliver(_ outcome: QueueOutcome, to id: UUID) {
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(returning: outcome)
        } else {
            outcomes[id] = outcome
        }
    }

    func outcome(for id: UUID) async -> QueueOutcome {
        if let ready = outcomes.removeValue(forKey: id) { return ready }
        return await withCheckedContinuation { waiters[id] = $0 }
    }

    func resumeWaiters() {
        let pending = waiters
        waiters = [:]
        for waiter in pending.values { waiter.resume(returning: .cancelled) }
    }

    // MARK: - Helpers

    func inputKeys(_ candidate: ImportCandidate) -> Set<String> {
        var keys: Set<String> = []
        if let feedURL = candidate.feedURL { keys.insert(feedURL) }
        if let appleID = candidate.appleID { keys.insert("apple:\(appleID)") }
        return keys
    }

    func libraryKeys() -> Set<String> {
        library.subscribedFeedURLs().union(library.subscribedPodcastGuids().map { "guid:" + $0 })
    }

    private func rowIndex(_ id: UUID) -> Int? {
        review?.rows.firstIndex { $0.id == id }
    }

    private func updateRow(_ id: UUID, _ change: (inout ImportRow) -> Void) {
        guard var current = review, let index = current.rows.firstIndex(where: { $0.id == id }) else { return }
        change(&current.rows[index])
        review = current
    }

    private func updateRows(_ change: (inout ImportRow) -> Void) {
        guard var current = review else { return }
        for index in current.rows.indices { change(&current.rows[index]) }
        review = current
    }

    private func removeRow(_ id: UUID) {
        review?.rows.removeAll { $0.id == id }
        readyKeys[id] = nil
        cachedFeeds[id] = nil
    }

    /// Apple's answer for one ID: the entry to name the row with, and the problem when there's no address.
    private static func appleOutcome(_ resolution: AppleShowResolution) -> (AppleShow?, ImportProblem?) {
        switch resolution {
        case .found(let show): return (show, nil)
        case .notFound(let show): return (show, .notFound)
        case .unreachable: return (nil, .unreachable)
        }
    }
}
