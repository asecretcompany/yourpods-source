// YourPods/YourPods/Services/Import/PodcastImporter+Queue.swift
import Foundation

extension PodcastImporter {

    /// Add on the review: the ticked rows join the queue in list order, Can't Add rows go to the Can't Add list,
    /// unticked rows' parsed feeds are dropped, and the review closes.
    func add() {
        guard let current = review else { return }
        // An Add that starts a new banner replaces the finished one, so its Can't Add rows go with it: the banner, its count
        // and its list describe one import. Cleared before the loop below adds this review's own failed rows, and left alone
        // when the Add joins a run still in progress, whose counts stay cumulative like `progress.added`, or when it is the
        // review Try Again opened, which continues the import whose other rows are still on the list.
        let startsNewRun = progress == nil || progress?.isFinished == true
        if startsNewRun, !current.isRetry {
            attention = []
            isShowingAttention = false
        }
        // Rows Try Again reopened leave Can't Add now, and come back below if they fail again. Whatever the review was
        // merged with since, these ids are on it: a run being joined doesn't clear them the way a new banner does.
        if !current.retriedAttentionIDs.isEmpty {
            attention.removeAll { current.retriedAttentionIDs.contains($0.id) }
        }
        var newItems: [ImportQueueItem] = []
        for row in current.rows {
            switch row.status {
            case .failed(let problem):
                attention.append(ImportAttentionItem(id: row.id, candidate: row.candidate, problem: problem))
            case .ready where row.isSelected:
                newItems.append(ImportQueueItem(id: row.id, candidate: row.candidate))
                outcomes[row.id] = .ready(row.candidate)
                queuedKeys.formUnion(readyKeys[row.id] ?? inputKeys(row.candidate))
            case .checking where row.isSelected:
                newItems.append(ImportQueueItem(id: row.id, candidate: row.candidate))
                queuedKeys.formUnion(inputKeys(row.candidate))
            default:    // unticked, or already in the library
                jobs[row.id] = nil
                cachedFeeds[row.id] = nil
            }
        }
        pendingChecks.removeAll { jobs[$0] == nil }
        readyKeys = [:]
        review = nil
        queue.append(contentsOf: newItems)
        queuedIDs.formUnion(newItems.map(\.id))
        if startsNewRun {
            progress = ImportProgress(total: newItems.count)
            progressGeneration += 1
        } else {
            progress?.total += newItems.count
        }
        logger.info("Import: \(newItems.count) show(s) queued")
        startRunning()
    }

    /// Stop on the banner: the rest of the queue is dropped and no new show starts.
    /// The show being added finishes completely, shows already added stay, and one sync sends their adds. The runner
    /// is never cancelled here: cancelling it mid-add would store the show without its settings and folder. The
    /// checking is: with no review open, nothing is waiting on a feed, so none is downloaded after Stop (like `cancelReview`).
    func stop() {
        for item in queue {
            jobs[item.id] = nil
            cachedFeeds[item.id] = nil
            outcomes[item.id] = nil
        }
        queue = []
        queuedIDs = []
        queuedKeys = []
        resumeWaiters()
        pendingChecks.removeAll { jobs[$0] == nil }
        if review == nil {
            checkTask?.cancel()
            checkTask = nil
        }
        progress?.isFinished = true
        let added = progress?.added ?? 0
        logger.info("Import: stopped after \(added) show(s)")
        if runTask != nil {
            stopRequested = true    // the runner wakes or finishes its show, then sends the adds itself
        } else if added > 0 {
            Task { await self.library.syncAfterImport() }
        }
    }

    /// Try Again on Can't Add: the shows that couldn't be reached open as a new review. The rows stay on Can't Add until
    /// that review is Added (`ImportReview.retriedAttentionIDs`), so Cancel leaves the list and its count as they were.
    func retryUnreachable() {
        let retry = attention.filter { $0.problem == .unreachable }
        guard !retry.isEmpty else { return }
        begin(retry.map { item in
            let old = item.candidate
            return ImportCandidate(feedURL: old.feedURL, appleID: old.appleID, title: old.title, publisher: old.publisher,
                                   artworkURL: old.artworkURL, folder: old.folder, settings: old.settings,
                                   credentials: old.credentials, origin: old.origin)
        }, isRetry: true)
        review?.retriedAttentionIDs.formUnion(retry.map(\.id))
    }

    func dismissAttention(_ id: UUID) {
        attention.removeAll { $0.id == id }
        if attention.isEmpty { isShowingAttention = false }
    }

    /// The banner's dismiss: it closes, and its Can't Add list with it. A show still being added under it (Stop lets it
    /// finish) belongs to a banner that is gone, so its late failure is logged and dropped (`recordCantAdd`).
    func dismissProgress() {
        guard progress?.isFinished != false else { return }    // only once the queue is done
        progressGeneration += 1
        progress = nil
        attention = []
        isShowingAttention = false
    }

    // MARK: - The runner

    private func startRunning() {
        guard runTask == nil else { return }
        stopRequested = false    // a request left by a runner that ended early means nothing to a new one
        let profile = library.activeProfileId
        runTask = Task { [weak self] in
            await self?.runQueue(profile: profile)
        }
    }

    private func canContinue(_ profile: String?) -> Bool {
        !Task.isCancelled && library.activeProfileId == profile
    }

