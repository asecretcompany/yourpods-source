import Foundation

/// The words of the results in the episode sheet, through the string catalog.
///
/// English is the web's, verbatim (`en/ultra.ts`: `tabs`, `results`, `moment`, `topics`, `caveat`), and so are the five translations
/// where the web has the string. Every body is one `String(localized:)`, so a helper that returns these may feed an accessibility
/// modifier (`LocalizationAccessibilityGuardTests.approvedProducers`). Nothing here names the service that does the processing, says
/// "credits", or calls P3 an ad blocker; a time caveat says where ads are inserted, which is the web's sentence.
enum UltraResultsCopy {

    // MARK: Tabs and headings

    static var tabsLabel: String {
        String(localized: "ultra.tabs.label", defaultValue: "Episode sections",
               comment: "VoiceOver name of the segmented control that switches between an unlocked episode's Ultra results: All, Summary, Topics, Moments, Show notes. Not drawn: a segmented control shows no title.")
    }

    static func tabTitle(_ tab: UltraResultsTab) -> String {
        switch tab {
        case .all:
            String(localized: "ultra.tabs.all", defaultValue: "All",
                   comment: "A segment of the episode results: everything at once. One short word; the control has five segments.")
        case .summary:
            String(localized: "ultra.tabs.summary", defaultValue: "Summary",
                   comment: "A segment of the episode results: the summary and key points. Short: the control has five segments.")
        case .topics:
            String(localized: "ultra.tabs.topics", defaultValue: "Topics",
                   comment: "A segment of the episode results: the subjects the episode is about, each told start to finish in one to six parts. Short: the control has five segments.")
        case .moments:
            String(localized: "ultra.tabs.moments", defaultValue: "Moments",
                   comment: "A segment of the episode results: the best moments, short clips. Short: the control has five segments.")
        case .notes:
            String(localized: "ultra.tabs.notes", defaultValue: "Show notes",
                   comment: "A segment of the episode results: the publisher's own description of the episode. Short: the control has five segments.")
        }
    }

    static var summaryHeading: String {
        String(localized: "ultra.results.summary", defaultValue: "Summary",
               comment: "Heading above an episode's summary paragraph.")
    }

    static var bottomLineHeading: String {
        String(localized: "ultra.results.bottomLine", defaultValue: "Bottom line",
               comment: "Heading of the one-paragraph takeaway Ultra wrote for an episode, shown where the summary usually is.")
    }

    static var keyPointsHeading: String {
        String(localized: "ultra.results.keyPoints", defaultValue: "Key points",
               comment: "Heading above the list of an episode's key points.")
    }

    static var momentsHeading: String {
        String(localized: "ultra.results.moments", defaultValue: "Moments",
               comment: "Heading above the list of an episode's best moments, short clips.")
    }

    static var topicsHeading: String {
        String(localized: "ultra.topics.heading", defaultValue: "Topics",
               comment: "Heading above the list of an episode's topics: subjects the episode tells start to finish, in one to six parts.")
    }

    static func seeAll(count: Int) -> String {
        String(localized: "ultra.results.seeAll", defaultValue: "See all \(count)",
               comment: "Button under the first three topics or moments that shows all of them. Argument 1 is how many there are in all.")
    }

    static var inThisEpisodeHeading: String {
        String(localized: "ultra.results.inThisEpisode", defaultValue: "In this episode",
               comment: "Heading above the people who are on an episode, shown as name chips")
    }

    /// The small word beside a person's name: only a host and a guest have one. Every other role gets a chip with the name alone.
    /// A switch over `String(localized:)`, so it may feed an accessibility modifier (`LocalizationAccessibilityGuardTests.approvedProducers`).
    static func roleLabel(_ role: UltraPerson.Role) -> String? {
        switch role {
        case .host:
            String(localized: "ultra.results.role.host", defaultValue: "host",
                   comment: "Small label beside a person's name in the In this episode chips: they host the show. Lower case in English")
        case .guest:
            String(localized: "ultra.results.role.guest", defaultValue: "guest",
                   comment: "Small label beside a person's name: a guest on this episode. Lower case in English")
        case .other:
            nil
        }
    }

