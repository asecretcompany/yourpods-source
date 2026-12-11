// YourPods/YourPods/Services/EpisodeExport/LiveEpisodeNoteSources.swift
import Foundation
import OSLog

/// The real services behind `EpisodeNoteSources`. Built where the export sheet has the environment.
@MainActor
final class LiveEpisodeNoteSources: EpisodeNoteSources {
    private let annotations: AnnotationService?
    private let ultra: (any EpisodeNoteUltraReading)?
    private let feedChapters: any FeedChapterProviding
    private let playingChapters: @MainActor (_ guid: String) -> [Chapter]
    private let presentation: (any TranscriptPresentationProviding)?
    private let translationReader: (any EpisodeNoteTranslationReading)?
    private let targetLanguage: @MainActor () -> String?
    private let preferredLanguages: [String]
    /// The export's own source access, so reading a transcript here never disturbs the reader sheet's. It is built without an
    /// Ultra loader, and every load hands it `exportInputs(…)`, so it can only ever open the publisher's or this Mac's transcript.
    /// Internal for tests: they read `currentKey?.inputs` to pin that every load carried the export's inputs (no Ultra file URL).
    let transcriptAccess: TranscriptSourceAccess
    private static let logger = Logger(subsystem: "com.yourpods", category: "export")

    /// - Parameters:
    ///   - annotations: `PodcastManager.annotationService`; nil gives no notes.
    ///   - ultra: the `\.ultraStore` environment value; nil (Vault, gPodder, a Mac window nobody seeded) gives no Ultra.
    ///   - playingChapters: the chapters `ChapterCoordinator` holds for the playing item when `guid` is that item, else `[]`.
    ///     The embedded ID3/MP4 chapters are reachable only this way: the export never reads remote audio.
    ///   - presentation: the `\.transcriptPresentation` environment value (the Mac generator and its preference).
    ///   - publisherLoader: how a publisher transcript is fetched; tests replace it.
    ///   - translations: `PodcastManager.translations`; nil gives no translations.
    ///   - targetLanguage: the listener's chosen translation language (`SettingsManager.translateTargetLanguageRaw`), as stored.
    ///     Resolved with `TranslationLanguage.target(chosen:preferred:)`, like the episode page, so unset reads the device language.
    ///   - preferredLanguages: the device's languages for that resolution; tests fix it.
    init(annotations: AnnotationService?,
         ultra: (any EpisodeNoteUltraReading)?,
         feedChapters: any FeedChapterProviding = ChapterService.shared,
         playingChapters: @escaping @MainActor (_ guid: String) -> [Chapter],
         presentation: (any TranscriptPresentationProviding)?,
         publisherLoader: @escaping @MainActor (String, String?) async -> Transcript? = { url, type in
             await TranscriptService.shared.fetchTranscript(url: url, type: type)
         },
         translations: (any EpisodeNoteTranslationReading)? = nil,
         targetLanguage: @escaping @MainActor () -> String? = { nil },
         preferredLanguages: [String] = Locale.preferredLanguages) {
        self.annotations = annotations
        self.ultra = ultra
        self.feedChapters = feedChapters
        self.playingChapters = playingChapters
        self.presentation = presentation
        translationReader = translations
        self.targetLanguage = targetLanguage
        self.preferredLanguages = preferredLanguages
        transcriptAccess = TranscriptSourceAccess(generator: nil, publisherLoader: publisherLoader)
    }

    // MARK: Notes

    func notes(forAudioUrl audioUrl: String?) -> [EpisodeNoteContent.Note] {
        guard let annotations, let audioUrl, !audioUrl.isEmpty else {
            Self.logger.debug("Export notes skipped: no annotation service or no audio address")
            return []
        }
        // A deliberate exception to the no-main-thread-fetch rule: one predicated, one-episode SwiftData fetch on main
        // when the sheet opens, as TranscriptListSheet already does. AnnotationService has no off-main reader.
        return Self.notes(from: annotations.getAnnotationsForEpisode(episodeUrl: audioUrl))
    }

