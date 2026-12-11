import Foundation

/// The words of the Ultra page and of the Settings pane that points to it, through the string catalog. Every new string
/// of the page lives here. The English is the web's (`page.creditsHeading`,
/// `page.refill`, `settings.open`). What an account may use is its "allowance", which "renews"; nothing here says "credits".
enum UltraPageCopy {

    /// The product's name, the same in every language. Titles the Settings pane and the page.
    static var name: String {
        String(localized: "ultra.name", defaultValue: "YourPods Ultra",
               comment: "The product's name. Never translated: it is the same in every language. Titles the Ultra pane of Settings and the Ultra page.")
    }

    /// The heading above the allowance meter in Settings and on the page, the heading of Home's allowance section and that section's row
    /// in the Home layout editor.
    static var allowanceHeading: String {
        String(localized: "ultra.page.creditsHeading", defaultValue: "Ultra allowance",
               comment: "Heading of the Ultra allowance in Settings, on the Ultra page and in the Home section of that name, and that section's name in the Home layout editor: what the listener's Ultra account may process each period. Ultra stays untranslated. Never call it credits.")
    }

    /// The note under the allowance meter on the Ultra page. It gives no figure.
    static var note: String {
        String(localized: "ultra.page.note",
               defaultValue: "A longer episode uses more, and one that has already been processed uses less. Unused allowance doesn't carry over.",
               comment: "Note under the allowance meter on the Ultra page. It gives no figure. Use the language's one word for the allowance. Never call it credits.")
    }

    /// The Mac Controls menu item that ends a moment that owns the player; also the title while no run does (the item is then dimmed).
    static var stopMoment: String {
        String(localized: "ultra.menu.stopMoment", defaultValue: "Stop Moment",
               comment: "Item in the Mac Controls menu that ends the Ultra moment now playing and returns to the episode. An imperative verb and the noun 'moment', matching the Moment label of the player banner. Shown only for an Ultra account. Dimmed when no moment is playing.")
    }

    /// The Mac Controls menu item that ends a topic that owns the player.
    static var stopTopic: String {
        String(localized: "ultra.menu.stopTopic", defaultValue: "Stop Topic",
               comment: "Item in the Mac Controls menu that ends the Ultra topic now playing and returns to the episode. An imperative verb and the noun 'topic', matching the Topic label of the player banner. Shown only for an Ultra account.")
    }

    /// The Settings button that opens the Ultra page.
    static var openUltra: String {
        String(localized: "ultra.settings.open", defaultValue: "Open Ultra",
               comment: "Button in Settings (Ultra section) that opens the Ultra page. A button label: an action, no full stop. Ultra stays untranslated.")
    }

    /// "Renews on Nov 1, 2026": the allowance's renewal, with the month named (`UltraDate.named`; an all-numeric date was read as a date gone
    /// by). `locale` and `timeZone` are for tests; the app uses the user's.
    static func refill(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let named = UltraDate.named(date, locale: locale, timeZone: timeZone)
        return String(localized: "ultra.page.refill", defaultValue: "Renews on \(named)", locale: locale,
                      comment: "Line under the allowance: when it renews. Argument 1 is the date, written with the month's name, e.g. 'Nov 1, 2026'. Short: it sits on one line beside the amount left. Never say it expires.")
    }

    // MARK: Automatic processing (the follow switch)
    //
    // The English is the web's (`auto`). What an account may use is its "allowance"; nothing here says
    // "credits".

    /// The switch's label: what turning it on does.
    static var autoLabel: String {
        String(localized: "ultra.auto.label", defaultValue: "Process new episodes automatically",
               comment: "Label of the switch in a podcast's settings (Ultra accounts only) that makes Ultra process each new episode of the podcast on its own. Also named in the Ultra page's first-use hint.")
    }

    /// The plain sentence under the switch: every episode uses part of the allowance, by its length. Nothing estimates episodes left.
    static var costUnknown: String {
        String(localized: "ultra.auto.costUnknown", defaultValue: "Each episode uses part of your allowance. How much depends on its length.",
               comment: "Under the automatic-processing switch: every episode uses part of the Ultra allowance, by its length. Use the language's one word for the allowance. Never call the allowance credits.")
    }

