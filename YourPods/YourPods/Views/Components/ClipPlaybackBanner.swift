import SwiftUI

// MARK: - Copy

/// The "Play Clip" copy shared by the two places a clip link lands: the shared-episode
/// preview (an episode the user does not follow) and the episode detail sheet (one they
/// do). One definition so the two cannot word the same action differently.
///
/// Every member returns `String(localized:)` — the promise
/// `LocalizationAccessibilityGuardTests.approvedProducers` records for `ClipCopy.`.
enum ClipCopy {
    static func playClipTitle(_ clip: PlaybackClipRange) -> String {
        let start = PlayerManager.formatTimestamp(TimeInterval(clip.startSec))
        let end = PlayerManager.formatTimestamp(TimeInterval(clip.endSec))
        return String(localized: "share.clip.play",
                      defaultValue: "Play Clip \(start)–\(end)",
                      comment: "Primary button when someone shared a clip of an episode: plays just that stretch and pauses by itself at its end. Argument 1 is the clip's start time and argument 2 its end time, as M:SS or H:MM:SS (e.g. 'Play Clip 1:23–2:45'). 'Clip' means a short excerpt of an episode.")
    }

    static func playClipAccessibilityLabel(_ clip: PlaybackClipRange, episodeTitle: String) -> String {
        let start = PlayerManager.formatTimestamp(TimeInterval(clip.startSec))
        let end = PlayerManager.formatTimestamp(TimeInterval(clip.endSec))
        return String(localized: "share.clip.play.a11y",
                      defaultValue: "Play the clip of \(episodeTitle) from \(start) to \(end)",
                      comment: "VoiceOver label for the Play Clip button on a shared clip. Argument 1 is the episode's title, argument 2 the clip's start time and argument 3 its end time, as M:SS or H:MM:SS. Spoken, so a full phrase.")
    }
}

/// The clip affordance in the player and the mini player.
///
/// Deliberately small, and absent unless a clip is involved:
/// - **armed** — a quiet "Clip · 1:23–2:45" so the listener knows playback will stop by
///   itself; the full player also offers Play Full Episode there, to drop the bound early.
/// - **ended** — Replay Clip and Play Full Episode, side by side.
///
/// Takes the state and two closures rather than reading a manager, so it holds no
/// environment dependency of its own and both hosts decide how the actions route.
struct ClipPlaybackBanner: View {
    let state: ClipPlaybackState
    /// The mini player's variant: no "Clip Ended" caption and no early-exit button, so
    /// it fits one short row above the bar.
    var compact: Bool = false
    /// Post a VoiceOver announcement when the clip ends. Exactly one host sets this, so
    /// a clip ending with the full player open is not announced twice.
    var announcesEnd: Bool = false
    let onReplay: () -> Void
    let onPlayFullEpisode: () -> Void

    var body: some View {
        Group {
            switch state {
            case .none:
                EmptyView()
            case .armed(_, let range):
                armedRow(range)
            case .ended(_, let range):
                endedRow(range)
            }
        }
        .onChange(of: state) { _, newState in
            guard announcesEnd, case .ended = newState else { return }
            AccessibilityNotification.Announcement(Self.endedAnnouncement).post()
        }
    }

    // MARK: - Armed

    private func armedRow(_ range: PlaybackClipRange) -> some View {
        let start = Self.timestamp(range.startSec)
        let end = Self.timestamp(range.endSec)
        return HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "scissors")
                    .accessibilityHidden(true)
                Text(String(localized: "player.clip.indicator",
                            defaultValue: "Clip · \(start)–\(end)",
                            comment: "Small caption in the player while a shared clip is playing: playback will pause by itself at the clip's end. Argument 1 is the clip's start time and argument 2 its end time, both as M:SS or H:MM:SS (e.g. 'Clip · 1:23–2:45'). Keep it short; 'Clip' means a short excerpt of an episode that someone shared."))
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(localized: "player.clip.indicator.a11y",
                                       defaultValue: "Playing a clip from \(start) to \(end)",
                                       comment: "VoiceOver label for the player's clip caption. Spoken, so a full phrase. Argument 1 is the clip's start time and argument 2 its end time, as M:SS or H:MM:SS."))

            if !compact {
                Spacer(minLength: 8)
                playFullEpisodeButton
                    .buttonStyle(.borderless)
            }
        }
    }

    // MARK: - Ended

    private func endedRow(_ range: PlaybackClipRange) -> some View {
        HStack(spacing: 8) {
            if !compact {
                Text(String(localized: "player.clip.ended",
                            defaultValue: "Clip Ended",
                            comment: "Caption in the player once a shared clip has reached its end and playback has paused there. Sits beside the 'Replay Clip' and 'Play Full Episode' buttons. 'Clip' means a short excerpt of an episode that someone shared."))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
            }
            Button(action: onReplay) {
                Label(String(localized: "player.clip.replay",
                             defaultValue: "Replay Clip",
                             comment: "Button shown when a shared clip has finished: plays the clip again from its start. 'Clip' means a short excerpt of an episode that someone shared. Keep it short — it sits beside 'Play Full Episode' in a small row."),
                      systemImage: "arrow.counterclockwise")
            }
            .accessibilityHint(String(localized: "player.clip.replay.hint",
                                      defaultValue: "Plays the clip again from its start.",
                                      comment: "VoiceOver hint for the Replay Clip button. Spoken after the button's name, so a short sentence."))
            playFullEpisodeButton
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(.caption)
    }

    // MARK: - Shared

    private var playFullEpisodeButton: some View {
        Button(action: onPlayFullEpisode) {
            Label(String(localized: "player.clip.playFull",
                         defaultValue: "Play Full Episode",
                         comment: "Button shown with a shared clip: stops treating it as a clip and keeps playing the whole episode from the current point, without pausing at the clip's end. Keep it short — it sits in a small row."),
                  systemImage: "play.fill")
        }
        .accessibilityHint(String(localized: "player.clip.playFull.hint",
                                  defaultValue: "Keeps playing the whole episode from here.",
                                  comment: "VoiceOver hint for the Play Full Episode button shown with a shared clip. Spoken after the button's name, so a short sentence."))
    }

    static var endedAnnouncement: String {
        String(localized: "player.clip.ended.announcement",
               defaultValue: "Clip ended. Playback paused.",
               comment: "VoiceOver announcement spoken when a shared clip reaches its end and playback pauses by itself — otherwise the sudden silence is unexplained. Spoken, so full sentences.")
    }

    /// The state to draw for `item`: a clip about any other episode draws nothing, and
    /// neither does a segment's bound — "Play Full Episode" would run past it.
    static func visibleState(_ state: ClipPlaybackState, for item: QueueItem?) -> ClipPlaybackState {
        guard state.covers(item?.id), state.range?.onEnd != .handOff else { return .none }
        return state
    }

    private static func timestamp(_ seconds: Int) -> String {
        PlayerManager.formatTimestamp(TimeInterval(seconds))
    }
}