    /// The word over a why line, stored in sentence case; the view draws it in capitals (`.textCase(.uppercase)`), as the web's CSS does.
    static var whyLabel: String {
        String(localized: "ultra.results.why", defaultValue: "Why",
               comment: "Small label above the reason a key point, topic or claim matters. Drawn in capitals by the app; translate the word, not the capitals")
    }

    /// The small label over a clip's title on a key point's card: "Topic" or "Moment" (the web's `topics.badge` and `clips.badge`), stored in
    /// sentence case and drawn in capitals by the view. A switch whose every arm is one `String(localized:)`. The words are generic, so the
    /// Up Next pill may reuse them.
    static func clipKind(_ kind: UltraRun.Kind) -> String {
        switch kind {
        case .topic:
            String(localized: "ultra.clip.kind.topic", defaultValue: "Topic",
                   comment: "The word for a topic (a subject the episode tells in one to six parts), drawn in capitals as a small label above a clip's title on a key point's card. Translate the word, not the capitals.")
        case .moment:
            String(localized: "ultra.clip.kind.moment", defaultValue: "Moment",
                   comment: "The word for a moment (one of an episode's best short clips), drawn in capitals as a small label above a clip's title on a key point's card. Translate the word, not the capitals.")
        }
    }

    // MARK: Sponsors heard in the episode

    /// The heading of the sponsors block at the end of an episode's summary. The block lists names only. The words never say that ads
    /// are skipped, blocked or removed, and the translator comments below say the app does not remove ads.
    static var sponsorsHeading: String {
        String(localized: "ultra.results.sponsors", defaultValue: "Sponsors heard in this episode",
               comment: "Heading of the block at the end of an episode's Ultra summary that lists the sponsors heard in the episode: the names of the companies or causes whose ads play in it. A small arrow beside it collapses the block. The app does not remove ads; this heading only names who paid for the episode, so it must not suggest ads are skipped or blocked. Sponsor names are never translated.")
    }

    /// The same heading while the block is collapsed, with how many sponsors there are: the acknowledgement stays on screen.
    static func sponsorsHeadingCollapsed(count: Int) -> String {
        String(localized: "ultra.results.sponsors.collapsed", defaultValue: "Sponsors heard in this episode (\(count))",
               comment: "The heading of the sponsors block, as 'ultra.results.sponsors', shown while the block is collapsed, with the number of sponsors in parentheses. Argument 1 is how many sponsors were heard (1 to 20), a bare number: keep '(%lld)' at the end and use the same words as 'ultra.results.sponsors'. The app does not remove ads; this heading must not suggest ads are skipped or blocked.")
    }

    /// The small note under the names.
    static var sponsorsFootnote: String {
        String(localized: "ultra.results.sponsors.footnote", defaultValue: "From our copy; ads can vary.",
               comment: "Small note under the list of sponsors heard in an episode. 'Our copy' is the copy of the episode's audio that was analysed to find the sponsors, not written copy: use the word for a copy of the episode, as in 'ultra.caveat.approximate'. 'Ads can vary' means different listeners may hear different ads in the same episode, because some networks insert ads per listener; use the word for ads of 'ultra.caveat.times'. The app does not remove ads, so say nothing about skipping, blocking or removing them. Keep the semicolon.")
    }

    // MARK: Chapters

    static var chaptersHeading: String {
        String(localized: "ultra.results.chapters", defaultValue: "Chapters",
               comment: "Heading above the chapters Ultra made for an episode, in the All section of its results.")
    }

    /// "3 claims", a plural in every language ("claims", never "notes": notes are the listener's own).
    static func chapterClaims(_ count: Int) -> String {
        String(localized: "ultra.results.chapterClaims", defaultValue: "\(count) claims",
               comment: "Beside a chapter in an episode's Ultra results: how many claims Ultra noted in it; the button shows or hides them. Argument 1 is the count. Say 'claims', not 'notes': notes are the listener's own.")
    }

    /// The VoiceOver name of the button that shows a chapter's claims: the count as `chapterClaims` writes it, then the chapter's title.
    /// One `String(localized:)` over `chapterClaims`, itself one (`LocalizationAccessibilityGuardTests.approvedProducers`).
    static func chapterClaimsLabel(count: Int, chapter: String) -> String {
        String(localized: "ultra.a11y.chapterClaims", defaultValue: "\(chapterClaims(count)): \(chapter)",
               comment: "VoiceOver name of the button that shows or hides a chapter's claims. Argument 1 is the count as written by ultra.results.chapterClaims (e.g. '3 claims'), argument 2 the chapter's title. Spoken.")
    }

