import Foundation
import os

/// RFC 3339 times on the Ultra wire (the sync contract "Times"), with or without fractional seconds.
enum UltraTime {
    /// `EpisodeAction.isoWithTZFractional`, then `EpisodeAction.isoWithTZ`; anything else, empty or nil → nil.
    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return EpisodeAction.isoWithTZFractional.date(from: raw) ?? EpisodeAction.isoWithTZ.date(from: raw)
    }
}

/// The allowance refusal's payload (402 `reason: "credits_exhausted"`).
struct UltraCreditsRefusal: Sendable, Equatable {
    let balance: Double?
    /// The wire's `needed` rounded up to whole allowance units; nil when absent, non-finite, negative or 1e15 and above.
    let needed: Int?
    /// When the allowance renews (the wire's `refillAt`), through `UltraTime.parse(_:)`.
    let refillAt: Date?

    private static let logger = Logger(subsystem: "com.yourpods", category: "ultra")

    init(balance: Double?, needed: Int?, refillAt: Date?) {
        self.balance = balance
        self.needed = needed
        self.refillAt = refillAt
    }

    /// Built in the 402 arm from the decoded body.
    init(_ info: PaymentRequiredInfo) {
        self.init(balance: info.balance,
                  needed: Self.wholeAllowance(info.needed),
                  refillAt: UltraTime.parse(info.refillAt))
    }

    /// `needed` as whole allowance units, rounded up. nil for anything that is not a usable amount: absent,
    /// non-finite, negative, or 1e15 and above, so `Int(_:)` can never trap on a hostile body.
    private static func wholeAllowance(_ raw: Double?) -> Int? {
        guard let raw else { return nil }
        guard raw.isFinite, raw >= 0, raw.rounded(.up) < 1e15 else {
            logger.debug("⟦ULTRA⟧ allowance refusal carried an unusable `needed`; treating it as unknown")
            return nil
        }
        return Int(raw.rounded(.up))
    }
}

// MARK: - Episode state and moments

/// An episode or request state word. A word the app does not know is kept
/// raw as `.unknown`, so a newer server never breaks decoding.
enum UltraState: Sendable, Equatable, Hashable {
    case ready, processing, available, failed, unavailable
    case unknown(String)

    /// The wire word as a case; any other word, `""` included, is `.unknown(raw)`.
    init(raw: String) {
        switch raw {
        case "ready": self = .ready
        case "processing": self = .processing
        case "available": self = .available
        case "failed": self = .failed
        case "unavailable": self = .unavailable
        default: self = .unknown(raw)
        }
    }

    /// The wire word.
    var raw: String {
        switch self {
        case .ready: "ready"
        case .processing: "processing"
        case .available: "available"
        case .failed: "failed"
        case .unavailable: "unavailable"
        case .unknown(let word): word
        }
    }
}

/// One key moment of an unlocked episode. Whole seconds into the publisher's audio.
struct UltraMoment: Sendable, Equatable, Decodable {      // required: id, startSec, endSec, title
    let id: String           // "ultra-moment:<uuid>", opaque, verbatim
    let startSec: Int
    let endSec: Int
    let title: String
    let quote: String?       // the wire's "" reads as nil
    /// The topic this moment lies inside one part of; nil for a standalone moment. Verbatim,
    /// `ultra-topic:<uuid>`. It can name a topic that was dropped for bad parts: such a moment draws no link.
    var topicId: String? = nil
    /// Whether this listener has marked the moment done. Absent or not a boolean reads as false.
    var played: Bool = false
}

/// One range of a topic: whole seconds into the publisher's audio, half-open, so it plays from
/// `startSec` up to `endSec`. Two parts may touch.
struct UltraPart: Sendable, Equatable, Hashable, Decodable {     // required: startSec, endSec
    let startSec: Int
    let endSec: Int
}

