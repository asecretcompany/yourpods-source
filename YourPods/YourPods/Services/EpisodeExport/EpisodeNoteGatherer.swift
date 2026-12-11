// YourPods/YourPods/Services/EpisodeExport/EpisodeNoteGatherer.swift
import Foundation
import Observation
import OSLog

/// What the export sheet shows for one section.
enum EpisodeNoteRowState: Equatable, Sendable {
    case loading
    case ready(detail: String)
    case unavailable(reason: String)
    /// No content: the sheet shows no row for this section.
    case empty
}

/// The words the rows speak. The gatherer localizes nothing: the sheet builds this from the app catalog, and tests build
/// it from English literals.
struct EpisodeNoteRowCopy: Sendable {
    /// Ultra offline, e.g. "Needs a connection".
    var needsConnection: String
    /// A source that exists but could not be read, e.g. "Couldn't load".
    var couldNotLoad: String
    /// The reason under a disabled Transcript row when the only transcript is Ultra's, which is never exported,
    /// e.g. "Ultra transcripts can't be exported.".
    var ultraTranscriptOnly: String
    var notes: @Sendable (_ count: Int) -> String
    var summary: @Sendable (_ keyPointCount: Int) -> String
    var topics: @Sendable (_ count: Int) -> String
    var moments: @Sendable (_ count: Int) -> String
    var chapters: @Sendable (_ count: Int) -> String
    var showNotes: String
    var transcript: @Sendable (_ source: EpisodeNoteTranscriptSource) -> String
    /// The names of the translated languages, already in the UI language, in the order the sources answered.
    var translations: @Sendable (_ languageNames: [String]) -> String
}

/// Collects one episode's note content for the export sheet.
///
/// The main-actor parts (metadata, notes, show-notes HTML) are filled synchronously at `init`. `start()` launches the
/// slow loads (Ultra, chapters, transcript, translations) as independent tasks, each updating `rows` and `content` as it finishes,
/// so a slow or failed source disables only its own row. `cancel()` cancels all of them and nothing is written after
/// it. The owner (the sheet) must call `cancel()` when it closes.
///
/// The loads are owned, unstructured `Task`s rather than a task group: an `@Observable` that the sheet holds outlives
/// any one call, each load applies its own result, and `cancel()` cancels them by hand.
@MainActor @Observable
final class EpisodeNoteGatherer {
    private(set) var content: EpisodeNoteContent
    private(set) var rows: [EpisodeNoteSection: EpisodeNoteRowState]
    /// More than one entry shows the picker under the Transcript row.
    private(set) var transcriptChoices: [EpisodeNoteTranscriptSource] = []
    /// The source whose cues are in `content`. Set it only to a member of `transcriptChoices`: that loads the cues.
    var transcriptChoice: EpisodeNoteTranscriptSource? {
        didSet {
            guard let choice = transcriptChoice, choice != oldValue, transcriptChoices.contains(choice) else {
                Self.logger.debug("Export transcript choice ignored: unchanged, cleared or not offered")
                return
            }
            loadTranscriptCues(from: choice)
        }
    }

    @ObservationIgnored private let sources: any EpisodeNoteSources
    @ObservationIgnored private let copy: EpisodeNoteRowCopy
    @ObservationIgnored private let subject: EpisodeNoteSubject
    @ObservationIgnored private let plan: EpisodeNoteLoadPlan
    @ObservationIgnored private let languageName: @Sendable (String) -> String
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var cuesTask: Task<Void, Never>?
    @ObservationIgnored private var chaptersLoad: Task<[EpisodeNoteContent.Chapter], Never>?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isCancelled = false
    /// Whether Ultra said it holds a transcript file. Set by the Ultra answer, read when the transcript offer says there is none,
    /// so the Transcript row ends the same whichever of the two answers arrives first.
    @ObservationIgnored private var ultraHoldsTranscript = false
    private static let logger = Logger(subsystem: "com.yourpods", category: "export")