    private func runQueue(profile: String?) async {
        repeat {
            var addedThisPass: [String] = []
            while let item = queue.first, canContinue(profile), !stopRequested {
                let outcome = await outcome(for: item.id)
                guard canContinue(profile), !stopRequested, queue.first?.id == item.id else { break }
                queue.removeFirst()
                queuedIDs.remove(item.id)
                // Stop doesn't cut this show off, and it counts only on the banner it started under: a fresh Add made
                // while it finishes has a banner of its own.
                let generation = progressGeneration
                let address = await addOne(item, outcome, generation: generation)
                if progressGeneration == generation {
                    if address != nil { progress?.added += 1 }
                    progress?.processed += 1
                }
                if let address { addedThisPass.append(address) }
            }
            guard canContinue(profile) else { break }
            if !addedThisPass.isEmpty {
                await library.syncAfterImport()
                // The sync it joined had already passed its push step: once more, never a loop.
                if canContinue(profile), library.hasSyncClient,
                   !library.pendingSubscriptionAdds().isDisjoint(with: addedThisPass) {
                    await library.syncAfterImport()
                }
            }
            // After Stop the queue is empty, unless a fresh Add joined it while the show in flight finished: that
            // queue is a new pass, with its own banner.
            stopRequested = false
        } while !queue.isEmpty && canContinue(profile)

        guard !Task.isCancelled else { return }    // a profile switch already reset the state
        runTask = nil
        queuedKeys = []    // nothing is waiting any more: a show that failed can be reviewed again (Try Again)
        guard library.activeProfileId == profile else { return }
        // Stop already finished its banner, and Dismiss removed it. A banner that is still open belongs to an Add made
        // after Stop, even one with nothing ticked (Continue on an all-failure review): the runner finishes it here.
        guard progress?.isFinished == false else {
            logger.info("Import: the runner ended; its banner was already finished by Stop, or dismissed")
            return
        }
        progress?.isFinished = true
        let added = progress?.added ?? 0
        let cantAdd = attention.count
        logger.info("Import: finished: \(added) added, \(cantAdd) can't be added")    // read back when verifying imports on the simulator
        announce(.queueFinished(added: added, cantAdd: cantAdd))
    }

    /// Puts a show that couldn't be added on Can't Add, on the banner it started under. Stop, then a fresh Add, starts a new
    /// banner while the show in flight finishes: a failure that lands after that belongs to the banner that is gone, so it
    /// is logged and not listed on, or counted against, the new one.
    private func recordCantAdd(_ item: ImportQueueItem, _ candidate: ImportCandidate, _ problem: ImportProblem,
                               generation: Int) {
        guard progressGeneration == generation else {
            logger.info("Import: a show failed after its banner was replaced, so it isn't listed on the new one: \(candidate.feedURL ?? "no address", privacy: .private)")
            return
        }
        attention.append(ImportAttentionItem(id: item.id, candidate: candidate, problem: problem))
    }

    /// Adds one show. Returns its stored address when it was added. `generation` is the banner it started under.
    private func addOne(_ item: ImportQueueItem, _ outcome: QueueOutcome, generation: Int) async -> String? {
        switch outcome {
        case .cancelled, .alreadyInLibrary:
            cachedFeeds[item.id] = nil
            return nil
        case .failed(let problem, let candidate):
            recordCantAdd(item, candidate, problem, generation: generation)
            return nil
        case .ready(let candidate):
            let feed: ImportedFeed
            var credentials = candidate.credentials
            if let cached = cachedFeeds.removeValue(forKey: item.id) {
                feed = cached
            } else {
                // Past the memory bound: fetched again at its turn.
                guard let address = candidate.feedURL else {
                    logger.debug("Import: a ready show had no address to fetch again")
                    return nil
                }
                switch await ImportFeedCheck.check(feedURL: address, credentials: candidate.credentials, fetcher: fetcher) {
                case .success(let fresh):
                    feed = fresh
                    // The feed may have moved since the review: a password never follows it to another host, or down
                    // from https to http (`RedirectAuthPolicy`, as `finish` applies at the first check).
                    if credentials != nil,
                       !RedirectAuthPolicy.allowsAuthHeader(from: URL(string: address), to: URL(string: fresh.feedURL)) {
                        credentials = nil
                        logger.info("Import: a show moved before its turn, so its saved sign-in was not kept")
                    }
                case .failure(let problem):
                    // A fetch cancelled by Stop or a profile switch comes back as a failure and says nothing about the show.
                    guard !Task.isCancelled else {
                        logger.debug("Import: a fetch was cancelled before a show's turn")
                        return nil
                    }
                    recordCantAdd(item, candidate, problem, generation: generation)
                    return nil
                }
            }
            guard !library.subscribedFeedURLs().contains(feed.feedURL) else {
                logger.debug("Import: skipped a show the library already has")
                return nil
            }
            let payload = NewPodcastPayload(url: feed.feedURL, parsed: feed.podcast, episodes: feed.episodes,
                                            sortOrder: library.subscribedFeedURLs().count)
            let added = await library.addImportedPodcast(payload, credentials: credentials,
                                                         settings: candidate.settings, groupName: candidate.folder)
            guard added else {
                if !Task.isCancelled {
                    recordCantAdd(item, candidate, .unreachable, generation: generation)
                }
                return nil
            }
            return feed.feedURL
        }
    }
}
