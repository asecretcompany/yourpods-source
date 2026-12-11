import Foundation

/// The words of the free example card, through the string catalog.
///
/// A showcase podcast is one the server names as a free example of YourPods Ultra: every YourPods account may
/// read its ready results, and the card on its episodes says so. It is a free example of Ultra, never a Sync feature, and it names no
/// price, trial or episode figure. Where the allowance is named it is "allowance", never credits. Every member is one `String(localized:)`
/// or a composition of them, so a helper that returns these may feed an accessibility modifier
/// (`LocalizationAccessibilityGuardTests.approvedProducers`).
enum UltraShowcaseCopy {

    // MARK: Words

    /// The card's title, and the first thing VoiceOver reads after the badge.
    static var heading: String {
        String(localized: "ultra.showcase.heading", defaultValue: "Free example",
               comment: "Title of the card on an episode page of a podcast the server names as a free example of YourPods Ultra. It is a free example of Ultra, not a Sync feature. Also the name VoiceOver reads for the card. Two words.")
    }

    private static var what: String {
        String(localized: "ultra.showcase.what", defaultValue: "YourPods Ultra adds a transcript, chapters, a summary, key points and moments to episodes you choose.",
               comment: "First line of the free example card for an account without Ultra: what YourPods Ultra adds to an episode. The card shows a free example of YourPods Ultra, not a Sync feature. 'YourPods Ultra' is a product name and stays untranslated.")
    }

    private static func exampleNamed(_ title: String) -> String {
        String(localized: "ultra.showcase.exampleNamed", defaultValue: "\(title) is a free example.",
               comment: "Second line of the free example card for an account without Ultra: the podcast is a free example of YourPods Ultra, not a Sync feature. The argument is the podcast's name, set by the server; never translated. Ends with a full stop.")
    }

    private static var exampleUnnamed: String {
        String(localized: "ultra.showcase.exampleUnnamed", defaultValue: "This podcast is a free example.",
               comment: "The same line as 'ultra.showcase.exampleNamed', for a podcast the server did not name: a free example of YourPods Ultra, not a Sync feature.")
    }

    private static var notReady: String {
        String(localized: "ultra.showcase.notReady", defaultValue: "This episode isn't ready yet.",
               comment: "Last line of the free example card, shown only when the episode has no results yet. It is a plain status, not an error: the free example's results for this episode are not there yet.")
    }

    private static func allowanceNamed(_ title: String) -> String {
        String(localized: "ultra.showcase.allowanceNamed", defaultValue: "\(title) uses none of your allowance.",
               comment: "Line of the free example card for an account that has Ultra: reading the free example uses none of the allowance. The argument is the podcast's name, set by the server; never translated. The allowance is the amount of processing the listener's Ultra plan includes; never call it credits.")
    }

    private static var allowanceUnnamed: String {
        String(localized: "ultra.showcase.allowanceUnnamed", defaultValue: "This podcast uses none of your allowance.",
               comment: "The same line as 'ultra.showcase.allowanceNamed', for a podcast the server did not name. The allowance is the amount of processing the listener's Ultra plan includes; never call it credits.")
    }

    /// The button under the card that opens the podcast's own page, and its VoiceOver name.
    static var about: String {
        String(localized: "ultra.showcase.about", defaultValue: "About this podcast",
               comment: "Button under the free example card on an episode page: it opens the podcast's own page. Also its VoiceOver name. A short phrase, no full stop.")
    }

    static var aboutHint: String {
        String(localized: "ultra.showcase.aboutHint", defaultValue: "Opens the podcast's page.",
               comment: "VoiceOver hint of the 'About this podcast' button on the free example card: it opens the podcast's page.")
    }

    /// The label of the link the Ultra offer draws to a free example, and its VoiceOver name. `title` is the listed podcast name
    /// (`UltraStore.showcaseExample`'s, already trimmed).
    static func seeExample(title: String) -> String {
        String(localized: "ultra.showcase.seeExample", defaultValue: "See a free example: \(title)",
               comment: "A button on the Ultra offer that opens a free example podcast of YourPods Ultra. %@ is the podcast's name, set by the server; never translated. A free example of Ultra, not a Sync feature.")
    }

    // MARK: Lines

    /// The card's lines under its title, in the order VoiceOver reads them.
    ///
    /// An account with Ultra gets the one line that says reading the example uses none of its allowance. An account without it gets what
    /// Ultra adds, then that the podcast is a free example, then, only when the episode is known not to be ready (`isReady == false`),
    /// that it is not ready yet. `isReady` nil means nothing has answered yet, and says nothing about readiness. `title` is the listed
    /// podcast name, trimmed here too; a title that is empty after trimming uses the sentence with no name in it.
    static func lines(hasUltra: Bool, isReady: Bool?, title: String) -> [String] {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasUltra {
            return [name.isEmpty ? allowanceUnnamed : allowanceNamed(name)]
        }
        return [what, name.isEmpty ? exampleUnnamed : exampleNamed(name)] + (isReady == false ? [notReady] : [])
    }
}
