import SwiftUI
import TipKit

/// Tip 2: a speed picked in the speed sheet is for the episode playing now. Shown as a row under the speeds in both speed
/// sheets (the full player's and the mini player's) once the listener has picked a speed; retired once any show has its own
/// speed.
///
/// The claim is true by construction: `PlayerManager.setPlaybackRate` writes no setting, and the next episode resolves its
/// speed again from its own show (`PerPodcastSpeedResolutionTests`).
struct SpeedForEpisodeTip: YourPodsTip {
    var id: String { "speedForEpisode" }

    var title: Text {
        Text(String(localized: "tips.speedForEpisode.title",
                    defaultValue: "This speed is for this episode",
                    comment: "Title of a short tip shown in the speed picker, below the speeds. A speed picked there applies to the episode playing now, not to the podcast. A heading, no full stop."))
    }

    var message: Text? {
        Text(String(localized: "tips.speedForEpisode.message",
                    defaultValue: "To keep a speed for this show, set it in the show’s settings.",
                    comment: "Body of the this-speed-is-for-this-episode tip. \"This show\" is the podcast now playing; \"the show’s settings\" is its own settings screen, where a speed can be kept for every episode of it."))
    }

    static var retiredBy: Set<TipFeature> { [.perShowSpeed] }
    static var countedEvents: Set<TipEvent> { [.speedPicked] }

    // The count is a literal: TipKit accepts nothing else in an event rule. TipRuleThresholdGuardTests pins it to
    // TipThresholds.speedPicks.
    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(TipInputs.$playingShowIsFollowed) { $0 }
        #Rule(TipEventStore.speedPicked) { $0.donations.count >= 1 }
    }

    @Tips.ActionBuilder var tipActions: [Action] {
        TipActions.showSettings()
    }
}

/// Tip 2 as an inline row inside a speed sheet, directly under the grid (above it, the row would move every speed under the
/// finger that just picked one). Stores only the playing show's feed URL; empty (zero height) while the tip is not showing. "Show Settings" opens the show's settings over the speed sheet.
struct SpeedForEpisodeTipRow: View {
    let podcastUrl: String?

    var body: some View {
        PlayingShowSettingsTipHost(podcastUrl: podcastUrl) { onAction in
            YourPodsInlineTip(SpeedForEpisodeTip(), onAction: onAction)
        }
    }
}
