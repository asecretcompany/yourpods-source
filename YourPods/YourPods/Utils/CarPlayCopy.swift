import Foundation

/// Every word CarPlay shows the driver.
///
/// These exist as a type rather than as literals at the call sites for the
/// reason that created them.
///
/// **Localization.** Every CarPlay template API is `String`-typed —
/// `CPListItem(text:detailText:)`, `CPListSection(header:)`,
/// `CPListTemplate(title:)`, `emptyViewTitleVariants`, and this app's own
/// `labeledImage(systemName:label:)`. A literal handed to any of them is an
/// ordinary Swift `String`: nothing extracts it, the catalog never sees it,
/// and CarPlay renders the English bytes in every language. The English looked
/// perfect throughout, which is why the whole surface survived a full
/// localization pass untouched. `String(localized:defaultValue:comment:)`
/// puts the sentence in the catalog and resolves it at the point of use.
///
/// **Room.** CarPlay is not a phone screen and a translator cannot look at
/// one, so the comments below carry the constraint as well as the meaning. The
/// five Now Playing button labels are the tight case: `labeledImage` rasterises
/// them into a **54 × 54 pt** image, drawn at 11 pt semibold into a
/// `CGRect(x: 0, y: 36, width: 54, height: 18)`. One line fits; a second wraps
/// out of the rect and is clipped. Every translation here was measured at that
/// font and size and is ≤ 54 pt wide. (English `"Silence On"` measures 58.3 pt
/// and is therefore already clipped today — pre-existing, unchanged here, and
/// noted so nobody widens the translations to match it.)
///
/// Comments are the translator's only context: `LOCALIZED_STRING_CODE_COMMENTS`
/// carries them into `Localizable.xcstrings`.
enum CarPlayCopy {

    // MARK: - Offline banner
    //
    // The first row of the Now Playing tab when the device has no network.

    /// Headline of the offline row. Deliberately the same English, and the same
    /// five translations, as the phone's own offline banner (`"No Connection"`).
    static var offlineTitle: String {
        String(localized: "carplay.offline.title",
               defaultValue: "No Connection",
               comment: "First line of the row CarPlay shows at the top of the Now Playing tab when the car's phone has no network. Headline style, kept very short — CarPlay truncates a list row's first line hard. Same wording as the phone's own offline banner.")
    }

    /// The reassurance under it: downloads still play offline.
    static var offlineDetail: String {
        String(localized: "carplay.offline.detail",
               defaultValue: "Downloaded episodes are still available.",
               comment: "Second, smaller line of CarPlay's offline row, reassuring the driver that already-downloaded episodes still play. Same wording as the phone's own offline banner. A driver reads this at a glance — keep it one short sentence.")
    }

    // MARK: - Now Playing tab

    /// Both the tab/template title and the header above the current episode.
    ///
    /// One key for both on purpose: they are the same two words for the same
    /// idea, one directly above the other, and two keys would be translated
    /// twice and drift.
    static var nowPlayingTitle: String {
        String(localized: "carplay.nowPlaying.title",
               defaultValue: "Now Playing",
               comment: "Used twice on the same CarPlay screen: as the tab's own title in the CarPlay tab bar, and as the section header directly above the episode that is playing. The standard media term for what is playing right now. Tab titles are the tightest text in CarPlay — two words at most. Keep it identical to the app's own 'Now Playing'.")
    }

    /// Header over the queue rows beneath the current episode.
    static var upNextSection: String {
        String(localized: "carplay.nowPlaying.section.upNext",
               defaultValue: "Up Next",
               comment: "Section header in CarPlay over the list of episodes waiting to play, below the one playing now. 'Up Next' is the queue's screen name throughout YourPods — keep it identical to the app's own 'Up Next' so the car and the phone name the same list the same way.")
    }

    /// Shown by CarPlay when the Now Playing tab has no rows at all.
    static var nowPlayingEmptyTitle: String {
        String(localized: "carplay.nowPlaying.empty.title",
               defaultValue: "Nothing Playing",
               comment: "Title of the empty state CarPlay shows on the Now Playing tab when no episode is loaded and the queue is empty. Headline style, short. Keep it identical to the app's own 'Nothing Playing'.")
    }