    /// What the setting does, under the cost line.
    static var standing: String {
        String(localized: "ultra.auto.standing", defaultValue: "Starts with the next new episode. Each one uses part of your allowance. It pauses when your allowance runs out; episodes released while it is paused are not processed automatically, but you can unlock them by hand. If you turn it off, an episode already being prepared still finishes and uses your allowance.",
               comment: "Explanation under the automatic-processing switch: it starts with the next new episode, every episode uses part of the Ultra allowance, it pauses when the allowance runs out (episodes released meanwhile can still be unlocked by hand), and turning it off does not stop an episode already being prepared. Use the language's one word for the allowance. Never call the allowance credits.")
    }

    /// Why the switch cannot be turned on: the podcast is not in the library.
    static var notInLibrary: String {
        String(localized: "ultra.auto.notInLibrary", defaultValue: "Add this podcast to your library to process new episodes automatically.",
               comment: "Under the automatic-processing switch when the podcast is not in the listener's library, so the switch cannot be turned on. The app generates this line itself (the server never answers with it).")
    }

    /// Why the switch cannot be turned on: Ultra cannot process this podcast, for a reason this version does not know.
    static var cannotProcess: String {
        String(localized: "ultra.auto.cannotProcess", defaultValue: "Ultra can't process this podcast.",
               comment: "Under the automatic-processing switch when Ultra cannot process this podcast at all and gives no reason this version knows. Ultra stays untranslated.")
    }

    /// The server's refusal when 100 podcasts are already automatic.
    static var followLimit: String {
        String(localized: "ultra.auto.limit", defaultValue: "You can set up to 100 podcasts to automatic.",
               comment: "Under the automatic-processing switch after the server refuses because the listener already has 100 podcasts set to automatic. 'Automatic' is the state of the switch.")
    }

    /// "Paused: not enough allowance left. Renews on Nov 1, 2026.": the server has paused this podcast's automatic processing. The date names
    /// its month (`UltraDate.named`). `locale` and `timeZone` are for tests; the app uses the user's.
    static func paused(renewsOn date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let named = UltraDate.named(date, locale: locale, timeZone: timeZone)
        return String(localized: "ultra.auto.paused", defaultValue: "Paused: not enough allowance left. Renews on \(named).", locale: locale,
                      comment: "Under the automatic-processing switch when the server has paused it because the Ultra allowance ran out. Argument 1 is the date the allowance renews, written with the month's name, e.g. 'Nov 1, 2026'. Use the language's one word for the allowance. Never call the allowance credits.")
    }

    /// The line under the switch for the last refusal, from the server's `reason` word (stored per feed by the store); nil when there was
    /// none. The follow route's own word is `follow_limit`; any reason the unlock card knows reads as the card's sentence
    /// (`UltraReasonCopy.knownSentence`); a transport failure and any word this build has never seen read as "That didn't work".
    /// `not_in_library` is a mapping row, not a server answer (the server never returns it; the web's client generates it): it reads as the
    /// not-in-library sentence, as the web's does.
    /// Never the card's generic "Something went wrong while processing this episode": no episode was involved.
    static func followRefusal(_ reason: String?) -> String? {
        guard let reason else { return nil }
        switch reason {
        case "follow_limit": return followLimit
        case "not_in_library": return notInLibrary
        default: return UltraReasonCopy.knownSentence(for: reason).map { String(localized: $0) } ?? UltraResultsCopy.tryAgainFailed
        }
    }

    /// What VoiceOver speaks as the switch's value: "Updating" while the server is being asked, "Not available" while it ignores a tap,
    /// otherwise On or Off through the app's own helper. Every branch is a localized word, so English VoiceOver never speaks a key.
    static func followValue(busy: Bool, inert: Bool, isOn: Bool) -> String {
        if busy {
            return String(localized: "ultra.auto.a11y.busy", defaultValue: "Updating",
                          comment: "Spoken by VoiceOver as the value of the automatic-processing switch while the app waits for the server's answer. Not drawn. A short status word, no full stop.")
        }
        if inert {
            return String(localized: "ultra.auto.a11y.unavailable", defaultValue: "Not available",
                          comment: "Spoken by VoiceOver as the value of the automatic-processing switch when it cannot be changed right now (offline, busy, the podcast not in the library, or Ultra cannot process it). Not drawn. A short status word, no full stop.")
        }
        return SettingStateAccessibility.value(isOn: isOn)
    }

