import SwiftUI
import TipKit

/// Tip 4: the automatic sleep timer. Shown as a row at the top of the Sleep Timer sheet, above the "Automatic Sleep Timer"
/// link, the next time the sheet opens after the listener has started a timer from it twice (starting one closes the
/// sheet). Retired once the automatic sleep timer is on, wherever it was turned on: `ContentView` watches the setting, and
/// the launch sweep covers one that was already on.
struct AutomaticSleepTimerTip: YourPodsTip {
    var id: String { "automaticSleepTimer" }

    var title: Text {
        Text(String(localized: "tips.autoSleep.title",
                    defaultValue: "Fall asleep to podcasts?",
                    comment: "Title of a short tip at the top of the Sleep Timer screen, above the 'Automatic Sleep Timer' link. A friendly question to someone who often starts a sleep timer. French: narrow no-break space before the question mark."))
    }

    var message: Text? {
        Text(String(localized: "tips.autoSleep.message",
                    defaultValue: "The automatic sleep timer starts on its own when you play at night.",
                    comment: "Body of the automatic sleep timer tip. 'The automatic sleep timer' is the feature behind the 'Automatic Sleep Timer' link right below the tip: it starts a sleep timer by itself when playback starts during the night hours the listener sets."))
    }

    static var retiredBy: Set<TipFeature> { [.automaticSleepTimer] }
    static var countedEvents: Set<TipEvent> { [.sleepTimerStartedFromSheet] }

    // The count is a literal: TipKit accepts nothing else in an event rule. TipRuleThresholdGuardTests pins it to
    // TipThresholds.sleepTimersStarted.
    @Tips.RuleBuilder var tipRules: [Rule] {
        #Rule(TipEventStore.sleepTimerStartedFromSheet) { $0.donations.count >= 2 }
    }

    /// "Got It" closes just this tip: the link it is about sits right below it, so it has no action of its own.
    @Tips.ActionBuilder var tipActions: [Action] {
        TipActions.gotIt()
    }
}

/// Tip 4 as an inline row in the Sleep Timer sheet. "Got It" needs no handling here (the shared wrapper retires the tip
/// after any action), and the row reads no `@Observable` environment: on the Mac the sheet is presented with only the sleep timer and the settings.
/// Empty (zero height) while the tip is not showing.
struct AutomaticSleepTimerTipRow: View {
    var body: some View {
        YourPodsInlineTip(AutomaticSleepTimerTip())
    }
}
