import SwiftUI

/// The words of the Ultra offer sheet. Ultra's results are made per episode, on request, within a monthly
/// allowance, so nothing here promises a summary for every episode, names a figure of ours, or offers a trial: the only numbers on the
/// sheet are the prices StoreKit gives (`price(_:plan:locale:)`) and the yearly plan's saving worked out from them (`saving(_:locale:)`).
/// It never says the plan expires: it renews until the listener cancels. It never says anything about ads.
enum UltraOfferCopy {

    static let title = LocalizedStringResource("ultra.offer.title", defaultValue: "YourPods Ultra",
        comment: "Title of the Ultra offer sheet, and the name of the product. 'YourPods Ultra' is a product name and is never translated.")

    // MARK: - What Ultra adds

    static let pointSummaries = LocalizedStringResource("ultra.offer.point.summaries",
        defaultValue: "Summaries and key points, so you can decide what to hear",
        comment: "First bullet on the Ultra offer sheet: what Ultra's summaries and key points are for. A phrase, no full stop. Do not promise that every episode gets a summary.")
    static let pointChapters = LocalizedStringResource("ultra.offer.point.chapters",
        defaultValue: "Chapters and topics you can jump to",
        comment: "Second bullet on the Ultra offer sheet: chapters and topics the listener can jump to inside an episode. A phrase, no full stop.")
    static let pointMoments = LocalizedStringResource("ultra.offer.point.moments",
        defaultValue: "Moments worth hearing, ready for Up Next",
        comment: "Third bullet on the Ultra offer sheet: the best moments of an episode, which can be put in the Up Next queue. 'Up Next' is the queue's screen name: use the app's own translation of it (de Als Nächstes, es A continuación, fr À suivre, it Prossimi, nl wachtrij). A phrase, no full stop.")
    static let pointAllowance = LocalizedStringResource("ultra.offer.point.allowance",
        defaultValue: "Works on a monthly allowance of episodes",
        comment: "Fourth bullet on the Ultra offer sheet: Ultra works on a monthly allowance of episodes; no number is stated. 'Allowance' is the app's word for it (de Kontingent, es asignación, fr quota, it disponibilità, nl bundel), never the word for credits. A phrase, no full stop.")
    static let pointIncludesPro = LocalizedStringResource("ultra.offer.point.includesPro",
        defaultValue: "Includes everything in YourPods Pro",
        comment: "Fifth bullet on the Ultra offer sheet: an Ultra subscription includes everything in YourPods Pro. 'YourPods Pro' is a product name and is not translated. A phrase, no full stop.")

    /// The five points in reading order.
    static let points: [LocalizedStringResource] = [pointSummaries, pointChapters, pointMoments, pointAllowance, pointIncludesPro]

    // MARK: - The offer

    /// The price line of `plan` (monthly unless told otherwise, today's line). `price` is StoreKit's already-localized price of that plan;
    /// the app never writes a figure of its own. `locale` is for tests.
    static func price(_ price: String, plan: UltraPlan = .monthly, locale: Locale = .current) -> LocalizedStringResource {
        switch plan {
        case .monthly:
            LocalizedStringResource("ultra.offer.price", defaultValue: "\(price) per month", locale: locale,
                comment: "Price line on the Ultra offer sheet. Argument 1 is the App Store's already-localized price, written with its currency; the app never makes up a number. Some languages write 'per month' with another preposition.")
        case .yearly:
            LocalizedStringResource("ultra.offer.price.yearly", defaultValue: "\(price) per year", locale: locale,
                comment: "Price line of the Ultra yearly plan, the pair of '<price> per month'. Argument 1 is the App Store's already-localized yearly price, written with its currency; the app never makes up a number. Write 'per year' the way this language's 'per month' line writes 'per month'.")
        }
    }

