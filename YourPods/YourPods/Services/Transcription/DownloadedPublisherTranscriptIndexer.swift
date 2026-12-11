import Foundation
import Observation
import OSLog

/// Captures only explicitly opened publisher text or a supplied verified completion.
/// Whether a completed download may fetch the publisher's transcript on its own.
///
/// Free on every Mac: the saved copy is read by the episode's transcript reader as well as by
/// Mac Extras' Transcript Search and Live Captions. A podcast's own privacy mode wins over the global P3 switch, the
/// same order every other request uses (`context.privacyModeOverride ?? settings.p3Enabled`): a private podcast's
/// transcript host is never contacted unasked. Opening a transcript in the reader is the listener's own request and
/// is not decided here.
nonisolated enum PublisherTranscriptPrefetchPolicy {
    enum Decision: Equatable, Sendable { case fetch, skipPrivate }

    static func decide(podcastPrivacyMode: Bool?, globalP3Enabled: Bool) -> Decision {
        (podcastPrivacyMode ?? globalP3Enabled) ? .skipPrivate : .fetch
    }
}

/// When a failed automatic fetch is worth another try.
///
/// A publisher often posts a transcript after the episode, so the first request can fail (404, offline) for a
/// reason that passes. Three more attempts, one hour, then six, then twenty-four after the previous failure,
/// then stop: four requests per episode at most, and only as later downloads complete (see
/// `DownloadedPublisherTranscriptIndexer.indexVerifiedDownload`).
nonisolated enum PublisherTranscriptRetryPolicy {
    static let delays: [TimeInterval] = [3_600, 21_600, 86_400]

    /// `failedAttempts` counts the fetches that have failed so far.
    static func isDue(failedAttempts: Int, lastAttempt: Date, now: Date) -> Bool {
        guard failedAttempts >= 1, failedAttempts <= delays.count else { return false }
        return now.timeIntervalSince(lastAttempt) >= delays[failedAttempts - 1]
    }
}

@Observable @MainActor
final class DownloadedPublisherTranscriptIndexer {
    enum Status: Equatable { case idle, indexing, saved, retryableFailure, sourceChanged, cancelled }
    typealias SourceLease = @Sendable (String, @Sendable () async throws -> Void) async throws -> Void
    private enum IndexError: Error { case sourceChanged }
    private struct Request: Hashable {
        let episodeID: TranscriptEpisodeID
        let audioURL: String
        let publisherURL: String
        let publisherType: String?
        let size: Int64
        let modified: Int64
    }

    private let localFiles: TranscriptLocalFileStore
    private let inputIdentity: @Sendable (TranscriptEpisodeDescriptor) async throws -> DownloadSourceIdentity?
    private let loadLiveDescriptor: @Sendable (TranscriptEpisodeID) async throws -> TranscriptEpisodeDescriptor?
    private let fetch: @MainActor (String, String?) async -> Transcript?
    private let prefetchPolicy: @MainActor (TranscriptEpisodeID) async -> PublisherTranscriptPrefetchPolicy.Decision
    private let now: @MainActor () -> Date
    private let withSourceLease: SourceLease
    private let fetchSlot = PublisherTranscriptFetchSlot()
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcript")
    private struct RetryState { var failedAttempts: Int; var lastAttempt: Date }
    private var statuses: [TranscriptEpisodeID: Status] = [:]
    private(set) var transcriptRevision: UInt64 = 0
    @ObservationIgnored private var inFlight: [Request: Task<Void, Never>] = [:]
    @ObservationIgnored private var statusTokens: [TranscriptEpisodeID: UUID] = [:]
    @ObservationIgnored private var retries: [TranscriptEpisodeID: RetryState] = [:]

    init(localFiles: TranscriptLocalFileStore,
         inputIdentity: @escaping @Sendable (TranscriptEpisodeDescriptor) async throws -> DownloadSourceIdentity?,
         loadLiveDescriptor: @escaping @Sendable (TranscriptEpisodeID) async throws -> TranscriptEpisodeDescriptor?,
         fetch: @escaping @MainActor (String, String?) async -> Transcript?,
         prefetchPolicy: @escaping @MainActor (TranscriptEpisodeID) async -> PublisherTranscriptPrefetchPolicy.Decision,
         now: @escaping @MainActor () -> Date = { Date() },
         withSourceLease: @escaping SourceLease) {
        self.localFiles = localFiles
        self.inputIdentity = inputIdentity
        self.loadLiveDescriptor = loadLiveDescriptor
        self.fetch = fetch
        self.prefetchPolicy = prefetchPolicy
        self.now = now
        self.withSourceLease = withSourceLease
    }

    func status(for id: TranscriptEpisodeID) -> Status { statuses[id] ?? .idle }

    func indexDownloadedPublisherTranscripts(_ episodes: [TranscriptEpisodeDescriptor]) async {
        for episode in episodes {
            guard !Task.isCancelled else { return }
            await index(episode)
        }
    }

