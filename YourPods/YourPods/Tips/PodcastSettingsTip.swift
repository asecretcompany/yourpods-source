import SwiftUI
import TipKit

/// Tip 5: a show's own settings. Shown on the listener's second visit to a followed show's page; retired once any show's
/// Podcast Settings is opened (`PodcastSettingsSheet`'s `onAppear`), or a show already has its own listening settings.
///
/// Where it shows depends on the toolbar (`TipPlacement`): a popover on the settings gear where the gear always stays in
/// the toolbar (iOS 18 to 26, the Mac), and a row at the top of the page on iOS 27 and later, where the gear can collapse
/// into the overflow menu and a popover would point at nothing.
struct PodcastSettingsTip: YourPodsTip {
    var id: String { "podcastSettings" }

    var title: Text {
        Text(String(localized: "tips.podcastSettings.title",
                    defaultValue: "Each show, its own rules",
                    comment: "Title of a short tip on a podcast's page, pointing at that podcast's own settings. Each podcast can have its own settings. A heading, no full stop."))
    }

    var message: Text? {
        Text(String(localized: "tips.podcastSettings.message",
                    defaultValue: "Speed, skipping, downloads, Up Next and notifications can all be set for this show.",
                    comment: "Body of the podcast settings tip. Lists what this podcast's own settings screen holds. 'Up Next' is the app's queue (use the same name as the existing 'Up Next' key); 'this show' is the podcast whose page is open."))
    }

    static var retiredBy: Set<TipFeature> { [.podcastSettingsOpened] }
    static var countedEvents: Set<TipEvent> { [.showPageVisited] }

    // The count is a literal: TipKit accepts nothing else in an event rule. TipRuleThresholdGuardTests pins it to
    // TipThresholds.showPageVisits.
    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(TipEventStore.showPageVisited) { $0.donations.count >= 2 }
    }

    @Tips.ActionBuilder var tipActions: [Action] {
        TipActions.showSettings()
    }
}

extension View {
    /// Tip 5 as a popover on the show page's settings gear. "Show Settings" calls `onShowSettings`, which opens the same
    /// sheet the gear opens.
    func podcastSettingsTipPopover(onShowSettings: @escaping @MainActor @Sendable () -> Void) -> some View {
        yourPodsPopoverTip(PodcastSettingsTip(), arrowEdge: .top) { id in
            if id == TipActionID.showSettings { onShowSettings() }
        }
    }
}

extension View {
    /// Keeps `isDisplayable` in step with whether TipKit allows tip 5. The show page's `List` puts the inline row in only
    /// while it is: a `List` gives even an empty row a cell, which drew a blank card at the top of the page.
    func podcastSettingsTipDisplayable(_ isDisplayable: Binding<Bool>) -> some View {
        task {
            for await shown in PodcastSettingsTip().shouldDisplayUpdates {
                isDisplayable.wrappedValue = shown
            }
        }
    }
}

/// Tip 5 as an inline row at the top of the show page, for a toolbar whose gear can collapse into the overflow. The page
/// adds the row only while TipKit allows the tip (`podcastSettingsTipDisplayable`) and it is not held back because another
/// tip already showed today (`isHeldBack`): either way an empty row would draw a blank card.
struct PodcastSettingsTipRow: View {
    let onShowSettings: @MainActor @Sendable () -> Void

    /// Whether tip 5 waits for another day because a different tip already showed today.
    static var isHeldBack: Bool {
        TipsCenter.shared.isHeldBack(tipID: PodcastSettingsTip().id, now: .now)
    }

    var body: some View {
        let onShowSettings = onShowSettings
        YourPodsInlineTip(PodcastSettingsTip()) { id in
            if id == TipActionID.showSettings { onShowSettings() }
        }
    }
}
