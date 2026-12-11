import Foundation

/// Copy for the local notification YourPods posts when new episodes are
/// discovered during background sync.
///
/// **Localization.** `UNMutableNotificationContent.title`/`.body` are plain
/// `String` properties — no catalog lookup happens on assignment.
/// A literal assigned to either is an ordinary Swift `String`: nothing
/// extracts it, the catalog never sees it, and a localized user receives an
/// English push notification. `String(localized:defaultValue:comment:)` puts
/// the sentence in the catalog and resolves it at the point of use.
///
/// Comments here are the translator's only context: `LOCALIZED_STRING_CODE_COMMENTS`
/// carries them into `Localizable.xcstrings`.
enum NewEpisodeNotificationCopy {

    /// Body of the notification for a podcast that published more than one
    /// new episode since the last sync: "3 new episodes".
    ///
    /// `postNewEpisodeNotifications` reaches this branch only when
    /// `podcastEpisodes.count > 1` today, so the `one` category never renders
    /// in the current build — it is shipped anyway. A catalog entry missing
    /// it is a latent bug the moment that branch condition changes, and it is
    /// what several target languages need regardless: French's plural rule
    /// selects the singular category for a count of zero as well as one.
    ///
    /// The single-episode branch (`content.body = episode.title`) is real
    /// episode data, not copy, and is unaffected by this key.
    static func count(_ count: Int) -> String {
        String(localized: "notification.newEpisodes.count",
               defaultValue: "\(count) new episodes",
               comment: "Body of the local notification YourPods posts when a podcast has published more than one new episode since the last sync (a single new episode shows that episode's own title instead). Argument 1 is how many. Supply every plural category your language needs — do not mechanically copy English's one/other split. This branch only ever renders 'other' today, but 'one' must exist anyway: it is a latent bug the moment the branch condition changes, and French's singular also covers a count of zero.")
    }

    /// Fallback notification title when the podcast has no name.
    ///
    /// Deliberately the catalog's existing `Podcast` key rather than a new
    /// one: that key already means exactly this — "a bare noun meaning a
    /// show/series (never a single episode)" — in three other places (the
    /// Shortcuts entity type name, the Episode entity's podcast field, and
    /// the show-picker parameter label in "Download Latest Episode"), and is
    /// already translated into all five shipping languages.
    static var podcastFallback: String {
        String(localized: "Podcast",
               defaultValue: "Podcast",
               comment: "One translation serves four places, so it must be a bare noun meaning a show/series (never a single episode): the entity TYPE name for a show in Shortcuts pickers, the Episode entity's field showing which show an episode belongs to, the label of the show-picker parameter in 'Download Latest Episode', and the fallback title of the new-episode notification when the podcast has no name. Do not render it as the English loanword where your language has a native term for the medium.")
    }
}