    /// The line under it.
    static var nowPlayingEmptySubtitle: String {
        String(localized: "carplay.nowPlaying.empty.subtitle",
               defaultValue: "Select a podcast to start listening.",
               comment: "Subtitle of CarPlay's empty Now Playing tab, telling the driver what to do: pick a show from the Podcasts tab. Addresses the user directly. An empty state has room for a natural sentence.")
    }

    // MARK: - Recent tab

    /// The tab's own title in the CarPlay tab bar.
    static var recentTitle: String {
        String(localized: "carplay.recent.title",
               defaultValue: "Recent",
               comment: "Title of the CarPlay tab listing the newest episodes across all subscriptions. This is a CarPlay TAB title and is the tightest text in this file — one short word. Use whatever your language's platform convention is for a 'Recents' tab.")
    }

    /// The single section header inside that tab.
    static var recentSection: String {
        String(localized: "carplay.recent.section",
               defaultValue: "Recently Updated",
               comment: "Section header inside CarPlay's Recent tab. 'Updated' refers to the shows having published new episodes, not to the app updating. Keep it identical to the same heading on the phone's Home screen.")
    }

    /// Empty state for the Recent tab: nothing new is waiting.
    static var recentEmptyTitle: String {
        String(localized: "carplay.recent.empty.title",
               defaultValue: "All Caught Up!",
               comment: "Title of the empty state CarPlay shows on the Recent tab when there are no new episodes — a small congratulation, not an error. The exclamation mark is part of the tone; keep it if your language uses one here. Headline style, short.")
    }

    /// The line under it.
    static var recentEmptySubtitle: String {
        String(localized: "carplay.recent.empty.subtitle",
               defaultValue: "No new episodes to play.",
               comment: "Subtitle of CarPlay's empty Recent tab, stating plainly that nothing new has arrived. One short sentence.")
    }

    // MARK: - Podcasts tab

    /// The tab's own title in the CarPlay tab bar.
    static var podcastsTitle: String {
        String(localized: "carplay.podcasts.title",
               defaultValue: "Podcasts",
               comment: "Title of the CarPlay tab listing the shows the user subscribes to. A CarPlay TAB title — one short word. Plural noun for the shows themselves, not for episodes.")
    }

    /// Header over the flat list of every subscription, when the user has not
    /// made any groups. The count is a badge, not a quantity in a sentence.
    static func librarySection(count: Int) -> String {
        String(localized: "carplay.podcasts.librarySection",
               defaultValue: "Library (\(count))",
               comment: "Section header over the full list of subscribed shows in CarPlay, shown when the user has no groups configured. Argument 1 is how many shows are in the list. 'Library' is the name of that screen elsewhere in YourPods — keep it identical. The number is a badge in parentheses and governs no noun, so it needs no plural agreement.")
    }

    /// Header over subscriptions that belong to no group, when groups exist.
    static var otherSection: String {
        String(localized: "carplay.podcasts.otherSection",
               defaultValue: "Other",
               comment: "Section header in CarPlay's Podcasts tab over the shows that are not in any group, listed after the user's own named groups. Means 'the remaining ones', not 'a different one'. Section headers are short.")
    }

    /// Empty state for the Podcasts tab: no subscriptions at all.
    static var podcastsEmptyTitle: String {
        String(localized: "carplay.podcasts.empty.title",
               defaultValue: "No Subscriptions",
               comment: "Title of the empty state CarPlay shows on the Podcasts tab when the user follows no shows yet. 'Subscriptions' here is following a podcast — free, nothing to do with the paid YourPods Pro plan; use the word your language uses for following a show. Headline style, short.")
    }

    /// The line under it — subscribing is not possible from the car.
    static var podcastsEmptySubtitle: String {
        String(localized: "carplay.podcasts.empty.subtitle",
               defaultValue: "Add podcasts on your phone",
               comment: "Subtitle of CarPlay's empty Podcasts tab. There is no way to search for or add a show from the car, so this sends the driver to the phone. Addresses the user directly. No full stop in English — it reads as a short instruction.")
    }

    /// The second line of a podcast row: how many episodes that show has.
    ///
    /// The same English as the catalog's existing `"%lld episodes"` caption, and
    /// deliberately the same five translations, so the car and the phone count
    /// episodes with the same words.
    static func episodeCount(_ count: Int) -> String {
        String(localized: "carplay.podcast.episodeCount",
               defaultValue: "\(count) episodes",
               comment: "Second line of a show's row in CarPlay's Podcasts tab, giving how many episodes that show has. Argument 1 is the count, and it does govern the noun — supply every plural category your language uses. Counts episodes, not shows.")
    }