    /// - Parameters:
    ///   - translationsStartTicked: whether the listener has the Translations row ticked. A ticked row starts `.loading`, so a
    ///     quick Export… sees it pending instead of skipping it; an unticked one stays hidden until the read answers, so most
    ///     episodes (which have no translation) never flash a progress row.
    ///   - languageName: the display name of a language code, in the note's wording, for the Translations row's detail.
    ///     It is `EpisodeNoteWording.languageName`, the same function the note's headings use.
    init(episode: Episode, sources: any EpisodeNoteSources, copy: EpisodeNoteRowCopy, translationsStartTicked: Bool,
         languageName: @escaping @Sendable (String) -> String) {
        let subject = EpisodeNoteSubject(episode: episode)
        let plan = sources.loadPlan(for: subject)
        let notes = sources.notes(forAudioUrl: subject.audioUrl)
        let podcast = episode.podcast
        let showNotes = subject.descriptionHTML.flatMap { EpisodeNoteText.trimmingWhitespace($0).isEmpty ? nil : $0 }

        self.sources = sources
        self.copy = copy
        self.subject = subject
        self.plan = plan
        self.languageName = languageName
        content = EpisodeNoteContent(
            podcastTitle: podcast?.title ?? "",
            episodeTitle: episode.title,
            published: episode.pubDate,
            durationSeconds: Self.positive(episode.durationSeconds),
            season: Self.nonZero(episode.seasonNumber),
            episodeNumber: Self.wholeNumber(episode.episodeNumber),
            link: Self.httpString(episode.link),
            audio: episode.audioUrl,
            feed: podcast?.url ?? "",
            guid: episode.guid.isEmpty ? nil : episode.guid,
            cover: Self.httpString(episode.imageUrl) ?? Self.httpString(podcast?.logoUrl),
            notes: notes,
            summary: nil,
            keyPoints: [],
            topics: [],
            moments: [],
            chapters: [],
            showNotesHTML: showNotes,
            transcriptSource: nil,
            transcriptCues: [],
            translations: [])  // filled by the translations load in `start()`
        rows = [
            .myNotes: notes.isEmpty ? .empty : .ready(detail: copy.notes(notes.count)),
            .summary: plan.ultra ? .loading : .empty,
            .topics: plan.ultra ? .loading : .empty,
            .moments: plan.ultra ? .loading : .empty,
            .chapters: plan.chapters ? .loading : .empty,
            .showNotes: showNotes == nil ? .empty : .ready(detail: copy.showNotes),
            .transcript: plan.transcript ? .loading : .empty,
            .translations: translationsStartTicked ? .loading : .empty,
        ]
    }

    /// Launches the loads. Once only; a no-op after `cancel()`.
    func start() {
        guard !isStarted, !isCancelled else {
            Self.logger.debug("Export gatherer start ignored: already started or cancelled")
            return
        }
        isStarted = true
        let sources = self.sources
        let subject = self.subject
        if plan.ultra {
            tasks.append(Task { [weak self] in
                let outcome = await sources.ultra(for: subject)
                guard let self, self.accepts else {
                    Self.logger.debug("Export Ultra result dropped: the gatherer was cancelled")
                    return
                }
                self.apply(ultra: outcome)
            })
        }
        if plan.chapters {
            chaptersLoad = Task { [weak self] () -> [EpisodeNoteContent.Chapter] in
                let chapters = await sources.chapters(for: subject)
                guard let self, self.accepts else {
                    Self.logger.debug("Export chapters result dropped: the gatherer was cancelled")
                    return []
                }
                self.apply(chapters: chapters)
                return chapters
            }
        }
        // The translations wait for the chapters load: a translated chapters section is given only for a record translated from
        // the list the note exports (R11a-C), which is this load's answer (empty when it found none or failed).
        let chaptersLoad = self.chaptersLoad
        tasks.append(Task { [weak self] in
            let chapters = await chaptersLoad?.value ?? []
            guard let self, self.accepts else {
                Self.logger.debug("Export translations skipped: the gatherer was cancelled before the chapters answered")
                return
            }
            let translations = await sources.translations(for: subject, chapters: chapters)
            guard self.accepts else {
                Self.logger.debug("Export translations result dropped: the gatherer was cancelled")
                return
            }
            self.apply(translations: translations)
        })
        if plan.transcript {
            tasks.append(Task { [weak self] in
                let offer = await sources.transcriptSources(for: subject)
                guard let self, self.accepts else {
                    Self.logger.debug("Export transcript offer dropped: the gatherer was cancelled")
                    return
                }
                self.apply(offer: offer)
            })
        }
    }

    /// Cancels every load. Results that arrive afterwards are dropped, so `rows` and `content` stop changing.
    func cancel() {
        isCancelled = true
        for task in tasks { task.cancel() }
        tasks.removeAll()
        cuesTask?.cancel()
        cuesTask = nil
        chaptersLoad?.cancel()
        chaptersLoad = nil
    }

    // MARK: - Applying results (main actor; every result passes `accepts` first)

    /// False once `cancel()` ran, or when the calling task was cancelled. Checked on both: a source that ignores
    /// cancellation (the Ultra store's shared read does) still returns here, and must not write.
    private var accepts: Bool { !isCancelled && !Task.isCancelled }

