import Foundation

/// The words of the Ultra episode map, through the string catalog.
///
/// English is the web's; German says Folge and French says vous where the web does not, following the app's
/// translation style. Each plural key is one `String(localized:)` with the count interpolated, so the catalog's
/// `one` and `other` variations pick the form: there is no `count == 1` branch here. Every body is one
/// `String(localized:)`, so `label` may feed an accessibility modifier
/// (`LocalizationAccessibilityGuardTests.approvedProducers`). Pure functions of their arguments: a caller computes
/// them once and passes the text in, rather than formatting per tick.
enum UltraEpisodeMapCopy {

    // MARK: Row labels

    static var heading: String {
        String(localized: "ultra.map.heading", defaultValue: "This episode",
               comment: "Heading of a card that draws an episode's length as a picture of its chapters, topics and moments. Short. The episode's length is shown beside it.")
    }

    static var chaptersRow: String {
        String(localized: "ultra.map.chapters", defaultValue: "Chapters",
               comment: "Label of the picture's row of chapter marks. Sits in a narrow label column: keep it one short word.")
    }

    static var topicsRow: String {
        String(localized: "ultra.map.topics", defaultValue: "Topics",
               comment: "Label of the picture's row of topics: subjects the episode tells start to finish. Narrow label column: one short word.")
    }

    static var momentsRow: String {
        String(localized: "ultra.map.moments", defaultValue: "Moments",
               comment: "Label of the picture's row of moments: short highlights. Narrow label column: one short word.")
    }

    // MARK: Visible lines (short words)

    /// The second line under a row label: how many, then their time together ("6 · 1 hr 2 min").
    static func rowCount(_ count: Int, seconds: Double, locale: Locale = .current) -> String {
        let time = words(seconds, .short, locale)
        return String(localized: "ultra.map.rowCount", defaultValue: "\(count) · \(time)", locale: locale,
                      comment: "Second line under a row label. Argument 1 is how many; argument 2 is their time together, e.g. '1 hr 2 min'. No noun follows the number.")
    }

    /// An episode's length in short words ("3 hr 1 min"), the heading's companion.
    static func length(_ seconds: Double, locale: Locale = .current) -> String {
        words(seconds, .short, locale)
    }

    /// Full map only: the topics sentence and/or the moments sentence for the rows the summary draws, joined by
    /// one space.
    static func sentence(_ summary: UltraMapSummary, locale: Locale = .current) -> String {
        var sentences: [String] = []
        if summary.showTopics {
            sentences.append(topicsSentence(count: summary.topicCount, seconds: summary.topicSeconds,
                                            length: summary.length, locale: locale))
        }
        if summary.showMoments {
            sentences.append(momentsSentence(count: summary.momentCount, seconds: summary.momentSeconds, locale: locale))
        }
        return sentences.joined(separator: " ")
    }

    /// Compact maps: the topics or moments total line; "" for `.all`, or for a row the summary does not draw.
    static func total(_ summary: UltraMapSummary, rows: UltraMapRows, locale: Locale = .current) -> String {
        switch rows {
        case .all:
            return ""
        case .topics:
            guard summary.showTopics else { return "" }
            return compactTopics(count: summary.topicCount, seconds: summary.topicSeconds, length: summary.length, locale: locale)
        case .moments:
            guard summary.showMoments else { return "" }
            return compactMoments(count: summary.momentCount, seconds: summary.momentSeconds, length: summary.length, locale: locale)
        }
    }

    // MARK: VoiceOver (long words)

    /// The one VoiceOver label (web `aria`): the parts joined by "; ". The chapters part appears only for `.all`
    /// with `tickCount > 0`, and counts `chapterCount`.
    static func label(_ summary: UltraMapSummary, rows: UltraMapRows, chapterCount: Int, tickCount: Int,
                      locale: Locale = .current) -> String {
        var parts: [String] = []
        if rows == .all, tickCount > 0 { parts.append(ariaChapters(count: chapterCount, locale: locale)) }
        if summary.showTopics {
            parts.append(ariaTopics(count: summary.topicCount, seconds: summary.topicSeconds, locale: locale))
        }
        if summary.showMoments {
            parts.append(ariaMoments(count: summary.momentCount, seconds: summary.momentSeconds, locale: locale))
        }
        let episode = words(summary.length, .long, locale)
        let list = parts.joined(separator: "; ")
        return String(localized: "ultra.map.aria", defaultValue: "Map of this \(episode) episode: \(list).", locale: locale,
                      comment: "Read aloud by VoiceOver for the whole picture. Argument 1 is the episode's length in long words, e.g. '3 hours 1 minute'; argument 2 is a list of phrases joined by semicolons. Spoken.")
    }

    // MARK: The strip

    static var stripLabel: String {
        String(localized: "ultra.map.stripLabel", defaultValue: "In the episode",
               comment: "Left of the thin strip that shows where the playing topic or moment sits in the whole episode. Short.")
    }

    /// The strip's right-hand line, short words: the clip's length, then the episode's ("12 min of 3 hr 1 min").
    static func stripOf(runSec: Double, lengthSec: Double, locale: Locale = .current) -> String {
        let time = words(runSec, .short, locale)
        let episode = words(lengthSec, .short, locale)
        return String(localized: "ultra.map.stripOf", defaultValue: "\(time) of \(episode)", locale: locale,
                      comment: "Right of the strip's label: the playing clip's length, then the episode's, both as words, e.g. '12 min of 3 hr 1 min'. Argument 1 is the clip's length; argument 2 is the episode's.")
    }

