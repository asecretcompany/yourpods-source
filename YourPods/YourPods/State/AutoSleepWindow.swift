import Foundation

/// A daily interval on the listener's local clock, with an inclusive start and exclusive end.
struct AutoSleepWindow: Equatable {
    private let startMinute: Int
    private let endMinute: Int

    init?(startMinute: Int, endMinute: Int) {
        let minutesOfDay = 0..<1440
        guard minutesOfDay.contains(startMinute), minutesOfDay.contains(endMinute),
              startMinute != endMinute else { return nil }
        self.startMinute = startMinute
        self.endMinute = endMinute
    }

    func contains(_ date: Date, calendar: Calendar) -> Bool {
        closing(containing: date, calendar: calendar) != nil
    }

    /// The end of the window that holds the given date, or nil when the date is outside every window.
    func closing(containing date: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: date)
        if let tonight = interval(startingOn: today, calendar: calendar), tonight.contains(date) {
            return tonight.upperBound
        }
        guard crossesMidnight, let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
              let lastNight = interval(startingOn: yesterday, calendar: calendar), lastNight.contains(date) else {
            return nil
        }
        return lastNight.upperBound
    }

    /// The first opening strictly after the given date.
    func nextOpening(after date: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: date)
        // Tomorrow can have no window if both edges fall in a skipped clock hour.
        for offset in 0...2 {
            if let day = calendar.date(byAdding: .day, value: offset, to: today),
               let opening = interval(startingOn: day, calendar: calendar)?.lowerBound,
               opening > date {
                return opening
            }
        }
        return nil
    }

    private var crossesMidnight: Bool { startMinute > endMinute }

    private func interval(startingOn day: Date, calendar: Calendar) -> Range<Date>? {
        // A repeated hour still belongs to one continuous window. A skipped time moves
        // to the next valid time, which can make the interval empty for that day.
        guard let opening = boundary(startMinute, on: day, repetition: .first, calendar: calendar),
              let closingDay = calendar.date(byAdding: .day, value: crossesMidnight ? 1 : 0, to: day),
              let closing = boundary(endMinute, on: closingDay, repetition: .last, calendar: calendar),
              opening < closing else { return nil }
        return opening..<closing
    }

    private func boundary(
        _ minute: Int,
        on day: Date,
        repetition: Calendar.RepeatedTimePolicy,
        calendar: Calendar
    ) -> Date? {
        guard let time = calendar.date(
            bySettingHour: minute / 60,
            minute: minute % 60,
            second: 0,
            of: day,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: repetition
        ), calendar.isDate(time, inSameDayAs: day) else { return nil }
        return time
    }
}
