import Foundation

/// Every word of the What's New card, the Home switch and the News from YourPods switch. Views read these and
/// hold no strings of their own. Each member is one `String(localized:)` or a switch of such. A title from a file (an item or a highlight) comes in as
/// an argument and is never translated.
enum WhatsNewCopy {

    // MARK: - Card

    /// The card's heading with highlights; also the Home switch's label.
    static var title: String {
        String(localized: "whatsNew.card.title", defaultValue: "What's New",
               comment: "Heading of the 'What's New' card on Home: what changed in this version of YourPods. Also the label of the switch in Settings, Home Screen that shows or hides the card. A short heading, no full stop. 'YourPods' is a product name and stays untranslated.")
    }

    /// The card's heading: "What's New" with highlights, "News" with news alone.
    static func heading(_ title: WhatsNewCardState.Title) -> String {
        switch title {
        case .whatsNew: Self.title
        case .news: news
        }
    }

    /// The line under the heading, with this version.
    static func subtitle(version: String) -> String {
        String(localized: "whatsNew.card.subtitle", defaultValue: "In YourPods \(version)",
               comment: "Subtitle under the 'What's New' heading on Home. The placeholder is YourPods's version number, such as 26.11.0: keep it exactly once and do not reformat it. 'YourPods' is a product name and stays untranslated. A short fragment, no full stop.")
    }

    /// Hides the highlights until the next version.
    static var gotIt: String {
        String(localized: "whatsNew.card.gotIt", defaultValue: "Got It",
               comment: "Button on the 'What's New' card on Home. It hides the card's highlights until the next version of YourPods; news items are not affected. One short phrase meaning 'I understand', no full stop. Use the same words as the 'Got It' button on tips.")
    }

    /// Opens the release's page in the browser.
    static var fullReleaseNotes: String {
        String(localized: "whatsNew.card.fullNotes", defaultValue: "Full Release Notes",
               comment: "Link on the 'What's New' card that opens the full release notes for this version on the YourPods website in the browser: the complete list of changes, where the card shows only the highlights. A link label, no full stop. It may wrap onto two lines.")
    }

    /// The card's heading with news alone, and the heading above the news items under the highlights.
    static var news: String {
        String(localized: "whatsNew.news.heading", defaultValue: "News",
               comment: "Heading on the 'What's New' card on Home above the news items from YourPods, and the card's heading when it holds only news. 'News' means short announcements about YourPods, such as a service notice, not news about podcasts. A short heading, no full stop.")
    }

    /// The highlight's button that opens the feature it describes.
    static var open: String {
        String(localized: "whatsNew.highlight.open", defaultValue: "Open",
               comment: "Button on a highlight in the 'What's New' card that opens, inside the app, the feature the highlight describes. One verb, no full stop. Use the same word as the other 'Open' buttons.")
    }

    /// VoiceOver label of a highlight's Open button.
    static func openLabel(_ title: String) -> String {
        String(localized: "whatsNew.a11y.open", defaultValue: "Open \(title)",
               comment: "VoiceOver label of the 'Open' button on a highlight in the 'What's New' card. The placeholder is the highlight's title, which comes from the YourPods website and is never translated: keep it exactly once and write the phrase so it reads correctly for any title. Start with the same verb as the visible 'Open' button.")
    }

    /// The news item's link to its page in the browser.
    static var readMore: String {
        String(localized: "whatsNew.news.readMore", defaultValue: "Read More",
               comment: "Link on a news item in the 'What's New' card that opens the full item on the YourPods website in the browser. A link label, no full stop. Use the language's usual 'Read more' phrase for an article.")
    }

    /// VoiceOver label of a news item's Read More link.
    static func readMoreLabel(_ title: String) -> String {
        String(localized: "whatsNew.a11y.readMore", defaultValue: "Read more about \(title)",
               comment: "VoiceOver label of the 'Read More' link on a news item in the 'What's New' card. The placeholder is the news item's title, which comes from the YourPods website and is never translated: keep it exactly once and use a preposition that does not elide before a vowel. Begin with the same words as the visible 'Read More' link.")
    }

    /// The news item's dismiss button, as its Mac tooltip.
    static var dismiss: String {
        String(localized: "whatsNew.news.dismiss", defaultValue: "Dismiss",
               comment: "Mac tooltip of the button on a news item in the 'What's New' card that hides that one item for good. The button shows only an icon. One verb, no full stop. Use the same word as the other 'Dismiss' buttons.")
    }

    /// VoiceOver label of a news item's dismiss button.
    static func dismissLabel(_ title: String) -> String {
        String(localized: "whatsNew.a11y.dismiss", defaultValue: "Dismiss \(title)",
               comment: "VoiceOver label of the button that hides one news item on the 'What's New' card. The placeholder is the news item's title, which comes from the YourPods website and is never translated: keep it exactly once and write the phrase so it reads correctly for any title. Start with the same verb as the 'Dismiss' tooltip.")
    }

    // MARK: - Settings

    /// Footer under the Home switch.
    static var showOnHomeFooter: String {
        String(localized: "whatsNew.settings.showOnHome.footer",
               defaultValue: "The card shows what changed in each new version of YourPods, and news from YourPods. Turn this off to hide the card.",
               comment: "Footer under the 'What's New' switch in Settings, Home Screen. The card on Home shows what changed in each new version of YourPods and news from YourPods; turning the switch off hides the whole card (it can be turned on again). 'News' uses the same word as the card's 'News' heading. Two full sentences. 'YourPods' is a product name and stays untranslated.")
    }

    /// The News from YourPods switch, for a listener with no YourPods account.
    static var newsSwitch: String {
        String(localized: "whatsNew.settings.news", defaultValue: "News from YourPods",
               comment: "Switch in Settings, shown only to a listener with no YourPods account: turns on downloading What's New and news from the YourPods website. Off by default. 'News' uses the same word as the card's 'News' heading. A switch label, no full stop. 'YourPods' is a product name and stays untranslated.")
    }

    /// Footer under the News from YourPods switch: a privacy promise.
    static var newsSwitchFooter: String {
        String(localized: "whatsNew.settings.news.footer",
               defaultValue: "When this is on, YourPods downloads What's New and news from yourpods.app about once a day while the app is open. No account identifier, device identifier or cookie is sent. This stays off unless you turn it on.",
               comment: "Footer under the 'News from YourPods' switch in Settings. A privacy promise that must keep its exact meaning: when the switch is on, the app downloads What's New and news from the YourPods website about once a day (a failed try is retried sooner, so never 'at most'), only while the app is open; no account identifier, device identifier or cookie is sent (name all three); the switch is off unless the listener turns it on. Never write 'anonymous' or 'nothing that identifies you'. Keep the web address exactly as written, lowercase, with nothing before it that changes its first letter. 'What's New' and 'news' use the same words as the card's headings. Three full sentences. 'YourPods' is a product name and stays untranslated.")
    }
}