    // MARK: Strip VoiceOver (long words)

    /// The strip's one VoiceOver label. A topic names its part count when it has more than one; a moment has no count.
    static func stripAccessibilityLabel(kind: UltraRun.Kind, partCount: Int, runSec: Double, lengthSec: Double,
                                        locale: Locale = .current) -> String {
        let time = words(runSec, .long, locale)
        let episode = words(lengthSec, .long, locale)
        switch kind {
        case .topic:
            return String(localized: "ultra.map.stripTopicAria",
                          defaultValue: "This topic's \(partCount) parts across the episode: \(time) of \(episode)", locale: locale,
                          comment: "VoiceOver description of the strip for a topic. Argument 1 is how many parts the topic has, and varies the form; argument 2 is the playing topic's length and argument 3 the episode's, both as long words, e.g. '6 minutes' and '3 hours 1 minute'. The 'one' form leaves out the count and keeps arguments 2 and 3. Spoken.")
        case .moment:
            return String(localized: "ultra.map.stripMomentAria",
                          defaultValue: "This moment across the episode: \(time) of \(episode)", locale: locale,
                          comment: "VoiceOver description of the strip for a moment. Argument 1 is the moment's length and argument 2 the episode's, both as long words. Spoken.")
        }
    }

    // MARK: Private

    private static func topicsSentence(count: Int, seconds: Double, length: Double, locale: Locale) -> String {
        let time = words(seconds, .short, locale)
        let episode = words(length, .short, locale)
        return String(localized: "ultra.map.topicsSentence",
                      defaultValue: "The topics give you \(time) of this \(episode) episode, in \(count) subjects heard start to finish.",
                      locale: locale,
                      comment: "Sentence under the picture. Argument 1 is the topics' time, 2 the episode's length, both as words, e.g. '16 min'; argument 3 is how many topics, and varies the form.")
    }

    private static func momentsSentence(count: Int, seconds: Double, locale: Locale) -> String {
        let time = words(seconds, .short, locale)
        return String(localized: "ultra.map.momentsSentence",
                      defaultValue: "The moments are \(count) highlights, \(time) in all.", locale: locale,
                      comment: "Sentence under the picture. Argument 1 is how many moments, and varies the form; argument 2 is their time in words, e.g. '2 min'.")
    }

    private static func compactTopics(count: Int, seconds: Double, length: Double, locale: Locale) -> String {
        let time = words(seconds, .short, locale)
        let episode = words(length, .short, locale)
        return String(localized: "ultra.map.compactTopics", defaultValue: "\(count) topics · \(time) of \(episode)", locale: locale,
                      comment: "One line above the topics lanes: how many topics, their time, and the episode's length. Argument 1 is how many topics, and varies the form; argument 2 is their time and 3 the episode's length, both as words, e.g. '16 min'.")
    }

    private static func compactMoments(count: Int, seconds: Double, length: Double, locale: Locale) -> String {
        let time = words(seconds, .short, locale)
        let episode = words(length, .short, locale)
        return String(localized: "ultra.map.compactMoments", defaultValue: "\(count) moments · \(time) of \(episode)", locale: locale,
                      comment: "One line above the moments row: how many moments, their time, and the episode's length. Argument 1 is how many moments, and varies the form; argument 2 is their time and 3 the episode's length, both as words, e.g. '2 min'.")
    }

    private static func ariaChapters(count: Int, locale: Locale) -> String {
        String(localized: "ultra.map.ariaChapters", defaultValue: "\(count) chapters", locale: locale,
               comment: "One phrase of the VoiceOver description of the picture. Argument 1 is how many chapters, and varies the form. Spoken.")
    }

    private static func ariaTopics(count: Int, seconds: Double, locale: Locale) -> String {
        let time = words(seconds, .long, locale)
        return String(localized: "ultra.map.ariaTopics", defaultValue: "\(count) topics, \(time) in all", locale: locale,
                      comment: "One phrase of the VoiceOver description. Argument 1 is how many topics, and varies the form; argument 2 is their time in long words, e.g. '1 hour 2 minutes'. Spoken.")
    }

    private static func ariaMoments(count: Int, seconds: Double, locale: Locale) -> String {
        let time = words(seconds, .long, locale)
        return String(localized: "ultra.map.ariaMoments", defaultValue: "\(count) moments, \(time) in all", locale: locale,
                      comment: "One phrase of the VoiceOver description. Argument 1 is how many moments, and varies the form; argument 2 is their time in long words, e.g. '32 minutes'. Spoken.")
    }

    /// Every duration goes through here: seconds are clamped to whole seconds in `0...maxSec` first, so a NaN, an
    /// infinity or a huge length can never reach `UltraDurationWords.parts`' `+ 30`.
    private static func words(_ seconds: Double, _ width: UltraDurationWords.Width, _ locale: Locale) -> String {
        UltraDurationWords.string(wholeSeconds: UltraResultsLayout.wholeSeconds(seconds), width: width, locale: locale)
    }
}