/// One topic of a ready episode: a subject told in 1...6 stretches of the episode.
struct UltraTopic: Sendable, Equatable, Decodable {      // required: id, title, parts
    let id: String          // "ultra-topic:<uuid>", opaque, verbatim
    let title: String
    let summary: String?    // the wire's "" reads as nil
    let parts: [UltraPart]
    /// The parts added up, as the server sent it. A label only: the time line is drawn from `parts`.
    let totalSec: Int?
    var played: Bool        // absent or not a boolean → false; `UltraStore.markPlayedLocally` sets it on a finished topic
    /// Why the topic matters, one sentence in the episode's own language. Absent when the wire omits it or sends an
    /// empty or non-string value; after an applied re-run a new topic usually has none.
    var why: String? = nil

    /// 1...6 parts, each `0 <= startSec < endSec`, in order, never overlapping (touching is allowed).
    /// A topic that fails this is dropped on decode and never played as an episode.
    static func partsAreValid(_ parts: [UltraPart]) -> Bool {
        guard (1...6).contains(parts.count),
              parts.allSatisfy({ 0 <= $0.startSec && $0.startSec < $0.endSec }) else { return false }
        return zip(parts, parts.dropFirst()).allSatisfy { $1.startSec >= $0.endSec }
    }
}

/// One person on the episode (`roster`). The roster says who is on the episode, never which voice is whose.
struct UltraPerson: Sendable, Equatable, Decodable {      // required: name (non-empty)
    /// `role` as sent: `"host"`, `"guest"`, and anything else (empty, unknown, missing or not a string) is `.other`, which draws no
    /// role label.
    enum Role: Sendable, Equatable { case host, guest, other }
    let name: String
    let role: Role
}

/// One key point with what the screen draws around it (`keyPointDetails`). The ids are links to a moment or a topic of the same
/// response: a source card is drawn from them only, never by time. An applied topics re-run clears them but keeps `text` and `why`.
struct UltraKeyPointDetail: Sendable, Equatable, Decodable {      // required: text (non-empty)
    let text: String
    let why: String?        // the wire's "" reads as nil
    let momentId: String?   // "ultra-moment:<uuid>", verbatim; the wire's "" reads as nil
    let topicId: String?    // "ultra-topic:<uuid>", verbatim; the wire's "" reads as nil
}

/// A claim made under one chapter of Ultra's chapters file (`chapterNotes`). Whole seconds. It is matched to a chapter by
/// `chapterStartSec` (the chapter's `startTime` truncated), and it is read-only: shown on the episode screen only.
struct UltraChapterNote: Sendable, Equatable, Decodable {      // required: chapterStartSec, startSec, claim (non-empty)
    let chapterStartSec: Int
    let startSec: Int
    let speaker: String?    // the wire's "" reads as nil; a note with none has no byline
    let claim: String
    let basis: String?      // the wire's "" reads as nil
}

/// One sponsor heard in an episode (`sponsors`). A name, and nothing else: no link, logo or offer.
struct UltraSponsor: Sendable, Equatable, Decodable {      // required: name (non-empty)
    let name: String
}

