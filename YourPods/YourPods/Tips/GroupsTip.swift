import SwiftUI
import TipKit

/// When tip 8 may show: a library big enough to want groups, and no group yet. Any group retires it.
enum GroupsTipEligibility {
    static func verdict(followedShows: Int, groupCount: Int) -> TipVerdict {
        if groupCount > 0 { return .retire }
        return followedShows >= TipThresholds.groupsFollowedShows ? .eligible : .notYet
    }
}

/// What the Library decides tip 8's eligibility from; the task that applies it runs again when either changes.
struct GroupsTipKey: Equatable {
    let followed: Int
    let groups: Int
}

/// Tip 8: groups. A row in the Library, under the filter bar (a popover on the View Options menu never presented on iOS 27.2). "Organize
/// by Genre" opens Manage Groups with the existing genre preview and its confirmation: nothing is filed without that confirm.
///
/// The design's word is "folders"; the app's UI and glossary say Group, so the tip does too.
struct GroupsTip: YourPodsTip {
    /// Written by `TipsCenter.setEligible(.groups, _:)` from the Library's state.
    @Parameter(.transient) static var isEligible: Bool = false

    var id: String { "groups" }

    var title: Text {
        Text(String(localized: "tips.groups.title",
                    defaultValue: "Keep shows in groups",
                    comment: "Title of a short tip in the Library, a card under the filter buttons above the podcast list. 'Groups' are the app's podcast groups (glossary term: Group), not folders. A heading, no full stop."))
    }

    var message: Text? {
        Text(String(localized: "tips.groups.message",
                    defaultValue: "Group shows your way, or let YourPods sort them by genre.",
                    comment: "Body of the groups tip. 'Group' is the app's word for a podcast group (a glossary term). 'By genre' uses each podcast's own feed genre."))
    }

    static var retiredBy: Set<TipFeature> { [.groups] }

    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(GroupsTip.$isEligible) { $0 }
    }

    @Tips.ActionBuilder var tipActions: [Action] {
        Tips.Action(id: TipActionID.organizeByGenre,
                    title: String(localized: "tips.groups.organizeByGenre",
                                  defaultValue: "Organize by Genre",
                                  comment: "Button on the groups tip. A verb: it opens Manage Groups and offers to file ungrouped podcasts into groups by their feed genre (a preview and a confirmation come first)."))
    }
}

/// Tips 6 and 8 in the Library, under the filter bar and above the list: a tip drawn above the filter bar hid the large
/// title. Tip 8's row is added only once tip 6's own verdict is known and tip 6 leaves the slot (`TipSlot`,
/// `NotificationsTipEligibility.takesTheSlot`), so TipKit never has both rows to draw. Tip 6's verdict runs inside its row,
/// which is always there; tip 8's runs in the Library. Empty (zero height) while neither is showing.
struct LibraryTipRows: View {
    let onOrganizeByGenre: @MainActor @Sendable () -> Void
    @State private var notificationsVerdict: TipVerdict?

    var body: some View {
        let onOrganizeByGenre = onOrganizeByGenre
        VStack(spacing: 0) {
            NotificationsTipRow(verdict: $notificationsVerdict)
            if TipSlot.secondMayShow(firstDisplayable: NotificationsTipEligibility.takesTheSlot(verdict: notificationsVerdict,
                                                                                                invalidated: TipsCenter.shared.isInvalidated(NotificationsTip())),
                                     firstHeldBack: TipsCenter.shared.isHeldBack(tipID: NotificationsTip().id, now: .now)) {
                GroupsTipRow(onOrganizeByGenre: onOrganizeByGenre)
            }
        }
    }
}

/// Tip 8 as a row in `LibraryTipRows`, under tip 6's row. Empty (zero height) while the tip is not showing.
struct GroupsTipRow: View {
    let onOrganizeByGenre: @MainActor @Sendable () -> Void

    var body: some View {
        let onOrganizeByGenre = onOrganizeByGenre
        YourPodsInlineTip(GroupsTip()) { id in
            if id == TipActionID.organizeByGenre { onOrganizeByGenre() }
        }
    }
}
