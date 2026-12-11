import XCTest
@testable import YourPods

@MainActor
final class DownloadedPublisherTranscriptIndexerTests: XCTestCase {
    func test_eligibleCompletionCopiesPublisherAndValidExistingCopySkipsFetch() async throws {
        let fixture = IndexFixture()
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(saved?.cues.map(\.text), ["parsed publisher"])
        XCTAssertEqual(saved?.inputSource, fixture.proof)
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        XCTAssertEqual(fixture.fetches, 1)
    }

    func test_invalidURLOrMissingMismatchedDownloadNeverFetches() async {
        let cases: [(String?, DownloadSourceIdentity?)] = [(nil, nil), ("relative.vtt", nil), ("/relative.vtt", nil), ("https://one.example/transcript.vtt", nil), ("https://one.example/transcript.vtt", .init(podcastURL: "other", originalAudioURL: "other", fileSizeBytes: 1, fileModificationTimeMilliseconds: 1))]
        for (url, proof) in cases {
            let fixture = IndexFixture(episode: IndexFixture.episode(url: url))
            await fixture.source.set(proof: proof)
            await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
            XCTAssertEqual(fixture.fetches, 0, url ?? "missing")
        }
    }

    func test_staleExistingCopyFailedRefreshPreservesOldRecordAndAllowsRetry() async throws {
        let fixture = IndexFixture()
        let stale = TranscriptRecord(source: .publisher, episode: IndexFixture.episode(url: "https://one.example/old.vtt"), createdAt: Date(), languageIdentifier: nil, cues: [.init(text: "old readable", start: 1, duration: 1)])
        try await fixture.local.save(stale)
        fixture.fetchResult = nil
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        let preserved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(preserved?.cues.first?.text, "old readable")
        XCTAssertEqual(fixture.indexer.status(for: fixture.episode.id), .retryableFailure)
        fixture.fetchResult = Transcript(items: [.init(text: "retry words", start: 2, duration: 1)], type: "text/vtt")
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        let refreshed = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(refreshed?.cues.first?.text, "retry words")
        XCTAssertEqual(fixture.fetches, 2)
    }