/// The episode state object, as a list entry or in full after an unlock.
struct UltraEpisodeState: Sendable, Equatable, Decodable {  // required: guid, state
    let guid: String
    let enclosureUrl: String?
    var state: UltraState        // `var`: the six fields a request row sets (`UltraStore.merge`)
    var stage: String?
    var delayed: Bool?
    var estimatedCredits: Int?   // `var` only so a test can set it; a request row never writes it
    var reason: String?
    let generation: Int?
    let language: String?
    let measuredDurationSec: Int?
    let contentLength: Int?
    let summary: String?
    let keyPoints: [String]?     // blanks kept as sent; non-string elements dropped
    var moments: [UltraMoment]?  // lossy; `UltraStore.markPlayedLocally` sets `played` on a finished one
    let transcriptUrl: String?
    let chaptersUrl: String?
    var charged: Int?            // `var`: see `state`
    var cacheHit: Bool?
    /// Nil when the wire has no `topics`; `[]` when it has some and none survived decoding (the
    /// Topics tab is decided by `isEmpty`). A topic that cannot be decoded, or whose parts are invalid, is dropped.
    var topics: [UltraTopic]? = nil
    /// The picker gave up on this episode; only a literal `true` counts.
    var topicsOmitted: Bool = false
    /// A re-run is pending, so the apps re-read the episode; only a literal `true` counts.
    var topicsRetrying: Bool = false
    /// Whether the server accepts ratings right now. It is present only while ratings are open, so absent is closed,
    /// and only a literal `true` counts.
    var ratingsOpen: Bool = false
    /// This listener's live votes on this result. Nil when the wire has no `feedback`; a vote that cannot be read is
    /// dropped alone.
    var feedback: [UltraFeedbackVote]? = nil
    // The episode screen's fields, on a `ready` episode's single-episode form only. Each is
    // nil when absent: the server omits them, never sends `null` or `[]`.

    /// Who is on the episode. A person that cannot be read is dropped alone.
    var roster: [UltraPerson]? = nil
    /// The one-sentence bottom line, in the episode's own language. The wire's "" reads as nil.
    var bottomLine: String? = nil
    /// The key points with their why lines and source ids. All or nothing: one element that cannot be read makes this nil, so the
    /// list never shrinks and keeps its by-position alignment with `keyPoints` (and with a translation of them).
    var keyPointDetails: [UltraKeyPointDetail]? = nil
    /// The claims under Ultra's chapters. A note that cannot be read is dropped alone.
    var chapterNotes: [UltraChapterNote]? = nil
    /// The sponsors heard in the episode, in the order first heard: `"sponsors": [{"name": "…"}]`. Nil when the wire has none (absent,
    /// `null`, not an array); a sponsor with no usable name is dropped alone.
    var sponsors: [UltraSponsor]? = nil
}

// MARK: - Ratings

/// One of the listener's votes as the server holds it: in the `feedback` list of `GET /ultra/episode`, and as the answer to
/// `POST`/`DELETE /ultra/feedback`. A nil `rating` is a vote that was cleared (the answer to a DELETE).
struct UltraFeedbackVote: Sendable, Equatable, Decodable {      // required: target.kind, clientUpdatedAt
    let kind: UltraRatingKind
    let rating: UltraRating?
    let comment: String?     // the wire's "" reads as nil
    let clientUpdatedAt: Date
}

extension UltraFeedbackVote {
    /// Throws for a `target.kind` this build does not know, for a `rating` that is not `"up"` or `"down"` (absent or null is
    /// none), and for a missing or unreadable `clientUpdatedAt`; the episode's lossy `feedback` list then drops this vote alone.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let target = try c.nestedContainer(keyedBy: UltraKey.self, forKey: UltraKey("target"))
        let rawKind = try target.requiredString("kind")
        guard let kind = UltraRatingKind(rawValue: rawKind) else {
            throw DecodingError.dataCorruptedError(
                forKey: UltraKey("kind"), in: target, debugDescription: "a vote target kind this build does not know")
        }
        let rating: UltraRating?
        switch try c.decodeIfPresent(String.self, forKey: UltraKey("rating")) {
        case nil: rating = nil
        case "up": rating = .up
        case "down": rating = .down
        default:
            throw DecodingError.dataCorruptedError(
                forKey: UltraKey("rating"), in: c, debugDescription: "`rating` is neither `up` nor `down`")
        }
        guard let clientUpdatedAt = c.lenientTime("clientUpdatedAt") else {
            throw DecodingError.dataCorruptedError(
                forKey: UltraKey("clientUpdatedAt"), in: c, debugDescription: "`clientUpdatedAt` is missing or not a time")
        }
        self.init(kind: kind, rating: rating, comment: c.lenientString("comment").flatMap { $0.isEmpty ? nil : $0 },
                  clientUpdatedAt: clientUpdatedAt)
    }
}

