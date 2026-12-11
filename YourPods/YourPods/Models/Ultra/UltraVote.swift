import Foundation

/// The part of an Ultra result a listener rates. `summary` covers
/// the summary and its key points (one section, one caveat line), `chapters` Ultra's chapter list and its claims, `transcript`
/// the transcript and its speaker names.
enum UltraRatingKind: String, Codable, CaseIterable, Sendable {
    case summary, topics, moments, chapters, transcript
}

/// A thumbs up or a thumbs down.
enum UltraRating: String, Codable, Sendable {
    case up, down
}

/// What one vote is about: one section of one generation of one episode's result. The episode is named the way every
/// Ultra route names it, by the feed's wire address plus the guid and/or the audio address.
struct UltraVoteTarget: Hashable, Codable, Sendable {
    let feedUrl: String
    let guid: String?
    let enclosureUrl: String?
    let generation: Int
    let kind: UltraRatingKind

    /// The target for a result, or nil when it cannot be rated: no generation to bind the vote to, or neither a guid nor an
    /// audio address. An empty guid or address goes as none, as on every other Ultra route. The audio address is kept only when
    /// there is no guid: the web keys a vote the same way (`ultraVoteKey`), and a queue snapshot's audio token can be stale, so
    /// naming the episode by both would make the same episode two votes on two screens.
    static func make(feedUrl: String, guid: String?, enclosureUrl: String?, generation: Int?,
                     kind: UltraRatingKind) -> UltraVoteTarget? {
        let guid = guid.flatMap { $0.isEmpty ? nil : $0 }
        let enclosureUrl = enclosureUrl.flatMap { $0.isEmpty ? nil : $0 }
        guard let generation, guid != nil || enclosureUrl != nil else { return nil }
        return UltraVoteTarget(feedUrl: feedUrl, guid: guid, enclosureUrl: guid == nil ? enclosureUrl : nil,
                               generation: generation, kind: kind)
    }

    /// The target for `subject` at `generation`: the feed's wire address, and the guid when there is one, else the audio address.
    static func make(subject: UltraSubject, generation: Int?, kind: UltraRatingKind) -> UltraVoteTarget? {
        make(feedUrl: subject.wireFeedUrl, guid: subject.guid, enclosureUrl: subject.audioUrl, generation: generation, kind: kind)
    }

    /// The target for one section of `result`, or nil when the section cannot be rated now: no answer is held, it is not ready,
    /// the server does not say ratings are open, or it carries no generation.
    static func forRating(subject: UltraSubject, result: UltraEpisodeState?, kind: UltraRatingKind) -> UltraVoteTarget? {
        guard let result, result.state == .ready, result.ratingsOpen else { return nil }
        return make(subject: subject, generation: result.generation, kind: kind)
    }
}

/// The listener's vote on one target as this device last wrote it. A nil `rating` is a clear, kept with its time so a later
/// write wins over an older vote sent late. Stored in its own shape; the wire body is built by the client method.
struct UltraVote: Codable, Equatable, Sendable {
    let target: UltraVoteTarget
    var rating: UltraRating?
    var comment: String?
    /// The app's language when the vote was written (e.g. "de").
    var locale: String
    /// The language of the Ultra text on screen when it was a translation; nil for the original.
    var shownLanguage: String?
    var updatedAt: Date
    /// Written here and not yet answered by the server: the vote is owed (`UltraVoteBook.pendingVotes`). Declared last so the
    /// memberwise init keeps working.
    var pending: Bool = false

    /// The longest reason, in Unicode code points (agreed with the server).
    static let commentLimit = 280

    /// How the server counts a reason's length: Unicode code points, not characters (a flag is one character, two points).
    static func codePoints(_ text: String) -> Int { text.unicodeScalars.count }

    /// `text` held at `commentLimit` code points while it is typed: whole characters only, and nothing trimmed.
    static func capped(_ text: String) -> String {
        guard codePoints(text) > commentLimit else { return text }
        var kept = ""
        var used = 0
        for character in text {
            let size = character.unicodeScalars.count
            guard used + size <= commentLimit else { break }
            kept.append(character)
            used += size
        }
        return kept
    }

    /// The reason as stored: trimmed, nil when blank, cut to `commentLimit` code points. The cut drops whole characters, so it
    /// never leaves half a flag or a letter without its accent. U+0000 is refused by the server and is dropped.
    static func cleanedComment(_ text: String) -> String? {
        let withoutNull = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "\u{0}" }))
        let cut = capped(withoutNull.trimmingCharacters(in: .whitespacesAndNewlines)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cut.isEmpty ? nil : cut
    }
}

/// The language each rated section of the results is shown in (`shownLanguage`: sent only when the section was shown
/// translated), nil for a section shown in the original. The chapters' language is the chapter titles', apart from this.
struct UltraShownLanguages: Equatable, Sendable {
    var summary: String? = nil
    var topics: String? = nil
    var moments: String? = nil

    /// `target` for each section the shown translation has text for, as the web's `UltraEpisodeTabs` decides: the summary when it
    /// has a summary or key points, the topics and the moments when it has any. `ultra` is nil while the originals show.
    static func shown(_ ultra: TranslatedUltraText?, in target: String) -> UltraShownLanguages {
        guard let ultra else { return UltraShownLanguages() }
        let hasSummary = !(ultra.summary ?? "").isEmpty || !(ultra.keyPoints ?? []).isEmpty
        return UltraShownLanguages(summary: hasSummary ? target : nil,
                                   topics: (ultra.topics ?? []).isEmpty ? nil : target,
                                   moments: (ultra.moments ?? []).isEmpty ? nil : target)
    }
}
