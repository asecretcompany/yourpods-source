import Foundation

/// A date written with its month named ("Nov 1, 2026", "1 Nov 2026"), never as digits alone: an all-numeric date was read as
/// a date gone by. `locale` and `timeZone` are for tests; the app uses the user's own, so the day is the
/// listener's.
enum UltraDate {
    static func named(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle().day().month(.abbreviated).year().locale(locale)
        style.timeZone = timeZone
        return date.formatted(style)
    }
}
