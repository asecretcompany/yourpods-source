import SwiftUI
import TipKit

/// Tip 3: Trim Silence and Volume Boost switched in the mini player's "…" menu are for the episode playing now. Shown as a
/// row under the full player's controls once the listener has switched either one; retired once any show has its own
/// Trim Silence or Volume Boost.
///
/// The claim is true by construction: the menu's switches write only `AudioManager.skipSilenceEnabled` /
/// `volumeBoostEnabled` (the transient tier), and the next episode load resolves both again from its own show, else the
/// global switches (`AudioEffectSelection.resolve`, applied by `PlayerManager`).
///
/// It is a row in the full player, not a popover on the mini player's "…" button: a popover there swallows the first press
/// outside it (a press on Play only dismissed it), and the mini player has no room for a row. A switch made in the mini
/// player still earns the tip; it then waits for the full player, as tip 1 does for skip presses made in the mini player.
struct SoundOptionsTip: YourPodsTip {
    var id: String { "soundOptions" }

    var title: Text {
        Text(String(localized: "tips.soundOptions.title",
                    defaultValue: "Just for this episode",
                    comment: "Title of a short tip shown in the player, below the playback controls. Trim Silence and Volume Boost, toggled from the mini player's menu, apply to the episode playing now; the tip says so. A heading, no full stop."))
    }

    var message: Text? {
        Text(String(localized: "tips.soundOptions.message",
                    defaultValue: "Trim Silence and Volume Boost can stay on for a show. Set them in the show’s settings.",
                    comment: "Body of the sound-options tip. \"Trim Silence\" and \"Volume Boost\" are the two options in the mini player's menu; use the SAME feature names as the existing 'Trim Silence' / 'Volume Boost' keys. \"The show\" is the podcast now playing; \"the show’s settings\" is its own settings screen, where either can be kept on for every episode of it."))
    }

    static var retiredBy: Set<TipFeature> { [.perShowSoundOption] }
    static var countedEvents: Set<TipEvent> { [.soundOptionToggled] }

    // The count is a literal: TipKit accepts nothing else in an event rule. TipRuleThresholdGuardTests pins it to
    // TipThresholds.soundToggles.
    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(TipInputs.$playingShowIsFollowed) { $0 }
        #Rule(TipEventStore.soundOptionToggled) { $0.donations.count >= 1 }
    }

    @Tips.ActionBuilder var tipActions: [Action] {
        TipActions.showSettings()
    }
}

/// The full player's tip slot, under the controls: tip 1's row, then tip 3's. Tip 3's row is added only once tip 1 is known
/// to leave the slot (`PlayerTipSlot`, `TipSlot`), so the two never both draw and then one vanish. Known only after this
/// view has seeded tip 1's state for the show playing, whether it is followed, and whether tips are live: TipKit's answer
/// just after each of those is written is still the old one for a moment, so tip 3's row mounted and TipKit drew both.
/// Stores only the playing show's feed URL and tip 1's state, so the player's twice-a-second body re-renders it only when
/// the show changes. One container, so the pair costs the player stack's 16 pt spacing once while both are empty.
struct PlayerTipRows: View {
    let podcastUrl: String?
    @Environment(PodcastManager.self) private var podcastManager
    @State private var skipTip: SkipTipSlotState?

    var body: some View {
        let key = slotKey
        VStack(spacing: 0) {
            PerShowSkipTipRow(podcastUrl: podcastUrl)
            if TipSlot.secondMayShow(firstDisplayable: PlayerTipSlot.skipTipTakesTheSlot(skipTip, current: key),
                                     firstHeldBack: TipsCenter.shared.isHeldBack(tipID: PerShowSkipTip().id, now: .now)) {
                SoundOptionsTipRow(podcastUrl: podcastUrl)
            }
        }
        // A new show, a follow or unfollow (or a sync rewriting the library), or tips going live or off: seed again.
        .task(id: key) { await followTip1(key) }
    }

    private var slotKey: PlayerTipSlotKey {
        PlayerTipSlotKey(show: podcastUrl,
                         followed: PodcastSettingsRoute.followedPodcast(feedURL: podcastUrl, in: podcastManager.subscriptions) != nil,
                         tipsLive: TipsCenter.shared.live.isOpen)
    }

    /// Writes the followed flag (the rows' hosts write it too; the write is deduplicated), seeds tip 1's state from the
    /// app's verdict, then folds in each TipKit answer until the key changes or the player closes.
    private func followTip1(_ key: PlayerTipSlotKey) async {
        TipsCenter.shared.setPlayingShowFollowed(key.followed)
        skipTip = SkipTipSlotState(key: key, verdict: TipsCenter.shared.perShowSkipTipVerdict(followed: key.followed))
        for await shown in PerShowSkipTip().shouldDisplayUpdates {
            skipTip?.tipKitSaid(shown, verdict: TipsCenter.shared.perShowSkipTipVerdict(followed: key.followed))
        }
    }
}

/// Tip 3 as an inline row under the full player's controls, after tip 1's row. Stores only the playing show's feed URL, so
/// the player's twice-a-second body re-renders it only when the show changes; empty (zero height) while the tip is not
/// showing. "Show Settings" opens the show's settings over the player.
struct SoundOptionsTipRow: View {
    let podcastUrl: String?

    var body: some View {
        PlayingShowSettingsTipHost(podcastUrl: podcastUrl) { onAction in
            YourPodsInlineTip(SoundOptionsTip(), onAction: onAction)
        }
    }
}