    /// Sorted by position, then by creation time. An unusable position reads as 0.
    static func notes(from annotations: [Annotation]) -> [EpisodeNoteContent.Note] {
        annotations
            .map { annotation in
                EpisodeNoteContent.Note(
                    seconds: annotation.timestampSec.isFinite ? max(0, annotation.timestampSec) : 0,
                    text: annotation.noteText,
                    chapter: Self.nonBlank(annotation.chapterTitle),
                    quote: Self.nonBlank(annotation.transcriptText),
                    tags: annotation.tags,
                    createdAt: annotation.createdAt)
            }
            .enumerated()
            // The offset is the final tie-break: `sort` is not documented as stable, and the note's bytes must be.
            .sorted { ($0.element.seconds, $0.element.createdAt, $0.offset) < ($1.element.seconds, $1.element.createdAt, $1.offset) }
            .map(\.element)
    }

    // MARK: Plan

    func loadPlan(for subject: EpisodeNoteSubject) -> EpisodeNoteLoadPlan {
        let hasChapterSource = [subject.chaptersUrl, subject.chaptersJSON, subject.descriptionHTML]
            .contains { Self.nonBlank($0) != nil }
        let hasPlayingChapters = !playingChapters(subject.guid).isEmpty
        let canGenerate = presentation?.transcriptGenerator != nil || presentation?.generatorIsOnItsWay == true
        return EpisodeNoteLoadPlan(
            ultra: hasUltra(for: subject),
            chapters: hasChapterSource || hasPlayingChapters,
            transcript: subject.transcript != nil && (Self.nonBlank(subject.transcript?.transcriptURL) != nil || canGenerate))
    }

    /// Whether the Ultra rows can have content at all: the store is enabled and the episode has an Ultra subject. The load plan
    /// and the translated Ultra sections share this one condition.
    private func hasUltra(for subject: EpisodeNoteSubject) -> Bool {
        ultra?.isEnabled == true && subject.ultra != nil
    }

    // MARK: Ultra

    /// Reads exactly what `EpisodeDetailSheet.loadUltraResults` reads, in the same order, so every entry point (the episode
    /// sheet, Now Playing, the Mac menu) gets the same rows: the podcast's states first (fresh; the store skips a podcast
    /// outside the library), then the episode's results when the store reports it ready. Reads only, never `unlock`.
    func ultra(for subject: EpisodeNoteSubject) async -> EpisodeNoteUltraOutcome {
        guard let reader = ultra, reader.isEnabled, let ultraSubject = subject.ultra else {
            Self.logger.debug("Export Ultra rows off: no enabled store or no Ultra subject")
            return .off
        }
        // Results already held need no network, so they export offline too.
        if let held = reader.exportHeldState(for: ultraSubject), let result = Self.ultraResult(from: held) { return .ready(result) }
        // Offline nothing can be read: say so only for an episode the store already reports ready.
        guard reader.isConnected else {
            Self.logger.debug("Export Ultra read skipped: offline and nothing held")
            return reader.exportIsReportedReady(for: ultraSubject) ? .offline : .none
        }
        await reader.exportLoadFeed(ultraSubject)
        guard !Task.isCancelled else {
            Self.logger.debug("Export Ultra read cancelled after the podcast's states")
            return .none
        }
        // A read for an episode that was never unlocked is not "the Ultra read for an episode already unlocked".
        guard reader.exportIsReportedReady(for: ultraSubject) else {
            Self.logger.debug("Export Ultra read skipped: the episode is not reported ready")
            return .none
        }
        await reader.exportLoad(ultraSubject)
        guard let loaded = reader.exportHeldState(for: ultraSubject), let result = Self.ultraResult(from: loaded) else {
            Self.logger.debug("Export Ultra read found no results")
            return .none
        }
        return .ready(result)
    }