    // MARK: The auto chip on a podcast's page

    /// The chip's words for the state of automatic processing: "Ultra: auto", "Ultra: off" or "Ultra: paused". "Ultra" stays untranslated.
    static func chipLabel(_ state: UltraAutoState) -> String {
        switch state {
        case .on:
            return String(localized: "ultra.auto.chipOn", defaultValue: "Ultra: auto",
                          comment: "Chip on a library podcast's page: Ultra processes this podcast's new episodes on its own. Starts with 'Ultra', which stays untranslated, then the state word. Short: it is a small capsule.")
        case .off:
            return String(localized: "ultra.auto.chipOff", defaultValue: "Ultra: off",
                          comment: "Chip on a library podcast's page: Ultra does not process this podcast's new episodes automatically. Starts with 'Ultra', which stays untranslated, then the state word. Short: it is a small capsule.")
        case .paused:
            return String(localized: "ultra.auto.chipPaused", defaultValue: "Ultra: paused",
                          comment: "Chip on a library podcast's page: automatic processing is paused because the Ultra allowance ran out. Starts with 'Ultra', which stays untranslated, then the state word. Short: it is a small capsule.")
        }
    }

    /// What VoiceOver and the Mac tooltip say about the chip: what it shows, and that it opens the podcast's settings.
    static var chipHint: String {
        String(localized: "ultra.auto.chipHint", defaultValue: "Automatic processing. Opens this podcast's settings.",
               comment: "VoiceOver hint and Mac tooltip of the Ultra chip on a library podcast's page: it names automatic processing and says a press opens this podcast's settings. Ultra stays untranslated.")
    }
    // MARK: The Ultra page
    //
    // The English is the web's (`page` and `beta`), except `firstUnlock`, which
    // no longer asks the listener to hold a button. The keys keep the word the preview was first called by ("beta"); the words say
    // "Public Preview".

    /// The capsule beside the page's title.
    static var betaMark: String {
        String(localized: "ultra.beta.mark", defaultValue: "Public Preview",
               comment: "Small capsule beside the Ultra page's title: Ultra is in public preview. Two words. Never call it 'beta'. Ultra stays untranslated.")
    }

    static var firstTitle: String {
        String(localized: "ultra.page.firstTitle", defaultValue: "Nothing unlocked yet",
               comment: "Heading on the Ultra page before anything has been unlocked or set to automatic.")
    }

    static var firstUnlock: String {
        #if os(macOS)
        String(localized: "ultra.page.firstUnlock.mac", defaultValue: "Open any episode and click Unlock to get its transcript, chapters, summary and best moments.",
               comment: "First-use hint on the Ultra page, as the Mac shows it. It names the Unlock button on an episode's card, so it must contain that button's word exactly as 'ultra.card.unlock' writes it in your language, capitalised the same way. Do not translate it as a different verb. Use the verb for pressing a button with a mouse or trackpad.")
        #else
        String(localized: "ultra.page.firstUnlock", defaultValue: "Open any episode and tap Unlock to get its transcript, chapters, summary and best moments.",
               comment: "First-use hint on the Ultra page. It names the Unlock button on an episode's card, so it must contain that button's word exactly as 'ultra.card.unlock' writes it in your language, capitalised the same way. Do not translate it as a different verb.")
        #endif
    }

    static var firstAuto: String {
        String(localized: "ultra.page.firstAuto", defaultValue: "To process a podcast's new episodes automatically, open the podcast, then its settings, and turn on \u{201C}Process new episodes automatically\u{201D}.",
               comment: "First-use hint on the Ultra page. The quoted words are the label of the switch in a podcast's settings, so they must be exactly 'ultra.auto.label' in your language.")
    }

    static var workingHeading: String {
        String(localized: "ultra.page.workingHeading", defaultValue: "Working now",
               comment: "Heading on the Ultra page above the episodes Ultra is processing right now.")
    }