extension UltraMoment {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let id = try c.requiredString("id")
        let startSec = try c.requiredInt("startSec")
        let endSec = try c.requiredInt("endSec")
        let title = try c.requiredString("title")
        let quote = c.lenientString("quote").flatMap { $0.isEmpty ? nil : $0 }
        self.init(id: id, startSec: startSec, endSec: endSec, title: title, quote: quote,
                  topicId: c.lenientString("topicId"), played: c.lenientBool("played") ?? false)
    }
}

extension UltraPart {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(startSec: try c.requiredInt("startSec"), endSec: try c.requiredInt("endSec"))
    }
}

extension UltraTopic {
    /// Throws for a missing `id` or `title`, for `parts` that are absent, not an array or hold any element that
    /// cannot be read, and for parts that do not satisfy `partsAreValid(_:)`; the episode's lossy `topics` list
    /// then drops this topic and counts it. `parts` is read strictly: a topic with one unreadable part is dropped
    /// whole, never shrunk to the parts that did decode (it would play less than the topic it names).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let id = try c.requiredString("id")
        let title = try c.requiredString("title")
        let parts = try c.decode([UltraPart].self, forKey: UltraKey("parts"))
        guard Self.partsAreValid(parts) else {
            throw DecodingError.dataCorruptedError(
                forKey: UltraKey("parts"), in: c, debugDescription: "the topic's parts break the topic part rules")
        }
        self.init(id: id, title: title,
                  summary: c.lenientString("summary").flatMap { $0.isEmpty ? nil : $0 },
                  parts: parts, totalSec: c.lenientInt("totalSec"), played: c.lenientBool("played") ?? false,
                  why: c.lenientNonEmptyString("why"))
    }
}

extension UltraPerson {
    /// Throws for a missing, non-string or empty `name`; the episode's lossy `roster` list then drops this person alone.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let role: Role
        switch c.lenientString("role") {
        case "host": role = .host
        case "guest": role = .guest
        default: role = .other
        }
        self.init(name: try c.requiredNonEmptyString("name"), role: role)
    }
}

extension UltraKeyPointDetail {
    /// Throws for a missing, non-string or empty `text`; the episode's `keyPointDetails` is then nil as a whole.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(text: try c.requiredNonEmptyString("text"), why: c.lenientNonEmptyString("why"),
                  momentId: c.lenientNonEmptyString("momentId"), topicId: c.lenientNonEmptyString("topicId"))
    }
}

extension UltraSponsor {
    /// Throws for a missing, non-string or empty `name`; the episode's lossy `sponsors` list then drops this sponsor alone. Any other
    /// key on the element is ignored.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(name: try c.requiredNonEmptyString("name"))
    }
}

extension UltraChapterNote {
    /// Throws for a `chapterStartSec` or `startSec` that is not a number, and for a missing, non-string or empty `claim`; the
    /// episode's lossy `chapterNotes` list then drops this note alone.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(chapterStartSec: try c.requiredInt("chapterStartSec"), startSec: try c.requiredInt("startSec"),
                  speaker: c.lenientNonEmptyString("speaker"), claim: try c.requiredNonEmptyString("claim"),
                  basis: c.lenientNonEmptyString("basis"))
    }
}

