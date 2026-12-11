import SwiftUI
import TipKit

// The shared TipKit layer every contextual tip is built on: the parameters and events rules read, the ids actions carry,
// the protocol that gives each tip the gate rule and "Don't Show Tips", and the two ways a tip is put on screen.

// MARK: - Rule inputs

/// The parameters tip rules read. Transient: each launch starts closed, and `TipsCenter` writes them once TipKit is
/// configured. A rule reads only these and `TipEventStore`'s events, never player state.
enum TipInputs {
    /// Every tip's first rule: tips are on, onboarding is done, and CarPlay is not connected (`TipsGateInputs.isOpen`).
    @Parameter(.transient) static var gateOpen: Bool = false
    /// The show now playing is one the listener follows, so its own settings exist to point at.
    @Parameter(.transient) static var playingShowIsFollowed: Bool = false
}

// MARK: - Events

/// The counted actions behind tip thresholds, one TipKit event per `TipEvent`. A rule compares an event's donation count
/// with an integer literal (TipKit accepts nothing else there); `TipRuleThresholdGuardTests` pins each literal to its
/// `TipThresholds` constant.
enum TipEventStore {
    static let skipButtonTapped = Tips.Event(id: "tips.event.skipButtonTapped")
    static let speedPicked = Tips.Event(id: "tips.event.speedPicked")
    static let soundOptionToggled = Tips.Event(id: "tips.event.soundOptionToggled")
    static let sleepTimerStartedFromSheet = Tips.Event(id: "tips.event.sleepTimerStartedFromSheet")
    static let showPageVisited = Tips.Event(id: "tips.event.showPageVisited")

    /// The TipKit event a `TipEvent` donates to.
    static func event(for event: TipEvent) -> Tips.Event<Tips.EmptyDonation> {
        switch event {
        case .skipButtonTapped: skipButtonTapped
        case .speedPicked: speedPicked
        case .soundOptionToggled: soundOptionToggled
        case .sleepTimerStartedFromSheet: sleepTimerStartedFromSheet
        case .showPageVisited: showPageVisited
        }
    }
}

// MARK: - Actions

/// The ids tip actions carry. `TipsCenter.handleAction(id:)` consumes `dontShowTips`; each tip's host handles the rest.
enum TipActionID {
    static let dontShowTips = "tips.dontShow"
    static let showSettings = "tips.showSettings"
    static let turnOn = "tips.turnOn"
    static let organizeByGenre = "tips.organizeByGenre"
    /// Closes just this tip; other tips still appear.
    static let gotIt = "tips.gotIt"
}

/// Actions more than one tip offers.
enum TipActions {
    /// Opens the playing show's own settings. A verb, not a label.
    static func showSettings() -> Tips.Action {
        Tips.Action(id: TipActionID.showSettings,
                    title: String(localized: "tips.action.showSettings",
                                  defaultValue: "Show Settings",
                                  comment: "Button on a tip. A verb: it opens this podcast's own settings screen. Not a heading."))
    }

    /// Closes just this tip, for good. For a tip with no action of its own: without it, "Don't Show Tips" would be the only
    /// button, drawn as the prominent one. Handled like any host action, so the tip retires after it.
    static func gotIt() -> Tips.Action {
        Tips.Action(id: TipActionID.gotIt,
                    title: String(localized: "tips.action.gotIt",
                                  defaultValue: "Got It",
                                  comment: "Button on a tip. Closes this one tip for good; other tips still appear. Not a heading."))
    }

    /// Turns every tip off (the same switch as Settings → About → Show Tips). Always a tip's last action.
    static func dontShowTips() -> Tips.Action {
        Tips.Action(id: TipActionID.dontShowTips,
                    title: String(localized: "tips.action.dontShow",
                                  defaultValue: "Don’t Show Tips",
                                  comment: "Button on every tip. Turns off all tips in the app, not just this one. They can be turned back on in Settings."))
    }
}

// MARK: - The tip protocol

