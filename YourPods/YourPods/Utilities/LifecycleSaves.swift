// YourPods/YourPods/Utilities/LifecycleSaves.swift
import Foundation

/// What the app saves and pushes when it may stop running soon: on `.background` on every
/// platform (on iPhone and iPad, the last beat before suspension), and on Quit on the Mac
/// One list, so a save added for one reaches both.
@MainActor
enum LifecycleSaves {
    /// The local, synchronous saves. They must finish before suspension or exit.
    static func saveLocalState(player: PlayerManager, audio: AudioManager, podcast: PodcastManager) {
        player.forceSyncProgress()
        audio.persistQueueToDisk()
        // Flush the throttled action map to disk before a possible kill.
        podcast.episodeActionSync.forcePersistActionMap()
        // And an import's held sweep hides, which otherwise wait for the next 25 shows.
        podcast.episodeActionSync.writeHeldPendingHiddenPushes()
    }

    /// The network pushes that follow the saves. It returns only after all five have
    /// finished, because the caller ends its background task or replies to Quit the moment
    /// this returns. The now-playing push and the stats upload start their own `Task`s, so
    /// they are started in the order below and awaited at the end, overlapping the awaited
    /// queue and outbox pushes.
    ///
    /// - Parameter quitting: the Mac's Quit (`MacQuitCoordinator.live`). A Quit while playing ends this device's now-playing claim
    ///   with a stop instead of re-claiming (`syncNowPlayingForQuit`). `.background`, a window close included, never ends a
    ///   claim, so it keeps the default.
    static func pushPendingState(player: PlayerManager, podcast: PodcastManager, quitting: Bool = false) async {
        guard !Task.isCancelled else { return }
        do { _ = try await player.audioManager.flushQueuePersistence() }
        catch { return }
        guard !Task.isCancelled else { return }
        // Own these upload tasks for the whole flush, including the queue fence.
        // Tell the Pro server which episode is active, if this launch observed it.
        // A playlist add still pending for an episode holds its push here only `playlistLaneFenceDeadline`, then that push is
        // skipped for this flush (a stop stays owed), so the queue push, the action flush and the stats still run.
        let nowPlaying = quitting ? player.syncNowPlayingForQuit(laneWait: .deadlineThenSkip)
                                  : player.syncObservedNowPlayingToProServer(laneWait: .deadlineThenSkip)
        await withTaskCancellationHandler {
            // The stops this device still owes the server: suspension or Quit may be the last chance.
            await player.drainStopOutbox(laneWait: .deadlineThenSkip)
            guard !Task.isCancelled else { return }
            await player.pushQueueToProServer(relistenFenceTimeout: player.lifecycleRelistenFenceTimeout)
            guard !Task.isCancelled else { return }
            await podcast.flushPendingEpisodeActions()
            guard !Task.isCancelled else { return }
            let stats = player.flushStatsIfAuthenticated()
            await withTaskCancellationHandler {
                await nowPlaying?.value
                guard !Task.isCancelled else { return }
                await stats?.value
            } onCancel: {
                stats?.cancel()
            }
        } onCancel: {
            nowPlaying?.cancel()
        }
    }
}
