import XCTest

/// Guards `.accessibilityLabel`, `.accessibilityAction(named:)`,
/// `.accessibilityValue` and `.accessibilityHint` against non-literal
/// `String` arguments in allowlisted files.
///
/// All four mark their `StringProtocol` overload `@_disfavoredOverload`, so a
/// literal — or an interpolated literal, or an all-literal ternary — binds
/// `LocalizedStringKey` and lands in the catalog. A computed property, a
/// helper call, a `{…}()` closure, or a ternary mixing a literal with a
/// `String` variable silently binds `String` instead: it compiles, it renders,
/// VoiceOver reads it, and it is never translated in any language.
///
/// A helper that itself returns `String(localized:)` is fine — the string is
/// extracted at the helper. `approvedProducers` lists those, scoped per
/// repo-relative path so a generic name like `accessibilityLabel` cannot wave
/// through an unrelated variable in another view.
///
/// Adding a name to `approvedProducers` is a promise that its body goes
/// through `String(localized:)`. That promise is the guard's whole weak point,
/// so keep the list short and read the body before adding to it.
final class LocalizationAccessibilityGuardTests: XCTestCase {

    /// Expressions known to return an already-localized `String`.
    ///
    /// `"*"` applies everywhere; every other key is a **repo-relative path**,
    /// not a file name. `YourPodsWatch/PlayerView.swift` and
    /// `YourPods/YourPods/Views/PlayerView.swift` are different files with
    /// the same name, and scoping by name would let an approval granted to
    /// one silently cover the other.
    private static let approvedProducers: [String: [String]] = [
        "*": [
            "EpisodeAccessibility.",
            "DurationFormatting.",
            "PlayerManager.formatProgress",
            "EpisodeDownloadHelper.accessibilityActionName",
            // Sibling of the line above, and the same promise: its body returns
            // `EpisodePlayHelper.playLabel`, which is three `String(localized:)`
            // branches and nothing else.
            "EpisodePlayHelper.accessibilityActionName",
            // Every branch of these is String(localized:) or a join of such (podcast import).
            "ImportAccessibility.",
            "ImportStrings.",
            // The Get started card's strings: every member of `GetStartedCopy` is `String(localized:)`, a switch or `if` of such,
            // `ImportStrings.importFromAnotherApp` (approved above) or `UltraPageCopy.openUltra` (itself one `String(localized:)`). Bodies read.
            "GetStartedCopy.",
            // The What's New card's words: every member of `WhatsNewCopy` is one `String(localized:)` or a switch of such; a file's title comes in only as
            // an interpolated argument. Body read.
            "WhatsNewCopy.",
            // The "Listen everywhere" sheet's words: every string member of `EverywhereRows` is `String(localized:)` or a switch or `if`
            // of such (`closingLine`, `visualLabel`, `welcomeLine`, `platformsHint`). The rows' `name`s for Apple Watch, CarPlay, iPad
            // and iPhone are verbatim product names. Bodies read.
            "EverywhereRows.",
            // The Add Podcasts link row's hint: every member of `SearchLinkCopy` is `String(localized:)` or an `if` of such.
            // Body read.
            "SearchLinkCopy.",
            // The Follow button on search results and Top Shows cards: every member of `FollowCopy` is `String(localized:)`,
            // a switch of such, or `ImportStrings.reason(.needsPassword)` (approved above). Body read.
            "FollowCopy.",
            "String(localized:",
        ],
        // The icon picker's VoiceOver names. Promise checked by reading the body:
        // `accessibilityLabel(forIcon:)` is a switch whose every branch returns
        // `String(localized:)`, plus a final fallback that returns the raw SF Symbol
        // name for an icon added to `iconOptions` without a matching case — deliberately
        // unlocalized, because a symbol name read aloud is already the failure case and
        // inventing a translation for it would hide that a case is missing.
        // The follow switch's spoken value: `UltraPageCopy.followValue` returns `String(localized:)` in the busy and unavailable
        // branches and `SettingStateAccessibility.value(isOn:)` (itself two `String(localized:)`) in the others. Read the body.
        "YourPods/YourPods/Views/Ultra/UltraFollowControl.swift": [
            "UltraPageCopy.followValue(",
        ],
        // The auto chip's label and hint: `UltraPageCopy.chipLabel` is a switch whose every branch is one `String(localized:)`, and
        // `chipHint` is one `String(localized:)`. Read the bodies.
        "YourPods/YourPods/Views/Ultra/UltraAutoChip.swift": [
            "UltraPageCopy.chipLabel(",
            "UltraPageCopy.chipHint",
        ],
        // The mark's own VoiceOver label: `UltraMark.spoken` is a switch whose two branches are one `String(localized:)` each.
        // The banner's Open hint: `UltraPageCopy.noticeOpenHint` is one `String(localized:)`. Read the body.
        "YourPods/YourPods/Views/Ultra/UltraNoticeBanner.swift": [
            "UltraPageCopy.noticeOpenHint",
        ],
        "YourPods/YourPods/Views/Ultra/UltraMark.swift": [
            "Self.spoken(",
        ],
        // The thumbs' label and hint: `UltraRatingCopy.label` and `UltraRatingCopy.hint` are switches whose every branch is one
        // `String(localized:)`. Read the bodies.
        "YourPods/YourPods/Views/Ultra/UltraRatingRow.swift": [
            "UltraRatingCopy.label(",
            "UltraRatingCopy.hint(",
            // The reason field's label and its counter as VoiceOver reads it: each one `String(localized:)`.
            "UltraRatingCopy.reasonLabel(",
            "UltraRatingCopy.counterSpoken(",
        ],
        // The ULTRA badge's spoken name and tooltip: `UltraPageCopy.name` is one `String(localized:)` (the product's name, the same in
        // every language). Read the body.
        "YourPods/YourPods/Views/Ultra/UltraBadge.swift": [
            "UltraPageCopy.name",
        ],
        "YourPods/YourPods/Views/ManageGroupsView.swift": [
            "Self.accessibilityLabel(forIcon:",
            // `.help(Self.accessibilityLabel(forIcon: icon))` also contains `.accessibilityLabel(` inside the helper's name. The scanner takes the first match on the line and reads the inner call's argument, `forIcon: icon`. Same promise as above: the helper body is a switch of String(localized:) plus the documented raw-name fallback.
            "forIcon:",
        ],
        // A credited person's chip label. Promise checked by reading the body:
        // `FeedPersonsDisplay.accessibilityLabel(_:)` returns `String(localized: "a11y.person.withRole", …)` for a person with a role, and
        // the person's name for one without. The no-role branch is deliberate feed data, never translated (like `ManageGroupsView`'s
        // documented raw-name fallback). Approved by this one member, never the `FeedPersonsDisplay.` prefix.
        "YourPods/YourPods/Views/Components/FeedPersonsView.swift": ["FeedPersonsDisplay.accessibilityLabel("],
        "YourPods/YourPods/Views/Components/AddEditNoteSheet.swift": ["Self.colorLabel("],
        // The Subscribe button's hint. Promise checked by reading the body: `ProSheetCopy.subscribeHint` returns "" (which
        // VoiceOver skips) or one `String(localized:)` of an existing catalog key.
        "YourPods/YourPods/Views/ProPaywallView.swift": ["ProSheetCopy.subscribeHint("],
        "YourPods/YourPods/Views/EpisodeActivityView.swift": ["rowAccessibilityLabel"],
        // The mini player's AirPlay picker tooltip. Promise checked by reading the body:
        // `RoutePickerView.voiceOverLabel` is one `String(localized: "a11y.nowPlaying.audioOutput", …)`.
        "YourPods/YourPods/Views/Components/NowPlayingBar.swift": ["RoutePickerView.voiceOverLabel"],
        // The two places a clip share lands. Promise checked by reading the body:
        // `ClipCopy` (ClipPlaybackBanner.swift) has two members, each a single
        // `String(localized:)` with the timestamps interpolated into its defaultValue.
        // A favorite whose Episode is gone. Both bodies read before
        // approving: the label is one of two `String(localized:)` keys (with and without
        // a show name); the hint is one `String(localized:)`, or "" when there is nothing
        // to play.
        "YourPods/YourPods/Views/Components/StoredFavoriteRow.swift": [
            "Self.accessibilityLabel(for:", "Self.accessibilityHint(canPlay:",
        ],
        "YourPods/YourPods/Views/SharedEpisodePreviewSheet.swift": ["ClipCopy.playClipAccessibilityLabel("],
        // The Ultra results. Construct-scoped: each producer is approved by name in the one file that uses it, never by the
        // `UltraResultsCopy.` prefix, so a new member of that enum feeding a label needs its own row. Promise checked by reading the
        // bodies: `played` and `progressLabel` are one `String(localized:)` each (`progressLabel` a switch whose every arm is one);
        // `rowLabel` and `hearWholeLabel` wrap such strings in the `ultra.a11y.verbTitle` format or return `hearWholeTopic`.
        // The run banner's Stop: `stopLabel` and `stopHint` are one `String(localized:)` each.
        "YourPods/YourPods/Views/Ultra/UltraRunViews.swift": [
            "UltraResultsCopy.rowLabel(", "UltraResultsCopy.progressLabel(", "UltraResultsCopy.stopLabel", "UltraResultsCopy.stopHint",
        ],
        // The full player's Previous and Next while a run owns it. Both are switches whose every arm is one `String(localized:)` or
        // `UltraPageCopy.stopTopic` / `stopMoment` (each itself one `String(localized:)`). Bodies read.
        "YourPods/YourPods/Views/PlayerView.swift": [
            "UltraResultsCopy.previousControlLabel(", "UltraResultsCopy.nextControlLabel(",
        ],
        // The clip section of an Up Next clip's episode sheet: its button is named by `rowLabel`, which wraps `String(localized:)`
        // strings in the `ultra.a11y.verbTitle` format, as the run views' row above already states. Body read.
        "YourPods/YourPods/Views/Ultra/UpNextClipCardSection.swift": ["UltraResultsCopy.rowLabel("],
        // The Share menu's Enhanced share item: its hint wraps `String(localized: "share.enhanced.hint")`. Body read.
        "YourPods/YourPods/Views/Ultra/EnhancedShareMenuItem.swift": ["EnhancedShareCopy.hint"],
        "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift": ["UltraResultsCopy.played"],
        "YourPods/YourPods/Views/Ultra/UltraMomentsView.swift": ["UltraResultsCopy.played", "UltraResultsCopy.hearWholeLabel("],
        // The key points' source card: its whole-topic button is named as on the moments row. Promise checked by reading the
        // body: `hearWholeLabel` returns `hearWholeTopic` or wraps a `String(localized:)` verb in the `ultra.a11y.verbTitle` format.
        "YourPods/YourPods/Views/Ultra/UltraKeyPointsView.swift": ["UltraResultsCopy.hearWholeLabel("],
        // The chapters section's claims toggle: its VoiceOver name is `chapterClaimsLabel`. Promise checked by reading the body: it is
        // one `String(localized:)` over `chapterClaims`, itself one `String(localized:)`.
        "YourPods/YourPods/Views/Ultra/UltraChaptersSection.swift": ["UltraResultsCopy.chapterClaimsLabel("],
        // The Topics section of Settings: the name and the hint of each of its two switches. Promise checked by reading
        // the bodies: each is one `String(localized:)`, and the same member feeds the visible caption.
        "YourPods/YourPods/Views/Ultra/UltraTopicSettingsSection.swift": [
            "Self.noteTitle", "Self.noteHint", "Self.soundTitle", "Self.soundHint",
        ],
        // The unlock card: the card is named by its state's title and its buttons hint "Uses part of your allowance".
        // Promise checked by reading the bodies: `heading(for:)` is a switch whose every arm returns one `String(localized:)` member (or
        // "" for the state that draws nothing), and `cost` is one `String(localized:)`.
        // A free unlock's buttons hint "Uses none of your allowance": `freeHint` is one `String(localized:)`. Body read. The card picks
        // between the two hints with an if/else of two modifiers, never a ternary (the matcher is a prefix test on the whole argument).
        "YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift": ["UltraCardCopy.heading(for:", "UltraCardCopy.cost", "UltraCardCopy.freeHint"],
        // The free example card's About button: its hint and Mac tooltip, and the title text it names. Promise checked by
        // reading the bodies in UltraShowcaseCopy.swift: `aboutHint`, `about` and `heading` are one `String(localized:)` each. Never the
        // `UltraShowcaseCopy.` prefix: `lines(…)` returns the card's sentences and feeds `Text`, not a modifier.
        "YourPods/YourPods/Views/Ultra/UltraShowcaseCard.swift": [
            "UltraShowcaseCopy.aboutHint", "UltraShowcaseCopy.about", "UltraShowcaseCopy.heading",
        ],
        // The unlock switch of Settings: the name and the hint of its one switch. Promise checked by reading the bodies: each is one
        // `String(localized:)`, and the same member feeds the visible title and the footer.
        "YourPods/YourPods/Views/Ultra/UltraUnlockSettingsSection.swift": ["Self.title", "Self.hint"],
        // The plan line of Settings (Ultra in-app purchase): the one spoken label of its lines, in this one file. Promise checked by
        // reading the body: `UltraPlanCopy.accessibilityLabel(` joins `String(localized:)` of each line's `LocalizedStringResource`, and is
        // "" when there is no line.
        "YourPods/YourPods/Views/Ultra/UltraPlanLine.swift": ["UltraPlanCopy.accessibilityLabel("],
        // The Subscribe button of the Ultra offer sheet (Ultra in-app purchase): its one spoken label, in this one file. Promise
        // checked by reading the body: `UltraOfferCopy.buyAccessibilityLabel(` is `String(localized:)` of `buyLabel(price:plan:locale:)`
        // (the `ultra.offer.buy.a11y` key, or `ultra.offer.buy.a11y.yearly` for the yearly plan, price interpolated) or, with no price,
        // `String(localized:)` of the button's own title.
        "YourPods/YourPods/Views/Ultra/UltraOfferSection.swift": ["UltraOfferCopy.buyAccessibilityLabel("],
        // The Get Ultra button on the YourPods card (Choose Pro or Ultra): its spoken label and its Voice Control name, in this one file.
        // `UltraOfferCopy.buyAccessibilityLabel(` is the promise of the row above, but the card only draws the tier with a price, so here it
        // is always `String(localized:)` of `buyLabel(price:locale:)` ("Subscribe to YourPods Ultra, <price> per month"); the no-price
        // branch (the Subscribe button's own title, not "Get Ultra") is never reached from this file. That label does not contain the
        // visible "Get Ultra", so `.accessibilityInputLabels` adds it: `[Text(PlanChoiceCopy.getUltra)]` is a `[Text]`, which localizes its
        // own resource, never the `[StringProtocol]` overload. Bodies read.
        "YourPods/YourPods/Views/SyncSetup/YourPodsCardScreen.swift": [
            "UltraOfferCopy.buyAccessibilityLabel(", "[Text(PlanChoiceCopy.getUltra)]",
        ],
        // The Get Ultra button on the plan screen's Ultra card (Choose Pro or Ultra): the same two promises as the YourPods card's
        // row above. The card always has a price for the plan it shows (the monthly price, or the yearly one when the yearly plan is
        // offered), so `UltraOfferCopy.buyAccessibilityLabel(price:plan:)` is always `String(localized:)` of `buyLabel(price:plan:locale:)`
        // (the `ultra.offer.buy.a11y` or `ultra.offer.buy.a11y.yearly` key); `[Text(PlanChoiceCopy.getUltra)]` is a `[Text]` that localizes
        // its own resource. The needs-account hint is `String(localized:)`, approved everywhere. Bodies read.
        "YourPods/YourPods/Views/Ultra/UltraPlanCard.swift": [
            "UltraOfferCopy.buyAccessibilityLabel(", "[Text(PlanChoiceCopy.getUltra)]",
        ],
        // The Ultra plan choice's rows (yearly plan): each row's one spoken label, in this one file. Construct-scoped to
        // that member, never the `UltraPlanPicker.` prefix. Promise checked by reading the body: `rowLabel(for:monthlyPrice:yearly:locale:)`
        // joins, with ", ", `String(localized:)` of the plan's name (`UltraOfferCopy.planName`), its price line (`UltraOfferCopy.price`) and,
        // on the yearly row, its saving (`UltraOfferCopy.saving`), each one `LocalizedStringResource` with the App Store's own price or the
        // locale-formatted percent interpolated. The group's name is `String(localized:)`, approved everywhere.
        "YourPods/YourPods/Views/Ultra/UltraPlanPicker.swift": ["Self.rowLabel("],
        // The sponsors block's names line (Ultra "Sponsors heard in this episode"): its one spoken label, in this one file. Unlike the rows
        // above this is NOT `String(localized:)`: `UltraSponsorsLayout.spoken(` is `names.formatted(.list(type: .and).locale(locale))`,
        // Foundation's list format for the listener's locale ("A, B, and C"; de "A, B und C"), over sponsor names that are data and never
        // translated (the same case as `FeedPersonsDisplay.accessibilityLabel(`'s no-role branch). No catalog copy is involved, so there
        // is nothing to extract. Approved as that one member in this one file, never the `UltraSponsorsLayout.` prefix. Body read.
        "YourPods/YourPods/Views/Ultra/UltraSponsorsSection.swift": ["UltraSponsorsLayout.spoken("],
        // The allowance ring's switch in Settings: its name and hint. Bodies read in UltraGaugeCopy.swift: each is one
        // `String(localized:)`, and the same members feed the visible title and footer.
        "YourPods/YourPods/Views/Ultra/UltraGaugeSettingsSection.swift": ["UltraGaugeCopy.settingsTitle", "UltraGaugeCopy.settingsHint"],
        // The allowance ring: its name, Mac tooltip, value and hint, and the popover's hint. Bodies read in
        // UltraGaugeCopy.swift: `accessibilityLabel(_:)` and `openHint` are one `String(localized:)` each; `renewalValue(_:)` is
        // `UltraPageCopy.refill` (one `String(localized:)`) or "" when there is no date.
        "YourPods/YourPods/Views/Ultra/UltraGaugeViews.swift": [
            "UltraGaugeCopy.accessibilityLabel(", "UltraGaugeCopy.renewalValue(", "UltraGaugeCopy.openHint",
            // `.macTooltip(UltraGaugeCopy.accessibilityLabel(percent))` also contains `.accessibilityLabel(` inside the helper's name. The
            // scanner takes the first match on the line and reads the inner call's argument, `percent`. It is the whole-percent `Int` the
            // ring binds from the share, never text (the same promise as above, and the same shape as `ManageGroupsView`'s `forIcon:`).
            "percent",
        ],
        // The episode map's one VoiceOver label and its Mac tooltip. The picture only reads `text.label`, and
        // `UltraEpisodeMapText` (same file) assigns it exactly once, from `UltraEpisodeMapCopy.label(`, whose body is one
        // `String(localized:)`. Body read. Approved as `text.label` alone, in this one file: not by the `UltraEpisodeMapCopy.` prefix,
        // so `sentence`, `total` or a new member feeding a label needs its own row, and not in any other view.
        // `UltraSurfaceWiringTests.test_theMap_isOneImage_namedByItsText_withAMacTooltip` pins that single assignment.
        "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift": ["text.label"],
        // The episode strip's one long label: `UltraStripText` (same file) assigns `text.accessibility` exactly once, from
        // `UltraEpisodeMapCopy.stripAccessibilityLabel(`, whose body is one `String(localized:)` per kind. Body read. Approved as
        // `text.accessibility` alone, in this one file: not by the `UltraEpisodeMapCopy.` prefix, so another member still fails.
        // The wiring test pins the single assignment.
        "YourPods/YourPods/Views/Ultra/UltraEpisodeStrip.swift": ["text.accessibility"],
        // `PlayFromCopy.accessibilityLabel(` (Play from): the one member the episode page passes to an accessibility
        // modifier for the Play from button, in this one file, never the `PlayFromCopy.` prefix. Body read in PlayFrom.swift: it is
        // one `String(localized: "a11y.playFrom", …)` around `PlayFromCopy.spokenPosition`, which is built from `DurationFormatting.spoken`.
        "YourPods/YourPods/Views/EpisodeDetailSheet.swift": ["ClipCopy.playClipAccessibilityLabel(", "PlayFromCopy.accessibilityLabel("],
        // The Translate bar's VoiceOver names. Construct-scoped: the two members the bar passes to an accessibility
        // modifier, in this one file, never the `TranslationCopy.` prefix. Bodies read in TranslationCopy.swift: `translateHint(_:)` is
        // one `String(localized:)` with the language name interpolated, and `options` is one `String(localized:)`, which the Mac tooltip
        // repeats. `TranslationCopy.languageName(` is not approved: it is a system string from `Locale`, not the catalog, and the bar
        // passes it only inside the hint's argument, which the matcher (a prefix test on the whole argument) does not examine.
        "YourPods/YourPods/Views/Translation/TranslationBar.swift": ["TranslationCopy.translateHint(", "TranslationCopy.options"],
        // Settings › Translation: the two hints the section passes to `.accessibilityHint`, in this one file, never
        // the `TranslationCopy.` prefix. Bodies read in TranslationCopy.swift: `translateIntoHint` and `alwaysTranslateHint` are each one
        // `String(localized:)`, a complete spoken sentence. `TranslationCopy.languageName(` is not approved (a system string from
        // `Locale`, not the catalog; the picker's rows are `Text`, which needs no row), nor is `settingsFooter` (shown as `Text`).
        "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift": ["TranslationCopy.translateIntoHint", "TranslationCopy.alwaysTranslateHint"],
        // Was `Self.rowAccessibilityLabel(` until the Downloads rows became the
        // shared `EpisodeRow`, whose label comes from the globally-approved
        // `EpisodeAccessibility.` producer. What is left needing an approval is
        // the orphaned-files row, and its body is one `String(localized:)`.
        "YourPods/YourPods/Views/DownloadsView.swift": ["Self.orphanedAccessibilityLabel("],
        // Body is two `String(localized:)` calls — a singular and a plural key,
        // because VoiceOver read "1 episodes selected" from a single
        // interpolated string.
        "YourPods/YourPods/Views/PodcastDetailView.swift": ["Self.selectionCountLabel("],
        // QuickActionButton (with its actionCardLabel producer) moved out of
        // HomeView.swift in a refactor — see RecentlyUpdatedSection's own doc
        // comment for why.
        "YourPods/YourPods/Views/Home/QuickActionsSection.swift": ["Self.actionCardLabel("],
        // Home's allowance section: its one button's hint. Body read in UltraGaugeCopy.swift: `openHint` is one
        // `String(localized:)`. The button's spoken name is its own text, so it has no label override.
        "YourPods/YourPods/Views/Home/UltraHomeAllowanceSection.swift": ["UltraGaugeCopy.openHint"],
        // `TranscriptDeviceCopy.searchQueryHint(` is the Library menu's "Transcript Search" item's hint, the same one the reader's Tools menu
        // gives it. Construct-scoped to that one member, not the `TranscriptDeviceCopy.` prefix. Body read in Models/TranscriptDeviceCopy.swift:
        // a switch over the device whose every arm is one `String(localized:)`; table-tested in TranscriptDeviceCopyTests.
        "YourPods/YourPods/Views/LibraryView.swift": ["searchResultAccessibilityLabel", "TranscriptDeviceCopy.searchQueryHint("],
        // NotesRowAccessibility.value joins the note's colour (both platforms: colorName(of:) returns AddEditNoteSheet.colorLabel(for:), five
        // String(localized: "a11y.note.color.*") keys, or "" for a note with no colour) with one of two String(localized:) sync states.
        // Body read before approving: no other branch exists.
        "YourPods/YourPods/Views/NotesView.swift": ["message", "NotesRowAccessibility.value("],
        // Body is two `String(localized:)` calls — an "Off" key and a value key that wraps
        // `DurationFormatting.spoken`, so VoiceOver reads "one minute left" rather than the
        // stepper row's "1m". Two keys rather than one because zero is not a small duration
        // here, it is the rule being switched off.
        "YourPods/YourPods/Views/SettingsView.swift": ["Self.completionRemainingSpokenValue(", "SettingStateAccessibility.value("],
        // `SettingStateAccessibility.value(` is the spoken state of the Voice Boost and Normalize Loudness switches (the row
        // above) and pickers (this row). Promise checked by reading the body (Utils/SettingStateAccessibility.swift): every
        // arm is one `String(localized:)`, "On", "Off" and "Global Setting", the picker rows' own words.
        "YourPods/YourPods/Views/Components/PodcastSettingsSheet.swift": ["SettingStateAccessibility.value("],
        "YourPods/YourPods/Views/ProStatsView.swift": ["dailyTrendAccessibilityLabel"],
        // Every one of these is a ternary whose both arms are String(localized:) —
        // read before approving, as this list's doc comment requires. They are
        // named helpers rather than inline ternaries precisely so this guard can
        // see the localization: the scan is line-based, and a multi-line ternary
        // in a modifier chain hides its arms from it.
        "YourPods/YourPods/Views/Settings/LayoutEditorList.swift": [
            "Self.rowLabel(", "Self.rowHint(", "Self.toggleActionTitle(", "Self.removeTitle",
        ],
        // Extensions on SyncConflict in the same file. Each body is a switch over
        // ConflictSideDisplay whose every arm returns String(localized:) — the sentence
        // has to change shape when the server side is "played" rather than a timestamp,
        // which an interpolated literal cannot express.
        "YourPods/YourPods/Views/SyncConflictSheet.swift": [
            "conflict.positionsAccessibilityLabel",
            "conflict.useDeviceAccessibilityLabel",
            "conflict.useServerAccessibilityLabel",
            "conflict.useServerAccessibilityHint",
        ],
        // Framework producers resolve only through KitLocalization's anchored bundle.
        // Duration/title values are read-only listener content, not UI copy.
        "YourPodsMenuBarKit/Panel/PanelView.swift": [
            "KitLocalization.", "context.accessibilityLabel", "context.accessibilityHint",
            "card.remaining", "row.showName", "SkipInterval.label(",
        ],
        "YourPodsMenuBarKit/Settings/BarPreview.swift": [
            "KitLocalization.", "state.status.accessibilityDescription",
        ],
        "YourPods/YourPods/Mac/MenuBarSettingsView.swift": ["preset.summary"],
        // The four `TranscriptDeviceCopy` members this view passes to an accessibility modifier, and no others (construct-scoped, not the
        // `TranscriptDeviceCopy.` prefix). Bodies read in Models/TranscriptDeviceCopy.swift: each is a switch over the device whose every
        // arm is one `String(localized:)`; table-tested in TranscriptDeviceCopyTests. The generation progress row is in TranscriptListSheet.
        "YourPods/YourPods/Views/Transcription/TranscriptionSettingsView.swift": [
            "TranscriptDeviceCopy.preferGenerated(", "TranscriptDeviceCopy.preferGeneratedHint(",
            "TranscriptDeviceCopy.speechAvailable(", "TranscriptDeviceCopy.languageNote(",
        ],
        // Bodies read before approving: these two file-scoped helpers format only their
        // existing String(localized:) keys with episode/podcast/passage listener content.
        // Unselected transcript Text keeps its natural label and needs no raw-string waiver.
        "YourPods/YourPods/Views/Transcription/TranscriptLibrarySearchView.swift": [
            "Self.resultAccessibilityLabel(", "Self.selectedPassageAccessibilityLabel(",
            // The query field's hint: one `String(localized:)` per device (construct-scoped; table-tested in TranscriptDeviceCopyTests).
            "TranscriptDeviceCopy.searchQueryHint(",
        ],
        // The cue's VoiceOver label. Promise checked by reading the body: `cueAccessibilityLabel` is one of two `String(localized:)`
        // keys (with and without a speaker), formatted with the time, the speaker and the line's text.
        "YourPods/YourPods/Views/Components/TranscriptListSheet.swift": [
            "progress.localizedAccessibilityDescription", "Self.cueAccessibilityLabel(",
            // The Tools menu's Transcript Search hint: one `String(localized:)` per device (construct-scoped; table-tested in TranscriptDeviceCopyTests).
            "TranscriptDeviceCopy.searchQueryHint(",
        ],
        // A playlist row's one VoiceOver label and its hint. Construct-scoped: the two producers the row passes to an
        // accessibility modifier, in this one file. Bodies read in SavedListRow.swift: `savedListRowAccessibilityLabel` is one
        // `String(localized:)` for an unavailable row, `EpisodeAccessibility.clipRowLabel` for a topic or moment and
        // `EpisodeAccessibility.cardLabel` otherwise; `savedListRowAccessibilityHint` is "" or one `String(localized:)`.
        "YourPods/YourPods/Views/SavedLists/SavedListRow.swift": [
            "savedListRowAccessibilityLabel(", "savedListRowAccessibilityHint(",
        ],
        // The Ultra choice screen's options: the VoiceOver label and hint of each option button, in this one file. Construct-scoped
        // to the two members it passes, never a prefix. Promise checked by reading the bodies: `UltraChoiceLayout.make` builds every string
        // of an `Option` with `String(localized:)` of an `UltraChoiceCopy` member, so `title` is already localized, and `hint` is `lines`
        // (the same strings) joined with a space.
        "YourPods/YourPods/Views/Ultra/UltraChoiceScreen.swift": ["option.title", "option.hint"],
        "YourPodsWatch/PlayerView.swift": ["sleepTimerLabel"],
        "YourPodsWatch/WatchRecentlyUpdatedView.swift": ["accessibilityLabel(for:"],
    ]

