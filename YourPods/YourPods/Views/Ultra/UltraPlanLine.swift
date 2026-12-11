import SwiftUI
#if os(iOS)
import StoreKit
#endif

/// The words of the Ultra plan line: how the subscription is billed, when it renews or ends, and the button that
/// manages it. What an account may use is its "allowance"; this line is about the subscription, and nothing here says "credits". It
/// never says the plan expires: it renews or it ends.
enum UltraPlanCopy {

    /// The lines in reading order: how it is billed (nothing when the server's `via` is a value this build does not know), then the date
    /// line. `locale` and `timeZone` are for tests; the app uses the listener's. A date is written long, with the month named
    /// (`Date.FormatStyle(date: .long, time: .omitted)`), because an all-numeric date can be read as a date gone by.
    static func lines(place: UltraBillingPlace, date: UltraPlanDate, locale: Locale = .current,
                      timeZone: TimeZone = .current) -> [LocalizedStringResource] {
        var lines: [LocalizedStringResource] = []
        switch place {
        case .appStore:
            lines.append(LocalizedStringResource("ultra.plan.appStore", defaultValue: "Billed through the App Store", locale: locale,
                                                 comment: "First line of the plan under the Ultra allowance in Settings, for an Ultra subscription the App Store bills. A plain statement: no full stop. Keep 'App Store' as Apple's name for it in the language (the app's other strings say 'App Store' too)."))
        case .web:
            lines.append(LocalizedStringResource("ultra.plan.web", defaultValue: "Billed on the web", locale: locale,
                                                 comment: "First line of the plan under the Ultra allowance in Settings, for an Ultra subscription billed on the YourPods website instead of the App Store. A plain statement: no full stop. 'The web' means the website, not the internet."))
        case .unknown:
            break
        }
        switch date {
        case .renews(let renewal):
            let text = longDate(renewal, locale: locale, timeZone: timeZone)
            lines.append(LocalizedStringResource("ultra.plan.renews", defaultValue: "Renews on \(text)", locale: locale,
                                                 comment: "Line under the Ultra plan: when the subscription renews. Argument 1 is the date, written long with the month's name, e.g. 'November 19, 2026'. Same wording as the allowance's 'Renews on' line. Short: it sits on one line. Never say it expires."))
        case .ends(let end):
            let text = longDate(end, locale: locale, timeZone: timeZone)
            lines.append(LocalizedStringResource("ultra.plan.ends", defaultValue: "Ends on \(text)", locale: locale,
                                                 comment: "Line under the Ultra plan once the listener has cancelled: the last day of the subscription. Argument 1 is the date, written long with the month's name, e.g. 'November 19, 2026'. Short: it sits on one line."))
        case .paymentProblem:
            lines.append(LocalizedStringResource("ultra.plan.paymentProblem", defaultValue: "Payment problem", locale: locale,
                                                 comment: "Line under the Ultra plan when the last payment for the subscription failed. A plain statement: no full stop, no blame. The listener fixes it where the subscription is managed."))
        case .none:
            break
        }
        return lines
    }

    /// The Manage button's title.
    static var manage: LocalizedStringResource {
        LocalizedStringResource("ultra.plan.manage", defaultValue: "Manage subscription",
                                comment: "Button in Settings (Ultra section) that opens where the Ultra subscription is changed or cancelled: Apple's subscriptions sheet, or the YourPods account page in the browser. A button label: an action, no full stop. Follow the app's 'Manage Profiles' wording for 'Manage'.")
    }

    /// What VoiceOver reads for the lines: all of them as one thought, in the order they are drawn. Empty when there is no line.
    static func accessibilityLabel(place: UltraBillingPlace, date: UltraPlanDate, locale: Locale = .current,
                                   timeZone: TimeZone = .current) -> String {
        lines(place: place, date: date, locale: locale, timeZone: timeZone)
            .map { String(localized: $0) }
            .joined(separator: ". ")
    }

    private static func longDate(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        date.formatted(Date.FormatStyle(date: .long, time: .omitted, locale: locale, timeZone: timeZone))
    }
}

/// How Ultra is billed and where to manage it, for an account whose plan the server reports: the lines (one VoiceOver element) and the
/// Manage button (its own). It draws for `UltraOfferState.plan` and nothing else, and it is not the gate: its one call site,
/// `UltraAllowanceSettingsSection`, is built only for an account with Ultra.
///
/// The model is read as an optional, because a macOS sheet inherits no environment (the Mac's hidden-Settings sheet), and a required
/// read of a missing object traps there. With no model the view draws nothing.
struct UltraPlanLine: View {
    @Environment(UltraOfferModel.self) private var offer: UltraOfferModel?

    var body: some View {
        if let offer, case .plan(let place, let date, let manage) = offer.state {
            UltraPlanRows(place: place, date: date, manage: manage)
        }
    }
}

/// The rows of a plan: the lines, then the Manage control: Apple's subscriptions sheet (iOS only), a link in the browser, or nothing. A
/// plan with no line and no control (a billing place this build does not know, no date, no link) draws no row at all.
struct UltraPlanRows: View {
    let place: UltraBillingPlace
    let date: UltraPlanDate
    let manage: UltraManage

    var body: some View {
        let lines = UltraPlanCopy.lines(place: place, date: date)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    Text(line)
                        .font(index == 0 ? .headline : .subheadline)
                        .foregroundStyle(index == 0 ? .primary : .secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(UltraPlanCopy.accessibilityLabel(place: place, date: date))
        }
        if case .link(let url) = manage {
            Link(destination: url) { Text(UltraPlanCopy.manage) }
        }
        #if os(iOS)
        if case .appleSheet = manage {
            UltraAppleManageButton()
        }
        #endif
    }
}

#if os(iOS)
/// A button that opens the App Store's own subscriptions sheet, where the listener changes or cancels the plan. StoreKit's sheet exists on
/// iOS alone; on the Mac an App Store plan is managed through the link the server gives (`UltraManage.link`).
private struct UltraAppleManageButton: View {
    @State private var isPresented = false

    var body: some View {
        Button { isPresented = true } label: { Text(UltraPlanCopy.manage) }
            .manageSubscriptionsSheet(isPresented: $isPresented)
    }
}
#endif
