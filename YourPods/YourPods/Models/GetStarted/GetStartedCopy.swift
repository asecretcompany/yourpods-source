import Foundation

/// Every word of the "Get started" card (spec: Getting-Started Checklist). Views read these and hold no strings of their own.
/// Stable keys with English defaults. Device variants go through `SyncChoiceDevice`, so the Mac reads "this Mac" and never
/// "this iPhone". Product names (Ultra, Apple Watch, CarPlay, iPhone, iPad, Mac) stay untranslated.
enum GetStartedCopy {

    // MARK: - Card

    /// The card's heading on Home.
    static var cardTitle: String {
        String(localized: "getStarted.title", defaultValue: "Get started",
               comment: "Heading of the 'Get started' checklist card on Home, shown to a listener who is still setting up. A short heading, no full stop.")
    }

    /// "1 of 3": steps done out of the steps that count.
    static func progress(done: Int, total: Int) -> String {
        String(localized: "getStarted.progress", defaultValue: "\(done) of \(total)",
               comment: "Progress text on the 'Get started' card. The first number is the steps done, the second is the total, for example '1 of 3'. Keep the two numbers in this order.")
    }

    /// The same progress as VoiceOver reads it.
    static func progressValue(done: Int, total: Int) -> String {
        String(localized: "getStarted.progress.value", defaultValue: "\(done) of \(total) steps done",
               comment: "VoiceOver value of the progress on the 'Get started' card. The first number is the steps done, the second is the total, for example '1 of 3 steps done'. Keep the two numbers in this order.")
    }

    /// The button that hides the card.
    static var hide: String {
        String(localized: "getStarted.hide", defaultValue: "Hide",
               comment: "Button on the 'Get started' card that hides the card from Home. One short verb, no full stop.")
    }

    /// Where the card comes back from.
    static var reopenHint: String {
        String(localized: "getStarted.reopenHint", defaultValue: "Reopen any time in Settings",
               comment: "Reassurance on the 'Get started' card's Hide button: the card can be brought back at any time from the app's Settings. 'Settings' is the app's Settings screen: use Apple's word for it in this language. No full stop.")
    }

    /// Heading once every step that counts is done.
    static var allSet: String {
        String(localized: "getStarted.allSet", defaultValue: "You're set",
               comment: "Heading on the 'Get started' card once every step is done. Short and friendly, no full stop.")
    }

    // MARK: - VoiceOver

    /// VoiceOver label of a not-done step's circle: tapping it ticks the step by hand.
    static func markDone(_ title: String) -> String {
        String(localized: "getStarted.a11y.markDone", defaultValue: "Mark as done: \(title)",
               comment: "VoiceOver label of the empty circle beside a step on the 'Get started' card. Activating it marks the step as done by hand. The placeholder is the step's title, for example 'Play an episode'.")
    }

    /// VoiceOver label of a hand-ticked step's circle: activating it clears the tick.
    static func markNotDone(_ title: String) -> String {
        String(localized: "getStarted.a11y.markNotDone", defaultValue: "Mark as not done: \(title)",
               comment: "VoiceOver label of the ticked circle beside a step on the 'Get started' card that the listener ticked by hand. Activating it clears the tick. The placeholder is the step's title, for example 'Play an episode'.")
    }

    /// VoiceOver label of a step row that is done.
    static func rowDone(_ title: String) -> String {
        String(localized: "getStarted.a11y.rowDone", defaultValue: "\(title), done",
               comment: "VoiceOver label of a finished step on the 'Get started' card: the step's title, then that it is done. The placeholder is the step's title, for example 'Play an episode'.")
    }

    // MARK: - Step titles and bodies