    /// Every SwiftUI modifier whose `StringProtocol` overload is
    /// `@_disfavoredOverload`, and which therefore silently stops translating
    /// when handed a non-literal.
    ///
    /// The first two are the obvious ones. `.accessibilityValue` and
    /// `.accessibilityHint` were missing from the original list and are
    /// exactly as dangerous — VoiceOver reads a value and a hint aloud just
    /// as it reads a label. Their absence hid six live violations in files
    /// this guard already scanned, including the two `{ … }()` closures on
    /// the scrubbers that were putting an empty key into the catalog.
    ///
    /// A modifier missing from this list is a hole the guard cannot see.
    /// `test_everyAccessibilityModifierInUse_isClassified` pins it.
    static let markers = [
        ".accessibilityLabel(",
        ".accessibilityAction(named: ",
        ".accessibilityValue(",
        ".accessibilityHint(",
        // The Mac tooltip: `.help(_ text: S)` is `@_disfavoredOverload` for `StringProtocol` too.
        ".help(",
        ".macTooltip(",
        // Voice Control's names for a control. It has a `[StringProtocol]` overload, so a `String` array would not translate.
        ".accessibilityInputLabels(",
    ]

    private static let excludedFileName = "LocalizationAccessibilityGuardTests.swift"

    /// Roots and their floors, measured when this guard was written. A floor catches the
    /// failure mode where a root stops resolving and the scan reports clean —
    /// the trap this catches: the precedent scanner walks only two of the five
    /// roots, so a copy of it passes while every widget and watch string
    /// stays English.
    private static let roots: [(path: String, floor: Int)] = [
        ("YourPods/YourPods", 150),
        ("YourPodsWidgets", 5),
        ("YourPodsWatch", 10),
        ("YourPodsComplication", 2),
        ("YourPodsMenuBarKit", 20),
    ]