    static let renewal = LocalizedStringResource("ultra.offer.renewal",
        defaultValue: "Renews every month until you cancel. Cancel any time in the App Store.",
        comment: "Under the price on the Ultra offer sheet: the subscription renews each month until the listener cancels, and they cancel in the App Store. Two short sentences. Keep 'App Store' as Apple's name for it, as the app's other strings do. Never say the plan expires.")
    /// The yearly plan's renewal sentence, the pair of `renewal`.
    static let renewalYearly = LocalizedStringResource("ultra.offer.renewal.yearly",
        defaultValue: "Renews every year until you cancel. Cancel any time in the App Store.",
        comment: "Under the price of the Ultra yearly plan: the subscription renews each year until the listener cancels, and they cancel in the App Store. The pair of 'Renews every month until you cancel…': keep its second sentence word for word. Two short sentences. Keep 'App Store' as Apple's name for it. Never say the plan expires.")

    /// The renewal sentence of `plan`.
    static func renewal(for plan: UltraPlan) -> LocalizedStringResource {
        switch plan {
        case .monthly: renewal
        case .yearly: renewalYearly
        }
    }

    // MARK: - The plans

    /// The name of `plan` on its row of the plan choice. `locale` is for tests.
    static func planName(_ plan: UltraPlan, locale: Locale = .current) -> LocalizedStringResource {
        switch plan {
        case .monthly:
            LocalizedStringResource("ultra.offer.plan.monthly", defaultValue: "Monthly", locale: locale,
                comment: "Name of the Ultra monthly plan, on its row where the listener chooses between the yearly and the monthly plan, and at the start of its button in the setup card's 'Choose your plan' dialog. One word: use the word the allowance ring already uses for 'Monthly'.")
        case .yearly:
            LocalizedStringResource("ultra.offer.plan.yearly", defaultValue: "Yearly", locale: locale,
                comment: "Name of the Ultra yearly plan, on its row where the listener chooses between the yearly and the monthly plan, and at the start of its button in the setup card's 'Choose your plan' dialog. One word, the pair of 'Monthly'.")
        }
    }

    /// The setup card's dialog title, and VoiceOver's name for the two plan rows.
    static let planChoose = LocalizedStringResource("ultra.offer.plan.choose", defaultValue: "Choose your plan",
        comment: "Title of the dialog in which the listener chooses the Ultra yearly or monthly plan before buying, and what VoiceOver calls the two plan rows. 'Plan' is the subscription plan (yearly or monthly). Short.")

    /// `percent` as this locale writes a whole percent ("33%", French and German "33 %").
    static func percentText(_ percent: Int, locale: Locale = .current) -> String {
        percent.formatted(.percent.locale(locale))
    }

    /// "Save N%" on the yearly row: the whole percent the yearly plan saves against twelve monthly payments, worked out from the two App
    /// Store prices (`UltraYearlyPrice.savingPercent`) and written in the locale's own percent format. `locale` is for tests.
    static func saving(_ savingPercent: Int, locale: Locale = .current) -> LocalizedStringResource {
        let percent = percentText(savingPercent, locale: locale)
        return LocalizedStringResource("ultra.offer.saving", defaultValue: "Save \(percent)", locale: locale,
            comment: "On the Ultra yearly plan's row: what the yearly plan saves against paying monthly for twelve months. Argument 1 is the percentage, already written in the listener's number format with its percent sign (for example '33%' or '33 %'); never add a sign of your own. A short label, addressed to the listener.")
    }

    static let buy = LocalizedStringResource("ultra.offer.buy", defaultValue: "Subscribe",
        comment: "Button on the Ultra offer sheet that buys the Ultra subscription. This is BUYING A SUBSCRIPTION, not subscribing to a podcast. Use the same word as the Pro sheet's Subscribe button.")

