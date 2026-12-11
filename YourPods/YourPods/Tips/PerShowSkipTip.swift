import SwiftUI
import TipKit

/// Tip 1: a followed show can have its own skip distances. Shown as a row under the full player's controls after the
/// listener has used the skip buttons a few times; retired once any show has its own skip distance.
struct PerShowSkipTip: YourPodsTip {
    var id: String { "perShowSkip" }

    var title: Text {
        Text(String(localized: "tips.perShowSkip.title",
                    defaultValue: "Skip distances per show",
                    comment: "Title of a short tip shown in the player, below the playback controls. Each podcast can have its own skip-forward and skip-back distances. A heading, no full stop."))
    }

    var message: Text? {
        Text(String(localized: "tips.perShowSkip.message",
                    defaultValue: "This show can have its own skip-forward and skip-back. Other shows keep your usual distances.",
                    comment: "Body of the per-podcast skip distances tip. \"This show\" is the podcast now playing; \"skip-forward and skip-back\" are how far the skip buttons jump. The listener's global skip distances stay for every other podcast."))
    }

    static var retiredBy: Set<TipFeature> { [.perShowSkipDistance] }
    static var countedEvents: Set<TipEvent> { [.skipButtonTapped] }

    // The count is a literal: TipKit accepts nothing else in an event rule. TipRuleThresholdGuardTests pins it to
    // TipThresholds.skipTaps.
    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(TipInputs.$playingShowIsFollowed) { $0 }
        #Rule(TipEventStore.skipButtonTapped) { $0.donations.count >= 3 }
    }

    @Tips.ActionBuilder var tipActions: [Action] {
        TipActions.showSettings()
    }
}

/// Tip 1 as an inline row under the full player's controls. Not a popover: one over skip-forward covered the scrubber
/// and swallowed the first tap on Play. Stores only the playing show's feed URL, so the player's twice-a-second body
/// re-renders it only when the show changes; empty (zero height) while the tip is not showing.
struct PerShowSkipTipRow: View {
    let podcastUrl: String?

    var body: some View {
        PlayingShowSettingsTipHost(podcastUrl: podcastUrl) { onAction in
            YourPodsInlineTip(PerShowSkipTip(), onAction: onAction)
        }
    }
}