extension UltraEpisodeState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let guid = try c.requiredString("guid")
        let state = UltraState(raw: try c.requiredString("state"))
        self.init(
            guid: guid,
            enclosureUrl: c.lenientString("enclosureUrl"),
            state: state,
            stage: c.lenientString("stage"),
            delayed: c.lenientBool("delayed"),
            estimatedCredits: c.lenientInt("estimatedCredits"),
            reason: c.lenientString("reason"),
            generation: c.lenientInt("generation"),
            language: c.lenientString("language"),
            measuredDurationSec: c.lenientInt("measuredDurationSec"),
            contentLength: c.lenientInt("contentLength"),
            summary: c.lenientString("summary"),
            keyPoints: c.lenientList(String.self, "keyPoints", what: "key point"),
            moments: c.lenientList(UltraMoment.self, "moments", what: "moment"),
            transcriptUrl: c.lenientString("transcriptUrl"),
            chaptersUrl: c.lenientString("chaptersUrl"),
            charged: c.lenientInt("charged"),
            cacheHit: c.lenientBool("cacheHit"),
            topics: c.lenientList(UltraTopic.self, "topics", what: "topic"),
            topicsOmitted: c.lenientBool("topicsOmitted") ?? false,
            topicsRetrying: c.lenientBool("topicsRetrying") ?? false,
            ratingsOpen: c.lenientBool("ratingsOpen") ?? false,
            feedback: c.lenientList(UltraFeedbackVote.self, "feedback", what: "vote"),
            roster: c.lenientList(UltraPerson.self, "roster", what: "person"),
            bottomLine: c.lenientNonEmptyString("bottomLine"),
            keyPointDetails: c.strictList(UltraKeyPointDetail.self, "keyPointDetails", what: "key point detail"),
            chapterNotes: c.lenientList(UltraChapterNote.self, "chapterNotes", what: "chapter note"),
            sponsors: c.lenientList(UltraSponsor.self, "sponsors", what: "sponsor"))
    }
}

// MARK: - Lenient decoding (file-private)

private let ultraWireLog = Logger(subsystem: "com.yourpods", category: "ultra")

/// A coding key that is any string, so each decoder reads only the keys it names and ignores the rest.
private struct UltraKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// One element of a wire list, decoded on its own: a bad element is `nil` instead of failing the list.
/// (An unkeyed container does not advance past an element that throws, so a decode loop would never end.)
private struct UltraLossy<Element: Decodable>: Decodable {
    let value: Element?
    init(from decoder: Decoder) {
        value = try? Element(from: decoder)
    }
}

private extension KeyedDecodingContainer where K == UltraKey {
    func requiredString(_ key: String) throws -> String {
        try decode(String.self, forKey: UltraKey(key))
    }

    func requiredInt(_ key: String) throws -> Int {
        guard let value = lenientInt(key) else {
            throw DecodingError.dataCorruptedError(
                forKey: UltraKey(key), in: self, debugDescription: "`\(key)` is missing or not a number")
        }
        return value
    }

    func requiredNonEmptyString(_ key: String) throws -> String {
        let value = try requiredString(key)
        guard !value.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: UltraKey(key), in: self, debugDescription: "`\(key)` is empty")
        }
        return value
    }

    /// A string; nil when the key is absent, null or not a string.
    func lenientString(_ key: String) -> String? {
        try? decodeIfPresent(String.self, forKey: UltraKey(key))
    }

    /// A string; nil when the key is absent, null, not a string or empty.
    func lenientNonEmptyString(_ key: String) -> String? {
        lenientString(key).flatMap { $0.isEmpty ? nil : $0 }
    }

    func lenientBool(_ key: String) -> Bool? {
        try? decodeIfPresent(Bool.self, forKey: UltraKey(key))
    }

    /// A whole number, or a JSON number with a fraction (floored). Nil when absent, null, not a number or
    /// beyond ±1e15, so `Int(_:)` can never trap. (Every whole number below 1e15 is exact as a `Double`.)
    func lenientInt(_ key: String) -> Int? {
        guard let number = try? decodeIfPresent(Double.self, forKey: UltraKey(key)),
              number.isFinite, abs(number) < 1e15 else { return nil }
        return Int(number.rounded(.down))
    }

    /// A list whose bad elements are dropped (and counted in the log), never the list. Nil when the key
    /// is absent, null or not an array.
    func lenientList<Element: Decodable>(_ type: Element.Type, _ key: String, what: String) -> [Element]? {
        guard let wrapped = try? decodeIfPresent([UltraLossy<Element>].self, forKey: UltraKey(key)) else {
            return nil
        }
        let kept = wrapped.compactMap(\.value)
        if kept.count != wrapped.count {
            ultraWireLog.notice("⟦ULTRA⟧ dropped \(wrapped.count - kept.count) undecodable \(what, privacy: .public) element(s)")
        }
        return kept
    }

    /// A list that is all or nothing: nil when the key is absent, null or not an array, **or when any element fails** (that is counted
    /// in the log). For a list that must keep its by-position alignment with another one, which a dropped element would break.
    func strictList<Element: Decodable>(_ type: Element.Type, _ key: String, what: String) -> [Element]? {
        guard let wrapped = try? decodeIfPresent([UltraLossy<Element>].self, forKey: UltraKey(key)) else {
            return nil
        }
        let kept = wrapped.compactMap(\.value)
        guard kept.count == wrapped.count else {
            ultraWireLog.notice("⟦ULTRA⟧ dropped \(what, privacy: .public) list: \(wrapped.count - kept.count) undecodable element(s)")
            return nil
        }
        return kept
    }
}

