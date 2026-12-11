import Foundation

/// The words of choosing Pro or Ultra: the plan screen, its Settings row, and the Ultra offer on the YourPods
/// card. Words that already exist stay where they are (`UltraOfferCopy`, `SyncChoiceCopy`, `ProSheetCopy`); only the new ones live here.
enum PlanChoiceCopy {

    // MARK: - The plan screen and its Settings row

    /// The plan screen's title.
    static let title = LocalizedStringResource("plans.title", defaultValue: "Upgrade YourPods",
        comment: "Title of the plan screen that offers YourPods Pro and YourPods Ultra, opened from Settings. A screen title: use the verb the app uses for moving to a better plan ('Upgrade to Pro anytime'). 'YourPods' is a product name and is not translated.")
    /// The Settings row that opens the plan screen.
    static let rowTitle = LocalizedStringResource("plans.row.title", defaultValue: "YourPods Pro & Ultra",
        comment: "Title of the Settings row that opens the plan screen, which offers YourPods Pro and YourPods Ultra. 'YourPods', 'Pro' and 'Ultra' are product names and are never translated; keep the ampersand.")
    /// The Settings row's VoiceOver hint.
    static let rowHint = LocalizedStringResource("plans.row.hint", defaultValue: "Shows the YourPods Pro and Ultra plans and their prices.",
        comment: "VoiceOver hint on the Settings row 'YourPods Pro & Ultra': what opening it does. It is heard after the row's title, so it is one complete sentence starting with a verb in the third person. 'YourPods', 'Pro' and 'Ultra' are product names and are not translated.")
    /// The VoiceOver hint for hiding the Settings row when it offers both plans.
    static let doNotShowHint = LocalizedStringResource("plans.doNotShow.hint", defaultValue: "Hides the YourPods Pro and Ultra row in Settings",
        comment: "VoiceOver hint on the 'Don't show this again' button of the plan screen, which offers YourPods Pro and YourPods Ultra: pressing it hides the Settings row 'YourPods Pro & Ultra'. Same form as the existing hint 'Hides the YourPods Pro upgrade row in Settings': a verb in the third person, no full stop. 'Settings' is the app's Settings screen; use the word the existing hint uses (de Einstellungen, es Ajustes, fr Réglages, it Impostazioni, nl Instellingen). 'YourPods', 'Pro' and 'Ultra' are product names and are not translated.")

    // MARK: - The Ultra offer

    /// The Get Ultra button, on the YourPods card and the plan screen.
    static let getUltra = LocalizedStringResource("plans.ultra.get", defaultValue: "Get Ultra",
        comment: "Button on the YourPods card (account setup) and on the plan screen that starts buying the Ultra subscription. This is BUYING A SUBSCRIPTION, not fetching data and not subscribing to a podcast. 'Ultra' is a product name and is not translated.")
    /// The Get Ultra button's VoiceOver hint while there is no YourPods account yet.
    static let getUltraNeedsAccountHint = LocalizedStringResource("plans.ultra.get.hint",
        defaultValue: "Creates or signs in to your YourPods account, then buys Ultra.",
        comment: "VoiceOver hint on the 'Get Ultra' button when the listener has no YourPods account yet: the button first creates an account or signs in, then buys the subscription. One complete sentence starting with a verb in the third person. 'YourPods' and 'Ultra' are product names and are not translated.")
    /// The disclosure above every Ultra buy button (`UltraAIDisclosure`; App Store guideline 5.1.2(i)).
    static let aiDisclosure = LocalizedStringResource("plans.ultra.aiDisclosure",
        defaultValue: "Ultra is an AI feature. Buying and using it sends the podcasts in your library and the episodes you choose, linked to your account, to YourPods' servers, where AI makes the results. No outside AI company is involved.",
        comment: "Footnote on every card where Ultra is bought (the YourPods card, the plan screen, the Ultra offer), just above the buy button. A disclosure required before purchase: Ultra as a whole is an AI feature, and buying and using it sends the podcasts in the library and the chosen episodes, linked to the account, to YourPods' own servers, where AI makes the results. Full sentences. Never name an outside AI company as involved, and promise nothing about training or how long anything is kept. 'Ultra' and 'YourPods' are product names and are not translated.")
    /// The link under the Ultra offer (`UltraLearnMoreLink`).
    static let learnMore = LocalizedStringResource("plans.ultra.learnMore", defaultValue: "Learn more about Ultra",
        comment: "Link under the Ultra offer on the YourPods card and the plan screen that opens a page about Ultra in the browser. A link label, no full stop. 'Ultra' is a product name and is not translated.")
    /// In place of Get Ultra when the account cannot buy Ultra in the app yet (`SetupUltraNotice.notYet`). Never suggests another place to buy.
    static let notYet = LocalizedStringResource("plans.ultra.notYet", defaultValue: "YourPods Ultra isn't available in the app yet.",
        comment: "Shown on the YourPods card and the plan screen in place of the Get Ultra button when Ultra cannot be bought in the app for this account yet. A plain statement. Never suggest buying it elsewhere. 'YourPods Ultra' is a product name and is not translated.")
    /// In place of Get Ultra in a test build that cannot sell it (`SetupUltraNotice.notSoldInThisBuild`). Mirrors `ProSheetCopy.notSoldInThisBuild`.
    static let ultraNotSoldInThisBuild = LocalizedStringResource("plans.ultra.notSoldInThisBuild",
        defaultValue: "Ultra can't be bought in this build.",
        comment: "Shown on the YourPods card and the plan screen in place of the Get Ultra button, in test builds where Ultra cannot be bought. 'Ultra' is a product name and is not translated. 'Build' means this version of the app; use the term the app's About screen uses (de Build, es compilación, fr build, it build, nl build). Same wording as 'Pro can't be bought in this build.'")
    /// The one line on the Ultra card saying what Ultra adds.
    static let ultraCardLine = LocalizedStringResource("plans.ultra.cardLine",
        defaultValue: "Everything in Pro, plus Ultra's summaries, topics and moments",
        comment: "One line on the Ultra card (YourPods card and plan screen) saying what Ultra adds: everything in Pro, plus Ultra's summaries, topics and moments. Use the app's own words for summaries, topics (de Themen, es temas, fr sujets, it argomenti, nl onderwerpen) and moments, as the Ultra offer sheet does. Do not promise a result for every episode. 'Pro' and 'Ultra' are product names and are not translated.")

    // MARK: - Restore

    /// Shown after Restore Purchases for a listener with no YourPods account; the Pro-only `ProSheetCopy.restoreBySigningIn` stays for Pro-only screens.
    static let restoreBySigningIn = LocalizedStringResource("plans.restoreBySigningIn",
        defaultValue: "A Pro or Ultra subscription is restored by signing in to your YourPods account.",
        comment: "Shown after Restore Purchases for a listener with no YourPods account: the Sync Unlock was restored if owned; a Pro or Ultra subscription belongs to an account, so it comes back by signing in. 'YourPods', 'Pro' and 'Ultra' are product names and are not translated.")

    // MARK: - The line in place of the button

    /// The line drawn in place of Get Ultra: the setup flow's `SetupUltraNotice` as words. Ask to Buy reuses the Ultra
    /// offer sheet's own "Waiting for approval".
    static func notice(_ notice: SetupUltraNotice) -> LocalizedStringResource {
        switch notice {
        case .notYet: notYet
        case .notSoldInThisBuild: ultraNotSoldInThisBuild
        case .waitingForApproval: UltraOfferCopy.waitingForApproval
        }
    }
}
