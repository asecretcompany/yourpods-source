import Foundation

/// The bar renders this snapshot; playback and persistence remain in the app.
nonisolated public struct BarState: Sendable, Equatable {
    /// Creates the bar's display snapshot without owning playback.
    public init(status: BarStatus = .idle, title: String = "", positionSec: Double = 0,
                durationSec: Double = 0, settings: AppSettings = AppSettings()) {
        self.status = status
        self.title = title
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.settings = settings
    }

    public var status: BarStatus = .idle
    public var title = ""
    public var positionSec: Double = 0
    public var durationSec: Double = 0
    public var settings = AppSettings()

    public var isPlaying: Bool { status.isPlaying }
}

/// The bar's time readout. Kept pure so the status item can tell what a playback tick costs
/// and so the item can reserve a width that does not move with the clock.
nonisolated enum BarTimeLabel {
    /// The text on show right now; empty when the readout is off or the length is unknown.
    static func text(_ state: BarState) -> String {
        Model.timeLabel(mode: state.settings.timeDisplay.rawValue,
                        position: state.positionSec, duration: state.durationSec)
    }

    /// The widest the readout gets while this episode plays, with every digit written as a
    /// zero. The bar draws the readout in a monospaced-digit font, so every digit has one
    /// width and this string measures the room the readout needs for the whole episode.
    /// Reserving that, rather than measuring the text on show, keeps the item from
    /// changing width as the clock ticks over (and every item to its left from shifting).
    static func slot(_ state: BarState) -> String {
        let widest: Double
        switch state.settings.timeDisplay {
        case .none: return ""
        case .remaining: widest = 0                                       // "-" plus the full length
        case .elapsed, .total: widest = max(state.positionSec, state.durationSec)
        }
        let text = Model.timeLabel(mode: state.settings.timeDisplay.rawValue,
                                   position: widest, duration: state.durationSec)
        return String(text.map { $0.isNumber ? "0" : $0 })
    }
}

/// What a new `BarState` costs the status item.
///
/// The playback position arrives twice a second and is part of `BarState`, so a plain
/// `state != oldValue` is true on every tick. But a tick moves nothing the bar draws unless
/// a time readout is on, and then only when the text on show changes (once a second); and it
/// never moves the layout, which reserves the readout's room up front. Each redraw of a
/// status item makes AppKit re-snapshot it for every menu bar, so this is worth deciding.
nonisolated enum BarRefresh: Equatable {
    /// Nothing visible differs.
    case none
    /// Only the time readout's text differs; the layout stands.
    case redraw
    /// Something that shapes the layout differs.
    case relayout

    static func after(_ old: BarState, _ new: BarState) -> BarRefresh {
        var probe = old
        probe.positionSec = new.positionSec
        probe.durationSec = new.durationSec
        guard probe == new else { return .relayout }
        if BarTimeLabel.slot(old) != BarTimeLabel.slot(new) { return .relayout }
        return BarTimeLabel.text(old) != BarTimeLabel.text(new) ? .redraw : .none
    }
}