    private func apply(ultra outcome: EpisodeNoteUltraOutcome) {
        switch outcome {
        case .off, .none:
            for section in [EpisodeNoteSection.summary, .topics, .moments] { rows[section] = .empty }
        case .offline:
            for section in [EpisodeNoteSection.summary, .topics, .moments] {
                rows[section] = .unavailable(reason: copy.needsConnection)
            }
        case .ready(let result):
            content.summary = result.summary
            content.keyPoints = result.keyPoints
            content.topics = result.topics
            content.moments = result.moments
            let hasSummary = result.summary != nil || !result.keyPoints.isEmpty
            rows[.summary] = hasSummary ? .ready(detail: copy.summary(result.keyPoints.count)) : .empty
            rows[.topics] = result.topics.isEmpty ? .empty : .ready(detail: copy.topics(result.topics.count))
            rows[.moments] = result.moments.isEmpty ? .empty : .ready(detail: copy.moments(result.moments.count))
            // Ultra's transcript is never exported, but the row stays, disabled, saying why (web `onlyUltra`). `.empty` here
            // means "not planned" or "the offer said none": a `.loading`, `.ready` or Couldn't-load row is never replaced.
            if result.hasTranscript {
                ultraHoldsTranscript = true
                if rows[.transcript] == .empty { rows[.transcript] = .unavailable(reason: copy.ultraTranscriptOnly) }
            }
        }
    }

    private func apply(chapters: [EpisodeNoteContent.Chapter]) {
        content.chapters = chapters
        rows[.chapters] = chapters.isEmpty ? .empty : .ready(detail: copy.chapters(chapters.count))
    }

    private func apply(translations: [EpisodeNoteContent.Translation]) {
        content.translations = translations
        guard !translations.isEmpty else {
            rows[.translations] = .empty
            return
        }
        var seen = Set<String>()
        let names = translations.map(\.languageCode).filter { seen.insert($0).inserted }.map(languageName)
        rows[.translations] = .ready(detail: copy.translations(names))
    }

    private func apply(offer: EpisodeNoteTranscriptOffer) {
        switch offer {
        case .none:
            rows[.transcript] = ultraHoldsTranscript ? .unavailable(reason: copy.ultraTranscriptOnly) : .empty
        case .failed:
            rows[.transcript] = .unavailable(reason: copy.couldNotLoad)
        case .available(let sources, let preferred):
            transcriptChoices = sources
            transcriptChoice = preferred  // didSet loads the preferred source's cues
        }
    }

    private func loadTranscriptCues(from choice: EpisodeNoteTranscriptSource) {
        guard !isCancelled else {
            Self.logger.debug("Export transcript choice ignored: the gatherer was cancelled")
            return
        }
        cuesTask?.cancel()  // the superseded load can no longer write: `accepts` sees its cancellation
        content.transcriptSource = nil
        content.transcriptCues = []
        rows[.transcript] = .loading
        let sources = self.sources
        let subject = self.subject
        cuesTask = Task { [weak self] in
            let cues = await sources.transcriptCues(for: subject, source: choice)
            guard let self, self.accepts else {
                Self.logger.debug("Export transcript cues dropped: superseded or cancelled")
                return
            }
            self.apply(cues: cues, from: choice)
        }
    }

    private func apply(cues: [EpisodeNoteCue]?, from choice: EpisodeNoteTranscriptSource) {
        guard let cues, !cues.isEmpty else {
            Self.logger.debug("Export transcript source gave no cues")
            // The source was offered, so a missing or empty answer is a failure, never "no transcript":
            // the row must stay on screen so the listener can pick another source.
            rows[.transcript] = .unavailable(reason: copy.couldNotLoad)
            return
        }
        content.transcriptSource = choice
        content.transcriptCues = cues
        rows[.transcript] = .ready(detail: copy.transcript(choice))
    }

    // MARK: - Metadata rules

    private static func positive(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static func nonZero(_ value: Int?) -> Int? {
        guard let value, value != 0 else { return nil }
        return value
    }

    /// The feed's episode number as the note prints it (amendment A3): an integer, truncated toward zero
    /// (`42.5` is `42`, as the server's `%d` parse does). Nil when absent, not finite, not representable, or 0.
    static func wholeNumber(_ value: Double?) -> Int? {
        guard let value, value.isFinite, let whole = Int(exactly: value.rounded(.towardZero)), whole != 0 else { return nil }
        return whole
    }

    /// `link` and `cover` are http(s) only.
    static func httpString(_ value: String?) -> String? {
        guard let trimmed = value.map(EpisodeNoteText.trimmingWhitespace) else { return nil }
        return EpisodeNoteText.httpSchemeLength(of: trimmed.unicodeScalars) != nil ? trimmed : nil
    }
}