    /// Not `private`: `violations(in:path:)` is shared between the real
    /// file scan and the scanner self-checks, so both exercise the same
    /// decision logic. A test that re-derives its own copy of "what counts as
    /// a violation" drifts from the real scanner and keeps passing while the
    /// real one rots.
    struct Violation { let line: Int; let text: String }

    /// True when every branch of a ternary is a string literal.
    ///
    /// The binding rule: literals, interpolated literals, and **all-literal
    /// ternaries** bind `LocalizedStringKey` and extract correctly. Only a
    /// branch that is a `String` *variable* drops the whole expression onto
    /// the `@_disfavoredOverload` path. A scanner that flags every ternary
    /// reports a dozen false positives and gets switched off.
    static func isAllLiteralTernary(_ expr: String) -> Bool {
        var branches: [String] = []
        var current = ""
        var inString = false
        var escaped = false
        var seenQuestion = false

        for ch in expr {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" { current.append(ch); escaped = true; continue }
            if ch == "\"" { inString.toggle(); current.append(ch); continue }
            if !inString && ch == "?" {
                // Everything before a '?' is a condition, never a branch.
                // Resetting also discards a nested ternary's condition.
                seenQuestion = true
                current = ""
                continue
            }
            // A ':' before any '?' is a call label — isHidden(guid: x) — not
            // a branch separator.
            if !inString && ch == ":" && seenQuestion {
                branches.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                continue
            }
            current.append(ch)
        }
        branches.append(current.trimmingCharacters(in: .whitespaces))

        guard seenQuestion else { return false }
        return branches.allSatisfy { branch in
            var s = branch
            while s.hasPrefix("(") { s.removeFirst() }
            return s.hasPrefix("\"")
        }
    }

