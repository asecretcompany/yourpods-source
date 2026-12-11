import Foundation

/// A length in words, as the web's `durationWords` writes it ("3 hr 1 min", "37 sec"): the episode map's
/// lengths and their VoiceOver labels. Foundation only, a function of its arguments.
///
/// The web works on a fractional `sec`; this takes whole seconds, which `UltraResultsLayout.wholeSeconds(_:)`
/// truncates where the web rounds. Every length that reaches this type is an integer today, so the two agree;
/// a fractional length would differ by up to a second at a rounding edge. `parts` also assumes its input is
/// already clamped (to `UltraResultsLayout.maxSec`): `wholeSeconds + 30` would overflow near `Int.max`.
enum UltraDurationWords {
    enum Width: Sendable { case short, long }
    enum Parts: Equatable, Sendable { case seconds(Int), minutes(Int), hours(Int), hoursMinutes(Int, Int) }

    /// web `durationWords`: under a minute, seconds (at least 1); else whole minutes rounded half up;
    /// from an hour, hours and minutes, the minutes dropped when zero. The web's `sec < 59.5` test is
    /// `wholeSeconds <= 59` for whole seconds.
    static func parts(wholeSeconds: Int) -> Parts {
        if wholeSeconds <= 59 { return .seconds(max(1, wholeSeconds)) }
        let totalMinutes = (wholeSeconds + 30) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 { return .minutes(minutes) }
        if minutes == 0 { return .hours(hours) }
        return .hoursMinutes(hours, minutes)
    }

    /// Each number through `Measurement<UnitDuration>.formatted(.measurement(width:usage:))` in `locale`,
    /// the pieces joined by one space: "3 hr 1 min", "3 hours 1 minute", "37 sec". (`Duration.UnitsFormatStyle`
    /// would add a comma.)
    static func string(wholeSeconds: Int, width: Width, locale: Locale) -> String {
        switch parts(wholeSeconds: wholeSeconds) {
        case .seconds(let s): return piece(s, .seconds, width, locale)
        case .minutes(let m): return piece(m, .minutes, width, locale)
        case .hours(let h): return piece(h, .hours, width, locale)
        case .hoursMinutes(let h, let m):
            return piece(h, .hours, width, locale) + " " + piece(m, .minutes, width, locale)
        }
    }

    private static func piece(_ n: Int, _ unit: UnitDuration, _ width: Width, _ locale: Locale) -> String {
        Measurement(value: Double(n), unit: unit)
            .formatted(.measurement(width: width == .short ? .abbreviated : .wide, usage: .asProvided).locale(locale))
    }
}
