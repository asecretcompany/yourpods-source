import SwiftUI
import TipKit

/// When tip 7 may show: Up Next holds enough episodes for their order to matter, and the one-time "How Up Next Syncs"
/// banner has gone, so the two never stack.
enum UpNextTipEligibility {
    static func isEligible(queueCount: Int, bannerGone: Bool) -> Bool {
        bannerGone && queueCount >= TipThresholds.upNextEpisodes
    }
}

/// What `QueueView` decides tip 7's eligibility from; the task that applies it runs again when either changes.
struct UpNextTipKey: Equatable {
    let count: Int
    let bannerGone: Bool
}

/// Tip 7: arranging Up Next. A row at the top of Up Next, on iOS and the Mac (a popover on Edit swallowed the first press
/// outside it and covered the rows). Retired once the listener reorders Up Next or uses Play Next.
struct UpNextGesturesTip: YourPodsTip {
    /// Written by `TipsCenter.setEligible(.upNext, _:)` from Up Next's state.
    @Parameter(.transient) static var isEligible: Bool = false

    var id: String { "upNextGestures" }

    var title: Text {
        Text(String(localized: "tips.upNext.title",
                    defaultValue: "Put Up Next in order",
                    comment: "Title of a short tip at the top of Up Next, the app's queue (use the same name as the existing 'Up Next' key). It explains how to reorder the queue. A heading, no full stop."))
    }

    var message: Text? {
        #if os(iOS)
        Text(String(localized: "tips.upNext.message.touch",
                    defaultValue: "Tap Edit to drag episodes. Touch and hold one for Play Next.",
                    comment: "Body of the Up Next tip on iPhone and iPad. 'Edit' is the Up Next toolbar button (the system's Edit); dragging then moves episodes. Holding an episode opens its menu, where 'Play Next' (same name as the existing 'Play Next' key) moves it to the top."))
        #else
        Text(String(localized: "tips.upNext.message.mac",
                    defaultValue: "Drag an episode to move it. Right-click for Play Next.",
                    comment: "Body of the Up Next tip on the Mac. Dragging an episode moves it in the queue; a right-click opens its menu, where 'Play Next' (same name as the existing 'Play Next' key) moves it to the top."))
        #endif
    }

    static var retiredBy: Set<TipFeature> { [.upNextArranged] }

    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(UpNextGesturesTip.$isEligible) { $0 }
    }

    /// "Got It" closes just this tip: arranging Up Next has no single place to send the listener.
    @Tips.ActionBuilder var tipActions: [Action] {
        TipActions.gotIt()
    }
}