// MARK: - A podcast's episode list

/// `feed` of the per-podcast read: present only when the podcast cannot be processed at all.
struct UltraFeedInfo: Sendable, Equatable, Decodable {
    let supported: Bool          // absent → true
    let reason: String?
}

/// `GET /ultra/episodes?feedUrl=`.
struct UltraFeedEpisodes: Sendable, Equatable, Decodable {
    let following: Bool          // absent or wrong-typed → false
    let episodes: [UltraEpisodeState]   // lossy; absent → []
    let feed: UltraFeedInfo?     // the decoder sets UltraFeedInfo(supported: true, reason: nil) when absent or undecodable
    /// True when the podcast is one of the server's showcase feeds ("always present"). Absent or wrong-typed → false.
    /// Declared last and defaulted so the memberwise initializer keeps its existing call sites.
    var showcase: Bool = false
}

/// One feed of the showcase list.
struct UltraShowcaseFeed: Sendable, Equatable, Decodable {     // required: feedUrl
    let feedUrl: String
    let title: String            // absent, null or not a string → ""
}

/// `GET /ultra/showcase`: the podcasts whose ready Ultra results every YourPods account may read.
struct UltraShowcaseAnswer: Sendable, Equatable, Decodable {
    let feeds: [UltraShowcaseFeed]   // lossy; absent → []
}

/// One entry of the requests list.
struct UltraRequest: Sendable, Equatable, Decodable {      // required: id, feedUrl, guid, state
    let id: String
    let feedUrl: String
    let guid: String
    let enclosureUrl: String?
    let title: String?
    let state: UltraState
    let stage: String?
    let delayed: Bool?
    let reason: String?
    let source: String?          // "tap" | "follow" | other, kept raw
    let createdAt: Date?
    let settledAt: Date?
    let charged: Int?
    let cacheHit: Bool?
    /// The podcast's title as the server knows it: absent, never `""`. Decode only; a podcast is named by the
    /// library's title first (`UltraPageSections.podcastName`).
    var podcastTitle: String? = nil
}

/// `GET /ultra/requests`.
struct UltraRequestsAnswer: Sendable, Equatable, Decodable {
    let requests: [UltraRequest]   // lossy; absent → []
    let timestamp: Date?
    /// How many rows the server sent, the ones this build could not read included; nil when built in code. A list is short
    /// by this count, never by `requests.count`.
    var listedCount: Int? = nil
    var retryAfterSec: Int? = nil  // set by the client from the header; not decoded
}

extension UltraFeedInfo {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(supported: c.lenientBool("supported") ?? true, reason: c.lenientString("reason"))
    }
}

