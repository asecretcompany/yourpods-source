import SwiftUI

/// Data transparency screen explaining what YourPods collects (and doesn't).
///
/// Shown when users tap "What data do we collect?" during YourPods Sync
/// account creation flows (onboarding, profile management, Vault promotion).
/// Also accessible from AboutSyncView.
struct DataTransparencyView: View {
    /// Read through the optional key, for the ratings row alone (Ultra on, and the session's ratings switch): a missing store draws no
    /// ratings row.
    @Environment(\.ultraStore) private var ultraStore
    /// Whether the active profile is a YourPods account, read through the predicate the Ultra offer uses (`activeAccount`, behind the
    /// offer model's `activeAccountID`), and whether a saved YourPods account serves Ultra alone (`ultraOnlyAccount`). Optional: a sheet
    /// that does not carry it draws no Ultra row and never traps.
    @Environment(EntitlementStore.self) private var entitlements: EntitlementStore?

    /// What the screen draws of Ultra's disclosures.
    struct UltraDisclosure: Equatable {
        /// Ultra's rows, the ratings row aside.
        var rows: Bool
        /// The ratings row.
        var ratings: Bool
        /// The "Moments and topics in Up Next" row (`ultra.privacy.upNext`). False for an Ultra-only account, whose clip rows never leave
        /// the device, so the row would describe a sync that does not happen there.
        var upNextRow: Bool
        /// The section for the Ultra-only mode (`privacy.ultraOnly.*`).
        var modeRows: Bool
        /// The used row and the follows row (`ultra.privacy.used`, `ultra.privacy.followed`), which describe reads made when the listener
        /// opens a podcast or an episode. False for an Ultra-only account: there our server learns of a podcast or an episode only when
        /// the listener uses Ultra on it, and the mode's section says what is sent.
        var lookupOnOpenRows: Bool
    }

    /// What of Ultra the screen discloses (Ultra-only mode). The rows draw for every active
    /// YourPods account, with or without Ultra, so a buyer reads what Ultra sends before buying, and for the Ultra-only mode's account
    /// (a saved, inactive YourPods account used for Ultra alone beside the listener's own sync); never for Vault or gPodder without that
    /// mode. The ratings row also needs Ultra on and the session's ratings switch: the server sends `ultraRatingsOpen: true` to every
    /// account once that switch is on, so the switch alone would show it to accounts that cannot rate. The Up Next row is for an active
    /// YourPods account only. The mode's own section is for the mode only, and the two rows about reads made on opening are not.
    nonisolated static func ultraDisclosure(hasYourPodsAccount: Bool, ultraOnly: Bool, ultraOn: Bool, ratingsOpen: Bool) -> UltraDisclosure {
        let rows = hasYourPodsAccount || ultraOnly
        return UltraDisclosure(rows: rows, ratings: rows && ultraOn && ratingsOpen, upNextRow: hasYourPodsAccount, modeRows: ultraOnly,
                               lookupOnOpenRows: rows && !ultraOnly)
    }

