import Foundation

/// How the Home Screen playback widget turns one stored playback state into its timeline.
///
/// The timeline holds a single entry. WidgetKit archives every entry with its own
/// PNG-encoded artwork, so the 24 projected entries 26.8 built while playing cost 24
/// artwork encodes per timeline. That was the widget extension's hot path in the 26.8
/// energy report. The progress bar and the elapsed time advance on their own through
/// `timerInterval` views, so one entry shows the same thing.
///
/// Compiled into the app target too, so the tests can reach it.
enum PlaybackTimelinePlan {
    /// The clock the progress bar and elapsed time run on: from when playback would have
    /// been at 0:00 to when it reaches the end, assuming 1x speed.
    ///
    /// Anchored at the time the state was written (`lastUpdated`), not at the read: the app
    /// does not rewrite the store on every progress tick, so the stored position is as of the
    /// write. A stamp later than `date` (clock skew) anchors at `date`, so the bar never runs
    /// backwards.
    ///
    /// `nil` when nothing is advancing: paused, idle, no known duration, already at the end,
    /// or a playing state so old (the app was killed mid-play) that its projected end has passed.
    static func progressInterval(for data: ComplicationData, at date: Date) -> ClosedRange<Date>? {
        guard data.isPlaying, data.durationSeconds > 0 else { return nil }
        let position = max(data.positionSeconds, 0)
        guard position < data.durationSeconds else { return nil }
        let anchor = min(data.lastUpdated, date)
        let start = anchor.addingTimeInterval(-Double(position))
        let end = start.addingTimeInterval(Double(data.durationSeconds))
        guard end > date else { return nil }
        return start...end
    }

    /// How often a playing timeline re-reads the stored position, at most: 26.8's cadence
    /// (24 entries × 30s, then `.atEnd`).
    ///
    /// The clock assumes 1x speed, and the app doesn't reload the widget on a seek or a speed
    /// change, so this is what bounds the drift for a listener at 1.5x or after a skip.
    static let reanchorInterval: TimeInterval = 12 * 60

    /// When WidgetKit should ask for a new timeline: the projected end of the episode, or
    /// `reanchorInterval` from now, whichever comes first.
    ///
    /// `nil` means only when the app reloads the timeline, which it does on play, pause and
    /// every episode change.
    static func refreshDate(for data: ComplicationData, at date: Date) -> Date? {
        guard let interval = progressInterval(for: data, at: date) else { return nil }
        return min(interval.upperBound, date.addingTimeInterval(reanchorInterval))
    }
}