    /// A step's title. The Ultra example reads "Optional: …" when it is a bonus step.
    static func title(_ id: GetStartedStepID, isOptional: Bool) -> String {
        switch id {
        case .addShows:
            return String(localized: "getStarted.step.addShows", defaultValue: "Add your shows",
                          comment: "Title of the first step on the 'Get started' card: put podcasts into the library. An invitation, no full stop. 'Shows' means podcasts.")
        case .play:
            return String(localized: "getStarted.step.play", defaultValue: "Play an episode",
                          comment: "Title of the step on the 'Get started' card that asks the listener to play any episode. An invitation, no full stop.")
        case .everywhere:
            return String(localized: "getStarted.step.everywhere", defaultValue: "Listen everywhere",
                          comment: "Title of the step on the 'Get started' card that points out the other places YourPods plays: Apple Watch, CarPlay, other devices and the Lock Screen. An invitation, no full stop.")
        case .ultraExample:
            if isOptional {
                return String(localized: "getStarted.step.ultraExample.optional", defaultValue: "Optional: see what Ultra adds",
                              comment: "Title of an optional step on the 'Get started' card, shown to a listener who has no Ultra: look at an example of what Ultra adds to an episode. 'Ultra' is a product name and stays untranslated. Keep the 'Optional' marker at the start.")
            }
            return String(localized: "getStarted.step.ultraExample", defaultValue: "See what Ultra adds",
                          comment: "Title of the step on the 'Get started' card that opens an example of what Ultra adds to an episode. 'Ultra' is a product name and stays untranslated. An invitation, no full stop.")
        case .ultraOwn:
            return String(localized: "getStarted.step.ultraOwn", defaultValue: "Turn on Ultra for a show you love",
                          comment: "Title of the step on the 'Get started' card, shown to a listener who has Ultra: switch Ultra on for one of their own podcasts. 'Ultra' is a product name and stays untranslated. An invitation, no full stop.")
        }
    }

    /// The "Add your shows" step's body.
    static var addShowsBody: String {
        String(localized: "getStarted.step.addShows.body", defaultValue: "Search for a podcast, or bring your shows from another app",
               comment: "Body under the 'Add your shows' step on the 'Get started' card: search for a podcast, or move podcasts over from a different podcast app. No full stop. 'Shows' means podcasts.")
    }

    /// The "Play an episode" step's body: what the listener's place does, by sync mode, on this device.
    static func playBody(syncMode: GetStartedSyncMode, device: SyncChoiceDevice) -> String {
        switch syncMode {
        case .vault:
            switch device {
            case .iPhone:
                return String(localized: "getStarted.step.play.vault.iPhone", defaultValue: "Everything stays on this iPhone",
                              comment: "Body under the 'Play an episode' step on an iPhone with no sync (Vault Mode): the podcasts and the listener's place stay on this phone. No full stop. 'iPhone' is a product name and stays untranslated.")
            case .iPad:
                return String(localized: "getStarted.step.play.vault.iPad", defaultValue: "Everything stays on this iPad",
                              comment: "Body under the 'Play an episode' step on an iPad with no sync (Vault Mode): the podcasts and the listener's place stay on this iPad. No full stop. 'iPad' is a product name and stays untranslated.")
            case .mac:
                return String(localized: "getStarted.step.play.vault.mac", defaultValue: "Everything stays on this Mac",
                              comment: "Body under the 'Play an episode' step on a Mac with no sync (Vault Mode): the podcasts and the listener's place stay on this Mac. No full stop. 'Mac' is a product name and stays untranslated.")
            }
        case .ownServer:
            return String(localized: "getStarted.step.play.ownServer", defaultValue: "Your place is saved to your server",
                          comment: "Body under the 'Play an episode' step for a listener who syncs with their own server (Nextcloud, gpodder.net or another gPodder server): where they stopped is saved there. No full stop. 'Your place' is the listening position.")
        case .yourPods:
            return String(localized: "getStarted.step.play.yourPods", defaultValue: "Your place follows you to your other devices",
                          comment: "Body under the 'Play an episode' step for a listener who syncs with a YourPods account: where they stopped follows them to their other devices. No full stop. 'Your place' is the listening position.")
        }
    }

