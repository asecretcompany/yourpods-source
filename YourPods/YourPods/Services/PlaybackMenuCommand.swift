// YourPods/YourPods/Services/PlaybackMenuCommand.swift
import Foundation

/// The playback actions the Mac's Controls menu and Dock menu offer, with one
/// rule for when each can act, so the two menus never disagree.
enum PlaybackMenuCommand: CaseIterable, Sendable {
    case playPause, skipBack, skipForward, nextEpisode, slower, faster

    /// What the menus need to know to enable an item.
    struct State: Equatable, Sendable {
        var hasCurrentEpisode: Bool
        var upNextCount: Int
        var rate: Float
        /// An Ultra run (a topic or a moment) owns the player: Next jumps to its next part, with or without Up Next.
        var runOwnsPlayer: Bool = false
    }

    @MainActor
    func isEnabled(in state: State) -> Bool {
        switch self {
        case .playPause:
            return state.hasCurrentEpisode || state.upNextCount > 0
        case .skipBack, .skipForward:
            return state.hasCurrentEpisode
        case .nextEpisode:
            // A run that owns the player makes Next the jump to its next part (or the way out of the topic): no Up Next needed.
            return state.hasCurrentEpisode && (state.upNextCount > 0 || state.runOwnsPlayer)
        case .slower:
            return state.hasCurrentEpisode && PlaybackRateStep.slower(than: state.rate) != state.rate
        case .faster:
            return state.hasCurrentEpisode && PlaybackRateStep.faster(than: state.rate) != state.rate
        }
    }
}

extension PlaybackMenuCommand {
    /// Reads the state the menus enable their items from.
    @MainActor
    static func state(of player: PlayerManager) -> State {
        State(hasCurrentEpisode: player.currentEpisodeGuid != nil,
              upNextCount: player.queue.count,
              rate: player.audioManager.playbackRate,
              runOwnsPlayer: UltraResultsLayout.ownsPlayer(status: player.ultraRun?.status ?? .idle,
                                                           itemIsRunPart: player.audioManager.currentItem?.isUltraRunPart == true))
    }

    /// Runs the command through the same `PlayerManager` calls the Now Playing bar makes. With
    /// nothing loaded, Play starts the first queued episode the way the lock screen's play does.
    @MainActor
    func perform(player: PlayerManager, settings: SettingsManager) {
        switch self {
        case .playPause:
            if player.currentEpisodeGuid == nil {
                Task { await player.audioManager.resumePlayback() }
            } else {
                player.togglePlayPause()
            }
        case .skipBack:
            player.seekRelative(seconds: -Double(player.audioManager.skipIntervals.backward))
        case .skipForward:
            player.seekRelative(seconds: Double(player.audioManager.skipIntervals.forward))
        case .nextEpisode:
            player.skipToNext()
        case .slower:
            player.setPlaybackRate(PlaybackRateStep.slower(than: player.audioManager.playbackRate))
        case .faster:
            player.setPlaybackRate(PlaybackRateStep.faster(than: player.audioManager.playbackRate))
        }
    }
}

/// Steps the playback rate along `AudioManager.availableRates` without wrapping around.
/// `CarPlayControlRow.nextRate` wraps 3.0× to 0.5×. That suits CarPlay's single speed button,
/// but not a Faster/Slower pair. A rate that is not on the ladder, such as a per-podcast speed,
/// steps to the nearest ladder value in that direction.
@MainActor
enum PlaybackRateStep {
    private static let tolerance: Float = 0.001

    static func faster(than rate: Float) -> Float {
        AudioManager.availableRates.first(where: { $0 > rate + tolerance }) ?? rate
    }

    static func slower(than rate: Float) -> Float {
        AudioManager.availableRates.last(where: { $0 < rate - tolerance }) ?? rate
    }
}