    /// The argument text after `marker`, joined across lines until its
    /// parentheses balance.
    ///
    /// SwiftUI modifiers wrap. `.accessibilityLabel(` routinely ends a line
    /// with its ternary on the next three, and a scanner reading one line at
    /// a time sees an empty argument, calls it non-literal, and reports a
    /// false positive on the most carefully formatted code in the file. That
    /// is how a guard gets switched off.
    static func argument(after marker: String, atLine index: Int, in lines: [String]) -> String? {
        guard let r = lines[index].range(of: marker) else { return nil }
        var arg = ""
        var depth = 1          // the marker itself contains the opening paren
        var inString = false
        var escaped = false
        var line = index

        while line < lines.count, line < index + 8 {
            let text = line == index ? String(lines[index][r.upperBound...]) : lines[line]
            for ch in text {
                if escaped { arg.append(ch); escaped = false; continue }
                if ch == "\\" { arg.append(ch); escaped = true; continue }
                if ch == "\"" { inString.toggle(); arg.append(ch); continue }
                if !inString, ch == "(" { depth += 1 }
                if !inString, ch == ")" {
                    depth -= 1
                    if depth == 0 { return arg.trimmingCharacters(in: .whitespaces) }
                }
                arg.append(ch)
            }
            arg.append(" ")    // the newline is a token separator
            line += 1
        }
        return arg.trimmingCharacters(in: .whitespaces)
    }