    /// The "Listen everywhere" step's body: where YourPods plays besides this device. The Mac never names itself, and every
    /// Mac mention elsewhere stays behind `macIsOnTheAppStore` until the Mac build is on the listing.
    static func everywhereBody(device: SyncChoiceDevice, macIsOnTheAppStore: Bool) -> String {
        switch device {
        case .iPhone:
            if macIsOnTheAppStore {
                return String(localized: "getStarted.step.everywhere.iPhone.withMac", defaultValue: "Apple Watch, CarPlay, Mac and your Lock Screen",
                              comment: "Body under the 'Listen everywhere' step on an iPhone: the places YourPods also plays, as a short list. Apple Watch, CarPlay and Mac are product names and stay untranslated. No full stop.")
            }
            return String(localized: "getStarted.step.everywhere.iPhone", defaultValue: "Apple Watch, CarPlay and your Lock Screen",
                          comment: "Body under the 'Listen everywhere' step on an iPhone: the places YourPods also plays, as a short list. Apple Watch and CarPlay are product names and stay untranslated. No full stop.")
        case .iPad:
            if macIsOnTheAppStore {
                return String(localized: "getStarted.step.everywhere.iPad.withMac", defaultValue: "iPhone, Apple Watch, CarPlay and Mac",
                              comment: "Body under the 'Listen everywhere' step on an iPad: the other places YourPods plays, as a short list. iPhone, Apple Watch, CarPlay and Mac are product names and stay untranslated. No full stop.")
            }
            return String(localized: "getStarted.step.everywhere.iPad", defaultValue: "iPhone, Apple Watch and CarPlay",
                          comment: "Body under the 'Listen everywhere' step on an iPad: the other places YourPods plays, as a short list. iPhone, Apple Watch and CarPlay are product names and stay untranslated. No full stop.")
        case .mac:
            return String(localized: "getStarted.step.everywhere.mac", defaultValue: "iPhone, iPad, Apple Watch and CarPlay",
                          comment: "Body under the 'Listen everywhere' step on a Mac: the other places YourPods plays, as a short list. iPhone, iPad, Apple Watch and CarPlay are product names and stay untranslated. No full stop.")
        }
    }

    // MARK: - Actions

    /// A step button's title.
    static func actionTitle(_ action: GetStartedAction) -> String {
        switch action {
        case .findPodcasts:
            return String(localized: "getStarted.action.findPodcasts", defaultValue: "Find Podcasts",
                          comment: "Button on the 'Add your shows' step of the 'Get started' card that opens the podcast search. A button label: an action, no full stop.")
        case .importFromAnotherApp:
            return ImportStrings.importFromAnotherApp
        case .openLibrary:
            return String(localized: "getStarted.action.openLibrary", defaultValue: "Open Library",
                          comment: "Button on the 'Play an episode' step of the 'Get started' card that opens the Library tab. 'Library' is the tab's name: use the same word as the tab. A button label: an action, no full stop.")
        case .seeHow:
            return String(localized: "getStarted.action.seeHow", defaultValue: "See How",
                          comment: "Button on the 'Listen everywhere' step of the 'Get started' card that opens a sheet showing how YourPods plays on other devices. A button label: an action, no full stop.")
        case .seeExampleInApp, .openUltraExampleOnWeb:
            return String(localized: "getStarted.action.seeExample", defaultValue: "See the Example",
                          comment: "Button on the Ultra example step of the 'Get started' card that opens an example episode with Ultra. A button label: an action, no full stop. 'Ultra' is a product name and stays untranslated.")
        case .openUltra:
            return UltraPageCopy.openUltra
        }
    }

    /// A step button's VoiceOver name: its title, and for the web example also that it opens in the browser (the visible line that
    /// says so is then not read). A join of two localized sentences: the title is a button label with no full stop.
    static func actionAccessibilityLabel(_ action: GetStartedAction) -> String {
        switch action {
        case .openUltraExampleOnWeb:
            return actionTitle(action) + ". " + ultraExampleOpensInBrowser
        case .findPodcasts, .importFromAnotherApp, .openLibrary, .seeHow, .seeExampleInApp, .openUltra:
            return actionTitle(action)
        }
    }

    // MARK: - Ultra example, isolation note and the example note