    /// What VoiceOver reads for Subscribe: the product, the price and the period of `plan` (monthly unless told otherwise). `price` is
    /// that plan's price. `locale` is for tests.
    static func buyLabel(price: String, plan: UltraPlan = .monthly, locale: Locale = .current) -> LocalizedStringResource {
        switch plan {
        case .monthly:
            LocalizedStringResource("ultra.offer.buy.a11y", defaultValue: "Subscribe to YourPods Ultra, \(price) per month", locale: locale,
                comment: "Spoken by VoiceOver for the Subscribe button on the Ultra offer sheet, in place of its short title. Argument 1 is the App Store's already-localized price, written with its currency. This is BUYING A SUBSCRIPTION, not subscribing to a podcast. 'YourPods Ultra' is a product name and is not translated. It is heard once, without context: one complete thought.")
        case .yearly:
            LocalizedStringResource("ultra.offer.buy.a11y.yearly", defaultValue: "Subscribe to YourPods Ultra, \(price) per year", locale: locale,
                comment: "Spoken by VoiceOver for the Subscribe button when the Ultra yearly plan is selected, the pair of 'Subscribe to YourPods Ultra, <price> per month': keep its words up to the price. Argument 1 is the App Store's already-localized yearly price, written with its currency. This is BUYING A SUBSCRIPTION, not subscribing to a podcast. 'YourPods Ultra' is a product name and is not translated. It is heard once, without context: one complete thought.")
        }
    }

    /// The Subscribe button's VoiceOver label: `buyLabel(price:plan:locale:)` as a string, or the button's own word when there is no
    /// price. Each branch is one `String(localized:)`.
    static func buyAccessibilityLabel(price: String?, plan: UltraPlan = .monthly, locale: Locale = .current) -> String {
        guard let price else { return String(localized: buy) }
        return String(localized: buyLabel(price: price, plan: plan, locale: locale))
    }

    static let restore = LocalizedStringResource("ultra.offer.restore", defaultValue: "Restore Purchases",
        comment: "Button on the Ultra offer sheet that restores earlier App Store purchases. Use the same words as the Pro sheet's Restore Purchases button.")

    // MARK: - After a purchase

    static let confirming = LocalizedStringResource("ultra.offer.confirming",
        defaultValue: "Your purchase is being confirmed. This can take a minute.",
        comment: "Shown on the Ultra offer sheet after a purchase, while the YourPods server has not yet confirmed it. Two short sentences. Never say the listener was or was not charged.")
    static let waitingForApproval = LocalizedStringResource("ultra.offer.waitingForApproval",
        defaultValue: "Waiting for approval",
        comment: "Shown on the Ultra offer sheet when the purchase needs approval from a family organizer (Ask to Buy). A status, no full stop.")
    /// In place of `confirming` when the confirmation is overdue (`UltraOfferModel.confirmingIsOverdue`): the server has not confirmed the
    /// purchase and may not, so the listener is told what to do. No address and no link: the words only.
    static let confirmingOverdue = LocalizedStringResource("ultra.offer.confirmingOverdue",
        defaultValue: "This is taking longer than expected. If Ultra doesn't appear, contact support.",
        comment: "Shown on the Ultra offer sheet in place of 'Your purchase is being confirmed', when the YourPods server has still not confirmed the purchase after the app's checks. Two short sentences. Use the app's existing words for 'contact support' (as in 'Contact support for help.'). Never say the listener was or was not charged. 'Ultra' is a product name and is not translated.")
    /// Under `confirmingOverdue` on a development or TestFlight build only: a test purchase unlocks Ultra only for an account the server
    /// has enabled for testing.
    static let confirmingSandbox = LocalizedStringResource("ultra.offer.confirmingSandbox",
        defaultValue: "Test purchases unlock Ultra only on accounts enabled for testing.",
        comment: "Shown under 'This is taking longer than expected…' on the Ultra offer sheet, only in test builds (TestFlight): a test purchase unlocks Ultra only for a YourPods account the server has enabled for testing. One sentence. 'Ultra' is a product name and is not translated.")

    // MARK: - Messages under the buttons

    static let otherAccount = LocalizedStringResource("ultra.offer.otherAccount",
        defaultValue: "This purchase belongs to another YourPods account. Sign in to that account to use it.",
        comment: "Shown under the buttons of the Ultra offer sheet when the App Store purchase belongs to a different YourPods account than the one signed in. Two sentences. 'YourPods' is a product name and is not translated.")
    static let purchaseFailed = LocalizedStringResource("ultra.offer.purchaseFailed",
        defaultValue: "Something went wrong with the purchase. If you were charged, Ultra will appear shortly. Otherwise, try again.",
        comment: "Shown under the buttons of the Ultra offer sheet when a purchase did not complete cleanly. Three short sentences. Do not promise the listener was not charged: if they were, Ultra appears shortly. 'Ultra' is a product name and is not translated.")
    static let nothingToRestore = LocalizedStringResource("ultra.offer.nothingToRestore",
        defaultValue: "No Ultra purchase was found for this account.",
        comment: "Shown under the buttons of the Ultra offer sheet after Restore Purchases when no Ultra purchase was found for the signed-in YourPods account. 'Ultra' is a product name and is not translated.")

