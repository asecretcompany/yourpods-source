import SwiftUI
import TipKit
import UserNotifications

/// The system's answer about notifications, reduced to what tip 6 needs: can a "Turn On" still lead to notifications.
enum NotificationPermission: Sendable {
    case notDetermined
    case allowed
    case denied

    /// Provisional and ephemeral authorizations deliver notifications, so they count as allowed.
    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .denied: self = .denied
        default: self = .allowed
        }
    }
}

/// When tip 6 may show: enough followed shows for new episodes to matter, and Background Refresh on (it is what finds new
/// episodes). Retired once notifications are on, or once the system permission is denied (the tip would promise something
/// only the system's Settings can give).
enum NotificationsTipEligibility {
    static func verdict(followedShows: Int, backgroundRefreshOn: Bool, notificationsOn: Bool,
                        permission: NotificationPermission) -> TipVerdict {
        if notificationsOn || permission == .denied { return .retire }
        return followedShows >= TipThresholds.notificationsFollowedShows && backgroundRefreshOn ? .eligible : .notYet
    }

    /// Whether tip 6 takes the Library's tip slot (`LibraryTipRows`), from its own verdict: nil until the verdict is known,
    /// then whether it is eligible and not already retired (closed, its action used, its two days spent). Decided from the
    /// verdict, not TipKit's displayable: that reads false while the verdict is pending, tip 8's row would mount, and TipKit
    /// would draw both and keep only one, sometimes neither.
    static func takesTheSlot(verdict: TipVerdict?, invalidated: @autoclosure () -> Bool) -> Bool? {
        guard let verdict else { return nil }
        return verdict == .eligible && !invalidated()
    }
}

/// Tip 6: new-episode notifications. An inline row in the Library, under the filter bar. "Turn On" runs the same choice as the Settings
/// switch ("All Podcasts" / "Let Me Choose"), and only after that the system's permission prompt.
struct NotificationsTip: YourPodsTip {
    /// Written by `TipsCenter.setEligible(.notifications, _:)` from the Library's state.
    @Parameter(.transient) static var isEligible: Bool = false

    var id: String { "newEpisodeNotifications" }

    var title: Text {
        Text(String(localized: "tips.notifications.title",
                    defaultValue: "Know when new episodes arrive",
                    comment: "Title of a short tip in the Library, a card under the filter buttons above the podcast list, offering notifications when a followed podcast has a new episode. A heading, no full stop."))
    }

    var message: Text? {
        Text(String(localized: "tips.notifications.message",
                    defaultValue: "Get a notification for every show, or just the ones you choose.",
                    comment: "Body of the new-episode notifications tip. The two choices match the next step's buttons, 'All Podcasts' and 'Let Me Choose'."))
    }

    static var retiredBy: Set<TipFeature> { [.newEpisodeNotifications] }

    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(NotificationsTip.$isEligible) { $0 }
    }

    @Tips.ActionBuilder var tipActions: [Action] {
        Tips.Action(id: TipActionID.turnOn,
                    title: String(localized: "tips.notifications.turnOn",
                                  defaultValue: "Turn On",
                                  comment: "Button on the new-episode notifications tip. A verb: it turns on new-episode notifications, then asks whether for all podcasts or chosen ones."))
    }
}

/// Tip 6 as a row in `LibraryTipRows`. Works out the tip's eligibility from the library, the two settings and the
/// system's permission, and runs "Turn On". Empty (zero height) while the tip is not showing.
struct NotificationsTipRow: View {
    /// The verdict as last worked out, for `LibraryTipRows`; nil until the first one.
    @Binding var verdict: TipVerdict?
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(SettingsManager.self) private var settings
    @State private var showModePrompt = false

    private struct Inputs: Equatable {
        let followedShows: Int
        let backgroundRefreshOn: Bool
        let notificationsOn: Bool
    }

    var body: some View {
        let settings = settings
        let prompt = $showModePrompt
        YourPodsInlineTip(NotificationsTip()) { id in
            guard id == TipActionID.turnOn else { return }
            // As the Settings switch does: on while the choice shows, and its Cancel turns it off again.
            settings.newEpisodeNotificationsEnabled = true
            prompt.wrappedValue = true
        }
        .notificationModePrompt(isPresented: $showModePrompt)
        .task(id: Inputs(followedShows: podcastManager.subscriptions.count,
                         backgroundRefreshOn: settings.backgroundRefreshEnabled,
                         notificationsOn: settings.newEpisodeNotificationsEnabled)) {
            await applyVerdict()
        }
    }

    private func applyVerdict() async {
        // The status itself: `isAuthorized()` cannot tell a denial from a question not asked yet.
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        let verdict = NotificationsTipEligibility.verdict(followedShows: podcastManager.subscriptions.count,
                                                          backgroundRefreshOn: settings.backgroundRefreshEnabled,
                                                          notificationsOn: settings.newEpisodeNotificationsEnabled,
                                                          permission: NotificationPermission(status))
        TipsCenter.shared.setEligible(.notifications, verdict == .eligible)
        if verdict == .retire { TipsCenter.shared.featureUsed(.newEpisodeNotifications) }
        self.verdict = verdict
    }
}