    /// The note's Ultra sections, or nil unless the episode is `ready` with a `generation` (the web's `hasUltraResults`).
    static func ultraResult(from state: UltraEpisodeState) -> EpisodeNoteUltraResult? {
        guard state.state == .ready, state.generation != nil else { return nil }
        return EpisodeNoteUltraResult(
            summary: nonBlank(state.summary),
            keyPoints: (state.keyPoints ?? []).filter { nonBlank($0) != nil },
            topics: (state.topics ?? []).map { topic in
                EpisodeNoteContent.Topic(
                    title: topic.title,
                    summary: nonBlank(topic.summary),
                    parts: topic.parts.map { (start: max(0, $0.startSec), end: max(0, $0.endSec)) })
            },
            moments: (state.moments ?? []).map { moment in
                EpisodeNoteContent.Moment(start: max(0, moment.startSec), title: moment.title, quote: nonBlank(moment.quote))
            },
            // Only whether a transcript file exists, as the store's own `fileAddress` reads it (an empty address is none).
            // The file is never fetched: Ultra's transcript is not exported.
            hasTranscript: !(state.transcriptUrl ?? "").isEmpty)
    }

    // MARK: Translations

    /// The stored translations into the language the episode page shows, as the join rule turns them into
    /// sections. Asks the library for kind `.translation` only: a translated transcript is not in 26.10.1, and the Ultra transcript, translated or not, is never exported. A stored translation is included
    /// whether or not it is out of date, so the overlay's out-of-date check is never called here (a source scan forbids naming it).
    func translations(for subject: EpisodeNoteSubject, chapters: [EpisodeNoteContent.Chapter]) async -> [EpisodeNoteContent.Translation] {
        guard let translationReader else {
            Self.logger.debug("Export translations skipped: no translation library")
            return []
        }
        guard let ref = subject.translation else {
            Self.logger.debug("Export translations skipped: the translation store cannot file this episode")
            return []
        }
        // The language the episode page shows (`EpisodeDetailSheet.translationTarget`): the listener's pick when it is one of
        // the offered languages, else the device's own. There is always one, so the note carries what the page shows.
        let language = TranslationLanguage.target(chosen: targetLanguage(), preferred: preferredLanguages)
        guard let stored = await translationReader.exportRecord(for: ref, kind: .translation, lang: language) else {
            Self.logger.debug("Export translations: none stored in the chosen language")
            return []
        }
        let includeUltra = hasUltra(for: subject)
        if !includeUltra {
            Self.logger.debug("Export translations: the Ultra sections are dropped, Ultra is off or the episode has no Ultra subject")
        }
        return Self.translations(from: stored.record, includeUltra: includeUltra, chapters: chapters)
    }

    /// The note's translated sections from one stored record, in `EpisodeNoteSection` order. Every value is
    /// trimmed, blank items are dropped, and a section whose joined text is empty is left out. The record's `title` is not a
    /// section. A record that is not kind `.translation` gives nothing. Ultra's summary, topics and moments are given only
    /// when `includeUltra` holds.
    static func translations(from record: TranslationRecord, includeUltra: Bool, chapters exported: [EpisodeNoteContent.Chapter]) -> [EpisodeNoteContent.Translation] {
        guard record.kind == .translation, let text = record.text else {
            logger.debug("⟦EXPORT⟧ translations: the stored record is not a translation, or carries no text")
            return []
        }
        let paragraphSeparator = "\n\n"
        func join(_ parts: [String]) -> String? {
            let kept = parts.compactMap(nonBlank)
            return kept.isEmpty ? nil : kept.joined(separator: paragraphSeparator)
        }
        func paragraphs(_ items: [TranslatedUltraItem]?) -> String? {
            join((items ?? []).compactMap { item in
                guard let title = nonBlank(item.title) else { return nil }
                return nonBlank(item.summary).map { "\(title) \u{2014} \($0)" } ?? title
            })
        }
        var sections: [(EpisodeNoteSection, String?)] = []
        if includeUltra {
            sections.append((.summary, join([text.ultra?.summary].compactMap { $0 } + (text.ultra?.keyPoints ?? []))))
            sections.append((.topics, paragraphs(text.ultra?.topics)))
            sections.append((.moments, paragraphs(text.ultra?.moments)))
        }
        // Translated chapters only for a record translated from the list the note exports: the record carries no flag for
        // Ultra's chapters, but its source hash pins the exact list. The translation code's own functions make both hashes.
        if let recorded = record.source?.chapters, let current = chaptersHash(of: exported), recorded == current {
            sections.append((.chapters, join((text.chapters ?? []).compactMap { chapter in
                nonBlank(chapter.title).map { "\(EpisodeNoteText.timestamp(chapter.startSec)) \($0)" }
            })))
        } else if text.chapters?.isEmpty == false {
            Self.logger.debug("Export translated chapters dropped: the record's source list is not the note's chapter list")
        }
        sections.append((.showNotes, nonBlank(text.descriptionHtml)))
        return sections.compactMap { section, body in
            body.map { EpisodeNoteContent.Translation(section: section, languageCode: record.lang, text: $0, cues: nil) }
        }
    }