    /// The Ultra example step's body when the example opens in the app (Pro and Ultra): what the example episode shows, naming the
    /// example podcast. The title is data from our server: it enters only as the `%@` argument of a localized sentence, trimmed.
    /// A blank title, or an audience whose example is on the web, reads `ultraExampleWebBody` (a sentence that ends "for ." is no sentence).
    static func ultraExampleBody(audience: GetStartedAudience, showTitle: String) -> String {
        let title = showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return ultraExampleWebBody }
        switch audience {
        case .pro:
            return String(localized: "getStarted.ultra.body.pro", defaultValue: "Free example: a map, key points, topics and best moments for \(title)",
                          comment: "Body under the Ultra example step on the 'Get started' card, for a listener who has Pro but not Ultra: what the free example episode shows. The placeholder (%@) is the name of the example podcast. It comes from our server and is never translated: keep it exactly once, and write the sentence so it reads correctly for any name (do not put it after a word that changes with its first letter, such as French 'de'). A fragment after the colon, no full stop. 'Ultra' is a product name and stays untranslated.")
        case .ultra:
            return String(localized: "getStarted.ultra.body.ultra", defaultValue: "A map, key points, topics and best moments for an episode of \(title)",
                          comment: "Body under the Ultra example step on the 'Get started' card, for a listener who has Ultra: what Ultra adds to an episode of the example podcast. The placeholder (%@) is the name of the example podcast. It comes from our server and is never translated: keep it exactly once, and write the sentence so it reads correctly for any name (do not put it after a word that changes with its first letter, such as French 'de'). A fragment, no full stop. 'Ultra' is a product name and stays untranslated.")
        case .vault, .ownServer, .yourPodsSync:
            return ultraExampleWebBody
        }
    }

    /// The Ultra example step's body when the example is a web page (and the fallback when the example has no name).
    static var ultraExampleWebBody: String {
        String(localized: "getStarted.ultra.web.body", defaultValue: "Summaries, key points, topics and moments for an episode.",
               comment: "Body under the Ultra example step on the 'Get started' card, for a listener who has no Ultra: what the example web page shows for one podcast episode. A full sentence with a full stop.")
    }

    /// The short line under the example step that says it leaves the app. Shown only when the isolation note is not.
    static var ultraExampleOpensInBrowser: String {
        String(localized: "getStarted.ultra.web.opensInBrowser", defaultValue: "Opens an example in your browser.",
               comment: "Short line under the Ultra example step on the 'Get started' card, shown when the longer privacy note is not: the button opens an example web page in the listener's web browser, outside the app. A full sentence with a full stop.")
    }

    /// The isolation note: a promise to a privacy-conscious listener, so its meaning is fixed: opening the example
    /// shares nothing from the library, and without a YourPods account the app does not contact our servers *on its own*. It never says
    /// "never", and says nothing of price, plan or sync. The caller decides whether it shows (`GetStartedIsolationNote.shows`).
    static func isolationNote(device: SyncChoiceDevice) -> String {
        switch device {
        case .iPhone:
            return String(localized: "getStarted.ultra.note.iPhone", defaultValue: "This opens a web page in your browser and shares nothing from your library. Without a YourPods account, YourPods on this iPhone doesn't contact our servers on its own.",
                          comment: "Privacy note under the Ultra example step on the 'Get started' card, on an iPhone, for a listener with no YourPods account. It is a promise and must keep its exact meaning: opening the example shows a web page and shares nothing from the listener's library; without a YourPods account the app does not contact our servers on its own (do not say 'never'). Do not mention prices, plans or sync. Two full sentences. 'YourPods' and 'iPhone' are product names and stay untranslated. 'Library' is the listener's own set of podcasts.")
        case .iPad:
            return String(localized: "getStarted.ultra.note.iPad", defaultValue: "This opens a web page in your browser and shares nothing from your library. Without a YourPods account, YourPods on this iPad doesn't contact our servers on its own.",
                          comment: "Privacy note under the Ultra example step on the 'Get started' card, on an iPad, for a listener with no YourPods account. It is a promise and must keep its exact meaning: opening the example shows a web page and shares nothing from the listener's library; without a YourPods account the app does not contact our servers on its own (do not say 'never'). Do not mention prices, plans or sync. Two full sentences. 'YourPods' and 'iPad' are product names and stay untranslated. 'Library' is the listener's own set of podcasts.")
        case .mac:
            return String(localized: "getStarted.ultra.note.mac", defaultValue: "This opens a web page in your browser and shares nothing from your library. Without a YourPods account, YourPods on this Mac doesn't contact our servers on its own.",
                          comment: "Privacy note under the Ultra example step on the 'Get started' card, on a Mac, for a listener with no YourPods account. It is a promise and must keep its exact meaning: opening the example shows a web page and shares nothing from the listener's library; without a YourPods account the app does not contact our servers on its own (do not say 'never'). Do not mention prices, plans or sync. Two full sentences. 'YourPods' and 'Mac' are product names and stay untranslated. 'Library' is the listener's own set of podcasts.")
        }
    }

    /// The quiet line that says where Ultra can be added later, for a listener whose sync is Vault Mode or their own server. Nil for
    /// a YourPods account, which has nothing to add. It names the route: Settings, then the Sync & Account category, where the plan
    /// row and the Ultra offer are (`SettingsPane.syncAndAccount`, `ProNudgeRow`).
    static func ultraLater(syncMode: GetStartedSyncMode) -> String? {
        switch syncMode {
        case .vault:
            return String(localized: "getStarted.ultra.later.vault", defaultValue: "Ultra can be added beside Vault Mode at any time, in Settings → Sync & Account.",
                          comment: "One quiet line under the Ultra example step on the 'Get started' card, for a listener in Vault Mode (no sync, no account): Ultra can be added later without giving that up. 'Vault Mode' is the name of the on-device profile: use the same translation as the 'Vault Mode' string. 'Settings' is the app's Settings screen: use Apple's word for it. 'Sync & Account' is the name of a category in Settings: use the same translation as that category's title. Keep the arrow. A full sentence with a full stop. 'Ultra' is a product name and stays untranslated.")
        case .ownServer:
            return String(localized: "getStarted.ultra.later.ownServer", defaultValue: "Ultra can be added beside your own sync at any time, in Settings → Sync & Account.",
                          comment: "One quiet line under the Ultra example step on the 'Get started' card, for a listener who syncs with their own server (Nextcloud, gpodder.net or another gPodder server): Ultra can be added later beside it. 'Settings' is the app's Settings screen: use Apple's word for it. 'Sync & Account' is the name of a category in Settings: use the same translation as that category's title. Keep the arrow. A full sentence with a full stop. 'Ultra' is a product name and stays untranslated.")
        case .yourPods:
            return nil
        }
    }

    /// The "Turn on Ultra for a show you love" step's body.
    static var ultraOwnBody: String {
        String(localized: "getStarted.step.ultraOwn.body", defaultValue: "Get the extras for one episode, or for every new one automatically",
               comment: "Body under the 'Turn on Ultra for a show you love' step on the 'Get started' card, for a listener who has Ultra: Ultra's extras can be had for a single episode, or automatically for every new episode of a podcast. No full stop. 'Ultra' is a product name and stays untranslated.")
    }

    /// The heading of the note above the example podcast's Ultra card.
    static var exampleNoteTitle: String {
        String(localized: "getStarted.example.title", defaultValue: "This is an example.",
               comment: "Heading of the note shown above the free Ultra example podcast while the 'Get started' card is on: it tells the listener this podcast is only an example. A short sentence with a full stop.")
    }

    /// The example note's sentence, naming the example podcast; a blank title reads the unnamed sentence instead. The title is data from
    /// our server: it enters only as the `%@` argument, trimmed.
    static func exampleNoteBody(showTitle: String) -> String {
        let title = showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return String(localized: "getStarted.example.body.unnamed", defaultValue: "This is a podcast we unlocked so you can see Ultra right away. You can turn Ultra on for any podcast you follow, or for a single episode.",
                          comment: "Body of the note shown above the free Ultra example podcast while the 'Get started' card is on, used when the example podcast has no name to show: this podcast is one we unlocked so the listener can see Ultra right away, and Ultra can be turned on for any podcast they follow or for one episode. Two full sentences. 'Ultra' is a product name and stays untranslated.")
        }
        return String(localized: "getStarted.example.body", defaultValue: "\(title) is a podcast we unlocked so you can see Ultra right away. You can turn Ultra on for any podcast you follow, or for a single episode.",
                      comment: "Body of the note shown above the free Ultra example podcast while the 'Get started' card is on. The placeholder (%@) is the name of the example podcast; it comes from our server and is never translated. The sentence starts with it: keep it exactly once and write the sentence so it reads correctly for any name. This podcast is one we unlocked so the listener can see Ultra right away, and Ultra can be turned on for any podcast they follow or for one episode. Two full sentences. 'Ultra' is a product name and stays untranslated.")
    }

    /// The example note's button: opens Add Podcasts.
    static var addMyShows: String {
        String(localized: "getStarted.example.addMyShows", defaultValue: "Add My Shows",
               comment: "Button on the note above the free Ultra example podcast that opens Add Podcasts so the listener can add their own podcasts. 'Shows' means podcasts. A button label: an action, no full stop.")
    }

    // MARK: - Settings

    /// The About row that brings the card back.
    static var showGettingStarted: String {
        String(localized: "getStarted.settings.show", defaultValue: "Show Getting Started",
               comment: "Row in Settings, About section: shows the 'Get started' checklist card on Home again after the listener hid it. Use the same words as the card's title ('Get started'). A row label: an action, no full stop.")
    }

    /// The row's hint.
    static var showGettingStartedHint: String {
        String(localized: "getStarted.settings.show.hint", defaultValue: "Shows the Get started card on Home again.",
               comment: "VoiceOver hint of the 'Show Getting Started' row in Settings: activating it brings the 'Get started' card back on Home. 'Home' is the Home tab's name: use the same word as the tab. A full sentence with a full stop.")
    }
}