    // MARK: - Now Playing buttons
    //
    // All five are rasterised by `labeledImage(systemName:label:)` into a
    // 54 × 54 pt image, drawn at 11 pt semibold into an 18 pt-tall rect. One
    // line fits and a second is clipped, so each translation was measured at
    // that font and size. English abbreviates ("Prev Ch") for exactly this
    // reason, and a translation may — and here does — abbreviate too.

    /// Trim Silence, while it is switched on.
    static var silenceOn: String {
        String(localized: "carplay.button.silenceOn",
               defaultValue: "Silence On",
               comment: "Label under the trim-silence button on CarPlay's Now Playing screen while the feature is switched ON; tapping turns it off. Trim silence shortens an episode by skipping silent gaps. SEVERELY constrained: the label is drawn into a 54 pt-wide button at 11 pt, and anything wider is clipped — abbreviate as English does rather than let it truncate. The icon already shows the state, so the word only needs to name the feature and mark it active.")
    }

    /// Trim Silence, while it is switched off.
    static var silenceOff: String {
        String(localized: "carplay.button.silence",
               defaultValue: "Silence",
               comment: "Label under the trim-silence button on CarPlay's Now Playing screen while the feature is switched OFF; tapping turns it on. Names the feature (skipping silent gaps to shorten an episode) rather than the action. SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt; anything wider is clipped.")
    }

    /// Seek to the start of the previous chapter.
    static var previousChapter: String {
        String(localized: "carplay.button.previousChapter",
               defaultValue: "Prev Ch",
               comment: "Label under the button that jumps to the previous chapter of the playing episode on CarPlay's Now Playing screen. English abbreviates both words ('Prev Ch') purely for room — SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt, and anything wider is clipped. Abbreviate rather than let it truncate, and keep it distinguishable at a glance from the next-chapter button beside it.")
    }

    /// Seek to the start of the next chapter.
    static var nextChapter: String {
        String(localized: "carplay.button.nextChapter",
               defaultValue: "Next Ch",
               comment: "Label under the button that jumps to the next chapter of the playing episode on CarPlay's Now Playing screen. English abbreviates both words ('Next Ch') purely for room — SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt, and anything wider is clipped. Abbreviate rather than let it truncate, and keep it distinguishable at a glance from the previous-chapter button beside it.")
    }

    /// Mark the playing episode finished.
    static var markPlayed: String {
        String(localized: "carplay.button.markPlayed",
               defaultValue: "Played",
               comment: "Label under the button that marks the playing episode as finished on CarPlay's Now Playing screen. SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt, and anything wider is clipped — abbreviate as English does rather than let it truncate. English uses the past participle alone ('Played') for room; a one-word form is what fits.")
    }

    /// Star the playing episode.
    static var favorite: String {
        String(localized: "carplay.button.favorite",
               defaultValue: "Star",
               comment: "Label under the button that stars (favorites) the playing episode on CarPlay's Now Playing screen. The icon is a star, so the word only needs to name the action. SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt; anything wider is clipped.")
    }

    /// Volume boost, which raises quiet speech.
    static var volumeBoost: String {
        String(localized: "carplay.button.volumeBoost",
               defaultValue: "Boost",
               comment: "Label under the button that switches volume boost on and off on CarPlay's Now Playing screen. Volume boost raises quiet speech to a more even level. SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt; anything wider is clipped — English drops 'Volume' entirely for room.")
    }

    /// Open the sleep-timer duration sheet.
    static var sleepTimer: String {
        String(localized: "carplay.button.sleepTimer",
               defaultValue: "Sleep",
               comment: "Label under the button that opens the sleep timer on CarPlay's Now Playing screen — the timer that stops playback after a chosen time. SEVERELY constrained: drawn into a 54 pt-wide button at 11 pt; anything wider is clipped — English drops 'Timer' for room.")
    }

    /// The rate button's label: the current speed, drawn by us.
    ///
    /// Not Apple's `CPNowPlayingPlaybackRateButton`, whose entire behaviour is
    /// undocumented — what number it renders, what it shows while paused (we
    /// publish a rate of 0 when paused), and whether tapping advances the rate
    /// or expects us to. It could only ever be verified in a real car. This
    /// costs one `labeledImage` call and is unit-testable.
    ///
    /// Deliberately not a catalog key: the text is a number the app formats, so
    /// there is no sentence to translate. The multiplication sign is U+00D7, not
    /// the letter x.
    static func playbackRate(_ rate: Float, locale: Locale = .autoupdatingCurrent) -> String {
        "\(Double(rate).formatted(.number.precision(.fractionLength(0...2)).locale(locale)))×"
    }