    /// Preserve the precise completion fingerprint across descriptor/bootstrap suspension.
    ///
    /// A completion is also the only trigger for retrying an earlier fetch that failed: after this episode
    /// is handled, any episode whose retry is due is tried again.
    func indexVerifiedDownload(_ completion: VerifiedDownloadCompletion, episode: TranscriptEpisodeDescriptor) async {
        guard completion.episodeID == episode.id else { return }
        await index(episode, expectedSource: completion.inputSource)
        await retryDueFetches(except: episode.id)
    }

    /// Re-run each due failed fetch from the live library row, so the gates, the download's proof and the
    /// transcript URL are all checked again against what is true now.
    private func retryDueFetches(except current: TranscriptEpisodeID) async {
        let at = now()
        let due = retries.filter {
            $0.key != current && PublisherTranscriptRetryPolicy.isDue(failedAttempts: $0.value.failedAttempts,
                                                                       lastAttempt: $0.value.lastAttempt, now: at)
        }.keys.sorted { $0.entityIdentifier < $1.entityIdentifier }
        for id in due {
            guard !Task.isCancelled else { return }
            do {
                guard let live = try await loadLiveDescriptor(id) else {
                    retries.removeValue(forKey: id)
                    continue
                }
                await index(live)
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug("A due publisher transcript retry could not resolve its episode; trying again later")
            }
        }
    }

    private func recordFailedFetch(for id: TranscriptEpisodeID) {
        let failed = (retries[id]?.failedAttempts ?? 0) + 1
        if failed <= PublisherTranscriptRetryPolicy.delays.count {
            retries[id] = RetryState(failedAttempts: failed, lastAttempt: now())
        } else {
            retries.removeValue(forKey: id)
            Self.logger.debug("Publisher transcript retries exhausted")
        }
    }

