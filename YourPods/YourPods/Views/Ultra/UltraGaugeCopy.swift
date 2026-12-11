import Foundation

/// The words of the Ultra allowance as a share, through the string catalog.
///
/// Where each string comes from. `percentLeft`, `month`, `accessibilityLabel` and `settingsTitle` are the web's in English, German,
/// Spanish, French, Italian and Dutch (`web/src/i18n/content/<lang>/ultra.ts`: `page.left`, `gauge.*`, `settings.gauge`). `settingsHint`
/// is the web's sentence with the placements iOS uses, and French says "votre". `openHint` is iOS-only: the web has no hint. The other
/// adaptations to this app's rules are in `UltraPageCopy.note`, not here: German says "Folge" and the Dutch adds "van je bundel", because
/// `UltraCopyGuardTests.test_theAllowanceWord_isTheSameInEveryStringThatNamesIt` wants the allowance word in every string that names it.
///
/// A share is a whole percentage written as an `Int`, which the catalog carries as `%lld`; no string here carries a figure of the
/// allowance itself. Every body is one `String(localized:)` or a composition of them, so a helper that returns these may feed an
/// accessibility modifier (`LocalizationAccessibilityGuardTests.approvedProducers`). What an account may use is its "allowance"; nothing
/// here says "credits".
enum UltraGaugeCopy {

    /// "62% left": how much of the allowance is left, beside the renewal date. `locale` is for tests; the app uses the user's.
    static func percentLeft(_ percent: Int, locale: Locale = .current) -> String {
        String(localized: "ultra.page.leftPercent", defaultValue: "\(percent)% left", locale: locale,
               comment: "How much of the Ultra allowance is left, as a whole percentage from 0 to 100, e.g. '62% left'. Short: it sits beside the renewal date. Never call the allowance credits.")
    }

    /// "Monthly · 62% left": the first line of the ring's small popover.
    static func month(_ percent: Int) -> String {
        String(localized: "ultra.gauge.month", defaultValue: "Monthly · \(percent)% left",
               comment: "First line of the small popover of the Ultra allowance ring: the share of this period's allowance that is left, e.g. 'Monthly · 62% left'.")
    }

    /// What VoiceOver speaks for the ring, and its Mac tooltip: "Ultra allowance: 62% of this month's left".
    static func accessibilityLabel(_ percent: Int) -> String {
        String(localized: "ultra.gauge.a11y", defaultValue: "Ultra allowance: \(percent)% of this month's left",
               comment: "Spoken by VoiceOver for the Ultra allowance ring, and its Mac tooltip. Argument 1 is a whole percentage. Ultra stays untranslated. Never call the allowance credits.")
    }

    /// "Renews on Nov 1, 2026", or nothing when the allowance has no renewal date.
    static func renewalValue(_ refillAt: Date?) -> String {
        refillAt.map { UltraPageCopy.refill($0) } ?? ""
    }

    /// The hint of the ring and of Home's allowance section: activating it opens the Ultra page.
    static var openHint: String {
        String(localized: "ultra.gauge.openHint", defaultValue: "Opens Ultra.",
               comment: "VoiceOver hint of the Ultra allowance ring and of Home's allowance section: activating it opens the Ultra page. Ultra stays untranslated.")
    }

    /// The Settings switch's name.
    static var settingsTitle: String {
        String(localized: "ultra.settings.gauge", defaultValue: "Show allowance gauge",
               comment: "Label of a switch in Settings (Ultra section): show a small ring with how much of the Ultra allowance is left. Spoken by VoiceOver as the switch's name.")
    }

    /// The Settings switch's footer and VoiceOver hint: where the ring appears.
    static var settingsHint: String {
        String(localized: "ultra.settings.gaugeHint",
               defaultValue: "A small gauge shows how much of this month's allowance is left: in the sidebar on a Mac or iPad, in the mini player on an iPhone, and on Home.",
               comment: "Footer and VoiceOver hint of the switch 'Show allowance gauge' in Settings (Ultra section). Names where the ring appears. 'Home' is the Home tab's own name. Never call the allowance credits.")
    }
}
