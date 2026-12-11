import Foundation
import os
import SwiftData
import SwiftUI

/// What adding a clip to Up Next did (`PlayerManager.addClipToUpNext`).
enum ClipAddOutcome: Equatable, Sendable {
    /// The clip row joined Up Next, at the tail or at the head.
    case added
    /// Play Next found the clip's row already in Up Next and moved it to the head.
    case movedToTop
    /// Add found the clip's row already in Up Next and changed nothing.
    case alreadyQueued
}

/// Bridges UI interactions with the AudioManager and handles sync logic.
@Observable
@MainActor
final class PlayerManager {
    private let logger = Logger(subsystem: "com.yourpods", category: "PlayerManager")
    
    let audioManager: AudioManager
    /// Setting this also hands the episode-action outbox somewhere to record the versions
    /// its own pushes earn. This is the wiring point because it is the only one that
    /// has both objects — the outbox flush fires on the playback hot path, long before any
    /// orchestrator runs. The closure keeps `playbackBaselines` lazy.
    var podcastManager: PodcastManager? {
        didSet {
            podcastManager?.episodeActionSync.playbackBaselinesProvider = { [weak self] in
                self?.playbackBaselines
            }
        }
    }
    var settingsManager: SettingsManager?
    var downloadManager: DownloadManager?
    /// Bumped by `startTrackingSkipIntervals()`: a pending re-run registered under an older generation is dropped.
    @ObservationIgnored private var skipTrackingGeneration: UInt = 0
    /// How many times the skip-distance tracking has resolved. The counting seam for tests (it must not run on a playback
    /// tick); never read by production code.
    @ObservationIgnored private(set) var skipTrackingRuns = 0

    #if DEBUG
    @ObservationIgnored var testableCanonicalPlaybackTask: Task<Void, Never>?
    #endif

    /// Accept a passage for deferred preparation; audible playback may still be superseded.
    func playTranscriptResult(_ snapshot: PlaybackEpisodeSnapshot, at position: TimeInterval,
                              localAudio: DownloadedAudioResolution,
                              requiringCurrentRequest: @escaping @MainActor () -> Bool = { true }) -> Bool {
        guard let item = TranscriptPlaybackItemBuilder.build(snapshot, position: position),
              URL(string: item.audioUrl) != nil else { return false }
        let commandRevision = audioManager.macPlaybackCommandRevision
        @MainActor func ownsRequest() -> Bool {
            guard !Task.isCancelled, requiringCurrentRequest(),
                  TranscriptPlaybackCollisionPolicy.permits(item,
                    current: audioManager.currentItem, queue: audioManager.queue) else { return false }
            guard audioManager.macPlaybackCommandRevision == commandRevision else { return false }
            return true
        }
        guard let playbackTask = startResolvedSnapshot(item, wasPlayed: snapshot.queueItem.isPlayed,
            position: position, localAudio: localAudio, requiringCurrentRequest: ownsRequest) else { return false }
        #if DEBUG
        testableCanonicalPlaybackTask = Task { _ = await playbackTask.value }
        #else
        _ = playbackTask
        #endif
        return true
    }

    /// Whole-episode entry for an off-main read-only playback projection. The passage
    /// funnel supplies the same relisten, settings and checked local-source policy.
    func playResolvedEpisode(_ snapshot: PlaybackEpisodeSnapshot,
                             requiringCurrentRequest: @escaping @MainActor () -> Bool = { true },
                             authorization: AgentCommandAuthorization? = nil) async -> Bool {
        let sourceItem = snapshot.queueItem
        guard !sourceItem.id.isEmpty, !sourceItem.podcastUrl.isEmpty,
              let source = URLComponents(string: sourceItem.audioUrl),
              ["http", "https"].contains(source.scheme?.lowercased() ?? ""),
              source.host != nil else { return false }
        let position = Double(sourceItem.isPlayed ? 0 : max(0, sourceItem.positionSeconds))
        // `.legacyGUID` and no proven local audio: this plays the whole episode, so it finds the
        // download the way an ordinary tap on the episode does. The checked-source proof is for
        // passage timing; demanding it here left a download from before the provenance manifest
        // streaming, and never starting offline.
        guard let item = TranscriptPlaybackItemBuilder.build(snapshot, position: position,
                                                             localAudioPolicy: .legacyGUID) else { return false }
        #if os(macOS)
        let commandRevision = audioManager.macPlaybackCommandRevision
        #endif
        @MainActor func ownsRequest() -> Bool {
            guard !Task.isCancelled, requiringCurrentRequest(),
                  TranscriptPlaybackCollisionPolicy.permits(item,
                    current: audioManager.currentItem, queue: audioManager.queue) else { return false }
            #if os(macOS)
            guard audioManager.macPlaybackCommandRevision == commandRevision else { return false }
            #endif
            return true
        }
        guard let playbackTask = startResolvedSnapshot(item, wasPlayed: sourceItem.isPlayed, position: position,
            localAudio: nil, requiringCurrentRequest: ownsRequest, authorization: authorization) else { return false }
        return await withTaskCancellationHandler {
            let activated = await playbackTask.value
            return activated && !Task.isCancelled && !playbackTask.isCancelled
        } onCancel: {
            playbackTask.cancel()
        }
    }

    /// Own both source preparation and the engine load. A later listener decision
    /// cancels this task even when both requests select the very same source.
    private func startResolvedSnapshot(_ item: QueueItem, wasPlayed: Bool, position: TimeInterval,
                                       localAudio: DownloadedAudioResolution?,
                                       requiringCurrentRequest: @escaping @MainActor () -> Bool,
                                       authorization: AgentCommandAuthorization? = nil) -> Task<Bool, Never>? {
        guard requiringCurrentRequest() else { return nil }
        let feedback = beginListenerAction()
        let manager = podcastManager
        let lease = manager?.captureDiscoveryLease()
        guard manager == nil || lease != nil else {
            reportListenerActionFailure(feedback)
            return nil
        }
        let podcast = manager?.subscriptions.first { $0.url == item.podcastUrl }
        let beforeSelection = audioManager.committedSelectionRevision
        let selection = audioManager.reserveListenerEpisodeSelection()
        @MainActor func ownsSelection() -> Bool {
            guard !Task.isCancelled, requiringCurrentRequest(),
                  audioManager.ownsListenerEpisodeSelection(selection) else { return false }
            guard let manager else { return true }
            return self.podcastManager === manager && manager.captureDiscoveryLease() == lease
        }
        let task = Task {
            defer { audioManager.releaseListenerEpisodeSelection(selection) }
            guard ownsSelection() else { return false }
            if let manager, let lease {
                let target = EpisodeDiscoveryTarget(episodeID: nil, feedURL: item.podcastUrl,
                    episodeGUID: item.id, audioURL: item.audioUrl)
                let accepted = await manager.suppressDiscoveryForListener([target], lease: lease, authorization: authorization)
                guard ownsSelection() else { return false }
                guard accepted else {
                    reportListenerActionFailure(feedback)
                    return false
                }
            }
            await activateResolvedSnapshot(item, wasPlayed: wasPlayed, position: position,
                localAudio: localAudio, podcast: podcast, selection: selection, requiringCurrentRequest: ownsSelection,
                authorization: authorization)
            return !Task.isCancelled && audioManager.ownsListenerEpisodeSelection(selection)
                && audioManager.committedSelectionRevision != beforeSelection
                && audioManager.intendsPlayback && !audioManager.isInEpisodeTransition
                && audioManager.currentItem?.matchesExactSource(item) == true
                && audioManager.errorMessage == nil
        }
        audioManager.installListenerEpisodeSelection(task, generation: selection)
        return task
    }

    /// Shared canonical preparation for transcript passages and whole-episode Siri plays.
    /// The request fence is checked after every suspension and before each mutation.
    private func activateResolvedSnapshot(_ item: QueueItem, wasPlayed: Bool,
                                          position: TimeInterval, localAudio: DownloadedAudioResolution?,
                                          podcast: Podcast?, selection: UInt64,
                                          requiringCurrentRequest: @escaping @MainActor () -> Bool,
                                          authorization: AgentCommandAuthorization?) async {
        guard requiringCurrentRequest() else { return }
        await audioManager.refreshLocalAudioSources?()
        guard requiringCurrentRequest(),
              let prepared = prepareExplicitPlayback(item, podcast: podcast,
                  wasPlayed: wasPlayed, localAudio: localAudio,
                  requiringCurrentRequest: requiringCurrentRequest) else { return }
        // Superseded after the preparation applied its effects: nothing loads it, so no episode owns them.
        guard requiringCurrentRequest() else { effectsAppliedFor = nil; return }
        audioManager.dropClip(reason: "the listener started the episode")
        guard requiringCurrentRequest() else { effectsAppliedFor = nil; return }
        await audioManager.playEpisode(prepared, initialPosition: position, preserveCurrent: true,
            localSourcesAlreadyRefreshed: true, listenerSelectionOwner: selection, authorization: authorization)
    }
    
    // Current playback state (sourced from AudioManager)
    var currentEpisodeGuid: String? { audioManager.currentItem?.id }
    var isPlaying: Bool { audioManager.isPlaying }
    var currentPosition: TimeInterval { audioManager.currentPosition }
    var currentDuration: TimeInterval { audioManager.currentDuration }
    var isBuffering: Bool { audioManager.isBuffering }
    
    /// Upcoming queue — does NOT include the currently playing item.
    var queue: [QueueItem] { audioManager.queue }
    
    /// GUIDs of all episodes in the Up Next queue + currently playing.
    /// Used by library views to show "In Queue" indicators.
    var queuedEpisodeGuids: Set<String> {
        var guids = upNextEpisodeGuids
        if let currentId = audioManager.currentItem?.id {
            guids.insert(currentId)
        }
        return guids
    }

    /// GUIDs of the episodes in Up Next only, without the current item. Reads `queue` and nothing else, so a list
    /// that hoists it is not re-run by the ~5 s position tick that reassigns `currentItem` (`updateLocalProgress`);
    /// each row reads `currentEpisodeGuid` in its own, cheap scope instead.
    var upNextEpisodeGuids: Set<String> {
        // A clip row's id is its clip's, not an episode guid.
        Set(audioManager.queue.compactMap { $0.isClipRow ? nil : $0.id })
    }

    /// The episodes whose downloads the storage limit must not evict: everything in `queuedEpisodeGuids`, plus the
    /// episode behind every clip row. An episode that is in Up Next only as a clip row is still queued to play, and
    /// offline playback through a tunnel is the app's second priority. Kept apart from `queuedEpisodeGuids` because
    /// that set drives the "in queue" badges and the add/remove toggles, and a clip row is not its episode.
    ///
    /// A clip row's identity is (episode url, clip id), and a web row can lack the episode guid. The key is the one Episode
    /// Details resolves by (the clip's episode guid, else the audio address), and also the guid of every download whose audio
    /// address is the row's. The storage limit looks a download up by its own guid, so the address alone protects nothing. The
    /// match is the queue's own for episodes by address: the exact string (`buildLocalEpisodeLookup`).
    var downloadProtectedEpisodeGuids: Set<String> {
        var guids = queuedEpisodeGuids
        var clipAddresses = Set<String>()
        for item in audioManager.queue where item.isClipRow {
            guids.insert(item.queueClip?.episodeGuid ?? item.audioUrl)
            clipAddresses.insert(item.audioUrl)
        }
        if !clipAddresses.isEmpty, let records = downloadManager?.records.values {
            for record in records where clipAddresses.contains(record.audioUrl) { guids.insert(record.guid) }
        }
        return guids
    }

    /// Storage cleanup needs the same episode and clip protection as playback.
    func downloadStorageContext(limitBytes: Int64,
                                facts: @autoclosure @escaping @MainActor () -> [String: DownloadStorageFact]) -> DownloadStorageContext? {
        guard audioManager.queueRestorationState == .ready else { return nil }
        return DownloadStorageContext(limitBytes: limitBytes, queuedGuids: downloadProtectedEpisodeGuids,
                                      playingGuid: currentEpisodeGuid, facts: facts())
    }

    /// The large widget's Up Next lines. A row is named by what Up Next shows (a clip row's own title) and keyed by its
    /// own id, so a clip's artwork file is its own.
    static func widgetUpNextItems(_ queue: [QueueItem]) -> [(title: String, podcastTitle: String, artworkPath: String?, artworkUrl: String?, episodeId: String?)] {
        queue.prefix(4).map { q in
            (title: q.upNextTitle, podcastTitle: q.podcastTitle, artworkPath: nil as String?, artworkUrl: q.artworkUrl, episodeId: q.id as String?)
        }
    }

    
    var errorMessage: String? { audioManager.errorMessage }
    var listenerActionFailed = false
    @ObservationIgnored private var listenerActionRevision: UInt64 = 0

    private func beginListenerAction() -> UInt64 {
        listenerActionRevision &+= 1
        listenerActionFailed = false
        return listenerActionRevision
    }

    private func reportListenerActionFailure(_ revision: UInt64) {
        guard !Task.isCancelled, revision == listenerActionRevision else { return }
        listenerActionFailed = true
        logger.error("Listener action deferred because its local state could not be saved")
    }
    
    /// Unresolved sync conflicts waiting for user resolution (populated when strategy = .ask)
    var pendingConflicts: [SyncConflict] = []
    
    /// Centralized conflict delivery.
    /// Merges new conflicts into pendingConflicts by episodeGuid. A row the server holds outranks one this device raised,
    /// whatever their timestamps: only it resolves by naming a side, with the server's revalidation behind it, and a
    /// raised row's timestamp is just its arrival. Between two rows of the same kind, the newer serverTimestamp wins.
    /// Gated on `.ask` strategy unless `bypassStrategyGate` is true.
    func deliverConflicts(_ conflicts: [SyncConflict], strategy: SyncStrategy,
                          bypassStrategyGate: Bool = false) {
        guard !conflicts.isEmpty else { return }
        guard bypassStrategyGate || strategy == .ask else { return }
        
        var merged = pendingConflicts
        for conflict in conflicts {
            if let existingIndex = merged.firstIndex(where: { $0.episodeGuid == conflict.episodeGuid }) {
                let existing = merged[existingIndex]
                if conflict.isServerOriginated != existing.isServerOriginated {
                    if conflict.isServerOriginated {
                        merged[existingIndex] = conflict
                    } else {
                        logger.debug("deliverConflicts: kept the server's row for \(conflict.episodeGuid) over one this device raised")
                    }
                } else if conflict.serverTimestamp > existing.serverTimestamp {
                    // Replace only if the new conflict has a newer server timestamp
                    merged[existingIndex] = conflict
                }
            } else {
                merged.append(conflict)
            }
        }
        pendingConflicts = merged
    }

    // MARK: - Relisten write ordering

    /// A relisten's server write (`/playback/uncomplete` or `/queue/add`), per audio URL,
    /// until it lands.
    @ObservationIgnored private var pendingRelistenWrites: [String: Task<Void, Never>] = [:]

    /// Every in-flight relisten, including overlapping writes for the same audio URL.
    /// The latest-by-URL map above retains its existing playback ordering meaning.
    @ObservationIgnored private var inFlightRelistenWrites: [UUID: (url: String, task: Task<Void, Never>)] = [:]

    /// Queue adds retain outcomes after the request completes, until a canonical batch
    /// evaluates them. Un-complete writes never participate in the version run.
    private struct EpisodeAddAcknowledgement {
        let client: any SyncClient
        let profileID: String?
        let account: String?
        let baseline: Int64?
        let episodeURL: String
        var completed = false
        var version: Int64?
    }
    @ObservationIgnored private var episodeAddAcknowledgements: [UUID: EpisodeAddAcknowledgement] = [:]
    /// Queue-add acknowledgements still waiting for a canonical queue push to consume them.
    var episodeAddAcknowledgementCount: Int { episodeAddAcknowledgements.count }

    /// A relisten is a shared user action, not a child of a debounce/lifecycle sync.
    /// Canceling a waiter removes/resumes only its continuation; the request still lands
    /// for playback or the next canonical upload. MainActor serializes finish/cancel.
    @ObservationIgnored private var relistenWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Number of active shared-dependency waits; used to pin cancellation cleanup.
    var relistenWaiterCount: Int { relistenWaiters.count }

    /// How long the `.background` / Quit flush waits on in-flight relisten writes before it gives
    /// up on the queue push. The relisten writes stay in flight; only the flush stops waiting.
    @ObservationIgnored var lifecycleRelistenFenceTimeout: Duration = .seconds(3)

    /// Waits for the next relisten completion. `false` when the wait was cancelled, or when
    /// `timeout` elapsed first: the request itself is never touched either way.
    private func waitForRelistenCompletion(timeout: Duration? = nil) async -> Bool {
        let waiterID = UUID()
        // Registered below on this same main-actor turn, before this task can run.
        let timer = timeout.map { timeout in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.relistenWaiters.removeValue(forKey: waiterID)?.resume(returning: false)
            }
        }
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                relistenWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.relistenWaiters.removeValue(forKey: waiterID)?.resume(returning: false)
            }
        }
    }

    private func notifyRelistenCompletion() {
        let waiters = relistenWaiters.values
        relistenWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: true) }
    }

    /// Episodes (by audio URL) whose playback or canonical queue push waits for relisten writes.
    @ObservationIgnored private(set) var episodesWaitingForRelistenWrite: Set<String> = []

    /// Whether a relisten write for this episode is still in flight.
    func hasPendingRelistenWrite(episodeUrl: String) -> Bool {
        pendingRelistenWrites[episodeUrl] != nil
    }

    /// Sends a relisten's server write, and holds every playback push for that episode
    /// until it lands.
    ///
    /// The server orders the two by client event time. The write is stamped at the tap and
    /// the load's now-playing push later, so a push that lands FIRST leaves the server
    /// holding the newer time: the un-complete is judged stale and ignored, and the episode
    /// plays while the server still says finished. Server 2026.9.333 stopped a now-playing
    /// push from un-completing on its own, which is what used to hide the race.
    ///
    /// Playback itself never waits — only the push. A hand relisten's write is a single request, so its hold is bounded by
    /// the request's timeout, and a failed write releases the push. A playlist run's add (`enqueuePlaylistAdd`) holds its own
    /// episode's LIVE playback push in the same way, with no deadline, until it answers: it lands, is dropped or fails.
    /// It may first wait its turn in the playlist lane behind the run's earlier adds. The full sync's steps 5a (owed stops) and
    /// 5d (the periodic claim) and the lifecycle flush push with `PlaylistAddWait.deadlineThenSkip` instead: they wait for a
    /// playlist add at most `playlistLaneFenceDeadline`, then skip that episode's push for this pass.
    /// The queue pushes treat a playlist add differently: the debounced or standalone push waits for it at most
    /// `playlistLaneFenceDeadline` and then goes ahead, and a full sync skips its queue step instead of waiting.
    func sendRelistenWrite(episodeUrl: String, _ write: @escaping @MainActor () async -> Void) {
        registerRelistenWrite(episodeUrl: episodeUrl, writeID: UUID(), write)
    }

    @discardableResult
    private func registerRelistenWrite(episodeUrl: String, writeID: UUID,
                                       _ write: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let task = Task { await write() }
        pendingRelistenWrites[episodeUrl] = task
        inFlightRelistenWrites[writeID] = (episodeUrl, task)
        Task { [weak self] in
            await task.value
            guard let self else { return }
            self.inFlightRelistenWrites[writeID] = nil
            self.notifyRelistenCompletion()
            guard self.pendingRelistenWrites[episodeUrl] == task else { return }
            self.pendingRelistenWrites[episodeUrl] = nil
        }
        return task
    }

    // MARK: - The playlist lane

    /// How a failed `POST /queue/add` in the playlist lane is tried again.
    enum QueueAddRetry: Equatable, Sendable {
        /// A 429: wait its `Retry-After`, in seconds, then send the same add again. 429s count toward no cap.
        case after(seconds: Int)
        /// A 5xx or a network failure: wait `queueAddBackoff(afterFailure:)`, then send the same add again.
        case backoff
        /// Any other answer is definite: the add is not sent again.
        case never
    }

    /// 5xx and network failures one playlist add may meet before the lane gives up and drains. 429s do not count.
    nonisolated static let playlistAddMaxTransientFailures = 6

    /// The wait after the `failure`th (1-based) 5xx or network failure of one add: 2, 4, 8, 16, then 32 s.
    nonisolated static func queueAddBackoff(afterFailure failure: Int) -> Duration {
        .seconds(1 << min(max(failure, 1), 5))
    }

    /// How the lane treats a failed add:
    /// - a 429 waits its `Retry-After` (`YourPodsProError.rateLimited` carries it, already clamped to 1–300 s as `SyncBackoff`
    ///   applies it);
    /// - a 5xx, or a failure on the way (no connection, a timeout, a cancelled or unreadable response, a sign-in refresh that
    ///   could not reach its server) backs off;
    /// - anything else is definite: every other 4xx (a 401 the client already retried once, 402, 403, 404, 409, …), a request
    ///   that could not be built, a task cancellation.
    nonisolated static func queueAddRetry(after error: any Error) -> QueueAddRetry {
        if let pro = error as? YourPodsProError {
            switch pro {
            case .rateLimited(let seconds): return .after(seconds: seconds)
            case .serverError, .connectionFailed, .sessionRefreshFailed, .requestCancelled, .invalidResponse: return .backoff
            default: return .never
            }
        }
        if error is URLError { return .backoff }
        return .never
    }

    /// The wait between two attempts of one playlist add. Tests replace it, so they never really sleep. The lane runs it as its
    /// own task, which `setSyncClient` cancels: a wait ends early when the client or the account changes.
    @ObservationIgnored var queueAddSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// How long the debounced or standalone queue push and the full sync's queue step wait for playlist adds still in the lane
    /// and how long the full sync's and the lifecycle flush's playback pushes wait for their episode's. Past it the queue push goes
    /// ahead without them, and the full sync skips its queue step for this pass: a full sync's push would drop a row finished
    /// elsewhere whose add is still queued, and that row would then be lost.
    /// The drained lane asks for the queue push the full sync skipped. The live playback push has no such deadline: it waits
    /// for its own episode's add until the add answers. Tests set it to zero or to an hour; they never wait it out.
    @ObservationIgnored var playlistLaneFenceDeadline: Duration = .seconds(3)
    /// The episode guid of each playlist add not yet finished, by write id: what `noteEpisodesMarkedPlayed` looks through.
    @ObservationIgnored private var playlistLaneEpisodeGuids: [UUID: String] = [:]
    /// The playlist adds whose episode was marked played here after they were enqueued: each is dropped, unsent, at its next
    /// attempt. Flagged by `noteEpisodesMarkedPlayed`, never by a store read.
    @ObservationIgnored private var playlistLaneMarkedPlayed: Set<UUID> = []
    /// How many playlist adds the lane still tracks for a mark. A test seam: it is 0 once every add has finished.
    var playlistLaneTrackedCount: Int { playlistLaneEpisodeGuids.count + playlistLaneMarkedPlayed.count }
    /// The write ids of the playlist adds not yet finished. The queue push and the full sync's queue step give these only
    /// `playlistLaneFenceDeadline`, and so do the full sync's and the lifecycle flush's playback pushes
    /// (`PlaylistAddWait.deadlineThenSkip`). The live playback push waits for its own episode's add until it answers.
    @ObservationIgnored private var playlistLaneWriteIDs: Set<UUID> = []

    /// How a playback push waits for a playlist add still pending for its episode.
    enum PlaylistAddWait: Sendable {
        /// The live push: until the add lands, is dropped or fails, with no deadline (add, then push).
        case untilItAnswers
        /// The full sync's Group B (owed stops, step 5a; the periodic claim, step 5d) and the lifecycle flush: at most
        /// `playlistLaneFenceDeadline`, then this episode's push is skipped for this pass. A skipped stop stays owed in the
        /// stop outbox; a skipped claim goes out with the next push.
        case deadlineThenSkip
    }
    /// A full sync skipped its queue step for pending playlist adds: the drained lane asks for a queue push.
    @ObservationIgnored private var queuePushOwedWhenLaneDrains = false

    /// Episodes just marked played here, from the paths every local mark goes through: `PodcastManager.markEpisodeAsPlayed`,
    /// `markEpisodesAsPlayed`, `markEpisodePlayedLocally` and `undoBulkAction` (an undo that puts an episode back to played).
    /// A playlist add still pending for one of them would un-complete it on every device, so it is flagged and dropped,
    /// unsent, at its next attempt. Only the adds pending now are flagged: a mark made before an add was enqueued never
    /// drops it. In memory: the lane reads no store.
    func noteEpisodesMarkedPlayed(_ guids: Set<String>) {
        for (writeID, guid) in playlistLaneEpisodeGuids where guids.contains(guid) {
            playlistLaneMarkedPlayed.insert(writeID)
        }
    }

    /// The last playlist add enqueued: the next one starts only once it has finished, so the lane sends one at a time, in order.
    @ObservationIgnored private var playlistLaneTail: Task<Void, Never>?
    /// Bumped when the lane drains: every add enqueued before it is dropped, unsent.
    @ObservationIgnored private var playlistLaneGeneration = 0
    /// The retry wait running now, if any; `setSyncClient` cancels it.
    @ObservationIgnored private var playlistLaneWait: Task<Void, any Error>?

    /// How one playlist add ended.
    private enum PlaylistAddDelivery {
        /// The server took it, answering this queue version (nil when the answer named none).
        case landed(version: Int?)
        /// Sent, and refused for good or given up on: it may or may not have reached the server.
        case failed
        /// Never sent: the account changed, the lane drained, or the row no longer wants it.
        case dropped
    }

    /// `POST /queue/add` for one episode of a playlist run,
    /// through the playlist lane: one at a time, in the order enqueued, so a 200-item run never bursts. Only a playlist run's adds
    /// come here; every other add is `sendQueueAdd`, unpaced, as before. The request and its acknowledgement are `sendQueueAdd`'s.
    ///
    /// Fenced like every relisten write, registered at enqueue (`registerRelistenWrite`):
    /// - the LIVE playback push for its own episode waits for it with no deadline, until it lands, is dropped or fails
    ///   (the server does not judge `/queue/add` stale, so a now-playing push that landed first would be undone by the late
    ///   add). The full sync's steps 5a and 5d and the lifecycle flush use `PlaylistAddWait.deadlineThenSkip`: at most
    ///   `playlistLaneFenceDeadline`, then that episode's push is skipped for this pass and stays owed;
    /// - the debounced or standalone queue push waits for playlist adds at most `playlistLaneFenceDeadline`, then goes ahead,
    ///   and Up Next converges at the next full sync;
    /// - a full sync whose fences still see playlist adds past that deadline skips its queue step for this pass, and the
    ///   drained lane asks for a queue push: its push would drop a row finished elsewhere whose add is still queued.
    /// Each attempt first re-checks the account, the lane and the row (`deliverPlaylistAdd`), and retries as
    /// `queueAddRetry(after:)` says. Does nothing without a sync client, and sends nothing to a backend without queue sync.
    private func enqueuePlaylistAdd(_ item: QueueItem, addToTop: Bool) {
        guard let syncClient else { return }
        let syncItem = QueueSyncItem(
            podcastUrl: item.podcastUrl,
            episodeUrl: item.audioUrl,
            episodeGuid: item.id,
            sortOrder: 0,
            positionSec: 0,
            title: item.title,
            podcastTitle: item.podcastTitle,
            artworkUrl: item.artworkUrl,
            durationSec: item.durationSeconds.map { Double($0) }
        )
        let episodeGuid = item.id, episodeUrl = item.audioUrl
        let writeID = UUID()
        let account = settingsManager?.activeTierAccount
        let generation = playlistLaneGeneration
        episodeAddAcknowledgements[writeID] = EpisodeAddAcknowledgement(
            client: syncClient, profileID: settingsManager?.activeProfileId,
            account: account, baseline: lastKnownQueueVersion,
            episodeURL: episodeUrl)
        // Play Again is the listener's stated intent, so a window pulled while the add is pending must not mark the episode
        // played and prune its row. The note lasts only while the add is pending: its landing confirms it (a pull that starts
        // after that applies again), and a drop or a give-up withdraws it.
        podcastManager?.episodeActionSync.noteLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
        let previous = playlistLaneTail
        playlistLaneWriteIDs.insert(writeID)
        // From now on a mark of this episode reaches this add (`noteEpisodesMarkedPlayed`): "since it was enqueued".
        playlistLaneEpisodeGuids[writeID] = episodeGuid
        let task = registerRelistenWrite(episodeUrl: episodeUrl, writeID: writeID) { [weak self] in
            // No queue sync here (gPodder, Nextcloud): nothing is sent, so nothing will ever consume the acknowledgement.
            guard await syncClient.supportsQueueSync else {
                self?.episodeAddAcknowledgements[writeID] = nil
                self?.podcastManager?.episodeActionSync.forgetLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
                return
            }
            guard let self else { return }
            // The add enqueued before this one finishes first, however it ends.
            await previous?.value
            switch await self.deliverPlaylistAdd(syncItem, item: item, addToTop: addToTop, client: syncClient, account: account,
                                                 generation: generation, writeID: writeID) {
            case .dropped:
                // Never sent: it changed nothing on any server, so no canonical push may weigh it.
                self.episodeAddAcknowledgements[writeID] = nil
                self.podcastManager?.episodeActionSync.forgetLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
            case .failed:
                self.episodeAddAcknowledgements[writeID]?.completed = true
                self.podcastManager?.episodeActionSync.forgetLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
            case .landed(let version):
                self.episodeAddAcknowledgements[writeID]?.completed = true
                self.episodeAddAcknowledgements[writeID]?.version = version.flatMap { Int64(exactly: $0) }
                self.podcastManager?.episodeActionSync.confirmLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
            }
        }
        playlistLaneTail = task
        Task { [weak self] in
            await task.value
            guard let self else { return }
            self.playlistLaneWriteIDs.remove(writeID)
            self.playlistLaneEpisodeGuids[writeID] = nil
            self.playlistLaneMarkedPlayed.remove(writeID)
            guard self.playlistLaneWriteIDs.isEmpty, self.queuePushOwedWhenLaneDrains else { return }
            self.queuePushOwedWhenLaneDrains = false
            self.logger.info("⟦LISTQUEUE⟧ the playlist lane drained: asking for the queue push a full sync skipped")
            self.pushQueueToProServerDebounced()
        }
    }

    /// One playlist add's attempts. Before each one it is dropped, unsent and logged, when:
    /// - the lane drained since it was enqueued;
    /// - the sync client or the account (`SettingsManager.activeTierAccount`) is not the one it was enqueued under;
    /// - its row is neither in Up Next nor the loaded item: removed, or played through;
    /// - its episode was marked played here since it was enqueued (an add would un-complete it on every device): flagged by
    ///   `noteEpisodesMarkedPlayed`, in memory, so no attempt reads the store.
    /// A 429 waits its `Retry-After` with no cap. A 5xx or network failure backs off, and the
    /// `playlistAddMaxTransientFailures`th drains the lane: every add still queued is dropped and its fence released. After
    /// that the row stays in Up Next, and the next full queue sync settles it, as before the playlist lane.
    private func deliverPlaylistAdd(_ syncItem: QueueSyncItem, item: QueueItem, addToTop: Bool, client: any SyncClient,
                                    account: String?, generation: Int, writeID: UUID) async -> PlaylistAddDelivery {
        let label = item.id
        var transientFailures = 0
        while true {
            guard generation == playlistLaneGeneration else {
                logger.notice("⟦LISTQUEUE⟧ \(label, privacy: .public): the playlist lane drained; dropped, not sent")
                return .dropped
            }
            guard syncClient === client, settingsManager?.activeTierAccount == account else {
                logger.notice("⟦LISTQUEUE⟧ \(label, privacy: .public): the account changed since it was queued; dropped, not sent")
                return .dropped
            }
            guard audioManager.currentItem?.id == item.id
                    || audioManager.queue.contains(where: { !$0.isClipRow && $0.id == item.id }) else {
                logger.notice("⟦LISTQUEUE⟧ \(label, privacy: .public): no longer in Up Next or loaded; dropped, not sent")
                return .dropped
            }
            guard !playlistLaneMarkedPlayed.contains(writeID) else {
                logger.notice("⟦LISTQUEUE⟧ \(label, privacy: .public): marked played here while its add waited; dropped, not sent")
                return .dropped
            }
            // Re-noted at each attempt, so a long wait does not outlive the note's window.
            podcastManager?.episodeActionSync.noteLocalRelisten(guid: item.id, audioUrl: item.audioUrl)
            let wait: Duration
            do {
                return .landed(version: try await client.addToQueue(item: syncItem, addToTop: addToTop))
            } catch {
                // The client may have changed while the request was in flight, when no wait was running for `setSyncClient` to
                // cancel: an add for an account that is gone is dropped now, before its answer is weighed. Not after its
                // Retry-After, and not as a failure: an old account's sixth transient failure must not
                // drain the lane under the new account's adds.
                guard syncClient === client, settingsManager?.activeTierAccount == account else {
                    logger.notice("⟦LISTQUEUE⟧ \(label, privacy: .public): the account changed while its request was out; dropped, not retried")
                    return .dropped
                }
                switch Self.queueAddRetry(after: error) {
                case .never:
                    logger.error("⟦LISTQUEUE⟧ \(label, privacy: .public): /queue/add refused, not retried: \(error.localizedDescription)")
                    return .failed
                case .after(let seconds):
                    wait = .seconds(seconds)
                case .backoff:
                    transientFailures += 1
                    guard transientFailures < Self.playlistAddMaxTransientFailures else {
                        playlistLaneGeneration &+= 1
                        logger.error("⟦LISTQUEUE⟧ \(label, privacy: .public): /queue/add failed \(transientFailures) times; giving up, and the playlist lane drains: \(error.localizedDescription)")
                        return .failed
                    }
                    wait = Self.queueAddBackoff(afterFailure: transientFailures)
                }
                logger.info("⟦LISTQUEUE⟧ \(label, privacy: .public): /queue/add failed (\(error.localizedDescription)); next try in \(wait)")
            }
            let sleep = queueAddSleep
            let waiting = Task { try await sleep(wait) }
            playlistLaneWait = waiting
            do {
                try await waiting.value
            } catch {
                logger.notice("⟦LISTQUEUE⟧ \(label, privacy: .public): the wait before the next try ended early")
            }
            if playlistLaneWait == waiting { playlistLaneWait = nil }
        }
    }

    // MARK: - Playback CAS

    /// Per-episode CAS baselines. Built on first read, so construction (a file read) happens on first sync
    /// rather than at launch; injectable so tests can drive a temp file.
    ///
    /// The store belongs to one profile: a version is a per-account row counter, so another account's version that
    /// happens to match would authorise a write this device never agreed to. `rebindPlaybackBaselinesIfProfileChanged`
    /// drops a store built for another profile, and the next read builds the active one's. A store a caller assigned is
    /// never swapped.
    var playbackBaselines: PlaybackBaselineStore {
        get {
            if let playbackBaselinesStorage { return playbackBaselinesStorage }
            let profile = UserDefaults.standard.string(forKey: "activeProfileId")
            let store = PlaybackBaselineStore(profileId: profile)
            playbackBaselinesStorage = store
            playbackBaselinesBuiltFor = .some(profile)
            return store
        }
        set {
            playbackBaselinesStorage = newValue
            playbackBaselinesBuiltFor = nil
        }
    }
    @ObservationIgnored private var playbackBaselinesStorage: PlaybackBaselineStore?
    /// The profile the stored baselines were built for. The outer `nil` means there is no store yet, or a caller assigned it.
    @ObservationIgnored private var playbackBaselinesBuiltFor: String??

    /// Lets go of the baselines of a profile that is no longer the active one, after writing them to that profile's file:
    /// `recordAgreement` changes memory only, and its callers persist separately.
    private func rebindPlaybackBaselinesIfProfileChanged() {
        guard case .some(let built) = playbackBaselinesBuiltFor,
              built != UserDefaults.standard.string(forKey: "activeProfileId") else { return }
        playbackBaselinesStorage?.persist()
        playbackBaselinesStorage = nil
        playbackBaselinesBuiltFor = nil
        logger.info("Playback baselines released: the active profile changed")
    }

    /// Whether a push must not claim `nowPlaying: true` for an episode the server holds finished
    /// (a client MUST NOT push `nowPlaying:true` for a completed episode, and only a
    /// play the listener chose is a relisten). On a matching baseline such a claim, carrying
    /// `completed: false`, is a CAS un-complete on every device.
    ///
    /// - Parameters:
    ///   - claimsCompleted: the push already asserts `completed: true` (the ladder's own re-push).
    ///   - agreedFinished: the baseline's `syncedCompleted`.
    ///   - playedLocally: the library row's `isPlayed`, or `nil` when the library holds no row for the
    ///     episode (a queue-only or search episode).
    ///   - relistenChosen: the listener chose to replay it (a noted relisten, or a push that waited for
    ///     the relisten's write).
    ///
    /// The library row outranks the baseline. The relisten signals are transient: `localRelistens` lasts
    /// `relistenIntentWindowSeconds` and is in memory, and a pending write lasts one request for a hand relisten, or while
    /// a playlist run's add waits its turn and retries in the playlist lane (minutes, under 429s or an outage). A relisten
    /// also seeds the baseline's `syncedCompleted` to `true` until the first acked push, so after an
    /// offline relisten that outlives the window, or a relaunch before any ack, `agreedFinished` is `true`
    /// for an episode the listener chose to replay. The durable record of that choice is the library row,
    /// which the relisten un-played, so the baseline decides only when there is no row.
    nonisolated static func withholdsNowPlayingClaim(
        nowPlaying: Bool, claimsCompleted: Bool, agreedFinished: Bool, playedLocally: Bool?, relistenChosen: Bool
    ) -> Bool {
        nowPlaying && !claimsCompleted
            && finishedHereAndNotRelistened(playedLocally: playedLocally, agreedFinished: agreedFinished, relistenChosen: relistenChosen)
    }

    /// Whether an episode counts as finished here with no relisten chosen: the one precedence that decides the finished-episode gate
    /// (`withholdsNowPlayingClaim`), the claim a stop makes (`stopCarriesCompleted`) and whether a parked return sends
    /// `/queue/add` (`parkedReturnSendsQueueAdd`). The library row outranks the baseline, and a chosen relisten wins over
    /// both. Kept in one place so the three decisions cannot drift apart.
    ///
    /// - Parameters:
    ///   - playedLocally: the library row's `isPlayed`, or `nil` when the library holds no row for the episode.
    ///   - agreedFinished: the baseline's `syncedCompleted`; decides only when there is no library row.
    ///   - relistenChosen: the listener chose to replay it (a noted relisten, or a push that waited for the relisten's write).
    nonisolated static func finishedHereAndNotRelistened(
        playedLocally: Bool?, agreedFinished: Bool, relistenChosen: Bool
    ) -> Bool {
        (playedLocally ?? agreedFinished) && !relistenChosen
    }

    /// Whether a stop must CLAIM `completed: true` for an episode finished here (the stop half of the finished-episode gate). The
    /// claim is what the push's `PlaybackSnapshot` asserts to the reconciler; `wireCompleted` decides whether the key also
    /// goes on the wire.
    ///
    /// A `nowPlaying: false` push that names no `completed` claims the `QueueItem.isPlayed` snapshot. That snapshot is a
    /// durable value: a pulled completion updates only the library `Episode`, so while the episode plays it still reads
    /// `false`. The pull seeds a matching `(version, completed: true)` baseline right after the pulled window applies, and on
    /// the server's versioned arm the push writes `completed` verbatim, so a stop claiming the snapshot would un-complete
    /// the episode on every device. The same decision as `withholdsNowPlayingClaim`, with the same precedence (the library
    /// row outranks the baseline, and a relisten wins), except that a stop is never withheld: it goes out, claiming what is
    /// agreed.
    ///
    /// - Parameters:
    ///   - completedNamed: the caller passed an explicit `completed`. An explicit `false` is an un-complete (mark unplayed)
    ///     and goes through as sent.
    ///   - claimsCompleted: the push already asserts `completed: true`.
    ///   - agreedFinished, playedLocally, relistenChosen: as in `withholdsNowPlayingClaim`.
    nonisolated static func stopCarriesCompleted(
        nowPlaying: Bool, completedNamed: Bool, claimsCompleted: Bool, agreedFinished: Bool, playedLocally: Bool?, relistenChosen: Bool
    ) -> Bool {
        !nowPlaying && !completedNamed && !claimsCompleted
            && finishedHereAndNotRelistened(playedLocally: playedLocally, agreedFinished: agreedFinished, relistenChosen: relistenChosen)
    }

    /// The `completed` a push puts on the wire: `nil` (the key is omitted) for a stop that names no `completed` and either
    /// claims no finish or claims one and shows a position, and for a now-playing claim that names none and claims none
    /// unless the baseline agrees a finish; otherwise the claim, as before. `snapshot.completed` keeps the claim either way.
    ///
    /// **A stop that isn't a finish never carries `completed`**: an explicit `false` on the versioned arm
    /// un-completes a newer-stamped completed row, and the server's flags-only stop fixture has no `completed` key. This used to send the claim (`false`) for every stop that named nothing: an ordinary stop, a
    /// switch-away clear, a parked return, an outbox replay.
    ///
    /// **A now-playing claim that asserts nothing about completion omits the key too**: the cold-start claim's fixture has no `completed` key. The one exception is a claim
    /// against a baseline that agrees the server holds the episode finished (`agreedFinished`): its `false` is the server's
    /// CAS un-complete (an explicit `completed: false` on a matching baseline still writes), the relisten's
    /// recovery path, so it still goes out.
    ///
    /// On a current server an omitted `completed` keeps the stored flag, where a stop that sent `true` ran the server's
    /// now-playing exclusivity completion clear on every OTHER episode of the user, ending whatever another device was
    /// playing. On an older server an omitted key decoded as `false`, the same as the explicit `false` this
    /// replaces, so omitting is never worse. A claimed finish is not lost: the completion outbox carries the `true`,
    /// versionless.
    ///
    /// A stop that records a finish keeps the server's position guard. A row
    /// at position 0 with `completed: false` is the deliberate un-complete signature (the sync contract's conflict
    /// exemption). An omitted key on a fresh row (`baseVersion` 0), or on a row whose flag is still `false` because the outbox
    /// has not drained, reads that way, both in this app's ladder and to every other reader. So a claimed finish that shows no
    /// position (a flags-only stop) or shows 0 keeps sending `true`.
    ///
    /// - Parameters:
    ///   - completedNamed: the caller passed an explicit `completed` (the periodic push, an un-complete, a ladder re-push of
    ///     a finish): it goes out as named.
    ///   - claimsCompleted: the push's claim, `snapshot.completed`.
    ///   - agreedFinished: the stored baseline's `syncedCompleted`. It matters only to a now-playing claim that names and
    ///     claims no `completed`; a stop ignores it.
    ///   - positionSec: the position the push asserts, or `nil` when it asserts none.
    nonisolated static func wireCompleted(
        nowPlaying: Bool, completedNamed: Bool, claimsCompleted: Bool, agreedFinished: Bool, positionSec: Double?
    ) -> Bool? {
        if !nowPlaying && !completedNamed && (!claimsCompleted || (positionSec ?? 0) > 0) { return nil }
        if nowPlaying && !completedNamed && !claimsCompleted { return agreedFinished ? false : nil }
        return claimsCompleted
    }

    /// Whether a parked episode's return to the top of Up Next may send `/queue/add`: the local gate of
    /// `requeueUnlessFinished`. The server's add un-completes the episode on every device, unconditionally, so the add is sent
    /// only when the episode is not finished here. The same precedence as `withholdsNowPlayingClaim`: the library row outranks
    /// the baseline, and a noted relisten wins. It decides first, and a `false` reads nothing; a `true` is not enough on its own:
    /// the server's row must then say the episode is not finished (read-first re-add).
    ///
    /// - Parameters:
    ///   - queueWritesBlocked: this account may not write the server queue (`queueWritesBlocked`).
    ///   - playedLocally, agreedFinished, relistenChosen: as in `withholdsNowPlayingClaim`.
    nonisolated static func parkedReturnSendsQueueAdd(
        queueWritesBlocked: Bool, playedLocally: Bool?, agreedFinished: Bool, relistenChosen: Bool
    ) -> Bool {
        !queueWritesBlocked
            && !finishedHereAndNotRelistened(playedLocally: playedLocally, agreedFinished: agreedFinished, relistenChosen: relistenChosen)
    }

    /// What became of one `pushPlaybackWithCAS` push. The stop outbox reads it to decide whether the server has answered for a
    /// stop (`sendStop`); every other caller ignores it.
    enum PlaybackPushOutcome: Equatable {
        /// `accepted[]` named the episode, for this push or for the re-push that resolved its conflict.
        case acked
        /// An answer that did not accept it: an adopt, a prompt, a give-up, both sides playing, or arrays that name it nowhere.
        /// `serverNowPlaying` is the refusing row's flag, `nil` when nothing refused it.
        case answeredWithoutAck(serverNowPlaying: Bool?)
        /// The client answered `nil`: a gPodder client (the `SyncClient` default `syncPlayback` returns `nil`; Vault has no
        /// client to ask), or a 2xx body that did not decode (`YourPodsProClient` reads it with `try?`). A server without versioned
        /// playback is not this case: `ProPlaybackSyncResponse` decodes absent arrays as empty, so its answer is `.answeredWithoutAck`.
        case noAnswer
        /// The request threw. `permanent` when the server refused the body for good (`YourPodsProError.isPermanentRejection`).
        case failed(permanent: Bool)
        /// Never sent: cancelled, a playlist moment, a withheld claim (adopted, stale restore or finished), or a relisten wait cut short.
        case notSent
    }

    /// Push one episode's playback state under compare-and-set (CAS), then act on the answer.
    ///
    /// This is the seam the whole contract runs through. Before it existed, every push
    /// sent `baseVersion: nil` — legacy last-write-wins — and discarded the response, so
    /// `PlaybackReconciler`, `PlaybackSyncCoordinator` and the server's conflict
    /// persistence were all correct and all connected to nothing.
    ///
    /// - Parameters:
    ///   - baseVersionOverride: set only on a resolving re-push, where the baseline is the
    ///     version the *conflict* reported. Valid for that push and nothing else — the
    ///     store still holds the older agreed version, and must, until this push is acked.
    ///   - attempt: 1 for the ordinary push. `PlaybackSyncCoordinator` stops emitting
    ///     re-pushes at `maxAttempts`, which bounds this recursion.
    /// - Returns: What became of the push. Only the stop outbox reads it.
    @discardableResult
    func pushPlaybackWithCAS(
        item: QueueItem,
        positionSec: Double?,
        durationSec: Double? = nil,
        nowPlaying: Bool,
        completed: Bool?,
        client: any SyncClient,
        eventTime: Date?,
        attempt: Int,
        baseVersionOverride: Int64? = nil,
        laneWait: PlaylistAddWait = .untilItAnswers
    ) async -> PlaybackPushOutcome {
        guard !Task.isCancelled else { return .notSent }
        // A playlist moment NEVER reaches /playback/sync. This is the one
        // funnel every now-playing write goes through, the orchestrator's periodic push
        // included, so the rule is enforced here rather than trusted to each caller.
        guard !item.isPlaylistSegment else {
            logger.debug("Playback push skipped — \(item.title) is a playlist moment")
            return .notSent
        }
        // A Quit that ended this device's claim is the last word it says about now-playing. ⌘Q's own window teardown fires
        // `scenePhase .background` after `applicationShouldTerminate`, and a sync still running can reach step 5d, and
        // audio plays on until exit: either claim would be stamped after the stop and re-flag the row. Stops pass through.
        if nowPlaying, claimEndedByQuit {
            logger.info("⟦QUIT⟧ now-playing claim withheld for \(item.title): Quit ended this device's claim")
            return .notSent
        }
        // An episode whose latest state here came only from another device's
        // row claims nothing until the listener acts on it, at any age. Its row is that device's (a handoff, a newer position,
        // the now-playing fallback, the Watch's relay), and a claim at the adopted stamp lands verbatim: it re-flags a row a stop or
        // the fallback left false, which every paused or empty player then adopts, and bumps the version under the
        // device that is playing. Every claim path ends here: a load's push, step 5d, `recordPause`'s heartbeat and the
        // `.background`/Quit flush. A stop never reaches this check; `recordStop` decides an adopt-only stop.
        if nowPlaying, audioManager.claimAwaitsListener(for: item) {
            logger.info("⟦claim-withheld⟧ now-playing claim withheld for \(item.title): taken from another device's row, untouched here since")
            return .notSent
        }
        // The restored episode, saved more than 30 minutes ago, claims nothing
        // until this launch plays it. A scrub, an adopt or a pause marks it observed, and none of them is a listen. Asked only
        // of a claim: a stop is never aged out. The broader adopted-row withhold sits directly above.
        if nowPlaying, audioManager.withholdsRestoredNowPlayingClaim(for: item) {
            logger.info("⟦claim-withheld⟧ now-playing claim withheld for \(item.title): restored with a stamp more than 30 min old and not played this launch")
            return .notSent
        }
        // A claim that gets past both withholds is this device acting on the episode, which ends what an adopt-only
        // stop remembered about its row (`rememberDeclinedAdopt`). Before the request: the act counts, not the landing. The
        // first test is an in-memory flag, so a push with nothing to release reads nothing else.
        if nowPlaying, playbackBaselines.hasDismissedAdopts, let owner = stopOutboxOwner {
            playbackBaselines.clearDismissedAdopt(episodeUrl: item.audioUrl, owner: owner)
        }
        // Read before the loop: once it exits no write is pending, but the wait itself is the evidence
        // that this push follows a relisten the listener chose.
        let waitedForRelisten = pendingRelistenWrites[item.audioUrl] != nil
        // A playlist add (`enqueuePlaylistAdd`) holds the live push like a hand relisten's write, with no deadline, until it
        // lands, is dropped or fails: the server never judges `/queue/add` stale, so
        // a now-playing push that landed while the row was still completed would be undone by the late add. The full sync's
        // Group B and the lifecycle flush (`.deadlineThenSkip`) wait for it only `playlistLaneFenceDeadline`, then skip this
        // episode's push for this pass: a sync or a flush is not held by a long lane. A hand write is waited for either way.
        let laneDeadline = ContinuousClock.now + playlistLaneFenceDeadline
        while pendingRelistenWrites[item.audioUrl] != nil {
            let laneOnly = laneWait == .deadlineThenSkip
                && !inFlightRelistenWrites.contains { $0.value.url == item.audioUrl && !playlistLaneWriteIDs.contains($0.key) }
            if laneOnly, ContinuousClock.now >= laneDeadline {
                logger.info("⟦LISTQUEUE⟧ playback push for \(item.title) skipped this pass: its playlist add is still in the lane; it stays owed")
                return .notSent
            }
            episodesWaitingForRelistenWrite.insert(item.audioUrl)
            defer { episodesWaitingForRelistenWrite.remove(item.audioUrl) }
            logger.info("Playback push for \(item.title) waits for its relisten write to land")
            let landed = await waitForRelistenCompletion(
                timeout: laneOnly ? max(.zero, ContinuousClock.now.duration(to: laneDeadline)) : nil)
            guard !Task.isCancelled, landed || laneOnly else { return .notSent }
        }
        guard !Task.isCancelled else { return .notSent }
        let url = item.audioUrl
        // Never claim now-playing for an episode the server holds finished, unless the
        // listener chose to replay it. A claimed completion skips the library lookup, and so does a stop
        // that names `completed` (an explicit `false` is an un-complete and goes out as sent). A stop that
        // names nothing looks the episode up: it claims `completed: true` for an episode finished here,
        // because the `QueueItem.isPlayed` it would send is a stale snapshot (`wireCompleted` then decides whether
        // the key goes on the wire). Playback itself never waits on any of this.
        let callerClaim = completed ?? item.isPlayed
        var claimsCompleted = callerClaim
        let agreedFinished = playbackBaselines.baseline(for: url)?.syncedCompleted == true
        if !callerClaim, nowPlaying || completed == nil {
            let playedLocally = podcastManager?.episodeActionSync.resolveEpisode(guid: item.id, audioUrlFallback: url)?.episode.isPlayed
            let relistenChosen = waitedForRelisten
                || podcastManager?.episodeActionSync.hasRecentLocalRelisten(guid: item.id, audioUrl: url) == true
            if Self.withholdsNowPlayingClaim(
                nowPlaying: nowPlaying, claimsCompleted: callerClaim, agreedFinished: agreedFinished,
                playedLocally: playedLocally, relistenChosen: relistenChosen
            ) {
                logger.info("⟦claim-withheld⟧ now-playing claim withheld for \(item.title): finished here (library or agreed baseline) and no relisten was chosen")
                return .notSent
            }
            if Self.stopCarriesCompleted(
                nowPlaying: nowPlaying, completedNamed: completed != nil, claimsCompleted: callerClaim,
                agreedFinished: agreedFinished, playedLocally: playedLocally, relistenChosen: relistenChosen
            ) {
                claimsCompleted = true
                logger.info("⟦finished-stop⟧ \(item.title): a stop claims completed:true (finished here, no relisten)")
            }
        }
        // The local side of row 4 is what this push *asserts*, not whatever the player has
        // drifted to since — that keeps the resolution deterministic for the request it
        // answers. Drift is the next cycle's problem, and the next cycle will see it.
        let pushedDuration = durationSec ?? item.durationSeconds.map(Double.init)
        let snapshot = PlaybackSnapshot(
            positionSec: positionSec,
            completed: claimsCompleted,
            nowPlaying: nowPlaying,
            // An unstamped stop never re-asserts its flag.
            stamped: eventTime != nil,
            // Ladder (d) tells "both finished" with the duration the server judges the refusal by.
            durationSec: pushedDuration
        )
        // The store this push reads its base version from. The answer is applied only while it is still the player's store:
        // `playback_states` is keyed by account, so an answer that arrives after the active profile changed is the previous
        // account's, and its version must not become the next account's baseline.
        let baselinesAtSend = playbackBaselines
        let baseVersion = baseVersionOverride
            ?? PlaybackReconciler.baseVersionForPush(baseline: baselinesAtSend.baseline(for: url))
        let wire = Self.wireCompleted(
            nowPlaying: nowPlaying, completedNamed: completed != nil, claimsCompleted: snapshot.completed,
            agreedFinished: agreedFinished, positionSec: positionSec)
        if wire == nil && snapshot.completed {
            logger.info("⟦finished-stop⟧ \(item.title): a stop omits completed (finished here; the server keeps its flag)")
        }

        let response: ProPlaybackSyncResponse?
        do {
            response = try await client.syncPlayback(
                podcastUrl: item.podcastUrl,
                episodeUrl: url,
                episodeGuid: item.id,
                positionSec: positionSec,
                durationSec: pushedDuration,
                nowPlaying: nowPlaying,
                // The server's CAS branch assigns the value columns verbatim (no merge) except
                // that a push stamped strictly older than the row keeps the stored flag, and an
                // OMITTED flag does too on a current server. An older server decodes an *absent* flag as
                // `false`, the same as the explicit `false` a stop used to send, so omitting is
                // never worse on any server.
                //
                // `wireCompleted` names the pushes that omit it: a stop that is not a finish
                // (an explicit `false` on the versioned arm un-completes
                // a newer-stamped completed row), a stop that claims a finish at a position, and a
                // now-playing claim that names and claims no `completed`.
                // Sending a claimed finish's `true` ran the server's
                // now-playing exclusivity completion clear on every other episode of the
                // user, ending what another device was playing. Production servers keep
                // the flag, and the completion
                // outbox carries the `true`. Every caller that names `completed` (the periodic
                // push, an un-complete, a ladder re-push of a finish) is sent verbatim, a
                // now-playing claim against an agreed-finished baseline still sends its `false`
                // (the CAS un-complete, a relisten's), and a claimed finish at position 0,
                // or with no position, still sends `true` (see `wireCompleted`).
                //
                // `snapshot.completed` is what the reconciler resolves this push against, so
                // the ladder still reads the claim (and the ack is recorded with it) whether
                // or not the key goes on the wire.
                completed: wire,
                // `InstallIdentity.installId`, NOT `self.deviceId`. The conflict sheet
                // labels a row by comparing this stamp against `InstallIdentity.installId`
                // (`SyncConflictSheet.localSideLabel`), and `self.deviceId` is the *profile's*
                // id — `ProfileSelectionView` creates every Pro profile with the same literal
                // its `proProfileName` uses. The two namespaces can never be equal, so
                // `.thisDevice` was unreachable and every row this device authored rendered
                // "Other Device" with a button offering to discard the user's own position —
                // which conflict resolution then writes fleet-wide.
                //
                // Only the argument changes. `self.deviceId` still travels to gPodder, where
                // `device_id` is part of the subscriptions primary key
                // (`ON CONFLICT (user_id, device_id, podcast_url)`); making that per-install
                // would fork one subscription row per install. Same lesson as the note on
                // `deviceId` above, which the episode-action channel already learned.
                deviceId: InstallIdentity.installId,
                clientUpdatedAt: eventTime,
                baseVersion: baseVersion,
                // The row names its episode, its show and its artwork, so the web player can list it.
                metadata: PlaybackRowMetadata(item)
            )
        } catch {
            logger.error("Playback CAS push failed for \(item.title): \(error.localizedDescription)")
            return .failed(permanent: YourPodsProError.isPermanentRejection(error))
        }

        // A deployment without versioned playback answers with no arrays, and gPodder/Vault clients
        // answer `nil`. Neither is an error — they are servers with nothing to say about CAS.
        guard !Task.isCancelled else { return .notSent }
        guard let response else { return .noAnswer }

        // The server acknowledged this write, so its stamp is the newest this device has landed for the
        // episode. A later "stop" must not carry an older one (see `stopStamp`).
        let acked = response.accepted.contains(where: { $0.episodeUrl == url })
        guard baselinesAtSend === playbackBaselines else {
            logger.info("Playback push answered after the active profile changed: the answer is the previous profile's and is not applied")
            return acked
                ? .acked
                : .answeredWithoutAck(serverNowPlaying: response.conflicts.last(where: { $0.episodeUrl == url })?.server.nowPlaying)
        }
        if acked, let eventTime {
            playbackBaselines.recordLandedWrite(episodeUrl: url, stamp: eventTime)
            // A claim landed after a stop this device still owes for the episode makes the stop obsolete: replayed, it would be
            // kept out by the claim and only bump the version.
            if nowPlaying, let owner = stopOutboxOwner {
                playbackBaselines.supersedeStop(episodeUrl: url, owner: owner, byClaimAt: eventTime)
            }
        }

        let strategy = settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy
        let outcome = PlaybackSyncCoordinator.apply(
            response: response,
            pushed: [url: snapshot],
            strategy: strategy,
            store: playbackBaselines,
            attempt: attempt,
            // `baseVersion` above is never nil on this seam (the stored version, or the `0` sentinel): this push is versioned,
            // so the server's answer for the position is the row's value to adopt.
            pushedVersioned: true
        )

        for adopt in outcome.adopts {
            applyPlaybackAdopt(adopt)
        }

        if !outcome.prompts.isEmpty {
            let rows = await ladderPromptRows(outcome.prompts, item: item, client: client)
            deliverConflicts(rows, strategy: strategy)
        }

        var answer: PlaybackPushOutcome = acked
            ? .acked
            : .answeredWithoutAck(serverNowPlaying: response.conflicts.last(where: { $0.episodeUrl == url })?.server.nowPlaying)
        for rePush in outcome.rePushes {
            // The resolving re-push's answer is the server's last word on this push: its ack, or a refusal it did not settle.
            answer = await pushPlaybackWithCAS(
                item: item,
                // A push that asserted no position stays flags-only through every resolving re-push. The
                // resolved position is then the server's own, and echoing it would stamp it with this push's time.
                // An absent position keeps the stored one; an explicit `completed` is still
                // assigned.
                positionSec: positionSec == nil ? nil : rePush.position,
                durationSec: durationSec,
                nowPlaying: nowPlaying,
                // A stop that is not a finish names no `completed` on its re-push either: the
                // resolved value here is the claim's `false` (or the server's own flag), and naming it would send the
                // explicit `false` `wireCompleted` exists to keep off the wire. Nil re-derives the same claim, so the
                // re-push is resolved against the same snapshot. A push that named `completed`, a now-playing claim and a
                // stop that claims a finish ("the device's finish still wins") send the resolved value as before.
                completed: !nowPlaying && completed == nil && !snapshot.completed ? nil : rePush.completed,
                client: client,
                eventTime: eventTime,
                attempt: attempt + 1,
                baseVersionOverride: rePush.baseVersion,
                laneWait: laneWait
            )
        }
        return answer
    }

    /// Write an adopted server position into the player.
    ///
    /// Guarded on the adopt still describing the episode that is loaded. A response can
    /// land after the user has moved on, and writing episode A's position onto episode B
    /// is precisely the silent corruption versioned playback exists to eliminate. `adoptRemotePosition`
    /// is the single definition of "take a remote position" — it writes `currentPosition`
    /// explicitly (an `AVPlayer.seek` alone is a no-op with no item loaded) and does not
    /// stamp a fresh local event time, because a remote adopt is not a local playback event.
    /// Take the server's state for this episode — **all** of it.
    ///
    /// `PlaybackSyncCoordinator` emits decisions as data rather than effects, which is what
    /// makes the deciding assertable without a network or an `AVPlayer`; this is the other
    /// half, where the decision becomes a write. `Adopt` carries `position` *and*
    /// `completed`, and taking only the position leaves the device holding a position it
    /// agreed to and a completion it did not — while the baseline records that the two
    /// sides agree, so nothing later re-raises it.
    ///
    /// Marked local-only on purpose: this IS the server's answer arriving, so echoing an
    /// `EpisodeAction` back would report its own input as news. Same reason
    /// `applyCompletedChanges` mutates directly.
    ///
    /// Internal rather than private so the write half can be driven directly in tests; the
    /// decision half already is.
    func applyPlaybackAdopt(_ adopt: PlaybackSyncCoordinator.Adopt) {
        guard let item = audioManager.currentItem, item.audioUrl == adopt.episodeUrl,
              !item.isPlaylistSegment else {
            logger.info("Skipped playback adopt — the loaded episode changed mid-flight")
            return
        }
        // The legacy reconcile always deferred to an active local session
        // (`performReconciliation`'s own `isBusyLocally`); nothing here did. A losing versioned
        // conflict resolving to `.adoptServer` could move the playhead — or flip
        // played/unplayed — out from under a live listen or a load in flight. Deferring is
        // not agreeing: the baseline stays wherever it was, so the next cycle's ordinary
        // push re-conflicts and this guard gets another chance once the device is free.
        // "Free" is `loadedItemBusyReason`, which also counts a player that MEANS to play: a stream-recovery
        // backoff or a stall holds `isPlaying` false, and an adopt landing then moves the playhead out from
        // under a listener who is waiting for the audio to come back.
        if let busy = loadedItemBusyReason {
            logger.info("Skipped playback adopt — device is \(busy, privacy: .public) for: \(adopt.episodeUrl, privacy: .public)")
            return
        }
        audioManager.adoptRemotePosition(adopt.position, eventTime: nil)

        // Until server-authoritative completion was enforced this was partly masked: the position heuristic re-marked
        // anything past 95% played, so an adopted completion near the end looked like it
        // worked. That crutch is gone on Pro — and it never covered the false direction,
        // where nothing else will clear a stale isPlayed.
        if adopt.completed {
            podcastManager?.markEpisodePlayedLocally(podcastUrl: item.podcastUrl, episodeGuid: item.id)
        } else {
            podcastManager?.markEpisodeAsUnplayedLocally(podcastUrl: item.podcastUrl, episodeGuid: item.id)
        }

        // Record the agreement HERE, after BOTH guards above have passed — not in
        // `PlaybackSyncCoordinator.apply()` before either guard runs. That ordering could
        // record an agreement for a value this method's own guards had just discarded,
        // violating `PlaybackBaselineStore`'s own stated invariant ("never record on a
        // value not accepted").
        playbackBaselines.recordAgreement(episodeUrl: adopt.episodeUrl, version: adopt.version, completed: adopt.completed)
        playbackBaselines.persist()

        logger.info("Adopted server position \(adopt.position) completed=\(adopt.completed) for: \(adopt.episodeUrl, privacy: .public)")
    }

    /// `serverTimestamp` is the arrival time, not an event time: a versioned conflict payload
    /// carries a `version`, not a clock. `deliverConflicts` uses it only to decide which of
    /// two reports of the same episode to keep, so "most recently observed" is the honest
    /// ordering and it matches how the rest of reconciliation already behaves.
    private func conflictRow(
        for prompt: PlaybackSyncCoordinator.Prompt,
        item: QueueItem
    ) -> SyncConflict? {
        // The server's side of a prompt is a wire double. One that is not a usable number of seconds is no position to
        // offer: no row is raised for it, and the local position stands.
        guard let serverPosition = Self.wireSeconds(prompt.serverPosition) else {
            logger.error("No conflict row for \(item.title): the server's position is not a usable number of seconds")
            return nil
        }
        return SyncConflict(
            episodeGuid: item.id,
            episodeTitle: item.title,
            podcastTitle: item.podcastTitle,
            podcastUrl: item.podcastUrl,
            artworkUrl: item.artworkUrl,
            audioUrl: item.audioUrl,
            localPosition: Int(prompt.localPosition),
            serverPosition: serverPosition,
            serverTimestamp: Int(Date().timeIntervalSince1970),
            totalDuration: item.durationSeconds,
            occurrenceCount: 1,
            // A row this device raised, resolved by the positions it shows. A ladder prompt usually DOES have a server
            // twin: the refusal files a `sync_conflicts` row, and `ladderPromptRows` shows
            // the prompt as that row. This row is the fallback for a prompt with no twin to name a side of, and the
            // shape of an Option A ask (`askAboutReconciledRow`), which the server never filed.
            isServerOriginated: false
        )
    }

    /// The sheet rows for a push's ladder (d) prompts.
    ///
    /// A prompt has a server twin: the refusal filed a `sync_conflicts` row for it, and the
    /// prompt is shown AS that row. The sheet then resolves it by naming a side, with the server's revalidation and
    /// compare-and-set behind it, not by writing the snapshot it showed unconditionally, and labels it by the row's
    /// real author. The server keeps one row per episode and its last writer owns it, so if another device has filed
    /// over the row since, the sheet shows that device's position, which is the side "local" names.
    ///
    /// A prompt keeps the row this device raised (`conflictRow`), resolved by position, only when no twin can be found: the
    /// server's best-effort upsert failed, the list could not be read (a 5xx, an unexpected status such as a 402 if the route
    /// is ever Pro-gated, a body that does not decode), or the client is not `YourPodsProClient`. `GET /sync-conflicts` is a
    /// Sync-tier route, so a Sync-tier account gets its twins too. A row the server does not hold, answered by side, would 404
    /// into a refresh that loses it, and the next push would prompt again.
    ///
    /// Prompts arise only under `.ask`, so the list is read only then.
    private func ladderPromptRows(
        _ prompts: [PlaybackSyncCoordinator.Prompt],
        item: QueueItem,
        client: any SyncClient
    ) async -> [SyncConflict] {
        var filed: [SyncConflict] = []
        if let proClient = client as? YourPodsProClient {
            do {
                try Task.checkCancellation()
                filed = ProSyncOrchestrator.mergedServerPositionConflicts(
                    local: [], server: try await proClient.getSyncConflicts().conflicts)
            } catch {
                logger.error("Ladder prompt: could not read the server's conflict rows — the prompt resolves by position: \(error.localizedDescription)")
            }
        }
        return prompts.compactMap { prompt -> SyncConflict? in
            // The server files the row under the URL this push sent and echoes it byte-for-byte.
            guard let twin = filed.first(where: { $0.audioUrl == prompt.episodeUrl }) else {
                logger.info("Ladder prompt: no server conflict row for \(item.title) — the prompt resolves by position")
                return conflictRow(for: prompt, item: item)
            }
            return SyncConflict(
                // The pushed item's id, as every other row for this episode carries: the sheet's answer seeks the loaded
                // episode by it (`resolveConflictIfPlaying`), and `deliverConflicts` merges by it.
                episodeGuid: item.id,
                // The server's RSS enrichment can come back empty; the item's own metadata stands in.
                episodeTitle: twin.episodeTitle ?? item.title,
                podcastTitle: twin.podcastTitle ?? item.podcastTitle,
                podcastUrl: twin.podcastUrl ?? item.podcastUrl,
                artworkUrl: twin.artworkUrl ?? item.artworkUrl,
                audioUrl: twin.audioUrl,
                localPosition: twin.localPosition,
                serverPosition: twin.serverPosition,
                serverTimestamp: twin.serverTimestamp,
                totalDuration: twin.totalDuration ?? item.durationSeconds,
                occurrenceCount: twin.occurrenceCount,
                serverCompleted: twin.serverCompleted,
                deviceId: twin.deviceId,
                isServerOriginated: true
            )
        }
    }

    /// Rows `reconcileNowPlaying` has already asked about this launch, by episode and row.
    /// Dismissing the sheet answers nothing, and the next refresh brings the same row back.
    @ObservationIgnored private var askedReconcileRows: Set<String> = []

    /// Puts a Case 3 disagreement in front of the user under `.ask`, once per server row.
    private func askAboutReconciledRow(
        _ state: ProPlaybackState,
        localPos: Int,
        item: QueueItem,
        strategy: SyncStrategy
    ) {
        let row = state.version.map(String.init) ?? state.clientUpdatedAt ?? state.updatedAt ?? ""
        guard askedReconcileRows.insert("\(item.id)|\(row)").inserted else {
            logger.debug("reconcileNowPlaying: already asked about this row — not asking again")
            return
        }
        logger.info("reconcileNowPlaying: asking — server \(state.positionSec, format: .fixed(precision: 0))s vs local \(localPos)s")
        let prompt = PlaybackSyncCoordinator.Prompt(
            episodeUrl: state.episodeUrl,
            localPosition: Double(localPos),
            serverPosition: state.positionSec
        )
        guard let row = conflictRow(for: prompt, item: item) else { return }
        deliverConflicts([row], strategy: strategy)
    }

    /// Unresolved URL rewrite conflicts from server's `update_urls` response.
    var pendingUrlRewrites: [URLRewriteConflict] = []

    /// oldUrls the user explicitly rejected ("Keep local") this session. The server
    /// keeps returning an unresolved rewrite on every sync until some device resolves
    /// it, so without this set the conflict sheet would re-pop forever after a reject.
    private(set) var rejectedUrlRewriteOldUrls: Set<String> = []

    /// Centralized URL-rewrite delivery — the rewrite analogue of `deliverConflicts`.
    /// Gated on `.ask` so it respects `syncConflictStrategy` (serverWins/deviceWins
    /// users opted out of prompts); dedupes by `oldUrl` so a still-unresolved rewrite
    /// returned on every sync is not appended twice (a duplicate `Identifiable` id
    /// breaks the SwiftUI conflict list); skips rewrites already rejected this session.
    func deliverUrlRewrites(_ rewrites: [URLRewriteConflict], strategy: SyncStrategy) {
        guard !rewrites.isEmpty else { return }
        guard strategy == .ask else { return }

        var merged = pendingUrlRewrites
        var seen = Set(merged.map(\.oldUrl))
        for rewrite in rewrites {
            guard !rejectedUrlRewriteOldUrls.contains(rewrite.oldUrl) else { continue }
            guard seen.insert(rewrite.oldUrl).inserted else { continue }
            merged.append(rewrite)
        }
        pendingUrlRewrites = merged
    }

    /// Record that the user rejected ("Keep local") a URL rewrite: drop it from the
    /// pending list and suppress it from re-surfacing on subsequent syncs.
    func recordRejectedUrlRewrite(oldUrl: String) {
        rejectedUrlRewriteOldUrls.insert(oldUrl)
        pendingUrlRewrites.removeAll { $0.oldUrl == oldUrl }
    }

    // Sync state
    private var lastSyncTime = Date.distantPast
    private var lastLocalSaveTime = Date.distantPast
    /// The least gap between two local progress writes: under the 5 s timer, so a tick that lands early still writes.
    private static let localProgressMinimumGap: TimeInterval = 4.5
    private var syncClient: (any SyncClient)?

    /// The **profile's** device id, as `setSyncClient(_:deviceId:)` supplies it. It is a
    /// gPodder API path parameter (`/subscriptions/{user}/{deviceid}.json`, device
    /// registration) and the Pro API's `deviceId` field — a per-*profile* value that
    /// several installs can share (`ServerProfile`'s default is a constant).
    ///
    /// It is NOT the stamp for `EpisodeAction.device`. That stamp is compared against
    /// `InstallIdentity.installId` by the same-device suppression in
    /// `EpisodeActionSyncService`/`SyncStore`, so stamping this value here made the
    /// comparison unsatisfiable and every echo of our own action looked like another
    /// device's. Pinned by `SameDeviceConflictSuppressionTests`.
    private(set) var deviceId = "swift-client"
    
    /// True while `syncQueueWithServer()` is running. Used to suppress
    /// `pushQueueToProServerDebounced()` and prevent racing pushes.
    private(set) var isSyncingQueue = false

    // ── YourPods Pro: Stats buffer & segment tracking ────────────────────
    /// Accumulates listening/skip events for async batch upload via Pro API.
    /// `PodcastManager.refreshAndSync` flushes this via `pushStatsEvents`.
    ///
    /// One buffer per profile, swapped by `setSyncClient` when the active profile or its account changes. The server
    /// dedupes listening events on `clientUuid` across every account, so an event uploaded under another account's token is
    /// that account's for good; and the token is the signed-in account's at send time, whichever client object sends. So a
    /// profile's events are never uploaded at a switch: they wait in that profile's buffer, in memory, until it is active
    /// again, and a late restore from an upload that was in flight lands in the buffer it was taken from.
    @ObservationIgnored private(set) var statsBuffer = StatsEventBuffer()
    /// The buffers of synced profiles that are not active, by `statsOwnerKey`.
    @ObservationIgnored private var parkedStatsBuffers: [String: StatsEventBuffer] = [:]
    /// The profile the buffered events were recorded under, as of the last `setSyncClient`. The account is part of it because
    /// a profile's username can change under the same profile id. `isVault` covers a Vault profile and a player with no
    /// profile and no client: what happens to on-device listening at a sign-in is not decided here, so its buffer carries
    /// over as it always has.
    @ObservationIgnored private var statsOwner: (profileID: String?, account: String?, isVault: Bool)?
    /// The task that moves the flush handler and the periodic flush to the buffer just swapped in. A test seam.
    @ObservationIgnored private(set) var statsBufferRewire: Task<Void, Never>?

    private static func statsOwnerKey(profileID: String?, account: String?) -> String {
        "\(profileID ?? "")\u{1F}\(account ?? "")"
    }

    /// Makes `statsBuffer` the active profile's. Called by `setSyncClient` before the client is replaced.
    private func rebindStatsBuffer(becomingVault: Bool) {
        let activeProfile = settingsManager?.activeProfileId
        let account = settingsManager?.activeTierAccount
        defer { statsOwner = (activeProfile, account, becomingVault) }
        guard let owner = statsOwner, owner.profileID != activeProfile || owner.account != account else { return }
        let incomingKey = Self.statsOwnerKey(profileID: activeProfile, account: account)
        guard !owner.isVault else {
            // The on-device buffer carries over; what waited for the profile that is back joins it.
            if let parked = parkedStatsBuffers.removeValue(forKey: incomingKey) {
                statsBufferRewire = Task { [statsBuffer] in await statsBuffer.restore(await parked.flush()) }
            }
            return
        }
        // Listening in progress closes into the buffer of the profile it was heard under.
        let segmentWasOpen = segmentStartPosition != nil
        closeAndRecordSegment()
        let outgoing = statsBuffer
        parkedStatsBuffers[Self.statsOwnerKey(profileID: owner.profileID, account: owner.account)] = outgoing
        let incoming = parkedStatsBuffers.removeValue(forKey: incomingKey) ?? StatsEventBuffer()
        statsBuffer = incoming
        if segmentWasOpen { beginSegment() }
        logger.info("Profile changed: the previous profile's buffered stats wait for it; uploads read the active profile's buffer")
        let playing = isPlaying
        statsBufferRewire = Task { [weak self] in
            await outgoing.stopPeriodicFlush()
            await self?.wireStatsFlushHandler(incoming)
            if playing { await incoming.startPeriodicFlush() }
        }
    }

    /// A stats buffer and the client that uploads it, resolved together from the active profile. An upload sends only
    /// while both are still the active ones (`uploadStats`), so no caller can pair one profile's buffer with another's
    /// client, or send after the profile changed.
    struct StatsUploadBinding {
        fileprivate let buffer: StatsEventBuffer
        fileprivate let client: YourPodsProClient
    }

    /// The active profile's buffer with `client`, or nil when `client` is not the active client or is not a YourPods one.
    /// A sync takes this as it starts.
    func statsUploadBinding(for client: any SyncClient) -> StatsUploadBinding? {
        guard let pro = client as? YourPodsProClient, pro === syncClient else { return nil }
        return StatsUploadBinding(buffer: statsBuffer, client: pro)
    }

    /// Uploads `binding`'s buffer through `binding`'s client, when they are still the active profile's. Otherwise nothing
    /// is sent and the buffer keeps its events for its owner: the request's token is the signed-in account's at send
    /// time, so a send after a switch would file one account's listening under another.
    @discardableResult
    func uploadStats(_ binding: StatsUploadBinding) async -> Bool {
        guard binding.buffer === statsBuffer, binding.client === syncClient else {
            logger.info("Stats upload skipped: the profile it was resolved for is no longer active; its events wait for it")
            return false
        }
        return await binding.buffer.upload(via: binding.client.pushStatsEvents)
    }

    /// Lets `buffer` ask for an upload when its 50-event limit or 30 s timer fires. Safe on every account type:
    /// `flushStatsIfAuthenticated()` guards on `syncClient as? YourPodsProClient`.
    private func wireStatsFlushHandler(_ buffer: StatsEventBuffer) async {
        await buffer.setFlushHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushStatsIfAuthenticated()
            }
        }
    }

    /// True while segment playback owns the player — a segment is loaded, or a segment
    /// session is open. Every writer in this type that would move an episode's resume
    /// state, completion, stats, queue or now-playing checks this or the item's own
    /// `isPlaylistSegment` first: playing a bounded moment must not look like listening to
    /// the episode.
    var isPlaylistPlaybackActive: Bool {
        audioManager.isInSegmentSession || audioManager.currentItem?.isPlaylistSegment == true
    }

    /// Tracks the current continuous listening segment.
    /// Opened on play/seek, closed on pause/skip/episode-end.
    private var segmentStartPosition: Double?
    private var segmentStartWallTime: Date?

    /// The clock listening segments read for wall time. Injectable so a test can move
    /// time without sleeping: a listen event under half a second of wall time is dropped.
    @ObservationIgnored var segmentClock: () -> Date = { Date() }
    /// The clock `updateLocalProgress`'s write throttle reads; tests step it.
    @ObservationIgnored var progressClock: () -> Date = { Date() }

    /// The episode whose audio effects the engine holds: set where they are applied (a preparation, or a load's resolve).
    /// A load of that same episode (stream recovery, a media-services reset, a cold resume) keeps them, so a Now Playing
    /// toggle or a preparation's override survives it; a load of any other episode resolves its own.
    @ObservationIgnored private var effectsAppliedFor: String?
    
    init(audioManager: AudioManager, migrationDefaults: UserDefaults = .standard,
         allowsLaunchMigrations: Bool = true) {
        self.audioManager = audioManager
        
        // Publish once restoration succeeds, including after a transient read failure.
        audioManager.whenQueueReady { [weak self] in self?.pushWidgetUpdate() }
        
        // 26.9's playlist player queued unsent positions here, with the account username in
        // each entry. Nothing reads it after 26.10, so it is erased rather than left behind.
        if allowsLaunchMigrations {
            migrationDefaults.removeObject(forKey: "pendingPlaylistPositions")
        }

        // Capture the episode being left, at the position it was actually left at,
        // before `currentItem` is replaced and that position is gone.
        audioManager.onItemWillChange = { [weak self] outgoing in
            self?.trackPreviousItem(outgoing)
        }

        // Play-then-sync: when a new episode starts, fire background sync
        audioManager.onItemChanged = { [weak self] item in
            guard let self, let item else { return }
            self.closeAndRecordSegment()
            self.handleItemChanged(item)
            self.beginSegment()
        }
        
        audioManager.onEpisodeCompleted = { [weak self] item in
            self?.closeAndRecordSegment()
            self?.handleEpisodeCompleted(item)
        }

        // Archive on Complete: only an episode that ran out, or whose outro Skip Outro skipped. Raised right after
        // `onEpisodeCompleted`, so the completion has already been marked and pushed when the hide lands.
        audioManager.onEpisodeFinishedNaturally = { [weak self] item in
            self?.podcastManager?.archiveOnCompletionIfEnabled(podcastUrl: item.podcastUrl, episodeGuid: item.id, audioUrl: item.audioUrl)
        }

        // A clip pausing itself at `tEnd` is a pause like any other to the rest of the
        // app — never a completion (that is `onEpisodeCompleted`, which it does not fire).
        audioManager.onClipEnded = { [weak self] _ in
            self?.closeAndRecordSegment()
            self?.recordPause()
        }

        // A pause the engine made by itself and that sticks (an interruption that ended paused, a route that disappeared,
        // stream recovery giving up, Next with nothing below pausing an unfinished episode in place) is a pause like any
        // other: the final position goes to the server now, not at the next tick or flush, which a suspended app never
        // reaches, and Next with nothing below keeps the pause hold rather than clearing now-playing.
        // Splitting the listening segment at an interruption's start and reopening it when it resumes by itself is not decided
        // yet, so those two events book nothing yet.
        audioManager.onEngineTransportEvent = { [weak self] event in
            switch event {
            case .interruptionBegan, .interruptionResumed:
                break
            case .interruptionEndedPaused, .routeLost, .recoveryExhausted, .nextFoundNothingBelow:
                self?.closeAndRecordSegment()
                self?.recordPause()
            }
        }

        // Next left an episode at the top of Up Next. The membership push already carries the new order; the server is
        // also asked to re-add it, read first, exactly as a parked return is.
        audioManager.onEpisodeLeftByNext = { [weak self] left in
            self?.requeueUnlessFinished(left)
        }

        // Lock-screen / headphone / car skip and scrub: through this type's `seek`, which closes the
        // listening segment before the jump and opens the next after it, so the distance jumped is not
        // counted as listened content. `seek` and `seekRelative` call the engine directly and never come
        // back through this hook.
        audioManager.onRemoteSeek = { [weak self] request in
            switch request {
            case .to(let seconds): self?.seek(to: seconds)
            case .relative(let delta): self?.seekRelative(seconds: delta)
            }
        }

        // Lock-screen / AirPods / car play and pause: through this type's `play()` / `pause()`, which open and
        // close the listening segment and record the pause (position push, stats flush, now-playing, widget).
        // Straight to the engine, a pause from the lock screen left the segment open and the time spent paused
        // was reported as listening. Those two call `audioManager.play()` / `pause()` directly and never come
        // back through this hook.
        audioManager.onRemoteTransport = { [weak self] request in
            switch request {
            case .play: self?.play()
            case .pause: self?.pause()
            }
        }

        // Segment playback reports a part's end, next / previous, pause / resume, a failed part and the session
        // ending here, and the Ultra run player answers all of them. Delivered inline, on the engine's own
        // stack, never hopped to a later turn: the run reads the echo of its own pause while `pauseSegment()` is still
        // running, and a Pause during the jump must hold the run before a Play can follow it. The events are logged for
        // diagnosis.
        audioManager.onSegmentEvent = { [weak self] event in
            self?.logger.debug("⟦segment⟧ event \(String(describing: event), privacy: .public)")
            self?.ultraRun?.handle(event)
        }

        // A Play that reaches the engine without passing through `play()` below still meets the run first.
        audioManager.segmentPlayInterceptor = { [weak self] in self?.ultraRun?.interceptPlay() ?? false }

        // During a topic's jump the engine is paused on purpose and its own intent to play is off; the run's is the only one.
        // An interruption or an unplugged route there must hold the run, so the engine asks the run too.
        audioManager.segmentDriverIntendsPlayback = { [weak self] in self?.ultraRun?.isJumping == true }

        // Wire playback error telemetry to the Pro server
        audioManager.onPlaybackError = { [weak self] epUrl, epGuid, podUrl, errorDesc, attempt in
            guard let self, let proClient = self.syncClient as? YourPodsProClient else { return }
            Task {
                await proClient.reportPlaybackError(
                    episodeUrl: epUrl,
                    episodeGuid: epGuid,
                    podcastUrl: podUrl,
                    errorDescription: errorDesc,
                    recoveryAttempt: attempt,
                    deviceId: self.deviceId
                )
            }
        }
        
        // Wire settings resolver so AudioManager can re-resolve per-podcast
        // settings at play time (skip intro/outro, speed, skip forward/backward).
        // This ensures stale QueueItem values from enqueue time are replaced
        // with live settings, fixing the bug where setting changes after
        // enqueueing (or from sync) were ignored.
        // Global-only, so it is not part of the per-item resolver above. There is
        // deliberately no per-podcast tier: Skip Outro already is that control, and a second
        // per-show way to say the same thing is two things to keep in agreement.
        audioManager.completionRemainingProvider = { [weak self] in
            self?.settingsManager?.completionRemainingSeconds
                ?? EpisodeCompletionRule.defaultCompletionRemainingSeconds
        }
        audioManager.settingsResolver = { [weak self] item in
            guard let self else { return (skipIntro: 0, skipOutro: 0, speed: 1.0, skipForward: 30, skipBackward: 15) }
            let podcast = self.podcastManager?.subscriptions.first { $0.url == item.podcastUrl }
            let podSettings = podcast?.effectiveSettings
            // Audio effects follow the episode being loaded: auto-advance, an Up Next or CarPlay tap, a restored Play and
            // the adopts prepare nothing, and kept the previous show's effects. Only a change of episode
            // resolves them: a reload of the episode whose effects the engine holds (recovery, a media-services reset, a
            // cold resume, or the load a preparation made them for) keeps them. Once per load, never per tick.
            if self.effectsAppliedFor != item.id {
                self.audioManager.applyAudioEffects(AudioEffectSelection.resolve(
                    podcast: podSettings ?? PodcastSettings(),
                    global: self.settingsManager?.globalAudioEffects ?? AudioEffectSelection()))
                self.effectsAppliedFor = item.id
            }
            let skip = SkipIntervals.resolve(show: podSettings, globalForward: self.settingsManager?.skipForwardSeconds,
                                             globalBackward: self.settingsManager?.skipBackwardSeconds)
            return (
                skipIntro: podSettings?.skipIntroSeconds ?? self.settingsManager?.skipIntroSeconds ?? 0,
                skipOutro: SkipOutro.resolve(show: podSettings, global: self.settingsManager?.skipOutroSeconds),
                // Per-podcast override, then the user's default speed. The
                // global is a DEFAULT, never a write target — the player's speed
                // grid writes the podcast. Deleting this
                // middle term once is what reset every show with no override to
                // 1.0×; deleting the grid's WRITE is what actually fixed "one
                // show's speed became every show's speed". Only the write was the bug.
                speed: Float(podSettings?.playbackSpeed ?? self.settingsManager?.playbackSpeed ?? 1.0),
                // The show's own distance per direction, else the global. One rule with the mid-episode
                // tracking (`startTrackingSkipIntervals`), so play time and later changes can never disagree.
                skipForward: skip.forward,
                skipBackward: skip.backward
            )
        }
        startTrackingSkipIntervals()

        // Wire auto-flush handler so the buffer can trigger uploads
        // when the 50-event limit or 30s periodic timer fires.
        Task { [weak self, statsBuffer] in
            await self?.wireStatsFlushHandler(statsBuffer)
        }
    }
    
    /// In-flight login/playback sync task. Tracked so lifecycle handlers can
    /// cancel it — setSyncClient fires on EVERY cold launch (including
    /// BGAppRefreshTask background launches), and an untracked task here
    /// survives BGTask expiration and keeps writing after the background
    /// window closes (0xDEAD10CC exposure).
    private(set) var playbackSyncTask: Task<Void, Never>?

    /// Launch pulls started and not yet finished. A counter, not a flag: `setSyncClient`
    /// cancel-and-replaces the task, and the replaced one is still unwinding.
    private var launchPullsInFlight = 0

    /// Whether a launch pull (`setSyncClient`'s `playbackSyncTask`) is still running.
    var isLaunchPullInFlight: Bool { launchPullsInFlight > 0 }

    /// iPhone and iPad warm open inside the full-sync debounce: one incremental
    /// played-state pull — the launch and episode-change pull, with its Up Next prune and
    /// Pro's staged apply. No feed refresh, no now-playing restore, no debounce stamp, and
    /// no Server Wins catch-up (a warm open is often an unlock mid-episode); the cursor is
    /// left for the next full sync. See `SyncLifecyclePolicy.shouldPerformPlayedStatePull`.
    /// The warm open's now-playing reconcile runs after it, on its own interval
    /// (`reconcileNowPlayingOnWarmOpen`).
    func refreshPlayedStateFromServer() async {
        logger.info("Warm open: pulling played state")
        await syncPlaybackState(catchesUpToServerPosition: false)
    }

    /// Cancel the in-flight login/playback sync, if any.
    /// Called from the scenePhase .background handler alongside
    /// PodcastManager.cancelActiveSync().
    func cancelInFlightPlaybackSync() {
        playbackSyncTask?.cancel()
    }

    /// Called at the end of `setSyncClient(_:deviceId:)`, once per call, after the client is installed and the launch pull is
    /// scheduled. `PodcastManager.setSyncClient` forwards every call here (sign-in, profile switch, sign-out), so this is the
    /// one place an account change is visible. A Sync Unlock pause also fires it after unwiring the client.
    /// `YourPodsApp` wires it to `UltraStore.accountDidChange(to:)`.
    @ObservationIgnored var onSyncClientChanged: (@MainActor () -> Void)?
    /// The Ultra done marks waiting to be posted. `YourPodsApp` builds it beside the Ultra store; the Pro
    /// orchestrator replays it at sync, and no other profile's sync touches it.
    @ObservationIgnored var ultraPlayedOutbox: UltraPlayedOutbox?
    /// The Ultra votes waiting to be sent. `YourPodsApp` builds it beside the Ultra store; the Pro
    /// orchestrator drains it at sync, beside the done marks, and no other profile's sync touches it.
    @ObservationIgnored var ultraVoteOutbox: UltraVoteOutbox?
    /// The one routine that clears everything Ultra keeps on this device for an account, and retires the Ultra-only account when its
    /// profile is deleted. `YourPodsApp` builds it after the store, the outboxes and the run player exist and
    /// assigns it once; the profile list reaches it here, as it reaches the saved-list engine. Nil where no Ultra exists (tests, the watch).
    @ObservationIgnored var ultraDeviceState: UltraDeviceState?
    /// Deletes the Ultra account's history and acts on the session's `ultraPurgedAt`. `YourPodsApp` assigns it
    /// once, beside `ultraDeviceState`; Settings reaches it here. Nil where no Ultra exists (tests, the watch).
    @ObservationIgnored var ultraHistoryPurger: UltraHistoryPurger?
    /// The one coordinator that sets and clears the Ultra-only mode: "Keep my sync", "Move my library", "Use YourPods for
    /// Ultra only" and "Sign in again". Built by `YourPodsApp.init` only in a process that attaches a sync profile; views read it here.
    @ObservationIgnored var ultraMode: UltraModeCoordinator?
    /// The saved lists' ("Playlists") sync engine. `YourPodsApp` builds it beside the Ultra outboxes and
    /// hangs it here (`SavedListSyncEngine.attach(to:)`); the Pro orchestrator runs its pass before the queue push, and the views
    /// reach it here. Nil where no lists exist (tests, an app with no Application Support directory).
    @ObservationIgnored var savedListEngine: SavedListSyncEngine?
    /// Called by `syncQueueWithServer()` with every row the server dropped `clip_not_found` that names its clip:
    /// a saved list holding that clip is read again. `SavedListSyncEngine.attach(to:)` wires it.
    @ObservationIgnored var onClipRowsDropped: (([(episodeUrl: String, clipId: String)]) -> Void)?
    /// The Ultra run player: plays a moment or a topic as a run of parts on the segment seam. `YourPodsApp` builds it
    /// and assigns it once; nil where no Ultra exists (tests, the watch). Not observed: it is set before any view reads it, and the
    /// player itself is `@Observable`, so a view reading `displaysPlaying` tracks `isJumping`.
    @ObservationIgnored var ultraRun: UltraRunPlayer?
    /// What the play button shows: playing, or jumping between two parts of a topic (the engine is paused for the jump, and the
    /// button reads Pause).
    var displaysPlaying: Bool { isPlaying || ultraRun?.isJumping == true }
    /// Whether a play control shows its spinner and says "Loading". The jump's own paused load sets the engine's buffering flag, but the
    /// button reads Pause for the jump, so the spinner waits until the part plays. With no run this is `isBuffering`, as
    /// before. The full player and the mini player read it beside `displaysPlaying`.
    var showsPlayLoading: Bool { UltraResultsLayout.showsLoading(isBuffering: isBuffering, isJumping: ultraRun?.isJumping == true) }
    /// Unwires the client for a PAUSED account (the Sync Unlock gate) without forgetting the account.
    ///
    /// `setSyncClient(nil)` is the sign-out path: it deletes the Pro queue-sync baseline and the stored tier
    /// verdict. A pause is not a sign-out. Keeping the baseline is what lets the first sync after the resume prune
    /// the episodes other devices finished or removed meanwhile; without it the resume merges the stale local
    /// Up Next back in and pushes it, and those episodes reappear on every device. In-flight pulls are cancelled,
    /// since they belong to the client being unwired.
    func suspendSyncClient(deviceId: String) {
        rebindPlaybackBaselinesIfProfileChanged()
        // A suspended profile is still the owner of what is heard under it: without this, a profile refused at launch
        // left no owner, and its listening rode into the next profile's buffer.
        rebindStatsBuffer(becomingVault: settingsManager?.isVaultMode == true || settingsManager?.activeProfileId == nil)
        syncClient = nil
        self.deviceId = deviceId
        playbackSyncTask?.cancel()
        onSyncClientChanged?()
    }

    func setSyncClient(_ client: (any SyncClient)?, deviceId: String) {
        rebindPlaybackBaselinesIfProfileChanged()
        rebindStatsBuffer(becomingVault: settingsManager?.isVaultMode == true
                          || (settingsManager?.activeProfileId == nil && client == nil))
        // A playlist add waiting out a Retry-After wakes now, and the account check that follows drops the old account's
        // adds. Only for a different client: every production caller builds a new client on an account change, and the same
        // instance set again (a re-wire of the same account) leaves the wait alone, so the add never goes out early.
        if client !== syncClient { playlistLaneWait?.cancel() }
        self.syncClient = client
        self.deviceId = deviceId
        // What one account's server held says nothing about the next one's.
        lastConfirmedQueueSignature = nil
        sharedOrderBaseline = nil
        versionClipProof = .unproven

        // Clear queue sync state on logout so a re-login
        // correctly detects "first sync" on this profile
        if client == nil {
            UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
            UserDefaults.standard.removeObject(forKey: Self.proQueueSyncServerGuidsKey)
            settingsManager?.forgetProVerdict()
            clearQueueRemovalHoldout()
        }

        // Initial sync on login — cancel-and-replace so a profile switch
        // doesn't leave the previous profile's sync racing the new one.
        playbackSyncTask?.cancel()
        launchPullsInFlight += 1
        playbackSyncTask = Task {
            defer { launchPullsInFlight -= 1 }
            await syncPlaybackState()
            guard !Task.isCancelled else { return }
            // The stops this device still owes go out before the now-playing read below, so the row it reads, and any adopt
            // that follows, already has them: the outbox drains before the cold-start claim.
            await drainStopOutbox()
            guard !Task.isCancelled else { return }
            // If no episode is loaded, try to restore the now-playing episode from another device
            await restoreNowPlayingFromProServer()
        }
        onSyncClientChanged?()
    }
    
    // MARK: - Up Next removal hold-out

    /// The hold-out loaded for one profile. Never read outside `loadedQueueRemovalHoldout()`.
    @ObservationIgnored private var queueRemovalHoldoutCache: (owner: String, holdout: QueueRemovalHoldout)?

    /// The rows the active profile's listener removed and whose removal no confirmed push has carried yet
    /// (`QueueRemovalHoldout`), for a queue pull to hide. Read on pulls only, never from a hot path (the periodic time
    /// observer, Now Playing updates, the `onQueueChanged` debounce).
    var queueRemovalHoldout: QueueRemovalHoldout { loadedQueueRemovalHoldout().holdout }

    /// The cache for the active profile. A profile switch need not pass through `setSyncClient(nil)` (it can call
    /// `setSyncClient(newClient, …)` directly), so a copy loaded once would apply profile A's holds to profile B's pulls and save
    /// them under B: whenever the active profile differs from the one the copy was loaded for, it is reloaded from that
    /// profile's own key, aged out first.
    private func loadedQueueRemovalHoldout() -> (owner: String, holdout: QueueRemovalHoldout) {
        let owner = settingsManager?.activeProfileId ?? ""
        // Owner "" holds nothing (`holdOutRemoval`), so it reads nothing: a run of an earlier build can have left its key, and
        // it would otherwise filter a no-profile player's pulls for up to `maxAge`.
        guard !owner.isEmpty else { return (owner, QueueRemovalHoldout()) }
        if let cached = queueRemovalHoldoutCache, cached.owner == owner { return cached }
        var holdout = QueueRemovalHoldout.load(owner: owner, from: .standard)
        if holdout.dropExpired(now: Date()) > 0 {
            holdout.save(owner: owner, to: .standard)
        }
        queueRemovalHoldoutCache = (owner, holdout)
        queueRemovalHoldoutGeneration &+= 1
        return (owner, holdout)
    }

    /// Which hold-out the cache holds: bumped whenever the cache is replaced (reloaded for another owner, or cleared). A hold-out
    /// reloaded or cleared starts its sequence over, so a push built against the old one must not retire the new one's holds
    /// (`QueueRemovalStamp`).
    @ObservationIgnored private var queueRemovalHoldoutGeneration: UInt64 = 0

    /// Holds each removed row out of incoming pulls, on every profile type: a paused Sync Unlock profile resumes with a full
    /// sync. Saved under the profile the copy was loaded for. Called from the listener's removals only, never from a sync-driven
    /// drop (`pruneFinishedFromUpNext`, `dropClipRowsLocally`, an adopted queue).
    private func holdOutRemoval(_ items: [QueueItem]) {
        guard !items.isEmpty else { return }
        // No active profile means no sync: Pro queue sync needs a `.yourpodsPro` profile id, so nothing would ever read owner "".
        guard !(settingsManager?.activeProfileId ?? "").isEmpty else {
            logger.info("⟦HOLDOUT⟧ no active profile: held nothing")
            return
        }
        var current = loadedQueueRemovalHoldout()
        let now = Date()
        for item in items { current.holdout.hold(item, at: now) }
        current.holdout.save(owner: current.owner, to: .standard)
        queueRemovalHoldoutCache = current
        logger.info("⟦HOLDOUT⟧ held \(items.count) removed row(s)")
    }

    /// Forgets the active profile's hold-out: its key, and the copy in memory. The owner is resolved the way every other access
    /// resolves it, not taken from the copy: after a direct profile switch the copy still names the previous profile until
    /// something reads the new one, and that profile's key is not the one being forgotten.
    private func clearQueueRemovalHoldout() {
        QueueRemovalHoldout.clear(owner: settingsManager?.activeProfileId ?? "", from: .standard)
        queueRemovalHoldoutCache = nil
        queueRemovalHoldoutGeneration &+= 1
    }

    /// Drops the active profile's holds older than `QueueRemovalHoldout.maxAge` (the copy in memory outlives a load), and saves
    /// the result. A sync calls it first, so a removal whose confirming push never landed cannot hide a row indefinitely.
    func dropExpiredQueueRemovals(now: Date = Date()) {
        var current = loadedQueueRemovalHoldout()
        let dropped = current.holdout.dropExpired(now: now)
        guard dropped > 0 else { return }
        current.holdout.save(owner: current.owner, to: .standard)
        queueRemovalHoldoutCache = current
        logger.info("⟦HOLDOUT⟧ dropped \(dropped) removed row(s) older than \(Int(QueueRemovalHoldout.maxAge / 3600)) h")
    }

    /// What a push is built against: the hold-out it read (its profile, and which copy of it: see
    /// `queueRemovalHoldoutGeneration`), and the sequence of that hold-out's newest hold. A sequence means something only
    /// within one hold-out, and a payload also carries rows a later hold-out names, so a confirmation retires only against
    /// the hold-out it was built from.
    private struct QueueRemovalStamp {
        let owner: String
        let generation: UInt64
        let sequence: UInt64
    }

    /// Reads the stamp for a payload about to be built. Call it immediately before `pushItems`, with no `await` between: the
    /// payload carries the removals held at this sequence or before, and none made after.
    private func queueRemovalStamp() -> QueueRemovalStamp {
        // Load first: a reload bumps the generation, and the stamp must carry the one the loaded copy belongs to.
        let current = loadedQueueRemovalHoldout()
        return QueueRemovalStamp(owner: current.owner, generation: queueRemovalHoldoutGeneration,
                                 sequence: current.holdout.lastSequence)
    }

    /// Retires the holds a confirmed push settled (`QueueRemovalHoldout.retire`), and saves. `payload` is what the push sent (or
    /// what a pull moments ago showed the server holds), `declared` that site's clip declaration.
    private func retireQueueRemovals(afterConfirmedPush payload: [QueueSyncItem], builtAt stamp: QueueRemovalStamp, declared: Bool) {
        guard !Task.isCancelled else {
            logger.info("⟦HOLDOUT⟧ the sync was cancelled: retired nothing")
            return
        }
        // Load first, for the same reason as the stamp: a reload here is itself a change of hold-out.
        var current = loadedQueueRemovalHoldout()
        guard current.owner == stamp.owner, queueRemovalHoldoutGeneration == stamp.generation else {
            logger.info("⟦HOLDOUT⟧ the hold-out changed while the push was in flight: retired nothing")
            return
        }
        guard !current.holdout.isEmpty else { return }
        let retired = current.holdout.retire(afterConfirmedPush: payload, builtAt: stamp.sequence, declared: declared)
        guard retired > 0 else { return }
        current.holdout.save(owner: current.owner, to: .standard)
        queueRemovalHoldoutCache = current
        logger.info("⟦HOLDOUT⟧ retired \(retired) removed row(s) after a confirmed push; \(current.holdout.entries.count) still held")
    }

    // MARK: - Playback Controls (forwarded to AudioManager)
    
    func play() {
        if ultraRun?.interceptPlay() == true {
            // The run took the press, so the engine never hears it: record the command here (the engine's own `play()` does
            // it for every press that reaches it).
            audioManager.recordMacPlaybackCommand()
            pushWidgetUpdate()
            return
        }
        audioManager.play()
        beginSegment()
        Task { await statsBuffer.startPeriodicFlush() }
        pushWidgetUpdate()
    }
    func pause() {
        closeAndRecordSegment()
        audioManager.pause()
        recordPause()
    }

    /// A pause from a surface that may fire with nothing playing: the sleep timer keeps running after a manual pause, and a
    /// Watch pause can reach a paused phone. Pauses through `pause()` only when the loaded episode is playing, loading or
    /// meant to play, or an Ultra run is in its jump; otherwise it does nothing, so a paused episode is not claimed again.
    /// Returns whether it paused.
    /// Whether the loaded episode is playing, loading or meant to play, or an Ultra run is in its jump (engine paused, the
    /// run still playing). `pauseIfMeantToPlay` and the sleep timer's deadline read the same predicate.
    var isMeantToPlay: Bool { loadedItemBusyReason != nil || ultraRun?.isJumping == true }

    @discardableResult func pauseIfMeantToPlay(source: String) -> Bool {
        guard isMeantToPlay else {
            logger.info("⟦pause⟧ \(source, privacy: .public): nothing is playing — ignored")
            return false
        }
        pause()
        return true
    }

    /// Everything a pause owes the rest of the app once the engine has stopped: the
    /// position push, the now-playing heartbeat, stats and the widget. Shared by
    /// `pause()` and a clip's automatic pause at `tEnd`, which starts in `AudioManager`
    /// and would otherwise leave the server holding the position from the last tick.
    private func recordPause() {
        guard !isPlaylistPlaybackActive else {
            pushWidgetUpdate()
            return
        }
        forceSyncProgress()
        // gPodder has no now-playing channel: send the paused position now rather than at
        // the next sync.
        if syncClient is GPodderClient, let podcastManager {
            Task { await podcastManager.flushPendingEpisodeActions() }
        }
        Task { await statsBuffer.stopPeriodicFlush() }
        // Tell the Pro server we're still on this episode (paused), if this launch observed it. A pause on a restored item
        // nothing has played observes nothing (`AudioManager.pause()`), so it claims nothing: an unstamped claim lands verbatim
        // and takes now-playing from the episode another device is playing.
        syncObservedNowPlayingToProServer()
        flushStatsIfAuthenticated()
        pushWidgetUpdate()
    }

    /// Play a whole episode from a queue row or preview. Its exact source can
    /// exist outside the library.
    ///
    /// A listener's play of an episode this library holds as completed at the tap (looked up by its exact feed and
    /// GUID) is a relisten: it is un-played through the full `markEpisodeAsUnplayed`, as
    /// `prepareExplicitPlayback`'s relisten path does, and starts at 0. An Up Next row can outlive its episode's completion
    /// (Mark Played leaves the row in place), still holding the position it was queued with.
    ///
    /// - Parameter explicitPosition: a timestamp the listener chose ("Play from 12:34"). It is kept even for a
    ///   relisten. `nil` resumes from the item's saved position, or starts a relisten at 0. A row's own saved position
    ///   is a resume, never an explicit position.
    @discardableResult
    func playExplicitQueueItem(_ item: QueueItem, explicitPosition: TimeInterval? = nil,
                               preserveCurrent: Bool = true,
                               requiringCurrentRequest: @escaping @MainActor () -> Bool = { true }) -> Task<Bool, Never>? {
        guard !item.isClipRow, !item.isPlaylistSegment, requiringCurrentRequest() else { return nil }
        let feedback = beginListenerAction()
        let manager = podcastManager
        let lease = manager?.captureDiscoveryLease()
        guard manager == nil || lease != nil else {
            reportListenerActionFailure(feedback)
            return nil
        }
        // Played state at the tap, as `prepareExplicitPlayback` captures it before its await: a completion that lands while this tap waits
        // (another device's finish, pulled) is not a relisten the listener chose. Exact feed + GUID: the same GUID
        // completed in another followed feed is not this episode.
        let wasPlayedAtTap = !item.podcastUrl.isEmpty
            && manager?.subscribedEpisode(feedURL: item.podcastUrl, guid: item.id)?.isPlayed == true
        let beforeSelection = audioManager.committedSelectionRevision
        let selection = audioManager.reserveListenerEpisodeSelection()
        @MainActor func ownsSelection() -> Bool {
            guard !Task.isCancelled, requiringCurrentRequest(),
                  audioManager.ownsListenerEpisodeSelection(selection) else { return false }
            guard let manager else { return true }
            return self.podcastManager === manager && manager.captureDiscoveryLease() == lease
        }
        let task = Task {
            defer { audioManager.releaseListenerEpisodeSelection(selection) }
            guard ownsSelection() else { return false }
            if let manager, let lease {
                let target = EpisodeDiscoveryTarget(episodeID: nil, feedURL: item.podcastUrl,
                    episodeGUID: item.id, audioURL: item.audioUrl)
                let accepted = await manager.suppressDiscoveryForListener([target], lease: lease)
                guard ownsSelection() else { return false }
                guard accepted else {
                    reportListenerActionFailure(feedback)
                    return false
                }
            }
            // After the fence and the discovery acceptance, so a superseded tap un-plays nothing.
            var playing = item
            if wasPlayedAtTap, let manager {
                // As in `prepareExplicitPlayback`: interacted first, so the un-played episode does not re-enter Recently Updated.
                manager.markEpisodeAsInteracted(item.podcastUrl, item.id)
                manager.markEpisodeAsUnplayed(podcastUrl: item.podcastUrl, episodeGuid: item.id)
                playing.isPlayed = false
                playing.positionSeconds = 0
            }
            audioManager.dropClip(reason: "the listener started the episode")
            await audioManager.playEpisode(playing, initialPosition: explicitPosition, preserveCurrent: preserveCurrent,
                listenerSelectionOwner: selection)
            return !Task.isCancelled && audioManager.ownsListenerEpisodeSelection(selection)
                && audioManager.committedSelectionRevision != beforeSelection
                && audioManager.intendsPlayback && !audioManager.isInEpisodeTransition
                && audioManager.currentItem?.matchesExactSource(item) == true
                && audioManager.errorMessage == nil
        }
        audioManager.installListenerEpisodeSelection(task, generation: selection)
        return task
    }

    // MARK: - Clips

    /// Play `range` of a library episode — a clip share opened from a deep link.
    ///
    /// Prepared exactly like `playEpisode(_:position:)` (per-podcast settings, local
    /// download, effects) but deliberately NOT a relisten: a played episode is not
    /// un-played by hearing a clip of it, just as reaching the clip's end does not mark
    /// it played.
    func playClip(_ episode: Episode, range: PlaybackClipRange, settingsOverride: PodcastSettings? = nil) {
        guard let item = preparedQueueItem(for: episode, settingsOverride: settingsOverride) else {
            logger.info("playClip: '\(episode.title)' has no audio URL — nothing to play")
            return
        }
        podcastManager?.markEpisodeAsInteracted(item.podcastUrl, item.id)
        Task {
            await audioManager.playEpisode(item, initialPosition: TimeInterval(range.startSec),
                                           preserveCurrent: true, clip: range)
        }
    }

    /// Stream a favorite whose `Episode` row is gone, from what the star remembers.
    ///
    /// Same route as any other user-initiated play: per-podcast settings resolved (global
    /// defaults when the show is no longer followed), a download used if one survives,
    /// otherwise streamed by `AudioManager.playEpisode` — never downloaded first.
    func playStoredFavorite(_ entry: FavoritesList.StoredEntry) {
        guard var item = entry.snapshot?.queueItem(id: entry.id) else {
            logger.info("playStoredFavorite: \(entry.id) remembers no audio URL — nothing to play")
            return
        }
        let podcast = podcastManager?.subscriptions.first { $0.url == item.podcastUrl }
        item = applyEffectiveSettings(item, podcast: podcast)
        item.localFileUrl = downloadManager?.localUrl(for: entry.id)
        playExplicitQueueItem(item)
    }

    /// A whole-episode item built outside the library, resolved the way a drop of the same item is.
    func preparedExternalItem(_ item: QueueItem) -> QueueItem {
        let podcast = podcastManager?.subscriptions.first {
            $0.modelContext != nil && !$0.isDeleted && $0.url == item.podcastUrl
        }
        var prepared = applyEffectiveSettings(item, podcast: podcast)
        prepared.localFileUrl = downloadManager?.localUrl(for: item.id)
        return prepared
    }

    /// Add a whole-episode item built outside the library (a search preview, a shared link) to Up Next, as a drop of
    /// the same `.preview` item is: prepared like it, and with the same relisten bookkeeping, so a Pro server holding the
    /// episode as finished does not hide it from Up Next again. Play Next on an episode already in Up Next moves it to the
    /// top, as `addToQueue(_:playNext:)` does.
    ///
    /// - Parameter playlistLane: a playlist run's add: its `/queue/add` goes through the paced playlist lane
    ///   (`enqueuePlaylistAdd`) instead of going out at once.
    /// - Returns: true when Up Next changed (added, or moved by Play Next); false when the episode is playing now or
    ///   was already queued. While the queue is still restoring the call is replayed afterwards and returns true.
    @discardableResult
    func enqueueExternalItem(_ item: QueueItem, playNext: Bool, playlistLane: Bool = false) -> Bool {
        if audioManager.deferQueueOperation({ [weak self] _ in
            self?.enqueueExternalItem(item, playNext: playNext, playlistLane: playlistLane)
        }) {
            return audioManager.queueRestorationState == .loading
        }
        guard let placed = placeExternalItem(item, playNext: playNext) else { return false }
        guard case .added(let prepared) = placed else { return true }
        if let followed = podcastManager?.subscribedEpisode(feedURL: prepared.podcastUrl, guid: prepared.id), followed.isPlayed {
            // A followed episode finished here: the same relisten a library add makes (un-played locally, so the next
            // pulled window's prune does not take it back out, and the finish is known to the server).
            recordEpisodeEnqueued(prepared, wasPlayed: true, playNext: playNext, playlistLane: playlistLane)
        } else {
            // No played row here: gPodder infers a finish from its action history, and Pro's server owns it.
            podcastManager?.recordQueueRelistenIfPlayed(prepared)
            sendQueueRelisten(prepared, playNext: playNext, completionIsKnown: false, playlistLane: playlistLane)
        }
        return true
    }

    /// What `placeExternalItem` did to Up Next.
    private enum ExternalPlacement {
        /// A new row, as prepared.
        case added(QueueItem)
        /// Play Next moved the queued twin to the top.
        case moved
    }

    /// The Up Next half of `enqueueExternalItem` and its Skip sibling: the item prepared as a drop of it is, then added (at the
    /// end, or on top with `playNext`), or its queued twin moved to the top by Play Next. Nil when nothing changed: the episode
    /// is playing now, or is queued and this is not Play Next.
    private func placeExternalItem(_ item: QueueItem, playNext: Bool) -> ExternalPlacement? {
        let prepared = preparedExternalItem(item)
        guard prepared.id != audioManager.currentItem?.id else { return nil }
        if let queued = audioManager.queue.first(where: { !$0.isClipRow && $0.id == prepared.id }) {
            guard playNext else { return nil }
            // insertNext drops ids already queued; an explicit Play Next moves the queued twin, which keeps its position.
            audioManager.moveToTop(queued)
            return .moved
        }
        if playNext { audioManager.insertNext([prepared]) } else { audioManager.appendToQueue([prepared]) }
        return .added(prepared)
    }

    /// `enqueueExternalItem`'s Up Next change and nothing else, for a playlist run under Skip (`playlistSkipFinished`):
    /// no relisten bookkeeping and no server write. A row the server holds finished is dropped as `completed` by the next
    /// canonical queue push, and the full queue sync after it takes it out of Up Next here: the accepted cost.
    ///
    /// - Returns: as `enqueueExternalItem`: true when Up Next changed (added, or moved by Play Next).
    @discardableResult
    func enqueueExternalItemWithoutServerWrite(_ item: QueueItem, playNext: Bool) -> Bool {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.enqueueExternalItemWithoutServerWrite(item, playNext: playNext) }) {
            return audioManager.queueRestorationState == .loading
        }
        return placeExternalItem(item, playNext: playNext) != nil
    }

    /// Play Again's one `/queue/add` for a library episode a
    /// playlist run gave a new Up Next row and that is not played here: it may be finished on another device, and the server
    /// drops a finished row from a queue push, so the add un-completes it there. Through the playlist lane (`enqueuePlaylistAdd`).
    /// Only where the account can write the queue and the client has queue sync: a Sync-tier account, gPodder and Vault send
    /// nothing here, as before. An episode played here needs none of this: `addToQueue`'s relisten already sends its one add.
    func sendPlaylistQueueAdd(_ item: QueueItem, playNext: Bool) async {
        guard !queueWritesBlocked, let client = syncClient, await client.supportsQueueSync else { return }
        guard syncClient === client, !queueWritesBlocked else {
            logger.info("⟦LISTQUEUE⟧ \(item.id, privacy: .public): the account changed before its /queue/add; none sent")
            return
        }
        enqueuePlaylistAdd(item, addToTop: playNext)
    }

    /// Skip's read for Play's first slot: whether the server holds this episode finished. Read as `requeueUnlessFinished`
    /// reads it, the client's `supportsPlaybackReconciliation` first and then the episode's own row (`getPlaybackState(episodeUrl:)`).
    /// True only for a row that says `completed: true`. False for anything else: no client, a client without the read, no row,
    /// `completed: false` or absent, a failed read, or an account that changed during the read.
    func serverHoldsFinished(_ item: QueueItem) async -> Bool {
        guard let client = syncClient else { return false }
        let account = settingsManager?.activeTierAccount
        guard await client.supportsPlaybackReconciliation else { return false }
        let state: ProPlaybackState?
        do {
            state = try await client.getPlaybackState(episodeUrl: item.audioUrl)
        } catch {
            logger.info("⟦LISTQUEUE⟧ \(item.id, privacy: .public): reading the server's row failed; it plays: \(error.localizedDescription)")
            return false
        }
        guard syncClient === client, settingsManager?.activeTierAccount == account else {
            logger.info("⟦LISTQUEUE⟧ \(item.id, privacy: .public): the account changed during the read; it plays")
            return false
        }
        return state?.completed == true
    }

    /// The clip affordance's "Replay Clip" — a seek plus a play, with the bookkeeping
    /// both of those do when the listener drives them by hand.
    func replayClip() {
        closeAndRecordSegment()
        audioManager.replayClip()
        beginSegment()
        Task { await statsBuffer.startPeriodicFlush() }
        pushWidgetUpdate()
    }

    /// The clip affordance's "Play Full Episode": drop the bound and keep listening.
    func playFullEpisode() {
        let wasPlaying = isPlaying
        audioManager.playFullEpisode()
        guard !wasPlaying else { return }
        beginSegment()
        Task { await statsBuffer.startPeriodicFlush() }
        pushWidgetUpdate()
    }
    func togglePlayPause() {
        if displaysPlaying {
            pause()
        } else {
            play()
        }
    }
    /// A seek inside an Ultra run: the run decides where it lands (a target before the part lands on its start, one at or past
    /// its end is the end of the part) and this performs exactly that. True when the run took it. A run writes no
    /// listening segment, so nothing else happens. `seekDecision` remembers the seek it returns, so it is asked once.
    private func performRunSeek(to seconds: TimeInterval) -> Bool {
        guard let decision = ultraRun?.seekDecision(forFileTarget: seconds) else { return false }
        switch decision {
        case .seek(let target): audioManager.seek(to: target)
        case .endOfPart:
            // No engine call happens until the jump, so the command is recorded here, as `AudioManager.seek` does for the others.
            audioManager.recordMacPlaybackCommand()
            ultraRun?.handleEndOfPart()
        case .handled:
            // The run performs this seek as a load, so `AudioManager.seek` never hears it: the command is recorded here too.
            audioManager.recordMacPlaybackCommand()
        }
        return true
    }
    func seek(to seconds: TimeInterval) {
        if performRunSeek(to: seconds) { return }
        closeAndRecordSegment()
        audioManager.seek(to: seconds)
        // At the target, not at `currentPosition`: the engine's periodic observer only
        // catches `currentPosition` up a beat later, so a segment opened from it starts at
        // the pre-seek position and the whole jump is counted as listened content.
        beginSegment(at: max(0, seconds))
    }
    /// A skip inside an Ultra run: the run moves along its joined time line, as the seek bar does. True when the run took it.
    /// The run declines only when none is live or the current item is not one of its parts. In both cases no run owns the item, so
    /// the engine skips as it does for any episode. A run writes no listening segment, and a skip past the clip's end makes no
    /// engine call, so the Mac command is recorded here, as it is for a seek past the end of a part.
    private func performRunSkip(by delta: TimeInterval) -> Bool {
        guard ultraRun?.skip(by: delta) == true else { return false }
        audioManager.recordMacPlaybackCommand()
        return true
    }
    func seekRelative(seconds: TimeInterval) {
        if performRunSkip(by: seconds) { return }
        let target = AudioManager.clampedSeekTarget(position: currentPosition, delta: seconds, duration: currentDuration)
        closeAndRecordSegment()
        audioManager.seekRelative(seconds: seconds)
        beginSegment(at: target)
    }
    func skipToNext(authorization: AgentCommandAuthorization? = nil) {
        guard authorization?.isCurrent != false,
              authorization == nil || audioManager.queueRestorationState == .ready else { return }
        if audioManager.deferPlaybackOperation({ [weak self] _ in self?.skipToNext() }) { return }
        closeAndRecordSegment()
        if let item = audioManager.currentItem, !item.isPlaylistSegment {
            let from = currentPosition
            let event = ProStatsEvent(
                podcastUrl: item.podcastUrl,
                episodeUrl: item.audioUrl,
                episodeGuid: item.id,
                eventType: .skipManual,
                fromPosSec: from,
                toPosSec: 0,
                durationSec: 0,
                contentSec: 0,
                speed: Double(audioManager.playbackRate),
                deviceId: deviceId
            )
            Task { [statsBuffer] in await statsBuffer.record(event) }
        }
        // The player's next button and Siri's "next episode". Moving on is not *stating*
        // that you finished — so this asks where you were rather than asserting either
        // answer. Below the bar nothing is recorded, exactly as before; above it the listen
        // is finally recorded as the finish it was. The outgoing position still travels
        // either way, via onItemWillChange.
        audioManager.skipToNext(intent: .byPosition, authorization: authorization)
    }
    func skipToPrevious() {
        if audioManager.deferPlaybackOperation({ [weak self] _ in self?.skipToPrevious() }) { return }
        closeAndRecordSegment()
        if let item = audioManager.currentItem, !item.isPlaylistSegment {
            let from = currentPosition
            let event = ProStatsEvent(
                podcastUrl: item.podcastUrl,
                episodeUrl: item.audioUrl,
                episodeGuid: item.id,
                eventType: .skipManual,
                fromPosSec: from,
                toPosSec: 0,
                durationSec: 0,
                contentSec: 0,
                speed: Double(audioManager.playbackRate),
                deviceId: deviceId
            )
            Task { [statsBuffer] in await statsBuffer.record(event) }
        }
        audioManager.skipToPrevious()
    }
    
    /// Set the rate for **the episode playing right now**.
    ///
    /// This is the transient tier and is deliberately written
    /// nowhere: the next episode re-resolves from its own podcast's setting.
    /// The line that used to persist this into `settingsManager.playbackSpeed`
    /// is gone on purpose — it made a one-off nudge silently become the default
    /// for every show without an override. `PerPodcastSpeedResolutionTests`
    /// pins its absence, because its return would otherwise be invisible.
    func setPlaybackRate(_ rate: Float) {
        audioManager.setPlaybackRate(rate)
    }
    
    /// Apply a Watch queue decision through the same listener actions as the phone UI.
    @discardableResult
    func handleWatchQueueCommand(_ command: String, episodeID: String,
                                feedURL: String? = nil, observedAt: Date? = nil) async -> Bool {
        guard command == "remove_from_queue" || command == "mark_as_played" else { return false }
        let stillOwned = capturePlaybackSyncOwnership()
        do { try await audioManager.awaitQueueRestoration() }
        catch {
            logger.error("Watch queue command could not restore its target: \(String(describing: error), privacy: .public)")
            return false
        }
        guard stillOwned() else { return false }
        if command == "remove_from_queue" {
            if audioManager.currentItem?.id == episodeID {
                return await removeCurrentEpisodeFromQueue().value
            }
            if let item = audioManager.queue.first(where: { $0.id == episodeID }) {
                return await removeFromQueue(item).value
            }
            logger.debug("Watch removal target is not in the queue")
            return false
        }
        if audioManager.currentItem?.id == episodeID {
            markCurrentEpisodeAsPlayed()
            return true
        }
        let handled: Bool
        if let observedAt {
            handled = podcastManager?.markEpisodeAsPlayedByGuid(episodeID, eventTime: observedAt) ?? false
        } else {
            handled = podcastManager?.markEpisodeAsPlayedByGuid(episodeID) ?? false
        }
        if !handled, let feedURL {
            podcastManager?.rememberWatchAction(PendingWatchAction(kind: .markAsPlayed, guid: episodeID,
                feedUrl: feedURL, position: nil, eventTime: observedAt ?? Date()))
        }
        if let item = audioManager.queue.first(where: { $0.id == episodeID }) {
            return await removeFromQueue(item).value
        }
        return handled
    }

    // MARK: - Queue Operations
    
    /// Resolves the complete drag before changing Up Next, then records only new inserts.
    func acceptEpisodeDrop(_ sources: [EpisodeDragSource], before destinationID: String?) -> Bool {
        if audioManager.deferQueueOperation({ [weak self] _ in _ = self?.acceptEpisodeDrop(sources, before: destinationID) }) {
            return audioManager.queueRestorationState == .loading
        }
        var prepared: [(item: QueueItem, episode: Episode?, wasPlayed: Bool)] = []
        for source in sources {
            var item: QueueItem
            let episode: Episode?
            let podcast: Podcast?
            let wasPlayed: Bool
            switch source {
            case .episode(let sourceEpisode):
                guard sourceEpisode.modelContext != nil, !sourceEpisode.isDeleted,
                      let sourcePodcast = sourceEpisode.podcast,
                      sourcePodcast.modelContext != nil, !sourcePodcast.isDeleted,
                      podcastManager?.subscriptions.contains(where: { $0 === sourcePodcast }) == true,
                      let sourceItem = QueueItem.from(episode: sourceEpisode)
                else { return false }
                item = sourceItem
                episode = sourceEpisode
                podcast = sourcePodcast
                wasPlayed = sourceEpisode.isPlayed
            case .preview(let sourceItem):
                guard sourceItem.startSec == nil, sourceItem.endSec == nil else { return false }
                item = sourceItem
                episode = nil
                podcast = podcastManager?.subscriptions.first {
                    $0.modelContext != nil && !$0.isDeleted && $0.url == sourceItem.podcastUrl
                }
                wasPlayed = false
            case .favorite(let guid):
                guard let actions = podcastManager?.episodeActionSync,
                      actions.isFavorite(guid: guid),
                      let sourceItem = actions.favoriteSnapshot(guid: guid)?.queueItem(id: guid)
                else { return false }
                item = sourceItem
                episode = nil
                podcast = podcastManager?.subscriptions.first {
                    $0.modelContext != nil && !$0.isDeleted && $0.url == sourceItem.podcastUrl
                }
                wasPlayed = false
            }
            guard !item.id.isEmpty, !item.audioUrl.isEmpty, !item.podcastUrl.isEmpty else { return false }
            item = applyEffectiveSettings(item, podcast: podcast)
            item.localFileUrl = downloadManager?.localUrl(for: item.id)
            prepared.append((item, episode, wasPlayed))
        }
        let queuedIDs = Set(audioManager.queue.map(\.id))
        guard audioManager.insertDroppedQueueItems(prepared.map(\.item), before: destinationID) else { return false }
        let playNext = audioManager.queue.first?.id == prepared.first?.item.id
        for candidate in prepared where !queuedIDs.contains(candidate.item.id) {
            if candidate.episode != nil {
                recordEpisodeEnqueued(candidate.item,
                                      wasPlayed: candidate.wasPlayed, playNext: playNext)
            } else {
                // No Episode row to say whether it finished (a stored favorite, a search
                // preview). gPodder infers that from its action history; Pro's server owns
                // completion, so it is told the relisten the same way `recordEpisodeEnqueued`
                // tells it — or it hides a finished episode from Up Next as `completed`
                // and the one the listener just dropped there vanishes.
                podcastManager?.recordQueueRelistenIfPlayed(candidate.item)
                sendQueueRelisten(candidate.item, playNext: playNext, completionIsKnown: false)
            }
        }
        return true
    }

    /// - Parameter playlistLane: a playlist run's add: a relisten's `/queue/add` goes through the paced playlist lane
    ///   (`enqueuePlaylistAdd`) instead of going out at once.
    func addToQueue(_ episode: Episode, playNext: Bool = false, settingsOverride: PodcastSettings? = nil, playlistLane: Bool = false) {
        if audioManager.deferQueueOperation({ [weak self] _ in
            self?.addToQueue(episode, playNext: playNext, settingsOverride: settingsOverride, playlistLane: playlistLane)
        }) { return }
        guard let item = QueueItem.from(episode: episode) else { return }
        enqueue(
            applyEffectiveSettings(item, episode: episode, settingsOverride: settingsOverride),
            wasPlayed: episode.isPlayed, playNext: playNext, playlistLane: playlistLane
        )
    }

    /// Enqueue an already-resolved public episode without looking up a model on main.
    /// Agent operations must not defer a write past the lifetime of their permission.
    func addToQueue(_ item: QueueItem, playNext: Bool) {
        guard audioManager.queueRestorationState == .ready,
              let podcast = podcastManager?.subscriptions.first(where: { $0.url == item.podcastUrl }) else { return }
        enqueue(applyEffectiveSettings(item, podcast: podcast), wasPlayed: item.isPlayed,
                playNext: playNext, playlistLane: false)
    }

    private func enqueue(_ item: QueueItem, wasPlayed: Bool, playNext: Bool, playlistLane: Bool) {
        var item = item
        item.localFileUrl = downloadManager?.localUrl(for: item.id)
        if playNext, let queued = audioManager.queue.first(where: { $0.id == item.id }) {
            // The queued twin keeps its saved position on Play Next.
            logger.debug("Play Next: moving already-queued episode to top: \(item.title)")
            audioManager.moveToTop(queued)
        } else if playNext {
            audioManager.insertNext([item])
        } else {
            audioManager.appendToQueue([item])
        }
        recordEpisodeEnqueued(item, wasPlayed: wasPlayed, playNext: playNext, playlistLane: playlistLane)
    }

    /// The existing single-episode enqueue bookkeeping, shared by accepted new drops. `playlistLane`: see `addToQueue`.
    private func recordEpisodeEnqueued(_ item: QueueItem, wasPlayed: Bool, playNext: Bool,
                                       playlistLane: Bool = false) {
        // Mark interacted so episode is removed from Recently Updated
        podcastManager?.markEpisodeAsInteracted(item.podcastUrl, item.id)
        // Re-add of a previously-played episode = relisten: un-play locally so the
        // queue's played-filters don't immediately drop it, then tell the server
        // additively (/queue/add clears completed + tombstone + resets position
        // server-side — do NOT also call uncompletePlayback, that would double-POST).
        // A free account may not write the queue, but completion syncs on
        // every tier, so it sends /playback/uncomplete instead. Only ever from inside
        // `if wasPlayed`: uncomplete zeroes the server playhead.
        if wasPlayed {
            podcastManager?.markEpisodeAsUnplayedLocally(podcastUrl: item.podcastUrl, episodeGuid: item.id)
            podcastManager?.episodeActionSync.noteLocalRelisten(guid: item.id, audioUrl: item.audioUrl)
            // gPodder has no queue endpoint to carry the relisten, so it goes into the action
            // history instead — or the next sync re-marks it played and prunes it.
            podcastManager?.recordRelistenMarker(podcastUrl: item.podcastUrl, guid: item.id, audioUrl: item.audioUrl)
            sendQueueRelisten(item, playNext: playNext, completionIsKnown: true, playlistLane: playlistLane)
        }
    }

    /// The server half of a relisten enqueue: `/queue/add` where the account can write the queue,
    /// `/playback/uncomplete` where it cannot. Both un-complete the episode there; neither
    /// is sent for a profile whose client has no queue sync.
    ///
    /// - Parameter completionIsKnown: `true` when the caller already knows the episode is played
    ///   (an `Episode` row said so). `false` for a source with no row (a stored favorite, a search
    ///   preview), where the server is the authority on completion. `/queue/add` is safe to send
    ///   blind: its reset applies only to a COMPLETED row.
    ///   `/playback/uncomplete` zeroes the playhead unconditionally, so for an unknown episode it
    ///   goes out only on local evidence that it finished: the CAS baseline last agreed with the
    ///   server on `completed`.
    ///
    /// - Parameter playlistLane: a playlist run's relisten: its `/queue/add` goes through the paced playlist lane. The
    ///   `/playback/uncomplete` of an account that may not write the queue goes out at once either way, as before.
    private func sendQueueRelisten(_ item: QueueItem, playNext: Bool, completionIsKnown: Bool, playlistLane: Bool = false) {
        // Also entered on a paused profile (no client wired, plays still recorded for it): the un-complete is kept for the
        // sync that resumes.
        if queueWritesBlocked, syncClient != nil || podcastManager?.recordsPlayStateForUpload == true {
            // A Sync-tier account never pushes its queue, so an unknown episode has nothing to be
            // dropped from; only a finish this device knows of needs the un-complete.
            guard completionIsKnown || playbackBaselines.baseline(for: item.audioUrl)?.syncedCompleted == true else {
                logger.debug("Skipped un-complete for '\(item.title)': no evidence it finished")
                return
            }
            let requeuedAt = Date()
            let podcastUrl = item.podcastUrl, episodeUrl = item.audioUrl, episodeGuid = item.id
            // Durable before any request, so an offline or paused re-queue is replayed by the next sync at this stamp.
            podcastManager?.recordOwedUncomplete(guid: episodeGuid, podcastUrl: podcastUrl, episodeUrl: episodeUrl, stamp: requeuedAt)
            guard let syncClient else {
                logger.debug("Re-queue of '\(item.title)' while sync is paused: the un-complete stays owed for the resumed sync")
                return
            }
            // Same pre-action baseline seed as `markEpisodeAsUnplayed`.
            playbackBaselines.seedCompleted(episodeUrl: episodeUrl, preActionValue: true)
            sendRelistenWrite(episodeUrl: episodeUrl) { [weak self, logger] in
                guard await syncClient.supportsQueueSync else {
                    // This client never sends the un-complete, so nothing is owed through it.
                    self?.podcastManager?.episodeActionSync.clearPendingUncomplete(guid: episodeGuid, stamp: requeuedAt)
                    return
                }
                do {
                    try await syncClient.uncompletePlayback(
                        podcastUrl: podcastUrl,
                        episodeUrl: episodeUrl,
                        episodeGuid: episodeGuid,
                        clientUpdatedAt: requeuedAt
                    )
                    self?.podcastManager?.episodeActionSync.confirmLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
                    self?.podcastManager?.episodeActionSync.clearPendingUncomplete(guid: episodeGuid, stamp: requeuedAt)
                } catch {
                    logger.error("Re-queue uncompletePlayback failed, it stays owed for the next sync: \(error.localizedDescription)")
                }
            }
        } else if playlistLane {
            enqueuePlaylistAdd(item, addToTop: playNext)
        } else {
            sendQueueAdd(item, addToTop: playNext)
        }
    }

    /// `POST /queue/add` for one episode, additive and fenced like every relisten write: the playback push for the same
    /// audio URL waits until it lands (`registerRelistenWrite`). Shared by a relisten's enqueue and by an episode that returns
    /// to the top of Up Next (`requeueUnlessFinished`, once the server's row says it is not finished); the request is the
    /// existing one, `addToTop` included, so no wire shape is new. Does nothing without a sync client, and sends nothing to a
    /// backend without queue sync.
    private func sendQueueAdd(_ item: QueueItem, addToTop: Bool) {
        guard let syncClient else { return }
        let syncItem = QueueSyncItem(
            podcastUrl: item.podcastUrl,
            episodeUrl: item.audioUrl,
            episodeGuid: item.id,
            sortOrder: 0,
            positionSec: 0,
            title: item.title,
            podcastTitle: item.podcastTitle,
            artworkUrl: item.artworkUrl,
            durationSec: item.durationSeconds.map { Double($0) }
        )
        let episodeGuid = item.id, episodeUrl = item.audioUrl
        let writeID = UUID()
        episodeAddAcknowledgements[writeID] = EpisodeAddAcknowledgement(
            client: syncClient, profileID: settingsManager?.activeProfileId,
            account: settingsManager?.activeTierAccount, baseline: lastKnownQueueVersion,
            episodeURL: episodeUrl)
        registerRelistenWrite(episodeUrl: episodeUrl, writeID: writeID) { [weak self, logger] in
            var version: Int?
            // No queue sync here (gPodder, Nextcloud): nothing is sent, so nothing
            // will ever consume the acknowledgement. Only a canonical queue push
            // drains them, and those are gated on `supportsQueueSync` — left behind it
            // would live for the whole process and retain the old client.
            guard await syncClient.supportsQueueSync else {
                self?.episodeAddAcknowledgements[writeID] = nil
                return
            }
            defer {
                self?.episodeAddAcknowledgements[writeID]?.completed = true
                self?.episodeAddAcknowledgements[writeID]?.version = version.flatMap { Int64(exactly: $0) }
            }
            do {
                version = try await syncClient.addToQueue(item: syncItem, addToTop: addToTop)
                self?.podcastManager?.episodeActionSync.confirmLocalRelisten(guid: episodeGuid, audioUrl: episodeUrl)
            } catch { logger.error("addToQueue server call failed: \(error.localizedDescription)") }
        }
    }

    /// How many times `requeueUnlessFinished` has looked the episode up for its local gate: main-actor SwiftData fetches
    /// (`resolveEpisode`) and the relisten note. A test seam: a client without the per-episode read never looks.
    @ObservationIgnored private(set) var requeueGateLookups = 0

    /// Re-adds an episode the caller has just put back on top of Up Next to the server's queue (`/queue/add`, to the top), but
    /// only once the server says the episode is not finished: the read-first re-add, as the web does.
    /// Every return to the top of Up Next that goes through `/queue/add` comes here: the parked episode's
    /// return after a clip run (`returnParkedEpisodeToTop`), and Next leaving an episode at the top. The caller's local
    /// move stays immediate, and nothing waits on this: the read runs in its own task, so the next episode's start never does.
    ///
    /// The server's `/queue/add` un-completes the episode on every device unconditionally, and this device can be behind the server
    /// (another device finished the episode). A missing re-add is recoverable; an un-completed finished episode is not. So:
    /// 1. The client is asked first whether it has the per-episode read (`supportsPlaybackReconciliation`). Any other client
    ///    sends no add and looks nothing up (the gate's library lookups are main-actor SwiftData fetches, made on
    ///    every Next that leaves an episode); gPodder and Vault have no `/queue/add` anyway.
    /// 2. The local gate decides next (`parkedReturnSendsQueueAdd`: a queue-write block, finished here, a noted relisten).
    ///    When it says no, nothing is read. The block and the agreed baseline are read at the return, as before the task, so
    ///    a playback push the caller sends next cannot move them first.
    /// 3. The episode's own row is read (`getPlaybackState(episodeUrl:)`, `GET /playback/current?episodeUrl=`).
    /// 4. `completed: false`, or no row (a 200 with `state: null`): the add goes out.
    ///    `completed: true`: no add, and the local return is undone while the episode is still at the top, so the membership
    ///    push takes it off the server's queue too.
    ///    Anything else adds nothing and keeps the local order: a failed read (offline, a 5xx, a body that did not decode, an
    ///    episode URL the client could not encode), a row that names no `completed` (absent is not false), or an account that
    ///    changed during the read. As on the web, a failed read re-adds nothing: iOS keeps the local order (queue/sync)
    ///    and skips the add. `/queue/sync` cannot un-complete, and the server filters completed rows out of queue answers,
    ///    so a return nobody confirmed does no harm.
    func requeueUnlessFinished(_ episode: QueueItem) {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.requeueUnlessFinished(episode) }) { return }
        guard let syncClient else { return }
        let url = episode.audioUrl
        let queueWritesBlocked = queueWritesBlocked
        let agreedFinished = playbackBaselines.baseline(for: url)?.syncedCompleted == true
        Task { [weak self, logger] in
            guard await syncClient.supportsPlaybackReconciliation else {
                logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): this client has no per-episode read — no /queue/add")
                return
            }
            guard self?.requeueGateOpens(episode, queueWritesBlocked: queueWritesBlocked, agreedFinished: agreedFinished) == true
            else { return }
            let state: ProPlaybackState?
            do {
                state = try await syncClient.getPlaybackState(episodeUrl: url)
            } catch {
                logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): reading the server's row failed — no /queue/add, the local order stays: \(error.localizedDescription)")
                return
            }
            guard let self, self.syncClient === syncClient else {
                logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): the account changed during the read — no /queue/add")
                return
            }
            // nil: no row. .some(nil): a row that names no `completed`.
            let completed: Bool?? = state.map { $0.completed }
            switch completed {
            case .none, .some(.some(false)):
                logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): the server \(state == nil ? "holds no row" : "says not finished", privacy: .public) — /queue/add to the top")
                self.sendQueueAdd(episode, addToTop: true)
            case .some(.some(true)):
                if self.audioManager.queue.first?.id == episode.id {
                    self.audioManager.removeFromQueue(episode)
                    logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): finished on the server — no /queue/add, and the return to the top is undone")
                } else {
                    logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): finished on the server — no /queue/add; Up Next changed since the return, so it is left as it is")
                }
            case .some(.none):
                logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): the server's row names no completed — no /queue/add, the local order stays")
            }
        }
    }

    /// `requeueUnlessFinished`'s local gate (`parkedReturnSendsQueueAdd`), run once the client is known to have the per-episode
    /// read. `queueWritesBlocked` and `agreedFinished` were read at the return; the library row and the relisten note are looked
    /// up here.
    private func requeueGateOpens(_ episode: QueueItem, queueWritesBlocked: Bool, agreedFinished: Bool) -> Bool {
        let url = episode.audioUrl
        requeueGateLookups += 1
        guard Self.parkedReturnSendsQueueAdd(
            queueWritesBlocked: queueWritesBlocked,
            playedLocally: podcastManager?.episodeActionSync.resolveEpisode(guid: episode.id, audioUrlFallback: url)?.episode.isPlayed,
            agreedFinished: agreedFinished,
            relistenChosen: podcastManager?.episodeActionSync.hasRecentLocalRelisten(guid: episode.id, audioUrl: url) == true
        ) else {
            if !queueWritesBlocked {
                logger.info("⟦REQUEUE⟧ \(episode.id, privacy: .public): finished here — no /queue/add (it would un-complete the episode everywhere)")
            }
            return false
        }
        return true
    }

    /// Batch add episodes to the queue, preserving their order.
    /// When `playNext` is true, uses a single `insertNext` call so episodes
    /// appear at the top in the correct order (not reversed).
    func addToQueue(_ episodes: [Episode], playNext: Bool = false) {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.addToQueue(episodes, playNext: playNext) }) { return }
        let items = episodes.compactMap { ep -> QueueItem? in
            guard var item = QueueItem.from(episode: ep) else { return nil }
            item = applyEffectiveSettings(item, episode: ep)
            // Attach local file URL if this episode has been downloaded
            item.localFileUrl = downloadManager?.localUrl(for: ep.guid)
            return item
        }
        guard !items.isEmpty else { return }
        if playNext {
            audioManager.insertNext(items)
        } else {
            audioManager.appendToQueue(items)
        }
        for item in items {
            podcastManager?.markEpisodeAsInteracted(item.podcastUrl, item.id)
        }
    }
    
    /// Queue value-only recovered discoveries and require an exact post-commit receipt before acknowledgement.
    func enqueueDiscoveredItems(_ items: [QueueItem], events: Set<QueueDiscoveryEventReceipt>,
                                lease: EpisodeDiscoveryLease, settingsManager: SettingsManager,
                                playNext: Bool) async throws -> QueuePersistenceReceipt {
        guard !items.isEmpty, items.count <= 100, items.count == events.count,
              Set(events.map(\.episodeGUID)).count == events.count else {
            throw QueuePersistenceError.invalidSnapshot
        }
        guard let manager = podcastManager, manager.captureDiscoveryLease() == lease else {
            throw CancellationError()
        }
        self.settingsManager = settingsManager
        try await audioManager.awaitQueueRestoration()
        try Task.checkCancellation()
        guard manager.captureDiscoveryLease() == lease else { throw CancellationError() }

        var normalized: [QueueItem] = []
        var matched = Set<QueueDiscoveryEventReceipt>()
        for source in items {
            guard let event = events.first(where: { $0.feedURL == source.podcastUrl
                && $0.episodeGUID == source.id && $0.audioURL == source.audioUrl }),
                  matched.insert(event).inserted else { throw QueuePersistenceError.invalidSnapshot }
            if let collision = (audioManager.queue + [audioManager.currentItem].compactMap { $0 })
                .first(where: { $0.id == source.id }) {
                guard collision.matchesExactSource(source) else {
                    throw QueuePersistenceError.invalidSnapshot
                }
            }
            var item = applyEffectiveSettings(source,
                podcast: manager.subscriptions.first { $0.url == source.podcastUrl })
            item.localFileUrl = downloadManager?.localUrl(for: item.id)
            normalized.append(item)
        }
        guard matched == events, manager.captureDiscoveryLease() == lease else { throw CancellationError() }

        if playNext { audioManager.insertNext(normalized) }
        else { audioManager.appendToQueue(normalized) }
        try audioManager.recordDiscoveryEvents(events)
        let receipt = try await audioManager.flushQueuePersistence()
        try Task.checkCancellation()
        guard manager.captureDiscoveryLease() == lease,
              receipt.includedDiscoveryEvents.isSuperset(of: events) else {
            throw QueuePersistenceError.invalidSnapshot
        }
        return receipt
    }

    @discardableResult
    func removeFromQueue(_ item: QueueItem, markingPlayed: Bool = false,
                         authorization: AgentCommandAuthorization? = nil) -> Task<Bool, Never> {
        guard authorization?.isCurrent != false else { return Task { false } }
        let feedback = beginListenerAction()
        // A clip row shares its episode's audio URL. Its own removal must never
        // retire the full episode's discoveries or write an episode tombstone.
        if item.isClipRow {
            removeClipRow(item)
            return Task { true }
        }
        guard let manager = podcastManager else {
            removeFromQueueImmediately(item, markingPlayed: markingPlayed)
            return Task { true }
        }
        guard let lease = manager.captureDiscoveryLease() else {
            reportListenerActionFailure(feedback)
            return Task { false }
        }
        let target = EpisodeDiscoveryTarget(episodeID: nil, feedURL: item.podcastUrl,
            episodeGUID: item.id, audioURL: item.audioUrl)
        return Task { [weak self] in
            guard let self else { return false }
            do { try await audioManager.awaitQueueRestoration() }
            catch {
                if self.podcastManager === manager, manager.captureDiscoveryLease() == lease {
                    reportListenerActionFailure(feedback)
                }
                return false
            }
            guard authorization?.isCurrent != false else { return false }
            let wasQueued = audioManager.queue.contains { $0.matchesExactSource(item) }
            let accepted = await manager.suppressDiscoveryForListener([target], lease: lease, authorization: authorization)
            guard !Task.isCancelled, authorization?.isCurrent != false,
                  self.podcastManager === manager,
                  manager.captureDiscoveryLease() == lease,
                  !wasQueued || audioManager.queue.contains(where: { $0.matchesExactSource(item) }) else { return false }
            guard accepted else {
                reportListenerActionFailure(feedback)
                return false
            }
            removeFromQueueImmediately(item, markingPlayed: markingPlayed)
            return true
        }
    }

    private func removeFromQueueImmediately(_ item: QueueItem, markingPlayed: Bool) {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.removeFromQueue(item, markingPlayed: markingPlayed) }) { return }
        holdOutRemoval([item])
        audioManager.removeFromQueue(item)

        // Durable suppression so auto-queue won't re-add this episode next refresh.
        // Pro relies on the server tombstone below; gPodder/Vault rely on this flag.
        podcastManager?.markEpisodeAsInteracted(item.podcastUrl, item.id)
        if markingPlayed {
            podcastManager?.markEpisodeAsPlayed(
                podcastUrl: item.podcastUrl, episodeGuid: item.id, fallbackAudioUrl: item.audioUrl)
        }

        // Notify Pro server of the deletion (tombstone) to prevent re-addition.
        // No-op for gPodder / Vault via the protocol default extension; never for a
        // free account.
        if let syncClient, !queueWritesBlocked {
            let episodeUrl = item.audioUrl
            Task {
                do {
                    guard await syncClient.supportsQueueSync else { return }
                    try await syncClient.deleteQueueItem(episodeUrl: episodeUrl)
                    logger.info("Deleted queue item on server: \(item.title)")
                } catch {
                    logger.error("Failed to delete queue item on server: \(error.localizedDescription)")
                }
            }
        }
    }
    
    // MARK: - Clip rows in Up Next (adding)

    /// Whether this build declares clip rows to the server. Production never assigns it: it is the declaration's own flag,
    /// and a test injects its answer.
    @ObservationIgnored var clipDeclarationSwitch: () -> Bool = { QueueClipDeclaration.isOn }

    /// Whether a moment or a topic may be added to Up Next: the declaration is on AND Ultra is enabled.
    var canQueueClips: Bool { clipDeclarationSwitch() && ultraIsEnabled() }

    /// Adds a clip to Up Next, or moves it to the head. Local only: the membership change schedules the debounced queue
    /// push, and no `/queue/add` is sent. A row is the clip's by its id, so the clip's episode being queued does not make the
    /// clip queued, and Play Next on a clip never moves its episode's own row.
    ///
    /// - Parameter playNext: `false` appends at the tail and changes nothing when the clip is already queued (`.alreadyQueued`,
    ///   and no queue write, so no push is scheduled). `true` moves a queued clip to the head (`.movedToTop`) or inserts it there.
    @discardableResult
    func addClipToUpNext(_ run: UltraRun, source: UltraRunSource, playNext: Bool) async throws -> ClipAddOutcome {
        try await audioManager.performQueueMutation { [weak self] in
            guard let self else { throw CancellationError() }
            return self.addClipToRestoredQueue(run, source: source, playNext: playNext)
        }
    }

    private func addClipToRestoredQueue(_ run: UltraRun, source: UltraRunSource, playNext: Bool) -> ClipAddOutcome {
        // Before any branch: a clip that failed in this session plays again however it is put back (added, already queued, or
        // moved to the head), as on the web (`useAddClip` clears it on 'added' and on 'existed').
        upNextDriver?.forgetFailure(of: run.clipId)
        let existing = audioManager.queue.first { $0.id == run.clipId }
        if playNext {
            if let existing {
                audioManager.moveToTop(existing)
                logger.info("⟦CLIPROW⟧ Play Next moved clip row \(run.clipId, privacy: .public) to the head of Up Next")
                return .movedToTop
            }
            audioManager.insertNext([clipRow(for: run, source: source)])
            logger.info("⟦CLIPROW⟧ Play Next put clip row \(run.clipId, privacy: .public) at the head of Up Next")
            return .added
        }
        guard existing == nil else {
            logger.info("⟦CLIPROW⟧ add skipped: clip row \(run.clipId, privacy: .public) is already in Up Next")
            return .alreadyQueued
        }
        audioManager.appendToQueue([clipRow(for: run, source: source)])
        logger.info("⟦CLIPROW⟧ added clip row \(run.clipId, privacy: .public) to the tail of Up Next")
        return .added
    }

    /// Play Next from a clip row in Up Next itself (its context menu, its VoiceOver action, the Mac keyboard): moves the row to
    /// the head, and lets the driver play it again if it failed earlier in this session. The driver is held here, so the
    /// queue's own `moveToTop` could not clear the failure.
    func playNextClipRow(_ item: QueueItem) {
        upNextDriver?.forgetFailure(of: item.id)
        audioManager.moveToTop(item)
    }

    private func clipRow(for run: UltraRun, source: UltraRunSource) -> QueueItem {
        QueueItem.clipRow(QueueClip(run: run, episodeGuid: source.episodeGuid), source: source)
    }

    // MARK: - Clip rows in Up Next (removal)

    /// Whether Ultra is on; wired by the app next to the run player.
    @ObservationIgnored var ultraIsEnabled: () -> Bool = { false }
    /// Records a clip as done (store plus outbox); wired by the app. Unlike the run player's finish hook (`UltraStore.clipFinished`) it
    /// does not check the Ultra flag: a clip row is queued only while Ultra is on (`canQueueClips`), and one restored at launch before
    /// the session answers is an Ultra account's own, whose mark is recorded and waits for the flag. The same goes for an account that had Ultra
    /// and lost it: it keeps the clip rows it restores, and Mark Done on one files a done mark that waits in the outbox, unsent,
    /// because the drain is gated on the flag.
    @ObservationIgnored var markClipDone: ((_ clipId: String) -> Void)?
    /// Decides what follows a clip row in Up Next (`UltraUpNextDriver`). Held here, strongly: the run player holds the driver
    /// only through a weak closure, and the router the app installs holds it weakly.
    @ObservationIgnored var upNextDriver: UltraUpNextDriver?
    /// The length of a clip row's episode as the player measured it, wired by the app so this type never names the Ultra store.
    @ObservationIgnored var measuredDurationLookup: ((QueueItem) -> Int?)?
    /// Speaks to a running screen reader. A seam so a test can read what was said.
    @ObservationIgnored var accessibilityAnnouncer: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    /// Removes one clip row from Up Next: drops it locally, then deletes it on the server by its clip id (best
    /// effort, logged). Never `deleteQueueItem`, which would take the episode's own row and its other clips; no
    /// tombstone, and the episode is not marked interacted (the episode itself was not removed). No server call
    /// while queue writes are blocked or the client has no queue sync.
    func removeClipRow(_ item: QueueItem) {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.removeClipRow(item) }) { return }
        guard item.isClipRow else {
            logger.error("⟦CLIPROW⟧ removeClipRow refused an episode row \(item.id, privacy: .public)")
            return
        }
        holdOutRemoval([item])
        audioManager.removeFromQueue(item)
        logger.info("⟦CLIPROW⟧ removed clip row \(item.id, privacy: .public) locally")
        guard let syncClient, !queueWritesBlocked else { return }
        let episodeUrl = item.audioUrl
        let clipId = item.id
        Task {
            do {
                guard await syncClient.supportsQueueSync else { return }
                try await syncClient.deleteQueueClip(episodeUrl: episodeUrl, clipId: clipId)
                logger.info("⟦CLIPROW⟧ deleted clip row \(clipId, privacy: .public) on server")
            } catch {
                logger.error("⟦CLIPROW⟧ failed to delete clip row \(clipId, privacy: .public) on server: \(error.localizedDescription)")
            }
        }
    }

    /// Mark Done on a clip row: records the clip as done (`markClipDone`: store plus outbox), then drops the row
    /// locally. No DELETE: the server removes the row on the done mark.
    func markClipRowDone(_ item: QueueItem) {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.markClipRowDone(item) }) { return }
        guard item.isClipRow else {
            logger.error("⟦CLIPROW⟧ markClipRowDone refused an episode row \(item.id, privacy: .public)")
            return
        }
        holdOutRemoval([item])
        let hook = markClipDone
        hook?(item.id)
        audioManager.removeFromQueue(item)
        if hook == nil {
            logger.notice("⟦CLIPROW⟧ clip row \(item.id, privacy: .public) dropped locally only: no done hook is wired")
        } else {
            // The hook logs whether the mark was recorded (it is not without an Ultra account); this line claims only the drop.
            logger.info("⟦CLIPROW⟧ clip row \(item.id, privacy: .public) handed to the done hook and dropped locally")
        }
    }

    /// Drops every clip row from Up Next without telling the server (Ultra turned off or the account changed).
    /// Episode rows stay, and no queue push is scheduled.
    func dropClipRowsLocally() {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.dropClipRowsLocally() }) { return }
        // The version no longer describes this queue's clip rows, and the carried set goes with it: with Ultra back in the same
        // process, a declared push at this version would delete every server clip row it omits. Until a new proving pull the
        // pushes go undeclared, and the server keeps them.
        versionClipProof = .unproven
        let queue = audioManager.queue
        let kept = queue.filter { !$0.isClipRow }
        guard kept.count < queue.count else { return }
        audioManager.replaceQueueWithoutMembershipChange(kept)
        logger.info("⟦CLIPROW⟧ dropped \(queue.count - kept.count) clip rows locally")
    }

    /// Mark the currently-playing episode as played.
    ///
    /// User-initiated (`fromSync == false`) with episodes in Up Next: advances to the
    /// next episode through the same machinery as the next-track command — audio keeps
    /// playing if it was playing, or the next episode loads paused if it wasn't. On
    /// this branch the `onEpisodeCompleted` pipeline (`handleEpisodeCompleted`) performs
    /// ALL played-marking and server sync; do NOT also call `markEpisodeAsPlayed` here
    /// or the server receives a duplicate 'play' EpisodeAction (see the note at the
    /// top of `handleEpisodeCompleted`).
    ///
    /// Empty queue, or sync-initiated: marks played and stops. Sync callers run during
    /// background reconciliation (`clearPlayedEpisodesFromQueue`, `reconcileNowPlaying`
    /// Cases 1/4) — an advance there could start audio the user never asked for.
    ///
    /// - Parameter fromSync: When `true`, uses `markEpisodePlayedLocally` (no outbound
    ///   `EpisodeAction`) to prevent redundant server echoes during reconciliation.
    /// - Parameter autoPlay: Whether the advance starts playing. `nil` mirrors the current
    ///   state, so marking played while paused never starts audio; Siri's "mark played and play
    ///   next" passes `true` because playing is what it asked for.
    func markCurrentEpisodeAsPlayed(fromSync: Bool = false, autoPlay: Bool? = nil) {
        // Re-entrancy guard: a queue advance (skipToNext, via the branch below) may
        // already be mid-flight — e.g. a double-tap where the first tap's advance Task
        // is suspended at URL resolution. Without this, a second call would set
        // isPlayed on the item the in-flight advance is about to swap in as
        // currentItem, then stop() or re-advance underneath it. Covers both branches
        // since it runs before the isPlayed mutation below. Safe for fromSync callers:
        // a skipped reconcile-clear is caught on the next sync cycle.
        guard !audioManager.isAdvancingQueue else {
            logger.debug("markCurrentEpisodeAsPlayed ignored: queue advance in progress")
            return
        }
        guard let item = audioManager.currentItem else { return }
        // A playlist moment is not the episode: marking it would mark the episode played.
        guard !item.isPlaylistSegment else {
            logger.info("markCurrentEpisodeAsPlayed ignored — a playlist moment is playing")
            return
        }

        // Set isPlayed on the QueueItem BEFORE any transition, so that if
        // playEpisode(preserveCurrent:) is reached during the switch, the
        // played episode can never be re-inserted into the queue.
        var playedItem = item
        playedItem.isPlayed = true
        audioManager.currentItem = playedItem

        if !fromSync && !audioManager.queue.isEmpty {
            // Advance like a manual skip. skipToNext fires onEpisodeCompleted →
            // handleEpisodeCompleted, which marks played + syncs the completion
            // (exactly one pipeline). autoPlay mirrors the current playback state
            // so marking-played while paused never starts audio.
            audioManager.skipToNext(autoPlay: autoPlay ?? audioManager.isPlaying)
            return
        }

        if fromSync {
            // Sync-initiated: mark played locally only (no outbound EpisodeAction).
            // The server already told us this episode is complete — don't echo it back.
            podcastManager?.markEpisodePlayedLocally(
                podcastUrl: item.podcastUrl,
                episodeGuid: item.id
            )
        } else {
            // User-initiated with nothing queued: mark played (SwiftData + gPodder
            // action + durable Pro completion) and stop.
            podcastManager?.markEpisodeAsPlayed(
                podcastUrl: item.podcastUrl,
                episodeGuid: item.id,
                fallbackAudioUrl: item.audioUrl
            )
        }

        // Stop playback — the episode is done and there is nothing to advance to. `stop()` nils
        // `currentItem`, after which the open listening segment can never be closed, so record it first.
        closeAndRecordSegment()
        audioManager.stop()
    }
    
    /// Remove the currently-playing episode from the queue without marking it as played.
    /// Saves progress, stops playback, and clears the current item.
    /// Unlike `markCurrentEpisodeAsPlayed()`, this preserves the episode's unplayed status.
    @discardableResult
    func removeCurrentEpisodeFromQueue() -> Task<Bool, Never> {
        authorizeQueueRemoval(includesCurrent: true, selection: { player in
            guard let current = player.audioManager.currentItem, !current.isPlaylistSegment else { return nil }
            return [current]
        }, apply: { $0.removeCurrentEpisodeFromQueueImmediately() })
    }

    private func removeCurrentEpisodeFromQueueImmediately() {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.removeCurrentEpisodeFromQueue() }) { return }
        guard let current = audioManager.currentItem else { return }
        guard !current.isPlaylistSegment else {
            logger.info("removeCurrentEpisodeFromQueue ignored — a playlist moment is playing")
            return
        }

        // `stop()` below nils `currentItem`, after which the merge's current-item guard no longer protects this episode: a pull
        // that lands before the next push would put it back into Up Next.
        holdOutRemoval([current])

        // The listen up to the removal, while the episode is still current (`stop()` nils it).
        closeAndRecordSegment()

        // Save current progress before stopping so no position data is lost
        forceSyncProgress()

        // Durable suppression so auto-queue won't re-add this episode next refresh
        // (gPodder/Vault have no server queue). Does NOT mark played — the episode
        // keeps its unplayed status. Must run before stop() clears currentItem.
        podcastManager?.markEpisodeAsInteracted(current.podcastUrl, current.id)

        // Fix D (iOS→web): clear the server now-playing so other devices (e.g. the
        // web mini player) stop showing this as the current episode. We do NOT mark
        // it completed — the episode keeps its unplayed status. Must run before
        // stop() clears currentItem (syncNowPlayingToProServer reads currentItem).
        syncNowPlayingToProServer(nowPlaying: false)

        // Stop current playback — clears currentItem, position, and now-playing info
        audioManager.stop()
    }
    
    /// Ends playback on the listener's behalf without touching Up Next or the episode's played
    /// state: Siri / Shortcuts "stop". `AudioManager.stop()` nils `currentItem`, after which the
    /// open listening segment can never be closed, so everything a stop owes the rest of the app
    /// is done first: the segment recorded, the position flushed, the stats uploaded, and the
    /// Pro server told nothing is playing here. A playlist moment owes none of it.
    ///
    /// Not a removal: unlike `removeCurrentEpisodeFromQueue` it does not mark the episode
    /// interacted, so the auto-queue is free to offer it again.
    func stopPlayback() {
        // A run owns the player (an Up Next clip, or an Ultra screen's): the run's own stop ends it with the listener's episode
        // back where it was set aside, and never resumes it, because the caller is a stop (Siri says "Stopped."). Only the
        // banner's Stop applies the resume rule. `AudioManager.stop()` would report the session's end to the run, whose resume
        // rule then started the episode. The engine is stopped below only if the run left a session open (no run was live).
        if isPlaylistPlaybackActive, let ultraRun {
            ultraRun.stop(resume: false)
            guard isPlaylistPlaybackActive else {
                logger.info("stopPlayback: the run owned the player — ended it, the listener's episode stays paused")
                return
            }
        }
        recordStopBeforeEngineStops()
        audioManager.stop()
    }

    /// Everything a stop owes the rest of the app while the episode is still current: the listening segment, the exact position,
    /// the server's now-playing clear, and the stats. `stopPlayback` is its only caller: Next with nothing below no longer
    /// stops an unfinished episode, it pauses it in place. A playlist moment owes none of it.
    private func recordStopBeforeEngineStops() {
        guard audioManager.currentItem != nil, !isPlaylistPlaybackActive else { return }
        closeAndRecordSegment()
        forceSyncProgress()
        syncNowPlayingToProServer(nowPlaying: false)
        Task { await statsBuffer.stopPeriodicFlush() }
        flushStatsIfAuthenticated()
    }

    /// Mark an Up Next queued episode as played: remove from queue (with server tombstone) and mark played.
    @discardableResult
    func markQueuedEpisodeAsPlayed(_ item: QueueItem, authorization: AgentCommandAuthorization? = nil) -> Task<Bool, Never> {
        // A clip is done by its done mark, not by playing its episode (`markClipRowDone`).
        guard !item.isClipRow else {
            logger.info("⟦CLIPROW⟧ markQueuedEpisodeAsPlayed refused clip row \(item.id, privacy: .public)")
            return Task { false }
        }
        return removeFromQueue(item, markingPlayed: true, authorization: authorization)
    }
    
    /// "Clear Up Next": removes every upcoming row (episodes and clip rows) and leaves the playing episode alone.
    ///
    /// Every row stays out of pulls until a push carries the removal (`holdOutRemoval`). Without that, a pull that finds
    /// no current item is a fresh-device adopt and brings every cleared row back. Hold only: like the button before it,
    /// this sends no `DELETE /queue` tombstone.
    @discardableResult
    func clearUpNext() -> Task<Bool, Never> {
        authorizeQueueRemoval(includesCurrent: false, selection: { $0.audioManager.queue },
                              apply: { $0.clearUpNextImmediately() })
    }

    private func clearUpNextImmediately() {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.clearUpNext() }) { return }
        holdOutRemoval(audioManager.queue)
        audioManager.clearQueue()
    }

    /// Clear everything from the queue: stop playback, remove the currently playing
    /// item, and remove all upcoming episodes. Optionally marks episodes as played
    /// based on the user's queue removal preference. Sends server tombstones for
    /// Pro sync users.
    @discardableResult
    func clearAllQueue() -> Task<Bool, Never> {
        authorizeQueueRemoval(includesCurrent: true, selection: { player in
            let upcoming = player.audioManager.queue
            guard !player.isPlaylistPlaybackActive, let current = player.audioManager.currentItem else { return upcoming }
            return upcoming + [current]
        }, apply: { $0.clearAllQueueImmediately() })
    }

    /// A batch is one listener decision. Save the whole selected episode set
    /// before any removal, and do not let an older clear remove a newer queue
    /// or stop playback the listener selected while the store was busy.
    private func authorizeQueueRemoval(
        includesCurrent: Bool,
        selection: @escaping @MainActor (PlayerManager) -> [QueueItem]?,
        apply: @escaping @MainActor (PlayerManager) -> Void
    ) -> Task<Bool, Never> {
        let feedback = beginListenerAction()
        let alreadyRestored = audioManager.queueRestorationState == .ready
        let entrySelection = alreadyRestored ? selection(self) : nil
        guard !alreadyRestored || entrySelection != nil else { return Task { false } }
        guard let manager = podcastManager else {
            apply(self)
            return Task { true }
        }
        guard let lease = manager.captureDiscoveryLease() else {
            reportListenerActionFailure(feedback)
            return Task { false }
        }
        let decision = audioManager.playbackDecisionGeneration
        let committedSelection = audioManager.committedSelectionRevision
        let playlist = isPlaylistPlaybackActive
        return Task { [weak self] in
            guard let self else { return false }
            do { try await audioManager.awaitQueueRestoration() }
            catch {
                if self.podcastManager === manager, manager.captureDiscoveryLease() == lease,
                   !includesCurrent || (decision == audioManager.playbackDecisionGeneration
                    && committedSelection == audioManager.committedSelectionRevision
                    && playlist == isPlaylistPlaybackActive) {
                    reportListenerActionFailure(feedback)
                }
                return false
            }
            // Paused restore can supply a missing selection; a newer listener
            // command must never become the target of this older request.
            @MainActor func ownsRemoval(_ captured: [QueueItem]) -> Bool {
                guard !Task.isCancelled, self.podcastManager === manager,
                      manager.captureDiscoveryLease() == lease, let live = selection(self),
                      captured.count == live.count,
                      zip(captured, live).allSatisfy({ pair in pair.0.matchesExactSource(pair.1) }) else { return false }
                return !includesCurrent || (decision == audioManager.playbackDecisionGeneration
                    && committedSelection == audioManager.committedSelectionRevision
                    && playlist == isPlaylistPlaybackActive)
            }
            guard let captured = alreadyRestored ? entrySelection : selection(self), ownsRemoval(captured) else { return false }
            let targets = captured.filter { !$0.isClipRow && !$0.isPlaylistSegment }.map {
                EpisodeDiscoveryTarget(episodeID: nil, feedURL: $0.podcastUrl, episodeGUID: $0.id, audioURL: $0.audioUrl)
            }
            let accepted: Bool
            if targets.isEmpty { accepted = true }
            else { accepted = await manager.suppressDiscoveryForListener(targets, lease: lease) }
            guard ownsRemoval(captured) else { return false }
            guard accepted else {
                reportListenerActionFailure(feedback)
                return false
            }
            apply(self)
            return true
        }
    }

    private func clearAllQueueImmediately() {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.clearAllQueue() }) { return }
        // Capture all items BEFORE clearing so we can send tombstones and mark played
        let queuedItems = audioManager.queue
        // A clip row is not an episode: it is neither tombstoned nor marked played here. Each takes the
        // clip route below, by the same preference an episode row follows.
        let clipRows = queuedItems.filter(\.isClipRow)
        var allItems: [QueueItem] = queuedItems.filter { !$0.isClipRow }
        // A playlist moment is not in Up Next and is not the episode: never tombstone or
        // mark it (its URL is the real episode's). A playing playlist is left playing.
        let playlistPlaying = isPlaylistPlaybackActive
        if let current = audioManager.currentItem, !current.isPlaylistSegment, !playlistPlaying {
            allItems.append(current)
        }
        // Every episode this sends `DELETE /queue` for stays out of pulls until a push carries the removal. The cleared current
        // item is not an Up Next row here, but the server's queue may still hold it (an episode just started from Up Next whose
        // push has not landed), and a pull before its DELETE lands would put it into the emptied Up Next. Clip rows record
        // through `removeClipRow` / `markClipRowDone` below; a playlist segment is never in `allItems`.
        holdOutRemoval(allItems)
        
        // Respect the user's queue removal preference
        let shouldMarkPlayed = settingsManager?.queueRemovalAction == .removeAndMarkPlayed
        if shouldMarkPlayed {
            for item in allItems {
                podcastManager?.markEpisodeAsPlayed(
                    podcastUrl: item.podcastUrl,
                    episodeGuid: item.id,
                    fallbackAudioUrl: item.audioUrl
                )
            }
        } else {
            // Remove-only: mark interacted (not played) so auto-queue won't re-add
            // these episodes next refresh (gPodder/Vault have no server queue).
            for item in allItems {
                podcastManager?.markEpisodeAsInteracted(item.podcastUrl, item.id)
            }
        }
        
        for clipRow in clipRows {
            if shouldMarkPlayed { markClipRowDone(clipRow) } else { removeClipRow(clipRow) }
        }

        // Same Fix D as `removeCurrentEpisodeFromQueue`: stopping the current episode must
        // also clear the server's now-playing row, or the next sync adopts the cleared
        // episode back into the empty player (Case 0) and other devices keep showing it.
        // Read before `stop()` nils `currentItem`, which also captures the push's stamp
        // and position here. Skipped when marking played: that completion is the clear
        // (the outbox pushes it `nowPlaying: false`), and a second push asserting
        // `completed: false` would race it.
        if !playlistPlaying, !shouldMarkPlayed, audioManager.currentItem != nil {
            syncNowPlayingToProServer(nowPlaying: false)
        }

        // Clear everything: upcoming queue + stop playback (clears currentItem,
        // position, duration, and now-playing info)
        audioManager.clearQueue()
        if !playlistPlaying {
            closeAndRecordSegment()
            audioManager.stop()
            LiveActivityService.shared.clearWidgetData()
        }
        
        // Send server tombstones for Pro sync users — never for a free account
        if let syncClient, !queueWritesBlocked {
            for item in allItems {
                let episodeUrl = item.audioUrl
                Task {
                    do {
                        guard await syncClient.supportsQueueSync else { return }
                        try await syncClient.deleteQueueItem(episodeUrl: episodeUrl)
                        logger.info("Deleted queue item on server (clear all): \(item.title)")
                    } catch {
                        logger.error("Failed to delete queue item on server: \(error.localizedDescription)")
                    }
                }
            }
        }
    }
    
    func moveQueueItems(from source: IndexSet, to destination: Int) {
        audioManager.moveQueueItems(from: source, to: destination)
    }

    /// Randomize the order of upcoming queue items.
    func shuffleQueue() {
        audioManager.shuffleQueue()
    }
    
    /// - Returns: The load, for a caller that must wait for it (`playEpisodeAwaitingLoad`); `nil`
    ///   when nothing was started. Every other caller ignores it.
    @discardableResult
    func playEpisode(_ episode: Episode, position: TimeInterval? = nil, settingsOverride: PodcastSettings? = nil) -> Task<Void, Never>? {
        // Capture played state BEFORE any preparation or relisten mutation.
        let wasPlayed = episode.isPlayed
        guard let item = QueueItem.from(episode: episode) else { return nil }
        let feedback = beginListenerAction()
        let target = EpisodeDiscoveryTarget(episodeID: episode.modelContext == nil ? nil : episode.persistentModelID,
            feedURL: item.podcastUrl, episodeGUID: item.id, audioURL: episode.audioUrl)
        let manager = podcastManager
        let lease = manager?.captureDiscoveryLease()
        guard manager == nil || lease != nil else {
            reportListenerActionFailure(feedback)
            return nil
        }
        let selection = audioManager.reserveListenerEpisodeSelection()
        @MainActor func ownsSelection() -> Bool {
            guard !Task.isCancelled, audioManager.ownsListenerEpisodeSelection(selection) else { return false }
            guard let manager else { return true }
            return self.podcastManager === manager && lease != nil && manager.captureDiscoveryLease() == lease
        }
        let playbackTask = Task {
            defer { audioManager.releaseListenerEpisodeSelection(selection) }
            guard ownsSelection() else { return }
            if let manager, let lease {
                let accepted = await manager.suppressDiscoveryForListener([target], reflectingIn: [episode], lease: lease)
                guard ownsSelection() else { return }
                guard accepted else {
                    reportListenerActionFailure(feedback)
                    return
                }
            }
            guard ownsSelection(),
                  let prepared = self.prepareExplicitPlayback(item, podcast: episode.podcast,
                    wasPlayed: wasPlayed, settingsOverride: settingsOverride,
                    requiringCurrentRequest: ownsSelection) else { return }
            audioManager.dropClip(reason: "the listener started the episode")
            await audioManager.playEpisode(prepared, initialPosition: position, preserveCurrent: true,
                listenerSelectionOwner: selection)
        }
        audioManager.installListenerEpisodeSelection(playbackTask, generation: selection)
        #if DEBUG
        testableCanonicalPlaybackTask = playbackTask
        #endif
        return playbackTask
    }

    /// `playEpisode`, returning once the engine has finished loading the episode instead of when
    /// the load is merely started. For a caller that must not report success, or return control to
    /// the system, before audio is established: an `AudioPlaybackIntent` that completes having
    /// started none is answered by foregrounding the app (see `WidgetPlaybackBridge`).
    /// - Returns: `true` when `episode` is the loaded item and nothing went wrong loading it.
    func playEpisodeAwaitingLoad(_ episode: Episode, position: TimeInterval? = nil,
                                 settingsOverride: PodcastSettings? = nil) async -> Bool {
        let guid = episode.guid
        let beforeSelection = audioManager.committedSelectionRevision
        guard let load = playEpisode(episode, position: position, settingsOverride: settingsOverride) else {
            return false
        }
        await withTaskCancellationHandler {
            await load.value
        } onCancel: {
            load.cancel()
        }
        return !Task.isCancelled && !load.isCancelled
            && audioManager.committedSelectionRevision != beforeSelection
            && !audioManager.isInEpisodeTransition && audioManager.intendsPlayback
            && audioManager.currentItem?.id == guid
            && audioManager.currentItem?.podcastUrl == (episode.podcastUrl ?? "") && audioManager.errorMessage == nil
    }

    /// The two explicit episode entry points share interaction, full relisten and settings order.
    private func prepareExplicitPlayback(_ baseItem: QueueItem, podcast: Podcast?, wasPlayed: Bool,
                                         settingsOverride: PodcastSettings? = nil,
                                         localAudio: DownloadedAudioResolution? = nil,
                                         requiringCurrentRequest: @MainActor () -> Bool = { true }) -> QueueItem? {
        var item = baseItem
        // Mark interacted so episode is removed from Recently Updated
        guard requiringCurrentRequest() else { return nil }
        podcastManager?.markEpisodeAsInteracted(item.podcastUrl, item.id)

        // Pressing Play on an already-played episode IS a relisten, so clear the
        // played state — otherwise the row stays `isPlayed`, and the next Pro sync's
        // clearPlayedEpisodesFromQueue sees a played current item and stops the audio.
        //
        // Uses the full `markEpisodeAsUnplayed`, NOT the local-only
        // `markEpisodeAsUnplayedLocally` that the addToQueue relisten path uses:
        // addToQueue may stay local because its own `/queue/add` un-completes the
        // episode server-side. There is no such call here, so a local-only clear would
        // leave the server holding `completed=true` — the next pull would re-mark the
        // episode played and the state would flap every sync cycle. Every caller of
        // this overload is user-initiated — list/detail taps, CarPlay, Siri, and the
        // Control Center media-suggestion continuation (YourPodsApp's
        // onContinueUserActivity("INPlayMediaIntent")). The automatic paths —
        // auto-advance, stream recovery, queue restore, server adoption — call
        // AudioManager.playEpisode(_:) directly and never reach here, so this cannot
        // resurrect a completed episode on its own.
        //
        // The Episode projection and the checked playback snapshot both carry the
        // original feed URL. A missing relationship projects to an empty URL; never
        // send the remote relisten clear when the corresponding local row cannot
        // resolve. This is the same guard as the shipped Replay Episode button.
        if wasPlayed {
            if !item.podcastUrl.isEmpty {
                guard requiringCurrentRequest() else { return nil }
                let podcastUrl = item.podcastUrl
                podcastManager?.markEpisodeAsUnplayed(podcastUrl: podcastUrl, episodeGuid: item.id)
            } else {
                logger.info("playEpisode: relisten of played episode '\(item.title)' has no feed URL — skipping un-play (the local clear cannot resolve the row, and firing the server calls alone would leave the server ahead of this device)")
            }
        }

        guard requiringCurrentRequest() else { return nil }
        item.isPlayed = false
        let localFile: URL?
        if let localAudio {
            if case .available(let url) = localAudio { localFile = url }
            else { localFile = nil }
        } else { localFile = downloadManager?.localUrl(for: item.id) }
        return applyPlaybackPreparation(item, podcast: podcast, localFileURL: localFile,
            settingsOverride: settingsOverride, requiringCurrentRequest: requiringCurrentRequest)
    }

    /// `QueueItem.from(episode:)` plus everything `applyPlaybackPreparation` adds.
    private func preparedQueueItem(for episode: Episode, settingsOverride: PodcastSettings? = nil) -> QueueItem? {
        guard let item = QueueItem.from(episode: episode) else { return nil }
        return applyPlaybackPreparation(item, episode: episode, settingsOverride: settingsOverride)
    }

    /// Per-podcast settings, the local download, audio effects and remote-command
    /// actions for a user-initiated load of `episode` — shared by `playEpisode` and
    /// `playClip` so the two cannot drift.
    private func applyPlaybackPreparation(_ baseItem: QueueItem, episode: Episode, settingsOverride: PodcastSettings? = nil) -> QueueItem {
        applyPlaybackPreparation(baseItem, podcast: episode.podcast,
            localFileURL: downloadManager?.localUrl(for: episode.guid), settingsOverride: settingsOverride) ?? baseItem
    }

    private func applyPlaybackPreparation(_ baseItem: QueueItem, podcast: Podcast?, localFileURL: URL?,
                                          settingsOverride: PodcastSettings? = nil,
                                          requiringCurrentRequest: @MainActor () -> Bool = { true }) -> QueueItem? {
        guard requiringCurrentRequest() else { return nil }
        var item = applyEffectiveSettings(baseItem, podcast: podcast, settingsOverride: settingsOverride)
        item.localFileUrl = localFileURL
        if let settings = settingsOverride ?? podcast?.effectiveSettings {
            guard requiringCurrentRequest() else { return nil }
            audioManager.skipIntroSeconds = settings.skipIntroSeconds ?? settingsManager?.skipIntroSeconds ?? 0
            guard requiringCurrentRequest() else { return nil }
            audioManager.skipOutroSeconds = settings.skipOutroSeconds ?? settingsManager?.skipOutroSeconds ?? 0
            guard requiringCurrentRequest() else { return nil }
            let speed = settings.playbackSpeed ?? settingsManager?.playbackSpeed ?? 1.0
            audioManager.setPlaybackRate(Float(speed))
            guard requiringCurrentRequest() else { return nil }
            audioManager.applyAudioEffects(AudioEffectSelection.resolve(
                podcast: settings, global: settingsManager?.globalAudioEffects ?? AudioEffectSelection()))
            noteEffectsPrepared(for: baseItem)
        }
        // Superseded from here on, nothing loads this item: the engine's effects belong to no loaded episode, so the next
        // load resolves its own whatever it is.
        guard requiringCurrentRequest() else { effectsAppliedFor = nil; return nil }
        audioManager.nextTrackAction = settingsManager?.nextTrackAction ?? .defaultNextTrack
        guard requiringCurrentRequest() else { effectsAppliedFor = nil; return nil }
        audioManager.previousTrackAction = settingsManager?.previousTrackAction ?? .skipBack
        return item
    }

    /// Records that the engine now holds `item`'s audio effects: a preparation (`applyPlaybackPreparation`) applied them,
    /// possibly from a `settingsOverride` the per-load resolver cannot see, so the load of `item` keeps them.
    func noteEffectsPrepared(for item: QueueItem) {
        effectsAppliedFor = item.id
    }

    /// Resolve effective skip/speed settings for a QueueItem, applying global fallbacks.
    private func applyEffectiveSettings(_ item: QueueItem, episode: Episode, settingsOverride: PodcastSettings? = nil) -> QueueItem {
        applyEffectiveSettings(item, podcast: episode.podcast, settingsOverride: settingsOverride)
    }

    /// Same resolution keyed on the podcast directly, for queue items whose
    /// local `Episode` row doesn't exist yet (a server queue row for an episode
    /// this device has never fetched). A nil podcast still resolves the global
    /// defaults — which is the whole point: P3 must not silently switch off
    /// just because the episode is unknown here.
    private func applyEffectiveSettings(_ item: QueueItem, podcast: Podcast?, settingsOverride: PodcastSettings? = nil) -> QueueItem {
        var result = item
        let podSettings = settingsOverride ?? podcast?.effectiveSettings
        result.skipIntroSeconds = podSettings?.skipIntroSeconds ?? settingsManager?.skipIntroSeconds ?? 0
        result.skipOutroSeconds = podSettings?.skipOutroSeconds ?? settingsManager?.skipOutroSeconds ?? 0
        result.playbackSpeed = Float(podSettings?.playbackSpeed ?? settingsManager?.playbackSpeed ?? 1.0)
        // P3: per-podcast privacyMode overrides global p3Enabled
        result.privacyMode = podSettings?.privacyMode ?? settingsManager?.p3Enabled ?? false
        return result
    }

    /// Restore the per-item fields a queue-sync rebuild cannot get from the wire.
    ///
    /// `QueueSyncItem` carries identity, order, position and a little display
    /// metadata — nothing else. So every `QueueItem` rebuilt from a server row
    /// starts `privacyMode`, `chaptersUrl`/`chaptersJSON`,
    /// `transcriptUrl`/`transcriptType`, `episodeDescription`, `podcastAuthor`,
    /// `fallbackArtworkUrl` and skip/speed at their defaults. Skip/speed are
    /// re-resolved at play time by `AudioManager`'s `settingsResolver`, but
    /// **`privacyMode` is not** — `AudioManager.playEpisode` reads
    /// `item.privacyMode` directly before stripping tracking prefixes — and
    /// nothing re-resolves the chapter/transcript snapshots either
    /// (`ChapterCoordinator` reads `item.chaptersUrl`/`chaptersJSON`/
    /// `episodeDescription` straight off the queue item).
    ///
    /// Precedence: the local twin first (those values were resolved on this
    /// device when the episode was enqueued), then the local `Episode` row,
    /// then per-podcast/global settings — the same chain
    /// `buildQueueItemFromSyncItem` uses for a fresh device.
    ///
    /// Deliberately NOT carried over: `authHeaders` and `localFileUrl`. Both are
    /// device-local runtime state that `AudioManager` re-resolves at play time
    /// (`authHeaderResolver` / `localFileResolver`); copying a stale snapshot
    /// forward would defeat that refresh.
    private func mergePreservingLocalFields(
        _ rebuilt: QueueItem,
        localTwin: QueueItem?,
        episode: Episode?
    ) -> QueueItem {
        var merged = rebuilt
        // A local verified item may survive reconstruction only with the exact original source.
        if let localTwin, localTwin.id == rebuilt.id, !rebuilt.podcastUrl.isEmpty,
           localTwin.podcastUrl == rebuilt.podcastUrl, localTwin.audioUrl == rebuilt.audioUrl {
            merged.localAudioResolutionPolicy = localTwin.localAudioResolutionPolicy
        }
        // The cold-start download hint is local persistence only (the Pro queue body never carries it), so a rebuilt
        // row would forget which episodes this device had on disk. A hint, never authority: playback still needs the
        // resolved file to exist.
        merged.knownDownloaded = localTwin?.knownDownloaded ?? merged.knownDownloaded
        // A clip row's clip: the server's copy when it sent one (`rebuilt` carries it), else the twin's. The twin
        // is the same row only when the ids agree (a clip row's id is its clip id).
        if merged.queueClip == nil, let localTwin, localTwin.id == rebuilt.id {
            merged.queueClip = localTwin.queueClip
        }

        // Resolved once, for the whole function. The podcast row is the last
        // thing this device knows about the episode when the `Episode` itself
        // hasn't been fetched here yet — a queue row added on the web for a show
        // that IS subscribed but whose episode list hasn't been pulled. Scoping
        // this to the settings branch left `podcastAuthor` and
        // `fallbackArtworkUrl` nil with the values sitting in hand.
        let podcast = episode?.podcast
            ?? podcastManager?.subscriptions.first { $0.url == rebuilt.podcastUrl }
        // Only a local, already-resolved twin can provide public eligibility.
        // A model auth signal is private immediately; otherwise the URL repair
        // must prove credential absence before publishing system identifiers.
        merged.isPrivateFeed = localTwin?.isPrivateFeed
        if let podcast, podcast.requiresAuth || podcast.feedUsername != nil { merged.isPrivateFeed = true }

        if let localTwin {
            merged.skipIntroSeconds = localTwin.skipIntroSeconds
            merged.skipOutroSeconds = localTwin.skipOutroSeconds
            merged.playbackSpeed = localTwin.playbackSpeed
            merged.privacyMode = localTwin.privacyMode
        } else {
            if podcast == nil {
                logger.debug("Queue sync: no local twin, episode or subscription for \(rebuilt.id) — resolving playback settings from global defaults")
            }
            merged = applyEffectiveSettings(merged, podcast: podcast)
        }

        // These chains run for BOTH branches on purpose: a twin that never had
        // an author or a logo resolved (one built by an older sync, or from a
        // bare server row) should still pick up what the library knows. Each
        // link is strictly more local than the one before it, so a twin that
        // does carry a value always wins.
        merged.chaptersUrl = merged.chaptersUrl ?? localTwin?.chaptersUrl ?? episode?.chaptersUrl
        merged.chaptersJSON = merged.chaptersJSON ?? localTwin?.chaptersJSON ?? episode?.chaptersJSON
        merged.transcriptUrl = merged.transcriptUrl ?? localTwin?.transcriptUrl ?? episode?.transcriptUrl
        merged.transcriptType = merged.transcriptType ?? localTwin?.transcriptType ?? episode?.transcriptType
        merged.episodeDescription = merged.episodeDescription ?? localTwin?.episodeDescription ?? episode?.episodeDescription
        merged.podcastAuthor = merged.podcastAuthor ?? localTwin?.podcastAuthor ?? podcast?.author
        merged.fallbackArtworkUrl = merged.fallbackArtworkUrl ?? localTwin?.fallbackArtworkUrl ?? podcast?.logoUrl

        return merged
    }

    // MARK: - Play-Then-Sync
    
    private func handleItemChanged(_ item: QueueItem) {
        guard !item.isPlaylistSegment else {
            // A moment is not a new episode: no background pull, no now-playing push.
            logger.info("Playlist moment loaded: \(item.title) — no episode sync")
            pushWidgetUpdate()
            return
        }
        logger.info("Episode changed to: \(item.title). Triggering background sync...")
        
        // Fire sync in background — don't block playback
        Task {
            await syncPlaybackState()
        }
        
        // Clear previous episode's nowPlaying before setting new one.
        // This prevents the server from showing stale "now playing" state for
        // the episode the user just left (especially when they skip at 50%).
        let previous = previousItemForSync
        syncNowPlayingToProServer(nowPlaying: true, clearingPrevious: previous)

        // Consumed. `onItemWillChange` sets the next one at the next switch, from the
        // outgoing episode rather than from this incoming one — leaving it set would
        // re-clear an episode that has already been cleared. `previousItemObservedAt`
        // travels with it — the push site already captured its own copy synchronously
        // above, so a stale instant here cannot attach itself to a later switch.
        previousItemForSync = nil
        previousItemObservedAt = nil
        previousItemSwitchedAt = nil
        previousItemAdoptedOnly = false

        pushWidgetUpdate()
    }
    
    /// Sync playback state with the server. If the server has a later position, seek forward.
    /// - Parameter catchesUpToServerPosition: whether a Server Wins catch-up may move the
    ///   loaded episode. The launch and episode-change pulls do, as an episode starts; the
    ///   warm-open pull does not — unlocking the phone mid-episode must not jump the playhead.
    /// Capture the account before waiting: an older request must not resume against a newly wired profile.
    func capturePlaybackSyncOwnership(expectedClient: (any SyncClient)? = nil) -> @MainActor () -> Bool {
        let client = syncClient
        let profileID = settingsManager?.activeProfileId
        let account = settingsManager?.activeTierAccount
        return { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && self.syncClient === client
                && (expectedClient == nil || client === expectedClient)
                && self.settingsManager?.activeProfileId == profileID
                && self.settingsManager?.activeTierAccount == account
        }
    }

    func awaitQueueForCurrentBinding() async -> Bool {
        let stillOwned = capturePlaybackSyncOwnership()
        do { try await audioManager.awaitQueueRestoration() } catch { return false }
        return stillOwned()
    }

    func syncPlaybackState(catchesUpToServerPosition: Bool = true) async {
        guard await awaitQueueForCurrentBinding() else { return }
        guard let podcastManager else { return }

        // Cancellation is cooperative, not preemptive. `setSyncClient` cancel-and-replaces
        // `playbackSyncTask` on every profile switch, re-login and cold launch, and the
        // comment there claims the swap stops the previous profile's sync racing the new
        // one. It did not: a cancelled task that never asks runs to completion, so the
        // replaced task went on to pull in full and every switch put a second concurrent
        // `syncEpisodeActions` on the wire against the same action map.
        //
        // `EpisodeActionSyncService`'s pull loop does check, but only per action — after
        // the round-trip has already happened. Here is the only place the request itself
        // can still be saved.
        guard !Task.isCancelled else {
            logger.info("Playback sync cancelled before it started — skipping the pull")
            return
        }

        // A sync pipeline pulls this same window itself, applies it and commits its cursor, with the
        // feed refresh in between — and the service has one slot for "the window the last pull left
        // behind". A pull that lands in that gap replaces the cycle's window and its pending cursor:
        // the cycle then applies, and acknowledges, a window it did not pull, and the one it did is
        // never applied. So the pull stands aside — the launch pull and the warm-open pull go through
        // here too — the rule `BackgroundRefreshService.shouldPerformPlayedStatePull` already applies.
        // The early return also skips:
        // - `.ask` conflict delivery for that pull. The pipeline returns its conflicts to its caller:
        //   a UI-triggered sync delivers them, `BackgroundRefreshService`'s `performForegroundSync` and
        //   `performSync` do not (already so before this guard).
        // - The Pro staged-played apply and the Up Next prune below, which wait for the next pull.
        // - The `.serverWins` catch-up, which only leaves the local position.
        guard !podcastManager.hasSyncPipelineInFlight else {
            logger.info("Per-track pull skipped — a sync pipeline is pulling")
            return
        }

        // What this pull is read under. `playback_states` is keyed by account, so a window that comes back after the active
        // profile, its account, its client or its baseline store changed is the previous account's: none of it (a conflict,
        // a position, a row's version) reaches this player or its baselines. Not `capturePlaybackSyncOwnership`: a
        // cancelled pull still delivers its conflicts, as before.
        let clientAtRead = syncClient
        let profileAtRead = settingsManager?.activeProfileId
        let accountAtRead = settingsManager?.activeTierAccount
        let baselinesAtRead = playbackBaselines

        do {
            let strategy = settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy
            // Use incremental sync (force: false) on track changes.
            // Only pulls actions since the last sync timestamp, not the entire history.
            // Full pulls (force: true) are reserved for manual refresh and orchestrators.
            let conflicts = try await podcastManager.syncEpisodeActions(force: false, strategy: strategy)
            guard syncClient === clientAtRead, settingsManager?.activeProfileId == profileAtRead,
                  settingsManager?.activeTierAccount == accountAtRead, baselinesAtRead === playbackBaselines else {
                logger.info("Playback pull answered after the active profile changed: its window is the previous profile's and is not applied")
                return
            }

            // Surface unresolved conflicts for user resolution
            deliverConflicts(conflicts, strategy: strategy)

            // The launch pull and every episode-change pull land played state before any
            // orchestrator runs — remove what they found finished elsewhere now, not after
            // the next full sync. Self-gated to gPodder profiles.
            if !Task.isCancelled {
                // Pro: land this window's completes and un-completes on Up Next first, so
                // the prune reads them. The cursor is left for the orchestrator.
                podcastManager.applyStagedPlayedState(forQueueItems: audioManager.queue,
                                                      currentItem: audioManager.currentItem)
                pruneFinishedFromUpNext()
            }

            // If the current episode has a server position ahead of ours, catch up to it.
            // Only when strategy is .serverWins — for .deviceWins/.ask, the device
            // position is authoritative and should not be overridden.
            if catchesUpToServerPosition, strategy == .serverWins, let currentGuid = currentEpisodeGuid {
                // A pull conflict the pull dropped as this device's own echo still means "this row is ours, or
                // older": catching up to it would adopt our own stale place over a later local one.
                let isConflicted = conflicts.contains { $0.episodeGuid == currentGuid }
                    || podcastManager.episodeActionSync.lastPullOwnEchoKeys.contains(currentGuid)
                if !isConflicted, let action = podcastManager.getLatestAction(for: currentGuid),
                   let serverPos = action.position {
                    let localPos = Int(currentPosition)
                    if serverPos > localPos + SyncThresholds.liveForwardSeekGapSeconds {
                        // The map row may be this device's own, older than what the listener just did here, or one no
                        // pull delivered now: only a row that passes `serverWinsCatchUpAdopts` moves the player. On a
                        // YourPods profile the row must be in THIS window, where its version is known.
                        let versioned = podcastManager.episodeActionSync.completionIsServerAuthoritative
                        let item = audioManager.currentItem
                        // The map row is filed under the GUID, which two shows can share: it counts for the loaded episode
                        // when its URL is the loaded one, or its podcast is.
                        let rowIsThisEpisode = action.episode == item?.audioUrl || action.podcast == item?.podcastUrl
                        // The window row the seated action came from: same URL verbatim, same whole-second position.
                        var unreadablePosition = false
                        let windowRow = !rowIsThisEpisode ? nil : podcastManager.episodeActionSync.lastPulledWindow.versions.first {
                            guard $0.episodeUrl == action.episode else { return false }
                            guard let seconds = Self.wholeSeconds(ofWindowRowPosition: $0.positionSec) else {
                                unreadablePosition = true
                                return false
                            }
                            return seconds == serverPos
                        }
                        if unreadablePosition {
                            // The server never sends one, so this is a defect on this side (the decode or the window's bookkeeping).
                            logger.error("Server Wins catch-up: a pulled row's positionSec is not finite or does not fit an Int — the row is refused")
                        }
                        // A version belongs to the row's own URL, which is the baseline store's key.
                        let baseline = windowRow.flatMap { playbackBaselines.baseline(for: $0.episodeUrl) }
                            ?? item.flatMap { playbackBaselines.baseline(for: $0.audioUrl) }
                        // A press is not a position observation. A place nobody has heard yet (a load's snapshot
                        // still awaiting observation, or 0) has no local change to outrank the row, however fresh the
                        // load's stamp is. Once the engine or the listener has produced the place, the stamp counts.
                        let placeIsObserved = !audioManager.positionAwaitsObservation && audioManager.currentPosition > 0
                        if rowIsThisEpisode, Self.serverWinsCatchUpAdopts(
                            rowEventSecond: action.timestamp, rowVersion: windowRow?.version, versioned: versioned,
                            baseline: baseline, localChange: placeIsObserved ? audioManager.playbackEventTime : nil
                        ) {
                            if catchUpToServerPosition(serverPos, from: localPos, action: action), let windowRow {
                                // The adopt is an agreement with that row: the next push must name ITS version, not the one
                                // agreed before it (the push would be refused as stale, or land under a baseline it never read).
                                playbackBaselines.recordAgreement(episodeUrl: windowRow.episodeUrl, version: windowRow.version,
                                                                  completed: windowRow.completed)
                                playbackBaselines.persist()
                            }
                        } else {
                            logger.info("Server position ahead (\(localPos) → \(serverPos)) — not catching up: the row is another show's, stampless, not newer than this device's last observed change, or not above the agreed version (version=\(windowRow.map { String($0.version) } ?? "none", privacy: .public) baseline=\(baseline.map { String($0.syncedVersion) } ?? "none", privacy: .public))")
                        }
                    }
                }
            }
        } catch {
            logger.error("Background sync failed: \(error.localizedDescription)")
        }
    }

    /// Whether the Server Wins catch-up may adopt a pulled row for the loaded episode (agreed with the server
    /// side). All of:
    /// - **Stamped.** A row with no readable event time is never adopted: the adopt would keep this device's old stamp
    ///   over another device's position, and the next push would republish that position as this device's own.
    /// - **Newer than this device's last local change** (`AudioManager.playbackEventTime`), strictly, when the loaded
    ///   place has been observed here (heard, or chosen by a seek). The listener moving here and a pull then seating
    ///   another device's OLDER row must not move the player. A version alone does not show this: an older gPodder write
    ///   can raise a row's version while the stored newer event time stays (the position takes GREATEST).
    ///   `localChange` is `nil` for a place nobody has observed (a fresh load's snapshot, or 0): a press is not a
    ///   position observation, so there is nothing for the row to be newer than.
    /// - **Another writer's**, on a profile whose rows carry a version (`versioned`): the row's version is known
    ///   (it is in the window this pull delivered) and above the version this device agreed on. With no baseline any
    ///   version is above it. A gPodder row has no version, so the event time decides alone.
    nonisolated static func serverWinsCatchUpAdopts(rowEventSecond: Int, rowVersion: Int64?, versioned: Bool,
                                                    baseline: PlaybackBaseline?, localChange: Date?) -> Bool {
        guard rowEventSecond > 0 else { return false }
        if let localChange, Date(timeIntervalSince1970: TimeInterval(rowEventSecond)) <= localChange { return false }
        guard versioned else { return true }
        guard let rowVersion else { return false }
        if let baseline, rowVersion <= baseline.syncedVersion { return false }
        return true
    }

    /// A wire `Double` of seconds (a queue row's or a now-playing row's `positionSec` / `durationSec`) as whole seconds, or
    /// `nil` when it is absent or not a usable number of seconds. `Int(_:)` traps on a value outside `Int`'s range, and the
    /// server stores these unchecked. An unusable position is no position: nothing adopts it or seeks from it. An unusable
    /// duration is no duration.
    nonisolated static func wireSeconds(_ value: Double?) -> Int? {
        value.flatMap(EpisodeActionSyncService.wholeSeconds(fromWire:))
    }

    /// The device's position for an Up Next episode row in the queue reconcile: the row's own saved copy when it agrees with
    /// the server's position for the row (within `reconcilePositionGapSeconds`), and the episode is not consulted; otherwise
    /// its library episode's (`Episode.listenedSeconds`) when that episode is unplayed, above 0 and more than the gap from the
    /// row; the row's own copy otherwise.
    ///
    /// A row that agrees with the server never raised a queue conflict, and an episode that disagrees with the server is the
    /// episode-action pull's question, not this step's. It also keeps a clip run's parked return, whose row and server hold
    /// the exact playhead while the episode is frozen at the last progress tick (at 3x one tick is 15 s of content).
    ///
    /// Nothing refreshes a queued row from its episode, so the row goes stale whenever the episode moves without a queue
    /// reconcile (a gPodder or Vault profile before a move, an episode-action pull). The row stands in the cases where it is
    /// the only or the fresher copy: no episode (`episodeSeconds` nil); an episode at 0, which cannot be told from a row
    /// holding the server's position that no action pull wrote to the episode; a played episode, whose `listenedSeconds` is
    /// its duration, not a place to resume; and a row within the gap of the episode, as a clip run's parked return is (the
    /// row holds the exact playhead, the episode the last 5 s progress tick).
    nonisolated static func devicePosition(rowSeconds: Int, episodeSeconds: Int?, episodeIsPlayed: Bool,
                                           serverSeconds: Int?) -> Int {
        if let serverSeconds, abs(serverSeconds - rowSeconds) <= SyncThresholds.reconcilePositionGapSeconds {
            return rowSeconds
        }
        guard let episodeSeconds, !episodeIsPlayed, episodeSeconds > 0,
              abs(episodeSeconds - rowSeconds) > SyncThresholds.reconcilePositionGapSeconds else { return rowSeconds }
        return episodeSeconds
    }

    /// A window row's `positionSec` as whole seconds (toward zero, as the pull files it), or `nil` when the value is not
    /// finite or does not fit an `Int`: `Int(_:)` traps on those.
    nonisolated static func wholeSeconds(ofWindowRowPosition seconds: Double) -> Int? {
        guard seconds.isFinite else { return nil }
        return Int(exactly: seconds.rounded(.towardZero))
    }

    /// Server Wins: move the loaded episode to another device's position that is ahead of ours.
    ///
    /// Three rules, each from a real failure:
    /// - **Never into the completion window.** Another app's finish reaches this pull as a
    ///   `play` at (or near) the end. Seeking there played the last seconds, then
    ///   auto-advanced — "it plays a few seconds, then skips". Refusing marks nothing
    ///   played: the finish still lands through the action apply, like any other finish.
    /// - **Never mid-load.** The position being replaced belongs to a load still in flight.
    /// - **Adopt, don't seek.** `seek(to:)` stamps this device's clock, so the adopt outranks
    ///   the device that actually produced the position, and it never
    ///   writes `currentPosition`, so with no player item loaded nothing visibly moves.
    ///
    /// The caller has already passed `serverWinsCatchUpAdopts`, so the row is stamped.
    /// - Returns: whether the position was adopted.
    @discardableResult
    private func catchUpToServerPosition(_ serverPos: Int, from localPos: Int, action: EpisodeAction) -> Bool {
        guard !audioManager.isInEpisodeTransition else {
            logger.info("Server position ahead (\(localPos) → \(serverPos)) — not catching up mid-load")
            return false
        }
        let liveDuration = audioManager.currentDuration.isFinite ? audioManager.currentDuration : 0
        let knownDuration = max(audioManager.currentItem?.durationSeconds ?? 0, Int(liveDuration))
        let impliesCompletion = EpisodeActionSyncService.positionImpliesCompletion(
            position: serverPos,
            actionTotal: action.total,
            episodeDuration: knownDuration > 0 ? knownDuration : nil,
            skipOutroSeconds: audioManager.skipOutroSeconds,
            completionRemainingSeconds: audioManager.completionRemainingSeconds
        ) || EpisodeCompletionRule.leavingImpliesCompletion(
            // Covers what the rule above declines by design: an episode under a minute.
            positionSeconds: TimeInterval(serverPos),
            durationSeconds: TimeInterval(knownDuration),
            skipOutroSeconds: audioManager.skipOutroSeconds,
            completionRemainingSeconds: audioManager.completionRemainingSeconds
        )
        guard !impliesCompletion else {
            logger.info("Server position ahead (\(localPos) → \(serverPos)) is inside the completion window — not seeking into the tail")
            return false
        }
        logger.info("Server position ahead (\(localPos) → \(serverPos)), adopting")
        audioManager.adoptRemotePosition(
            TimeInterval(serverPos),
            eventTime: Date(timeIntervalSince1970: TimeInterval(action.timestamp))
        )
        return true
    }

    // MARK: - Episode Completion
    
    private func handleEpisodeCompleted(_ item: QueueItem) {
        guard let podcastManager, !item.isPlaylistSegment else { return }
        
        // Capture duration BEFORE any transition resets it (playEpisode resets currentDuration to 0).
        //
        // Routed through the authoritative helper for two reasons. (1) Same shape as
        // every other push site: a frozen `<itunes:duration>` shorter than the real
        // audio is what lets the server false-complete a mid-episode position — and
        // this action *is* the completion, so a short `total` here also under-reports
        // where "finished" was. (2) The old `?? Int(audioManager.currentDuration)`
        // was a live `Int(NaN)` trap: an `.invalid` CMTime passes the duration KVO's
        // `.indefinite`-only guard and lands here as NaN, and `Int(NaN)` is a runtime
        // trap — during background playback, where a crash is silence the user
        // discovers later. `nil` (both sides unusable) is deliberately preferred over
        // `0`: a zero `total`/`position` reads as "restart from the beginning".
        let totalDuration = Self.authoritativePushDuration(
            frozenSeconds: item.durationSeconds,
            liveSeconds: audioManager.currentDuration
        ).map { Int($0) }

        // `total` is optional in the gpodder.net API; `position` is documented as
        // REQUIRED for a `play` action, and `EpisodeAction.toUploadJSON` omits a nil
        // one (`if let position`). So `position` must never go out nil: a play row
        // without it risks server rejection, and on the Pro side an absent position
        // most likely decodes as 0 — the "restart from the beginning" reading nil was
        // chosen to avoid. When no duration is usable, report how far the listener
        // actually got instead. `currentPosition` is checked for finiteness because
        // the same unloaded-asset state that yields a NaN duration yields a NaN
        // position, and `Int(NaN)` is a runtime trap.
        let livePosition = audioManager.currentPosition.isFinite
            ? Int(audioManager.currentPosition) : 0
        let reportedPosition = totalDuration ?? max(livePosition, item.positionSeconds)

        // Mark as played on server
        let action = EpisodeAction(
            podcast: item.podcastUrl,
            episode: item.audioUrl,
            guid: item.id,
            action: "play",
            timestamp: Int(Date().timeIntervalSince1970),
            position: reportedPosition,
            started: 0,
            total: totalDuration,
            device: InstallIdentity.installId
        )
        
        Task {
            await podcastManager.sendEpisodeAction(action)
        }
        
        // Mark as played locally — must happen synchronously before
        // handleItemChanged triggers sync, so the conflict detector sees
        // isPlayed = true and skips the episode.
        // Note: we do NOT call markEpisodeAsPlayed() because that sends
        // a duplicate EpisodeAction to the server. We only need the local flag.
        podcastManager.markEpisodePlayedLocally(podcastUrl: item.podcastUrl, episodeGuid: item.id)
        
        // Flush progress to disk — episode just completed, position must be persisted
        // before auto-advance loads the next episode and potentially resets state.
        podcastManager.flushProgressToDisk()
        
        // Tell the Pro server this episode is finished.
        // Use syncCompletedEpisodeToProServer which takes the completed
        // item explicitly, instead of syncNowPlayingToProServer which reads
        // audioManager.currentItem (already changed by auto-advance).
        //
        // The authoritative duration is handed in rather than re-read inside, for
        // the same reason the item is: by the time a completion is pushed,
        // `audioManager` may already have auto-advanced, and `currentDuration`
        // would then belong to the NEXT episode. `totalDuration` above was
        // captured before any transition, so it is the finished episode's.
        // `reportedPosition` — the same value the EpisodeAction above carries — goes
        // with it: the two pushes for one completion must not disagree about where
        // the listener finished.
        syncCompletedEpisodeToProServer(
            item,
            authoritativeDurationSec: totalDuration.map(Double.init),
            reportedPositionSec: Double(reportedPosition)
        )
        
        // Flush stats immediately on episode completion
        flushStatsIfAuthenticated()
    }

    // MARK: - Segment-Based Stats Tracking

    /// Opens a new listening segment at the current playback position, or at `position` when
    /// the caller knows the playhead is about to be somewhere `currentPosition` has not yet
    /// reached (a seek).
    /// Call at the START of continuous playback: play(), seek(), episode change.
    private func beginSegment(at position: Double? = nil) {
        // A playlist moment is not listening to the episode — no listen stats. (nil or a
        // moment both fail this; only an ordinary episode opens a segment.)
        guard audioManager.currentItem?.isPlaylistSegment == false else { return }
        segmentStartPosition = position ?? currentPosition
        segmentStartWallTime = segmentClock()
    }

    /// Closes the current segment and records it as a listen event in the stats buffer.
    /// Call at the END of continuous playback: pause(), seek(), skip, episode end.
    ///
    /// The recorded event captures:
    /// - `fromPosSec` / `toPosSec` — content position range
    /// - `contentSec` — absolute content distance covered (toPos - fromPos)
    /// - `durationSec` — wall-clock time elapsed
    /// - `speed` — playback rate at close time
    ///
    /// Sub-threshold events (< 1s content OR < 0.5s wall-clock) are silently
    /// dropped by `StatsEventBuffer.recordIfMeetsThreshold`.
    private func closeAndRecordSegment() {
        guard let item = audioManager.currentItem, !item.isPlaylistSegment,
              let startPos = segmentStartPosition,
              let startWall = segmentStartWallTime else {
            return
        }

        let endPos = currentPosition
        let contentSec = abs(endPos - startPos)
        let durationSec = segmentClock().timeIntervalSince(startWall)

        // Clear segment state immediately
        segmentStartPosition = nil
        segmentStartWallTime = nil

        let event = ProStatsEvent(
            podcastUrl: item.podcastUrl,
            episodeUrl: item.audioUrl,
            episodeGuid: item.id,
            eventType: .listen,
            fromPosSec: startPos,
            toPosSec: endPos,
            durationSec: durationSec,
            contentSec: contentSec,
            speed: Double(audioManager.playbackRate),
            deviceId: deviceId
        )
        Task { [statsBuffer] in await statsBuffer.recordIfMeetsThreshold(event) }
    }

    // MARK: - Home Screen Widget Updates
    
    /// Push the current playback state and Up Next queue to the Home Screen widget.
    /// Called on play, pause, episode change, position tick, and stop.
    static func widgetPlaybackSeconds(position: TimeInterval, frozenDuration: Int?, liveDuration: TimeInterval)
        -> (position: Int, duration: Int) {
        // Match DurationFormatting's finite, nonnegative Int32 boundary before conversion.
        func seconds(_ value: TimeInterval) -> Int {
            guard value.isFinite else { return 0 }
            return Int(min(max(0, value), Double(Int32.max)))
        }
        let duration = frozenDuration.map { min(max(0, $0), Int(Int32.max)) } ?? seconds(liveDuration)
        return (seconds(position), duration)
    }

    private func pushWidgetUpdate(reloadTimeline: Bool = true) {
        guard audioManager.queueRestorationState == .ready, !audioManager.queuePersistenceReadOnly else { return }
        let item = audioManager.currentItem
        let queueItems = audioManager.queue
        
        if let item {
            let seconds = Self.widgetPlaybackSeconds(position: currentPosition,
                frozenDuration: item.durationSeconds, liveDuration: currentDuration)
            LiveActivityService.shared.updateWidgetData(
                episodeTitle: item.title,
                podcastName: item.podcastTitle,
                artworkPath: nil,
                artworkUrl: item.artworkUrl,
                episodeId: item.id,
                isPlaying: audioManager.isPlaying,
                positionSeconds: seconds.position,
                durationSeconds: seconds.duration,
                upNextItems: Self.widgetUpNextItems(queueItems),
                reloadTimeline: reloadTimeline
            )
        } else {
            LiveActivityService.shared.clearWidgetData()
        }
    }



    // MARK: - Progress Tracking

    /// Update local model with current playback position.
    /// Called frequently (every ~5s) to keep Episode.listenedSeconds and
    /// QueueItem.positionSeconds accurate for UI, queue restore, and watch sync.
    func updateLocalProgress() {
        // Guard: don't sync stale position data during episode transitions
        guard !audioManager.isInEpisodeTransition else { return }
        guard let podcastManager, let item = audioManager.currentItem else { return }
        // A moment's playhead is not the episode's resume position.
        guard !item.isPlaylistSegment else { return }
        let pos = Int(currentPosition)
        guard pos > 0 else { return }
        
        // Throttle local writes to the 5 s timer's cadence. The timer reaches here through a main-actor hop of varying
        // length, so two ticks can land a little under 5 s apart: the tolerance lets every tick through.
        let now = progressClock()
        guard now.timeIntervalSince(lastLocalSaveTime) >= Self.localProgressMinimumGap else { return }
        lastLocalSaveTime = now
        
        // Update QueueItem.positionSeconds on the current item
        //
        // Skipping this reassignment for position-only ticks was considered —
        // `audioManager.currentItem` is `@Observable`, so writing it every ~5s
        // during playback invalidates every view that read it, e.g. HomeView.body
        // before the read was confined to NowPlayingSection. But the outgoing-item
        // capture reads the live `positionSeconds` that `updateLocalProgress`
        // maintains, so it depends on this write. And, verified against the
        // current call sites: `WatchService
        // .buildQueuePayload` snapshots `audioManager.currentItem` and reads
        // `.positionSeconds` off it directly, with no fresher value supplied —
        // a genuine, already-landed consumer of this reassignment today.
        //
        // A SECOND genuine consumer, and the load-bearing one: this method's
        // own `performReconciliation()` Case 3 (`let localPos = currentItem
        // .positionSeconds`, ~line 2308), reached on ordinary Pro sync cycles
        // via `reconcileNowPlayingWithServer`. Case 3 runs only while PAUSED
        // (`guard !isPlaying`), and `forceSyncProgress()` — the other thing
        // that would freshen `positionSeconds` at pause time — is called from
        // `PlayerManager.pause()`, NOT from `AudioManager.pause()`. The remote
        // command centre's pause and toggle reach `PlayerManager.pause()`
        // (`handleRemotePause` → `onRemoteTransport`), so pausing from the
        // Lock Screen, AirPods or CarPlay runs it. A pause the engine makes
        // without going through `PlayerManager.pause()` does not, and in that
        // case this throttled reassignment is the ONLY thing keeping
        // `positionSeconds` current for the position the reconciler then
        // compares against the server's.
        // (Two other candidates do NOT depend on it, checked and ruled out
        // rather than assumed: `pushQueueToProServer` only iterates
        // `audioManager.queue`, which is kept Up-Next-only — the sync
        // contract explicitly excludes the now-playing episode from it — so
        // its lone `currentItem` reference is a log string, not a payload
        // field; `SiriIntentBridge.EpisodeSnapshot.init`'s `.positionSeconds`
        // fallback is real, but its one call site that snapshots
        // `currentItem` — `.getCurrentEpisode` — always supplies a fresher
        // `livePositionSeconds` explicitly, bypassing the fallback, so it
        // doesn't rely on this reassignment either; the fallback's other two
        // call sites map Up Next queue items, not `currentItem`.) Any one
        // genuine consumer is sufficient reason not to skip this: NOT
        // skipped.
        if var updated = audioManager.currentItem, updated.positionSeconds != pos {
            updated.positionSeconds = pos
            audioManager.currentItem = updated
        }

        // Update SwiftData Episode.listenedSeconds
        if let episode = progressTarget(for: item, in: podcastManager) {
            podcastManager.recordEpisodeProgress(episode, position: pos)
        }

        pushWidgetUpdate(reloadTimeline: false)
    }

    /// The loaded item's library episode, as last resolved for a progress write.
    /// `reloads` is `PodcastManager.libraryReloadCount` at the lookup.
    @ObservationIgnored private var progressEpisode: (podcastUrl: String, guid: String, reloads: Int, episode: Episode)?

    /// The library episode the loaded item's progress is written to, resolved once per item rather than with a main-actor
    /// fetch on every 5 s tick. The held reference is reused while it is the same item, the model is still live (an
    /// unsubscribe deletes it), the show is still in the active library (a profile switch keeps the rows) and the library
    /// has not been reloaded since (a sync's background writes can delete the row under a reference that still looks live,
    /// and reading that traps); otherwise it is looked up again, once.
    private func progressTarget(for item: QueueItem, in podcastManager: PodcastManager) -> Episode? {
        if let held = progressEpisode, held.podcastUrl == item.podcastUrl, held.guid == item.id,
           held.reloads == podcastManager.libraryReloadCount,
           held.episode.modelContext != nil, !held.episode.isDeleted,
           podcastManager.subscriptions.contains(where: { $0.url == item.podcastUrl }) {
            return held.episode
        }
        guard let episode = podcastManager.subscribedEpisodeForProgress(guid: item.id, podcastUrl: item.podcastUrl) else {
            progressEpisode = nil
            return nil
        }
        progressEpisode = (item.podcastUrl, item.id, podcastManager.libraryReloadCount, episode)
        return episode
    }
    
    /// Sync playback position to server at the user-configured interval.
    /// **10–300s, default 60s** — `SettingsManager.syncInterval` (`?? 60`) and the
    /// stepper's `in: 10...300`. The previous comment here said "10–60s, default 30s",
    /// stale on both numbers; it matters because this cadence is the only thing that
    /// timestamps a position for the server, so anyone reasoning about how stale a
    /// server playhead can be reads this number to do it.
    /// Also updates local model via updateLocalProgress().
    func syncProgress() {
        // Guard: don't sync stale position data during episode transitions
        guard !audioManager.isInEpisodeTransition else { return }
        guard let podcastManager, let item = audioManager.currentItem else { return }
        guard !item.isPlaylistSegment else { return }
        
        // Always update local state first
        updateLocalProgress()
        
        // Server sync at configured interval
        let now = Date()
        let interval = settingsManager?.syncInterval ?? 60
        guard now.timeIntervalSince(lastSyncTime) >= TimeInterval(interval) else { return }
        let pos = Int(currentPosition)
        // YourPods never emits a progress row at 0.
        guard pos > 0 else { return }
        // While playing this device is the live source: stamped now, as always. While paused
        // the row is published once, stamped at the pause — and never over a newer row from
        // another device. A lock-screen, AirPods or CarPlay pause reaches `recordPause` through
        // `PlayerManager.pause()` (`handleRemotePause` → `onRemoteTransport`), so this tick is the
        // fallback only for a pause the engine makes without raising an event. The throttle is
        // consumed only by a write.
        // A position nobody has heard yet (a cold start still buffering) is not published at all.
        guard !audioManager.positionAwaitsObservation else {
            logger.debug("Progress row skipped for \(item.title) — nobody has heard \(pos)s yet")
            return
        }
        let timestamp: Int
        if audioManager.isPlaying {
            timestamp = Int(Date().timeIntervalSince1970)
        } else {
            guard let pausedStamp = progressActionTimestamp(item: item, position: pos) else { return }
            timestamp = pausedStamp
        }
        lastSyncTime = now
        
        let action = EpisodeAction(
            podcast: item.podcastUrl,
            episode: item.audioUrl,
            guid: item.id,
            action: "play",
            timestamp: timestamp,
            position: pos,
            started: 0,
            // The highest-frequency push there is (every 10–60s of playback), so
            // this is the value the server ends up storing in practice. It must be
            // the authoritative (larger) duration for the same reason the pause and
            // now-playing pushes are: a `total` shorter than the real audio lets the
            // pull side infer completion for a mid-episode position.
            total: Self.authoritativePushDuration(
                frozenSeconds: item.durationSeconds, liveSeconds: currentDuration
            ).map { Int($0) },
            device: InstallIdentity.installId
        )

        Task {
            await podcastManager.sendEpisodeAction(action)
        }
    }

    /// Force-save current position to local model, bypassing all throttles.
    /// Call on pause and app backgrounding to ensure no position data is lost.
    ///
    /// **0xDEAD10CC fix:** This method intentionally does NOT push to the server.
    /// The previous fire-and-forget `Task { sendEpisodeAction() }` outlived the
    /// background task assertion in the app's background handler, allowing a
    /// `modelContext.save()` to hold a SQLite file lock during suspension.
    /// The episode action is queued in the `actionMap` and flushed to disk by
    /// `forcePersistActionMap()` (called immediately after this method).
    /// Server push happens on next foreground sync.
    func forceSyncProgress() {
        guard let item = audioManager.currentItem else { return }
        guard !item.isPlaylistSegment else {
            // Still persist the queue — which, during a playlist, is the listener's
            // set-aside episode, never the moment.
            audioManager.persistQueueToDisk()
            return
        }
        let pos = Int(currentPosition)
        guard pos > 0 else { return }
        
        // Cancel any pending seek debounce — we're about to flush the position
        // immediately, so the stale debounce task would be a duplicate.
        seekSyncTask?.cancel()
        seekSyncTask = nil
        
        // Force-update QueueItem.positionSeconds immediately (no throttle)
        if var updated = audioManager.currentItem, updated.positionSeconds != pos {
            updated.positionSeconds = pos
            audioManager.currentItem = updated
        }
        
        // Force-update SwiftData Episode.listenedSeconds (no throttle)
        if let podcastManager, let episode = progressTarget(for: item, in: podcastManager) {
            podcastManager.recordEpisodeProgress(episode, position: pos)
        }
        // Flush dirty progress to disk immediately — bypasses the 60s throttle.
        // This is a critical save point: the app may be killed after backgrounding.
        podcastManager?.flushProgressToDisk()
        lastLocalSaveTime = progressClock()
        
        // Persist queue to disk immediately
        audioManager.persistQueueToDisk()
        
        // Queue the episode action for deferred server push (no Task spawned).
        // The actionMap is persisted by forcePersistActionMap() in the background
        // handler and pushed on the next foreground sync cycle. No row when nothing here
        // changed the position, when the episode was finished, or over a newer row from
        // another device — see `progressActionTimestamp`.
        guard let timestamp = progressActionTimestamp(item: item, position: pos) else { return }
        podcastManager?.queueEpisodeAction(EpisodeAction(
            podcast: item.podcastUrl,
            episode: item.audioUrl,
            guid: item.id,
            action: "play",
            timestamp: timestamp,
            position: pos,
            started: 0,
            total: Self.authoritativePushDuration(frozenSeconds: item.durationSeconds, liveSeconds: currentDuration).map { Int($0) },
            device: InstallIdentity.installId
        ))
    }
    
    /// The stamp for a progress row about `item` at `position`, or nil when no row may be
    /// filed. Used by the paused tick and by the pause/background flush.
    ///
    /// nil when:
    /// - the episode is finished (played, or its completion was just reported) — the finish
    ///   is the last word, and a position row after it would overwrite it;
    /// - nothing this launch touched playback (a restored, untouched item), or nobody has heard the
    ///   position yet (a cold start or a queue row's load before any audio);
    /// - the newest row is another device's and is at least as new as our last change —
    ///   stamping over it is how a paused YourPods buried another app's finish;
    /// - the newest row is ours at this same position — it has been published;
    /// - on a YourPods profile, the episode's latest state is a server row this device adopted and has not acted on since:
    ///   the row would only echo it, and bump its version under the device playing it. The Watch's
    ///   relay is not a server row, so its position still goes out; gPodder keeps no version, so its rows are unchanged.
    /// Otherwise the stamp is our last playback change (now, while playing), moved past our
    /// own newest row so it outranks it.
    func progressActionTimestamp(item: QueueItem, position: Int) -> Int? {
        if item.isPlayed || audioManager.completionAlreadyReported(for: item.id) { return nil }
        guard audioManager.playbackObservedThisLaunch, !audioManager.positionAwaitsObservation else { return nil }
        // The marker first: the profile lookup decodes the saved profiles, so it runs only while an adopt is waiting.
        if audioManager.serverAdoptAwaitsListener(for: item), settingsManager?.activeProfile?.profileType == .yourpodsPro {
            logger.debug("⟦claim-withheld⟧ progress row withheld for \(item.title): it would only echo the row adopted from the server")
            return nil
        }
        let stamp = Int(audioManager.playbackEventTimeForSync.timeIntervalSince1970)
        guard let newest = podcastManager?.episodeActionSync.newestPlayStateAction(guid: item.id, audioUrl: item.audioUrl) else {
            return stamp
        }
        if newest.device != InstallIdentity.installId {
            return newest.timestamp >= stamp ? nil : stamp
        }
        if newest.position == position { return nil }
        return max(stamp, newest.timestamp + 1)
    }

    // MARK: - Seek Sync
    
    private static let seekSyncDebounceInterval: TimeInterval = 1.5
    private var seekSyncTask: Task<Void, Never>?
    
    /// Seek and schedule a debounced server sync.
    /// Debounce (1.5s) prevents spam during scrubbing — only the final position syncs.
    func seekAndSync(to positionSeconds: Int) {
        let position = TimeInterval(positionSeconds)
        audioManager.seek(to: position)
        guard !isPlaylistPlaybackActive else { return }
        
        // Cancel any pending debounce — restart timer from the latest seek
        seekSyncTask?.cancel()
        seekSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.seekSyncDebounceInterval))
            guard !Task.isCancelled, let self else { return }
            
            guard let item = self.audioManager.currentItem,
                  let podcastManager = self.podcastManager else { return }
            
            let action = EpisodeAction(
                podcast: item.podcastUrl,
                episode: item.audioUrl,
                guid: item.id,
                action: "play",
                timestamp: Int(Date().timeIntervalSince1970),
                position: positionSeconds,
                started: 0,
                total: Self.authoritativePushDuration(
                    frozenSeconds: item.durationSeconds, liveSeconds: self.currentDuration
                ).map { Int($0) },
                device: InstallIdentity.installId
            )
            
            await podcastManager.sendEpisodeAction(action)
        }
    }
    
    // MARK: - Play Latest Episode (Siri / Watch)
    
    /// Finds a podcast by name and plays its most recent episode.
    func playLatest(podcastName: String) {
        guard let podcastManager else { return }
        
        let match = podcastManager.subscriptions.first {
            $0.title.localizedCaseInsensitiveContains(podcastName)
        }
        
        guard let podcast = match else {
            logger.warning("playLatest: no podcast matching '\(podcastName)'")
            return
        }
        
        let sorted = podcast.episodes.sorted(by: episodesByFeedOrder)
        guard let latest = sorted.first else {
            logger.warning("playLatest: no episodes for '\(podcast.title)'")
            return
        }
        
        logger.info("playLatest: playing '\(latest.title)' from '\(podcast.title)'")
        playEpisode(latest)
    }
    
    // MARK: - Update Progress (Watch sync)
    
    /// Applies a position update from the watch for a specific episode.
    ///
    /// - Parameter observedAt: when the WATCH observed this position (its `sentAt`),
    ///   not when the phone received it. `nil` from an older watch build that sends no
    ///   `sentAt` — then no observation instant is claimed at all. the sync contract.
    func updateProgress(episodeId: String, position: Int, observedAt: Date? = nil) {
        // (1) Always persist — forward-only so a stale/behind watch value never rewinds.
        //     This is what makes Watch→iPhone resume work even when the episode isn't loaded.
        podcastManager?.updateEpisodeProgressByGuid(episodeGuid: episodeId, position: position, forwardOnly: true)

        // (2) Live-adopt only when this episode is the loaded one and the watch is ahead.
        //
        // This used to be `audioManager.seek(to:)`, which was wrong twice over.
        //   • `seek` opens with `stampPlaybackEvent()`, promoting THIS device's event
        //     clock to the moment of RECEIPT. The position was observed on the watch;
        //     an echo sent while unreachable rides `transferUserInfo` (queued, never
        //     superseded), so receipt can be far later. A phone that played nothing
        //     could therefore outrank a genuinely newer position from another device.
        //   • `seek` is INERT with no AVPlayerItem loaded — a `currentItem` restored
        //     from disk at launch has no item until playback starts — so the watch's
        //     position was silently dropped while the clock was still promoted.
        // `adoptRemotePosition` is the existing remote-origin entry point and fixes
        // both: it writes `currentPosition` unconditionally and stamps the clock only
        // when handed a real observation instant.
        //
        // And like any other device's position it adopts only into an idle phone, and only
        // when it is newer than this device's last change. A queued echo delivered late must not
        // seek a phone that is playing or means to play, nor move the playhead and the event clock
        // back. An echo with no instant (an older watch build) keeps the idle adopt.
        guard let item = audioManager.currentItem, item.id == episodeId, position > Int(currentPosition) + 5 else { return }
        if let busy = loadedItemBusyReason {
            logger.info("Watch echo for \(item.title) not adopted — the phone is \(busy, privacy: .public); persisted only")
            return
        }
        if let observedAt,
           observedAt < audioManager.playbackEventTime.addingTimeInterval(-Double(SyncThresholds.remoteEventTimeSkewSeconds)) {
            logger.info("Watch echo for \(item.title) predates this device's last change — persisted only")
            return
        }
        audioManager.adoptWatchRelayedPosition(TimeInterval(position), eventTime: observedAt)
    }
    
    // MARK: - Pro Queue Sync

    /// How many pushed rows the last full queue sync judged silently dropped by the server: pushed, not held by the server
    /// at the pull, not in the push's answer, and not reported dropped. A test seam: the restore it drives is a no-op when
    /// the rows are still in Up Next.
    @ObservationIgnored private(set) var lastSilentlyDroppedRowCount = 0

    /// Full bidirectional queue sync: pull → merge → push → adopt.
    /// This is the correct cross-device sync flow.
    /// Returns any position conflicts for the `.ask` strategy.
    /// No-op for gPodder clients or Vault mode.
    @discardableResult
    func syncQueueWithServer(attempt: Int = 0) async -> [SyncConflict] {
        // A sync that returns before the check judged nothing.
        lastSilentlyDroppedRowCount = 0
        guard await awaitQueueForCurrentBinding() else { return [] }
        guard let syncClient else { return [] }
        // A 429's Retry-After is still running: the pull, the merge and the push all wait for it.
        if let remaining = podcastManager?.syncBackoff.remaining(), remaining > 0 {
            logger.info("Queue sync: paused \(Int(remaining.rounded(.up)))s more by a 429's Retry-After")
            return []
        }
        let profileID = settingsManager?.activeProfileId
        let account = settingsManager?.activeTierAccount
        let queueWritesWereBlocked = queueWritesBlocked
        guard await syncClient.supportsQueueSync,
              !Task.isCancelled, self.syncClient === syncClient,
              settingsManager?.activeProfileId == profileID,
              settingsManager?.activeTierAccount == account else { return [] }
        claimQueueSyncState()
        dropExpiredQueueRemovals()
        
        // Cancel any in-flight debounced push — we're about to do a full sync.
        // This prevents racing pushes where the debounced push and the sync's
        // Step 3 PUSH both call syncQueue() concurrently.
        if queuePushTaskOwner == nil || Self.queuePushOwner != queuePushTaskOwner {
            queuePushTask?.cancel()
        }
        queuePushTask = nil
        queuePushTaskOwner = nil
        isSyncingQueue = true
        defer { isSyncingQueue = false }
        
        let strategy = settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy
        var conflicts: [SyncConflict] = []
        
        // Track in-flight additions — items added to the queue during async
        // suspension points (network calls) that aren't in the server response.
        var inFlightAdds: [QueueItem] = []
        // Whether Up Next's shared rows were reordered while the push was in flight.
        var reorderedDuringPush = false

        // A sync that does not declare clip rows treats the local ones as invisible. It merges, pushes and
        // adopts without them, and puts each back at its place with `mergedUpNextOrder`, as in-flight adds are.
        // (A real undeclared server returns none; if one returns a clip row anyway, that row merges as a shared one.)
        // The rows are read from the live queue at each commit, so one the listener removed meanwhile stays gone.
        //
        // `declared` is the pull's: a sync declares when the switch and the store agree. The push declares only with a
        // base version (a declaring push replaces the server's clip rows, and one with no base version replaces
        // unconditionally), so `clipRowsAreDeclared` follows the step in progress and drops to false for an undeclared push.
        let declared = queueSyncDeclaresClips
        var clipRowsAreDeclared = declared
        func restoringHeldClipRows(_ adopted: [QueueItem]) -> [QueueItem] {
            let result = Self.restoringHeldClipRows(adopted, live: audioManager.queue, declared: clipRowsAreDeclared)
            if result.held > 0 {
                logger.info("⟦CLIPROW⟧ undeclared sync: kept \(result.held) local clip rows out of the sync and put them back")
            }
            return result.rows
        }
        var pushSent = false
        
        do {
            // A one-use proof must precede PULL: an early completed add is already
            // shared membership in that response, so ordinary merge would move the drop.
            // A remembered free verdict must still allow the authoritative recovery PULL.
            var provenAddVersion: Int64?
            var provenAddedURLs: Set<String> = []
            if queueWritesBlocked {
                episodeAddAcknowledgements.removeAll()
            } else if !episodeAddAcknowledgements.isEmpty || !playlistLaneWriteIDs.isEmpty {
                guard let fence = await waitForRelistenWritesBeforeQueuePush(client: syncClient,
                    profileID: profileID, account: account, playlistAdds: .skipQueueStep) else { return conflicts }
                provenAddVersion = fence.adoptedVersion
                provenAddedURLs = fence.addedEpisodeURLs
            }
            // Step 1: PULL — get the server's current queue + version
            let pullResult = try await syncClient.getQueueWithVersion(declaration: declared ? .declared : nil)
            guard !Task.isCancelled, self.syncClient === syncClient,
                  settingsManager?.activeProfileId == profileID,
                  settingsManager?.activeTierAccount == account,
                  !queueWritesBlocked || queueWritesWereBlocked else { return conflicts }
            let pulledServerItems = pullResult.items
            let preserveProvenLocalOrder = provenAddVersion != nil
                && provenAddVersion == lastKnownQueueVersion
                && provenAddVersion == pullResult.version && !queueWritesBlocked
            lastKnownQueueVersion = pullResult.version
            // This pull showed the clip rows iff it asked for them; the rows it showed that this build cannot draw are carried.
            versionClipProof = declared ? .proven(carried: Self.carriedClipRows(in: pulledServerItems)) : .unproven
            // This is the ONLY place that flips this true — a successful
            // pull, regardless of the version it returned (a genuinely empty
            // account can pull successfully and still get no version back).
            // `pushQueueToProServer()` refuses to send `baseVersion: nil` until
            // this is true, because the server treats nil as an
            // unconditional DELETE-then-INSERT.
            hasCompletedInitialQueuePull = true
            // A queue read the server allowed is itself a Pro verdict.
            settingsManager?.recordProVerdict(isPro: true)
            logger.info("Queue sync: pulled \(pulledServerItems.count) items from server (version=\(pullResult.version.map(String.init) ?? "nil"))")
            for (i, si) in pulledServerItems.enumerated() {
                logger.info("  PULL[\(i)]: \(si.title ?? "nil") guid=\(si.episodeGuid ?? "nil") url=\(si.episodeUrl.prefix(60))")
            }
            
            // Step 2: MERGE — every episode keeps its place (`mergedUpNextOrder`)
            let currentId = audioManager.currentItem?.id
            // A local clip row the server does not hold is held aside. One it does hold is a shared row
            // like any other, so the server's copy and the local twin merge as an episode row and its twin do.
            let pulledRowKeys = Set(pulledServerItems.map { QueueRowKey.of($0) })
            let localItems = declared ? audioManager.queue
                : audioManager.queue.filter { !$0.isClipRow || pulledRowKeys.contains(QueueRowKey.of($0)) }
            let liveLocalURLs = Set(localItems.map(\.audioUrl))
            // A proven own add can have completed before a subsequent local removal.
            // Exclude only those own URLs from merge, retaining every other server-new
            // item. The raw pull above remains the honest server signature/version.
            let provenFiltered = preserveProvenLocalOrder ? pulledServerItems.filter {
                !provenAddedURLs.contains($0.episodeUrl) || liveLocalURLs.contains($0.episodeUrl)
            } : pulledServerItems
            // Item 7: a row the listener removed, and no confirmed push has carried yet, is not a server row to this merge.
            // Only the merge sees the filtered rows. The raw pull stays the server's truth for the version, the clip proof, the
            // carried rows and the push-skip compare (`pulledInOrder`): a compare against the filtered rows would call a
            // held row "merged equals pulled" and never push its removal.
            let holdout = queueRemovalHoldout
            let unheld = holdout.excludingHeld(provenFiltered, live: audioManager.queue)
            if unheld.held > 0 { logger.info("⟦HOLDOUT⟧ kept \(unheld.held) removed row(s) out of the pull") }
            let serverItems = unheld.kept
            
            // Fresh device detection.
            // If local queue is empty AND no currentItem, this is a new device.
            // Adopt the server queue wholesale — don't merge or push back.
            // This prevents auto-queued episodes (from processNewEpisodes) from
            // flooding the server with 1,400+ items.
            // A device whose Up Next is empty because the listener removed its last row is not new: it takes the merge path,
            // which pushes the removal.
            let isFreshDevice = localItems.isEmpty && currentId == nil && !preserveProvenLocalOrder && holdout.isEmpty
            if isFreshDevice && !serverItems.isEmpty {
                let sorted = serverItems.sorted { $0.sortOrder < $1.sortOrder }
                logger.info("Queue sync: fresh device detected — adopting \(sorted.count) items from server")

                // Sync contract: the queue is Up Next ONLY. Restore the
                // now-playing episode from the authoritative playback channel
                // (/playback/current) — NEVER from the queue. A sortOrder-0 item is a
                // valid Up Next position (web "add to top of queue" inserts there via
                // the server's AddToQueue/addToTop), so it must not be mistaken for
                // the now-playing episode. Restoring here also preserves cross-device
                // handoff on a fresh device that is not coming through login.
                await restoreNowPlayingFromProServer()
                guard !Task.isCancelled, self.syncClient === syncClient,
                      settingsManager?.activeProfileId == profileID,
                      settingsManager?.activeTierAccount == account,
                      !queueWritesBlocked else { return conflicts }
                let nowPlayingId = audioManager.currentItem?.id

                // Adopt every server item as Up Next, minus (a) the now-playing
                // episode if a (legacy) client also left it in the queue, and
                // (b) episodes already played locally — a played episode does not
                // belong in Up Next (mirrors the non-fresh adopt's played filter).
                let localEpisodesForFresh = buildLocalEpisodeLookup(for: sorted)
                var adoptedKeys = Set<String>()
                let queueItems: [QueueItem] = sorted.compactMap { syncItem in
                    guard let item = buildQueueItemFromSyncItem(syncItem) else { return nil }
                    // Two rows with one clip id are one row: the first in server order.
                    guard adoptedKeys.insert(QueueRowKey.of(item)).inserted else { return nil }
                    if let nowPlayingId, item.id == nowPlayingId { return nil }
                    // A clip of a played episode is still a clip the listener queued: only an episode row is
                    // filtered by the episode's played state.
                    if !item.isClipRow, let localEp = localEpisodesForFresh[syncItem], localEp.isPlayed {
                        logger.info("Queue sync: fresh adopt skipping played episode: \(item.title)")
                        return nil
                    }
                    return item
                }
                audioManager.replaceQueue(restoringHeldClipRows(queueItems))
                // The server's order, adopted: not a reorder made here.
                sharedOrderBaseline = queueItems.map { QueueRowKey.of($0) }
                logger.info("Queue sync: fresh device adopted \(queueItems.count) Up Next items")

                return conflicts
            }
            
            // Build a map of server items by guid for position lookup
            var serverPositionMap: [String: Double] = [:]
            var serverMetadataMap: [String: QueueSyncItem] = [:]
            for item in serverItems {
                let rowKey = QueueRowKey.of(item)
                if let pos = item.positionSec {
                    serverPositionMap[rowKey] = pos
                }
                serverMetadataMap[rowKey] = item
            }
            
            // Build a set of local episode identifiers for dedup
            var localIds = Set<String>()
            for item in localItems {
                localIds.insert(item.id)
            }
            if let currentId {
                localIds.insert(currentId)
            }
            
            // Step 1.5: GUID-aware pruning
            // Only prune items that were in the PREVIOUS sync's server response
            // but are now absent — they were removed/completed on another device.
            // Items the server has never seen (locally added since last sync)
            // are preserved until the push in Step 3 uploads them.
            //
            // Bug fix: The old logic pruned ALL items not on the current server
            // response, which killed locally-added items before their push landed.
            let serverGuids = Set(serverItems.map { QueueRowKey.of($0) })
            let hasCompletedQueueSync = UserDefaults.standard.bool(forKey: "proQueueSyncCompleted")
            let previousServerGuids = Set(UserDefaults.standard.stringArray(forKey: Self.proQueueSyncServerGuidsKey) ?? [])
            
            var prunedLocalItems = localItems
            if hasCompletedQueueSync && !isFreshDevice && !previousServerGuids.isEmpty {
                // "Stale" = was on the server last time, but is NOT on the server now.
                // These were removed/completed on another device.
                let removedFromServer = previousServerGuids.subtracting(serverGuids)
                let staleItems = localItems.filter { removedFromServer.contains($0.id) }
                if !staleItems.isEmpty {
                    prunedLocalItems = localItems.filter { !removedFromServer.contains($0.id) }
                    logger.info("Queue sync: pruned \(staleItems.count) stale local items (removed from server since last sync)")
                    audioManager.replaceQueue(restoringHeldClipRows(prunedLocalItems))
                    
                    // Update localIds after pruning
                    localIds = Set(prunedLocalItems.map(\.id))
                    if let currentId {
                        localIds.insert(currentId)
                    }
                }
            }
            
            // Step 2a: Reconcile positions for SHARED items (exist in both local and server)
            // Track conflicted items' server positions for the push step
            var conflictedServerPositions: [String: Double] = [:]
            var reconciledQueue: [QueueItem] = []
            // One bounded lookup of the followed episodes the server rows name, for both steps: the device's side of a shared row
            // here (`devicePosition`), and the metadata and played filter of a server-new row in Step 2b. A row resolves the
            // same way whichever rows the lookup was built for, and nothing writes the store in between.
            let localEpisodes = buildLocalEpisodeLookup(for: serverItems)
            for item in prunedLocalItems {
                // A clip row has no episode position to reconcile: it raises no conflict and takes no server
                // position, whatever a server row holds under its id.
                if item.isClipRow {
                    reconciledQueue.append(item)
                    continue
                }
                let serverPos = serverPositionMap[item.id]
                let episode = serverMetadataMap[item.id].flatMap { localEpisodes[$0] }
                let localPos = Self.devicePosition(rowSeconds: item.positionSeconds,
                                                   episodeSeconds: episode?.listenedSeconds,
                                                   episodeIsPlayed: episode?.isPlayed ?? false,
                                                   serverSeconds: serverPos.flatMap(Self.wireSeconds))
                if let episode, episode.listenedSeconds != item.positionSeconds, localPos == item.positionSeconds {
                    logger.debug("Queue sync: \(item.title) Up Next row \(item.positionSeconds)s stands beside its episode \(episode.listenedSeconds)s (played \(episode.isPlayed), server \(serverPos.flatMap(Self.wireSeconds).map(String.init) ?? "none")): agrees with the server, episode at 0 or played, or within \(SyncThresholds.reconcilePositionGapSeconds)s")
                }
                if localPos != item.positionSeconds {
                    logger.info("Queue sync: \(item.title) Up Next row held \(item.positionSeconds)s, its episode \(localPos)s — the episode's is the device's position")
                }

                var resolvedPosition = localPos
                
                // A server position that is not a usable number of seconds is no position: the local one stands.
                if let serverPosition = serverPos, let serverPosInt = Self.wireSeconds(serverPosition) {
                    
                    switch strategy {
                    case .serverWins:
                        // Always adopt server position
                        resolvedPosition = serverPosInt
                    case .deviceWins:
                        // Keep local position (already set)
                        break
                    case .ask:
                        // If both have non-zero positions that differ, generate a conflict
                        if localPos > 0 && serverPosInt > 0 && abs(localPos - serverPosInt) > SyncThresholds.reconcilePositionGapSeconds {
                            let serverItem = serverMetadataMap[item.id]
                            conflicts.append(SyncConflict(
                                episodeGuid: item.id,
                                episodeTitle: item.title,
                                podcastTitle: item.podcastTitle,
                                podcastUrl: item.podcastUrl,
                                artworkUrl: item.artworkUrl,
                                audioUrl: item.audioUrl,
                                localPosition: localPos,
                                serverPosition: serverPosInt,
                                serverTimestamp: 0,
                                totalDuration: item.durationSeconds ?? Self.wireSeconds(serverItem?.durationSec),
                                occurrenceCount: 1
                            ))
                            // Track server position so the push preserves it
                            conflictedServerPositions[item.id] = serverPosition
                            // Keep local position for now — conflict wizard will resolve
                        } else if localPos == 0 {
                            // Never played locally — silently adopt server
                            resolvedPosition = serverPosInt
                        }
                        // If server is 0, keep local
                    }
                }
                
                // Create updated item with reconciled position.
                // Copy-and-mutate, NOT a fresh QueueItem: this item IS the local
                // twin, so rebuilding it through the memberwise initializer drops
                // every field that initializer's call site doesn't list —
                // privacyMode (which nothing re-resolves at play time), chapters,
                // transcript, skip/speed, artwork fallback, download path and feed
                // credentials. Mutating the copy cannot lose a field, now or after
                // some later field is added to QueueItem.
                // Against the row's own value, not `localPos`: a device position read from the episode is written back too.
                if resolvedPosition != item.positionSeconds {
                    var updated = item
                    updated.positionSeconds = resolvedPosition
                    reconciledQueue.append(updated)
                } else {
                    reconciledQueue.append(item)
                }
            }
            
            // Step 2b: Find server items NOT already in the local queue
            let newFromServer = serverItems
                .filter { item in
                    let rowKey = QueueRowKey.of(item)
                    return !localIds.contains(rowKey) && rowKey != currentId
                }

            // `localEpisodes` (built before Step 2a over every server row) gives the metadata enrichment

            // Convert server-new items to QueueItems and append to local queue
            // Filter out episodes that are marked as played locally — they were
            // removed from the queue on this device and should not be re-added.
            let newQueueItems: [QueueItem] = newFromServer.compactMap { syncItem in
                // `guid` names the EPISODE (its local row, its metadata); `rowKey` names the Up Next ROW. They
                // differ on a clip row, which shares its episode's audio but is a row of its own.
                let guid = syncItem.episodeGuid ?? syncItem.episodeUrl
                let rowKey = QueueRowKey.of(syncItem)
                guard case .keep(let clip) = syncRowClip(syncItem) else { return nil }
                
                // Skip episodes that are already played locally (a clip row is not filtered by that)
                if clip == nil, let local = localEpisodes[syncItem], local.isPlayed {
                    logger.info("Queue sync: skipping played episode from server: \(syncItem.title ?? guid)")
                    return nil
                }
                
                // A server-new row has no local place to keep: an unusable position starts it where an absent one does.
                let serverPos = Self.wireSeconds(syncItem.positionSec) ?? 0
                
                // Try local episode first (has richest metadata).
                // These items are server-new by construction (filtered on
                // !localIds.contains), so there is no local twin — the per-item
                // fields come from the local Episode / podcast settings instead.
                if let local = localEpisodes[syncItem] {
                    let rebuilt = QueueItem(
                        id: rowKey,
                        title: local.title,
                        podcastTitle: local.podcast?.title ?? syncItem.podcastTitle ?? "",
                        audioUrl: local.audioUrl ?? syncItem.episodeUrl,
                        artworkUrl: local.imageUrl ?? local.podcast?.logoUrl ?? syncItem.artworkUrl,
                        durationSeconds: local.durationSeconds ?? Self.wireSeconds(syncItem.durationSec),
                        positionSeconds: serverPos,
                        podcastUrl: syncItem.podcastUrl,
                        pubDate: local.pubDate,
                        podcastAuthor: local.podcast?.author,
                        episodeDescription: local.episodeDescription,
                        queueClip: clip
                    )
                    return mergePreservingLocalFields(rebuilt, localTwin: nil, episode: local)
                }

                // Fall back to server-provided metadata
                let rebuilt = QueueItem(
                    id: rowKey,
                    title: syncItem.title ?? "Unknown Episode",
                    podcastTitle: syncItem.podcastTitle ?? "",
                    audioUrl: syncItem.episodeUrl,
                    artworkUrl: syncItem.artworkUrl,
                    durationSeconds: Self.wireSeconds(syncItem.durationSec),
                    positionSeconds: serverPos,
                    podcastUrl: syncItem.podcastUrl,
                    pubDate: nil,
                    queueClip: clip
                )
                return mergePreservingLocalFields(rebuilt, localTwin: nil, episode: nil)
            }

            // Order the reconciled local items and the server-new ones together: shared
            // episodes in the server's array order (never its `sortOrder` integers), each
            // one-sided episode where its own side put it (`mergedUpNextOrder`).
            var itemsById: [String: QueueItem] = [:]
            for item in reconciledQueue + newQueueItems where itemsById[item.id] == nil {
                itemsById[item.id] = item
            }
            let serverOrder = serverItems
                .map { QueueRowKey.of($0) }
                .filter { itemsById[$0] != nil }
            let localOrder = reconciledQueue.map(\.id)
            // Only the exact proven run may use local shared-item placement. Metadata,
            // position reconciliation, pruning and one-sided membership stay unchanged.
            // A reorder made here since this device last took or gave the server's order (one the 2 s debounced push
            // never carried, because this sync cancelled it) keeps this device's order for the shared rows too.
            // With no baseline in memory (after a launch or a switch) the server's order wins, as before.
            let localReordered = Self.sharedOrderMoved(local: localOrder, confirmed: sharedOrderBaseline)
            let mergedOrder = Self.mergedUpNextOrder(local: localOrder, server: serverOrder,
                preferLocalSharedOrder: preserveProvenLocalOrder || localReordered)
            let mergedQueue = mergedOrder.compactMap { itemsById[$0] }
            audioManager.replaceQueue(restoringHeldClipRows(mergedQueue))
            // The server's order, taken: a 409 retry or a failed push must not later read it as a reorder made here.
            if !(preserveProvenLocalOrder || localReordered) { sharedOrderBaseline = mergedOrder }
            logger.info("Queue sync: merged \(reconciledQueue.count) local and \(newQueueItems.count) new-from-server items")
            for (i, mi) in mergedQueue.enumerated() {
                logger.info("  MERGED[\(i)]: \(mi.title) id=\(mi.id.prefix(40))")
            }

            // A drop during the pull delegates its upload to this existing Step 3.
            // Settle additive relistens before building the live canonical payload.
            guard await waitForRelistenWritesBeforeQueuePush(client: syncClient,
                profileID: profileID, account: account, playlistAdds: .skipQueueStep) != nil else { return conflicts }

            // Step 3: PUSH — send the merged Up Next queue to server.
            // Sync contract: the now-playing item is NOT part of the
            // queue — it syncs via the playback channel (playback_states.now_playing).
            // Push Up Next only, 1-based; sortOrder 0 is reserved for legacy leaks.
            let pushQueueCount = audioManager.queue.count
            let pushCurrentTitle = audioManager.currentItem?.title ?? "nil"
            logger.info("Queue sync PUSH: audioManager.queue has \(pushQueueCount) items, currentItem=\(pushCurrentTitle)")
            // Send the base version for CAS. On the final allowed attempt force baseVersion=nil
            // (unconditional) so the retry can't loop.
            let pushBaseVersion = attempt < Self.maxQueueSyncRetries ? lastKnownQueueVersion : nil
            // A push declares clip rows only with a base version. Without one it is undeclared, and so is everything after
            // it in this sync: it sends no clip row, and the adopt below puts the local ones back.
            let pushDeclared = declared && pushBaseVersion != nil
            clipRowsAreDeclared = pushDeclared
            if declared && !pushDeclared {
                let held = audioManager.queue.filter(\.isClipRow).count
                if held > 0 { logger.info("⟦CLIPROW⟧ undeclared push (no base version, attempt \(attempt)): left \(held) local clip rows out of the push") }
            }
            // For conflicted items, push the SERVER position to preserve server state until the user resolves
            // the conflict. One row per `QueueRowKey.Wire`; clip rows only when declared.
            let builtAt = queueRemovalStamp()
            let syncItems = Self.pushItems(for: audioManager.queue, declared: pushDeclared,
                                           serverPositions: conflictedServerPositions, carried: carriedClipRows)
            logger.info("Queue sync PUSH: built \(syncItems.count) syncItems")
            for (i, si) in syncItems.enumerated() {
                logger.info("  PUSH[\(i)]: \(si.title ?? "nil") guid=\(si.episodeGuid ?? "nil") sortOrder=\(si.sortOrder) url=\(si.episodeUrl)")
            }
            
            // The server caps at 200 items — truncate locally
            // to avoid server-side silent truncation and sync loops.
            let truncated = Array(syncItems.prefix(Self.maxQueueSyncItems))
            if syncItems.count > Self.maxQueueSyncItems {
                logger.warning("Queue sync: truncated \(syncItems.count) → \(truncated.count) items (API limit)")
            }
            
            // Snapshot the queue BEFORE the push await — any items added to the
            // queue during this await are "in-flight" and will be lost when
            // Step 4 ADOPT replaces the queue with the server response.
            let prePushQueueIds = Set(audioManager.queue.map(\.id))
            
            let pushSignature = Self.queueSignature(truncated)
            // The server's ARRAY order, never re-sorted by `sortOrder` — the same
            // canonical order Step 2's reconcile and Step 4's ADOPT trust.
            let pulledInOrder = pulledServerItems
            let syncResult: QueueSyncResult
            if pushSignature == Self.queueSignature(pulledInOrder),
               pushSignature == lastConfirmedQueueSignature {
                // The server holds exactly this queue, and held it after this device's
                // last confirmed sync too — adopting what was pulled is the same result
                // without bumping the version for everyone. The first sync after launch
                // or a profile switch always pushes (nothing confirmed yet).
                logger.info("Queue sync: merged queue equals the pulled server queue (\(truncated.count) items) — push skipped")
                // The pull made moments ago shows the server holds exactly this payload, so it carries every removal in it.
                retireQueueRemovals(afterConfirmedPush: truncated, builtAt: builtAt, declared: pushDeclared)
                syncResult = QueueSyncResult(items: pulledInOrder, droppedItems: [])
            } else {
                logger.info("Queue sync: pushing \(truncated.count) items to server (from \(pushQueueCount) queued, baseVersion=\(pushBaseVersion.map(String.init) ?? "nil"), attempt=\(attempt))")
                syncResult = try await syncClient.syncQueue(items: truncated, baseVersion: pushBaseVersion,
                                                            declaration: pushDeclared ? .declared : nil)
                guard queuePushIsCurrent(client: syncClient, profileID: profileID, account: account)
                else { return conflicts }
                pushSent = true
                retireQueueRemovals(afterConfirmedPush: truncated, builtAt: builtAt, declared: pushDeclared)
            }
            lastConfirmedQueueSignature = pushSignature
            sharedOrderBaseline = truncated.map { QueueRowKey.of($0) }
            if let v = syncResult.version {
                lastKnownQueueVersion = v
                // A declared push's response shows the clip rows (and what is carried); an undeclared one shows none.
                // A 200 with no `queue` (the read-back failed) showed no clip row, so it proves nothing.
                versionClipProof = pushDeclared && syncResult.queueShown
                    ? .proven(carried: Self.carriedClipRows(in: syncResult.items)) : .unproven
            }
            // A 200 with no `queue` (the write committed, the read-back failed) shows nothing: adopt the pushed rows as the best
            // local answer, never the empty stand-in; the reset proof makes the next full sync pull the truth. `queue: []` is a
            // real answer and is adopted as is.
            let responseItems = syncResult.queueShown ? syncResult.items : truncated
            let droppedItemsFromServer = syncResult.droppedItems
            logger.info("Queue sync: pushed \(truncated.count) items, got \(responseItems.count) back (explicitly dropped \(droppedItemsFromServer.count))")
            for (i, ri) in responseItems.enumerated() {
                logger.info("  RESPONSE[\(i)]: \(ri.title ?? "nil") guid=\(ri.episodeGuid ?? "nil") sortOrder=\(ri.sortOrder)")
            }
            
            // Detect items added locally while the push was in flight.
            // These items are NOT in the server response (the server only knows
            // about what was pushed). We must preserve them after adopt.
            let currentQueueAfterPush = audioManager.queue
            inFlightAdds = currentQueueAfterPush.filter { !prePushQueueIds.contains($0.id) }
            if !inFlightAdds.isEmpty {
                logger.info("Queue sync: detected \(inFlightAdds.count) items added during push — will preserve")
            }
            // A reorder made while the push was on the wire: the adopt below would overwrite it, and nothing else carries it.
            reorderedDuringPush = Self.sharedOrderMoved(local: currentQueueAfterPush.map { QueueRowKey.of($0) },
                                                        confirmed: truncated.map { QueueRowKey.of($0) })
            if reorderedDuringPush {
                logger.info("Queue sync: Up Next was reordered during the push — will keep that order and push it")
            }
            
            // Step 4: ADOPT — use the server's response as the final queue
            // Trust the server response array order as canonical — do NOT re-sort
            // by sortOrder integers (which may be stale or broken on the server).
            
            // Item 7: the response carries what the payload carried, so a row the listener removed while the push was in
            // flight is in it and must not come back. This also covers the stand-in (`truncated`) of a 200 with no `queue`.
            let adoptable = queueRemovalHoldout.excludingHeld(responseItems, live: currentQueueAfterPush)
            if adoptable.held > 0 { logger.info("⟦HOLDOUT⟧ kept \(adoptable.held) removed row(s) out of the adopt") }
            var seenAdoptedIds = Set<String>()
            let responseFiltered = adoptable.kept
                .filter { QueueRowKey.of($0) != currentId }
                .filter { item in
                    let rowKey = QueueRowKey.of(item)
                    if seenAdoptedIds.contains(rowKey) { return false }
                    seenAdoptedIds.insert(rowKey)
                    return true
                }
            
            let localEpisodesForResponse = buildLocalEpisodeLookup(for: responseFiltered)
            
            // Build a set of GUIDs we explicitly pushed so we can trust them in ADOPT
            let adoptPushedGuids = Set(truncated.map { QueueRowKey.of($0) })
            
            let adoptedQueue: [QueueItem] = responseFiltered.compactMap { syncItem in
                // `guid` names the episode, `rowKey` the Up Next row (they differ on a clip row).
                let guid = syncItem.episodeGuid ?? syncItem.episodeUrl
                let rowKey = QueueRowKey.of(syncItem)
                guard case .keep(let clip) = syncRowClip(syncItem) else { return nil }
                
                // Only filter played episodes that we did NOT push. If we pushed it,
                // the user intentionally has it in their queue (e.g., they marked it
                // as unplayed and re-added it). The episode action sync may have
                // re-marked it as played from stale server data — don't trust that.
                // A clip row is never filtered by its episode's played state.
                if clip == nil, !adoptPushedGuids.contains(rowKey),
                   let localEp = localEpisodesForResponse[syncItem], localEp.isPlayed {
                    logger.info("Queue sync adopt: skipping played episode (not in push): \(syncItem.title ?? guid)")
                    return nil
                }
                
                // Use the reconciled local queue for position lookup
                let localItem = audioManager.queue.first { QueueRowKey.of($0) == rowKey }
                // Absent reads 0, as before. Unusable is no position: the local place stands under every strategy.
                let serverPos = syncItem.positionSec == nil ? 0
                    : Self.wireSeconds(syncItem.positionSec) ?? localItem?.positionSeconds ?? 0
                // A pushed clip row carries its id alone, so a queue-less answer cannot rebuild the clip: keep the local one.
                let adoptedClip: QueueClip?
                if clip != nil, !syncResult.queueShown {
                    guard let localClip = localItem?.queueClip else { return nil }
                    adoptedClip = localClip
                } else {
                    adoptedClip = clip
                }
                let resolvedPosition: Int
                
                switch strategy {
                case _ where clip != nil:
                    // A clip row has no episode position: the server's row holds none, and a zero must not reset the local one.
                    resolvedPosition = localItem?.positionSeconds ?? 0
                case .serverWins:
                    resolvedPosition = serverPos
                case .deviceWins:
                    if let localPos = localItem?.positionSeconds, localPos > 0 {
                        resolvedPosition = localPos
                    } else {
                        resolvedPosition = serverPos
                    }
                case .ask:
                    // For .ask, use the already-reconciled local position (from Step 2a)
                    // The conflict wizard will update later if the user chooses server
                    if let localPos = localItem?.positionSeconds, localPos > 0 {
                        resolvedPosition = localPos
                    } else {
                        resolvedPosition = serverPos
                    }
                }
                
                if let local = localEpisodesForResponse[syncItem] {
                    let rebuilt = QueueItem(
                        id: rowKey,
                        title: local.title,
                        podcastTitle: local.podcast?.title ?? syncItem.podcastTitle ?? "",
                        audioUrl: local.audioUrl ?? syncItem.episodeUrl,
                        artworkUrl: local.imageUrl ?? local.podcast?.logoUrl ?? syncItem.artworkUrl,
                        durationSeconds: local.durationSeconds ?? Self.wireSeconds(syncItem.durationSec),
                        positionSeconds: resolvedPosition,
                        podcastUrl: syncItem.podcastUrl,
                        pubDate: local.pubDate,
                        podcastAuthor: local.podcast?.author,
                        episodeDescription: local.episodeDescription,
                        queueClip: adoptedClip
                    )
                    return mergePreservingLocalFields(rebuilt, localTwin: localItem, episode: local)
                }

                let rebuilt = QueueItem(
                    id: rowKey,
                    title: syncItem.title ?? localItem?.title ?? "Unknown Episode",
                    podcastTitle: syncItem.podcastTitle ?? localItem?.podcastTitle ?? "",
                    audioUrl: syncItem.episodeUrl,
                    artworkUrl: syncItem.artworkUrl ?? localItem?.artworkUrl,
                    durationSeconds: Self.wireSeconds(syncItem.durationSec) ?? localItem?.durationSeconds,
                    positionSeconds: resolvedPosition,
                    podcastUrl: syncItem.podcastUrl,
                    pubDate: localItem?.pubDate,
                    queueClip: adoptedClip
                )
                return mergePreservingLocalFields(rebuilt, localTwin: localItem, episode: nil)
            }
            
            let finalQueue = restoringHeldClipRows(adoptedQueue)
            logger.info("Queue sync ADOPT: finalQueue has \(finalQueue.count) items (from \(responseFiltered.count) responseFiltered)")
            for (i, fq) in finalQueue.enumerated() {
                logger.info("  ADOPT[\(i)]: \(fq.title) id=\(fq.id.prefix(40))")
            }
            audioManager.replaceQueue(finalQueue)
            logger.info("Queue sync: adopted \(finalQueue.count) items from server response")
            
            // Put back items that were added locally during the push await, where they
            // were put (a Play Next goes back to the top, not the bottom). They were never
            // part of the push payload, so they aren't in the server response. They'll be
            // pushed on the next debounced push.
            if !inFlightAdds.isEmpty || reorderedDuringPush {
                let adoptedIds = Set(finalQueue.map(\.id))
                let nowPlayingId = audioManager.currentItem?.id
                let stillMissing = inFlightAdds.filter { !adoptedIds.contains($0.id) && $0.id != nowPlayingId }
                if !stillMissing.isEmpty || reorderedDuringPush {
                    let missingIds = Set(stillMissing.map(\.id))
                    var itemsById: [String: QueueItem] = [:]
                    for item in finalQueue + stillMissing where itemsById[item.id] == nil {
                        itemsById[item.id] = item
                    }
                    let localOrder = currentQueueAfterPush.map(\.id)
                        .filter { adoptedIds.contains($0) || missingIds.contains($0) }
                    let placed = Self.mergedUpNextOrder(local: localOrder, server: finalQueue.map(\.id),
                                                        preferLocalSharedOrder: reorderedDuringPush)
                        .compactMap { itemsById[$0] }
                    audioManager.replaceQueue(placed)
                    logger.info("Queue sync: put back \(stillMissing.count) in-flight items after adopt (reordered: \(reorderedDuringPush))")
                }
            }
            
            // Process items explicitly dropped by the server
            var droppedClipRows: [(episodeUrl: String, clipId: String)] = []
            for dropped in droppedItemsFromServer {
                if dropped.reason == "web_deleted" {
                    logger.info("Queue sync: item deleted via web, dropping locally: \(dropped.title ?? "")")
                } else if dropped.reason == "capped" {
                    logger.warning("Queue sync: server capped queue at 200 items, dropping locally: \(dropped.title ?? "")")
                } else if dropped.reason == SyncRowIndex.clipNotFound {
                    // Names the url of the clip rows it could not find, never an episode row or a clip id.
                    logger.info("⟦CLIPROW⟧ server could not find a clip of \(dropped.episodeUrl.prefix(60)): the unreturned clip rows of that url are dropped")
                    // A saved list holding this clip is read again; an entry that names no clip names no list row.
                    if let clipId = dropped.clipId { droppedClipRows.append((episodeUrl: dropped.episodeUrl, clipId: clipId)) }
                } else {
                    logger.info("Queue sync: server dropped item (\(dropped.reason)), dropping locally: \(dropped.title ?? "")")
                }
            }
            if !droppedClipRows.isEmpty { onClipRowsDropped?(droppedClipRows) }
            
            // Detect items we PUSHED but the server did NOT return AND did not report as explicitly dropped.
            // This happens when the server silently drops items (e.g., unique
            // constraint violation, INSERT failure, or server-side bug).
            // Preserve the local queue items so they aren't lost — the next
            // debounced push will retry sending them to the server.
            // Rows are named by `QueueRowKey` (a clip row by its clip id, never by the url it shares with its
            // episode), and only rows actually pushed are candidates: a clip row held aside never was.
            let pushedRows = SyncRowIndex(truncated)
            let explicitlyDroppedRows = SyncRowIndex(dropped: droppedItemsFromServer)
            // Two checks. A row the server held at the pull is no candidate: the answer's `queue` is the membership truth
            // for it, so its absence is adopted, not restored. A row the push carried for the first
            // time is judged on the push's answer: it was returned when the answer holds that very row (the pull before the
            // push never could, which logged every first push as "silently dropped"). The answer is matched by row key, not
            // by url: a second guid that shares a deduplicated url is not in the answer under its own key, and this restore
            // is what keeps it in Up Next.
            let serverHeldRows = SyncRowIndex(serverItems)
            let serverReturnedRowKeys = Set(responseItems.map { QueueRowKey.of($0) })

            let silentlyDroppedItems = currentQueueAfterPush.filter { item in
                if !pushedRows.names(item) { return false }
                if serverHeldRows.names(item) { return false }

                // If the server returned it, it wasn't SILENTLY dropped by the server.
                // We might have chosen not to adopt it locally (e.g. because it is played),
                // but the server did its job.
                if serverReturnedRowKeys.contains(QueueRowKey.of(item)) { return false }

                if explicitlyDroppedRows.names(item) { return false }
                
                return item.id != currentId  // Don't re-add current item
            }
            lastSilentlyDroppedRowCount = silentlyDroppedItems.count

            if !silentlyDroppedItems.isEmpty {
                // Back where they were, like the in-flight adds above — appending moved a
                // dropped Play Next to the bottom, and the next push sent that order.
                let queueNow = audioManager.queue
                let presentIds = Set(queueNow.map(\.id))
                let restore = silentlyDroppedItems.filter { !presentIds.contains($0.id) }
                if !restore.isEmpty {
                    let restoreIds = Set(restore.map(\.id))
                    var itemsById: [String: QueueItem] = [:]
                    for item in queueNow + restore where itemsById[item.id] == nil { itemsById[item.id] = item }
                    let localOrder = currentQueueAfterPush.map(\.id)
                        .filter { presentIds.contains($0) || restoreIds.contains($0) }
                    let placed = Self.mergedUpNextOrder(local: localOrder, server: queueNow.map(\.id))
                        .compactMap { itemsById[$0] }
                    audioManager.replaceQueue(placed)
                }
                logger.warning("Queue sync: SERVER SILENTLY DROPPED \(silentlyDroppedItems.count) items — preserved locally: \(silentlyDroppedItems.map(\.title).joined(separator: ", "))")
            }
            
            // Mark that a queue sync has completed — enables stale item pruning
            // on subsequent syncs (Step 1.5). Without this flag, the first sync
            // on a new device would incorrectly prune legitimately queued episodes.
            UserDefaults.standard.set(true, forKey: "proQueueSyncCompleted")
            
            // Persist what the SERVER acknowledged holding — and nothing else.
            //
            // This set is read back as "the server had these last time", and an
            // id in it that is absent from the next response is pruned as
            // removed-on-another-device. Membership is therefore a liability,
            // never a protection: adding an id here can only expose it to
            // pruning. Two ids used to be appended in the name of protecting
            // them, and both were guaranteed to be absent next time —
            //
            //  - the now-playing episode, which is deliberately never pushed to
            //    the queue (Up Next only, owned by the playback channel). It
            //    survived while it played — the prune only looks at queue items
            //    — and was deleted the instant `preserveCurrent` returned it to
            //    Up Next behind a newly tapped episode;
            //  - items the server silently dropped, which are re-added locally
            //    precisely because the server does not have them, so they were
            //    pruned before the retry push could land.
            //
            // `adoptedQueue` is built from the server's own response, so it is the
            // honest answer to "what does the server hold". (`finalQueue` adds the
            // local clip rows an undeclared sync held aside; the server never
            // acknowledged those, so they stay out of this set.)
            //
            // An undeclared response shows no clip row, but the server still holds them, so the clip keys the previous baseline
            // knew carry over: a baseline that lost them could not prune a clip another device removes, and the next declared push
            // would re-insert it (a clip row has no tombstone). A declared response is the whole truth and replaces them.
            let allServerGuids = adoptedQueue.map(\.id)
            let carried = clipRowsAreDeclared ? [] : Self.clipRowKeys(
                in: UserDefaults.standard.stringArray(forKey: Self.proQueueSyncServerGuidsKey) ?? [])
            UserDefaults.standard.set(allServerGuids + carried.filter { !allServerGuids.contains($0) },
                                      forKey: Self.proQueueSyncServerGuidsKey)

            // An undeclared push left the server's clip rows where they were and showed us none: one declared pull brings
            // them back. It does not push.
            if pushSent && declared && !clipRowsAreDeclared {
                await refreshClipRowsAfterUndeclaredPush()
            }
            
        } catch let proError as YourPodsProError where proError.isSubscriptionRequired {
            guard !Task.isCancelled, self.syncClient === syncClient,
                  settingsManager?.activeProfileId == profileID,
                  settingsManager?.activeTierAccount == account else { return conflicts }
            // The queue-read 402 that used to land in the generic catch below, leaving
            // `hasCompletedInitialQueuePull`/`lastKnownQueueVersion` unset — which is
            // exactly the state `pushQueueToProServer()` needs to refuse a
            // versionless (destructive) push. Recorded so that guard can tell
            // "gated" apart from "just hasn't synced yet", mirroring
            // `SettingsManager.proSettingsReadGated`.
            settingsManager?.proQueueReadGated = true
            forgetProQueuePeriod()
            logger.info("Queue sync: pull gated (free tier / lapsed) — stopping before merge")
        } catch let proError as YourPodsProError where proError == .conflict {
            guard queuePushIsCurrent(client: syncClient, profileID: profileID, account: account)
            else { return conflicts }
            // Another device wrote the queue between our PULL and PUSH.
            // Re-pull (fresh version) → re-MERGE current local intent → re-PUSH.
            // Bounded: the final attempt pushed with baseVersion=nil, so this branch
            // can only fire while attempt < maxQueueSyncRetries.
            logger.info("Queue sync: 409 version conflict (attempt \(attempt)) — re-pulling and retrying")
            return await syncQueueWithServer(attempt: attempt + 1)
        } catch {
            logger.error("Queue sync failed: \(error.localizedDescription)")
        }

        // If items were added (or Up Next reordered) during sync, trigger a debounced push so they
        // reach the server on the next cycle. isSyncingQueue is still true
        // here (cleared by defer), so we schedule via Task to let defer run first.
        if !inFlightAdds.isEmpty || reorderedDuringPush {
            Task { [weak self] in
                self?.pushQueueToProServerDebounced()
            }
        }
        
        return conflicts
    }
    
    /// Maximum number of queue items to sync with the server.
    /// The server silently truncates at 200.
    static let maxQueueSyncItems = 200

    /// Whether this sync declares clip rows to the server: the declaration's switch and Ultra's store agree, the same rule that
    /// lets a clip be added at all. A pull declares whenever this holds; a push also needs a base version.
    var queueSyncDeclaresClips: Bool { clipDeclarationSwitch() && ultraIsEnabled() }

    /// What an undeclared sync leaves of the local clip rows. `adopted` is the queue the sync is about to commit, and `live` the
    /// queue as it is now. With `declared` the sync saw the clip rows and `adopted` stands. Without it each live clip row the
    /// adopted queue lacks is put back at its place with `mergedUpNextOrder`, as an in-flight add is, and the server's copy of
    /// a row wins over the local twin.
    ///
    /// - Returns: the rows to commit, and how many clip rows were held.
    static func restoringHeldClipRows(_ adopted: [QueueItem], live: [QueueItem], declared: Bool) -> (rows: [QueueItem], held: Int) {
        guard !declared else { return (adopted, 0) }
        let adoptedKeys = Set(adopted.map { QueueRowKey.of($0) })
        var heldKeys = Set<String>()
        let held = live.filter { $0.isClipRow && !adoptedKeys.contains(QueueRowKey.of($0)) && heldKeys.insert(QueueRowKey.of($0)).inserted }
        guard !held.isEmpty else { return (adopted, 0) }
        var byKey: [String: QueueItem] = [:]
        for item in adopted + held where byKey[QueueRowKey.of(item)] == nil { byKey[QueueRowKey.of(item)] = item }
        let localOrder = live.map { QueueRowKey.of($0) }.filter { adoptedKeys.contains($0) || heldKeys.contains($0) }
        let rows = mergedUpNextOrder(local: localOrder, server: adopted.map { QueueRowKey.of($0) }).compactMap { byKey[$0] }
        return (rows, held.count)
    }

    /// The rows a push sends, in order: 1-based `sortOrder` over the rows kept (a row dropped as a duplicate
    /// leaves its number unused, as it always has), deduped by the server's own row identity (`QueueRowKey.Wire`, so an episode and each of its clips are separate rows although they share
    /// one url), and clip rows only when `declared`.
    ///
    /// A clip row is sent as its clip's `id` alone (the server reads nothing else of `clip`), under its
    /// episode's guid, which is nil when the clip never knew it (never the clip id), and with no position (a
    /// clip row's position is not the server's to hold). An episode row sends `serverPositions[rowKey]` in
    /// place of its own position when there is one (a conflict the listener has yet to settle).
    ///
    /// - Parameter serverPositions: server positions to keep, keyed by `QueueRowKey`.
    static func pushItems(for rows: [QueueItem], declared: Bool, serverPositions: [String: Double],
                          carried: [CarriedClipRow] = []) -> [QueueSyncItem] {
        var seen = Set<QueueRowKey.Wire>()
        var items: [QueueSyncItem] = []
        let kept = declared ? rows : rows.filter { !$0.isClipRow }
        for (index, row) in kept.enumerated() {
            let item: QueueSyncItem
            if let clip = row.queueClip {
                item = QueueSyncItem(
                    podcastUrl: row.podcastUrl, episodeUrl: row.audioUrl, episodeGuid: clip.episodeGuid,
                    sortOrder: index + 1, positionSec: nil, title: row.title,
                    podcastTitle: row.podcastTitle, artworkUrl: row.artworkUrl,
                    durationSec: row.durationSeconds.map { Double($0) }, clip: QueueSyncClip(id: clip.id))
            } else {
                item = QueueSyncItem(
                    podcastUrl: row.podcastUrl, episodeUrl: row.audioUrl, episodeGuid: row.id,
                    sortOrder: index + 1,
                    positionSec: serverPositions[QueueRowKey.of(row)] ?? Double(row.positionSeconds),
                    title: row.title, podcastTitle: row.podcastTitle, artworkUrl: row.artworkUrl,
                    durationSec: row.durationSeconds.map { Double($0) })
            }
            if seen.insert(QueueRowKey.wire(item)).inserted { items.append(item) }
        }
        guard declared, !carried.isEmpty else { return items }
        // A declared push deletes every row it omits, so it echoes the rows this build cannot draw, at the place the server
        // held them (clamped to the end), with every field the server gave them: it stores only what the body carries. It
        // re-resolves the range, title and parts itself, so the clip is its id alone.
        for row in carried.sorted(by: { $0.index < $1.index }) {
            let echo = QueueSyncItem(
                podcastUrl: row.podcastUrl, episodeUrl: row.episodeUrl, episodeGuid: row.episodeGuid,
                sortOrder: 0, positionSec: nil, title: row.title, podcastTitle: row.podcastTitle,
                artworkUrl: row.artworkUrl, clip: QueueSyncClip(id: row.clipId))
            guard seen.insert(QueueRowKey.wire(echo)).inserted else { continue }
            items.insert(echo, at: min(row.index, items.count))
        }
        return items.enumerated().map { index, item in
            QueueSyncItem(podcastUrl: item.podcastUrl, episodeUrl: item.episodeUrl, episodeGuid: item.episodeGuid,
                          sortOrder: index + 1, positionSec: item.positionSec, title: item.title,
                          podcastTitle: item.podcastTitle, artworkUrl: item.artworkUrl, durationSec: item.durationSec,
                          clip: item.clip)
        }
    }

    /// Which Up Next rows a set of server rows names. An episode row is named by its guid or its url, as it has
    /// always been; a clip row only by its clip id, because the url it shares with its episode names the episode (the one
    /// exception is a `clip_not_found` drop, which can name nothing but that url: see `init(dropped:)`).
    private struct SyncRowIndex {
        /// The `droppedItems` reason for a clip the server cannot find. Its entry is
        /// `{episodeUrl, title, guid: "", reason}`: it names a url, never a clip id, and never an episode row.
        static let clipNotFound = "clip_not_found"

        private var guids = Set<String>()
        private var urls = Set<String>()
        private var clipIds = Set<String>()
        /// A dropped entry that names its clip (current servers) names that clip of that url alone.
        private var droppedClips = Set<ClipOfUrl>()
        /// An entry with no `clipId` (a server that predates it) names every clip row of its url.
        private var clipNotFoundUrls = Set<String>()

        private struct ClipOfUrl: Hashable { let url: String; let clipId: String }

        init(_ rows: [QueueSyncItem]) {
            for row in rows {
                if let clip = row.clip {
                    clipIds.insert(clip.id)
                } else {
                    if let guid = row.episodeGuid { guids.insert(guid) }
                    urls.insert(row.episodeUrl)
                }
            }
        }

        /// An episode row is named by a dropped item's guid or url, as it always was. A `clip_not_found` entry carries an empty
        /// guid and the url its clip rows share with their episode, so it names no episode row: it names the clip rows of
        /// that url, or only the one clip its `clipId` gives. Entries come in refusal order, so a clip is matched by the pair
        /// (url, clip id), never by position.
        init(dropped: [QueueDroppedItem]) {
            // An entry that carries a clip id (`clip_not_found` or `capped`) is a clip or topic item: it names that clip row
            // of that url and never an episode row, whatever guid it also carries.
            let episodeEntries = dropped.filter { $0.reason != Self.clipNotFound && $0.clipId == nil }
            guids = Set(episodeEntries.compactMap(\.guid))
            urls = Set(episodeEntries.map(\.episodeUrl))
            for entry in dropped {
                if let clipId = entry.clipId { droppedClips.insert(ClipOfUrl(url: entry.episodeUrl, clipId: clipId)) }
                else if entry.reason == Self.clipNotFound { clipNotFoundUrls.insert(entry.episodeUrl) }
            }
        }

        func names(_ item: QueueItem) -> Bool {
            if let clip = item.queueClip {
                return clipIds.contains(clip.id) || clipNotFoundUrls.contains(item.audioUrl)
                    || droppedClips.contains(ClipOfUrl(url: item.audioUrl, clipId: clip.id))
            }
            return guids.contains(item.id) || urls.contains(item.audioUrl)
        }
    }
    
    /// UserDefaults key storing the GUIDs from the last successful server sync.
    /// Used by Step 1.5 pruning to distinguish "server-removed" items (should prune)
    /// from "locally-added, not yet pushed" items (should preserve).
    /// Versioned because every installed device already holds a snapshot
    /// written by the old rule — one that names the now-playing episode and any
    /// server-dropped items as things "the server had". Reading that back once
    /// more would spend the upgrade on exactly the deletion this fix exists to
    /// prevent. A key it has never seen reads as empty, which the prune treats
    /// as "no history yet" and skips, so the baseline is rebuilt from the next
    /// server response instead of inherited poisoned.
    static let proQueueSyncServerGuidsKey = "proQueueSyncServerGuidsV2"

    /// The account (`SettingsManager.activeTierAccount`) the learned Pro queue version belongs to: `proQueueVersion` and
    /// `hasCompletedInitialQueuePull` live unscoped in `UserDefaults.standard`, and Manage Profiles switches account A → B
    /// with `setSyncClient` directly, so without an owner B would push A's version before its own first pull.
    /// The pruning snapshot keeps its earlier behaviour: what a direct switch does to the local Up Next is not decided yet.
    nonisolated static let proQueueStateAccountKey = "proQueueStateAccount"

    /// Server's last-known queue version for optimistic concurrency.
    /// Captured on every PULL and successful PUSH and sent as `baseVersion` on the
    /// next push. Persisted (survives relaunch) so the debounced push — which does
    /// not PULL first — still carries a token. A stale persisted value just yields
    /// one 409 + re-pull, so correctness doesn't depend on persistence.
    private static let queueVersionKey = "proQueueVersion"
    private var lastKnownQueueVersion: Int64? {
        get { (UserDefaults.standard.object(forKey: Self.queueVersionKey) as? NSNumber)?.int64Value }
        set {
            if let newValue { UserDefaults.standard.set(NSNumber(value: newValue), forKey: Self.queueVersionKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.queueVersionKey) }
        }
    }

    /// Whether the CURRENT `lastKnownQueueVersion` came from a response that showed this device the server's clip rows: a
    /// declared pull, a declared push response, or a refresh that found the version unmoved. A declaring push REPLACES the
    /// server's clip rows (no tombstone), so it may carry only a version that proves this device has seen them; with
    /// any other version it goes undeclared (versioned, and the server keeps its clip rows).
    ///
    /// In memory on purpose: the persisted version of a relaunch has an origin nobody remembers (an older build, an undeclared
    /// pull), so the first push after a launch is undeclared and the refresh that follows sets this. Every writer of
    /// `lastKnownQueueVersion` sets it: the sync pull (`declared`), the sync push response (`pushDeclared`), the standalone
    /// push response (`declared`), the refresh (true, only when it merges), and `forgetProQueuePeriod` and `setSyncClient`
    /// (false). `dropClipRowsLocally` (Ultra ended) resets it too, without touching the version. The relisten fence only moves the version past additive episode adds, so it keeps whatever the base proved.
    @ObservationIgnored private var versionClipProof = VersionClipProof.unproven
    private var versionSawClipRows: Bool {
        if case .proven = versionClipProof { return true }
        return false
    }
    /// The carried rows the current version proves. They live and die with that proof (see `VersionClipProof`).
    private var carriedClipRows: [CarriedClipRow] {
        if case .proven(let carried) = versionClipProof { return carried }
        return []
    }

    /// A server clip or topic row this build cannot turn into a local clip row (an id with no known prefix), kept only so a
    /// declared push can echo it: that push deletes every row it omits, with no tombstone.
    struct CarriedClipRow: Equatable, Sendable {
        /// The row's place in the server's queue order, the pull or response it came from.
        let index: Int
        let podcastUrl: String
        let episodeUrl: String
        let episodeGuid: String?
        let title: String?
        let podcastTitle: String?
        let artworkUrl: String?
        let clipId: String
    }

    /// What the current `lastKnownQueueVersion` proves about the server's clip rows. One value, so the proof and the rows
    /// carried under it cannot disagree: a pull that proves the version replaces the carried set with its own rows, and every
    /// reset leaves none. A carried set that outlived its version would be pushed over rows it never saw.
    enum VersionClipProof: Equatable {
        /// The version came from a response that showed no clip row (or nobody remembers where it came from).
        case unproven
        /// The version came from a response that showed every clip row; `carried` are the ones this build cannot represent.
        case proven(carried: [CarriedClipRow])
    }

    /// The rows of a response that this build cannot turn into a local clip row (`syncRowClip` drops them), at their place in
    /// that response. Only a clip row can be carried: an episode row round-trips on its own.
    static func carriedClipRows(in items: [QueueSyncItem]) -> [CarriedClipRow] {
        items.enumerated().compactMap { index, item in
            guard let wire = item.clip, QueueClip(sync: wire, episodeGuid: item.episodeGuid) == nil else { return nil }
            return CarriedClipRow(index: index, podcastUrl: item.podcastUrl, episodeUrl: item.episodeUrl,
                                  episodeGuid: item.episodeGuid, title: item.title, podcastTitle: item.podcastTitle,
                                  artworkUrl: item.artworkUrl, clipId: wire.id)
        }
    }

    /// Test seam: the carried rows the current version proves.
    var testableCarriedClipRows: [CarriedClipRow] { carriedClipRows }

    /// Whether this device has completed at least one successful queue
    /// PULL for this account. The server treats `baseVersion: nil` as an
    /// unconditional DELETE-then-INSERT — safe only once this device has
    /// actually seen the server's current queue. Before that (clean install,
    /// new device, a lapsed-Pro reinstall racing the initial full sync)
    /// `pushQueueToProServer()` must refuse to send a versionless push, or it
    /// destroys whatever the server holds. Set true ONLY by `syncQueueWithServer`'s
    /// PULL step succeeding — never by a push, which proves nothing about
    /// whether this device has seen the server's queue.
    ///
    /// Distinct from `lastKnownQueueVersion != nil`: a genuinely empty account
    /// can pull successfully and get no version back (nothing to version), and
    /// that pull must still count. `pushQueueToProServer` checks both — `!=
    /// nil` also counts as "has pulled" so a device upgrading from a build that
    /// predates this flag, but already completed a real pull under the old
    /// code, is not newly blocked.
    private static let hasCompletedInitialQueuePullKey = "hasCompletedInitialQueuePull"
    private var hasCompletedInitialQueuePull: Bool {
        get { UserDefaults.standard.bool(forKey: Self.hasCompletedInitialQueuePullKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.hasCompletedInitialQueuePullKey) }
    }

    /// Max CAS retries on a 409 before falling back to an unconditional push
    /// (last-write-wins). Bounded like the audio-retry hard rule.
    private static let maxQueueSyncRetries = 3

    /// What the server was last confirmed to hold: the pulled queue when a full sync
    /// found nothing to push, or the payload of the last accepted push. Every
    /// POST /queue/sync bumps the server's queue version, so re-sending a queue the
    /// server already holds makes every OTHER device's `baseVersion` stale — one
    /// device doing it each cycle drew ~2,000 bumps a day and 409s on the account's
    /// other devices. In memory on purpose: after a relaunch the first push simply
    /// goes out, which is the safe direction to be wrong in.
    private var lastConfirmedQueueSignature: [QueueSignatureEntry]?

    /// The Up Next order (row keys) this device last took from the server or the server last accepted from it: a pull it
    /// merged in the server's order, an adopt, or a confirmed push. A queue whose shared rows differ from it was reordered
    /// here, and a full sync keeps that order. In memory, like the signature: after a launch or a switch the
    /// server's order wins.
    @ObservationIgnored private var sharedOrderBaseline: [String]?

    struct QueueSignatureEntry: Equatable {
        let id: String
        let positionSec: Int
    }

    /// Order, identity (the row key, so a clip row differs from its episode's row) and whole-second position —
    /// the fields a push can change.
    static func queueSignature(_ items: [QueueSyncItem]) -> [QueueSignatureEntry] {
        items.map { QueueSignatureEntry(id: QueueRowKey.of($0), positionSec: wireSeconds($0.positionSec) ?? 0) }
    }

    /// The Up Next order a full sync settles on, by episode id.
    ///
    /// Episodes both sides hold follow the server's order, so a reorder on another device
    /// wins. An episode only one side holds keeps its place: it stays right after the
    /// nearest episode above it that both sides hold, or at the top when there is none.
    /// So Play Next on another device arrives at the top, and a Play Next here that has not
    /// been pushed yet stays at the top. At the same place, this device's come first.
    ///
    /// Appending the one-sided episodes instead is what sent Play Next to the bottom on the
    /// other device, which then pushed that order back to the first.
    /// A one-use gapless-add proof may prefer local shared order; the original
    /// one-sided anchors and local-first ties remain identical.
    /// Whether `local` puts the rows it shares with `confirmed` in another order than `confirmed` does: a reorder this
    /// device made that the confirmed payload did not carry. Rows only one side holds are not a reorder. False when nothing
    /// is confirmed.
    static func sharedOrderMoved(local: [String], confirmed: [String]?) -> Bool {
        guard let confirmed else { return false }
        let localSet = Set(local), confirmedSet = Set(confirmed)
        var seen = Set<String>()
        let localShared = local.filter { confirmedSet.contains($0) && seen.insert($0).inserted }
        seen.removeAll()
        let confirmedShared = confirmed.filter { localSet.contains($0) && seen.insert($0).inserted }
        return localShared != confirmedShared
    }

    static func mergedUpNextOrder(local: [String], server: [String], preferLocalSharedOrder: Bool = false) -> [String] {
        let localSet = Set(local)
        let serverSet = Set(server)
        var shared: [String] = []
        // One-sided episodes, keyed by the shared episode they follow; nil is the top.
        var localAfter: [String?: [String]] = [:]
        var serverAfter: [String?: [String]] = [:]
        var anchor: String?
        var seen = Set<String>()
        for id in local where seen.insert(id).inserted {
            if serverSet.contains(id) { anchor = id } else { localAfter[anchor, default: []].append(id) }
        }
        anchor = nil
        seen.removeAll()
        for id in server where seen.insert(id).inserted {
            if localSet.contains(id) {
                anchor = id
                shared.append(id)
            } else {
                serverAfter[anchor, default: []].append(id)
            }
        }
        if preferLocalSharedOrder {
            seen.removeAll()
            shared = local.filter { serverSet.contains($0) && seen.insert($0).inserted }
        }
        var merged = (localAfter[nil] ?? []) + (serverAfter[nil] ?? [])
        for id in shared {
            merged.append(id)
            merged += localAfter[id] ?? []
            merged += serverAfter[id] ?? []
        }
        return merged
    }

    /// Debounce work item for queue push — prevents spamming the server
    /// when the user rapidly reorders or adds/removes queue items.
    private(set) var queuePushTask: Task<Void, Never>?
    @TaskLocal private static var queuePushOwner: UUID?
    @ObservationIgnored private var queuePushTaskOwner: UUID?

    /// How long a burst of queue edits waits before one push. Tests set it to zero.
    var queuePushDebounce: Duration = .seconds(2)

    /// Pushes the Pro queue, debounced, whenever Up Next's membership or order changes,
    /// never on position-only updates. Installed at launch on every platform. The
    /// Mac used to install it only inside the iOS block, so its queue edits reached the
    /// server only at `.background` or at the next sync.
    func installQueueMembershipPush() {
        audioManager.onQueueMembershipChanged = { [weak self] in
            self?.pushQueueToProServerDebounced()
        }
    }
    
    private func queuePushIsCurrent(client: any SyncClient, profileID: String?, account: String?) -> Bool {
        !Task.isCancelled && self.syncClient === client
            && settingsManager?.activeProfileId == profileID
            && settingsManager?.activeTierAccount == account
            && !queueWritesBlocked
    }

    private struct RelistenFenceResult {
        let adoptedVersion: Int64?
        let addedEpisodeURLs: Set<String>

        init(adoptedVersion: Int64?, addedEpisodeURLs: Set<String> = []) {
            self.adoptedVersion = adoptedVersion
            self.addedEpisodeURLs = addedEpisodeURLs
        }
    }

    /// What a fence does about playlist adds still in the lane once `playlistLaneFenceDeadline` has passed.
    private enum PlaylistAddFencePolicy {
        /// The debounced or standalone queue push goes ahead without them: Up Next converges at the next full sync.
        case goAhead
        /// The full sync skips its queue step for this pass (returns nil), and the drained lane asks for a queue push.
        case skipQueueStep
    }

    /// Fence every shared relisten, including requests registered during the wait.
    /// Completed episode-add acknowledgements survive early cleanup and cancellation.
    ///
    /// A hand relisten's write is waited for until it lands. A playlist add (`enqueuePlaylistAdd`) is waited for only until
    /// `playlistLaneFenceDeadline`; then `playlistAdds` decides. An acknowledgement of a playlist add still pending is left
    /// for the next canonical batch, and keeps this one from adopting a version.
    ///
    /// - Parameter timeout: a deadline for the whole fence. Past it this returns `nil`, as a
    ///   cancelled wait does, and the caller skips the push; the relisten writes carry on.
    private func waitForRelistenWritesBeforeQueuePush(
        client: any SyncClient, profileID: String?, account: String?, timeout: Duration? = nil,
        playlistAdds: PlaylistAddFencePolicy
    ) async -> RelistenFenceResult? {
        guard queuePushIsCurrent(client: client, profileID: profileID, account: account) else { return nil }
        let deadline = timeout.map { ContinuousClock.now + $0 }
        let laneDeadline = ContinuousClock.now + playlistLaneFenceDeadline
        fence: while !inFlightRelistenWrites.isEmpty {
            let laneOnly = inFlightRelistenWrites.keys.allSatisfy { playlistLaneWriteIDs.contains($0) }
            if laneOnly, ContinuousClock.now >= laneDeadline {
                let pending = inFlightRelistenWrites.count
                switch playlistAdds {
                case .goAhead:
                    logger.info("⟦LISTQUEUE⟧ queue push: \(pending) playlist adds still in the lane past its deadline; going ahead")
                    break fence
                case .skipQueueStep:
                    logger.info("⟦LISTQUEUE⟧ full sync: \(pending) playlist adds still in the lane past its deadline; skipping the queue step this pass, a queue push follows when the lane drains")
                    queuePushOwedWhenLaneDrains = true
                    return nil
                }
            }
            let urls = Set(inFlightRelistenWrites.values.map(\.url))
            episodesWaitingForRelistenWrite.formUnion(urls)
            defer { episodesWaitingForRelistenWrite.subtract(urls) }
            var remaining = deadline.map { max(.zero, ContinuousClock.now.duration(to: $0)) }
            if laneOnly {
                let laneRemaining = max(.zero, ContinuousClock.now.duration(to: laneDeadline))
                remaining = min(remaining ?? laneRemaining, laneRemaining)
            }
            let landed = await waitForRelistenCompletion(timeout: remaining)
            guard queuePushIsCurrent(client: client, profileID: profileID, account: account) else { return nil }
            if !landed, let deadline, ContinuousClock.now >= deadline {
                logger.info("Queue push skipped: a relisten write is still in flight past the flush deadline")
                return nil
            }
            // Otherwise a write landed, or the lane's deadline passed: the loop decides again.
        }
        guard queuePushIsCurrent(client: client, profileID: profileID, account: account) else { return nil }
        let acknowledgements = episodeAddAcknowledgements
        if acknowledgements.values.contains(where: {
            $0.client === client && $0.profileID == profileID && $0.account == account
        }) {
            // An additive request may have changed membership even when its response
            // was lost. The old canonical signature cannot prove current server state.
            lastConfirmedQueueSignature = nil
        }
        // This canonical batch has evaluated every outcome exactly once. A canceled
        // waiter never reaches this point, leaving them for the next owner. A playlist add still
        // pending past the lane's deadline is not an outcome yet: it is left for the next batch.
        for id in acknowledgements.keys where inFlightRelistenWrites[id] == nil { episodeAddAcknowledgements[id] = nil }
        guard !acknowledgements.isEmpty, let base = lastKnownQueueVersion, base >= 0,
              acknowledgements.values.allSatisfy({
                  $0.completed && $0.client === client && $0.profileID == profileID
                    && $0.account == account && $0.baseline == base && $0.version != nil
              }) else { return RelistenFenceResult(adoptedVersion: nil) }
        let versions = acknowledgements.values.compactMap(\.version).sorted()
        for (index, version) in versions.enumerated() {
            guard let offset = Int64(exactly: index + 1) else { return RelistenFenceResult(adoptedVersion: nil) }
            let (expected, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, version == expected else { return RelistenFenceResult(adoptedVersion: nil) }
        }
        guard let maximum = versions.last else { return RelistenFenceResult(adoptedVersion: nil) }
        lastKnownQueueVersion = maximum   // only past additive episode adds: `versionSawClipRows` keeps what the base proved
        return RelistenFenceResult(adoptedVersion: maximum,
            addedEpisodeURLs: Set(acknowledgements.values.map(\.episodeURL)))
    }

    /// Push the full queue (currentItem + upcoming) to the Pro server.
    /// No-op for gPodder clients or Vault mode.
    ///
    /// - Parameter relistenFenceTimeout: how long to wait on in-flight relisten writes before
    ///   giving up on this push. `nil` waits for them, which is right wherever a later step does
    ///   not depend on this one returning. The lifecycle flush passes a deadline: it awaits this
    ///   first and the position outbox and stats after, all before suspension, so a stalled
    ///   write must not hold them back. The debounced push picks the queue up later.
    func pushQueueToProServer(relistenFenceTimeout: Duration? = nil) async {
        guard await awaitQueueForCurrentBinding() else { return }
        guard let syncClient else { return }
        let profileID = settingsManager?.activeProfileId
        let account = settingsManager?.activeTierAccount
        guard await syncClient.supportsQueueSync else { return }
        // Before the fence and the first-pull guard, so another account's learned version and first-pull flag never pass them.
        claimQueueSyncState()
        guard await waitForRelistenWritesBeforeQueuePush(client: syncClient,
                profileID: profileID, account: account, timeout: relistenFenceTimeout, playlistAdds: .goAhead) != nil else { return }

        // Secondary guard: a 402 on the last queue PULL means this account's
        // tier does not include queue sync right now — this device cannot know
        // the server's current queue, so any push here would be exactly the
        // versionless case the primary guard below exists to stop. Mirrors
        // `SettingsManager.proSettingsReadGated`.
        if queueWritesBlocked {
            logger.info("pushQueueToProServer: skipped — this account's tier does not include queue sync")
            return
        }

        // Primary guard: never send `baseVersion: nil` from a device that
        // has not completed a successful queue PULL for this account.
        // The server treats a nil baseVersion as an unconditional
        // destructive replace — safe only once this device has actually seen
        // the server's queue (`syncQueueWithServer()`'s PULL step, the only
        // place that flips `hasCompletedInitialQueuePull` true). Before that —
        // clean install, new device, a lapsed-Pro reinstall racing the initial
        // full sync — a versionless push here would delete whatever the server
        // holds. This call site is not gated on `isSyncingQueue` (it fires
        // directly from `YourPodsApp`'s backgrounding handler), so a Pro fresh
        // install could otherwise land an empty nil-baseVersion push before the
        // first pull ever ran.
        guard hasCompletedInitialQueuePull || lastKnownQueueVersion != nil else {
            logger.info("pushQueueToProServer: skipped — no successful queue pull yet for this device; a versionless push would be destructive")
            return
        }

        // Build the sync payload: Up Next ONLY (sortOrder 1, 2, ...).
        // Sync contract: the queue carries Up Next only — the now-playing
        // episode is owned by the playback channel (playback_states.now_playing /
        // /playback/current) and is NEVER injected into the queue. sortOrder is
        // 1-based; sortOrder 0 is reserved for legacy now-playing leaks that
        // clients must keep out of Up Next.
        // A push declares clip rows only with a base version: the server REPLACES the clip rows of a declaring push,
        // and without a base version nothing proves this device has seen the rows it would replace.
        // The version must also have come from a response that showed this device the clip rows (`versionSawClipRows`).
        // The switch and the store are read once: the push and what follows it agree on one value.
        let declaresClips = queueSyncDeclaresClips
        let pushBaseVersion = lastKnownQueueVersion
        let declared = declaresClips && pushBaseVersion != nil && versionSawClipRows
        let builtAt = queueRemovalStamp()
        let syncItems = Self.pushItems(for: audioManager.queue, declared: declared, serverPositions: [:],
                                       carried: carriedClipRows)
        if !declared {
            let held = audioManager.queue.filter(\.isClipRow).count
            if held > 0 { logger.info("⟦CLIPROW⟧ undeclared push: left \(held) local clip rows out of the push") }
        }

        // The server caps at 200 items — truncate locally.
        let truncated = Array(syncItems.prefix(Self.maxQueueSyncItems))
        if syncItems.count > Self.maxQueueSyncItems {
            logger.warning("pushQueue: truncated \(syncItems.count) → \(truncated.count) items (API limit)")
        }
        
        do {
            let standaloneQueueCount = audioManager.queue.count
            let standaloneCurrentTitle = audioManager.currentItem?.title ?? "nil"
            logger.info("pushQueueToProServer: pushing \(truncated.count) items (queue=\(standaloneQueueCount), currentItem=\(standaloneCurrentTitle))")
            for (i, si) in truncated.enumerated() {
                logger.info("  STANDALONE_PUSH[\(i)]: \(si.title ?? "nil") guid=\(si.episodeGuid ?? "nil") sortOrder=\(si.sortOrder)")
            }
            let signature = Self.queueSignature(truncated)
            guard signature != lastConfirmedQueueSignature else {
                logger.info("pushQueueToProServer: skipped — the server already holds this queue (\(truncated.count) items)")
                return
            }
            let result = try await syncClient.syncQueue(items: truncated, baseVersion: pushBaseVersion,
                                                        declaration: declared ? .declared : nil)
            guard queuePushIsCurrent(client: syncClient, profileID: profileID, account: account) else { return }
            lastConfirmedQueueSignature = signature
            sharedOrderBaseline = truncated.map { QueueRowKey.of($0) }
            if let v = result.version {
                lastKnownQueueVersion = v
                // A 200 with no `queue` (the read-back failed) showed no clip row, so it proves nothing.
                versionClipProof = declared && result.queueShown
                    ? .proven(carried: Self.carriedClipRows(in: result.items)) : .unproven
            }
            // Only here, never in the "server already holds this queue" skip above: that compares against a remembered payload,
            // not a server read, and the server can hold a row this payload never carried.
            retireQueueRemovals(afterConfirmedPush: truncated, builtAt: builtAt, declared: declared)
            logger.info("Pushed \(truncated.count) queue items to Pro server")
            // An undeclared push of a build that declares left the server's clip rows where they were and showed us none.
            // A full sync in flight pulls them itself.
            if declaresClips && !declared && !isSyncingQueue {
                await refreshClipRowsAfterUndeclaredPush()
            }
        } catch let proError as YourPodsProError where proError == .conflict {
            guard queuePushIsCurrent(client: syncClient, profileID: profileID, account: account) else { return }
            // The debounced push raced another device's write. Fall
            // back to a full sync (PULL → re-MERGE → PUSH with a fresh base version).
            logger.info("pushQueue: 409 version conflict — running a full re-sync")
            await syncQueueWithServer()
        } catch {
            logger.error("Failed to push queue to Pro server: \(error.localizedDescription)")
        }
    }
    
    /// The clip-row keys among a prune baseline's keys (a clip id carries an Ultra prefix; an episode's key is its guid or url).
    static func clipRowKeys(in keys: [String]) -> [String] {
        keys.filter { $0.hasPrefix(QueueItem.ultraMomentIdPrefix) || $0.hasPrefix(QueueItem.ultraTopicIdPrefix) }
    }

    /// After an undeclared push by a build that declares (a push with no base version): one declared pull, so the clip rows the
    /// server kept come back. It never adopts a version and never pushes.
    ///
    /// It acts only when the pull's version equals `lastKnownQueueVersion`, the version the push response just set.
    /// A `GET /queue` never moves the version, so a larger one means another device wrote between the push and this pull: that
    /// write is in the pull but not in this queue, and adopting its version would let the next declared push pass the CAS and
    /// overwrite it. On a mismatch nothing merges, the version stays, and the next push is undeclared and stale, so it 409s into a
    /// full sync that merges the write.
    ///
    /// On a match: the pull's clip-row keys join the prune baseline, whether or not any row is new (clip rows both sides already
    /// hold need the entry as much as new ones); each server clip row the queue lacks joins it, placed by `mergedUpNextOrder`
    /// against the server's order, committed without a membership change (no push is scheduled); a local clip row the server lacks
    /// stays, to ride the next declared push. The version then proves the clip rows (`versionSawClipRows`).
    func refreshClipRowsAfterUndeclaredPush() async {
        guard let syncClient else { return }
        let profileID = settingsManager?.activeProfileId
        let account = settingsManager?.activeTierAccount
        let pull: QueueSyncPullResult
        do {
            pull = try await syncClient.getQueueWithVersion(declaration: .declared)
        } catch {
            logger.error("⟦CLIPROW⟧ clip row refresh failed: \(error.localizedDescription)")
            return
        }
        guard queuePushIsCurrent(client: syncClient, profileID: profileID, account: account) else { return }
        let pushedVersion = lastKnownQueueVersion
        guard let pulledVersion = pull.version, pulledVersion == pushedVersion else {
            logger.info("⟦CLIPROW⟧ clip row refresh: the server's version moved (\(pull.version.map(String.init) ?? "nil") against \(pushedVersion.map(String.init) ?? "nil")): nothing merged")
            return
        }

        // The baseline learns the clip keys first, so no return below can skip it. It is a union: the baseline's own keys stay.
        let pulledClipKeys = pull.items.filter { $0.clip != nil }.map { QueueRowKey.of($0) }
        let baseline = UserDefaults.standard.stringArray(forKey: Self.proQueueSyncServerGuidsKey) ?? []
        let known = Set(baseline)
        UserDefaults.standard.set(baseline + pulledClipKeys.filter { !known.contains($0) }, forKey: Self.proQueueSyncServerGuidsKey)

        let live = audioManager.queue
        let liveKeys = Set(live.map { QueueRowKey.of($0) })
        let currentId = audioManager.currentItem?.id
        var seen = Set<String>()
        // Item 7: a clip row the listener removed stays out. The server still holds it (an undeclared push cannot remove a clip
        // row), and only a declared push retires the hold. The baseline above still learned its key, because the server holds it.
        let holdout = queueRemovalHoldout
        var heldClipRows = 0
        let incoming: [QueueItem] = pull.items.compactMap { item in
            let key = QueueRowKey.of(item)
            guard item.clip != nil, !liveKeys.contains(key), key != currentId else { return nil }
            guard !holdout.holds(item) else { heldClipRows += 1; return nil }
            guard seen.insert(key).inserted else { return nil }
            return buildQueueItemFromSyncItem(item)
        }
        if heldClipRows > 0 { logger.info("⟦HOLDOUT⟧ kept \(heldClipRows) removed clip row(s) out of the clip row refresh") }
        versionClipProof = .proven(carried: Self.carriedClipRows(in: pull.items))   // the queue now holds every clip row this version shows
        guard !incoming.isEmpty else {
            logger.info("⟦CLIPROW⟧ clip row refresh: the server holds no clip row this queue lacks")
            return
        }
        var byKey: [String: QueueItem] = [:]
        for item in live + incoming where byKey[QueueRowKey.of(item)] == nil { byKey[QueueRowKey.of(item)] = item }
        let serverOrder = pull.items.map { QueueRowKey.of($0) }.filter { byKey[$0] != nil }
        let merged = Self.mergedUpNextOrder(local: live.map { QueueRowKey.of($0) }, server: serverOrder)
            .compactMap { byKey[$0] }
        audioManager.replaceQueueWithoutMembershipChange(merged)
        logger.info("⟦CLIPROW⟧ clip row refresh: \(incoming.count) clip rows came back from the server after an undeclared push")
    }

    // MARK: - Queue sync is Pro-only

    /// Whether this account may not write the server queue: POST /queue/sync,
    /// POST /queue/add and DELETE /queue. The
    /// account's one Pro-write gate, `SettingsManager.proSyncWritesBlocked`, shared
    /// with settings, groups and notes: the server said the account is free,
    /// or a Pro read this device remembers — the queue PULL or the settings
    /// pull — was 402'd. An unknown verdict alone never blocks, so a Pro account is
    /// never stalled before /auth/session.
    var queueWritesBlocked: Bool {
        settingsManager?.proSyncWritesBlocked ?? false
    }

    /// Record the server's Pro verdict for an account (from /auth/session). The verdict
    /// itself goes to `SettingsManager.recordProVerdict`, filed under `account` (the
    /// session's email — at sign-in its profile is not active yet), so it reaches every
    /// Pro surface of that account; what is queue-specific here is the Pro period. Losing
    /// Pro stops uploads and leaves the server's copy alone. Gaining it starts like a
    /// first-time Pro sign-in: nothing is uploaded until the next full sync has pulled
    /// the server's queue.
    func recordQueueEntitlement(isPro: Bool, account: String? = nil) {
        guard let settingsManager else { return }
        if !isPro {
            forgetProQueuePeriod()
        }
        settingsManager.recordProVerdict(isPro: isPro, account: account)
    }

    /// Drop everything a previous Pro period taught this device about the server's
    /// queue, so a later regain pulls before it pushes, and merges as a first sync
    /// rather than against a stale server snapshot.
    private func forgetProQueuePeriod() {
        forgetLearnedQueueVersion()
        UserDefaults.standard.removeObject(forKey: Self.proQueueSyncServerGuidsKey)
        UserDefaults.standard.removeObject(forKey: "proQueueSyncCompleted")
        clearQueueRemovalHoldout()
    }

    /// What lets this device push to one account's server queue: the version, the first-pull flag, the clip proof and
    /// the confirmed signature. The pruning snapshot (`proQueueSyncCompleted`, `proQueueSyncServerGuidsKey`) is not part of
    /// it: what a direct switch does to the local Up Next is not decided yet, so the account claim keeps it.
    private func forgetLearnedQueueVersion() {
        queuePushTask?.cancel()
        queuePushTask = nil
        queuePushTaskOwner = nil
        hasCompletedInitialQueuePull = false
        lastKnownQueueVersion = nil
        versionClipProof = .unproven
        lastConfirmedQueueSignature = nil
        sharedOrderBaseline = nil
    }

    /// Make the learned queue version the active account's, as `SettingsManager.claimTierMemory(for:)` does for the tier
    /// memory, so a direct switch never pushes before the new account's first pull or with the old account's version.
    /// The pruning snapshot is left as it was (what a direct switch does to it is not decided yet). Runs only where queue sync runs (never in
    /// `setSyncClient`), so a paused profile or one on another service in between keeps the account's state. State with no
    /// owner (an earlier build) is adopted by the active account.
    private func claimQueueSyncState() {
        guard let account = settingsManager?.activeTierAccount else { return }   // no signed-in profile: nothing is scoped
        let owner = UserDefaults.standard.string(forKey: Self.proQueueStateAccountKey)
        guard owner != account else { return }
        if owner != nil {
            logger.info("Queue sync: the learned queue version belonged to another account; forgetting it before this account's first pull")
            forgetLearnedQueueVersion()
        }
        UserDefaults.standard.set(account, forKey: Self.proQueueStateAccountKey)
    }

    /// Push queue to Pro server with debouncing — call this from rapid-fire
    /// queue mutation callbacks (e.g., `onQueueChanged`).
    func pushQueueToProServerDebounced() {
        // Suppress debounced pushes while a full sync is running.
        // The sync's Step 3 PUSH handles the server update; concurrent
        // debounced pushes would race with it and could overwrite state.
        guard !isSyncingQueue else {
            logger.info("pushQueueToProServerDebounced: SUPPRESSED (isSyncingQueue=true)")
            return
        }
        logger.info("pushQueueToProServerDebounced: scheduling push in \(self.queuePushDebounce)")
        
        queuePushTask?.cancel()
        let owner = UUID()
        queuePushTaskOwner = owner
        queuePushTask = Task {
            await Self.$queuePushOwner.withValue(owner) {
                defer {
                    if queuePushTaskOwner == owner {
                        queuePushTask = nil
                        queuePushTaskOwner = nil
                    }
                }
                try? await Task.sleep(for: queuePushDebounce)
                guard !Task.isCancelled else { return }
                await pushQueueToProServer()
            }
        }
    }
    
    /// What opening the Mac menu-bar panel pulls from the server (the panel's refocus pull): the shared Up Next merge
    /// and the now-playing reconcile.
    ///
    /// The queue half is `syncQueueWithServer()`, the one merge every sync takes (server-new items join, local-only items
    /// survive until the push lands, the queue version is recorded, and the cancellation / client / profile / account
    /// fences hold after the await). It is never `pullQueueFromProServer()`: that replaces the local Up Next wholesale,
    /// and the replace fires the membership callback, which cancels the pending push and schedules a push of the replaced
    /// list, so an edit made inside the push debounce was lost on both sides (xsurface-4). Queue position conflicts the
    /// merge returns (strategy `.ask`) are left for the next full sync, which delivers them; the merge keeps the local
    /// position meanwhile.
    func refreshFromServerForPanel() async {
        let stillOwned = capturePlaybackSyncOwnership()
        guard await awaitQueueForCurrentBinding(), stillOwned() else { return }
        let conflicts = await syncQueueWithServer()
        if !conflicts.isEmpty {
            logger.info("Panel refresh: \(conflicts.count) queue position conflict(s) left for the next full sync")
        }
        guard stillOwned() else { return }
        await reconcileNowPlayingWithServer()
    }

    /// Pull the server queue and REPLACE the local queue with it.
    /// After push-then-pull, the server is the source of truth.
    /// The currently-playing episode is preserved (not replaced from queue).
    /// No-op for gPodder clients or Vault mode.
    /// It has no production caller and does not apply the removal hold-out (`holdOutRemoval`): a row the listener removed
    /// comes back if this is used. The sync path (`syncQueueWithServer`) is the one that skips held rows.
    // No production caller; clip rows are not handled here.
    func pullQueueFromProServer() async {
        guard await awaitQueueForCurrentBinding() else { return }
        guard let syncClient, await syncClient.supportsQueueSync else { return }
        
        do {
            let serverItems = try await syncClient.getQueue()
            logger.info("Pulled \(serverItems.count) queue items from Pro server")
            
            // Filter out the currently-playing episode (don't re-add it to queue)
            let currentId = audioManager.currentItem?.id
            let filteredItems = serverItems
                .filter { $0.episodeGuid != currentId }
                .sorted { $0.sortOrder < $1.sortOrder }
            
            // Build a lookup of local episodes by guid for metadata enrichment
            let localEpisodes = buildLocalEpisodeLookup(for: filteredItems)
            
            // Respect the user's conflict strategy for position resolution
            let strategy = settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy
            
            // Build the complete replacement queue from server items
            let replacementQueue: [QueueItem] = filteredItems.compactMap { syncItem in
                let guid = syncItem.episodeGuid ?? syncItem.episodeUrl
                
                // Determine position: server vs local
                let localItem = audioManager.queue.first { $0.id == guid }
                // Absent reads 0, as before. Unusable is no position: the local place stands under every strategy.
                let serverPos = syncItem.positionSec == nil ? 0
                    : Self.wireSeconds(syncItem.positionSec) ?? localItem?.positionSeconds ?? 0
                let resolvedPosition: Int
                
                switch strategy {
                case .serverWins:
                    resolvedPosition = serverPos
                case .deviceWins, .ask:
                    // Prefer local position if the item exists locally and has been played
                    if let localPos = localItem?.positionSeconds, localPos > 0 {
                        resolvedPosition = localPos
                    } else {
                        resolvedPosition = serverPos
                    }
                }
                
                // Try local episode first (has the richest metadata)
                if let local = localEpisodes[syncItem] {
                    let rebuilt = QueueItem(
                        id: guid,
                        title: local.title,
                        podcastTitle: local.podcast?.title ?? syncItem.podcastTitle ?? "",
                        audioUrl: local.audioUrl ?? syncItem.episodeUrl,
                        artworkUrl: local.imageUrl ?? local.podcast?.logoUrl ?? syncItem.artworkUrl,
                        durationSeconds: local.durationSeconds ?? Self.wireSeconds(syncItem.durationSec),
                        positionSeconds: resolvedPosition,
                        podcastUrl: syncItem.podcastUrl,
                        pubDate: local.pubDate,
                        podcastAuthor: local.podcast?.author,
                        episodeDescription: local.episodeDescription
                    )
                    return mergePreservingLocalFields(rebuilt, localTwin: localItem, episode: local)
                }

                // Fall back to server-provided metadata
                let rebuilt = QueueItem(
                    id: guid,
                    title: syncItem.title ?? "Unknown Episode",
                    podcastTitle: syncItem.podcastTitle ?? "",
                    audioUrl: syncItem.episodeUrl,
                    artworkUrl: syncItem.artworkUrl,
                    durationSeconds: Self.wireSeconds(syncItem.durationSec),
                    positionSeconds: resolvedPosition,
                    podcastUrl: syncItem.podcastUrl,
                    pubDate: nil
                )
                return mergePreservingLocalFields(rebuilt, localTwin: localItem, episode: nil)
            }
            
            // Full replacement: clear local queue and set server state as canonical
            audioManager.replaceQueue(replacementQueue)
            
            logger.info("Replaced queue with \(replacementQueue.count) items from server")
        } catch {
            logger.error("Failed to pull queue from Pro server: \(error.localizedDescription)")
        }
    }
    
    /// What a server row's `clip` makes of the row on this device.
    private enum SyncRowClip {
        /// Keep the row: an episode row (`nil`, no `clip`), or a clip row with the local clip it becomes.
        case keep(QueueClip?)
        /// A clip this build cannot represent (an id with no known prefix). The row is dropped, never kept as
        /// an episode row.
        case drop
    }

    private func syncRowClip(_ syncItem: QueueSyncItem) -> SyncRowClip {
        guard let wire = syncItem.clip else { return .keep(nil) }
        guard let clip = QueueClip(sync: wire, episodeGuid: syncItem.episodeGuid) else {
            logger.warning("⟦CLIPROW⟧ dropped a server queue row with an unrecognised clip id \(wire.id.prefix(40))")
            return .drop
        }
        return .keep(clip)
    }

    /// A followed episode as a server queue row names it: its feed, and its guid (or its enclosure URL when the row has
    /// no guid). Two followed shows can share an item guid, so the guid alone is not an episode.
    struct LocalEpisodeKey: Hashable {
        let feed: String
        let id: String
        init(feed: String, id: String) { self.feed = feed; self.id = id }
        init(_ syncItem: QueueSyncItem) { self.init(feed: syncItem.podcastUrl, id: syncItem.episodeGuid ?? syncItem.episodeUrl) }
    }

    /// The followed episodes a set of server queue rows name. A row resolves to the episode of its own feed first
    /// (feed, guid) or (feed, audio URL), so two followed shows sharing an item guid never trade metadata or played state.
    /// When the row's feed URL is not a followed feed's spelling (http/https, a trailing slash, a moved feed) it falls back
    /// to its guid, but only when exactly one followed show holds that guid; a row with no guid falls back to its audio URL,
    /// when exactly one followed episode has it. So a played episode cannot slip back into Up Next on a spelling, and an
    /// unplayed row is never hidden by another show's played copy.
    struct LocalEpisodeLookup {
        var exact: [LocalEpisodeKey: Episode] = [:]
        var byUniqueGuid: [String: Episode] = [:]
        var byUniqueAudioUrl: [String: Episode] = [:]
        var followedFeeds: Set<String> = []

        subscript(_ row: QueueSyncItem) -> Episode? {
            if let episode = exact[LocalEpisodeKey(row)] { return episode }
            if let guid = row.episodeGuid {
                return followedFeeds.contains(row.podcastUrl) ? nil : byUniqueGuid[guid]
            }
            return byUniqueAudioUrl[row.episodeUrl]
        }
    }

    /// The lookup for `syncItems`: one bounded predicate fetch (`episodes(withGuids:)`) for the rows' identifiers, plus one
    /// small audio-URL fetch per guid-less row, never a walk of every followed show's episodes: this runs on every Pro full
    /// queue sync, on the main actor. `RSSService` uses the enclosure URL as the guid of an item that has none, so a
    /// URL-keyed row also matches by guid.
    private func buildLocalEpisodeLookup(for syncItems: [QueueSyncItem]) -> LocalEpisodeLookup {
        guard let podcastManager, !syncItems.isEmpty else { return LocalEpisodeLookup() }
        var lookup = LocalEpisodeLookup()
        lookup.followedFeeds = Set(podcastManager.subscriptions.map(\.url))
        var feedsByGuid: [String: Set<String>] = [:]
        var episodeByGuid: [String: Episode] = [:]
        for episode in podcastManager.episodes(withGuids: syncItems.map { $0.episodeGuid ?? $0.episodeUrl })
        where episode.modelContext != nil && !episode.isDeleted {
            guard let feed = episode.podcast?.url, lookup.followedFeeds.contains(feed) else { continue }
            lookup.exact[LocalEpisodeKey(feed: feed, id: episode.guid)] = episode
            if let audioUrl = episode.audioUrl {
                lookup.exact[LocalEpisodeKey(feed: feed, id: audioUrl)] = episode
            }
            feedsByGuid[episode.guid, default: []].insert(feed)
            episodeByGuid[episode.guid] = episode
        }
        for (guid, feeds) in feedsByGuid where feeds.count == 1 {
            lookup.byUniqueGuid[guid] = episodeByGuid[guid]
        }
        for row in syncItems where row.episodeGuid == nil {
            let matches = followedEpisodes(withAudioUrl: row.episodeUrl, in: lookup.followedFeeds)
            if matches.count == 1 { lookup.byUniqueAudioUrl[row.episodeUrl] = matches[0] }
        }
        return lookup
    }

    /// The live followed episodes whose enclosure is `audioUrl` (at most a few: a bounded predicate fetch).
    private func followedEpisodes(withAudioUrl audioUrl: String, in followedFeeds: Set<String>) -> [Episode] {
        guard let context = podcastManager?.subscriptions.first(where: { $0.modelContext != nil })?.modelContext else { return [] }
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate<Episode> { $0.audioUrl == audioUrl })
        descriptor.fetchLimit = 8
        let fetched: [Episode]
        do {
            fetched = try context.fetch(descriptor)
        } catch {
            logger.error("Queue sync: the audio-URL episode lookup failed: \(error.localizedDescription)")
            return []
        }
        return fetched.filter {
            $0.modelContext != nil && !$0.isDeleted && $0.podcast.map { followedFeeds.contains($0.url) } == true
        }
    }

    /// Convert a server `QueueSyncItem` into a local `QueueItem`.
    ///
    /// Used by the wholesale-adoption path, which `isFreshDevice` names badly:
    /// the gate is `localItems.isEmpty && currentId == nil` — an empty Up Next
    /// with nothing loaded — so it is reached whenever a user finishes their
    /// queue, not only on a new install.
    ///
    /// Nil for a clip row this build cannot represent (`syncRowClip`), logged `⟦CLIPROW⟧`. A clip row is
    /// keyed by its clip id; the episode it names still resolves the local metadata.
    private func buildQueueItemFromSyncItem(_ syncItem: QueueSyncItem) -> QueueItem? {
        let guid = syncItem.episodeGuid ?? syncItem.episodeUrl
        guard case .keep(let clip) = syncRowClip(syncItem) else { return nil }

        // This path is reached whenever Up Next is empty and nothing is loaded —
        // not just on a new install — so it must not be the one rebuild that
        // still drops fields. It used to look the local Episode up only to hand
        // it to applyEffectiveSettings, discarding the chapters, transcript,
        // description, author and artwork fallback it was already holding.
        // The merge helper does the settings AND everything else, and covers the
        // cases the old both-must-match gate left at 0/0/1.0 defaults: a
        // subscribed podcast whose episode row hasn't been fetched here yet now
        // resolves per-podcast settings instead of silently switching P3 off.
        // There is never a local twin here — the fresh-device gate requires an
        // empty queue.
        let episode = podcastManager?.subscriptions
            .first { $0.url == syncItem.podcastUrl }?
            .episodes.first { $0.guid == guid }

        // The local Episode's duration comes first, as in Step 2b and Step 4: a queue pull that sends `enrich=cached` leaves a
        // row's feed `duration` out unless the server read that feed in the last 10 minutes, and the
        // device already holds what the RSS refresh read. Absent on both sides stays nil, never 0.
        let item = QueueItem(
            id: QueueRowKey.of(syncItem),
            title: syncItem.title ?? "Unknown Episode",
            podcastTitle: syncItem.podcastTitle ?? "",
            audioUrl: syncItem.episodeUrl,
            artworkUrl: syncItem.artworkUrl,
            durationSeconds: episode?.durationSeconds ?? Self.wireSeconds(syncItem.durationSec),
            positionSeconds: Self.wireSeconds(syncItem.positionSec) ?? 0,
            podcastUrl: syncItem.podcastUrl,
            pubDate: nil,
            queueClip: clip
        )

        return mergePreservingLocalFields(item, localTwin: nil, episode: episode)
    }

    /// Convert a server `ProPlaybackState` into a `QueueItem` fit to hand to
    /// `playEpisode`.
    ///
    /// The wire row carries identity, position and a little display metadata —
    /// the same shortfall `QueueSyncItem` has — so the raw memberwise item arrives
    /// with `privacyMode == false` and nil chapter/transcript/description fields.
    /// `AudioManager.playEpisode` reads `item.privacyMode` **directly** before
    /// stripping tracking prefixes and nothing re-resolves it (the
    /// `settingsResolver` covers skip/speed only), so an unmerged adopt streams a
    /// P3 user through the tracker they turned off; `ChapterCoordinator` likewise
    /// reads the chapter fields straight off the item.
    ///
    /// So the adopt paths go through exactly the same merge the five queue-rebuild
    /// sites use. There is never a local twin here: an adopt either replaces the
    /// loaded episode or fills an empty player.
    private func buildQueueItemFromPlaybackState(_ state: ProPlaybackState) -> QueueItem {
        let guid = state.episodeGuid ?? state.episodeUrl
        let item = QueueItem(
            id: guid,
            title: state.title ?? "Unknown Episode",
            podcastTitle: state.podcastTitle ?? "",
            audioUrl: state.episodeUrl,
            artworkUrl: state.artUrl,
            durationSeconds: Self.wireSeconds(state.durationSec),
            // Every adopt path refuses a row whose position is unusable before it builds the item.
            positionSeconds: Self.wireSeconds(state.positionSec) ?? 0,
            podcastUrl: state.podcastUrl,
            pubDate: nil
        )

        // The episode need not exist locally — it may be from a podcast only ever
        // played on the web. A nil `episode` is fine and NOT a silent P3 default:
        // `mergePreservingLocalFields` falls through to `applyEffectiveSettings`,
        // which resolves `privacyMode` from per-podcast settings with the global
        // `p3Enabled` fallback.
        let podcast = podcastManager?.subscriptions.first { $0.url == state.podcastUrl }
        let episode = podcast?.episodes.first { $0.guid == guid }
            ?? podcast?.episodes.first { $0.audioUrl == state.episodeUrl }
        if episode == nil {
            logger.debug("Adopt: no local Episode row for \(guid) — per-item fields resolve from settings")
        }

        return mergePreservingLocalFields(item, localTwin: nil, episode: episode)
    }


    // MARK: - Sync Conflict Resolution
    
    /// If the resolved conflict's episode is currently loaded, seek the player
    /// **and** explicitly update the position metadata so that:
    /// 1. Cold-start play() uses the resolved position (not the stale local one)
    /// 2. The progress tracker doesn't overwrite Episode.listenedSeconds with stale data
    /// 3. Queue persistence saves the resolved position for app relaunch
    ///
    /// Called by SyncConflictSheet after resolving a conflict via PodcastManager.
    func resolveConflictIfPlaying(_ conflict: SyncConflict, chosenPosition: Int) {
        guard currentEpisodeGuid == conflict.episodeGuid else {
            // Not the currently-playing episode — no seek needed
            return
        }
        logger.info("Seeking to resolved position \(chosenPosition) for currently-playing episode \(conflict.episodeGuid)")
        
        // Explicitly update position metadata BEFORE seeking.
        // AVPlayer.seek() is a no-op when there's no loaded player item (cold start),
        // and the periodic time observer won't fire to update currentPosition.
        // Without these explicit updates, play() → cold-start path uses the stale local position.
        audioManager.currentPosition = TimeInterval(chosenPosition)
        audioManager.currentItem?.positionSeconds = chosenPosition
        
        seek(to: TimeInterval(chosenPosition))
    }
    
    /// Resolve a queue-level sync conflict by updating the queue item's position.
    /// Called from the SyncConflictSheet when the user picks "Use Device" or "Use Server"
    /// for queue items.
    func resolveQueueConflict(_ conflict: SyncConflict, chosenPosition: Int) {
        // Update the queue item's position
        let queue = audioManager.queue
        if let index = queue.firstIndex(where: { $0.id == conflict.episodeGuid }) {
            // Copy-and-mutate, NOT a fresh QueueItem — same reason as the
            // position reconcile in syncQueueWithServer: this is the local item
            // with one field changed, and rebuilding it through the memberwise
            // initializer silently drops privacyMode, chapters, transcript,
            // skip/speed, the artwork fallback and the download path.
            var updated = queue[index]
            updated.positionSeconds = chosenPosition
            var newQueue = queue
            newQueue[index] = updated
            audioManager.replaceQueue(newQueue)
            logger.info("Resolved queue conflict for \(conflict.episodeGuid) → position \(chosenPosition)")
        }
        
        // Also update the current item if it matches — both seek AND metadata
        if let current = audioManager.currentItem, current.id == conflict.episodeGuid {
            audioManager.currentPosition = TimeInterval(chosenPosition)
            audioManager.currentItem?.positionSeconds = chosenPosition
            seek(to: TimeInterval(chosenPosition))
        }
        
        // Push the resolved position to the server
        Task {
            await pushQueueToProServer()
        }
    }

    // MARK: - Conflict sheet resolution

    /// Resolves one conflict the way `SyncConflictSheet` does when the user taps a side: the local
    /// effects, the row leaving `pendingConflicts`, and the server resolve. A resolve that fails
    /// puts the row back (`settleSheetResolutions`).
    ///
    /// Lives here and not in the view so the flow can run without one. The sheet calls it, then
    /// dismisses itself if nothing else is pending.
    ///
    /// - Returns: the server resolve, so a test can await its end. The sheet ignores it.
    @discardableResult
    func resolveConflictFromSheet(_ conflict: SyncConflict, resolution: ConflictResolution) -> Task<Void, Never> {
        // A row the server recorded is resolved by naming a side, and nothing moves here
        // until the server says what it wrote. The numbers on screen are
        // a snapshot from the last GET; seeking to one before the server has revalidated it
        // is how a stale snapshot became durable on every device.
        if conflict.isServerOriginated {
            pendingConflicts.removeAll { $0.id == conflict.id }
            return Task {
                let outcome = await applyRecordedResolution(conflict, side: resolution.wireSide)
                await settleSheetResolutions(failed: outcome == .failed ? [conflict] : [], sawStale: outcome == .stale)
            }
        }

        let position: Int
        switch resolution {
        case .device:
            position = conflict.localPosition
        case .server:
            position = conflict.serverPosition
        }

        // If the resolved episode is currently playing, seek the player to the chosen position
        resolveConflictIfPlaying(conflict, chosenPosition: position)

        // Also resolve for queue items — updates QueueItem position and pushes to server
        resolveQueueConflict(conflict, chosenPosition: position)

        // Remove from pending list
        pendingConflicts.removeAll { $0.id == conflict.id }

        // Resolve via PodcastManager — updates local model, actionMap, AND uploads to server
        return Task {
            let outcome = await podcastManager?.resolveConflict(conflict, chosenPosition: position) ?? .failed
            await settleSheetResolutions(failed: outcome == .failed ? [conflict] : [], sawStale: outcome == .stale)
        }
    }

    /// Resolves every pending conflict with one side, as the sheet's "Use This Device" / "Use YourPods"
    /// buttons do. Same contract as `resolveConflictFromSheet`.
    @discardableResult
    func resolveAllConflictsFromSheet(resolution: ConflictResolution) -> Task<Void, Never> {
        let batch = pendingConflicts
        var positions: [(SyncConflict, Int)] = []
        // Rows the server recorded name a side and seek only after it answers.
        let recorded = batch.filter(\.isServerOriginated)
        for conflict in batch where !conflict.isServerOriginated {
            let position: Int
            switch resolution {
            case .device:
                position = conflict.localPosition
            case .server:
                position = conflict.serverPosition
            }
            positions.append((conflict, position))

            // If the resolved episode is currently playing, seek the player to the chosen position
            resolveConflictIfPlaying(conflict, chosenPosition: position)

            // Also resolve for queue items
            resolveQueueConflict(conflict, chosenPosition: position)
        }

        pendingConflicts.removeAll()

        // Sequentially, not concurrently: these share the actionMap and its persist, and a
        // single refresh after the batch is what the user needs — not one per stale row.
        return Task {
            var failed: [SyncConflict] = []
            var sawStale = false
            for (conflict, position) in positions {
                switch await podcastManager?.resolveConflict(conflict, chosenPosition: position) ?? .failed {
                case .landed: break
                case .stale: sawStale = true
                case .failed: failed.append(conflict)
                }
            }
            for conflict in recorded {
                switch await applyRecordedResolution(conflict, side: resolution.wireSide) {
                case .landed: break
                case .stale: sawStale = true
                case .failed: failed.append(conflict)
                }
            }
            await settleSheetResolutions(failed: failed, sawStale: sawStale)
        }
    }

    /// What the sheet does once the server has answered: the sync contract. Only `.landed`
    /// and `.stale` take a row off the sheet.
    ///
    /// A `.failed` row goes back on it, as the snapshot the user answered. A failure is one they
    /// can retry, and the sheet is the only place to do it. A conflict this device detected has no
    /// server row to bring it back, and the reconcile asks about a row once (`askedReconcileRows`).
    /// A recorded row would wait for the next sync's pull. Rows leave the list when tapped and come
    /// back only on failure, so a second tap can't start a second resolve while the first is in
    /// flight. If the sheet dismissed itself meanwhile, refilling the list re-presents it
    /// (`ContentView`).
    ///
    /// `bypassStrategyGate` for the same reason as `refreshAfterStaleResolution`: the user just
    /// answered this row, so delivering it again is not the unprompted delivery the gate exists to
    /// stop, even when they also ticked "Always use this choice".
    private func settleSheetResolutions(failed: [SyncConflict], sawStale: Bool) async {
        if !failed.isEmpty {
            logger.info("Conflict resolve: \(failed.count) conflict resolve(s) failed — back on the sheet to retry")
            deliverConflicts(
                failed,
                strategy: settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy,
                bypassStrategyGate: true
            )
        }
        if sawStale { await refreshAfterStaleResolution() }
    }

    /// Resolve a recorded row, then seek to — and update the queue with — only the
    /// position the server reports holding. `.stale`, `.failed` and a failed read-back
    /// (`.landed(position: nil)`) move nothing: there is no number that is known to be right.
    private func applyRecordedResolution(_ conflict: SyncConflict,
                                         side: ConflictSide) async -> RecordedConflictResolveOutcome {
        let outcome = await podcastManager?.resolveRecordedConflict(conflict, side: side) ?? .failed
        if case .landed(let position?) = outcome {
            resolveConflictIfPlaying(conflict, chosenPosition: position)
            resolveQueueConflict(conflict, chosenPosition: position)
        }
        return outcome
    }

    /// `409 conflict_stale` says the row we answered no longer described current state, so
    /// the server pruned it instead of writing its snapshot over live values.
    ///
    /// Retrying is the one thing that cannot work — the row is gone, and the same request
    /// gets the same answer forever. Re-reading is what the user needs: if the episode is
    /// still in disagreement the current numbers come back and the sheet re-presents itself
    /// (`ContentView` binds presentation to the list being non-empty), and if it is not,
    /// nothing does. For a conflict this device detected, the local write already happened
    /// and stands: it is the user's statement about their own device, which a server
    /// refusal does not overturn. For a row the server recorded nothing was written here —
    /// the snapshot it refused is exactly what must not be applied.
    ///
    /// `bypassStrategyGate` because the user is looking at this sheet right now — the
    /// gate exists to stop *unprompted* delivery under Server Wins / Device Wins.
    private func refreshAfterStaleResolution() async {
        guard let fresh = await podcastManager?.refreshServerConflicts() else { return }
        deliverConflicts(
            fresh,
            strategy: settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy,
            bypassStrategyGate: true
        )
    }

    // MARK: - Post-Sync Queue Cleanup
    
    /// Removes episodes from the AudioManager queue (and currentItem) that have been
    /// marked as `isPlayed` in SwiftData by episode action sync.
    ///
    /// Called after `applyEpisodeActions` in the sync orchestrator to bridge the gap
    /// between SwiftData updates and AudioManager state.
    ///
    /// Guards:
    /// - Skips items with no matching SwiftData Episode (server-only queue items)
    /// - Skips items whose Episode is not played
    /// - Skips the current item while it is actively playing (below)
    /// - Uses `markCurrentEpisodeAsPlayed(fromSync: true)` for the current item
    ///   to prevent outbound action echo
    func clearPlayedEpisodesFromQueue(podcastManager: PodcastManager) {
        if audioManager.deferQueueOperation({ [weak self] _ in self?.clearPlayedEpisodesFromQueue(podcastManager: podcastManager) }) { return }
        // Check currentItem first — query SwiftData for played status
        if let current = audioManager.currentItem,
           podcastManager.isEpisodePlayed(guid: current.id) {
            // Never clear the episode the user is listening to right now.
            // The clear routes into markCurrentEpisodeAsPlayed(fromSync: true), whose
            // fromSync branch deliberately skips the queue advance and so always falls
            // through to audioManager.stop() — audio would die mid-relisten, minutes
            // after the user pressed Play, with no user action in between. Mirrors the
            // busy guard in performReconciliation (Cases 1/2/3 and the played
            // current-item clear in Case 4): the same `loadedItemBusyReason`.
            // Deferred, not dropped: the next sync cycle re-evaluates once
            // playback is paused or has moved on — the same "safe to catch on the
            // next cycle" property the re-entrancy guard in
            // markCurrentEpisodeAsPlayed relies on.
            //
            // Scoped to the current item only: the Up Next filter below carries no
            // audio and still runs during playback. Busy covers loading, advancing and a
            // stall or stream recovery too — `isPlaying` alone reads false in all three.
            if let busy = loadedItemBusyReason {
                logger.info("clearPlayedEpisodesFromQueue: currentItem '\(current.title)' is played but \(busy, privacy: .public) — deferring clear to the next sync cycle")
            } else {
                logger.info("clearPlayedEpisodesFromQueue: clearing played currentItem '\(current.title)'")
                markCurrentEpisodeAsPlayed(fromSync: true)
            }
        }
        
        // Remove played items from the Up Next queue — ONE batched lookup, not one store
        // fetch per item. `PodcastManager.isEpisodePlayed(guid:)` runs an unindexed
        // `FetchDescriptor<Episode>`, i.e. a full table scan, so the old
        // `queue.filter { !podcastManager.isEpisodePlayed(guid: $0.id) }` cost N scans for
        // an N-item queue, on the @MainActor, once per sync cycle — and this function is
        // called unconditionally from ProSyncOrchestrator.syncPlaybackChain on every
        // foreground sync (scenePhase == .active) as well as every BGAppRefreshTask.
        // At the ~3.3 ms per unindexed Episode scan measured on a 50k-row store, a 50-item
        // queue is ~165 ms of main-thread blocking, landing inside the scene-create
        // watchdog window that killed 26.9.0.
        //
        // `!= true` is load-bearing and must NOT be rewritten as `== false`: a guid with no
        // row in SwiftData is ABSENT from the map, and absent means "can't determine status
        // — leave it queued", which is what isEpisodePlayed returning false meant. That is
        // the server-only queue item another device pushed; `== false` would delete every
        // one of them, silently, once per sync.
        //
        // Computed here rather than hoisted above the currentItem clear: that clear runs
        // markCurrentEpisodeAsPlayed(fromSync: true), which mutates player state and ends
        // in stop(), and the old code read the store at this point too.
        let beforeCount = audioManager.queue.count
        // A clip row is never looked up by guid and never removed: its own done mark settles it.
        let episodeGuids = audioManager.queue.compactMap { $0.isClipRow ? nil : $0.id }
        if episodeGuids.count < beforeCount {
            logger.info("⟦CLIPROW⟧ clearPlayedEpisodesFromQueue: skipped \(beforeCount - episodeGuids.count) clip rows")
        }
        let playedByGuid = podcastManager.playedStatus(forGuids: episodeGuids)
        let filtered = audioManager.queue.filter { $0.isClipRow || playedByGuid[$0.id] != true }
        if filtered.count < beforeCount {
            audioManager.replaceQueue(filtered)
            logger.info("clearPlayedEpisodesFromQueue: removed \(beforeCount - filtered.count) played items from queue")
        }
    }

    /// Why a sync may not move or clear the loaded episode right now, or nil when it may: playing,
    /// loading or advancing, or meant to be playing (a stall or stream recovery holds
    /// `isPlaying` false). The one predicate for every sync-driven change to the loaded episode: Pro's
    /// clear (5c) and the gPodder clear, the now-playing reconcile (5e, all four cases and the fallback read),
    /// and the versioned adopt (`applyPlaybackAdopt`).
    private var loadedItemBusyReason: String? {
        if audioManager.hasPendingListenerEpisodeSelection { return "awaiting listener selection authorization" }
        if audioManager.isPlaying { return "actively playing" }
        if audioManager.isInEpisodeTransition { return "mid-load" }
        if audioManager.intendsPlayback { return "meant to be playing (stall or recovery)" }
        return nil
    }

    /// gPodder, Nextcloud and gpodder.net: clears the PAUSED loaded episode when another app
    /// finished it — the mini-player twin of `pruneFinishedFromUpNext`, and what Pro's
    /// `clearPlayedEpisodesFromQueue` already does. Judged on the action record
    /// (`finishedElsewhereForPlayback`), not the played flag, which the apply never writes
    /// for the loaded episode. Marks played locally and stops; never advances, never starts
    /// audio. Called only from the cancellation-gated gPodder orchestrator.
    func clearFinishedCurrentItemIfIdle() {
        guard let podcastManager, let current = audioManager.currentItem,
              !current.isPlaylistSegment else { return }
        guard podcastManager.finishedElsewhereForPlayback(current, liveDuration: audioManager.currentDuration) else { return }
        if let busy = loadedItemBusyReason {
            logger.info("clearFinishedCurrentItemIfIdle: '\(current.title)' was finished elsewhere but is \(busy, privacy: .public) — keeping it")
            return
        }
        logger.info("clearFinishedCurrentItemIfIdle: '\(current.title)' was finished elsewhere — clearing it from the player")
        markCurrentEpisodeAsPlayed(fromSync: true)
    }

    /// gPodder, Nextcloud and gpodder.net: removes Up Next episodes that were finished in
    /// another app. Before this, nothing on those profiles removed them — they sat in Up
    /// Next, marked played, until the user pressed play.
    ///
    /// Not `clearPlayedEpisodesFromQueue`: that keys on the played flag alone, which would
    /// remove an episode the user re-added on purpose (see `finishedUpNextIds`). Up Next
    /// only — the loaded episode is never touched, and no audio starts or stops. Local
    /// only: `replaceQueue`, not `removeFromQueue`, so no server tombstones.
    func pruneFinishedFromUpNext() {
        guard let podcastManager else { return }
        let queue = audioManager.queue
        // Episode rows only: a clip row is settled by its own done mark, whatever became of its episode.
        let episodeRows = queue.filter { !$0.isClipRow }
        if episodeRows.count < queue.count {
            logger.info("⟦CLIPROW⟧ pruneFinishedFromUpNext: skipped \(queue.count - episodeRows.count) clip rows")
        }
        let finished = podcastManager.finishedUpNextIds(episodeRows)
            .union(podcastManager.proFinishedUpNextIds(episodeRows))
        guard !finished.isEmpty else { return }
        let kept = queue.filter { !finished.contains($0.id) }
        guard kept.count < queue.count else { return }
        // Never a queue push: the server queue catches up at the next full sync.
        audioManager.replaceQueueWithoutMembershipChange(kept)
        logger.info("pruneFinishedFromUpNext: removed \(queue.count - kept.count) episode(s) finished elsewhere from Up Next")
    }

    /// Pro full sync: a window pulled before the feed refresh lands on Up Next (and un-plays
    /// a played current item), then finished episodes leave Up Next — the launch pull's
    /// bounded step. The orchestrator applies the whole window, and commits it, after the
    /// refresh.
    func applyPulledWindowToUpNext(_ window: EpisodeActionSyncService.PulledWindow) {
        guard let podcastManager else { return }
        podcastManager.applyStagedPlayedState(window: window, forQueueItems: audioManager.queue,
                                              currentItem: audioManager.currentItem)
        pruneFinishedFromUpNext()
    }

    // MARK: - Pro: Now Playing Sync
    
    /// Pushes the currently-playing episode to the Pro server with `nowPlaying` flag.
    /// This tells the web player (and other devices) which episode is active.
    /// No-op for gPodder clients or Vault mode.
    /// The duration to report to the server for a playback push. Prefer the LARGER of
    /// the live asset duration (ground truth for the audio actually loaded) and the
    /// frozen `QueueItem.durationSeconds` (a snapshot of the feed's `<itunes:duration>`
    /// taken at enqueue that can be stale/short). The server stores this and echoes it
    /// back as `action.total`; a duration shorter than the real audio lets the pull-side
    /// completion inference false-complete a mid-episode position (see
    /// EpisodeActionSyncService.positionImpliesCompletion). Non-finite live values (an
    /// unloaded AVPlayer item reports NaN / indefinite) are ignored — which also removes
    /// a latent `Int(NaN)` trap at the call sites.
    nonisolated static func authoritativePushDuration(frozenSeconds: Int?, liveSeconds: TimeInterval) -> Double? {
        let frozen: Double? = frozenSeconds.map(Double.init)
        let live: Double? = (liveSeconds.isFinite && liveSeconds > 0) ? liveSeconds : nil
        return [frozen, live].compactMap { $0 }.max()
    }

    /// - Returns: The in-flight push, so a caller that must not move on before it lands can
    ///   `await` its `value`, or `nil` when there is no current item or no sync client and
    ///   nothing was started. Every other caller ignores the result.
    @discardableResult
    func syncNowPlayingToProServer(nowPlaying: Bool = true, completed: Bool? = nil,
                                   laneWait: PlaylistAddWait = .untilItAnswers) -> Task<Void, Never>? {
        if !nowPlaying { return recordStop(completed: completed, laneWait: laneWait) }
        guard let item = audioManager.currentItem,
              let syncClient else { return nil }
        
        // The sync contract: an item nothing this launch touched has no observation behind
        // its restored playhead, so the push asserts only the flags: no position, no stamp.
        // An item this launch acted on (a cold start, a queue row's load)
        // whose playhead nobody has heard yet claims the episode at the act's stamp, with no position.
        let observed = audioManager.playbackObservedThisLaunch
        let pos: Double? = observed && !audioManager.positionAwaitsObservation ? currentPosition : nil
        // A frozen `durationSeconds` shorter than the live asset duration is what
        // false-completes a paused mid-episode (`position >= duration` server-side),
        // so push the LONGER of the two rather than preferring the frozen one.
        // `deviceId` is not captured here: `pushPlaybackWithCAS` reads it directly.
        let dur = Self.authoritativePushDuration(frozenSeconds: item.durationSeconds, liveSeconds: currentDuration)
        // Stamp the TRUE playback event time, not `Date()`.
        // `playbackEventTimeForSync` is `now` while actively playing (this device
        // is the live source → wins) but the FROZEN last-change time while paused
        // (stale device → loses). User-initiated callers (play/pause/seek/stop)
        // re-stamp the event time immediately before this, so for them it equals
        // `now`. The one caller that is NOT a user action — the scenePhase
        // `.background` lifecycle flush — must NOT stamp `now`: doing so let a
        // paused, stale device (e.g. the iOS-app-on-Mac on every window focus-loss)
        // re-assert its old episode with a fresh timestamp and clobber a newer
        // device's now-playing on the server.
        let eventTime = observed ? audioManager.playbackEventTimeForSync : nil

        return Task {
            // Goes out with this episode's CAS baseline and consumes the answer —
            // acks advance the baseline, conflicts route through the reconciler, and a
            // divergence neither side can settle silently reaches the conflict sheet.
            await pushPlaybackWithCAS(
                item: item,
                positionSec: pos,
                durationSec: dur,
                nowPlaying: nowPlaying,
                completed: completed,
                client: syncClient,
                eventTime: eventTime,
                attempt: 1,
                laneWait: laneWait
            )
            logger.info("Synced nowPlaying=\(nowPlaying) completed=\(String(describing: completed)) for: \(item.title)")
        }
    }
    
    /// A stop (`nowPlaying: false`): Clear Everything, removing the current episode, Siri's stop. Read before
    /// `AudioManager.stop()` nils the current item.
    ///
    /// Which episode it clears: the current one, except during a switch whose load has not finished. There the current item
    /// is the INCOMING episode, which this device has not claimed, and the one it last claimed is the episode being left
    /// (`previousItemForSync`); the stop cancels the load, so the clear `handleItemChanged` would have sent never runs.
    /// That episode is cleared here and consumed, so no later load clears it again.
    ///
    /// The sync contract: the position goes out only with the instant it was observed, and a load in flight was never heard.
    /// Without an observation the stop names no position but carries the instant of the tap: a
    /// stop with no stamp skips the server's event-time comparison and lands verbatim, over a newer claim another device made.
    ///
    /// The stop is kept on disk before it is sent: `stop()` nils the item right after, so a stop that fails offline used
    /// to be lost, and the row kept `now_playing = true`. `sendStop` retires it once the server has answered for it, and
    /// `drainStopOutbox` replays it until then with the same stamp.
    ///
    /// A stop of an episode this device only adopted, untouched since, sends nothing and keeps
    /// nothing: it made no claim, so there is none to end, and a clear at the adopted pair would wipe the playing device's
    /// claim. Only another device's row counts (`AudioManager.serverAdoptAwaitsListener`): the Watch has no
    /// sync client, so after its relay the row's `now_playing` is this device's own claim, and the stop goes out as usual. Read
    /// before `AudioManager.stop()` stamps the stop and releases the marker. What the stop does keep is local: the
    /// row it declined (`rememberDeclinedAdopt`), so Case 0 does not adopt the same dead device's row back on the next open.
    /// The stale-restore withhold caps only this device's own restored claim, never another device's row.
    /// - Returns: The in-flight push, or `nil` when nothing is loaded, nothing is owed, or there is no sync client.
    @discardableResult
    private func recordStop(completed: Bool?, laneWait: PlaylistAddWait = .untilItAnswers) -> Task<Void, Never>? {
        guard let current = audioManager.currentItem else { return nil }
        let tap = audioManager.clockNow
        let item: QueueItem
        let positionSec: Double?
        let durationSec: Double?
        let eventTime: Date
        if audioManager.isLoadingNewEpisode, let previous = previousItemForSync {
            let observedAt = previousItemObservedAt
            let adoptedOnly = previousItemAdoptedOnly
            previousItemForSync = nil
            previousItemObservedAt = nil
            previousItemSwitchedAt = nil
            previousItemAdoptedOnly = false
            guard !adoptedOnly else {
                logger.info("⟦STOP⟧ stop during the load of \(current.title): \(previous.title), the episode being left, was only adopted here: no claim to end")
                rememberDeclinedAdopt(of: previous)
                return nil
            }
            logger.info("⟦STOP⟧ stop during the load of \(current.title) clears \(previous.title), the episode being left")
            item = previous
            positionSec = observedAt == nil ? nil : Double(previous.positionSeconds)
            // The previous item's own frozen value: `currentDuration` already belongs to the loading episode.
            durationSec = Self.authoritativePushDuration(frozenSeconds: previous.durationSeconds, liveSeconds: 0)
            eventTime = Self.stopStamp(observed: observedAt,
                                       lastLanded: playbackBaselines.lastLandedWrite(for: previous.audioUrl), tapTime: tap)
        } else {
            guard !audioManager.serverAdoptAwaitsListener(for: current) else {
                logger.info("⟦STOP⟧ \(current.title) was only adopted here: no claim to end")
                rememberDeclinedAdopt(of: current)
                return nil
            }
            // Neither a load in flight nor a finished one whose audio has not started has been heard.
            let observed = audioManager.playbackObservedThisLaunch && !audioManager.isLoadingNewEpisode
                && !audioManager.positionAwaitsObservation
            item = current
            positionSec = observed ? currentPosition : nil
            durationSec = Self.authoritativePushDuration(frozenSeconds: current.durationSeconds, liveSeconds: currentDuration)
            eventTime = Self.stopStamp(observed: observed ? audioManager.playbackEventTimeForSync : nil,
                                       lastLanded: playbackBaselines.lastLandedWrite(for: current.audioUrl), tapTime: tap)
        }
        // A playlist moment never reaches /playback/sync, so it owes no stop. Checked here, because the item a
        // replay rebuilds from the entry no longer knows it was one.
        guard !item.isPlaylistSegment else {
            logger.debug("⟦STOP⟧ skipped — \(item.title) is a playlist moment, which owes no stop")
            return nil
        }
        let owner = stopOutboxOwner
        let entry = PlaybackStopEntry(owner: owner ?? "", item: item, positionSec: positionSec, durationSec: durationSec,
                                      completed: completed, eventTime: eventTime)
        if owner != nil {
            playbackBaselines.recordStop(entry)
            logger.info("⟦STOP⟧ kept \(item.title) until the server answers (position \(positionSec.map { String(Int($0)) } ?? "none", privacy: .public))")
        }
        guard let syncClient else { return nil }
        return Task { _ = await sendStop(entry, client: syncClient, laneWait: laneWait) }
    }

    /// The episodes whose stop is on the wire right now. The immediate send and a drain never send the same one twice at once.
    @ObservationIgnored private var stopsInFlight: Set<String> = []

    /// Whether a stop of `episodeUrl` is on the wire right now. A test seam.
    func hasStopInFlight(for episodeUrl: String) -> Bool { stopsInFlight.contains(episodeUrl) }

    /// Sends one owed stop through the CAS seam with the stamp it was made with, and retires it once the server has answered for
    /// it. It stays owed after a failure that may pass (offline, a timeout, 5xx, 429), a push that was not sent, an answer that
    /// names it nowhere, and a refusal by a row still showing it now-playing that the re-push did not settle.
    ///
    /// An ack retires it whatever the ack says the row holds. An ack reading `nowPlaying: true` means a newer claim
    /// kept the stop out, and that answer is final: a replay would be accepted again and bump the version
    /// under the playing device, whose next push would then be refused. A `conflicts[]` refusal is not that case: it re-pushes
    /// with the conflict's version and the original stamp, and the re-push's answer decides.
    @discardableResult
    private func sendStop(_ entry: PlaybackStopEntry, client: any SyncClient,
                          laneWait: PlaylistAddWait = .untilItAnswers) async -> PlaybackPushOutcome {
        guard stopsInFlight.insert(entry.episodeUrl).inserted else {
            logger.info("⟦STOP⟧ \(entry.title): a stop of this episode is already on the wire — this one stays owed")
            return .notSent
        }
        defer { stopsInFlight.remove(entry.episodeUrl) }
        let outcome = await pushPlaybackWithCAS(
            item: entry.queueItem,
            positionSec: entry.positionSec,
            durationSec: entry.durationSec,
            nowPlaying: false,
            completed: entry.completed,
            client: client,
            eventTime: entry.eventTime,
            attempt: 1,
            laneWait: laneWait
        )
        switch outcome {
        case .acked, .noAnswer, .answeredWithoutAck(serverNowPlaying: .some(false)), .failed(permanent: true):
            playbackBaselines.retireStop(episodeUrl: entry.episodeUrl, owner: entry.owner, stampedAt: entry.eventTime)
            logger.info("⟦STOP⟧ \(entry.title): \(String(describing: outcome), privacy: .public) — answered, retired")
        case .answeredWithoutAck, .failed, .notSent:
            logger.info("⟦STOP⟧ \(entry.title): \(String(describing: outcome), privacy: .public) — still owed")
        }
        return outcome
    }

    /// The profile a stop is owed under, or `nil` when no stop is kept: a gPodder client has no now-playing channel. A paused
    /// YourPods profile, which has no client, still keeps its stops for the sync that resumes it.
    var stopOutboxOwner: String? {
        if let syncClient { return syncClient is GPodderClient ? nil : (settingsManager?.activeProfileId ?? "") }
        return settingsManager?.activeProfile?.profileType == .yourpodsPro ? settingsManager?.activeProfileId : nil
    }

    /// Replays the stops the active profile still owes the server, oldest first, each with the stamp it was made with.
    /// Runs first in YourPods Pro's playback chain, before the launch task's now-playing read, on `.background` and Quit
    /// (`LifecycleSaves`), and when the network comes back. Sends nothing for a gPodder client (`stopOutboxOwner`).
    /// - Parameter client: the orchestrator's client; `nil` takes this player's own.
    /// - Parameter laneWait: `.deadlineThenSkip` for the full sync's step 5a and the lifecycle flush: a stop whose
    ///   episode's playlist add is still pending past `playlistLaneFenceDeadline` stays owed for the next drain.
    func drainStopOutbox(using client: (any SyncClient)? = nil, laneWait: PlaylistAddWait = .untilItAnswers) async {
        // A caller's client that is not the one the player is bound to belongs to a sync that began before the binding
        // changed: the stops (read by the active owner) and the baselines are the active profile's, not that client's.
        // The stops stay owed; the drain `setSyncClient` starts for the new client sends them.
        if let client, client !== syncClient {
            logger.info("Stop drain skipped: the caller's client is not the one the player is bound to")
            return
        }
        guard let client = client ?? syncClient, let owner = stopOutboxOwner else { return }
        for entry in playbackBaselines.pendingStops(owner: owner) {
            // A profile switch mid-drain: the rest belong to an account this client is not for.
            guard !Task.isCancelled, stopOutboxOwner == owner else { break }
            // A 429's Retry-After is still running: each request now would be another 429 into the household's bucket.
            if let remaining = podcastManager?.syncBackoff.remaining(), remaining > 0 { break }
            // Retired or replaced since the list was read (a claim's ack, the immediate send): not this entry's to send.
            guard playbackBaselines.pendingStop(for: entry.episodeUrl, owner: owner) == entry else { continue }
            // A failure that may pass would meet every entry behind it the same way: they wait for the next drain.
            if case .failed(permanent: false) = await sendStop(entry, client: client, laneWait: laneWait) { break }
        }
    }

    /// Whether a stop of the row's episode this device still owes the server outranks the row, so the row's `now_playing` is
    /// not a handoff to adopt: the stop lands over it once it is sent. That holds while the row is no newer than the stop
    /// (equal stamps land verbatim) and when the row has no stamp at all. A row newer than the stop is another device's claim
    /// made after the listener's act. Read by Case 0 (`adoptServerNowPlayingIntoEmptyPlayer`) and Case 2.
    ///
    /// The two are compared as the server holds them. The row's stamp came through the wire's millisecond RFC 3339, which
    /// rounds to the nearest millisecond, so the stop's stamp is rounded the same way: a row carrying this device's own last
    /// claim (the very `Date` the stop is stamped with) reads back up to half a millisecond newer about half the time.
    private func pendingStopOutranks(_ state: ProPlaybackState) -> Bool {
        guard let owner = stopOutboxOwner,
              let stop = playbackBaselines.pendingStop(for: state.episodeUrl, owner: owner) else { return false }
        // The row's event time, or its arrival time for a row that never had one.
        guard let rowTime = state.clientUpdatedAtDate ?? state.updatedAtDate else { return true }
        return rowTime <= Self.atWirePrecision(stop.eventTime)
    }

    /// The server row this device last adopted, so an adopt-only stop can name the row it declines. One at a time,
    /// like the engine's marker it goes with (`AudioManager.adoptedAwaitingListener`). Set where a server row is adopted, read
    /// and consumed by `rememberDeclinedAdopt`. Not persisted: what outlives a relaunch is the dismissal
    /// (`PlaybackBaselineStore.recordDismissedAdopt`).
    @ObservationIgnored private var adoptedServerRow: ProPlaybackState?

    /// A stop sends nothing for of an episode this device only adopted, and keeps no stop. So the one guard
    /// Case 0 had against adopting a stopped episode back, an owed stop (`pendingStopOutranks`), reads an empty outbox, and the
    /// next warm open, sync or launch adopted the same dead device's row again, for up to a day. This remembers the row that was
    /// adopted, by profile, episode and version, and Case 0 skips exactly that row until it changes
    /// (`rowWasDeclinedHere`). Nothing goes on the wire: the stop still sends nothing, and a live device's claim stays untouched. Nothing is
    /// remembered for an adopt that was not a now-playing server row (the Watch's relay, a CAS adopt), nor where no stop outbox
    /// is kept (a gPodder client).
    private func rememberDeclinedAdopt(of item: QueueItem) {
        guard let row = adoptedServerRow, row.episodeUrl == item.audioUrl, row.nowPlaying == true,
              let owner = stopOutboxOwner else { return }
        adoptedServerRow = nil
        playbackBaselines.recordDismissedAdopt(DismissedAdopt(owner: owner, row: row, dismissedAt: Date()))
        logger.info("⟦STOP⟧ \(item.title): the row adopted here was declined — Case 0 skips it until the row changes")
    }

    /// Whether the listener declined this very row (`rememberDeclinedAdopt`). Read by Case 0 only. Case 2 needs no such check:
    /// a different episode can be loaded here after the stop only by a later act of the listener, which puts this device's last
    /// local change past the dead row's stamp, and the freshness gate (`flaggedRowIsFresh`) passes only a row within 5 s of it.
    private func rowWasDeclinedHere(_ state: ProPlaybackState) -> Bool {
        guard let owner = stopOutboxOwner else { return false }
        return playbackBaselines.isDismissed(state, owner: owner)
    }

    /// `date` as it reads back after the push encoder's RFC 3339 with fractional seconds (`YourPodsProClient`): rounded to
    /// the millisecond. Only for comparing with a stamp read from the server; stamps this device compares with each other
    /// stay exact.
    private nonisolated static func atWirePrecision(_ date: Date) -> Date {
        let wire = ISO8601DateFormatter()
        wire.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return wire.date(from: wire.string(from: date)) ?? date
    }

    /// The stamp of a "stop" push (`nowPlaying: false`): Clear Everything, removing the current episode, Siri's stop.
    ///
    /// The server drops a stop whose stamp is strictly older than the row's and accepts an equal or newer
    /// one. The playback clock freezes at the last transition while paused, but a write this device got
    /// acknowledged since (a paused scrub's progress row is moved past the device's newest row so that it
    /// outranks it) leaves the row newer than that, and a stop carrying the frozen time would be dropped and
    /// leave the flag on. So the stop carries the later of the two: the very same `Date` that was sent with
    /// the landed write, never a rounded copy, because the comparison is exact. An item nothing this launch
    /// observed has no observation to stamp, so its stop carries `tapTime`, the instant of the listener's act:
    /// a stop with no stamp lands verbatim, over a newer claim from another device.
    nonisolated static func stopStamp(observed: Date?, lastLanded: Date?, tapTime: Date) -> Date {
        guard let observed else { return tapTime }
        guard let lastLanded, lastLanded > observed else { return observed }
        return lastLanded
    }

    /// The now-playing push for the paths no listener started: the `.background` flush and Quit.
    ///
    /// The sync contract: sends nothing for an item nothing this launch touched, one restored
    /// from disk and left alone. Its position is the last persist's and its stamp is the previous
    /// launch's last transition, so the pair describes no observation, and CAS applies a push
    /// verbatim. On 2026-10-06 one such push rewound a newer conflict resolution.
    /// - Returns: The in-flight push, or `nil` when nothing was started.
    @discardableResult
    func syncObservedNowPlayingToProServer(laneWait: PlaylistAddWait = .untilItAnswers) -> Task<Void, Never>? {
        guard audioManager.playbackObservedThisLaunch else {
            logger.debug("Now-playing push skipped — nothing this launch touched \(self.audioManager.currentItem?.title ?? "the player")")
            return nil
        }
        return syncNowPlayingToProServer(laneWait: laneWait)
    }

    /// Whether a Quit has ended this device's now-playing claim. Set once, by `syncNowPlayingForQuit`, and never cleared:
    /// `MacQuitCoordinator.run` always replies `true`, so the process is gone either way. `pushPlaybackWithCAS` withholds every
    /// later claim while it is set, as the web's `pageGone` does. Not observed: nothing in a view reads it.
    @ObservationIgnored private(set) var claimEndedByQuit = false

    /// The now-playing push for the Mac's Quit (`LifecycleSaves.pushPendingState(quitting: true)`). Quit while playing, or while
    /// meaning to play (a stall or a stream recovery dies with the process too, and the web's `isPlaying` is the play intent),
    /// ends this device's claim: it records a stop at the last observation through the durable stop outbox (`recordStop`) instead
    /// of re-claiming, and `claimEndedByQuit` then withholds every later claim in this process. Quit while paused keeps today's
    /// push, as the web keeps the claim on a paused close.
    /// - Returns: The in-flight push, or `nil` when nothing was started.
    @discardableResult
    func syncNowPlayingForQuit(laneWait: PlaylistAddWait = .untilItAnswers) -> Task<Void, Never>? {
        guard audioManager.isPlaying || audioManager.intendsPlayback else {
            return syncObservedNowPlayingToProServer(laneWait: laneWait)
        }
        claimEndedByQuit = true
        logger.info("⟦QUIT⟧ Quit while playing ends the claim on \(self.audioManager.currentItem?.title ?? "nothing")")
        return syncNowPlayingToProServer(nowPlaying: false, laneWait: laneWait)
    }

    /// Overload that also clears the previous episode's nowPlaying state.
    /// Called when the user manually switches episodes or auto-advance fires.
    /// - Returns: The new episode's push, so a test can `await` it. The previous episode's clear runs
    ///   in its own Task. Its one production caller ignores the result.
    @discardableResult
    func syncNowPlayingToProServer(nowPlaying: Bool = true, clearingPrevious previousItem: QueueItem?) -> Task<Void, Never>? {
        // Clear the previous episode's nowPlaying before setting the new one, unless it was only adopted here
        // when it was left (`trackPreviousItem`), the Case 2 handoff's own switch included: this device never claimed it. Nothing
        // is remembered for Case 0 here: the incoming episode's claim clears an older now-playing row on the server
        // (the server's now-playing exclusivity), so the adopted row stops being one.
        if let previousItem, previousItemAdoptedOnly {
            logger.info("⟦STOP⟧ \(previousItem.title), the episode left, was only adopted here: no claim to end")
        } else if let previousItem, let syncClient {
            let prevPos = Double(previousItem.positionSeconds)
            // Same authoritative-duration shape as every other push site, but with
            // **no** live duration folded in, deliberately: this overload runs from
            // `handleItemChanged`, i.e. from `AudioManager.onItemChanged`, which
            // `playEpisode` fires *after* it has re-seeded `currentDuration` to the
            // NEWLY loaded episode's length. Passing `currentDuration` here would
            // stamp the new episode's duration onto the previous episode's row — a
            // worse corruption than the short frozen value this helper exists to
            // avoid. The previous item's own frozen value is the only duration this
            // site legitimately knows.
            let prevDur = Self.authoritativePushDuration(
                frozenSeconds: previousItem.durationSeconds, liveSeconds: 0
            )
            // Captured synchronously, BEFORE the Task: the sync contract requires
            // `clientUpdatedAt` to be the instant `prevPos` was OBSERVED, not the
            // instant this push is built or sent. `previousItemObservedAt` was
            // stamped by `trackPreviousItem` while the previous episode was still
            // `currentItem` — the true observation instant. Reading the property
            // itself from *inside* the Task below would be unsafe: `handleItemChanged`
            // clears it right after this call returns, and a later episode switch can
            // overwrite it with a different episode's instant before this Task runs.
            let observedAt = previousItemObservedAt
            // Captured beside it, for the same reason: the instant of the switch, a listener's act.
            let switchedAt = previousItemSwitchedAt
            Task {
                // Also a position assertion, so it carries a baseline like any other. An
                // adopt landing here is skipped by `applyPlaybackAdopt` — this episode is
                // by definition no longer the loaded one — which is the correct outcome:
                // the server's value stands and the baseline records the agreement.
                await pushPlaybackWithCAS(
                    item: previousItem,
                    // The position goes out only with the instant it was observed.
                    // Without one the clear asserts only the flags.
                    positionSec: observedAt == nil ? nil : prevPos,
                    durationSec: prevDur,
                    nowPlaying: false,
                    completed: nil,
                    client: syncClient,
                    // `Date()` here (evaluated when this Task body RUNS, not when it
                    // was created) was the bug: this Task is launched from
                    // `handleItemChanged`, i.e. `AudioManager.onItemChanged`, which
                    // `playEpisode` fires only after the INCOMING episode's full async
                    // load (URL redirect resolution + asset load + `await player.seek`)
                    // completes. A fresh `Date()` reported the OUTGOING episode's
                    // playhead as observed seconds-to-minutes after it actually was —
                    // an inflated stamp that could beat a genuinely newer position
                    // another device wrote for that same episode under the server's
                    // event-time merge. Without an observation the position is left out
                    // above (the old `Date()` fallback stamped an old playhead as brand
                    // new), and the clear carries the instant of the switch instead: an
                    // unstamped clear lands verbatim over a newer claim from another device.
                    // nil only for a switch nothing tracked.
                    eventTime: observedAt ?? switchedAt,
                    attempt: 1
                )
                logger.info("Cleared nowPlaying for previous: \(previousItem.title)")
            }
        }
        // Now set the new episode as nowPlaying
        return syncNowPlayingToProServer(nowPlaying: nowPlaying)
    }
    
    /// Sends `completed: true, nowPlaying: false` for a specific finished episode.
    /// Unlike `syncNowPlayingToProServer`, this takes the completed item explicitly
    /// rather than reading `audioManager.currentItem` (which may have already
    /// auto-advanced to the next episode).
    ///
    /// The old code called `syncNowPlayingToProServer(completed: true)`
    /// which read `audioManager.currentItem` — but auto-advance had already changed
    /// it to the NEXT episode, so `completed: true` was sent for the wrong episode.
    /// - Parameter authoritativeDurationSec: the finished episode's length as
    ///   `authoritativePushDuration` resolved it, captured by the caller **before**
    ///   any transition. It is a parameter and not a re-read of
    ///   `audioManager.currentDuration` for exactly the reason the item is a
    ///   parameter: auto-advance may already have moved on, and this method is also
    ///   reachable for an episode that was never the loaded one. `nil` means "no
    ///   usable duration on either side".
    ///
    ///   Not defaulted: every caller must decide what the finished episode's length
    ///   was. A default here would silently re-introduce the short frozen value.
    /// - Parameter reportedPositionSec: where the listener actually got to — the
    ///   same number the gPodder `EpisodeAction` for this completion carries. The
    ///   `/playback` row used to derive its position from the duration alone
    ///   (`positionSec: durationSec ?? 0`), so with no usable duration the two
    ///   pushes for one completion disagreed: the action said 1800, the row the web
    ///   player reads said 0 — "restart from the beginning". Handing it in makes
    ///   them agree by construction. Also not defaulted, for the same reason.
    func syncCompletedEpisodeToProServer(
        _ item: QueueItem,
        authoritativeDurationSec: Double?,
        reportedPositionSec: Double?
    ) {
        // Enqueue into the durable completion outbox instead of fire-and-forget Task.
        // App Check 403 / network failures / background cancellation previously silently
        // dropped the push; the outbox retries it on the next sync cycle.
        // The player has no client of its own while the profile is paused (the Sync Unlock gate), but the completion is
        // still queued: the profile resumes with its history.
        guard syncClient != nil || podcastManager?.recordsPlayStateForUpload == true else { return }
        // Only a YourPods profile drains the completion outbox; on gPodder the finish is the `play` at `position == total`.
        // With the guard above this is `queuesCompletionsForUpload`: the player's client is the manager's.
        guard podcastManager?.episodeActionSync.completionIsServerAuthoritative == true else {
            logger.debug("Skipped queueing a completion for \(item.title): not a YourPods profile")
            return
        }

        // `drainCompletionOutbox` sends `durationSec` as the episode's length and
        // `positionSec` as where the listener got to on `POST /playback` — the row
        // the web player and every other device read back. A stale, short
        // `<itunes:duration>` here reports the listener as finishing 26 minutes into
        // a 40-minute episode, and disagrees with the `EpisodeAction` the same
        // completion sends. The position is carried explicitly rather than derived
        // from the duration for the same reason: derived, it collapsed to 0 exactly
        // when no duration was usable.
        // The same three values the periodic push sends for this item, placeholders left out.
        let rowMetadata = PlaybackRowMetadata(item)
        let pending = PendingCompletion(
            podcastUrl: item.podcastUrl,
            episodeUrl: item.audioUrl,
            episodeGuid: item.id,
            durationSec: authoritativeDurationSec,
            eventTime: Date(),
            // Where the listener actually got to. `reportedPositionSec` is what the
            // caller observed; failing that the episode finished, so its end is the
            // position; failing *that* the feed declared no duration and the playhead
            // this item was left at is the only thing anyone observed. The chain never
            // bottoms out at 0, which reads as "restart from the beginning" on the one
            // row the web player and every other device read back.
            // See `PendingCompletion.positionSec`.
            positionSec: reportedPositionSec
                ?? authoritativeDurationSec
                ?? Double(item.positionSeconds),
            title: rowMetadata.title, podcastTitle: rowMetadata.podcastTitle, artUrl: rowMetadata.artUrl
        )
        podcastManager?.enqueueCompletion(pending)
        logger.info("Enqueued completion for finished episode: \(item.title)")
    }
    
    /// The episode most recently left, carrying the position it was actually left at.
    ///
    /// Read by `handleItemChanged` to clear that episode's `nowPlaying` on the server.
    /// Written only by `trackPreviousItem`, from `AudioManager.onItemWillChange` — the one
    /// moment the outgoing episode and its live position both still exist.
    ///
    /// It used to be a copy of the *incoming* item, stamped when that episode became
    /// current, so by the time it was read it held a resume position rather than a
    /// listened-to one. `QueueItem` is a struct: the 5-second progress tracker updates
    /// `audioManager.currentItem`, and this copy never saw any of it.
    private(set) var previousItemForSync: QueueItem?

    /// The wall-clock instant `previousItemForSync`'s position was actually OBSERVED —
    /// `audioManager.playbackEventTimeForSync` at the moment `trackPreviousItem` ran.
    ///
    /// The sync contract: `clientUpdatedAt` must be when the accompanying `positionSec`
    /// was observed, never when the push that carries it was built or sent. This is the
    /// only safe place to read `playbackEventTimeForSync` for the clearing push in
    /// `syncNowPlayingToProServer(clearingPrevious:)`: `trackPreviousItem` runs from
    /// `AudioManager.onItemWillChange`, while the outgoing episode is still `currentItem`
    /// and BEFORE `playEpisode`'s first suspension point. Reading the same property later
    /// — e.g. from the push site's `Task` body — would read the WRONG episode's stamp,
    /// because `playEpisode` re-stamps this clock (`AudioManager.swift:1153`) for the
    /// INCOMING episode before `onItemChanged` fires.
    private(set) var previousItemObservedAt: Date?

    /// The instant of the switch that left `previousItemForSync`, on the playback clock. The stamp of its clear when this
    /// launch never observed it (`previousItemObservedAt` nil): the position stays out, but a clear with no stamp lands
    /// verbatim over a newer claim from another device. Set and consumed with `previousItemForSync`.
    private(set) var previousItemSwitchedAt: Date?

    /// Whether `previousItemForSync` was only adopted here, from another device's row, when it was left
    /// (`AudioManager.serverAdoptAwaitsListener`), read before the incoming load's stamp releases the engine's marker. Its clear
    /// then sends nothing. The Watch's relay is not one. Set and consumed with `previousItemForSync`.
    private(set) var previousItemAdoptedOnly = false

    /// Store the outgoing item as "previous" before an episode switch, at its true position.
    ///
    /// `forceSyncProgress` first: it writes the exact `currentPosition` into
    /// `audioManager.currentItem`, the Episode model and disk, bypassing the 5-second and
    /// 60-second throttles. Without it the recorded position is up to five seconds behind,
    /// and — on a manual skip, which no longer reports a completion — nothing else would
    /// flush the outgoing episode's place before the next episode loads over it.
    func trackPreviousItem(_ item: QueueItem) {
        guard !item.isPlaylistSegment else { return }
        // Close the outgoing episode's listening segment now, while it is still `currentItem`
        // and `currentPosition` is where it was left. `playEpisode` swaps `currentItem` before
        // the load and fires `onItemChanged` only after it, so a close there reads the
        // INCOMING episode against the outgoing start: A's listening credited to B.
        closeAndRecordSegment()
        forceSyncProgress()
        previousItemForSync = audioManager.currentItem ?? item
        // `playbackEventTimeForSync`, NOT `Date()`: while playing it returns `now()` —
        // the true observation instant, matching the position `forceSyncProgress` just
        // flushed. While paused it returns the frozen last-change time, so a paused
        // device correctly declines to claim a fresh observation instead of stamping
        // "now" over a position that hasn't actually moved. See the property doc for why
        // capturing it HERE (and only here) is safe.
        //
        // The sync contract: nil when nothing this launch touched playback. This runs from
        // `onItemWillChange`, before the incoming load stamps, so the flag still describes
        // the outgoing item, and a restored, untouched one has only the previous launch's
        // stamp beside its restored playhead.
        //
        // Nil too while the outgoing playhead has not been heard: a play
        // or a load stamps the clock before any audio, so a switch before the first tick would send
        // the restored or saved snapshot as heard. A load of another episode marks its playhead unheard
        // before it first suspends, so leaving an episode whose load is still in flight is covered too.
        // Not `!isLoadingNewEpisode` as `recordStop` reads it: the INCOMING load has already raised it
        // here. The clear then names no position and carries `previousItemSwitchedAt`.
        let outgoingWasHeard = audioManager.playbackObservedThisLaunch && !audioManager.positionAwaitsObservation
        previousItemObservedAt = outgoingWasHeard ? audioManager.playbackEventTimeForSync : nil
        previousItemSwitchedAt = audioManager.clockNow
        previousItemAdoptedOnly = previousItemForSync.map { audioManager.serverAdoptAwaitsListener(for: $0) } ?? false
    }
    
    /// Immediately flushes any pending stats events to the Pro server.
    ///
    /// Called on:
    /// - App entering background (`.scenePhase == .background`)
    /// - Playback pause
    /// - Episode end / auto-advance
    ///
    /// No-op if the user is not authenticated with a YourPods Pro client,
    /// or if there are no pending events to upload.
    ///
    /// - Returns: The in-flight upload, so a caller that must not move on before it finishes
    ///   can `await` its `value`, or `nil` without a Pro client, when nothing was started.
    ///   Every other caller ignores the result.
    @discardableResult
    func flushStatsIfAuthenticated() -> Task<Void, Never>? {
        guard let syncClient, let binding = statsUploadBinding(for: syncClient) else { return nil }

        return Task { _ = await uploadStats(binding) }
    }

    /// Overload that accepts a pre-fetched server state captured BEFORE the
    /// nowPlaying push (Step 5b). This prevents the push from overwriting the
    /// server's `completed: true` flag before reconciliation can read it.
    ///
    /// - Parameter preFetchedState: The server state captured before Step 5b pushed.
    ///   This method uses it directly instead of calling `getCurrentPlayback()`.
    func reconcileNowPlayingWithServer(preFetchedState: ProPlaybackState?) async {
        // No early-return on an empty player: performReconciliation now adopts the
        // server's now-playing episode into an empty mini player (web→iOS handoff,
        // Case 0). Use the pre-fetched state directly, with no second now-playing read. The
        // reconcile can still read the loaded episode's own row on the fallback's path, and an adopt
        // loads the episode (see `performReconciliation`).
        await performReconciliation(with: preFetchedState)
    }

    /// The Mac's now-playing pull: refocus (`MacForegroundSync`, and the iPad app on a Mac's `.nowPlayingPull`) and the menu-bar
    /// panel (`refreshFromServerForPanel`). It reads as the warm open does: one read at a time, both GETs within
    /// `warmOpenNowPlayingReadTimeout`, and an answer after a listener act is dropped. `foregroundAction` and the panel never
    /// start it alongside a full sync or the launch pull.
    ///
    /// Uses the server's `completed` flag as the authoritative signal — no client-side
    /// heuristics (95% threshold, action map, etc.).
    ///
    /// Cases:
    /// 0. Local player is empty → adopt the server's now-playing episode (web→iOS
    ///    handoff): load it paused at the server position. Never interrupts audio.
    /// 1. Server's current episode is `completed: true` → mark played, advance, but only when the
    ///    row names the loaded episode: a completed row for another episode keeps local as it is,
    ///    and is neither a Case 2 switch nor a fallback read
    /// 2. Server's current episode is different from local → load server's episode, but only
    ///    when the server marks it `nowPlaying == true` (a `nowPlaying: false` fallback row is
    ///    history, not a handoff — unless it is strictly newer than the loaded episode's own
    ///    row and anything this device observed: `adoptFallbackIfListenedMoreRecently`),
    ///    and only when the row's event time (`clientUpdatedAt ?? updatedAt`) is no more than 5 s
    ///    older than this device's last local change (`flaggedRowIsFresh`); otherwise keep
    ///    local and log. Do NOT mark local as played — it may be legitimately in progress on this device
    /// 3. Server returns nil (no active playback) → no-op (nil ≠ completed;
    ///    server may not have received our nowPlaying push yet, or may have no state)
    /// 4. Same episode, different position → reconcile using syncConflictStrategy
    /// 5. Not a Pro client → no-op
    ///
    /// The busy guard (`loadedItemBusyReason`: playing, loading, or meant to play) is applied per-case
    /// rather than globally:
    /// - `completed: true` + playing → defer (never mark playing episode as completed)
    /// - Different episode + playing → log and defer to queue sync
    /// - Same episode + playing → no-op (don't seek during active playback)
    /// - All cases when paused → full reconciliation
    func reconcileNowPlayingWithServer() async {
        // gPodder/Vault have no /playback/current endpoint, and an empty player is a valid adopt case (Case 0): both are
        // handled inside the shared body.
        await reconcileNowPlayingWithinReadBudget(trigger: "refocus or menu bar")
    }

    // MARK: - Bounded now-playing reconcile (warm open, Mac refocus and menu bar)

    /// What a bounded reconcile's reads race: `SyncLifecyclePolicy.warmOpenNowPlayingReadTimeout` on the clock, started once per
    /// reconcile (the warm open, the Mac refocus or the menu-bar pull), with its first read. A seam: a test ends it itself, so no
    /// test waits out the real timeout. Only the full sync's 5e reads on URLSession's own timeout.
    @ObservationIgnored var warmOpenReadDeadline: @Sendable () async -> Void = {
        try? await Task.sleep(for: SyncLifecyclePolicy.warmOpenNowPlayingReadTimeout)
    }

    /// Bounded reconciles started and not yet finished. A counter, like `launchPullsInFlight`.
    @ObservationIgnored private var warmOpenReconcilesInFlight = 0

    /// Whether a bounded now-playing reconcile (the warm open, the Mac refocus or the menu-bar pull) is running. Until it ends
    /// (its reads answer, fail, time out or are cancelled), the policy starts no other
    /// (`SyncLifecyclePolicy.shouldPerformWarmOpenNowPlayingPull`), and neither does a reconcile started anyway.
    var isWarmOpenReconcileInFlight: Bool { warmOpenReconcilesInFlight > 0 }

    /// What a bounded read of the warm open, the Mac refocus or the menu-bar pull came back with.
    private enum WarmOpenRead: Sendable {
        case answered(ProPlaybackState?)
        case failed(String)
        case timedOut
    }

    /// How the fallback adopt reads the loaded episode's own row, given its URL. Nil when the caller was cancelled during
    /// the read. Only the warm open and the Mac refocus/menu-bar pull pass one, bounded by their deadline; the full sync's 5e
    /// reads through the client, on URLSession's own timeout.
    private typealias LoadedRowReader = @MainActor (_ episodeUrl: String) async -> WarmOpenRead?

    /// iPhone and iPad warm open inside the full-sync debounce: the now-playing reconcile, a bounded
    /// `GET /playback/current`, so phone, then the web, then the phone again picks up the web's place without waiting for the
    /// next full sync. Pull only: no push and no orchestrator step, beside the Mac refocus pull. The adopt rules are
    /// `performReconciliation`'s, as for every other caller: an empty player takes only a `nowPlaying: true` row, never the
    /// fallback; a loaded one moves only to a strictly newer row, or as `syncConflictStrategy` says (Ask may raise the sheet,
    /// as the full sync's reconcile would); a busy one is never moved; and what it adopts claims nothing until the listener
    /// acts.
    ///
    /// It never stalls the app. It runs in the warm open's own task, which nothing waits on.
    /// - Its reads race one deadline, `warmOpenReadDeadline`, started with the first: the now-playing read, and the fallback's read of
    ///   the loaded episode's own row when that answer is a `nowPlaying: false` row for another episode
    ///   (`adoptFallbackIfListenedMoreRecently`). At the deadline the read still out is cancelled and abandoned, even if it
    ///   never answers, and local state stays as it is. So a warm open's reads end within `warmOpenNowPlayingReadTimeout` in all.
    /// - A cancel (`.background` cancels the warm open) ends it at once, during either read.
    /// - A failure, a timeout or a 429 pause skips it, with no retry on this open: the next warm open or full sync tries again.
    /// - An answer that arrives after the listener acted is dropped whole: no seek, no adopt, no sheet. An act is anything that
    ///   moves `AudioManager.localPlaybackEvents` (play, a pause that changes playback, seek, skip, a load, a stop) or changes
    ///   the loaded episode; a pause on an idle player changes nothing. So is an answer that arrives after the account changed.
    /// - While another bounded reconcile runs, it starts none.
    ///
    /// The Mac refocus and menu-bar pull (`reconcileNowPlayingWithServer()`) run this same body.
    func reconcileNowPlayingOnWarmOpen() async {
        await reconcileNowPlayingWithinReadBudget(trigger: "warm open")
    }

    /// The bounded body of the warm open (`reconcileNowPlayingOnWarmOpen`) and of the Mac refocus and menu-bar pull
    /// (`reconcileNowPlayingWithServer()`). `trigger` only names the caller in the `⟦RECONCILE⟧` logs.
    private func reconcileNowPlayingWithinReadBudget(trigger: String) async {
        let stillOwned = capturePlaybackSyncOwnership()
        guard await awaitQueueForCurrentBinding(), stillOwned() else { return }
        guard !isWarmOpenReconcileInFlight else {
            logger.info("⟦RECONCILE⟧ \(trigger, privacy: .public): a now-playing read is already out — not starting another")
            return
        }
        guard let client = syncClient else { return }
        if let remaining = podcastManager?.syncBackoff.remaining(), remaining > 0 {
            logger.info("⟦RECONCILE⟧ \(trigger, privacy: .public): paused \(Int(remaining.rounded(.up)))s more by a 429's Retry-After — keeping local state")
            return
        }
        warmOpenReconcilesInFlight += 1
        defer { warmOpenReconcilesInFlight -= 1 }
        // gPodder and Vault have no `/playback/current`.
        guard await client.supportsPlaybackReconciliation, stillOwned() else { return }

        // One budget for every read this reconcile makes: the deadline starts with the first read and bounds the fallback's
        // per-episode read too, so no second timer starts. Ending the reconcile ends it.
        let readDeadline = warmOpenReadDeadline
        let deadline = Task { await readDeadline() }
        defer { deadline.cancel() }

        let actsBeforeRead = audioManager.localPlaybackEvents
        let episodeBeforeRead = audioManager.currentItem?.id
        let serverState: ProPlaybackState?
        switch await Self.boundedRead({ try await client.getCurrentPlayback() }, before: deadline) {
        case .answered(let state)?:
            serverState = state
        case .timedOut?:
            logger.info("⟦RECONCILE⟧ \(trigger, privacy: .public): no now-playing answer within \(String(describing: SyncLifecyclePolicy.warmOpenNowPlayingReadTimeout), privacy: .public) — abandoned the read, keeping local state")
            return
        case .failed(let message)?:
            logger.error("⟦RECONCILE⟧ \(trigger, privacy: .public): the now-playing read failed — keeping local state: \(message)")
            return
        case nil:
            logger.info("⟦RECONCILE⟧ \(trigger, privacy: .public): cancelled during the now-playing read — keeping local state")
            return
        }
        guard stillOwned(), syncClient === client,
              audioManager.localPlaybackEvents == actsBeforeRead,
              audioManager.currentItem?.id == episodeBeforeRead else {
            logger.info("⟦RECONCILE⟧ \(trigger, privacy: .public): the answer came back after the listener acted or the account changed (cancelled=\(Task.isCancelled, privacy: .public) sameClient=\(self.syncClient === client, privacy: .public) listenerActed=\(self.audioManager.localPlaybackEvents != actsBeforeRead, privacy: .public) sameEpisode=\(self.audioManager.currentItem?.id == episodeBeforeRead, privacy: .public)) — dropping it, keeping local state")
            return
        }
        await performReconciliation(with: serverState, readingLoadedRow: { episodeUrl in
            await Self.boundedRead({ try await client.getPlaybackState(episodeUrl: episodeUrl) }, before: deadline)
        })
    }

    /// Races `read` against `deadline` and returns whichever ends first, without waiting for the other. A read still out at the
    /// deadline is cancelled and abandoned, even one that ignores cancellation, which a task group would wait for. Nil when the
    /// caller is cancelled first. The deadline is shared, not owned: every read of one bounded reconcile races the one it started, and
    /// this never cancels it. Its watcher stays parked on the deadline until that ends, which the reconcile makes it do on its
    /// way out.
    private static func boundedRead(
        _ read: @escaping @Sendable () async throws -> ProPlaybackState?,
        before deadline: Task<Void, Never>
    ) async -> WarmOpenRead? {
        let (outcomes, outcome) = AsyncStream.makeStream(of: WarmOpenRead.self)
        let reader = Task {
            do {
                outcome.yield(.answered(try await read()))
            } catch {
                outcome.yield(.failed(error.localizedDescription))
            }
        }
        Task {
            await deadline.value
            outcome.yield(.timedOut)
        }
        defer {
            reader.cancel()
            outcome.finish()
        }
        for await first in outcomes {
            return first
        }
        return nil
    }

    /// The reconcile itself, shared by the full sync's 5e (`reconcileNowPlayingWithServer(preFetchedState:)`), the Mac refocus
    /// and menu-bar pull (`reconcileNowPlayingWithServer()`) and the warm open (`reconcileNowPlayingOnWarmOpen`). It takes the
    /// server's now-playing row as given. Its one read of its own is on the fallback's path (a `nowPlaying: false` row for another
    /// episode): the read of the loaded episode's own row (`adoptFallbackIfListenedMoreRecently`). `readingLoadedRow` makes
    /// that read. Nil reads through the client, on URLSession's own timeout, as only the full sync's 5e does; the warm open and
    /// the Mac refocus/menu-bar pull pass one bounded by their deadline.
    /// An adopt (Case 0, Case 2, the fallback) also loads the server's episode (`AudioManager.playEpisode`), which resolves its URL's
    /// redirect chain over the network, outside that bound.
    private func performReconciliation(with serverState: ProPlaybackState?, readingLoadedRow: LoadedRowReader? = nil) async {
        guard await awaitQueueForCurrentBinding() else { return }
        // A playlist owns the player: the server's now-playing describes an EPISODE, and
        // adopting it would replace the moment (or move its playhead). The playlist has
        // its own position route; an episode reconcile resumes once the session ends.
        guard !isPlaylistPlaybackActive else {
            logger.info("⟦RECONCILE⟧ skipped — a playlist is playing")
            return
        }
        // Diagnostic boundary log (cross-device handoff): records the exact inputs
        // to the adopt decision so a "device stayed stale" report can be pinned to a
        // specific branch from the field log alone. Public fields are non-PII
        // discriminators (presence + does-server-differ-from-local, which is the
        // Case 2 trigger); the human-readable titles are default-private (redacted
        // in archived/exported logs).
        let localItem = self.audioManager.currentItem
        logger.info("reconcileNowPlaying: ENTER localPresent=\(localItem != nil, privacy: .public) playing=\(self.audioManager.isPlaying, privacy: .public) transition=\(self.audioManager.isInEpisodeTransition, privacy: .public) serverPresent=\(serverState != nil, privacy: .public) serverDiffersFromLocal=\(serverState?.episodeUrl != localItem?.audioUrl, privacy: .public) serverNowPlaying=\(serverState?.nowPlaying.map(String.init) ?? "nil", privacy: .public) serverCompleted=\(serverState?.completed.map(String.init) ?? "nil", privacy: .public) local='\(localItem?.title ?? "nil")' server='\(serverState?.title ?? "nil")'")
        // Case 0: Empty player — adopt the server's now-playing episode if present.
        // This is the per-sync analogue of restoreNowPlayingFromProServer (which runs
        // only at login / fresh-device). Without it, a web-set now-playing never reaches
        // an iOS device whose player is empty (queue consumed, or nothing started this
        // session): the server state would be fetched and silently discarded — the user
        // picks up iOS to an empty mini player. Safe by construction: an empty player is
        // never actively playing, so this can't interrupt audio.
        guard let currentItem = audioManager.currentItem else {
            await adoptServerNowPlayingIntoEmptyPlayer(serverState)
            return
        }
        // "Is this device busy with its own episode?" — NOT the same question as `isPlaying`.
        // An episode the user has just tapped is not playing for most of its life: it is
        // resolving a redirect chain, then buffering. `playEpisode` publishes `currentItem`
        // before it suspends, so inside that window a reconcile sees a fully-formed local
        // item that merely looks paused, and every case below reads that as licence to act.
        // That is the field report this guard exists for — the user starts an episode from
        // search, a sync cycle lands mid-load, and the player is handed to the server's
        // episode while the tapped one keeps the metadata. A transition is a local change in
        // progress, exactly like playback: defer to it the way `syncProgress` and
        // `updateLocalProgress` already do, and reconcile on the next cycle when the load has
        // settled and this device's state is actually knowable.
        //
        // The answer is `loadedItemBusyReason`, which also counts a player that MEANS to play: a stream-recovery
        // backoff or a stall holds `isPlaying` false. 5c (`clearPlayedEpisodesFromQueue`) already defers its clear
        // on that intent, and Case 4 below then stopped the same item in the same cycle; Case 2's `playEpisode`
        // cancels the parked retry. One predicate for every case here, the fallback read and the adopt.
        let busyReason = loadedItemBusyReason
        let isBusyLocally = busyReason != nil

        if let state = serverState {
            if state.completed == true {
                // Case 1: Server says the current episode is finished
                //
                // A completed row is evidence about the episode it NAMES. Another
                // episode's finish says nothing about the loaded one, which stays as it is. It
                // returns here, and does not fall through to Case 2: that would load a finished
                // episode, and its `nowPlaying == false` path is the fallback's per-episode read.
                guard state.episodeUrl == currentItem.audioUrl else {
                    logger.info("reconcileNowPlaying: server row for '\(state.title ?? "?")' is completed and not the loaded episode — keeping local")
                    return
                }
                guard !isBusyLocally else {
                    logger.info("reconcileNowPlaying: server=completed but local is \(busyReason ?? "busy", privacy: .public) (playing=\(self.audioManager.isPlaying, privacy: .public) transition=\(self.audioManager.isInEpisodeTransition, privacy: .public)) — deferring")
                    return
                }
                logger.info("reconcileNowPlaying: server reports completed — marking as played")
                markCurrentEpisodeAsPlayed(fromSync: true)
            } else if state.episodeUrl != currentItem.audioUrl {
                // Case 2: Server is playing a different episode
                guard !isBusyLocally else {
                    // Log and defer — queue sync will handle item membership.
                    // Don't interrupt active playback, or a load on its way to becoming it.
                    logger.info("reconcileNowPlaying: server has '\(state.title ?? "?")' but local is \(busyReason ?? "busy", privacy: .public) with '\(currentItem.title)' (playing=\(self.audioManager.isPlaying, privacy: .public) transition=\(self.audioManager.isInEpisodeTransition, privacy: .public)) — deferring to queue sync")
                    return
                }
                // Only a row the server marks now-playing is a handoff. When no device is
                // playing, `/playback/current` falls back to the newest UNFINISHED row with
                // `nowPlaying: false` — history, not intent. Switching to it walks a paused
                // mini player back to an older episode. Same bar as Case 0
                // (`adoptServerNowPlayingIntoEmptyPlayer`); a missing field is not a handoff.
                //
                // The one exception is an EXPLICIT `false`: the web
                // paused an episode and its flag cleared before this device was picked up, so the
                // row IS where the listener last was. It is history only if it is not newer than the
                // loaded episode's own row. A `nil` never reaches the read.
                if state.nowPlaying == false {
                    await adoptFallbackIfListenedMoreRecently(state, loaded: currentItem, readingLoadedRow: readingLoadedRow)
                    return
                }
                guard state.nowPlaying == true else {
                    logger.info("reconcileNowPlaying: server row for '\(state.title ?? "?")' is not now-playing (nowPlaying=\(state.nowPlaying.map(String.init) ?? "nil", privacy: .public)) — keeping local '\(currentItem.title)'")
                    return
                }
                // A flag is another device's claim about which episode the listener is on, made at the row's event
                // time. One older than this device's own last change is stale and must not walk the player back. The full sync
                // reconciles against the 5b snapshot taken BEFORE 5d's push, and the Mac refocus and menu-bar pulls reconcile
                // with no push at all. Every strategy: Case 2 consults none.
                guard Self.flaggedRowIsFresh(clientUpdatedAt: state.clientUpdatedAtDate, updatedAt: state.updatedAtDate,
                                             localChange: audioManager.playbackEventTime) else {
                    let stampKind = state.clientUpdatedAtDate != nil ? "clientUpdatedAt" : (state.updatedAtDate != nil ? "updatedAt" : "none")
                    let olderBy = (state.clientUpdatedAtDate ?? state.updatedAtDate).map { String(Int(audioManager.playbackEventTime.timeIntervalSince($0))) } ?? "n/a"
                    logger.info("⟦RECONCILE⟧ reconcileNowPlaying: server flag for '\(state.title ?? "?")' predates this device's last local change (stamp=\(stampKind, privacy: .public) olderBySec=\(olderBy, privacy: .public)) — keeping '\(currentItem.title)'")
                    return
                }
                guard !pendingStopOutranks(state) else {
                    logger.info("⟦STOP⟧ reconcileNowPlaying: this device stopped '\(state.title ?? "?")' and the stop has not landed — keeping local '\(currentItem.title)'")
                    return
                }
                // Paused → safe to switch to server's episode. Only adopted here, so it claims nothing until the listener acts.
                logger.info("reconcileNowPlaying: server playing different episode — switching (local preserved)")
                await adoptServerEpisode(state)
            } else {
                // Case 3: Same episode — reconcile position if needed.
                // The transition half matters here too: a load in flight is on its way to a
                // seek of its own, and adopting a server position mid-flight would either be
                // overwritten by that seek or race it.
                guard !isBusyLocally else {
                    logger.info("reconcileNowPlaying: same episode but local is \(busyReason ?? "busy", privacy: .public) — not adopting a server position")
                    return
                }

                guard let serverPos = Self.wireSeconds(state.positionSec) else {
                    logger.error("reconcileNowPlaying: the server row's position is not a usable number of seconds — keeping the local position")
                    return
                }
                let localPos = currentItem.positionSeconds
                let diff = abs(serverPos - localPos)
                
                // Skip noise — position differences ≤10s are not worth reconciling
                guard diff > SyncThresholds.reconcilePositionGapSeconds else { return }

                // Freshness gate (apply side). Adopt a pulled
                // position only when the server row is NOT meaningfully older than this
                // device's own last local change. The gate is what keeps the adopt from
                // clobbering a fresh local seek: syncPlaybackChain reconciles against a
                // snapshot taken BEFORE our own push (Step 5b pre-fetch → 5d push →
                // 5e reconcile), so without it a seek-then-sync would be pushed,
                // accepted by the server, and then overwritten by the stale pre-fetch.
                //
                // Two caveats:
                // - Prefer `clientUpdatedAtDate` (the row's real event time, sent by
                //   current servers) and fall back to `updatedAtDate` (the server's ARRIVAL time)
                //   only for a genuinely-null legacy/gPodder row. Arrival time is bumped even
                //   when the merge rejects the incoming position — an upper bound on the true
                //   event time — so gating on it alone can both wrongly decline a genuinely
                //   newer event that arrived late AND wrongly adopt a stale row an unrelated
                //   write just touched, destroying a legitimate backward local seek.
                // - The two stamps come from DIFFERENT clocks (server vs device), so the
                //   comparison carries a small skew allowance. Small is load-bearing —
                //   see `remoteEventTimeSkewSeconds` for why a generous one silently
                //   destroys a backward local seek.
                let serverEventTime = state.clientUpdatedAtDate ?? state.updatedAtDate
                if let serverEventTime,
                   serverEventTime < audioManager.playbackEventTime.addingTimeInterval(-Double(SyncThresholds.remoteEventTimeSkewSeconds)) {
                    logger.info("reconcileNowPlaying: not adopting \(serverPos)s — server row predates this device's last local change")
                    return
                }

                // An item restored into the player and untouched this launch is not an
                // observation, so it has no side in a conflict. A strictly newer row wins
                // under every strategy. Without this, `.ask` kept the restored position and asked
                // nothing, because the restored item pushes nothing and so never conflicts
                // (field report 2026-10-28: 561 s kept against the web's 3138 s).
                // `clientUpdatedAt` only, never the `updatedAt` fallback: the server moves
                // `updatedAt` on hide and favorite writes that leave the position alone, and a
                // row with no `clientUpdatedAt` never had its position stamped.
                // The row's flag travels with the adopt, because this device sends
                // nothing that changes it until the listener acts (`AudioManager.adoptedAwaitingListener`).
                if !audioManager.playbackObservedThisLaunch,
                   let positionTime = state.clientUpdatedAtDate,
                   positionTime > audioManager.playbackEventTime {
                    logger.info("reconcileNowPlaying: adopting server position \(serverPos)s (was \(localPos)s) — the restored item was not observed this launch and the row is newer")
                    audioManager.adoptRemotePosition(state.positionSec, eventTime: positionTime)
                    recordServerAgreement(for: state)
                    return
                }

                let strategy = settingsManager?.syncConflictStrategy ?? SettingsManager.defaultSyncConflictStrategy
                switch strategy {
                case .serverWins:
                    // Adopts BACKWARD as readily as forward: a backward move
                    // under a newer event time is not corruption — it is another device
                    // reporting where the user actually stopped.
                    logger.info("reconcileNowPlaying: adopting server position \(serverPos)s (was \(localPos)s)")
                    audioManager.adoptRemotePosition(state.positionSec, eventTime: serverEventTime)
                    // Taking the server's position wholesale IS an agreement.
                    recordServerAgreement(for: state)
                case .deviceWins:
                    // Keep local position
                    break
                case .ask:
                    // Silently settle if one side is 0 (never played); otherwise defer
                    if localPos == 0 {
                        // This device holds no position, so take the server's, with its event time.
                        audioManager.adoptRemotePosition(Double(serverPos), eventTime: serverEventTime)
                        // Taking the SERVER's value is an agreement with its row.
                        recordServerAgreement(for: state)
                    } else if serverPos == 0 {
                        // The row holds no progress and this device does, so keep ours. That is not an
                        // adopt, and `adoptRemotePosition` must not run: it moves nothing, but it marks the item observed, so
                        // the next 5d / .background push re-sent the restored pair (the previous launch's stamp) as a claim;
                        // and on a played item it snapped the playhead back to the whole-second `positionSeconds`. It is not
                        // an agreement with the row either. Same outcome as `.deviceWins`.
                        logger.info("⟦RECONCILE⟧ reconcileNowPlaying: server row for '\(state.title ?? "?")' holds no position — keeping local \(localPos)s (not an adopt)")
                    } else {
                        // Both sides hold a position and they disagree, so ask. An item this
                        // launch never touched took a newer row above; this one was played or
                        // moved here. Nothing else would ask: a stopped web that left
                        // `now_playing` set keeps the push silent (ladder (c)).
                        askAboutReconciledRow(state, localPos: localPos, item: currentItem, strategy: strategy)
                    }
                }
            }
        } else {
            // Case 4: No active playback on server.
            // Nil is ambiguous — the server filters completed rows out of
            // /playback/current, so nil means EITHER "no state" OR "the active
            // episode was just completed elsewhere." Default to PRESERVING the
            // local item, EXCEPT when it is already marked played locally (e.g.
            // Fix A applied the server's authoritative `completed` flag earlier
            // this cycle). A known-finished, not-actively-playing item must be
            // cleared, not preserved forever.
            if !isBusyLocally, podcastManager?.isEpisodePlayed(guid: currentItem.id) == true {
                logger.info("reconcileNowPlaying: server nil but current item already played — clearing")
                markCurrentEpisodeAsPlayed(fromSync: true)
            } else {
                // Common benign causes: nowPlaying not pushed yet (sync ordering),
                // server transient error, or the user just started listening.
                logger.info("reconcileNowPlaying: no server playback state — preserving local item (nil ≠ completed)")
            }
        }
    }

    /// Loads another device's row for a DIFFERENT episode into the player, paused, at the row's
    /// position, and puts the episode this device was on back in Up Next. Shared by Case 2's
    /// now-playing handoff and the fallback adopt (`adoptFallbackIfListenedMoreRecently`).
    /// The caller has already established that the player is idle (not playing, not in a transition, not meant to play).
    ///
    /// Either way the loaded episode claims nothing until the listener acts on it (`AudioManager.adoptedAwaitingListener`,
    /// set by the load): a handoff's row already says `nowPlaying: true` for the device that is playing it, and the fallback row
    /// is history.
    private func adoptServerEpisode(_ state: ProPlaybackState) async {
        let stillOwned = capturePlaybackSyncOwnership()
        guard loadedItemBusyReason == nil else {
            logger.info("Server episode adoption deferred: listener owns the player")
            return
        }
        guard Self.wireSeconds(state.positionSec) != nil else {
            logger.error("Server episode adoption skipped: the row's position is not a usable number of seconds")
            return
        }
        let item = buildQueueItemFromPlaybackState(state)
        // Load the server's episode at its position WITHOUT starting
        // playback. autoPlay:false avoids the old play()→pause() flicker
        // (transient isPlaying=true, audio-session grab, FigFilePlayer
        // err=-12864 on the not-yet-ready item) on this paused handoff.
        //
        // preserveCurrent:true is what makes Case 2's "(local preserved)" log line true. It
        // used to be false, so adopting another device's now-playing
        // episode silently deleted the one this device was paused on —
        // the queue-drop facet of the switch-drift report. The two flags
        // are orthogonal: preserveCurrent decides queue membership only
        // and touches neither the audio session nor playback, so it
        // costs the autoPlay:false handoff nothing. Episodes already
        // marked played are still excluded, by preserveCurrent's own
        // guard — a finished episode must not reappear in Up Next.
        // `eventTime` carries the instant the OTHER device observed this
        // position, so the load does not mint a local one. Same value the
        // same-episode branch (Case 3) hands `adoptRemotePosition` (that branch
        // binds its own `serverEventTime` from the same source — it is not in
        // scope here). `nil`, i.e. the server sent no `updatedAt`, falls back
        // to stamping now.
        // `clientUpdatedAtDate ?? updatedAtDate` — the row's real event time
        // when the server sends one, falling back to arrival time only
        // for a genuinely-null legacy/gPodder row. `updatedAtDate` alone is an upper
        // bound on the true event time (bumped even when a write's position is
        // rejected), so stamping it here can claim a fresher time than the device
        // that actually produced this position.
        // `applyingServerState: true` keeps the leave hook off the episode this device
        // is paused on — see the guard in `completeIfLeavingImpliesIt`. It is what
        // makes Case 2's "do NOT mark local as played" rule true now that leaving an
        // episode near its end is a completion.
        adoptedServerRow = state   // before the load's awaits, as in Case 0
        let selection = audioManager.committedSelectionRevision
        await audioManager.playEpisode(item, initialPosition: state.positionSec, preserveCurrent: true, autoPlay: false, eventTime: state.clientUpdatedAtDate ?? state.updatedAtDate, applyingServerState: true, requiringSelectionRevision: selection)
        guard stillOwned(), !audioManager.hasPendingListenerEpisodeSelection,
              audioManager.currentItem?.id == item.id, audioManager.currentItem?.podcastUrl == item.podcastUrl,
              audioManager.currentItem?.audioUrl == item.audioUrl else { return }
        if let stamp = state.clientUpdatedAtDate ?? state.updatedAtDate,
           audioManager.playbackEventTime != stamp { return }
        // Switching to the server's episode wholesale IS an agreement — see
        // `recordServerAgreement`.
        recordServerAgreement(for: state)
    }

    /// Whether a not-now-playing fallback row is strictly newer than everything this device knows about
    /// the episode it has loaded. All three are event times: a row's
    /// `clientUpdatedAt`, never its arrival-time `updatedAt`.
    ///
    /// - Parameters:
    ///   - fallback: the fallback row's `clientUpdatedAt`.
    ///   - loadedRow: the server's own row for the loaded episode.
    ///   - localObservation: when this device last observed playback of the loaded episode, or `nil`
    ///     when it has observed none this launch (a merely restored item is not an observation).
    /// - Returns: true only when `fallback` and `loadedRow` are both known, `fallback > loadedRow`, and
    ///   `localObservation` is nil or `fallback > localObservation`. Equal is not newer.
    nonisolated static func fallbackRowIsNewer(fallback: Date?, loadedRow: Date?, localObservation: Date?) -> Bool {
        guard let fallback, let loadedRow, fallback > loadedRow else { return false }
        guard let localObservation else { return true }
        return fallback > localObservation
    }

    /// Whether a row the server marks now-playing for ANOTHER episode may take this device's
    /// paused player (reconcile Case 2). Its event time is `clientUpdatedAt`, or `updatedAt` for a legacy row that never
    /// carried one. That time must be no more than `SyncThresholds.remoteEventTimeSkewSeconds` older than this
    /// device's last local playback change. A row with neither stamp readable is not fresh, and is skipped.
    nonisolated static func flaggedRowIsFresh(clientUpdatedAt: Date?, updatedAt: Date?, localChange: Date) -> Bool {
        guard let rowTime = clientUpdatedAt ?? updatedAt else { return false }
        return rowTime >= localChange.addingTimeInterval(-Double(SyncThresholds.remoteEventTimeSkewSeconds))
    }

    /// The `nowPlaying: false` fallback row
    /// `/playback/current` answers when no device is playing is history, EXCEPT when the listener heard
    /// it more recently than the episode loaded here. The web paused episode B and its flag cleared
    /// before this device was picked up, so the mini player kept A, the episode listened to LESS recently.
    ///
    /// The loaded episode's own row is read (`getPlaybackState(episodeUrl:)`: scoped, no fallback) and
    /// the fallback row is loaded, paused, only when `fallbackRowIsNewer` says so. Every other outcome
    /// keeps the loaded episode: a fallback row with no readable time, no row for the loaded episode, a
    /// failed read, or a read that returns after the player started, changed episode or changed account.
    /// There is no staleness cap: the contract has none for this rule.
    ///
    /// `readLoadedRow` makes the read when given: the bounded reconcile's (the warm open, the Mac refocus or the menu-bar pull),
    /// bounded by its deadline. A read it abandons at the deadline
    /// or on a cancel keeps the loaded episode too. Without one, the client reads, on URLSession's own timeout.
    private func adoptFallbackIfListenedMoreRecently(
        _ fallback: ProPlaybackState, loaded: QueueItem, readingLoadedRow readLoadedRow: LoadedRowReader? = nil
    ) async {
        let stillOwned = capturePlaybackSyncOwnership()
        guard let fallbackStamp = fallback.clientUpdatedAtDate else {
            logger.info("reconcileNowPlaying: fallback row has no readable clientUpdatedAt (sent=\(fallback.clientUpdatedAt != nil, privacy: .public)) — keeping local '\(loaded.title)'")
            return
        }
        guard let client = syncClient else {
            logger.info("reconcileNowPlaying: fallback: no sync client — keeping local '\(loaded.title)'")
            return
        }
        // The pre-fetched overload (the full sync's 5e) reaches here without `reconcileNowPlayingWithinReadBudget`'s check.
        if let remaining = podcastManager?.syncBackoff.remaining(), remaining > 0 {
            logger.info("reconcileNowPlaying: fallback: paused \(Int(remaining.rounded(.up)))s more by a 429's Retry-After — keeping local '\(loaded.title)'")
            return
        }

        let loadedRow: ProPlaybackState?
        if let readLoadedRow {
            switch await readLoadedRow(loaded.audioUrl) {
            case .answered(let row)?:
                loadedRow = row
            case .timedOut?:
                logger.info("⟦RECONCILE⟧ bounded read: no answer for the fallback episode read within the \(String(describing: SyncLifecyclePolicy.warmOpenNowPlayingReadTimeout), privacy: .public) budget — abandoned the read, keeping local '\(loaded.title)'")
                return
            case .failed(let message)?:
                logger.error("⟦RECONCILE⟧ bounded read: the fallback episode read failed — keeping local '\(loaded.title)': \(message)")
                return
            case nil:
                logger.info("⟦RECONCILE⟧ bounded read: cancelled during the fallback episode read — keeping local '\(loaded.title)'")
                return
            }
        } else {
            do {
                loadedRow = try await client.getPlaybackState(episodeUrl: loaded.audioUrl)
            } catch {
                logger.error("reconcileNowPlaying: fallback: reading the loaded episode's row failed — keeping local '\(loaded.title)': \(error.localizedDescription)")
                return
            }
        }

        // The read took a network round trip. The player may have started, changed episode or changed
        // account inside it, and an answer about the episode that WAS loaded says nothing about the one that is.
        // Segment playback counts: a moment carries its episode's enclosure URL verbatim, so it passes the
        // same-episode check, but a moment owns the player and an episode reconcile never replaces it.
        guard stillOwned(), syncClient === client,
              audioManager.currentItem?.audioUrl == loaded.audioUrl,
              loadedItemBusyReason == nil,
              !isPlaylistPlaybackActive else {
            logger.info("reconcileNowPlaying: fallback: the player changed during the read (cancelled=\(Task.isCancelled, privacy: .public) sameClient=\(self.syncClient === client, privacy: .public) sameEpisode=\(self.audioManager.currentItem?.audioUrl == loaded.audioUrl, privacy: .public) busy=\(self.loadedItemBusyReason ?? "none", privacy: .public) playing=\(self.audioManager.isPlaying, privacy: .public) transition=\(self.audioManager.isInEpisodeTransition, privacy: .public) segmentPlayback=\(self.isPlaylistPlaybackActive, privacy: .public)) — changing nothing")
            return
        }
        guard let loadedRow else {
            logger.info("reconcileNowPlaying: fallback: the server holds no row for the loaded episode — keeping local '\(loaded.title)'")
            return
        }

        let localObservation = audioManager.playbackObservedThisLaunch ? audioManager.playbackEventTime : nil
        guard Self.fallbackRowIsNewer(fallback: fallbackStamp, loadedRow: loadedRow.clientUpdatedAtDate, localObservation: localObservation) else {
            logger.info("reconcileNowPlaying: fallback row is not newer (observed=\(localObservation != nil, privacy: .public) fallback=\(fallback.clientUpdatedAt ?? "nil") loadedRow=\(loadedRow.clientUpdatedAt ?? "nil") localObservation=\(localObservation.map { $0.formatted(.iso8601) } ?? "none")) — keeping local '\(loaded.title)'")
            return
        }
        logger.info("reconcileNowPlaying: fallback: '\(fallback.title ?? "?")' was heard more recently than '\(loaded.title)' — switching (local preserved)")
        await adoptServerEpisode(fallback)
    }

    /// Checks the Pro server for a `nowPlaying` episode from another device.
    /// If found and no episode is currently loaded locally, loads it into the player
    /// at the server's last position. The episode loads ready to play — the user
    /// presses play when ready, just like any queue-restored episode.
    ///
    /// Guards:
    /// - No-op if an episode is already loaded locally (queue restore takes priority)
    /// - No-op for gPodder clients or Vault mode (protocol default returns nil)
    /// - Skips stale states (updatedAt > 24h ago)
    /// - Skips completed episodes
    ///
    /// The empty-player check below is only an early out to skip a pointless network call.
    /// It is NOT the guarantee — the user can start an episode inside the await that follows,
    /// so the binding decision is re-taken in `adoptServerNowPlayingIntoEmptyPlayer`.
    func restoreNowPlayingFromProServer() async {
        guard await awaitQueueForCurrentBinding() else { return }
        guard audioManager.currentItem == nil,
              let client = syncClient else { return }

        do {
            let state = try await client.getCurrentPlayback()
            // `setSyncClient` cancels this on every account switch and sign-out. A reply
            // that lands after that belongs to the account that left — adopting it loads
            // their episode into the player and persists it for the next launch.
            guard !Task.isCancelled else {
                logger.info("restoreNowPlaying: cancelled during the fetch — not adopting '\(state?.title ?? "nil")'")
                return
            }
            await adoptServerNowPlayingIntoEmptyPlayer(state)
        } catch {
            logger.error("Failed to restore nowPlaying: \(error.localizedDescription)")
        }
    }

    /// Loads the server's now-playing episode into an EMPTY player at its last
    /// position, paused. Shared by the login/fresh-device restore
    /// (`restoreNowPlayingFromProServer`) and the per-sync reconcile Case 0
    /// (`performReconciliation`), so the web→iOS handoff behaves identically whether
    /// it fires at launch or on a routine sync.
    ///
    /// Guards:
    /// - The player must STILL be empty (checked here, not assumed from the caller)
    /// - Adopts only a fresh state the server marks `nowPlaying == true`
    /// - Never resurrects a completed episode (`completed != true`)
    /// - Never adopts back an episode this device stopped while the stop is still owed (`pendingStopOutranks`)
    /// - Never adopts back the row the listener declined here by stopping an adopt-only episode, until the row changes
    ///   (`rowWasDeclinedHere`)
    /// - Skips stale states (updatedAt > 24h ago) — a day-old web session must not
    ///   silently surface on a phone the user just picked up
    private func adoptServerNowPlayingIntoEmptyPlayer(_ serverState: ProPlaybackState?) async {
        let stillOwned = capturePlaybackSyncOwnership()
        // Re-establish "the player is empty" HERE, where the decision is actually made,
        // instead of trusting a caller that established it earlier. `restoreNowPlayingFromProServer`
        // checks it BEFORE awaiting the network, and the user can start an episode inside
        // that await — by the time the server answers, the remembered answer is simply
        // false, and adopting takes the player away from the episode they just tapped. The
        // reconcile caller re-checks immediately before calling, so this costs it nothing.
        //
        // A transition in flight counts as occupied: `playEpisode` publishes `currentItem`
        // before its first suspension, but an advance that has cleared the item and not yet
        // installed the next one must not read as an empty player either.
        guard audioManager.currentItem == nil, !audioManager.isInEpisodeTransition,
              !audioManager.hasPendingListenerEpisodeSelection else {
            logger.info("adoptEmptyPlayer: skip — player is no longer empty (transition=\(self.audioManager.isInEpisodeTransition, privacy: .public)) local='\(self.audioManager.currentItem?.title ?? "nil")'")
            return
        }

        guard let state = serverState,
              state.nowPlaying == true,
              state.completed != true else {
            logger.info("adoptEmptyPlayer: skip — server=\(serverState == nil ? "nil" : "present", privacy: .public) nowPlaying=\(serverState?.nowPlaying.map(String.init) ?? "nil", privacy: .public) completed=\(serverState?.completed.map(String.init) ?? "nil", privacy: .public)")
            return
        }
        guard !pendingStopOutranks(state) else {
            logger.info("⟦STOP⟧ adoptEmptyPlayer: skip — this device stopped '\(state.title ?? "?")' and the stop has not landed")
            return
        }
        guard !rowWasDeclinedHere(state) else {
            logger.info("⟦STOP⟧ adoptEmptyPlayer: skip — the listener declined this row of '\(state.title ?? "?")' here and it has not changed")
            return
        }

        // Staleness guard: don't restore episodes from more than 24 hours ago
        if let updatedAt = state.updatedAtDate {
            let age = Date().timeIntervalSince(updatedAt)
            if age > 24 * 3600 {
                logger.info("Skipping stale nowPlaying state (age: \(Int(age / 3600))h)")
                return
            }
        }

        guard Self.wireSeconds(state.positionSec) != nil else {
            logger.error("adoptEmptyPlayer: skip — the row's position is not a usable number of seconds")
            return
        }

        // Build a QueueItem from the server fields, merged with whatever this device
        // already knows about the episode (P3, chapters, transcript, show notes).
        let item = buildQueueItemFromPlaybackState(state)

        logger.info("Adopting server nowPlaying into empty player: \(item.title) at \(state.positionSec, format: .fixed(precision: 0))s")
        // Load the server's episode at its position WITHOUT starting playback.
        // autoPlay:false avoids the old play()→pause() flicker (transient
        // isPlaying=true, audio-session grab, FigFilePlayer err=-12864 on the
        // not-yet-ready item) — same rationale as reconcile Case 2 above. It
        // matters more here: this path also runs from BGAppRefreshTask syncs and
        // at cold launch, so grabbing the session would stop whatever else the
        // device is playing with the user nowhere near the phone.
        // Same rule as reconcile Case 2 — the position came from another device at
        // `state.updatedAtDate`, so the load takes that instant instead of minting a
        // local one. This path also runs from BGAppRefreshTask and at cold launch,
        // where a freshly minted stamp would let a device the user is nowhere near
        // outrank the one they are actually listening on.
        // Same `clientUpdatedAtDate ?? updatedAtDate` preference as reconcile Case 2 —
        // the real event time when the server sends one, arrival time only as the legacy
        // fallback.
        // Same rule as reconcile Case 2: adopting the server's now-playing episode is not the
        // listener leaving whatever was here. This path also runs from BGAppRefreshTask and at
        // cold launch, where there is nobody to have left anything.
        // Noted before the load's awaits, not only after them (`recordServerAgreement`): the load sets the adopt-only marker
        // before they finish, and a stop in between must find the row it declines.
        adoptedServerRow = state
        let selection = audioManager.committedSelectionRevision
        await audioManager.playEpisode(item, initialPosition: state.positionSec, preserveCurrent: false, autoPlay: false, eventTime: state.clientUpdatedAtDate ?? state.updatedAtDate, applyingServerState: true, requiringSelectionRevision: selection)
        guard stillOwned(), !audioManager.hasPendingListenerEpisodeSelection,
              audioManager.currentItem?.id == item.id, audioManager.currentItem?.podcastUrl == item.podcastUrl,
              audioManager.currentItem?.audioUrl == item.audioUrl else { return }
        if let stamp = state.clientUpdatedAtDate ?? state.updatedAtDate,
           audioManager.playbackEventTime != stamp { return }
        // Adopting the server's now-playing episode into an empty player wholesale IS
        // an agreement — see `recordServerAgreement`.
        recordServerAgreement(for: state)
    }

    /// Record a CAS baseline for a server READ this device just adopted wholesale — a
    /// value it did not push itself, so nothing else establishes the agreement
    /// `baseVersionForPush` needs on this episode's next CAS push. Without it, the push
    /// carries the `0` sentinel forever and the server refuses it as a conflict.
    ///
    /// `nil` `version` (a server without versioned playback) records nothing — there is no honest value
    /// to agree on, and inventing `0` would just be a slower way to write the sentinel the
    /// store already returns for "no baseline".
    private func recordServerAgreement(for state: ProPlaybackState) {
        // Every server-row adopt passes here, the three same-episode arms of Case 3 included, so this is where the row an
        // adopt-only stop would decline is noted, version or not.
        adoptedServerRow = state
        guard let version = state.version else { return }
        playbackBaselines.recordAgreement(episodeUrl: state.episodeUrl, version: version, completed: state.completed ?? false)
        playbackBaselines.persist()
    }

    // MARK: - Progress Calculation
    
    /// Calculates playback progress as a fraction clamped to [0, 1].
    /// Use this everywhere progress is displayed to avoid overflow/underflow.
    nonisolated static func playbackProgress(position: TimeInterval, duration: TimeInterval) -> Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, position / duration))
    }
    
    // MARK: - Formatting Helpers
    
    /// Formats seconds as `m:ss` or `h:mm:ss` for time-position display.
    ///
    /// Retained as a forwarding shim: views and tests across the app call this
    /// name. See `DurationFormatting.timestamp(_:)` for why the clock is
    /// deliberately locale-independent.
    nonisolated static func formatTimestamp(_ seconds: TimeInterval) -> String {
        DurationFormatting.timestamp(seconds)
    }
    
    /// Approximate duration for row subtitles — see `DurationFormatting.compact(_:)`.
    nonisolated static func formatDuration(_ seconds: TimeInterval) -> String {
        DurationFormatting.compact(seconds)
    }
    
    nonisolated static func formatProgress(position: TimeInterval, duration: TimeInterval, showPercent: Bool = true) -> String {
        guard duration > 0 else { return "0%" }
        let pct = Int((position / duration * 100).clamped(to: 0...100))
        return showPercent
            ? DurationFormatting.percentListened(pct)
            : DurationFormatting.percentLeft(100 - pct)
    }
}

// MARK: - Comparable clamped extension
private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

// MARK: - Segment engine

extension PlayerManager: PlaylistSegmentEngine {
    var isInSegmentSession: Bool { audioManager.isInSegmentSession }
    var enginePosition: TimeInterval { audioManager.currentPosition }
    var engineIsPlaying: Bool { audioManager.isPlaying }
    var engineIntendsPlayback: Bool { audioManager.intendsPlayback }

    /// Set the listener's episode aside for a segment session. It is paused, not left: its
    /// stats segment is closed and its place is saved LOCALLY — no episode action and no
    /// now-playing push. The episode's next ordinary play syncs it as usual.
    func beginSegmentSession() {
        if let item = audioManager.currentItem, !item.isPlaylistSegment {
            closeAndRecordSegment()
            let position = Int(currentPosition.isFinite ? currentPosition : 0)
            if position > 0 {
                podcastManager?.updateEpisodeProgress(podcastUrl: item.podcastUrl, episodeGuid: item.id,
                                                      position: position)
                podcastManager?.flushProgressToDisk()
            }
        }
        audioManager.beginSegmentSession()
        pushWidgetUpdate()
    }

    /// Plays through `AudioManager.playEpisode` like any episode — streamed with
    /// `AVPlayer`, never downloaded first — bounded by the item's own range. `autoPlay: false`
    /// loads it paused (the next part of a topic, buffering under the chime).
    func loadSegment(_ item: QueueItem, autoPlay: Bool, keepingRate: Bool) async {
        await audioManager.playEpisode(item, autoPlay: autoPlay, keepsPlaybackRate: keepingRate)
    }

    /// Straight to the engine: a seek inside a segment keeps its bound (`applySeekToClip`).
    func seekSegment(to seconds: TimeInterval) {
        audioManager.seek(to: seconds)
    }

    /// Straight to the engine: `PlayerManager.pause()` would run the episode pause
    /// bookkeeping (position push, now-playing heartbeat) that a moment must never run.
    func pauseSegment() {
        audioManager.pause()
        // The periodic push bails for a segment and this is not `PlayerManager.pause()`, so the widget would keep the
        // state from before the run.
        pushWidgetUpdate()
    }

    func resumeSegment() {
        audioManager.play()
        pushWidgetUpdate()
    }

    func endSegmentSession() {
        audioManager.endSegmentSession()
        pushWidgetUpdate()
    }
}

// MARK: - Up Next clip host

/// What `UltraUpNextDriver` asks of the app. Every queue edit here is synchronous: the driver
/// reads `upNextRows` right after it asks for a row to go.
extension PlayerManager: UpNextClipHost {
    var upNextRows: [QueueItem] { audioManager.queue }

    var isUltraEnabled: Bool { ultraIsEnabled() }

    /// A, as the open session holds it. Nil when no session is open or it parked nothing (an automatic entry hands A over).
    var parkedEpisode: UltraParkedEpisode? {
        guard let stash = audioManager.segmentSession, let item = stash.item else { return nil }
        // Observed means heard: a play or a load stamps the launch observed before any audio, and a return must not
        // push a snapshot the media never held. Stamped but not heard is a claim with no place.
        return UltraParkedEpisode(item: item, position: stash.position, playbackEventTime: stash.playbackEventTime,
                                  observedThisLaunch: stash.playbackObservedThisLaunch && !stash.positionAwaitsObservation,
                                  adoptedOnly: stash.adoptedAwaitingListener.map { $0.fromServerRow && $0.audioUrl == item.audioUrl } ?? false,
                                  claimedButUnheard: stash.playbackObservedThisLaunch && stash.positionAwaitsObservation,
                                  completion: stash.parkedCompletion)
    }

    /// Idempotent in the engine: a session already open keeps its stash and fires no leave hook again.
    func beginSessionLeavingCurrent() {
        audioManager.beginSegmentSession(parkingCurrent: false)
        pushWidgetUpdate()
    }

    func endSession(restoringParked: Bool) {
        audioManager.endSegmentSession(restoringParked: restoringParked)
        pushWidgetUpdate()
    }

    /// After the done mark: the row goes, and nothing else. The run player already handed the mark to `onFinished`, so this must
    /// not be `markClipRowDone`, which would record it a second time. Local only: the server removes the row on the done mark.
    func dropRowLocally(_ row: QueueItem) {
        // The row stays out of pulls until the server's done mark or a declared push removes it.
        holdOutRemoval([row])
        audioManager.removeFromQueue(row)
        logger.info("⟦CLIPROW⟧ dropped finished clip row \(row.id, privacy: .public) locally")
    }

    /// A goes back on top of Up Next, at the place it was set aside, at once. Only an A that is not finished comes
    /// here: a tapped run over an A past its completion point finishes it at the hand-over instead (`completeParkedEpisode`),
    /// and one whose completion was already reported is neither returned nor completed again. What
    /// remains for a past-completion A is the exception: adopt-only, played but never heard, or not observed in this launch.
    /// The server hears of it through `requeueUnlessFinished`: `/queue/add` to the top, sent only when the local gate lets it through
    /// (`parkedReturnSendsQueueAdd`: not a queue-write block, not finished here unless a relisten was noted) and then the server's
    /// row says A is not finished (as on the web, a failed read re-adds nothing; iOS keeps the
    /// local order (queue/sync) and skips the add). The server's add un-completes the episode on every device, so a finished A
    /// gets the local return at most, and the return is undone when the server says A is finished. The read never holds what
    /// the driver starts next. A's place is pushed (not playing) only when this launch observed it. One played but
    /// never heard (a Play or a load, then the clip, before any audio) was still claimed, and a clip run claims nothing
    /// for it, so it gets a flags-only stop: not playing, no position, at the stash's instant. Nothing is
    /// pushed for one nothing in this launch stamped, nor for one only adopted here (it made no claim to end, whatever
    /// its playhead). The push no longer waits on the add, which now follows the read.
    func returnParkedEpisodeToTop(_ parked: UltraParkedEpisode) {
        var episode = parked.item
        episode.positionSeconds = Int(exactly: parked.position.rounded(.down)) ?? parked.item.positionSeconds
        if audioManager.queue.contains(where: { $0.id == episode.id }) {
            audioManager.moveToTop(episode)
        } else {
            audioManager.insertNext([episode])
        }
        logger.info("⟦CLIPROW⟧ returned \(episode.id, privacy: .public) to the top of Up Next at \(episode.positionSeconds)s")
        guard let syncClient else { return }
        requeueUnlessFinished(episode)
        guard parked.observedThisLaunch || parked.claimedButUnheard else {
            logger.info("⟦CLIPROW⟧ \(episode.id, privacy: .public) was not observed in this launch: no playback push")
            return
        }
        guard !parked.adoptedOnly else {
            // Not a decline either: the episode goes back to the top of Up Next, where Case 0 adopting it again
            // into an empty player is the ordinary handoff, and Remove on it is a stop that remembers the row then.
            logger.info("⟦STOP⟧ \(episode.id, privacy: .public) was only adopted here: no claim to end")
            return
        }
        // Heard: its place. Played but never heard: the flags-only stop, which keeps the place the server holds.
        let position: Double? = parked.observedThisLaunch ? parked.position : nil
        if position == nil {
            logger.info("⟦STOP⟧ \(episode.id, privacy: .public) was played but never heard: a stop with no position")
        }
        Task {
            await pushPlaybackWithCAS(item: episode, positionSec: position, nowPlaying: false, completed: nil,
                                      client: syncClient, eventTime: parked.playbackEventTime, attempt: 1)
        }
    }

    /// A was past its completion point when the tapped run set it aside, and the run has handed over to an
    /// episode, so A is finished here instead of returned. The one route a queued episode's "mark played" takes: A stays out
    /// of pulls, leaves the local Up Next if it is there, is marked interacted, gets `DELETE /queue` (Pro, writes not
    /// blocked), is marked played, and sends the `play` EpisodeAction and the outbox completion stamped now ("stamped at the
    /// clear"). No `/queue/add`, no per-episode read and no position push go out.
    func completeParkedEpisode(_ parked: UltraParkedEpisode) {
        // An automatic finish, not a listener's removal: the run already chose to complete A instead of returning it, so this
        // goes straight to the removal. The listener path (`markQueuedEpisodeAsPlayed`) can refuse on a discovery lease and
        // would then drop A, neither finished nor put back.
        if audioManager.deferQueueOperation({ [weak self] _ in self?.completeParkedEpisode(parked) }) { return }
        logger.info("⟦CLIPROW⟧ completing \(parked.item.id, privacy: .public): it was past its completion point when the run set it aside")
        removeFromQueueImmediately(parked.item, markingPlayed: true)
    }

    /// An ordinary play of the episode row, by id: failed clip rows may sit above it, so it is not necessarily the head
    /// (`AudioManager.playEpisode` takes the played row out of Up Next by id).
    func playEpisodeRow(_ row: QueueItem) {
        audioManager.playUpNextRow(row, name: "UpNextClipHop")
    }

    func announceClipCannotPlay() {
        logger.notice("⟦CLIPROW⟧ announcing that the clip can't play here")
        accessibilityAnnouncer(String(localized: "queue.clip.cannotPlay", defaultValue: "This clip can't play here",
                                      comment: "Spoken by VoiceOver when a clip in Up Next cannot be played. A clip the listener tapped leaves its row and the player as they were; a clip that Next or the end of an episode reached is skipped, and playback goes on to the next episode."))
    }

    func measuredDurationSec(for row: QueueItem) -> Int? {
        measuredDurationLookup?(row)
    }

    func isLeftByNext(_ row: QueueItem) -> Bool { audioManager.leftByNext.contains(row.id) }

    /// Asks the app's auto-advance gate the way `AudioManager`'s auto-advance does. The app's gate (`YourPodsApp`) cancels
    /// DriftOff when it vetoes, so a veto is consumed by the ask. With no gate installed nothing vetoes.
    func consumeAutoAdvanceVeto() -> Bool {
        guard let gate = audioManager.shouldAutoAdvanceToNextEpisode else { return false }
        return !gate()
    }
}

// MARK: - Skip distances

extension PlayerManager {
    /// Keeps `AudioManager.skipIntervals` on the loaded episode's show while it plays: the pair is re-resolved when the
    /// episode moves to another show, when that show's own distance is set or cleared (the settings sheet, a Pro pull), and
    /// when a global changes. A global change can never replace a show's own value, because it only re-runs the resolution.
    /// It also keeps Skip Outro on the loaded show: a per-show or global change moves the loaded episode's outro mark
    /// while it plays.
    ///
    /// Observation, not a view's `onChange`: CarPlay and the lock screen auto-advance into another show with no view alive.
    /// It runs on those changes only, never on a playback tick, and writes nothing when the answer did not change. Called once
    /// from `init`; the managers it reads are observable properties, so their later assignment re-runs it too.
    func startTrackingSkipIntervals() {
        skipTrackingGeneration &+= 1
        trackSkipIntervals(generation: skipTrackingGeneration)
    }

    private func trackSkipIntervals(generation: UInt) {
        guard generation == skipTrackingGeneration else { return }
        skipTrackingRuns += 1
        // Every input is read INSIDE the closure (the show, its settings, the globals); `audioManager`'s current values are
        // compared after it, or the tracking would observe its own write.
        let resolved = withObservationTracking {
            resolvedSkipsForTheLoadedEpisode()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.trackSkipIntervals(generation: generation) }
        }
        // Before the app assigns `settingsManager` (this runs first from `init`) there is no global to resolve against:
        // keep the values `AudioManager` seeded from the stored globals rather than replace them with 30/15 and 0. The
        // assignment re-runs this.
        guard settingsManager != nil else { return }
        if resolved.intervals != audioManager.skipIntervals {
            audioManager.updateRemoteCommandIntervals(forward: resolved.intervals.forward, backward: resolved.intervals.backward)
        }
        if resolved.outro != audioManager.skipOutroSeconds {
            // With nothing loaded this writes only the idle value that `playEpisode` re-resolves at the next play, so the log
            // says whether an episode was there to move.
            let episodeLoaded = audioManager.currentItem != nil
            logger.info("⟦SKIPOUTRO⟧ the Skip Outro mark is now \(resolved.outro)s (was \(self.audioManager.skipOutroSeconds)s), episode loaded: \(episodeLoaded, privacy: .public)")
            audioManager.skipOutroSeconds = resolved.outro
        }
    }

    /// The same rules `settingsResolver` applies at play time (`SkipIntervals.resolve`, `SkipOutro.resolve`), for whatever is
    /// loaded now. The show is looked up once.
    private func resolvedSkipsForTheLoadedEpisode() -> (intervals: SkipIntervals, outro: Int) {
        // `loadedPodcastUrl`, not `currentItem`: the item is rewritten every few seconds with a new position.
        let show = audioManager.loadedPodcastUrl.flatMap { url in
            podcastManager?.subscriptions.first { $0.url == url }
        }
        let intervals = SkipIntervals.resolve(show: show?.effectiveSettings,
                                              globalForward: settingsManager?.skipForwardSeconds,
                                              globalBackward: settingsManager?.skipBackwardSeconds)
        return (intervals, SkipOutro.resolve(show: show?.effectiveSettings, global: settingsManager?.skipOutroSeconds))
    }
}
