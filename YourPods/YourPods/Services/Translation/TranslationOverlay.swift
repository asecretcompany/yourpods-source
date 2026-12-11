import Foundation

/// What the screen shows for an episode that has a translation, and whether that translation is fresh
/// (the sync contract). The overlay is display only: it returns the translated string where there is one
/// and leaves the original to the caller. A part the translation lacks, and a translated string that is
/// exactly `""`, count as absent, so the original shows (the web's `translationOverlay.ts` reads the same
/// way; a whitespace-only string is not empty). Notes, runs, clips and seeking never read these values.
///
/// Every function is pure and cheap. Only the builders, `chapterTitles(_:)` and `ultra(_:)`, are kept off the per-tick path: the
/// episode model builds them once when its translation changes. The lookups (`title`, `chapterTitle(for:in:)`) read what
/// they built.
enum TranslationOverlay {
    /// How far apart a translated chapter's start and the shown chapter's start may be and still be the
    /// same chapter, since the chapter sources do not round a start the same way.
    private static let chapterStartTolerance = 0.5

    /// The translated title, or `original` when there is no translation or its title is empty.
    static func title(_ original: String, _ text: TranslationText?) -> String {
        nonEmpty(text?.title) ?? original
    }

    /// Translated chapter titles keyed by `startSec`. An entry with an empty title is dropped first, so it
    /// never shadows a real title nearby; then the first entry wins when two share a start.
    static func chapterTitles(_ text: TranslationText?) -> [Double: String] {
        let chapters = (text?.chapters ?? []).filter { !$0.title.isEmpty }
        return Dictionary(chapters.map { ($0.startSec, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    /// The translated title for `chapter`: the entry at its exact start, else the nearest one within half a
    /// second (the earlier start when two are equally near), else nil so the caller shows the chapter's own
    /// title.
    static func chapterTitle(for chapter: Chapter, in titles: [Double: String]) -> String? {
        if let exact = titles[chapter.startTime] { return exact }
        let near = titles.keys.lazy
            .filter { abs($0 - chapter.startTime) <= chapterStartTolerance }
            .min { lhs, rhs in
                let (left, right) = (abs(lhs - chapter.startTime), abs(rhs - chapter.startTime))
                return left == right ? lhs < rhs : left < right
            }
        return near.flatMap { titles[$0] }
    }

    /// The translated Ultra text, or nil when the translation carries none.
    static func ultra(_ text: TranslationText?) -> UltraTextOverlay? {
        text?.ultra.map(UltraTextOverlay.init)
    }

    /// Whether the episode's text changed under `record` since it was translated. For translation records
    /// only: a transcript has no freshness, and a transcript record has no `source.title`, so passed
    /// here it would read out of date every time. A part the episode has now (non-nil in `current`) that
    /// differs from the record's `source` counts as changed, and a part the record never hashed counts as
    /// different. A part the episode no longer has is ignored. Advisory: it labels the translation "may be
    /// out of date" and never hides it.
    static func isOutOfDate(_ record: TranslationRecord, current: TranslationSourceHashes) -> Bool {
        let saved = record.source
        return differs(current.title, saved?.title)
            || differs(current.description, saved?.description)
            || differs(current.chapters, saved?.chapters)
            || differs(current.ultraGeneration, saved?.ultraGeneration)
    }

    /// `text` unless it is absent or exactly `""`.
    fileprivate static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// True when the episode has `now` and `saved` is not the same value (including absent).
    private static func differs<Value: Equatable>(_ now: Value?, _ saved: Value?) -> Bool {
        guard let now else { return false }
        return now != saved
    }
}

/// The translated Ultra text, looked up by id so a row the episode no longer has is ignored. Every lookup
/// falls back to the original when the translation has nothing for it: a part that is absent or exactly
/// `""` is left out. Key points have no ids, so one empty point drops the whole list (as on the web).
struct UltraTextOverlay: Equatable, Sendable {
    let summary: String?
    let momentTitles: [String: String]
    let topicTitles: [String: String]
    let topicSummaries: [String: String]
    private let keyPoints: [String]?

    /// Builds the lookups from a translation's Ultra part. The first row wins when two share an id; a row's
    /// title and summary are then judged on their own, so an empty title leaves its summary in place.
    init(_ ultra: TranslatedUltraText) {
        summary = TranslationOverlay.nonEmpty(ultra.summary)
        keyPoints = ultra.keyPoints.flatMap { $0.contains(where: \.isEmpty) ? nil : $0 }
        let moments = Self.firstPerId(ultra.moments)
        let topics = Self.firstPerId(ultra.topics)
        momentTitles = moments.compactMapValues { TranslationOverlay.nonEmpty($0.title) }
        topicTitles = topics.compactMapValues { TranslationOverlay.nonEmpty($0.title) }
        topicSummaries = topics.compactMapValues { TranslationOverlay.nonEmpty($0.summary) }
    }

    /// The rows by id. The first row wins when two share an id, so a later duplicate never lends its summary.
    private static func firstPerId(_ items: [TranslatedUltraItem]?) -> [String: TranslatedUltraItem] {
        Dictionary((items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The translated key point at `index`, only when the translation has exactly `count` of them. Key points
    /// have no id, so a different count means the Ultra result changed shape and the originals are shown.
    func keyPoint(at index: Int, of count: Int) -> String? {
        guard let keyPoints, keyPoints.count == count, keyPoints.indices.contains(index) else { return nil }
        return keyPoints[index]
    }
}