    /// The chapters hash translation writes into `source.chapters` (`TranslationHashes.current`), for the list the note exports.
    /// Nil for an empty list, as there.
    static func chaptersHash(of chapters: [EpisodeNoteContent.Chapter]) -> String? {
        guard !chapters.isEmpty else { return nil }
        return TranslationHashes.sha256Hex(TranslationHashes.chaptersString(chapters.map { (startSec: $0.start, title: $0.title) }))
    }

    // MARK: Chapters

    func chapters(for subject: EpisodeNoteSubject) async -> [EpisodeNoteContent.Chapter] {
        // The surface passes the chapters it shows (the playing item's, which the source resolver already chose) through
        // `playingChapters`; everything else is the feed chain, the same call the episode sheet's chapter list makes.
        // No Ultra chapters file is fetched here.
        let embedded = playingChapters(subject.guid)
        let source: [Chapter]
        if embedded.isEmpty {
            source = await feedChapters.chapters(
                chaptersUrl: subject.chaptersUrl, chaptersJSON: subject.chaptersJSON, description: subject.descriptionHTML)
        } else {
            source = embedded
        }
        return Self.chapters(from: source)
    }

    /// Visible chapters with a title, by start and then feed order. A link is kept only when it is http(s).
    static func chapters(from chapters: [Chapter]) -> [EpisodeNoteContent.Chapter] {
        chapters
            .filter { !$0.isHidden }
            .compactMap { chapter -> EpisodeNoteContent.Chapter? in
                guard let title = nonBlank(chapter.title), chapter.startTime.isFinite else { return nil }
                return EpisodeNoteContent.Chapter(
                    start: max(0, chapter.startTime), title: title, url: EpisodeNoteGatherer.httpString(chapter.url))
            }
            .enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
    }

    // MARK: Transcript

    func transcriptSources(for subject: EpisodeNoteSubject) async -> EpisodeNoteTranscriptOffer {
        guard let descriptor = subject.transcript else {
            Self.logger.debug("Export transcript skipped: the transcript layer cannot name this episode")
            return .none
        }
        let loaded = await load(descriptor, choice: nil)
        guard loaded != nil, let loadedSource = transcriptAccess.loadedSource, let source = Self.noteSource(for: loadedSource) else {
            // A feed that names a transcript but could not deliver it failed; with no URL there was never one to read.
            Self.logger.debug("Export transcript not loaded")
            return Self.nonBlank(descriptor.transcriptURL) != nil ? .failed : .none
        }
        let available = transcriptAccess.availableSources.union([loadedSource])
        let sources = [EpisodeNoteTranscriptSource.publisher, .device].filter { Self.readerSource(for: $0).map(available.contains) ?? false }
        return .available(sources: sources, preferred: source)
    }

