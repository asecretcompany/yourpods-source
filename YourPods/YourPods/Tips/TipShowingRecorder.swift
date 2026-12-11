import Foundation
import OSLog

/// Decides when a tip's showing counts as a day: only when TipKit allows the tip AND its view is on screen. TipKit saying
/// a tip may show is not the tip on screen, and a day recorded for a tip nobody saw would both spend one of its two days
/// and hold every other tip back for the rest of the day.
///
/// - Inline: on screen means the `TipView` has appeared, has a non-zero drawn size, and at least half of it is inside its
///   viewport (`onScrollVisibilityChange(threshold: 0.5)`): a row at the bottom of a scroll view is appeared and drawn
///   while it sits below the fold. With no scroll view around it, the viewport is the window, so a row in a plain stack
///   reports visible on its own (probed on iOS 27.2). Until the first report it counts as not visible.
/// - Popover: on screen means the anchor is between `onAppear` and `onDisappear`. TipKit has no "presented" callback, so
///   an anchor on screen whose popover UIKit could not present still records; each popover day is logged so a live look
///   can compare.
///
/// Records once per time both inputs become true, so the ledger is written only on change.
@MainActor
final class TipShowingRecorder {
    enum Kind { case popover, inline }

    private static let logger = Logger(subsystem: "com.yourpods", category: "tips")

    private let kind: Kind
    private let center: TipsCenter?
    private var displayable = false
    /// Tracked apart from `drawn`: a view that leaves and comes back at the same size fires no size change, so appearing
    /// again has to count on its own.
    private var appeared = false
    private var drawn: Bool
    /// Inline only: at least half of the row is in its viewport. A popover is presented above everything, so it counts as
    /// visible.
    private var visible: Bool
    private var recorded = false

    /// `center` is for tests; the wrappers use `TipsCenter.shared`.
    init(kind: Kind, center: TipsCenter? = nil) {
        self.kind = kind
        self.center = center
        drawn = kind == .popover
        visible = kind == .popover
    }

    /// What TipKit's `shouldDisplayUpdates` last said.
    func setDisplayable(_ displayable: Bool, tip: some YourPodsTip, now: Date = .now) {
        self.displayable = displayable
        evaluate(tip, now: now)
    }

    /// Whether the tip's view (inline) or anchor (popover) is in the hierarchy: `onAppear` / `onDisappear`.
    func setAppeared(_ appeared: Bool, tip: some YourPodsTip, now: Date = .now) {
        self.appeared = appeared
        evaluate(tip, now: now)
    }

    /// Inline only: whether at least half of the row is in its viewport (`onScrollVisibilityChange`), which reports only when
    /// that crosses the threshold, never per frame.
    func setVisible(_ visible: Bool, tip: some YourPodsTip, now: Date = .now) {
        self.visible = visible
        evaluate(tip, now: now)
    }

    /// Inline only: whether the `TipView` has a non-zero drawn size. A popover's anchor counts as drawn.
    func setDrawn(_ drawn: Bool, tip: some YourPodsTip, now: Date = .now) {
        self.drawn = drawn
        evaluate(tip, now: now)
    }

    private func evaluate(_ tip: some YourPodsTip, now: Date) {
        guard displayable && appeared && drawn && visible else {
            recorded = false
            return
        }
        guard !recorded else { return }
        recorded = true
        if kind == .popover {
            Self.logger.info("⟦TIPS⟧ popover \(tip.id, privacy: .public) allowed with its anchor on screen; recording the day")
        }
        (center ?? TipsCenter.shared).tipBecameVisible(tip, now: now)
    }
}