    var body: some View {
        let ultra = Self.ultraDisclosure(hasYourPodsAccount: entitlements?.activeAccount() != nil,
                                         ultraOnly: entitlements?.ultraOnlyAccount() != nil,
                                         ultraOn: ultraStore?.isEnabled == true,
                                         ratingsOpen: ultraStore?.ratingsOpenAdvisory == true)
        Form {
            // MARK: - No Account
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label(String(localized: "privacy.local.title", defaultValue: "Local listening stays private"), systemImage: "lock.shield")
                        .font(.subheadline.weight(.semibold))
                    
                    Text(String(localized: "privacy.local.body", defaultValue: "In Vault Mode, your podcast library and listening stay on your device. Buying or restoring Mac Extras uses the purchase service described below."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    
                    Text("With self-hosted gPodder sync (e.g. Nextcloud), your data goes to your own server, never to us.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(String(localized: "privacy.transcripts.body", defaultValue: "When YourPods generates a transcript from a downloaded episode, it is made and kept on your device and is not sent anywhere. The transcript a podcast's publisher provides is fetched from the publisher when you open it and when you download an episode that has one. The P3 setting skips only the fetch made at download.",
                                comment: "Data-transparency note, drawn once in each of the three account sections, and true in every sync mode. First sentence: a transcript the app generates itself from a downloaded episode is made and kept on the listener's own device and is never sent anywhere. Second: the transcript a podcast's publisher (the maker of the podcast) provides is fetched from the publisher when the listener opens it and when they download an episode that has one. Third: the P3 setting skips only the fetch made at download, not the one made on opening. Use the app's existing wording for the P3 setting (the global P3 setting). Keep 'P3' exactly as written in every language. Never describe P3 as blocking ads."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Without an Account")
            }
            
            // MARK: - Third-Party Services
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Third-party services", systemImage: "globe")
                        .font(.subheadline.weight(.semibold))
                    
                    Text("If you use a third-party gPodder-compatible service (e.g. gpodder.net), your subscription and playback data is handled by that service under its own privacy policy. YourPods does not receive or store any data from third-party sync accounts.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(String(localized: "privacy.transcripts.body", defaultValue: "When YourPods generates a transcript from a downloaded episode, it is made and kept on your device and is not sent anywhere. The transcript a podcast's publisher provides is fetched from the publisher when you open it and when you download an episode that has one. The P3 setting skips only the fetch made at download.",
                                comment: "Data-transparency note, drawn once in each of the three account sections, and true in every sync mode. First sentence: a transcript the app generates itself from a downloaded episode is made and kept on the listener's own device and is never sent anywhere. Second: the transcript a podcast's publisher (the maker of the podcast) provides is fetched from the publisher when the listener opens it and when they download an episode that has one. Third: the P3 setting skips only the fetch made at download, not the one made on opening. Use the app's existing wording for the P3 setting (the global P3 setting). Keep 'P3' exactly as written in every language. Never describe P3 as blocking ads."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Third-Party Sync Services")
            }
            
            // MARK: - YourPods for Ultra only
            // A saved, inactive YourPods account used for Ultra alone beside the listener's own sync. It sends
            // a subset of what a YourPods account with Ultra sends, so no data type is new and `PrivacyInfo.xcprivacy` is unchanged.
            // The words are `UltraChoiceCopy`'s; `dataRow` draws a `String` verbatim, so the rows go through `String(localized:)`.
            if ultra.modeRows {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        dataRow(
                            icon: "arrow.up.circle",
                            label: String(localized: UltraChoiceCopy.privacySentLabel),
                            detail: String(localized: UltraChoiceCopy.privacySentDetail))
                        dataRow(
                            icon: "lock.shield",
                            label: String(localized: UltraChoiceCopy.privacyNotSentLabel),
                            detail: String(localized: UltraChoiceCopy.privacyNotSentDetail))
                    }
                } header: {
                    Text(UltraChoiceCopy.privacyHeader)
                }
            }

            // MARK: - YourPods Sync
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Minimal data for sync", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.semibold))
                    
                    Text("When you create a YourPods Sync account, we collect and store only the minimum data necessary for sync functionality:")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    
                    VStack(alignment: .leading, spacing: 10) {
                        // Every label and detail goes through the catalog because `dataRow` draws a `String` verbatim: a bare literal
                        // here has no catalog entry and ships in English in every language.
                        dataRow(
                            icon: "envelope",
                            label: String(localized: "privacy.email.label", defaultValue: "Email address",
                                          comment: "Data-transparency row title: the e-mail address the listener signs up to a YourPods Sync account with."),
                            detail: String(localized: "privacy.email.detail", defaultValue: "For authentication only",
                                           comment: "Data-transparency row detail under 'Email address': the e-mail address is used only to sign in (authentication), for nothing else. Keep it short."))
                        dataRow(
                            icon: "antenna.radiowaves.left.and.right",
                            label: String(localized: "privacy.subscriptions.label", defaultValue: "Podcast subscriptions",
                                          comment: "Data-transparency row title: the podcasts the listener follows (subscribes to, free of charge), which sync keeps in step across devices. Not the paid sense of subscribing to YourPods Pro."),
                            detail: String(localized: "privacy.subscriptions.detail", defaultValue: "RSS feed URLs you subscribe to",
                                           comment: "Data-transparency row detail under 'Podcast subscriptions': what is stored is the web address of each RSS feed the listener follows. Keep 'RSS' as written; 'feed' is the technical word."))
                        dataRow(
                            icon: "play.circle",
                            label: String(localized: "privacy.playbackPositions.label", defaultValue: "Playback positions",
                                          comment: "Data-transparency row title: where the listener stopped in each episode, so they can resume on another device. The same idea as the synced 'listen positions'."),
                            detail: String(localized: "privacy.playbackPositions.detail", defaultValue: "So you can resume across devices. Each position is sent with the episode title, the show title and the artwork link.",
                                           comment: "Data-transparency row detail under 'Playback positions': what a synced playback position carries. Besides the position, the app sends the episode's title, its podcast's (show's) title and the web address of its artwork. Keep the first sentence about resuming across devices. Do not say where the data is shown."))
                        dataRow(
                            icon: "note.text",
                            label: String(localized: "privacy.annotations.label", defaultValue: "Annotations (notes)",
                                          comment: "Data-transparency row title: the notes the listener writes on episodes, called annotations. Keep the parenthesis: it names the same thing in plain words."),
                            detail: String(localized: "privacy.annotations.detail", defaultValue: "Synced for Pro users only",
                                           comment: "Data-transparency row detail under 'Annotations (notes)': notes sync only for YourPods Pro users; for everyone else they stay on the device. Keep it short."))
                        // Translations sync only with YourPods Pro, so this row sits with the other Pro rows, outside the
                        // Ultra gate. `TranslationCopy` returns one `String(localized:)` each: `dataRow` draws a `String` verbatim.
                        dataRow(
                            icon: "translate",
                            label: TranslationCopy.privacyLabel,
                            detail: TranslationCopy.privacyDetail)
                        // A star sent to YourPods Pro carries the episode's title, its show's title and its artwork link.
                        // The strings go through the catalog: `dataRow` draws a `String` verbatim.
                        dataRow(
                            icon: "star",
                            label: String(localized: "privacy.favorites.label", defaultValue: "Favorites",
                                          comment: "Data-transparency row title: the episodes the listener adds to Favorites (stars). The same word as the Favorites tab."),
                            detail: String(localized: "privacy.favorites.detail", defaultValue: "Which episodes you star, each sent with the episode title, the show title and the artwork link. YourPods Pro accounts only.",
                                           comment: "Data-transparency row detail under 'Favorites': what a synced star carries. Besides which episode is starred, the app sends the episode's title, its podcast's (show's) title and the web address of its artwork. Must keep the closing sentence 'YourPods Pro accounts only.' Do not say where the data is shown."))
                        // A playlist is on the device for every listener; one sent to YourPods Pro carries its name and its items, and each
                        // item carries the episode's title, its show's title and its artwork link. Pro, not Ultra and not
                        // the free Sync tier, so the row sits outside the Ultra gate and says "YourPods Pro accounts only." The strings go
                        // through the catalog: `dataRow` draws a `String` verbatim.
                        dataRow(
                            icon: "music.note.list",
                            label: String(localized: "privacy.playlists.label", defaultValue: "Playlists",
                                          comment: "Data-transparency row title: the playlists the listener builds, named lists of episodes, topics and moments. The same word as the Playlists screen title. 'Playlist' is the user-made, ordered list of episodes; see the 'Playlists' string."),
                            detail: String(localized: "privacy.playlists.detail", defaultValue: "Each playlist's name and items, each item sent with the episode title, the show title and the artwork link. YourPods Pro accounts only.",
                                           comment: "Data-transparency row detail under 'Playlists': what a synced playlist carries. Besides the playlist's name and which items it holds, the app sends each item's episode title, its podcast's (show's) title and the web address of its artwork. Must keep the closing sentence 'YourPods Pro accounts only.' Do not say where the data is shown."))
                        // The free examples of Ultra: any YourPods account asks the server which podcasts are showcase podcasts
                        // when its session answers, and reads one's results by sending that podcast's feed address and the episode's identifier. So the
                        // row sits outside the Ultra gate, and its detail ends "YourPods accounts only.", not "Ultra accounts only.". It names Ultra, so it
                        // never reads as a Sync feature. The strings go through the catalog: `dataRow` draws a `String` verbatim.
                        dataRow(
                            icon: "sparkles.rectangle.stack",
                            label: String(localized: "privacy.ultraShowcase.label", defaultValue: "Free examples of Ultra",
                                          comment: "Data-transparency row title: the free example podcasts of YourPods Ultra, which any YourPods account can open and read the results of without Ultra. 'Ultra' is a product name and is never translated. Not a Sync feature."),
                            detail: String(localized: "privacy.ultraShowcase.detail", defaultValue: "When the app checks your account, it also asks which podcasts are free examples of Ultra. When you open such a podcast or one of its episodes, or play one, the app sends the podcast's feed address and the episode's identifier to fetch the results. Ultra's transcript and chapter files for such a podcast are downloaded from cdn.yourpods.app. YourPods accounts only.",
                                           comment: "Data-transparency row detail: when the app checks the account it also asks the server which podcasts are free examples of Ultra, and when the listener opens such a podcast or one of its episodes, or plays one, the app sends the podcast's feed address and the episode's identifier to fetch the results. Must keep the closing sentence 'YourPods accounts only.' (any YourPods account may read a free example, so it is not 'Ultra accounts only'). 'Ultra' is a product name and is never translated. Never describe it as a Sync feature."))
                        // YourPods Ultra's own disclosures, drawn for every active YourPods account, with or without Ultra, so that
                        // a buyer can read what Ultra sends before buying, and for the Ultra-only mode's account;
                        // never for Vault or gPodder without that mode. Each says "Ultra accounts only", so
                        // none of it reads as Sync-tier collection. The strings go through the catalog: `dataRow` draws a `String`
                        // verbatim.
                        if ultra.rows {
                            dataRow(
                                icon: "waveform",
                                label: String(localized: "privacy.ultra.audio.label", defaultValue: "Episode audio and Ultra",
                                              comment: "Data-transparency row title: what happens to an episode's audio when the listener uses Ultra on it."),
                                detail: String(localized: "privacy.ultra.audio.detail", defaultValue: "When Ultra works on an episode, our server downloads that episode's public audio from the podcast's host and processes it to make the summary, chapters and transcript. Ultra refuses feeds that look private or paid, such as a feed whose address carries a login or a subscriber key. Ultra accounts only.",
                                               comment: "Data-transparency row detail: when Ultra works on an episode (asked by the listener, or for a podcast set to automatic), the YourPods server downloads that episode's public audio from the company that hosts the podcast (the podcast's hosting provider, not its presenter) and processes it to make the summary, the chapters and the transcript. Ultra refuses feeds that look private or paid, for example a feed whose web address contains a login or a subscriber key. Do not say or imply that a private feed is never used or never sent. Use the app's words for 'summary', 'chapters' and 'transcript'. Must keep the closing sentence 'Ultra accounts only.'"))
                            // Not for an Ultra-only account, where opening reads nothing until the listener uses Ultra (`ultraDisclosure`).
                            if ultra.lookupOnOpenRows {
                                dataRow(
                                    icon: "sparkles",
                                    label: String(localized: "ultra.privacy.used.label", defaultValue: "Episodes you use with Ultra",
                                                  comment: "Data-transparency row title: the episodes whose Ultra results the listener opens or asks Ultra to retry."),
                                    detail: String(localized: "ultra.privacy.used.detail", defaultValue: "The podcast's feed address and the episode's identifier, when you open an episode of a podcast in your library with Ultra on, when you unlock an episode, and when you ask Ultra to try again. Playing or resuming an episode, or opening its transcript, also checks that episode with Ultra. Ultra accounts only.",
                                                   comment: "Data-transparency row detail: what is sent when the listener opens an episode of a podcast in their library with Ultra on (the episode page reads its Ultra results then), when they unlock an episode, and when they ask Ultra to try again. The sentence before the closing one says that playing or resuming an episode, or opening its transcript, also checks that episode with Ultra. Must keep the closing sentence 'Ultra accounts only.'"))
                            }
                            dataRow(
                                icon: "arrow.down.doc",
                                label: String(localized: "ultra.privacy.files.label", defaultValue: "Ultra transcripts and chapters",
                                              comment: "Data-transparency row title: Ultra's transcript and chapters files, which the app downloads when an episode loads in the player or the listener opens them."),
                                detail: String(localized: "ultra.privacy.files.detail", defaultValue: "Ultra's transcript and chapter files are downloaded from cdn.yourpods.app when an episode loads in the player or you open its transcript or chapters. Nothing that identifies you is sent. Ultra accounts only.",
                                               comment: "Data-transparency row detail: Ultra's transcript and chapter files are plain files downloaded from the host cdn.yourpods.app when an episode loads in the player (a play or resume, or the restored episode at launch) or the listener opens its transcript or chapters, and the request carries nothing that identifies the listener. Keep 'cdn.yourpods.app' exactly as written in every language. Must keep the closing sentence 'Ultra accounts only.'"))
                            dataRow(
                                icon: "checkmark.circle",
                                label: String(localized: "ultra.privacy.finished.label", defaultValue: "Moments and topics you finish",
                                              comment: "Data-transparency row title: Ultra moments and topics the listener plays to the end."),
                                detail: String(localized: "ultra.privacy.finished.detail", defaultValue: "Which Ultra moments and topics you played to the end, or kept listening from, so they show as done on your other devices. Ultra accounts only.",
                                               comment: "Data-transparency row detail: what is sent when a moment or topic is played to its end, or when the listener chooses to keep listening from it. Must keep the closing sentence 'Ultra accounts only.'"))
                            // Not for an Ultra-only account: its clip rows never leave the device (`ultraDisclosure`).
                            if ultra.upNextRow {
                                dataRow(
                                    icon: "text.badge.plus",
                                    label: String(localized: "ultra.privacy.upNext.label", defaultValue: "Moments and topics in Up Next",
                                                  comment: "Data-transparency row title: Ultra moments and topics that are in the listener's Up Next."),
                                    detail: String(localized: "ultra.privacy.upNext.detail", defaultValue: "Which Ultra moments and topics are in your Up Next, and where, so it matches on your other devices. Ultra accounts only.",
                                                   comment: "Data-transparency row detail: what is sent when Ultra moments and topics are in the Up Next queue, which the server stores to match other devices. Must keep the closing sentence 'Ultra accounts only.'"))
                            }
                            dataRow(
                                icon: "square.and.arrow.up",
                                label: String(localized: "ultra.privacy.share.label", defaultValue: "Moments and topics you share",
                                              comment: "Data-transparency row title: Ultra moments and topics the listener shares as a link."),
                                detail: String(localized: "ultra.privacy.share.detail", defaultValue: "The moment or topic you share, so its link opens at the right place. Ultra accounts only.",
                                               comment: "Data-transparency row detail: what is sent when the listener shares a moment or topic, so the link opens at the right place. Must keep the closing sentence 'Ultra accounts only.'"))
                            dataRow(
                                icon: "sparkles",
                                label: String(localized: "ultra.privacy.enhancedShare.label", defaultValue: "Episodes you share with Enhanced share",
                                              comment: "Data-transparency row title: episodes the listener shares with the 'Enhanced share' item, whose link's page also shows what Ultra made. 'Enhanced share' is that menu item's name."),
                                detail: String(localized: "ultra.privacy.enhancedShare.detail", defaultValue: "The episode you share and that your account shared it, so the link's page can show what Ultra made and the share counts toward this month's limit. Ultra accounts only.",
                                               comment: "Data-transparency row detail: what is sent and kept when the listener uses the 'Enhanced share' item: the episode, and that their account shared it, so the link's page can show Ultra's results and the share counts toward the monthly limit of enhanced shares. Must keep the closing sentence 'Ultra accounts only.'"))
                            // Not for an Ultra-only account, as the used row above.
                            if ultra.lookupOnOpenRows {
                                dataRow(
                                    icon: "arrow.clockwise.circle",
                                    label: String(localized: "ultra.privacy.followed.label", defaultValue: "Podcasts you set to automatic",
                                                  comment: "Data-transparency row title: the podcasts the listener sets to automatic processing with Ultra."),
                                    detail: String(localized: "ultra.privacy.followed.detail", defaultValue: "The podcast's feed address, when you open the podcast or its settings with Ultra on, and when you turn automatic processing on or off for it. Ultra accounts only.",
                                                   comment: "Data-transparency row detail: what is sent about a podcast set to automatic processing. The feed address is sent when the listener opens the podcast or its settings with Ultra on (the chip on the podcast's page and the settings both read whether it is set to automatic), and when they turn automatic processing on or off for it. Must keep the closing sentence 'Ultra accounts only.'"))
                            }
                            // Only with Ultra on while the session says ratings are open: a ratings disclosure is never
                            // shown while they are closed, nor to an account that cannot rate (`ultraDisclosure`).
                            if ultra.ratings {
                                dataRow(
                                    icon: "hand.thumbsup",
                                    label: String(localized: "ultra.privacy.ratings.label", defaultValue: "Ratings you give Ultra",
                                                  comment: "Data-transparency row title: the thumbs up or down the listener gives a section made by Ultra, with its optional written reason."),
                                    detail: String(localized: "ultra.privacy.ratings.detail", defaultValue: "Your thumbs up or down on an Ultra summary, topics, moments, chapters or transcript, and your reason if you write one. It is sent with the episode it is about, your app's language and the language the text was shown in. Reasons are kept for 12 months and read to improve Ultra. Ultra accounts only.",
                                                   comment: "Data-transparency row detail: what is sent when the listener rates a section made by Ultra (its summary, topics, moments, chapters or transcript) with a thumbs up or down, plus the reason they may write. It goes with the episode, the app's language and the language the text was shown in (a translation can be on screen). Written reasons are kept 12 months and read to improve Ultra. Keep the number 12. Must keep the closing sentence 'Ultra accounts only.'"))
                            }
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                
                VStack(alignment: .leading, spacing: 8) {
                    Label("No tracking. Ever.", systemImage: "hand.raised.slash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    
                    Text(String(localized: "privacy.purchases.noTracking", defaultValue: "We do not collect listening analytics, advertising identifiers or advertising tracking data. Purchase reporting is described below."))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                // Outside the data rows above (they are one accessibility group of what the account collects): nothing here is
                // collected by YourPods, and it is drawn in the same words in the two sections before this one.
                Text(String(localized: "privacy.transcripts.body", defaultValue: "When YourPods generates a transcript from a downloaded episode, it is made and kept on your device and is not sent anywhere. The transcript a podcast's publisher provides is fetched from the publisher when you open it and when you download an episode that has one. The P3 setting skips only the fetch made at download.",
                            comment: "Data-transparency note, drawn once in each of the three account sections, and true in every sync mode. First sentence: a transcript the app generates itself from a downloaded episode is made and kept on the listener's own device and is never sent anywhere. Second: the transcript a podcast's publisher (the maker of the podcast) provides is fetched from the publisher when the listener opens it and when they download an episode that has one. Third: the P3 setting skips only the fetch made at download, not the one made on opening. Use the app's existing wording for the P3 setting (the global P3 setting). Keep 'P3' exactly as written in every language. Never describe P3 as blocking ads."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } header: {
                Text("With a YourPods Sync Account")
            }
            
            Section {
                Text(LocalizedStringResource("topShows.privacy.detail",
                                             defaultValue: "Top Shows requests go directly to Apple. Apple receives your IP address, the chart’s market, and public show IDs. When you preview a show, YourPods fetches its feed from the publisher.",
                                             comment: "Data Transparency explanation of the data sent to Apple while browsing charts and of the publisher feed request for a preview."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } header: {
                Text(LocalizedStringResource("topShows.privacy.title", defaultValue: "Apple Podcasts charts",
                                             comment: "Data Transparency section heading for Apple Podcasts Top Shows."))
            }

            // MARK: - Purchases (account-free Mac Unlock and signed-in Pro)
            Section {
                // For every listener, in no `if`: a purchase made in the app is handled by Apple, which holds the billing details.
                Text(UltraChoiceCopy.privacyPurchasesApple)
                Text(String(localized: "privacy.purchases.identity", defaultValue: "RevenueCat validates purchases using an anonymous purchase identity when you have no account. When you're signed in to YourPods, purchases can be associated with your account."))
                Text(String(localized: "privacy.purchases.receipt", defaultValue: "Receipt and transaction data can include other YourPods purchases, not just Mac Extras. RevenueCat uses this data to validate access and provide purchase reporting. No listening analytics or advertising tracking is collected."))
                    .foregroundStyle(.secondary)
            } header: {
                Text(String(localized: "privacy.purchases.title", defaultValue: "Purchase validation"))
            }

            // MARK: - Importing podcasts
            Section {
                Text(String(localized: "privacy.import.apple", defaultValue: "When you import from Apple Podcasts, YourPods asks Apple's public catalog where to find each podcast, and sends it only the podcast's Apple Podcasts number."))
            } header: {
                Text(String(localized: "privacy.import.title", defaultValue: "Importing podcasts"))
            }

            // MARK: - What's New and news: for everyone, since a listener with no account can turn it on
            Section {
                Text(String(localized: "privacy.whatsNew.detail",
                            defaultValue: "With a YourPods account, or with News from YourPods turned on, the app downloads two public files from yourpods.app about once a day while it is open. The request carries no account identifier, device identifier or cookie. As with any download, the website sees your IP address and the app's name and platform.",
                            comment: "PROVISIONAL wording: the meaning is fixed, but the English may be replaced by the YourPods website's approved privacy sentence. Data-transparency section text: with a YourPods account, or with the 'News from YourPods' switch in Settings turned on, the app downloads two public files (What's New and news) from the YourPods website about once a day (a failed try is retried sooner, so never 'at most') while the app is open; the request carries no account identifier, device identifier or cookie (name all three); like any download, the website sees the IP address and the app's name and platform. Never write 'anonymous' or 'nothing that identifies you'. Keep the web address exactly as written. Quote 'News from YourPods' with the same translation as that switch. Three full sentences."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } header: {
                Text(String(localized: "privacy.whatsNew.label", defaultValue: "What's New and news",
                            comment: "Data-transparency section heading: the two public files YourPods downloads from its website, What's New and news. Use the same words as the 'What's New' and 'News' headings of the card on Home, joined by 'and'. A short heading, no full stop."))
            }

            // MARK: - Firebase
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Account authentication uses Firebase Auth, which stores your email and a user ID. Firebase Auth may collect minimal diagnostic data required for service operation. No analytics or tracking data is collected through Firebase.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Authentication")
            }
            
            // MARK: - Legal
            Section {
                Link(destination: AppURLs.termsOfService) {
                    Label("Terms of Service", systemImage: "doc.text")
                }
                
                Link(destination: AppURLs.privacyPolicy) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
            } header: {
                Text("Full Details")
            }
        }
        #if os(macOS)
        // The Mac's default Form style is columns: no inset, and every line clipped to one row.
        .formStyle(.grouped)
        #endif
        .miniPlayerScrollInset()
        .navigationTitle("Your Data & Privacy")
        #if os(iOS)
        .inlineNavigationBarTitle()
        #endif
    }
    
    private func dataRow(icon: String, label: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(.purple)
                .frame(width: 20)
                .accessibilityHidden(true)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "a11y.dataTransparency.row",
                                   defaultValue: "\(label): \(detail)",
                                   comment: "VoiceOver label for a row describing what data the app stores. Argument 1 is the kind of data, 2 what is done with it."))
    }
}