extension UltraFeedEpisodes {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let feed = try? c.decodeIfPresent(UltraFeedInfo.self, forKey: UltraKey("feed"))
        self.init(
            following: c.lenientBool("following") ?? false,
            episodes: c.lenientList(UltraEpisodeState.self, "episodes", what: "episode") ?? [],
            feed: feed ?? UltraFeedInfo(supported: true, reason: nil),
            showcase: c.lenientBool("showcase") ?? false)
    }
}

extension UltraShowcaseFeed {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let feedUrl = try c.requiredString("feedUrl")
        self.init(feedUrl: feedUrl, title: c.lenientString("title") ?? "")
    }
}

extension UltraShowcaseAnswer {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(feeds: c.lenientList(UltraShowcaseFeed.self, "feeds", what: "showcase feed") ?? [])
    }
}

extension UltraRequest {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let id = try c.requiredString("id")
        let feedUrl = try c.requiredString("feedUrl")
        let guid = try c.requiredString("guid")
        let state = UltraState(raw: try c.requiredString("state"))
        self.init(
            id: id,
            feedUrl: feedUrl,
            guid: guid,
            enclosureUrl: c.lenientString("enclosureUrl"),
            title: c.lenientString("title"),
            state: state,
            stage: c.lenientString("stage"),
            delayed: c.lenientBool("delayed"),
            reason: c.lenientString("reason"),
            source: c.lenientString("source"),
            createdAt: c.lenientTime("createdAt"),
            settledAt: c.lenientTime("settledAt"),
            charged: c.lenientInt("charged"),
            cacheHit: c.lenientBool("cacheHit"),
            podcastTitle: c.podcastTitle())
    }
}

extension UltraRequestsAnswer {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(
            requests: c.lenientList(UltraRequest.self, "requests", what: "request") ?? [],
            timestamp: c.lenientTime("timestamp"),
            listedCount: (try? c.decodeIfPresent([UltraLossy<UltraRequest>].self, forKey: UltraKey("requests")))?.count)
    }
}

private extension KeyedDecodingContainer where K == UltraKey {
    /// An RFC 3339 time (`UltraTime.parse`); nil when absent, wrong-typed or unparseable.
    func lenientTime(_ key: String) -> Date? {
        UltraTime.parse(lenientString(key))
    }

    /// `podcastTitle`; nil when absent, null, not a string or blank.
    func podcastTitle() -> String? {
        lenientString("podcastTitle").flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
}

// MARK: - Credits and follows

/// `GET /ultra/credits`. The balance, rates and period; the app never computes a balance itself.
struct UltraCredits: Sendable, Equatable, Decodable {      // required: balance, creditsPerMinute, minCharge, defaultEstimateMin
    var balance: Double            // `var`: the store adopts a refusal's balance
    let allowance: Double?
    let periodStart: Date?
    let refillAt: Date?
    let creditsPerMinute: Double
    let cacheHitFraction: Double?
    let minCharge: Int
    let defaultEstimateMin: Int
    let supportedLanguages: [String]?
    /// Enhanced sharing's count (`enhancedShares`). Nil while the server's switch is closed, which is how the
    /// server says the feature is off: the app then offers no Enhanced share item.
    var enhancedShares: UltraEnhancedShares? = nil
}

/// `enhancedShares` on `GET /ultra/credits`: the period's limit of distinct episodes, how many the account has enhanced,
/// and when the count resets (the same instant as `refillAt`). It counts shares, not allowance.
struct UltraEnhancedShares: Sendable, Equatable {
    let limit: Int
    let used: Int
    let resetsAt: Date?

