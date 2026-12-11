import Foundation
import OSLog

/// The text of one episode that a translation covers: the title, the show notes, the chapter titles
/// and, when the episode was unlocked for Ultra, its summary, key points, moment titles and topics.
struct EpisodeTextSource: Equatable, Sendable {
    var title: String
    var descriptionHtml: String?
    var chapters: [TranslatedChapter]
    var ultra: UltraTextSource?
    /// The feed's language as a bare tag, when the feed declared one.
    var sourceLanguage: String?

    /// The hashes of this text, so a later edit of the source shows as stale. Computed on every read (SHA-256 over
    /// the notes and chapters): read it when a sheet or a job asks, never per playback tick.
    var hashes: TranslationSourceHashes {
        TranslationHashes.current(
            title: title, description: descriptionHtml,
            chapters: chapters.map { (startSec: $0.startSec, title: $0.title) },
            ultraGeneration: ultra?.generation)
    }

    /// A cheap check: true only when the job would certainly throw `nothingToTranslate` (the title has no letter and there
    /// are no notes (a blank string is none), no chapters and no Ultra text). False does not promise there is anything to
    /// send: notes that are only a link still end in `nothingToTranslate`.
    var isEmpty: Bool {
        !title.contains(where: \.isLetter)
            && !(descriptionHtml?.contains { !$0.isWhitespace } ?? false)
            && chapters.isEmpty
            && ultra == nil
    }

    /// The source of `episode`: its title and notes exactly as received (the notes' hash is of this string), the
    /// chapters that are not hidden, and the feed's language.
    ///
    /// Build it when a sheet or a job asks for it, never per playback tick: it copies the notes and walks
    /// the chapters.
    @MainActor
    init(episode: Episode, chapters: [Chapter], ultra: UltraEpisodeState?) {
        self.init(
            title: episode.title,
            descriptionHtml: episode.episodeDescription,
            chapters: chapters.filter { !$0.isHidden }.map { TranslatedChapter(startSec: $0.startTime, title: $0.title) },
            ultra: ultra.flatMap { UltraTextSource(state: $0) },
            sourceLanguage: TranslationLanguage.bareTag(episode.podcast?.language))
    }

    init(title: String, descriptionHtml: String?, chapters: [TranslatedChapter], ultra: UltraTextSource?, sourceLanguage: String?) {
        self.title = title
        self.descriptionHtml = descriptionHtml
        self.chapters = chapters
        self.ultra = ultra
        self.sourceLanguage = sourceLanguage
    }
}

/// The Ultra text of an episode that a translation covers. A moment's spoken quote is never part of it.
struct UltraTextSource: Equatable, Sendable {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    var generation: Int
    var summary: String?
    var keyPoints: [String]
    var moments: [TranslatedUltraItem]
    var topics: [TranslatedUltraItem]

    init(generation: Int, summary: String?, keyPoints: [String], moments: [TranslatedUltraItem], topics: [TranslatedUltraItem]) {
        self.generation = generation
        self.summary = summary
        self.keyPoints = keyPoints
        self.moments = moments
        self.topics = topics
    }

    /// Nil when the state has no generation: the record's `ultraGeneration` is how a newer run shows an old
    /// translation as stale, so there is nothing to bind it to.
    init?(state: UltraEpisodeState) {
        guard let generation = state.generation else {
            Self.log.debug("Ultra text skipped: the episode state has no generation")
            return nil
        }
        self.init(
            generation: generation,
            summary: state.summary,
            keyPoints: state.keyPoints ?? [],
            moments: (state.moments ?? []).map { TranslatedUltraItem(id: $0.id, title: $0.title) },
            topics: (state.topics ?? []).map { TranslatedUltraItem(id: $0.id, title: $0.title, summary: $0.summary) })
    }
}

/// What `EpisodeTextTranslation.translate` made: the translated text, the hashes of the source it came from, and
/// the language it was translated from.
struct TranslationResult: Equatable, Sendable {
    let text: TranslationText
    let hashes: TranslationSourceHashes
    let sourceLanguage: String?
}

enum EpisodeTextTranslation {
    private static let log = Logger(subsystem: "com.yourpods", category: "translation")

    /// Reads the answer back in the order the strings were laid out.
    private struct Reader {
        let strings: [String]
        var position = 0