    // MARK: Meta lines

    /// A length in whole minutes, the web's "{min} min".
    static func topicLength(minutes: Int) -> String {
        String(localized: "ultra.topics.length", defaultValue: "\(minutes) min",
               comment: "A topic's length in whole minutes, e.g. '18 min'. Argument 1 is the number of minutes. Short: it sits beside the number of parts.")
    }

    /// The meta line of a topic of two or more parts: its length, then how many parts it is told in.
    static func topicMeta(length: String, parts: Int) -> String {
        String(localized: "ultra.topics.meta", defaultValue: "\(length) · \(parts) parts",
               comment: "Under a topic's title. Argument 1 is its length in whole minutes as written by the string 'ultra.topics.length', e.g. '18 min'; argument 2 is how many parts it is told in, always two or more (a one-part topic shows its length alone).")
    }

    static func momentMeta(start: String, end: String, length: String) -> String {
        String(localized: "ultra.results.momentMeta", defaultValue: "\(start)–\(end) · \(length)",
               comment: "Under a moment's title. Arguments 1 and 2 are where the moment starts and stops in the episode, and 3 is how long it is, all as clock times, e.g. '12:34–13:39 · 1:05'. Keep the order.")
    }

    static func partOf(_ part: Int, of total: Int) -> String {
        String(localized: "ultra.topics.partOf", defaultValue: "Part \(part) of \(total)",
               comment: "Beside the progress of a topic that is playing: which of its parts is playing. Argument 1 is the part, 2 how many it has.")
    }

    // MARK: Controls

    static var hearWholeTopic: String {
        String(localized: "ultra.topics.hearWhole", defaultValue: "Hear the whole topic",
               comment: "Button on a moment that is part of a topic: plays the whole topic from its first part.")
    }

    static var keepListening: String {
        String(localized: "ultra.moment.keepListening", defaultValue: "Keep listening from here",
               comment: "Button on a moment or topic that is playing: stops it and plays the episode from this point.")
    }

    static var playEpisodeFromHere: String {
        String(localized: "ultra.moment.playFromHere", defaultValue: "Play the episode from this point",
               comment: "Button under the message that a moment or topic could not be played: plays the whole episode from where the clip started.")
    }

    static var tryAgain: String {
        String(localized: "ultra.topics.tryAgain", defaultValue: "Try again",
               comment: "Button under the message that topics could not be made for this episode: asks for them again.")
    }

    static var played: String {
        String(localized: "ultra.topics.done", defaultValue: "Played",
               comment: "Spoken beside the check mark on a moment or topic that was played to its end. Not drawn as text.")
    }

    // MARK: Messages

    static var topicsOmitted: String {
        String(localized: "ultra.topics.omitted", defaultValue: "Topics couldn't be made for this episode.",
               comment: "Shown where an episode's topics would be when the service could not make any for it.")
    }

    static var retrying: String {
        String(localized: "ultra.topics.retrying", defaultValue: "Trying again. This takes a few minutes.",
               comment: "Shown instead of the Try again button while a second attempt at an episode's topics is running.")
    }

    static var tryAgainFailed: String {
        String(localized: "ultra.auto.failed", defaultValue: "That didn't work. Try again.",
               comment: "Shown under a button when what it asked for did not go through (no connection, or the server refused). Spoken by VoiceOver when it appears.")
    }

    static var topicCannotPlay: String {
        String(localized: "ultra.topics.cannotPlay", defaultValue: "This topic can't be played here.",
               comment: "Shown under a topic whose audio could not be played. Spoken by VoiceOver when it appears.")
    }

    static var momentCannotPlay: String {
        String(localized: "ultra.moment.cannotPlay", defaultValue: "This moment can't be played here.",
               comment: "Shown under a moment whose audio could not be played. Spoken by VoiceOver when it appears.")
    }

    // MARK: Spoken names

    static func progressLabel(_ kind: UltraRun.Kind) -> String {
        switch kind {
        case .topic:
            String(localized: "ultra.topics.progress", defaultValue: "Progress through this topic",
                   comment: "VoiceOver name of the time line of a topic that is playing. Its value reads how far in it is, e.g. '3 minutes of 18 minutes'.")
        case .moment:
            String(localized: "ultra.moment.progress", defaultValue: "Progress through this moment",
                   comment: "VoiceOver name of the time line of a moment that is playing. Its value reads how far in it is, e.g. '10 seconds of 1 minute'.")
        }
    }