    // MARK: - Pushed screens

    /// Title of the screen behind CarPlay's own More button.
    ///
    /// Not under `carplay.button.*` on purpose: those eight are rasterised into
    /// a 54 pt-wide image by `labeledImage(systemName:label:)` and measured
    /// against that budget. This is a pushed template's title, which CarPlay
    /// lays out itself, so it carries no pixel budget and must not be swept
    /// into the button measurement.
    ///
    /// The five translations are taken byte for byte from the word already
    /// quoted inside `carplay.layout.overflowHeader` ("Under More in CarPlay"),
    /// where a translator named the system's own More button in each language.
    /// Reusing it means the settings screen that says "tap More" and the screen
    /// that opens cannot drift apart.
    static var moreTitle: String {
        String(localized: "carplay.more.title",
               defaultValue: "More",
               comment: "Title of the CarPlay screen listing the playback controls that did not fit the three-button row, opened by CarPlay's own More button. Use the same word your language uses for that system button — it is already quoted inside the 'Under More in CarPlay' settings heading, so keep the two identical. A pushed screen title has room for a normal word, but keep it to one.")
    }
}

/// The status line shown beside the playing episode: "Connecting… — Show Name".
///
/// **Deliberately not under `carplay.*`.** `AudioManager.nowPlayingStatusSubtitle` builds the same subtitle
/// for the Lock Screen, the Dynamic Island and the full player out of its own
/// raw literals, and CarPlay's list row builds it again here. The two
/// implementations already disagree in English — `AudioManager` says
/// "Reconnecting…" where this one says "No connection", and it names the show
/// with `podcastAuthor ?? podcastTitle` where this one uses `podcastTitle`
/// alone. Reconciling that is a copy decision, not this type's business.
///
/// What this type can do is make the reconciliation cheap when someone takes
/// it: the keys are named for the surface-independent idea (`nowPlaying.subtitle.*`,
/// not `carplay.*`) so `AudioManager` can be pointed at them without renaming
/// anything, and the em dash lives in its own `frame` entry rather than being
/// baked into each message, so a language that punctuates apposition
/// differently can reorder or repunctuate it in one place instead of three.
enum NowPlayingSubtitleCopy {

    /// The status half, while the stream is still opening.
    static var connecting: String {
        String(localized: "nowPlaying.subtitle.connecting",
               defaultValue: "Connecting…",
               comment: "Status shown beside the playing episode's show name while YourPods is still opening the audio stream — on CarPlay's Now Playing list and, once shared, on the Lock Screen and Dynamic Island. Transient. Keep the single-character ellipsis: it says the app is still working. Very little room beside the show name.")
    }

    /// The status half, once the stream has failed and the device is offline.
    static var noConnection: String {
        String(localized: "nowPlaying.subtitle.noConnection",
               defaultValue: "No connection",
               comment: "Status shown beside the playing episode's show name when playback has stopped because the device is offline. Very little room beside the show name — a noun phrase, not a sentence, and no full stop.")
    }

    /// The status half, when playback failed while connectivity is available or unknown.
    static var playbackFailed: String {
        String(localized: "nowPlaying.subtitle.playbackFailed",
               defaultValue: "Playback failed",
               comment: "Status shown beside the playing episode's show name when playback failed for a reason other than a confirmed offline connection. Very little room beside the show name — keep it short and do not imply a network outage.")
    }

    /// Joins a status to the show's name.
    ///
    /// Its own entry so the separator is translated once, and so a language
    /// that puts the show first can say so with positional specifiers.
    static func framed(status: String, show: String) -> String {
        String(localized: "nowPlaying.subtitle.frame",
               defaultValue: "\(status) — \(show)",
               comment: "Joins a playback status to the name of the show being played, as one line beside the episode title. Argument 1 is the status ('Connecting…', 'No connection'), argument 2 the show's name, which arrives already in the show's own language and is never translated. Only the separator is yours: if your language joins an apposition differently, or wants the show first, change it here and mark BOTH specifiers positionally (%1$@ / %2$@).")
    }
}