    func transcriptCues(for subject: EpisodeNoteSubject, source: EpisodeNoteTranscriptSource) async -> [EpisodeNoteCue]? {
        guard let descriptor = subject.transcript, let wanted = Self.readerSource(for: source) else {
            Self.logger.debug("Export transcript cues skipped: no descriptor, or a source the export never takes")
            return nil
        }
        // The preferred source was loaded by `transcriptSources`; only a different pick loads again.
        if transcriptAccess.loadedSource != wanted || transcriptAccess.currentKey?.episodeID != descriptor.id {
            _ = await load(descriptor, choice: wanted.ultraSource)
        }
        guard transcriptAccess.loadedSource == wanted, let transcript = transcriptAccess.transcript else {
            Self.logger.debug("Export transcript cues unavailable: the requested source did not load")
            return nil
        }
        return Self.cues(from: transcript)
    }

    /// Mirrors the reader's load (`TranscriptListSheet`): the Mac generator is installed once bootstrapped, and the reader's
    /// own preference decides the primary source. Nothing is recorded: an export is read-only. The access has no Ultra
    /// loader and the inputs it is given have no Ultra file URL, so Ultra's transcript is never read.
    private func load(_ descriptor: TranscriptEpisodeDescriptor, choice: UltraSource?) async -> Transcript? {
        let presentation = self.presentation
        await presentation?.bootstrapIfNeeded()
        transcriptAccess.setGenerator(presentation?.transcriptGenerator)
        transcriptAccess.setSavedRecordLoader { id, source in await presentation?.savedRecord(for: id, source: source) }
        return await transcriptAccess.load(
            descriptor,
            preferGenerated: presentation?.preferGeneratedOnThisMac ?? false,
            preferenceRevision: presentation?.preferenceRevision ?? 0,
            transcriptRevision: presentation?.transcriptGenerator?.transcriptRevision ?? 0,
            selectedSource: nil,
            inputs: Self.exportInputs(presentation?.transcriptSourceInputs(for: descriptor),
                                      preferGenerated: presentation?.preferGeneratedOnThisMac ?? false, choice: choice))
    }

    /// The reader's own inputs with Ultra made unavailable: `ultraURL` is always nil, so the resolver inside
    /// `TranscriptSourceAccess.load` sees `has.ultra == false` and falls to publisher then mine. A nil `reader` mirrors the
    /// access's own fallback (`global: preferGenerated ? "mine" : nil`). A `choice` (the export picker) replaces the one-off pick.
    static func exportInputs(_ reader: TranscriptSourceInputs?, preferGenerated: Bool, choice: UltraSource?) -> TranscriptSourceInputs {
        let global: String? = if let reader { reader.global } else { preferGenerated ? UltraSource.mine.rawValue : nil }
        return TranscriptSourceInputs(episodeChoice: choice ?? reader?.episodeChoice,
                                      podcastOverride: reader?.podcastOverride, global: global, ultraURL: nil)
    }

    /// The cues of a loaded transcript, from `Transcript.items`: `TranscriptItem` carries the speaker (publisher JSON
    /// `speaker`, WebVTT `<v Name>`). Do not read `TranscriptSourceAccess.exportRecord.cues` instead: `TranscriptCue(item:)`
    /// drops the speaker. A source that only ever had `TranscriptRecord`/`TranscriptCue` (a Mac-generated transcript)
    /// has no speaker to give, so its cues carry nil.
    static func cues(from transcript: Transcript) -> [EpisodeNoteCue] {
        transcript.items.map {
            EpisodeNoteCue(start: $0.start, duration: $0.duration, text: $0.text, speaker: nonBlank($0.speaker))
        }
    }

    /// `.ultra` is never offered: the export never takes the Ultra transcript.
    static func readerSource(for source: EpisodeNoteTranscriptSource) -> TranscriptReaderSource? {
        switch source {
        case .publisher: .publisher
        case .device: .generatedOnThisMac
        case .ultra: nil
        }
    }

    static func noteSource(for source: TranscriptReaderSource) -> EpisodeNoteTranscriptSource? {
        switch source {
        case .publisher: .publisher
        case .generatedOnThisMac: .device
        case .ultra: nil
        }
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value.map(EpisodeNoteText.trimmingWhitespace), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