    /// The name of a row's play control: "{verb}: {title}", the verb following what the control does now.
    static func rowLabel(state: UltraRowRun, kind: UltraRun.Kind, title: String) -> String {
        verbTitle(verb: rowVerb(state: state, kind: kind), title: title)
    }

    /// The name of a moment's "Hear the whole topic" button: its own words while it would start the topic, the control's verb
    /// (Pause, Resume, Loading…) with the topic's title once the topic is on.
    static func hearWholeLabel(state: UltraRowRun, title: String) -> String {
        state == .idle || state == .failed ? hearWholeTopic : verbTitle(verb: rowVerb(state: state, kind: .topic), title: title)
    }

    /// The words on that button: Pause, Resume or Loading… while the topic is on, else "Hear the whole topic".
    static func hearWholeText(state: UltraRowRun) -> String {
        state == .idle || state == .failed ? hearWholeTopic : rowVerb(state: state, kind: .topic)
    }

    static func rowVerb(state: UltraRowRun, kind: UltraRun.Kind) -> String {
        switch state {
        case .playing: pause
        case .paused: resume
        case .loading: loading
        case .idle, .failed:
            switch kind {
            case .topic:
                String(localized: "ultra.topics.play", defaultValue: "Play this topic",
                       comment: "VoiceOver name and tooltip of the play button on a topic, said before the topic's title.")
            case .moment:
                String(localized: "ultra.moment.play", defaultValue: "Play this moment",
                       comment: "VoiceOver name and tooltip of the play button on a moment, said before the moment's title.")
            }
        }
    }

    private static var pause: String {
        String(localized: "ultra.moment.pause", defaultValue: "Pause",
               comment: "Name of the play button on a moment or topic that is playing: pauses it. Also the words on a button.")
    }

    private static var resume: String {
        String(localized: "ultra.moment.resume", defaultValue: "Resume",
               comment: "Name of the play button on a moment or topic that is paused: plays it on. Also the words on a button.")
    }

    private static var loading: String {
        String(localized: "ultra.moment.loading", defaultValue: "Loading…",
               comment: "Name of the play button on a moment or topic while its audio loads. Keep the trailing ellipsis. Also the words on a button.")
    }

    private static func verbTitle(verb: String, title: String) -> String {
        String(localized: "ultra.a11y.verbTitle", defaultValue: "\(verb): \(title)",
               comment: "VoiceOver name of a play button: the action, then the title of the moment or topic it acts on. Argument 1 is the action, e.g. 'Play this topic'; argument 2 is the title. Spoken.")
    }

    // MARK: The full player's Previous and Next

    /// The name of the full player's Previous button: the episode's own while no run owns the player. Never depends on the Next
    /// setting. Every arm is one `String(localized:)` (`LocalizationAccessibilityGuardTests.approvedProducers`).
    static func previousControlLabel(_ kind: UltraRun.Kind?) -> String {
        switch kind {
        case nil:
            String(localized: "Restart Episode")
        case .topic:
            String(localized: "ultra.player.restartPart", defaultValue: "Play this part from the start",
                   comment: "VoiceOver name and Mac tooltip of the player's Previous button while a topic plays: it plays the part that is playing again from its start. A topic is told in one to six parts.")
        case .moment:
            String(localized: "ultra.player.restartClip", defaultValue: "Play this clip from the start",
                   comment: "VoiceOver name and Mac tooltip of the player's Previous button while a moment plays: it plays the moment again from its start. A clip is a short excerpt of an episode.")
        }
    }