    private func index(_ episode: TranscriptEpisodeDescriptor, expectedSource: DownloadSourceIdentity? = nil) async {
        guard let publisherURL = episode.transcriptURL, Self.validPublisherURL(publisherURL) else {
            retries.removeValue(forKey: episode.id)
            return
        }
        // P3 is decided before anything else: no source work, no slot, no request.
        guard await prefetchPolicy(episode.id) == .fetch else {
            retries.removeValue(forKey: episode.id)
            Self.logger.debug("Skipped the automatic publisher transcript fetch: locked or private")
            return
        }
        do {
            try Task.checkCancellation()
            guard let source = try await inputIdentity(episode),
                  (expectedSource == nil || expectedSource == source),
                  !TranscriptDownloadedCandidateBuilder.match(identities: [episode.id.guid: source], episodes: [episode]).isEmpty else {
                statuses[episode.id] = .sourceChanged
                retries.removeValue(forKey: episode.id)
                return
            }
            try Task.checkCancellation()
            let request = Request(episodeID: episode.id, audioURL: episode.audioURL,
                publisherURL: publisherURL, publisherType: episode.transcriptType,
                size: source.fileSizeBytes, modified: source.fileModificationTimeMilliseconds)
            guard inFlight[request] == nil else { return }
            let token = UUID()
            statusTokens[episode.id] = token
            statuses[episode.id] = .indexing
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let slot = try await fetchSlot.acquire()
                    await perform(episode, source: source, token: token)
                    await fetchSlot.release(slot)
                } catch is CancellationError {
                    setStatus(.cancelled, for: episode.id, token: token)
                } catch {
                    setStatus(.retryableFailure, for: episode.id, token: token)
                }
                inFlight.removeValue(forKey: request)
            }
            inFlight[request] = task
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            statuses[episode.id] = .cancelled
        } catch {
            statuses[episode.id] = .retryableFailure
        }
    }

    private func perform(_ episode: TranscriptEpisodeDescriptor, source: DownloadSourceIdentity, token: UUID) async {
        do {
            try Task.checkCancellation()
            let live = try await loadLiveDescriptor(episode.id)
            try Task.checkCancellation()
            guard let live, Self.sameSource(live, episode) else { throw IndexError.sourceChanged }
            let currentSource = try await inputIdentity(episode)
            try Task.checkCancellation()
            guard currentSource == source else { throw IndexError.sourceChanged }
            let existing: TranscriptRecord?
            do { existing = try await localFiles.record(for: episode.id, source: .publisher) }
            catch is CancellationError { throw CancellationError() }
            catch { existing = nil }
            try Task.checkCancellation()
            if let existing, Self.sameSource(existing.episode, episode) {
                retries.removeValue(forKey: episode.id)
                setStatus(.saved, for: episode.id, token: token)
                return
            }
            // The request may have waited for the slot; the privacy choice may have changed.
            guard await prefetchPolicy(episode.id) == .fetch else {
                try Task.checkCancellation()
                retries.removeValue(forKey: episode.id)
                setStatus(.idle, for: episode.id, token: token)
                Self.logger.debug("Dropped a queued publisher transcript fetch: locked or private")
                return
            }
            try Task.checkCancellation()
            guard let url = episode.transcriptURL,
                  let transcript = await fetch(url, episode.transcriptType), !transcript.items.isEmpty else {
                try Task.checkCancellation()
                recordFailedFetch(for: episode.id)
                setStatus(.retryableFailure, for: episode.id, token: token)
                return
            }
            try Task.checkCancellation()
            let record = TranscriptRecord(source: .publisher, episode: episode, createdAt: Date(),
                languageIdentifier: episode.feedLanguage, cues: transcript.items.map(TranscriptCue.init(item:)),
                inputSource: source)
            let resolve = loadLiveDescriptor
            let identify = inputIdentity
            let files = localFiles
            try await withSourceLease(episode.id.guid) {
                try Task.checkCancellation()
                let current = try await resolve(episode.id)
                try Task.checkCancellation()
                guard let current, Self.sameSource(current, episode) else { throw IndexError.sourceChanged }
                let identity = try await identify(episode)
                try Task.checkCancellation()
                guard identity == source else { throw IndexError.sourceChanged }
                try await files.save(record)
            }
            try Task.checkCancellation()
            transcriptRevision &+= 1
            retries.removeValue(forKey: episode.id)
            setStatus(.saved, for: episode.id, token: token)
        } catch is CancellationError {
            setStatus(.cancelled, for: episode.id, token: token)
        } catch is IndexError {
            retries.removeValue(forKey: episode.id)
            setStatus(.sourceChanged, for: episode.id, token: token)
        } catch {
            setStatus(.retryableFailure, for: episode.id, token: token)
        }
    }

    /// Called by the owned reader after parsing and ownership checks; no purchase/download requirement.
    func recordOpenedPublisher(_ episode: TranscriptEpisodeDescriptor, cues: [TranscriptCue]) async {
        guard !episode.id.feedURL.isEmpty, !episode.id.guid.isEmpty, !episode.audioURL.isEmpty,
              let url = episode.transcriptURL, Self.validPublisherURL(url), !cues.isEmpty else { return }
        do {
            try Task.checkCancellation()
            // Looking at a transcript again must not rewrite it, or every open would tell every window to reload.
            let existing: TranscriptRecord?
            do { existing = try await localFiles.record(for: episode.id, source: .publisher) }
            catch is CancellationError { throw CancellationError() }
            catch { existing = nil }
            try Task.checkCancellation()
            if let existing, existing.cues == cues, existing.languageIdentifier == episode.feedLanguage,
               Self.sameDescriptor(existing.episode, episode) {
                statuses[episode.id] = .saved
                return
            }
            let record = TranscriptRecord(source: .publisher, episode: episode, createdAt: Date(),
                languageIdentifier: episode.feedLanguage, cues: cues)
            try await localFiles.save(record)
            try Task.checkCancellation()
            transcriptRevision &+= 1
            statuses[episode.id] = .saved
        } catch is CancellationError {
            // Intentional reader cancellation leaves older valid files available.
        } catch {
            statuses[episode.id] = .retryableFailure
        }
    }

    private func setStatus(_ status: Status, for id: TranscriptEpisodeID, token: UUID) {
        guard statusTokens[id] == token else { return }
        statuses[id] = status
    }

    private nonisolated static func sameDescriptor(_ left: TranscriptEpisodeDescriptor, _ right: TranscriptEpisodeDescriptor) -> Bool {
        sameSource(left, right) && left.episodeTitle == right.episodeTitle && left.podcastTitle == right.podcastTitle
            && left.feedLanguage == right.feedLanguage && left.durationSeconds == right.durationSeconds
            && left.publishedAt == right.publishedAt && left.artworkURL == right.artworkURL
    }

    private nonisolated static func sameSource(_ left: TranscriptEpisodeDescriptor, _ right: TranscriptEpisodeDescriptor) -> Bool {
        left.id == right.id && left.audioURL == right.audioURL &&
        left.transcriptURL == right.transcriptURL && left.transcriptType == right.transcriptType
    }

    private static func validPublisherURL(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = url.host, !host.isEmpty else { return false }
        return true
    }
}

/// One fair, cancellable publisher-fetch slot; cancelled queued jobs never wait for an old fetch.
private actor PublisherTranscriptFetchSlot {
    private struct Waiter {
        let token: UUID
        let continuation: CheckedContinuation<UUID, any Error>
    }
    private var active: UUID?
    private var waiters: [Waiter] = []

    func acquire() async throws -> UUID {
        try Task.checkCancellation()
        let token = UUID()
        if active == nil { active = token; return token }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(token: token, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancel(token) }
        }
    }

    func release(_ token: UUID) {
        guard active == token else { return }
        if waiters.isEmpty { active = nil; return }
        let next = waiters.removeFirst()
        active = next.token
        next.continuation.resume(returning: next.token)
    }

    private func cancel(_ token: UUID) {
        guard let index = waiters.firstIndex(where: { $0.token == token }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