    /// A finding is an `.accessibilityLabel(` / `.accessibilityAction(named:`
    /// whose argument is neither a literal, an all-literal ternary, nor an
    /// approved localized producer.
    static func violations(in contents: String, path: String = "") -> [Violation] {
        var approved = approvedProducers["*"] ?? []
        approved += approvedProducers[path] ?? []

        var out: [Violation] = []
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"), !trimmed.hasPrefix("*"), !trimmed.hasPrefix("/*") else { continue }
            for marker in Self.markers {
                guard let arg = argument(after: marker, atLine: i, in: lines) else { continue }
                if arg.hasPrefix("\"") { continue }        // literal / interpolated literal
                if arg.hasPrefix("Text(\"") { continue }   // Text literal
                // An immediately-applied closure is never a literal, however
                // its last expression reads. `isAllLiteralTernary` discards
                // everything before each '?', so `{ let x = …; return x ? "A"
                // : "B" }()` looked like a two-literal ternary and was waved
                // through — which is how two live violations sat unreported.
                if arg.hasPrefix("{") { out.append(Violation(line: i + 1, text: trimmed)); continue }
                if isAllLiteralTernary(arg) { continue }   // every branch a literal
                // PlatformCompat forwards its typed key/StringProtocol parameters unchanged.
                // MacIconButtonGuardTests pins both overloads; callers are scanned as macTooltip.
                if marker == ".help(", path == "YourPods/YourPods/Utils/PlatformCompat.swift",
                   arg == "key" || arg == "text" { continue }
                if approved.contains(where: { arg.hasPrefix($0) }) { continue }
                out.append(Violation(line: i + 1, text: trimmed))
            }
        }
        return out
    }

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // …/YourPodsTests
        root.deleteLastPathComponent()   // repo root
        return root
    }

    /// Allowlist: only migrated files are scanned.
    private func allowlist() throws -> [String] {
        let url = repoRoot().appendingPathComponent("Translations/localized-files.txt")
        let text = try XCTUnwrap(try? String(contentsOf: url, encoding: .utf8),
            "Translations/localized-files.txt is missing — every localization guard reads it")
        return text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    // MARK: - Invariant: the allowlist covers every file with accessibility copy

    /// The guard scans only allowlisted files, so a file left off the list is
    /// not "clean" — it is unexamined, and reports zero violations either way.
    ///
    /// Measured once: 27 files emitting catalog strings were never on
    /// the list, among them `DownloadsView.swift`, whose VoiceOver label was
    /// assembled in a closure with the English word "Downloaded" hardcoded
    /// into it. The file scan had been passing the whole time.
    func test_everyFileWithAccessibilityCopy_isAllowlisted() throws {
        let allowed = Set(try allowlist())
        var unguarded: [String] = []
        var examined = 0

        for root in Self.roots {
            let url = repoRoot().appendingPathComponent(root.path)
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            else { continue }
            for case let file as URL in walker where file.pathExtension == "swift" {
                guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
                examined += 1
                guard Self.markers.contains(where: contents.contains) else { continue }
                let relative = file.path.replacingOccurrences(
                    of: repoRoot().path + "/", with: "")
                if !allowed.contains(relative) { unguarded.append(relative) }
            }
        }

        XCTAssertGreaterThan(examined, 150, "only \(examined) Swift files examined — the walk is broken")
        XCTAssertTrue(unguarded.isEmpty, """
        These files use accessibility modifiers but are not on
        Translations/localized-files.txt, so the guard never opens them:

          \(unguarded.sorted().joined(separator: "\n  "))

        Add them. A guard that does not scan a file is not guarding it.
        """)
    }

    // MARK: - Invariant: no non-literal a11y strings in migrated files

    func test_allowlistedFiles_haveNoNonLiteralAccessibilityStrings() throws {
        let allowed = try allowlist()
        XCTAssertFalse(allowed.isEmpty, "allowlist is empty — the guard would enforce nothing")

        var findings: [String] = []
        var scanned = 0
        for relative in allowed.sorted() where relative.hasSuffix(".swift") {
            let url = repoRoot().appendingPathComponent(relative)
            guard url.lastPathComponent != Self.excludedFileName else { continue }
            let contents = try XCTUnwrap(try? String(contentsOf: url, encoding: .utf8),
                "allowlisted file cannot be read: \(relative) — it moved, was renamed, or was deleted")
            scanned += 1
            for v in Self.violations(in: contents, path: relative) {
                findings.append("\(relative):\(v.line): \(v.text)")
            }
        }

        XCTAssertGreaterThan(scanned, 0, "no allowlisted Swift file was scanned")
        XCTAssertTrue(findings.isEmpty, """
        Non-literal accessibility string in an allowlisted file:

          \(findings.joined(separator: "\n  "))

        .accessibilityLabel and .accessibilityAction(named:) mark their
        StringProtocol overload @_disfavoredOverload, so these bind String and
        never reach a String Catalog — VoiceOver reads them in English in every
        language, and nothing on screen looks wrong.

        Fix: use a literal, an interpolated literal, or a named helper whose
        body goes through String(localized:) — then add that helper to
        approvedProducers under this file's name.
        """)
    }

    // MARK: - Trap 1: every root must resolve

    func test_everyScanRoot_resolvesAndIsPopulated() throws {
        for root in Self.roots {
            let url = repoRoot().appendingPathComponent(root.path)
            let found = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" }
                .count ?? 0
            XCTAssertGreaterThanOrEqual(found, root.floor,
                "\(root.path) resolved to \(found) Swift files, below its floor of \(root.floor) — the root moved or the walk is broken, and a broken walk reports zero violations")
        }
    }

    // MARK: - Self-check: the scanner can actually fail

    /// A guard whose scanner cannot fire is not evidence.
    func test_kitProducerPermissionIsFileScopedAndUnknownCopyStillFails() {
        let file = "YourPodsMenuBarKit/Settings/BarPreview.swift"
        XCTAssertTrue(Self.violations(in: #".accessibilityLabel(KitLocalization.text("Preview"))"#, path: file).isEmpty)
        XCTAssertEqual(Self.violations(in: #".accessibilityLabel(KitLocalization.text("Preview"))"#, path: "YourPodsMenuBarKit/Unknown.swift").count, 1)
        XCTAssertEqual(Self.violations(in: ".accessibilityLabel(untranslatedCopy)", path: file).count, 1)
    }

    func test_scannerCases() {
        let cases: [(String, String, Bool, String)] = [
            (#".accessibilityLabel("Play")"#, "", false,
             "plain literal binds LocalizedStringKey"),
            (#".accessibilityLabel("\(title), loading")"#, "", false,
             "interpolated literal still extracts"),
            (#".accessibilityAction(named: isHidden ? "Unhide" : "Hide") {"#, "", false,
             "all-literal ternary extracts both arms"),
            (#".accessibilityLabel(playerManager.isBuffering ? "Loading" : (playerManager.isPlaying ? "Pause" : "Play"))"#, "", false,
             "NESTED all-literal ternary — every branch is still a literal"),
            (#".accessibilityAction(named: sync.isHidden(guid: item.id) ? "Unhide" : "Hide") {"#, "", false,
             "a ':' inside a call label before the '?' is not a branch separator"),
            (#".accessibilityLabel((a && b) ? "Pause" : "Play \(episode.title)")"#, "", false,
             "an interpolated literal branch still extracts"),
            (#".accessibilityLabel(isLoading ? "\(title), loading" : title)"#, "", true,
             "THE hazard: a ternary mixing a literal with a String variable"),
            ("""
             .accessibilityLabel(
                 state == .waiting
                     ? "Waiting for browser login"
                     : "Sign in with Nextcloud"
             )
             """, "", false,
             "a wrapped all-literal ternary still extracts — reading one line at a time would call this a violation"),
            ("""
             .accessibilityLabel(
                 someComputedLabel
             )
             """, "", true,
             "wrapping does not make a variable a literal"),
            ("""
             .accessibilityAction(named: EpisodeAccessibility.hideActionName(
                 isHidden: sync.isHidden(guid: ep.guid)
             )) {
             """, "", false,
             "an approved producer whose own arguments wrap"),
            (#".accessibilityLabel(rowAccessibilityLabel)"#, "", true,
             "computed property binds String, and is not approved in an unnamed file"),
            (#".accessibilityLabel(rowAccessibilityLabel)"#, "YourPods/YourPods/Views/EpisodeActivityView.swift", false,
             "approved in the file that defines it, whose body now goes through String(localized:)"),
            (#".accessibilityLabel(rowAccessibilityLabel)"#, "YourPods/YourPods/Views/QueueView.swift", true,
             "path-scoping means the approval does not leak to a view that never defined it"),
            (#".accessibilityValue(sleepTimerLabel)"#, "YourPodsWatch/PlayerView.swift", false,
             "approved on the watch player, whose sleepTimerLabel is localized"),
            (#".accessibilityValue(sleepTimerLabel)"#, "YourPods/YourPods/Views/PlayerView.swift", true,
             "SAME FILE NAME, different target: scoping by basename would have let this through"),
            (#".accessibilityHint(someHint)"#, "", true,
             ".accessibilityHint was unguarded until it was added to markers"),
            (#".accessibilityValue({"#, "", true,
             ".accessibilityValue closure \u{2014} the shape that put an empty key in the catalog"),
            (#".accessibilityLabel(message)"#, "", true,
             "bare variable binds String"),
            (#".accessibilityLabel({"#, "", true,
             "closure literal binds String"),
            (#".accessibilityLabel(EpisodeAccessibility.episodeLabel("#, "", false,
             "approved localized producer"),
            (#".accessibilityLabel(DurationFormatting.spoken(90))"#, "", false,
             "approved localized producer"),
            (#".accessibilityLabel(String(localized: "a11y.x", defaultValue: "X"))"#, "", false,
             "an explicit localized call is always fine"),
            (#".accessibilityAction(named: actionName) {"#, "", true,
             "variable action name binds String"),
            (#"// .accessibilityLabel(someVariable) — explained here"#, "", false,
             "comments are exempt"),
            // The Ultra follow and chip files approve only the producers they use: a sibling member that returns
            // unlocalized user data (`rowTitle`, `host(of:)`) must still fail there.
            (#".accessibilityValue(UltraPageCopy.followValue(busy: b, inert: i, isOn: o))"#, "YourPods/YourPods/Views/Ultra/UltraFollowControl.swift", false,
             "the follow switch's spoken value is approved in its own file"),
            (#".accessibilityLabel(UltraPageCopy.rowTitle(request))"#, "YourPods/YourPods/Views/Ultra/UltraFollowControl.swift", true,
             "PLANTED: another UltraPageCopy member in the follow control's file is not approved"),
            (#".accessibilityLabel(UltraPageCopy.chipLabel(state))"#, "YourPods/YourPods/Views/Ultra/UltraAutoChip.swift", false,
             "the chip's label is approved in its own file"),
            (#".accessibilityHint(UltraPageCopy.chipHint)"#, "YourPods/YourPods/Views/Ultra/UltraAutoChip.swift", false,
             "the chip's hint is approved in its own file"),
            (#".accessibilityLabel(UltraPageCopy.rowTitle(request))"#, "YourPods/YourPods/Views/Ultra/UltraAutoChip.swift", true,
             "PLANTED: another UltraPageCopy member in the chip's file is not approved"),
            (#".accessibilityLabel(UltraPageCopy.chipLabel(state))"#, "YourPods/YourPods/Views/Ultra/UltraFollowControl.swift", true,
             "scoped per file: the chip's producer is not approved in the follow control's file"),
            // An immediately-applied closure is never a literal, whatever its
            // last expression looks like. Both shapes below shipped unreported
            // because isAllLiteralTernary discards everything before each '?'
            // and then saw only two quoted branches.
            (#".accessibilityAction(named: { let h = isHidden(x); return h ? "Unhide" : "Hide" }()) {"#, "", true,
             "a closure whose last expression is a literal ternary still returns String"),
            (#".accessibilityLabel({ var s = title; s += ", Downloaded"; return s }())"#, "", true,
             "a closure assembling a String is the original hazard this guard exists for"),
            (#"     * .accessibilityLabel(someVariable) in a doc comment"#, "", false,
             "doc-comment continuation is exempt"),
            (#".help("Play")"#, "", false,
             "a literal tooltip binds LocalizedStringKey"),
            (#".help(isRevealed ? "Hide password" : "Show password")"#, "", false,
             "an all-literal ternary tooltip extracts both arms"),
            (#".help(String(localized: "a11y.x", defaultValue: "X"))"#, "", false,
             "an explicit localized call is always fine"),
            (#".help(EpisodeDownloadHelper.accessibilityActionName(isDownloaded: a, isFailed: b))"#, "", false,
             "an approved localized producer"),
            (#".help(playerManager.isPlaying ? "Pause" : title)"#, "", true,
             "a ternary mixing a literal with a String variable binds String and ships English"),
            (#".help(someString)"#, "", true,
             "a String variable binds the disfavoured overload"),
            (#".help(RoutePickerView.voiceOverLabel)"#, "", true,
             "a producer no file has approved"),
            (#".help(RoutePickerView.voiceOverLabel)"#, "YourPods/YourPods/Views/Components/NowPlayingBar.swift", false,
             "approved in the mini player, where the body is one String(localized:)"),
            (#".help(Self.accessibilityLabel(forIcon: icon))"#, "YourPods/YourPods/Views/ManageGroupsView.swift", false,
             "inner helper name contains the marker"),
            (#".help(Self.accessibilityLabel(forIcon: icon))"#, "", true,
             "inner helper name contains the marker, and no file has approved it"),
            // The Ultra results: approvals are per producer and per file.
            (#".accessibilityLabel(UltraResultsCopy.rowLabel(state: s, kind: k, title: t))"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", false,
             "rowLabel is approved in the run views"),
            (#".accessibilityLabel(UltraResultsCopy.rowLabel(state: s, kind: k, title: t))"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "and not in a file that does not use it"),
            (#".macTooltip(UltraResultsCopy.rowLabel(state: s, kind: k, title: t))"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", false,
             "the tooltip says what the label says"),
            (#".accessibilityLabel(UltraResultsCopy.played)"#, "YourPods/YourPods/Views/Ultra/UltraMomentsView.swift", false,
             "played is approved in the rows that draw the check"),
            (#".accessibilityLabel(UltraResultsCopy.played)"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", true,
             "and not in the run views"),
            (#".accessibilityLabel(UltraResultsCopy.hearWholeLabel(state: s, title: t))"#, "YourPods/YourPods/Views/Ultra/UltraMomentsView.swift", false,
             "hearWholeLabel is approved in the moment rows"),
            (#".accessibilityLabel(UltraResultsCopy.hearWholeLabel(state: s, title: t))"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "and not in the topic rows"),
            (#".accessibilityLabel(FeedPersonsDisplay.accessibilityLabel(person))"#, "YourPods/YourPods/Views/Components/FeedPersonsView.swift", false,
             "a credited person's chip label is approved in the credits view"),
            (#".accessibilityLabel(FeedPersonsDisplay.roleLabel(person))"#, "YourPods/YourPods/Views/Components/FeedPersonsView.swift", true,
             "PLANTED: another FeedPersonsDisplay member is not approved by the prefix"),
            (#".accessibilityLabel(FeedPersonsDisplay.accessibilityLabel(person))"#, "YourPods/YourPods/Views/PodcastDetailView.swift", true,
             "and the approval is for the credits view's file only"),
            (#".accessibilityLabel(UltraResultsCopy.caveat(times: true))"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", true,
             "another UltraResultsCopy member is not approved by the prefix"),
            (#".accessibilityLabel(UltraResultsCopy.progressLabel(kind))"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", false,
             "progressLabel is approved in the run views"),
            (#".accessibilityLabel(UltraResultsCopy.stopLabel)"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", false,
             "the banner's Stop is named in the run views"),
            (#".macTooltip(UltraResultsCopy.stopLabel)"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", false,
             "and its Mac tooltip says the same"),
            (#".accessibilityHint(UltraResultsCopy.stopHint)"#, "YourPods/YourPods/Views/Ultra/UltraRunViews.swift", false,
             "and its hint is approved there too"),
            (#".accessibilityLabel(UltraResultsCopy.stopLabel)"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but not in a file that does not draw the banner"),
            (#".accessibilityLabel(UltraCardCopy.heading(for: state))"#, "YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift", false,
             "the card is named by its state's title"),
            (#".accessibilityHint(UltraCardCopy.cost)"#, "YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift", false,
             "and its buttons say they use part of the allowance"),
            (#".accessibilityLabel(UltraCardCopy.heading(for: state))"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but the approval is for the card's file only"),
            (#".accessibilityHint(UltraCardCopy.freeHint)"#, "YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift", false,
             "a free unlock's buttons say they use none of the allowance"),
            (#".accessibilityHint(UltraCardCopy.freeHint)"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but the approval is for the unlock card's file only"),
            (#".accessibilityHint(free ? UltraCardCopy.freeHint : UltraCardCopy.cost)"#, "YourPods/YourPods/Views/Ultra/UltraUnlockCard.swift", true,
             "PLANTED: a ternary of two members is not a producer the guard can see, so the card picks its hint in an if/else of two modifiers"),
            // The free example card: the About button's hint, tooltip and name, in the card's file only.
            (#".accessibilityHint(UltraShowcaseCopy.aboutHint)"#, "YourPods/YourPods/Views/Ultra/UltraShowcaseCard.swift", false,
             "the About button's hint is approved in the free example card"),
            (#".macTooltip(UltraShowcaseCopy.aboutHint)"#, "YourPods/YourPods/Views/Ultra/UltraShowcaseCard.swift", false,
             "and its Mac tooltip says the same"),
            (#".accessibilityHint(UltraShowcaseCopy.aboutHint)"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but the approval is for the card's file only"),
            (#".accessibilityLabel(UltraShowcaseCopy.lines(hasUltra: a, isReady: r, title: t))"#, "YourPods/YourPods/Views/Ultra/UltraShowcaseCard.swift", true,
             "PLANTED: the card's sentences are not approved by the prefix, only the three named members are"),
            (#".accessibilityLabel(Self.title)"#, "YourPods/YourPods/Views/Ultra/UltraUnlockSettingsSection.swift", false,
             "the unlock switch is named by its title"),
            (#".accessibilityHint(Self.hint)"#, "YourPods/YourPods/Views/Ultra/UltraUnlockSettingsSection.swift", false,
             "and hinted by its footer"),
            (#".accessibilityLabel(Self.title)"#, "YourPods/YourPods/Views/Ultra/UltraTopicSettingsSection.swift", true,
             "but `Self.title` is not approved in the Topics section, whose members are noteTitle and the like"),
            // The allowance ring: the label, the Mac tooltip (whose helper's name contains the marker) and the hint, in the ring's file only.
            (#".accessibilityLabel(UltraGaugeCopy.accessibilityLabel(percent))"#, "YourPods/YourPods/Views/Ultra/UltraGaugeViews.swift", false,
             "the ring is named by the gauge copy's label"),
            (#".macTooltip(UltraGaugeCopy.accessibilityLabel(percent))"#, "YourPods/YourPods/Views/Ultra/UltraGaugeViews.swift", false,
             "and its Mac tooltip says the same: the inner helper name contains the marker, and `percent` is approved for that"),
            (#".macTooltip(UltraGaugeCopy.accessibilityLabel(percent))"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but the approvals are for the ring's file only"),
            // The Ultra plan choice: each row's label, approved as `Self.rowLabel(` in the picker's file only.
            (#".accessibilityLabel(Self.rowLabel(for: plan, monthlyPrice: monthlyPrice, yearly: yearly))"#,
             "YourPods/YourPods/Views/Ultra/UltraPlanPicker.swift", false, "a plan row's label is approved in the picker"),
            (#".accessibilityLabel(yearly.display)"#, "YourPods/YourPods/Views/Ultra/UltraPlanPicker.swift", true,
             "PLANTED: a bare price in the picker's file is not a label"),
            (#".accessibilityLabel(Self.rowLabel(for: plan, monthlyPrice: monthlyPrice, yearly: yearly))"#,
             "YourPods/YourPods/Views/Ultra/UltraPlanCard.swift", true, "and the approval is for the picker's file only"),
            // The episode map: one label, approved as `text.label` in the picture's file only.
            (#".accessibilityLabel(text.label)"#, "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift", false,
             "the map's image is named by the text value's label"),
            (#".macTooltip(text.label)"#, "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift", false,
             "and its Mac tooltip says the same"),
            (#".accessibilityLabel(text.label)"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but `text.label` is not approved in another Ultra view"),
            (#".accessibilityLabel(UltraEpisodeMapCopy.sentence(s))"#, "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift", true,
             "another UltraEpisodeMapCopy member is not approved by the prefix"),
            (#".accessibilityLabel(UltraEpisodeMapCopy.label(s, rows: r, chapterCount: 1, tickCount: 1))"#,
             "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift", true,
             "the label is built once in the text value, never passed to a modifier from the picture"),
            // The episode strip: one long label, approved as `text.accessibility` in the strip's file only.
            (#".accessibilityLabel(text.accessibility)"#, "YourPods/YourPods/Views/Ultra/UltraEpisodeStrip.swift", false,
             "the strip's image is named by the text value's long label"),
            (#".accessibilityLabel(text.accessibility)"#, "YourPods/YourPods/Views/Ultra/UltraEpisodeMapView.swift", true,
             "but `text.accessibility` is not approved in the map's file"),
            (#".accessibilityLabel(UltraEpisodeMapCopy.stripAccessibilityLabel(kind: k, partCount: 1, runSec: 1, lengthSec: 2))"#,
             "YourPods/YourPods/Views/Ultra/UltraEpisodeStrip.swift", true,
             "the long label is built once in the text value, never passed to a modifier from the strip's body"),
            (#".accessibilityLabel(UltraEpisodeMapCopy.stripAccessibilityLabel(kind: k, partCount: 1, runSec: 1, lengthSec: 2))"#,
             "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "and no other Ultra view may pass it"),
            // The Translate bar: approvals are per member and per file.
            (#".accessibilityHint(TranslationCopy.translateHint(TranslationCopy.languageName(model.target)))"#,
             "YourPods/YourPods/Views/Translation/TranslationBar.swift", false,
             "the Translate button's hint is approved in the bar, with the language name inside its argument"),
            (#".accessibilityLabel(TranslationCopy.options)"#, "YourPods/YourPods/Views/Translation/TranslationBar.swift", false,
             "the options menu is named in the bar"),
            (#".macTooltip(TranslationCopy.options)"#, "YourPods/YourPods/Views/Translation/TranslationBar.swift", false,
             "and its Mac tooltip says the same"),
            (#".accessibilityLabel(TranslationCopy.languageName(model.target))"#, "YourPods/YourPods/Views/Translation/TranslationBar.swift", true,
             "PLANTED: languageName is a system string from Locale, not the catalog, and no row approves it"),
            (#".accessibilityLabel(TranslationCopy.label)"#, "YourPods/YourPods/Views/Translation/TranslationBar.swift", true,
             "PLANTED: another TranslationCopy member is not approved by the prefix"),
            (#".accessibilityHint(TranslationCopy.translateHint(name))"#, "YourPods/YourPods/Views/Ultra/UltraTopicsView.swift", true,
             "but the approval is for the bar's file only"),
            // Settings › Translation: the two hints the section passes to `.accessibilityHint`, in that file only.
            (#".accessibilityHint(TranslationCopy.translateIntoHint)"#, "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift", false,
             "the picker's hint is approved in the Settings section"),
            (#".accessibilityHint(TranslationCopy.alwaysTranslateHint)"#, "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift", false,
             "and the switch's hint"),
            (#".accessibilityHint(TranslationCopy.languageName(tag))"#, "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift", true,
             "PLANTED: languageName is a system string from Locale, not the catalog, and no row approves it"),
            (#".accessibilityHint(TranslationCopy.settingsFooter)"#, "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift", true,
             "PLANTED: another TranslationCopy member is not approved by the prefix"),
            (#".accessibilityLabel(TranslationCopy.options)"#, "YourPods/YourPods/Views/Settings/TranslationSettingsSection.swift", true,
             "and the bar's approvals do not reach the section"),
            (#".accessibilityHint(TranslationCopy.translateIntoHint)"#, "YourPods/YourPods/Views/Translation/TranslationBar.swift", true,
             "nor the section's approvals the bar"),
        ]
        for (source, file, expected, why) in cases {
            // The wrapper must preserve the same localization contract at every caller.
            let forms = source.hasPrefix(".help(")
                ? [source, source.replacingOccurrences(of: ".help(", with: ".macTooltip(")]
                : [source]
            for form in forms {
                let hit = !Self.violations(in: form, path: file).isEmpty
                XCTAssertEqual(hit, expected,
                    "scanner disagreed on: \(form)\n  file=\(file.isEmpty ? "(none)" : file)\n  because \(why)")
            }
        }
    }

    func test_typedTooltipForwardingException_isExactAndFileScoped() {
        let helper = "YourPods/YourPods/Utils/PlatformCompat.swift"
        let rows: [(source: String, path: String, violation: Bool)] = [
            (".help(key)", helper, false),
            (".help(text)", helper, false),
            (".help(key)", "Other.swift", true),
            (".help(text)", "Other.swift", true),
            (#".help(text + "English")"#, helper, true),
            (".help(textFromSomewhereElse)", helper, true),
            (".macTooltip(text)", helper, true),
        ]
        for row in rows {
            XCTAssertEqual(!Self.violations(in: row.source, path: row.path).isEmpty,
                           row.violation, "\(row.path): \(row.source)")
        }
    }

    /// The scanner must report the right line number, or its failure output
    /// sends a reader to the wrong place.
    func test_violations_reportCorrectLineNumbers() {
        let source = """
        import SwiftUI
        // .accessibilityLabel(ignored) in a comment
        struct V: View {
            var body: some View {
                Text("hi")
                    .accessibilityLabel(someComputedThing)
            }
        }
        """
        let found = Self.violations(in: source)
        XCTAssertEqual(found.count, 1, "expected exactly one violation, got \(found.count)")
        XCTAssertEqual(found.first?.line, 6, "violation reported on the wrong line")
    }

    /// Trap 2: self-exclusion is by filename, matching the precedent's
    /// mechanism. This file embeds violating shapes as fixtures.
    /// A modifier absent from `markers` is a hole the guard cannot see, and
    /// nothing else in the suite would notice: `.accessibilityValue` and
    /// `.accessibilityHint` were missing from the original list and hid six
    /// live violations in files this guard was already scanning.
    ///
    /// So rather than trust the list, enumerate every `.accessibilityX(`
    /// spelling the allowlisted sources actually use and require each one to
    /// be classified — either scanned, or explicitly recorded as taking
    /// something other than a `LocalizedStringKey`. A newly-adopted modifier
    /// fails here until someone decides which it is.
    func test_everyAccessibilityModifierInUse_isClassified() throws {
        /// Modifiers whose argument is not user-facing text.
        let nonLocalizing: Set<String> = [
            ".accessibilityAction(",       // an action kind or a closure; the named: form is scanned
            ".accessibilityActionName(",   // our own helper, not the SwiftUI modifier
            ".accessibilityAddTraits(",    // AccessibilityTraits
            ".accessibilityElement(",      // a children behaviour
            ".accessibilityHidden(",       // Bool
            ".accessibilityIdentifier(",   // UI automation identifier, never spoken
            ".accessibilitySortPriority(", // Double — reading order, carries no text
        ]

        let pattern = try NSRegularExpression(pattern: #"\.accessibility[A-Za-z]+\("#)
        var seen: Set<String> = []
        var filesScanned = 0

        for relative in try allowlist() where relative.hasSuffix(".swift") {
            let url = repoRoot().appendingPathComponent(relative)
            guard let contents = try? String(contentsOf: url, encoding: .utf8) else { continue }
            filesScanned += 1
            let range = NSRange(contents.startIndex..., in: contents)
            for match in pattern.matches(in: contents, range: range) {
                if let r = Range(match.range, in: contents) { seen.insert(String(contents[r])) }
            }
        }

        XCTAssertGreaterThan(filesScanned, 30, "only \(filesScanned) allowlisted files were scanned")
        XCTAssertTrue(seen.contains(".accessibilityValue("),
                      "the scan found no .accessibilityValue( at all — it is not reading the sources")

        let scanned = Set(Self.markers.map { $0.hasSuffix(" ") ? String($0.dropLast()) : $0 })
            .union([".accessibilityAction(named:"])
        let unclassified = seen.subtracting(nonLocalizing).filter { marker in
            !scanned.contains(where: { marker.hasPrefix($0) || $0.hasPrefix(marker) })
        }

        XCTAssertTrue(unclassified.isEmpty, """
        Accessibility modifier in use but not classified: \(unclassified.sorted())

        Decide which it is and say so:
          - it takes a LocalizedStringKey → add it to `markers` and fix
            whatever the guard then reports;
          - it takes a Bool, a trait, or a closure → add it to
            `nonLocalizing` in this test.

        Leaving it out is the third option, and it is the one that let
        .accessibilityValue and .accessibilityHint ship unguarded.
        """)
    }

    func test_selfExclusionConstant_matchesThisFile() {
        XCTAssertEqual(URL(fileURLWithPath: #filePath).lastPathComponent,
                       Self.excludedFileName,
                       "excludedFileName drifted from this file's real name")
    }
}
