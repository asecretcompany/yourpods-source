import Foundation
import Observation

/// Read-only checked source cache. Revisions come from the existing download owner.
@Observable @MainActor
final class VerifiedLocalAudioSnapshot {
    private struct Proof: Sendable {
        let url: URL
        let identity: DownloadSourceIdentity
    }
    private var proofs: [String: Proof] = [:]
    private var checkedRevision: UInt64?
    @ObservationIgnored private let sourceRevision: @MainActor () -> UInt64
    @ObservationIgnored private let isSourceSettled: @MainActor () -> Bool
    @ObservationIgnored private let verify: @Sendable (String, URL) async -> DownloadSourceIdentity?
    @ObservationIgnored private var requestToken = UUID()
    @ObservationIgnored private var eventRefreshTask: Task<Void, Never>?

    init(sourceRevision: @escaping @MainActor () -> UInt64,
         isSourceSettled: @escaping @MainActor () -> Bool = { true },
         verify: @escaping @Sendable (String, URL) async -> DownloadSourceIdentity?) {
        self.sourceRevision = sourceRevision
        self.isSourceSettled = isSourceSettled
        self.verify = verify
    }

    /// Withdraw every proof before the existing source owner begins any mutation.
    func invalidate() {
        requestToken = UUID()
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        proofs = [:]
        checkedRevision = nil
    }

    /// Retain at most one source-event refresh; explicit callers await refresh directly.
    func scheduleRefresh(files: [String: URL]) {
        eventRefreshTask?.cancel()
        eventRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshSnapshot(files: files)
        }
    }

    /// Verify supplied current paths off-main and publish only a still-settled source snapshot.
    func refresh(files: [String: URL]) async {
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        await refreshSnapshot(files: files)
    }

    private func refreshSnapshot(files: [String: URL]) async {
        // A canceled event task may not have started when an explicit refresh wins.
        guard !Task.isCancelled else { return }
        let token = UUID()
        requestToken = token
        proofs = [:]
        checkedRevision = nil
        let revision = sourceRevision()
        guard !Task.isCancelled, isSourceSettled() else { return }
        var checked: [String: Proof] = [:]
        for (guid, url) in files {
            guard !Task.isCancelled, requestToken == token,
                  isSourceSettled(), sourceRevision() == revision else { return }
            if url.isFileURL, let identity = await verify(guid, url),
               !identity.podcastURL.isEmpty, !identity.originalAudioURL.isEmpty {
                checked[guid] = Proof(url: url, identity: identity)
            }
        }
        guard !Task.isCancelled, requestToken == token,
              isSourceSettled(), sourceRevision() == revision else { return }
        proofs = checked
        checkedRevision = revision
    }

    /// Resolve only the same exact source proof consumed by saved-transcript timing.
    func resolve(_ item: QueueItem) -> URL? {
        proof(guid: item.id, feedURL: item.podcastUrl, audioURL: item.audioUrl)?.url
    }
    /// Current checked proof for this exact descriptor; invalidation removes authorization.
    func identity(for episode: TranscriptEpisodeDescriptor) -> DownloadSourceIdentity? {
        proof(guid: episode.id.guid, feedURL: episode.id.feedURL, audioURL: episode.audioURL)?.identity
    }

    private func proof(guid: String, feedURL: String, audioURL: String) -> Proof? {
        guard !guid.isEmpty, !feedURL.isEmpty, !audioURL.isEmpty,
              isSourceSettled(), checkedRevision == sourceRevision(), let proof = proofs[guid],
              proof.identity.podcastURL == feedURL, proof.identity.originalAudioURL == audioURL else { return nil }
        return proof
    }
}