    static let restoreFailed = LocalizedStringResource("ultra.offer.restoreFailed",
        defaultValue: "Couldn't check your purchases. Try again.",
        comment: "Shown under the buttons of the Ultra offer sheet after Restore Purchases when the app could not find out whether the signed-in YourPods account has an Ultra purchase (no connection, or the store did not answer). Two short sentences. Do not say that nothing was found.")

    /// The message to show under the buttons.
    static func message(_ message: UltraOfferModel.Message) -> LocalizedStringResource {
        switch message {
        case .otherAccount: otherAccount
        case .purchaseFailed: purchaseFailed
        case .nothingToRestore: nothingToRestore
        case .restoreFailed: restoreFailed
        }
    }

    // MARK: - Ultra is on

    /// Announced to VoiceOver when the server confirms a purchase while the sheet is open, just before the sheet closes itself.
    static let confirmed = LocalizedStringResource("ultra.offer.confirmed", defaultValue: "YourPods Ultra is on.",
        comment: "Spoken by VoiceOver when the YourPods server has confirmed the listener's Ultra purchase, just before the Ultra offer sheet closes. One short sentence. 'YourPods Ultra' is a product name and is never translated.")

    // MARK: - Pro billed on the web

    static let webBilled = LocalizedStringResource("ultra.offer.webBilled", defaultValue: "Your Pro is billed on the web.",
        comment: "Shown on the Ultra offer sheet for a YourPods Pro account that is billed on the YourPods website, not by the App Store. A plain statement. 'Pro' is a product name and is not translated.")
    static let webBilledAdd = LocalizedStringResource("ultra.offer.webBilled.add", defaultValue: "Add Ultra in your YourPods account.",
        comment: "Second line for a web-billed Pro account (shown only where the app may name the website): the next step, done on the website. 'Ultra' and 'YourPods' are product names and are not translated. It sits above the link.")
    static let webBilledLink = LocalizedStringResource("ultra.offer.webBilled.link", defaultValue: "Open your YourPods account",
        comment: "Link under the web-billed line that opens the YourPods account page in the browser, where Ultra can be added. A link label, no full stop. 'YourPods' is a product name and is not translated.")

    // MARK: - The Settings row

    static let rowTitle = LocalizedStringResource("ultra.offer.row.title", defaultValue: "YourPods Ultra",
        comment: "Title of the Settings row that opens the Ultra offer sheet, beside the YourPods Pro row. 'YourPods Ultra' is a product name and is never translated.")
    static let rowSubtitle = LocalizedStringResource("ultra.offer.row.subtitle",
        defaultValue: "Summaries, chapters and key moments for your episodes",
        comment: "Line under 'YourPods Ultra' in the Settings row that opens the Ultra offer sheet: what Ultra makes for the listener's episodes. A phrase, no full stop. Use the app's words for 'summary', 'chapters' and 'episode'. Do not promise that every episode gets them.")

    // MARK: - Hiding the row

    static let doNotShowAgain = LocalizedStringResource("ultra.offer.doNotShowAgain", defaultValue: "Don't show again",
        comment: "Button at the bottom of the Ultra offer sheet that hides the Ultra row in Settings. Use the same words as the Pro sheet's \"Don't show this again\" button.")
    static let hideRowHint = LocalizedStringResource("ultra.offer.doNotShowAgain.hint",
        defaultValue: "Hides the YourPods Ultra row in Settings on this device.",
        comment: "VoiceOver hint on the 'Don't show again' button of the Ultra offer sheet: what the button does. The row is hidden on this device only. 'YourPods Ultra' is a product name and is never translated. Follow the Pro sheet's hint, 'Hides the YourPods Pro upgrade row in Settings'.")
}