    static var autoHeading: String {
        String(localized: "ultra.page.autoHeading", defaultValue: "Automatic",
               comment: "Heading on the Ultra page above the podcasts set to be processed automatically.")
    }

    /// "This period: 3 processed": how many of a podcast's episodes automatic processing finished in the allowance's current period.
    static func autoUsed(count: Int) -> String {
        String(localized: "ultra.page.autoUsed", defaultValue: "This period: \(count) processed",
               comment: "Under a podcast on the Ultra page: how many of its episodes Ultra has processed automatically in the current period. Argument 1 is a whole number. It follows a fixed label, so it needs no plural forms.")
    }

    static var recentHeading: String {
        String(localized: "ultra.page.recentHeading", defaultValue: "Recently unlocked",
               comment: "Heading on the Ultra page above the episodes Ultra processed or failed to process lately.")
    }

    private static var charged: String {
        String(localized: "ultra.page.charged", defaultValue: "Processed",
               comment: "Under a finished episode on the Ultra page: Ultra processed it and it used part of the allowance. One word.")
    }

    private static var cacheHit: String {
        String(localized: "ultra.page.cacheHit", defaultValue: "Already processed",
               comment: "Under a finished episode on the Ultra page: someone had already processed it, so it was ready at once and used less of the allowance.")
    }

    private static var notCharged: String {
        String(localized: "ultra.page.notCharged", defaultValue: "Not charged",
               comment: "Follows the reason an episode failed on the Ultra page, after a space: the allowance was not used. Short; it ends a sentence, so keep the full stop style of the reasons.")
    }

    private static var untitled: String {
        String(localized: "ultra.page.untitled", defaultValue: "Untitled episode",
               comment: "Name shown on the Ultra page for an episode whose title is missing.")
    }