/// A YourPods tip. A conforming tip writes only its own rules and actions; the defaults below put the gate rule first and
/// "Don't Show Tips" last, so no tip can skip either.
///
/// The defaults carry `@Tips.RuleBuilder` / `@Tips.ActionBuilder` explicitly: in a protocol extension the attribute is not
/// inferred, and without it the body is not a builder.
protocol YourPodsTip: Tip {
    /// This tip's own rules, after the gate rule.
    @Tips.RuleBuilder var tipRules: [Rule] { get }
    /// This tip's own actions, before "Don't Show Tips".
    @Tips.ActionBuilder var tipActions: [Action] { get }
    /// Using any of these features retires the tip for good (`TipsCenter.featureUsed(_:)`).
    static var retiredBy: Set<TipFeature> { get }
    /// The events this tip's rules count. `TipsCenter.record` stops donating an event once every tip that counts it has
    /// retired; `TipRuleThresholdGuardTests` checks this against the tip's `#Rule`s.
    static var countedEvents: Set<TipEvent> { get }
}

extension YourPodsTip {
    @Tips.RuleBuilder var rules: [Rule] {
        #Rule(TipInputs.$gateOpen) { $0 }
        tipRules
    }

    @Tips.ActionBuilder var actions: [Action] {
        tipActions
        TipActions.dontShowTips()
    }

    var tipRules: [Rule] { [] }
    var tipActions: [Action] { [] }
    static var countedEvents: Set<TipEvent> { [] }
}

// MARK: - Catalog

/// Every tip the app can show. `TipsCenter` sweeps it at launch (retiring tips whose days are used up) and when a feature
/// is used. `TipsCenterTests` pins that it is not empty, that ids are unique and that every tip ends with "Don't Show Tips".
enum YourPodsTipCatalog {
    static var all: [any YourPodsTip] {
        [
            PerShowSkipTip(),
            SpeedForEpisodeTip(),
            SoundOptionsTip(),
            AutomaticSleepTimerTip(),
            PodcastSettingsTip(),
            NotificationsTip(),
            UpNextGesturesTip(),
            GroupsTip(),
        ]
    }

    /// The tips that `feature` retires.
    static func tips(retiredBy feature: TipFeature) -> [any YourPodsTip] {
        all.filter { type(of: $0).retiredBy.contains(feature) }
    }
}

// MARK: - Presentation

/// How tips are presented while VoiceOver runs. A popover takes VoiceOver's focus away from the control the listener was
/// on, so it is not presented then; an inline tip is part of the screen and is read in order with it.
enum TipPresentationPolicy {
    static func presentsPopover(voiceOverRunning: Bool) -> Bool {
        !voiceOverRunning
    }
}

extension View {
    /// Keeps `isDisplayable` in step with whether TipKit allows `tip`: nil until the task has asked, then TipKit's answer.
    /// For a `List` that adds a tip's row only while it may show (Up Next's tip 7): a `List` gives even an empty row a
    /// cell. TipKit's answer lags a parameter write by a moment (still the old one after the write and a yield), and a later
    /// update brings the row in; where that stale answer would let a second tip into a shared slot, the slot decides
    /// app-side instead (the player's tips 1 and 3, `PlayerTipSlot`).
    func tipDisplayable(_ tip: some YourPodsTip, _ isDisplayable: Binding<Bool?>) -> some View {
        task {
            isDisplayable.wrappedValue = tip.shouldDisplay
            for await shown in tip.shouldDisplayUpdates {
                isDisplayable.wrappedValue = shown
            }
        }
    }
}

extension View {
    /// Attaches `tip` as a popover. "Don't Show Tips" is handled here; any other action goes to `onAction` with its id and
    /// then retires the tip. Each day the tip is visible is recorded, for the two-day cap, and the tip waits for another
    /// day while a different tip has already shown today (`TipsCenter.isHeldBack`).
    ///
    /// Always pass a non-nil `arrowEdge`: the same source then compiles to the iOS 18.0 overload, the 18.4 one and the Mac
    /// one. On iOS UIKit places the popover wherever it fits, so the edge is a preference only.
    func yourPodsPopoverTip(_ tip: some YourPodsTip, arrowEdge: Edge = .top,
                            onAction: @escaping @MainActor @Sendable (String) -> Void = { _ in }) -> some View {
        modifier(YourPodsPopoverTipModifier(tip: tip, arrowEdge: arrowEdge, onAction: onAction))
    }
}

private struct YourPodsPopoverTipModifier<T: YourPodsTip>: ViewModifier {
    let tip: T
    let arrowEdge: Edge
    let onAction: @MainActor @Sendable (String) -> Void
    @State private var recorder = TipShowingRecorder(kind: .popover)
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverRunning

    func body(content: Content) -> some View {
        let tip = tip
        let onAction = onAction
        // Reads the showing ledger, so a tip that loses today to another one goes away as soon as that one records its day,
        // and comes back (recording its own day) once the hold lifts.
        let held = TipsCenter.shared.isHeldBack(tipID: tip.id, now: .now)
        // No popover while VoiceOver runs: it would take focus from the control the listener is on. A suppressed popover
        // records no day, so it keeps both of its days for when VoiceOver is off.
        let suppressed = !TipPresentationPolicy.presentsPopover(voiceOverRunning: voiceOverRunning)
        content
            .popoverTip(held || suppressed ? nil : tip, arrowEdge: arrowEdge) { action in
                TipActionRouting.handle(action.id, from: tip, onAction: onAction)
            }
            // A day counts only while the anchor is on screen (TipShowingRecorder).
            .onAppear { recorder.setAppeared(true, tip: tip) }
            .onDisappear { recorder.setAppeared(false, tip: tip) }
            .task(id: TipActionRouting.ShowingKey(tipID: tip.id, held: held, suppressed: suppressed)) {
                await TipActionRouting.feed(recorder, from: tip, held: held || suppressed)
            }
    }
}

/// `tip` as an inline row, with the same action handling, day recording and one-tip-a-day hold-back as
/// `yourPodsPopoverTip`.
struct YourPodsInlineTip<T: YourPodsTip>: View {
    private let tip: T
    private let onAction: @MainActor @Sendable (String) -> Void
    @State private var recorder = TipShowingRecorder(kind: .inline)

    init(_ tip: T, onAction: @escaping @MainActor @Sendable (String) -> Void = { _ in }) {
        self.tip = tip
        self.onAction = onAction
    }

    var body: some View {
        let tip = tip
        let onAction = onAction
        let held = TipsCenter.shared.isHeldBack(tipID: tip.id, now: .now)
        TipView(held ? nil : tip) { action in
            TipActionRouting.handle(action.id, from: tip, onAction: onAction)
        }
        // A day counts only while the tip has appeared and is drawn: TipView is empty (zero height) while TipKit holds it
        // back. Tracked apart, because a row that returns at the same height (tab switch, push and pop) fires no size change.
        .onGeometryChange(for: Bool.self) { $0.size.height > 0 } action: { recorder.setDrawn($0, tip: tip) }
        // And only once at least half of it is in view: a row at the bottom of a scroll view is drawn below the fold.
        .onScrollVisibilityChange(threshold: 0.5) { recorder.setVisible($0, tip: tip) }
        .onAppear { recorder.setAppeared(true, tip: tip) }
        .onDisappear { recorder.setAppeared(false, tip: tip) }
        .task(id: TipActionRouting.ShowingKey(tipID: tip.id, held: held, suppressed: false)) {
            await TipActionRouting.feed(recorder, from: tip, held: held)
        }
    }
}

@MainActor
private enum TipActionRouting {
    /// "Don't Show Tips" turns tips off and leaves this tip eligible for when they come back. Anything else is the host's
    /// action, after which the tip has done its job.
    static func handle(_ id: String, from tip: some YourPodsTip, onAction: @MainActor @Sendable (String) -> Void) {
        if TipsCenter.shared.handleAction(id: id) { return }
        onAction(id)
        tip.invalidate(reason: .actionPerformed)
    }

    /// Restarts the TipKit feed when the hold changes: TipKit does not repeat a "displayable" it already sent, so a tip
    /// that was held back would otherwise show later with no day recorded.
    struct ShowingKey: Equatable {
        let tipID: String
        let held: Bool
        /// A popover not presented while VoiceOver runs.
        let suppressed: Bool
    }

    /// Passes TipKit's "may display" to the recorder until the view goes away or the hold changes. A held-back tip is
    /// never displayable here.
    static func feed(_ recorder: TipShowingRecorder, from tip: some YourPodsTip, held: Bool) async {
        recorder.setDisplayable(false, tip: tip)
        guard !held else { return }
        for await shown in tip.shouldDisplayUpdates {
            recorder.setDisplayable(shown, tip: tip)
        }
    }
}