    func test_suspendedDuplicateCompletionUsesOneFetch() async throws {
        let fixture = IndexFixture()
        let entered = expectation(description: "fetch entered")
        let gate = IndexPause(onEnter: { entered.fulfill() })
        fixture.pause = gate
        let first = Task { await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode]) }
        await fulfillment(of: [entered], timeout: 1)
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        XCTAssertEqual(fixture.fetches, 1)
        await gate.release()
        await first.value
        let record = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertNotNil(record)
    }

    func test_distinctConcurrentRequestsFetchSerially() async throws {
        let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: LibraryMemoryFiles())
        let first = IndexFixture.episode()
        let second = TranscriptEpisodeDescriptor(id: .init(feedURL: first.id.feedURL, guid: "second"), episodeTitle: "Second", podcastTitle: first.podcastTitle, feedLanguage: "en", audioURL: first.audioURL, transcriptURL: "https://one.example/second.vtt", transcriptType: "text/vtt", durationSeconds: 60, publishedAt: nil, artworkURL: nil)
        let proof = DownloadSourceIdentity(podcastURL: first.id.feedURL, originalAudioURL: first.audioURL, fileSizeBytes: 100, fileModificationTimeMilliseconds: 1)
        let entered = expectation(description: "first fetch")
        let queued = expectation(description: "second source checked")
        let sourceChecked = IndexOnceNotification(onNotify: { queued.fulfill() })
        let gate = IndexPause(onEnter: { entered.fulfill() })
        var fetches: [String] = []
        let indexer = DownloadedPublisherTranscriptIndexer(localFiles: local,
            inputIdentity: { episode in if episode.id == second.id { await sourceChecked.notify() }; return proof },
            loadLiveDescriptor: { id in id == first.id ? first : second },
            fetch: { url, _ in
                fetches.append(url)
                if url == first.transcriptURL { await gate.wait() }
                return Transcript(items: [.init(text: "serial words", start: 0, duration: 1)], type: "text/vtt")
            }, prefetchPolicy: { _ in .fetch }, withSourceLease: { _, operation in try await operation() })
        let a = Task { await indexer.indexDownloadedPublisherTranscripts([first]) }
        await fulfillment(of: [entered], timeout: 1)
        let b = Task { await indexer.indexDownloadedPublisherTranscripts([second]) }
        await fulfillment(of: [queued], timeout: 1)
        XCTAssertEqual(fetches.count, 1)
        await gate.release()
        await a.value
        await b.value
        XCTAssertEqual(fetches, [first.transcriptURL!, second.transcriptURL!])
        let saved = try await local.records()
        XCTAssertEqual(saved.records.count, 2)
    }

    func test_sourceDeletionReplacementOrDescriptorChangeDuringFetchCannotCommit() async throws {
        for mutation in 0..<3 {
            let fixture = IndexFixture()
            let entered = expectation(description: "fetch entered \(mutation)")
            let gate = IndexPause(onEnter: { entered.fulfill() })
            fixture.pause = gate
            let operation = Task { await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode]) }
            await fulfillment(of: [entered], timeout: 1)
            if mutation == 0 { await fixture.source.set(proof: nil) }
            if mutation == 1 { await fixture.source.set(proof: .init(podcastURL: fixture.proof.podcastURL, originalAudioURL: fixture.proof.originalAudioURL, fileSizeBytes: 200, fileModificationTimeMilliseconds: 2)) }
            if mutation == 2 { await fixture.source.set(episode: IndexFixture.episode(url: "https://one.example/changed.vtt")) }
            await gate.release()
            await operation.value
            let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
            XCTAssertNil(saved, "mutation \(mutation)")
        }
    }

    func test_callerCancellationDuringFetchCannotCommit() async throws {
        let fixture = IndexFixture()
        let entered = expectation(description: "fetch entered")
        let gate = IndexPause(onEnter: { entered.fulfill() })
        fixture.pause = gate
        let operation = Task { await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode]) }
        await fulfillment(of: [entered], timeout: 1)
        operation.cancel()
        await gate.release()
        await operation.value
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertNil(saved)
    }

    func test_finalLeaseRevalidationRejectsMutationBeforeSave() async throws {
        let fixture = IndexFixture()
        fixture.beforeLease = { await fixture.source.set(proof: nil) }
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertNil(saved)
        XCTAssertEqual(fixture.fetches, 1)
    }

    func test_successfullyOpenedPublisherIsPermanentlyCopiedWithoutDownloadOrGate() async throws {
        let fixture = IndexFixture()
        await fixture.source.set(proof: nil)
        let reader = TranscriptSourceAccess(generator: nil, publisherLoader: { _, _ in fixture.fetchResult })
        reader.setPublisherRecorder { episode, cues in
            await fixture.indexer.recordOpenedPublisher(episode, cues: cues)
        }
        let opened = await reader.load(fixture.episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0)
        XCTAssertEqual(opened?.items.first?.text, "parsed publisher")
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(saved?.cues.first?.text, "parsed publisher")
        XCTAssertEqual(fixture.fetches, 0)
    }

    func test_supersededOpenedPublisherCannotCopyLateResponse() async throws {
        let fixture = IndexFixture()
        let entered = expectation(description: "open entered")
        let gate = IndexPause(onEnter: { entered.fulfill() })
        let reader = TranscriptSourceAccess(generator: nil, publisherLoader: { _, _ in await gate.wait(); return fixture.fetchResult })
        reader.setPublisherRecorder { episode, cues in await fixture.indexer.recordOpenedPublisher(episode, cues: cues) }
        let operation = Task { await reader.load(fixture.episode, preferGenerated: false, preferenceRevision: 0, transcriptRevision: 0) }
        await fulfillment(of: [entered], timeout: 1)
        reader.invalidate()
        await gate.release()
        _ = await operation.value
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertNil(saved)
    }

    func test_observableRevisionAdvancesOnlyForSuccessfulCaptures() async throws {
        let fixture = IndexFixture()
        XCTAssertEqual(fixture.indexer.transcriptRevision, 0)
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        XCTAssertEqual(fixture.indexer.transcriptRevision, 1, "Eligible successful save publishes one corpus event")
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        XCTAssertEqual(fixture.indexer.transcriptRevision, 1, "An existing-copy skip publishes no save event")
        await fixture.indexer.recordOpenedPublisher(fixture.episode, cues: [.init(text: "opened words", start: 0, duration: 1)])
        XCTAssertEqual(fixture.indexer.transcriptRevision, 2, "An explicit successful publisher open publishes one event")
        let stale = TranscriptRecord(source: .publisher, episode: IndexFixture.episode(url: "https://one.example/old.vtt"), createdAt: Date(), languageIdentifier: nil, cues: [.init(text: "old readable", start: 1, duration: 1)])
        try await fixture.local.save(stale)
        fixture.fetchResult = nil
        await fixture.indexer.indexDownloadedPublisherTranscripts([fixture.episode])
        XCTAssertEqual(fixture.indexer.transcriptRevision, 2, "A failed refresh publishes no save event")

        let changed = IndexFixture()
        changed.beforeLease = { await changed.source.set(proof: nil) }
        await changed.indexer.indexDownloadedPublisherTranscripts([changed.episode])
        XCTAssertEqual(changed.indexer.transcriptRevision, 0, "Changed source cannot publish success")

        let cancelled = IndexFixture()
        let entered = expectation(description: "revision cancellation fetch entered")
        let pause = IndexPause(onEnter: { entered.fulfill() })
        cancelled.pause = pause
        let operation = Task { await cancelled.indexer.indexDownloadedPublisherTranscripts([cancelled.episode]) }
        await fulfillment(of: [entered], timeout: 1)
        operation.cancel()
        await pause.release()
        await operation.value
        XCTAssertEqual(cancelled.indexer.transcriptRevision, 0, "Cancelled capture cannot publish success")
    }

    // MARK: - The automatic fetch honours P3, and a transcript that is not there yet is retried

    // The automatic fetch is free on every Mac; only privacy mode skips it.
    func test_prefetchPolicy_podcastPrivacyWinsThenGlobalP3_andNeedsNoMacPurchase() {
        typealias Decision = PublisherTranscriptPrefetchPolicy.Decision
        let rows: [(podcast: Bool?, global: Bool, expected: Decision)] = [
            (nil, false, .fetch), (nil, true, .skipPrivate),
            (true, false, .skipPrivate), (true, true, .skipPrivate),
            (false, true, .fetch), (false, false, .fetch)
        ]
        for row in rows {
            XCTAssertEqual(PublisherTranscriptPrefetchPolicy.decide(podcastPrivacyMode: row.podcast,
                globalP3Enabled: row.global), row.expected, "\(row)")
        }
    }

    func test_retryPolicy_isDueOnlyAfterEachDelayAndStopsAfterTheLastRetry() {
        let t = Date(timeIntervalSince1970: 5_000)
        let rows: [(failures: Int, elapsed: TimeInterval, due: Bool)] = [
            (0, 1_000_000, false),
            (1, 3_599, false), (1, 3_600, true),
            (2, 21_599, false), (2, 21_600, true),
            (3, 86_399, false), (3, 86_400, true),
            (4, 10_000_000, false)
        ]
        for row in rows {
            XCTAssertEqual(PublisherTranscriptRetryPolicy.isDue(failedAttempts: row.failures, lastAttempt: t,
                now: t.addingTimeInterval(row.elapsed)), row.due, "\(row)")
        }
    }

    func test_privateCompletionNeverFetchesAndIsNotQueuedForRetry() async {
        let fixture = IndexFixture()
        fixture.decision = .skipPrivate
        await fixture.indexer.indexVerifiedDownload(fixture.completion, episode: fixture.episode)
        XCTAssertEqual(fixture.fetches, 0)
        XCTAssertEqual(fixture.indexer.status(for: fixture.episode.id), .idle)
        XCTAssertEqual(fixture.indexer.transcriptRevision, 0)
        // A skip is a decision, not a failure: once the decision flips and time passes, nothing retries it.
        fixture.decision = .fetch
        fixture.now = fixture.now.addingTimeInterval(10 * 86_400)
        let (other, otherEpisode) = fixture.unrelatedCompletion
        await fixture.indexer.indexVerifiedDownload(other, episode: otherEpisode)
        XCTAssertEqual(fixture.fetches, 0, "a private skip must not come back on its own")
    }

    func test_policyIsAskedAgainRightBeforeTheNetworkRequest() async throws {
        let fixture = IndexFixture()
        let entered = expectation(description: "source check suspended")
        let source = fixture.source
        let gate = IndexPause(onEnter: { entered.fulfill() })
        await source.setSourceCheckPause(gate)
        let operation = Task { await fixture.indexer.indexVerifiedDownload(fixture.completion, episode: fixture.episode) }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(fixture.decisionChecks, 1, "the first check admits the request")
        fixture.decision = .skipPrivate      // privacy mode turned on while the request waited
        await gate.release()
        await operation.value
        XCTAssertEqual(fixture.fetches, 0)
        XCTAssertGreaterThanOrEqual(fixture.decisionChecks, 2)
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertNil(saved)
    }

    func test_transcriptNotPublishedYetIsRetriedOnLaterCompletionsThenGivenUp() async {
        let fixture = IndexFixture()
        fixture.fetchResult = nil            // 404 / offline / not yet published: the fetch yields nothing
        let (other, otherEpisode) = fixture.unrelatedCompletion
        func trigger() async { await fixture.indexer.indexVerifiedDownload(other, episode: otherEpisode) }
        await fixture.indexer.indexVerifiedDownload(fixture.completion, episode: fixture.episode)
        XCTAssertEqual(fixture.fetches, 1)
        XCTAssertEqual(fixture.indexer.status(for: fixture.episode.id), .retryableFailure)
        // (seconds since the failure, fetches expected after a later completion arrives then)
        let schedule: [(TimeInterval, Int)] = [
            (0, 1), (3_599, 1), (3_600, 2),               // first retry one hour after the failure
            (3_600 + 21_599, 2), (3_600 + 21_600, 3),     // second, six hours after that
            (3_600 + 21_600 + 86_399, 3), (3_600 + 21_600 + 86_400, 4),   // third, a day after that
            (3_600 + 21_600 + 86_400 + 30 * 86_400, 4)    // given up: four requests in all
        ]
        let start = fixture.now
        for (elapsed, expected) in schedule {
            fixture.now = start.addingTimeInterval(elapsed)
            await trigger()
            XCTAssertEqual(fixture.fetches, expected, "after \(elapsed) s")
        }
        XCTAssertEqual(fixture.indexer.transcriptRevision, 0)
    }

    func test_retrySavesTheTranscriptOncePublishedAndStopsAsking() async throws {
        let fixture = IndexFixture()
        fixture.fetchResult = nil
        await fixture.indexer.indexVerifiedDownload(fixture.completion, episode: fixture.episode)
        fixture.fetchResult = Transcript(items: [.init(text: "posted later", start: 1, duration: 1)], type: "text/vtt")
        fixture.now = fixture.now.addingTimeInterval(3_600)
        let (other, otherEpisode) = fixture.unrelatedCompletion
        await fixture.indexer.indexVerifiedDownload(other, episode: otherEpisode)
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(saved?.cues.first?.text, "posted later")
        XCTAssertEqual(fixture.indexer.status(for: fixture.episode.id), .saved)
        XCTAssertEqual(fixture.indexer.transcriptRevision, 1)
        let fetched = fixture.fetches
        fixture.now = fixture.now.addingTimeInterval(30 * 86_400)
        await fixture.indexer.indexVerifiedDownload(other, episode: otherEpisode)
        XCTAssertEqual(fixture.fetches, fetched, "a saved transcript leaves nothing to retry")
    }

    func test_retryHonoursALaterPrivacyChoiceAndTheLiveSource() async {
        for flip in ["private", "deleted"] {
            let fixture = IndexFixture()
            fixture.fetchResult = nil
            await fixture.indexer.indexVerifiedDownload(fixture.completion, episode: fixture.episode)
            XCTAssertEqual(fixture.fetches, 1, flip)
            switch flip {
            case "private": fixture.decision = .skipPrivate
            default: await fixture.source.set(proof: nil)
            }
            fixture.now = fixture.now.addingTimeInterval(3_600)
            let (other, otherEpisode) = fixture.unrelatedCompletion
            await fixture.indexer.indexVerifiedDownload(other, episode: otherEpisode)
            XCTAssertEqual(fixture.fetches, 1, "\(flip): the retry re-asks before it uses the network")
            // And it is dropped, not parked: restoring the old circumstances later does not resurrect it.
            fixture.decision = .fetch
            await fixture.source.set(proof: fixture.proof)
            fixture.now = fixture.now.addingTimeInterval(10 * 86_400)
            await fixture.indexer.indexVerifiedDownload(other, episode: otherEpisode)
            XCTAssertEqual(fixture.fetches, 1, "\(flip): dropped for good")
        }
    }

    // Catches every look at a transcript rewriting its file and telling open windows to reload the library.
    func test_reopeningAnUnchangedTranscriptWritesNothingAndPublishesNoEvent() async throws {
        let fixture = IndexFixture()
        let cues = [TranscriptCue(text: "opened words", start: 0, duration: 1)]
        await fixture.indexer.recordOpenedPublisher(fixture.episode, cues: cues)
        XCTAssertEqual(fixture.indexer.transcriptRevision, 1)
        let storeRevision = await fixture.local.revision
        await fixture.indexer.recordOpenedPublisher(fixture.episode, cues: cues)
        await fixture.indexer.recordOpenedPublisher(fixture.episode, cues: cues)
        XCTAssertEqual(fixture.indexer.transcriptRevision, 1, "an identical copy is already saved")
        let afterRepeats = await fixture.local.revision
        XCTAssertEqual(afterRepeats, storeRevision, "no file was written")
        XCTAssertEqual(fixture.indexer.status(for: fixture.episode.id), .saved)
        // A different transcript, or the same text under another source, is a real change.
        await fixture.indexer.recordOpenedPublisher(fixture.episode, cues: [.init(text: "edited words", start: 0, duration: 1)])
        XCTAssertEqual(fixture.indexer.transcriptRevision, 2)
        let moved = IndexFixture.episode(url: "https://one.example/moved.vtt")
        await fixture.indexer.recordOpenedPublisher(moved, cues: [.init(text: "edited words", start: 0, duration: 1)])
        XCTAssertEqual(fixture.indexer.transcriptRevision, 3, "a new transcript URL replaces the copy")
        let saved = try await fixture.local.record(for: fixture.episode.id, source: .publisher)
        XCTAssertEqual(saved?.episode.transcriptURL, "https://one.example/moved.vtt")
    }

    func test_searchSnapshotLoadsSavedRecordsWithoutInvokingIndexerFetch() async throws {
        let fixture = IndexFixture()
        let library = TranscriptLibraryStore(localFiles: fixture.local)
        let snapshot = try await library.loadSnapshot()
        XCTAssertTrue(snapshot.records.isEmpty)
        XCTAssertEqual(fixture.fetches, 0)
    }
}