    /// The name of the full player's Next button: the episode's own while no run owns the player, then what Next does in the run
    /// (the web's `SegmentPlayerBar` `nextLabel`). Every arm is one `String(localized:)` or an existing producer.
    static func nextControlLabel(_ run: UltraRunControls?) -> String {
        switch run {
        case nil:
            String(localized: "Next Episode")
        case .some(let run) where run.nextGoesToAPart:
            String(localized: "ultra.player.nextPart", defaultValue: "Next part",
                   comment: "VoiceOver name and Mac tooltip of the player's Next button while a topic plays and Next goes to the topic's next part. A topic is one subject an episode tells in one to six parts.")
        case .some(let run) where run.fromUpNext:
            String(localized: "ultra.player.nextInUpNext", defaultValue: "Next in Up Next",
                   comment: "VoiceOver name and Mac tooltip of the player's Next button while a moment or topic from Up Next plays and Next leaves it for the next item in Up Next. 'Up Next' is the queue's screen name: use the same words as that screen.")
        case .some(let run):
            switch run.kind {
            case .topic: UltraPageCopy.stopTopic
            case .moment: UltraPageCopy.stopMoment
            }
        }
    }

    // MARK: The run banner (task 8)

    /// The caption of the banner over the player while a run is on: "Topic · {title}" or "Moment · {title}". "Topic" is the web's
    /// `topics.badge`; the web has no singular "Moment", so that word follows its "this moment".
    static func bannerCaption(kind: UltraRun.Kind, title: String) -> String {
        switch kind {
        case .topic:
            String(localized: "ultra.banner.topic", defaultValue: "Topic · \(title)",
                   comment: "The caption of the banner above the player while a topic is playing: the word for a topic, a dot, then its title. Argument 1 is the topic's title. A topic is a subject the episode tells start to finish, in one to six parts (the Topics tab). Short: it shares a row with a Stop button and may be cut off.")
        case .moment:
            String(localized: "ultra.banner.moment", defaultValue: "Moment · \(title)",
                   comment: "The caption of the banner above the player while a moment is playing: the word for a moment, a dot, then its title. Argument 1 is the moment's title. A moment is one of an episode's best short clips (the Moments tab). Short: it shares a row with a Stop button and may be cut off.")
        }
    }

    static var stopLabel: String {
        String(localized: "ultra.banner.stop", defaultValue: "Stop",
               comment: "Button in the banner above the player while a moment or topic is playing: ends it and goes back to the episode the listener was in. Also its VoiceOver name and Mac tooltip. Imperative verb, one word.")
    }

    static var stopHint: String {
        String(localized: "ultra.banner.stopHint", defaultValue: "Returns to the episode you were listening to.",
               comment: "VoiceOver hint for the Stop button in the banner above the player while a moment or topic is playing. Spoken after the button's name, so a short sentence about where it goes.")
    }

    // MARK: The caveat

    /// The sentence that ends every AI-made section. With `speakers`, the one about speaker labels follows it, then with `times` the
    /// one about times, as one paragraph in the web's order (web `UltraCaveat`): where ads are inserted they can be a few seconds off, or,
    /// with `approximate` (the loaded copy's length differs from the measured one), they are approximate for this copy. `approximate`
    /// says nothing without `times`.
    static func caveat(times: Bool, speakers: Bool = false, approximate: Bool = false) -> String {
        [caveatAI, speakers ? caveatSpeakers : nil, times ? (approximate ? caveatApproximate : caveatTimes) : nil]
            .compactMap { $0 }.joined(separator: " ")
    }

    static var caveatAI: String {
        String(localized: "ultra.caveat.ai", defaultValue: "Ultra features are made by AI and not human reviewed. Names and details can be wrong.",
               comment: "Ends every section made by Ultra: it was written by AI and no person checked it. 'Ultra' is a product name and is not translated.")
    }

    static var caveatSpeakers: String {
        String(localized: "ultra.caveat.speakers", defaultValue: "Speaker labels can be wrong, and some voices are unnamed.",
               comment: "Follows the AI sentence under an Ultra transcript whose lines name who is speaking: the names can be wrong, and a voice the AI could not name has no label. Comes before the sentence about times.")
    }

    static var caveatApproximate: String {
        String(localized: "ultra.caveat.approximate", defaultValue: "Times are approximate for this copy of the episode.",
               comment: "Replaces the sentence about ads under sections that show times, when the audio the listener has loaded runs a different length from the audio Ultra measured: the times are approximate for this copy. Also shown alone under a playing topic or moment.")
    }

    static var caveatTimes: String {
        String(localized: "ultra.caveat.times", defaultValue: "Times may be a few seconds off where ads are inserted.",
               comment: "Follows the AI sentence under sections that show times: where the publisher inserts ads into the audio, the times can be a few seconds off.")
    }
}