        mutating func next() -> String {
            defer { position += 1 }
            return strings[position]
        }

        mutating func next(_ count: Int) -> [String] {
            (0..<count).map { _ in next() }
        }
    }

    /// Translates `source` in one batch. The strings are laid out in document order: the title, the show notes'
    /// strings, the chapter titles, then the Ultra summary, key points, moment titles and each topic's title and
    /// summary. A string with no letter is kept as it is and not sent.
    ///
    /// Throws `nothingToTranslate` when no string has a letter, and `countMismatch` when the answer is not the
    /// size of the ask: nothing is guessed. Whatever the translator throws reaches the caller unchanged.
    @MainActor
    static func translate(_ source: EpisodeTextSource, with translator: some TextTranslating) async throws -> TranslationResult {
        let notes = source.descriptionHtml.map { ShowNotesBlocks(html: $0) }
        let noteStrings = notes?.strings ?? []

        var slots: [String] = [source.title]
        slots += noteStrings
        slots += source.chapters.map(\.title)
        if let ultra = source.ultra {
            if let summary = ultra.summary { slots.append(summary) }
            slots += ultra.keyPoints
            slots += ultra.moments.map(\.title)
            for topic in ultra.topics {
                slots.append(topic.title)
                if let summary = topic.summary { slots.append(summary) }
            }
        }

        let sent = slots.indices.filter { slots[$0].contains(where: \.isLetter) }
        guard !sent.isEmpty else {
            log.debug("Translation skipped: no string of the episode has a letter")
            throw TextTranslationError.nothingToTranslate
        }
        let batch = try await translator.translate(sent.map { slots[$0] })
        guard batch.texts.count == sent.count else {
            log.error("Translation dropped: \(batch.texts.count) answers for \(sent.count) strings")
            throw TextTranslationError.countMismatch(expected: sent.count, got: batch.texts.count)
        }

        var answered = slots
        for (position, index) in sent.enumerated() { answered[index] = batch.texts[position] }
        var reader = Reader(strings: answered)

        let title = reader.next()
        let descriptionHtml = notes.flatMap { $0.render(reader.next(noteStrings.count)) }
        let chapterTitles = reader.next(source.chapters.count)
        let chapters = source.chapters.isEmpty ? nil : zip(source.chapters, chapterTitles).map {
            TranslatedChapter(startSec: $0.startSec, title: $1)
        }
        var ultraText: TranslatedUltraText?
        if let ultra = source.ultra {
            let summary = ultra.summary == nil ? nil : reader.next()
            let keyPoints = reader.next(ultra.keyPoints.count)
            let momentTitles = reader.next(ultra.moments.count)
            var topics: [TranslatedUltraItem] = []
            for topic in ultra.topics {
                let topicTitle = reader.next()
                let topicSummary = topic.summary == nil ? nil : reader.next()
                topics.append(TranslatedUltraItem(id: topic.id, title: topicTitle, summary: topicSummary))
            }
            ultraText = TranslatedUltraText(
                summary: summary,
                keyPoints: keyPoints.isEmpty ? nil : keyPoints,
                moments: ultra.moments.isEmpty ? nil : zip(ultra.moments, momentTitles).map {
                    TranslatedUltraItem(id: $0.id, title: $1)
                },
                topics: topics.isEmpty ? nil : topics)
        }

        return TranslationResult(
            text: TranslationText(title: title, descriptionHtml: descriptionHtml, chapters: chapters, ultra: ultraText),
            hashes: source.hashes,
            sourceLanguage: source.sourceLanguage ?? batch.sourceLanguage)
    }
}

extension TranslationRecord {
    /// The record of one finished translation: the episode's identity, the engine, the language pair, the source
    /// hashes and the text. `updatedAt` is the time the listener got it, an RFC 3339 UTC stamp with milliseconds.
    static func translation(_ result: TranslationResult, ref: TranslationEpisodeRef, lang: String, updatedAt: String) -> TranslationRecord {
        TranslationRecord(
            feedUrl: ref.feedUrl, guid: ref.guid, enclosureUrl: ref.enclosureUrl,
            kind: .translation, lang: lang, sourceLang: result.sourceLanguage,
            engine: TranslationEngine(translate: TranslationEngine.appleTranslation),
            updatedAt: updatedAt, source: result.hashes, text: result.text)
    }
}
