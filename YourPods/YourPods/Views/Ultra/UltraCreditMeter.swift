import SwiftUI

/// The allowance meter (Settings and the Ultra page; parity C8): how much of the allowance is left as a whole
/// percentage ("62% left"), when it renews, and a bar in the level's colour (`UltraGaugeLevel.tint`). It gives no figure of the allowance
/// itself. The words are the whole meter, and the bar only repeats them, so VoiceOver reads the lines as one element
/// and skips the bar: the spoken percentage carries what amber or red carry, so colour is never the only signal. Not animated (Reduce
/// Motion). The meter gates itself: with no usable allowance (`UltraGauge.share(_:)` is nil) it draws nothing, so every caller may place
/// it for an account that has Ultra and has read its credits.
struct UltraCreditMeter: View {
    let credits: UltraCredits

    var body: some View {
        if let share = UltraGauge.share(credits) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(Self.lines(credits).enumerated()), id: \.offset) { index, line in
                    Text(line)
                        .font(index == 0 ? .headline : .subheadline)
                        .foregroundStyle(index == 0 ? .primary : .secondary)
                }
                ProgressView(value: share)
                    .tint(UltraGauge.level(share).tint)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    /// "N% left", then "Renews on …" only when the renewal date is known (never "Renews on ." or a placeholder). A balance below zero reads
    /// "0% left" and one past the allowance "100% left". Empty when the credits carry no usable allowance, the date included.
    /// `locale` and `timeZone` are for tests; the app uses the user's.
    static func lines(_ credits: UltraCredits, locale: Locale = .current, timeZone: TimeZone = .current) -> [String] {
        guard let share = UltraGauge.share(credits) else { return [] }
        var lines = [UltraGaugeCopy.percentLeft(UltraGauge.percent(share), locale: locale)]
        if let refillAt = credits.refillAt {
            lines.append(UltraPageCopy.refill(refillAt, locale: locale, timeZone: timeZone))
        }
        return lines
    }
}

extension UltraGaugeLevel {
    /// The bar's (and the ring's) colour: the normal tint above a quarter left, amber at a quarter or less, red at a tenth or less
    /// (the sync contract).
    var tint: Color {
        switch self {
        case .ok: .accentColor
        case .low: .orange
        case .critical: .red
        }
    }
}