@MainActor
private final class IndexFixture {
    let local = TranscriptLocalFileStore(directory: URL(fileURLWithPath: "/memory/library"), fileAccess: LibraryMemoryFiles())
    let episode: TranscriptEpisodeDescriptor
    let proof: DownloadSourceIdentity
    let source: IndexSource
    var fetches = 0
    var fetchResult: Transcript? = Transcript(items: [.init(text: "parsed publisher", start: 2, duration: 1)], type: "text/vtt")
    var pause: IndexPause?
    var beforeLease: (@Sendable () async -> Void)?
    var decision: PublisherTranscriptPrefetchPolicy.Decision = .fetch
    var decisionChecks = 0
    var now = Date(timeIntervalSince1970: 1_000_000)
    private var cachedIndexer: DownloadedPublisherTranscriptIndexer?
    var indexer: DownloadedPublisherTranscriptIndexer {
        if let cachedIndexer { return cachedIndexer }
        let indexer = DownloadedPublisherTranscriptIndexer(localFiles: local,
            inputIdentity: { [source] _ in await source.checkedProof() },
            loadLiveDescriptor: { [source] _ in await source.episode },
            fetch: { [weak self] _, _ in guard let self else { return nil }; fetches += 1; if let pause { await pause.wait() }; return fetchResult },
            prefetchPolicy: { [weak self] _ in guard let self else { return .skipPrivate }; decisionChecks += 1; return decision },
            now: { [weak self] in self?.now ?? Date() },
            withSourceLease: { [weak self] _, operation in
                let callback = await self?.beforeLease
                await callback?()
                try await operation()
            })
        cachedIndexer = indexer
        return indexer
    }
    init(episode: TranscriptEpisodeDescriptor? = nil) {
        let episode = episode ?? Self.episode()
        self.episode = episode
        proof = .init(podcastURL: episode.id.feedURL, originalAudioURL: episode.audioURL, fileSizeBytes: 100, fileModificationTimeMilliseconds: 1)
        source = IndexSource(episode: episode, proof: proof)
    }
    /// A completion for an episode that never indexes: it only gives the indexer a reason to look for due retries.
    var unrelatedCompletion: (VerifiedDownloadCompletion, TranscriptEpisodeDescriptor) {
        let other = Self.episode(url: "https://one.example/other.vtt", guid: "unrelated")
        return (VerifiedDownloadCompletion(episodeID: other.id, inputSource: proof), other)
    }
    var completion: VerifiedDownloadCompletion { VerifiedDownloadCompletion(episodeID: episode.id, inputSource: proof) }
    static func episode(url: String? = "https://one.example/transcript.vtt", guid: String = "g") -> TranscriptEpisodeDescriptor {
        .init(id: .init(feedURL: "https://one.example/feed", guid: guid), episodeTitle: "Episode", podcastTitle: "Podcast", feedLanguage: "en", audioURL: "https://one.example/audio.mp3", transcriptURL: url, transcriptType: "text/vtt", durationSeconds: 60, publishedAt: nil, artworkURL: nil)
    }
}

private actor IndexSource {
    var episode: TranscriptEpisodeDescriptor
    var proof: DownloadSourceIdentity?
    private var sourceCheckPause: IndexPause?
    init(episode: TranscriptEpisodeDescriptor, proof: DownloadSourceIdentity) { self.episode = episode; self.proof = proof }
    func set(proof: DownloadSourceIdentity?) { self.proof = proof }
    func set(episode: TranscriptEpisodeDescriptor) { self.episode = episode }
    func setSourceCheckPause(_ pause: IndexPause?) { sourceCheckPause = pause }
    /// Suspends the first caller once, so a test can change the world while a request is admitted but not sent.
    func checkedProof() async -> DownloadSourceIdentity? {
        if let pause = sourceCheckPause { sourceCheckPause = nil; await pause.wait() }
        return proof
    }
}

private actor IndexPause {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private let onEnter: @Sendable () -> Void
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async { onEnter(); if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor IndexOnceNotification {
    private let onNotify: @Sendable () -> Void
    private var notified = false
    init(onNotify: @escaping @Sendable () -> Void) { self.onNotify = onNotify }
    func notify() {
        guard !notified else { return }
        notified = true
        onNotify()
    }
}