    /// The episodes the account can still enhance this period, never below 0.
    var left: Int { max(0, limit - max(0, used)) }
}

/// One follow: `pausedSince` is set while the server has paused automatic processing for it.
struct UltraFollow: Sendable, Equatable, Decodable {       // required: feedUrl
    let feedUrl: String
    let createdAt: Date?
    let pausedSince: Date?
    /// The podcast's title as the server knows it, as on a request. Decode only.
    var podcastTitle: String? = nil
}

/// `GET /ultra/follows`'s envelope. It exists so the follows list is
/// as lossy as every other list; `YourPodsProClient.follows()` decodes through it.
struct UltraFollowsAnswer: Sendable, Equatable, Decodable {
    let follows: [UltraFollow]   // lossy; absent → []
}

extension UltraCredits {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let balance = try c.requiredDouble("balance")
        let creditsPerMinute = try c.requiredDouble("creditsPerMinute")
        let minCharge = try c.requiredInt("minCharge")
        let defaultEstimateMin = try c.requiredInt("defaultEstimateMin")
        self.init(
            balance: balance,
            allowance: c.lenientDouble("allowance"),
            periodStart: c.lenientTime("periodStart"),
            refillAt: c.lenientTime("refillAt"),
            creditsPerMinute: creditsPerMinute,
            cacheHitFraction: c.lenientDouble("cacheHitFraction"),
            minCharge: minCharge,
            defaultEstimateMin: defaultEstimateMin,
            supportedLanguages: c.lenientList(String.self, "supportedLanguages", what: "language"))
        enhancedShares = UltraEnhancedShares(in: c)
    }
}

extension UltraEnhancedShares {
    /// `enhancedShares` read defensively: nil (the feature off) when it is absent, null, not an object, or lacks a whole `limit`
    /// or `used`; an unreadable `resetsAt` is only a missing date. Never fails the credits.
    fileprivate init?(in credits: KeyedDecodingContainer<UltraKey>) {
        guard let shares = try? credits.nestedContainer(keyedBy: UltraKey.self, forKey: UltraKey("enhancedShares")),
              let limit = shares.lenientInt("limit"), let used = shares.lenientInt("used") else { return nil }
        self.init(limit: limit, used: used, resetsAt: shares.lenientTime("resetsAt"))
    }
}

extension UltraFollow {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        let feedUrl = try c.requiredString("feedUrl")
        self.init(feedUrl: feedUrl, createdAt: c.lenientTime("createdAt"), pausedSince: c.lenientTime("pausedSince"),
                  podcastTitle: c.podcastTitle())
    }
}

extension UltraFollowsAnswer {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: UltraKey.self)
        self.init(follows: c.lenientList(UltraFollow.self, "follows", what: "follow") ?? [])
    }
}

private extension KeyedDecodingContainer where K == UltraKey {
    func requiredDouble(_ key: String) throws -> Double {
        try decode(Double.self, forKey: UltraKey(key))
    }

    /// A number (an integer reads as a `Double` too); nil when absent, null or not a number.
    func lenientDouble(_ key: String) -> Double? {
        try? decodeIfPresent(Double.self, forKey: UltraKey(key))
    }
}

// MARK: - Plain value types

/// An unlock's answer: the state object plus the `Retry-After` the client read from the header.
struct UltraEpisodeAnswer: Sendable, Equatable {          // built by the client, never decoded
    let state: UltraEpisodeState
    let retryAfterSec: Int?
}

/// A refusal the server explained with a `reason` word: `status` is the HTTP status.
struct UltraRefusal: Error, Sendable, Equatable {
    let status: Int
    let reason: String
}

/// What an unlock attempt was refused with, as the card reads it.
enum UltraAttemptRefusal: Sendable, Equatable {
    case reason(String?)                  // UltraRefusal → .reason(r.reason); transport/unknown → .reason(nil)
    case allowance(UltraCreditsRefusal)
}

/// The in-flight or last-refused unlock for one episode, kept by the store.
struct UltraAttempt: Sendable, Equatable {
    var submitting: Bool = false
    var refusal: UltraAttemptRefusal? = nil
    var answer: UltraEpisodeState? = nil
}