    /// The request's episode title, or "Untitled episode" when it has none (a blank title is none).
    static func rowTitle(_ request: UltraRequest) -> String {
        guard let title = request.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return untitled }
        return title
    }

    /// The line under a working request: the library's title for the podcast when it is listed, then the stage word, then (once the
    /// request has run past fifteen minutes) the unlock card's "taking longer than usual" sentence, joined by " · ".
    static func workingLine(podcast: String?, request: UltraRequest) -> String {
        let stage = String(localized: UltraReasonCopy.stageWord(for: request.stage ?? ""))
        return line(podcast: podcast, [stage] + (request.delayed == true ? [UltraCardCopy.slow] : []))
    }

    /// The line under a settled request: for a ready one, whether it was already processed; for a failed one, why, a space, and that the
    /// allowance was not used. The reason's sentence is the unlock card's, and any word this build does not know reads as its generic one.
    static func recentLine(podcast: String?, request: UltraRequest) -> String {
        let meta: String
        if request.state == .ready {
            meta = request.cacheHit == true ? cacheHit : charged
        } else {
            meta = "\(String(localized: UltraReasonCopy.sentence(for: request.reason))) \(notCharged)"
        }
        return line(podcast: podcast, [meta])
    }

    /// A podcast whose stored title is blank is listed but not named, so the line never opens with a separator.
    private static func line(podcast: String?, _ parts: [String]) -> String {
        let named = podcast.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        return ((named.map { [$0] } ?? []) + parts).joined(separator: " \u{00B7} ")
    }

    // MARK: A request row's actions

    /// Said under a row whose episode could not be opened: its podcast left the library, the episode is not on this device, or the lookup
    /// found another podcast's copy.
    static var cannotOpen: String {
        String(localized: "ultra.page.cannotOpen", defaultValue: "Couldn't open that episode. Try again from its podcast.",
               comment: "Said under a row on the Ultra page when its episode could not be opened: the episode is not on this device. Say 'Try again from its podcast': the listener can find the episode on the podcast's own page.")
    }

    /// Said under a row whose episode could not be added to Up Next.
    static var addFailed: String {
        String(localized: "ultra.page.addFailed", defaultValue: "Couldn't add that episode to Up Next.",
               comment: "Said under a row on the Ultra page when its episode could not be added to Up Next. Use the app's own name for the Up Next queue, as in the queue's tab.")
    }

    // MARK: The public preview's limits (the web's `beta`)

    static var betaHeading: String {
        String(localized: "ultra.beta.heading", defaultValue: "During the public preview",
               comment: "Heading on the Ultra page above what the public preview cannot do. Say 'public preview', never 'beta'.")
    }

    static var betaProcessedHeading: String {
        String(localized: "ultra.beta.processedHeading", defaultValue: "Once processed",
               comment: "Heading on the Ultra page above what to know about an episode once Ultra has processed it.")
    }

    static var betaPublicOnly: String {
        String(localized: "ultra.beta.publicOnly", defaultValue: "Ultra works with public podcasts. Private and paid podcasts are not supported.",
               comment: "Bullet under 'During the public preview' on the Ultra page.")
    }

    static var betaEnglish: String {
        String(localized: "ultra.beta.english", defaultValue: "Ultra works with podcasts in English for now. More languages are coming soon.",
               comment: "Bullet under 'During the public preview' on the Ultra page.")
    }

    static var betaNeedsId: String {
        String(localized: "ultra.beta.needsId", defaultValue: "An episode can't be processed if its podcast doesn't publish the details Ultra needs to identify it.",
               comment: "Bullet under 'During the public preview' on the Ultra page.")
    }

    static var betaInFeed: String {
        String(localized: "ultra.beta.inFeed", defaultValue: "An episode its podcast no longer lists, or one with no audio, can't be processed.",
               comment: "Bullet under 'During the public preview' on the Ultra page.")
    }

    static var betaOptOut: String {
        String(localized: "ultra.beta.optOut", defaultValue: "A publisher can ask us not to process a podcast.",
               comment: "Bullet under 'During the public preview' on the Ultra page. Two bullets follow it, indented, that say how a publisher can do this.")
    }

    static var betaRobots: String {
        String(localized: "ultra.beta.robots", defaultValue: "Episodes on sites that don't allow automated downloads can't be processed.",
               comment: "Indented bullet under 'A publisher can ask us not to process a podcast.' on the Ultra page.")
    }

    static var betaHostRefused: String {
        String(localized: "ultra.beta.hostRefused", defaultValue: "Some podcast servers refuse our downloads. We respect feed owners' restrictions.",
               comment: "Indented bullet under 'A publisher can ask us not to process a podcast.' on the Ultra page.")
    }

    static var betaTooLong: String {
        String(localized: "ultra.beta.tooLong", defaultValue: "Very long episodes may have issues.",
               comment: "Bullet under 'During the public preview' on the Ultra page.")
    }

    static var betaNotGuaranteed: String {
        String(localized: "ultra.beta.notGuaranteed", defaultValue: "Processing usually takes minutes, but it isn't guaranteed during the public preview.",
               comment: "Bullet under 'During the public preview' on the Ultra page.")
    }

    static var betaNextEpisode: String {
        String(localized: "ultra.beta.nextEpisode", defaultValue: "Automatic processing starts with the next new episode.",
               comment: "Bullet under 'During the public preview' on the Ultra page: what automatic processing starts with.")
    }

    static var betaDynamicAds: String {
        String(localized: "ultra.beta.dynamicAds", defaultValue: "Dynamically inserted ads make timestamps less accurate. We don't serve the episode: the one you play is fetched by your device.",
               comment: "Indented bullet under the sentence about times on the Ultra page. It is about timestamps, not about blocking or removing ads: never say ads are blocked or removed.")
    }

    static var betaSources: String {
        String(localized: "ultra.beta.sources", defaultValue: "You can change transcript and chapter sources for one podcast in its settings, or for all podcasts in Settings.",
               comment: "Bullet under 'Once processed' on the Ultra page.")
    }

    static var betaOffline: String {
        String(localized: "ultra.beta.offline", defaultValue: "Ultra needs a connection. It isn't available offline.",
               comment: "Bullet under 'Once processed' on the Ultra page.")
    }

    // MARK: Notices and the New mark
    //
    // The English is the web's (`notice` and `page.newMark`). The banner is
    // `UltraNoticeBanner`; the sentences are here so a test can read them without a view. What an account may use is its "allowance",
    // which "renews"; nothing here says "credits".

    /// The sentence a notice says: the banner draws it and VoiceOver reads it as one element. `locale` and `timeZone` are for tests; the
    /// app uses the user's.
    static func noticeText(_ notice: UltraNotice, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        switch notice {
        case .ready(let request, _):
            let title = rowTitle(request)
            return String(localized: "ultra.notice.ready", defaultValue: "Ready: \(title)", locale: locale,
                          comment: "Banner when an episode the listener unlocked with Ultra is ready. Argument 1 is the episode's title. Short: it sits on one line beside an Open button. Ultra stays untranslated.")
        case .readyMany(let count, _):
            return String(localized: "ultra.notice.readyMany", defaultValue: "\(count) episodes are ready", locale: locale,
                          comment: "Banner when several episodes Ultra processed are ready at once. Argument 1 (plural case 'other') is a whole number. Short: it sits on one line beside an Open button. Ultra stays untranslated.")
        case .failed(let request, _):
            let title = rowTitle(request)
            let reason = String(localized: UltraReasonCopy.sentence(for: request.reason))
            return String(localized: "ultra.notice.failed", defaultValue: "Couldn't process \u{201C}\(title)\u{201D}. \(reason) You were not charged.", locale: locale,
                          comment: "Banner when an episode could not be processed with Ultra: one the listener unlocked by hand, or a new episode of a podcast Ultra processes automatically. Argument 1 is the episode's title, in quotation marks. Argument 2 is the reason, one sentence that ends with a full stop and is the same one the unlock card shows. It ends by saying the allowance was not used. Use the language's own quotation marks around argument 1. Ultra stays untranslated.")
        case .paused(let refillAt, _):
            guard let refillAt else {
                return String(localized: "ultra.notice.pausedNoDate", defaultValue: "Automatic processing is paused: not enough allowance left.", locale: locale,
                              comment: "Banner when Ultra pauses automatic processing because the Ultra allowance ran out, for an allowance whose renewal date is not known. Use the language's one word for the allowance. Never call the allowance credits.")
            }
            let named = UltraDate.named(refillAt, locale: locale, timeZone: timeZone)
            return String(localized: "ultra.notice.paused", defaultValue: "Automatic processing is paused: not enough allowance left. Renews on \(named).", locale: locale,
                          comment: "Banner when Ultra pauses automatic processing because the Ultra allowance ran out. Argument 1 is the date the allowance renews, written with the month's name, e.g. 'Nov 1, 2026'. Use the language's one word for the allowance. Never call the allowance credits.")
        }
    }

    /// The banner's button that opens the Ultra page (at the episode, for a notice about one ready or failed result).
    static var noticeOpen: String {
        String(localized: "ultra.notice.open", defaultValue: "Open",
               comment: "Button on the Ultra banner: opens the Ultra page, at the episode the banner names (one that is ready, or one that could not be processed and can be tried again). A button label: an action, no full stop. Ultra stays untranslated.")
    }

    /// The word beside a request row whose episode is already in Up Next (drawn, and read with the row).
    static var inUpNext: String {
        String(localized: "ultra.page.inUpNext", defaultValue: "In Up Next",
               comment: "Label beside a request row on the Ultra page once its episode is in the Up Next queue. Drawn, and read by VoiceOver as part of the row. 'Up Next' is the queue's screen name. Short: it sits at the row's trailing edge.")
    }

    /// VoiceOver's hint on the banner's Open button: where it goes.
    static var noticeOpenHint: String {
        String(localized: "ultra.notice.openHint", defaultValue: "Opens the Ultra page.",
               comment: "VoiceOver hint of the Open button on the Ultra banner: it opens the Ultra page (at the episode, for one result). Short; not drawn. Ultra stays untranslated.")
    }

    /// The word beside a result the listener has not opened yet (a page row, the Settings row, the tab bar's badge). A word, never a dot.
    static var newMark: String {
        String(localized: "ultra.page.newMark", defaultValue: "New",
               comment: "Small word beside an Ultra result the listener has not opened yet: on the Ultra page's rows, beside Open Ultra in Settings, and as the badge on the Ultra tab. One word, no full stop.")
    }
}
