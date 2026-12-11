// YourPods/YourPods/Services/EpisodeExport/EpisodeNoteSources.swift
import Foundation

/// The episode, copied off the SwiftData model on the main actor so a source can take it across an `await`.
struct EpisodeNoteSubject: Sendable {
    let guid: String
    let feedUrl: String
    let audioUrl: String?
    let chaptersUrl: String?
    let chaptersJSON: String?
    let descriptionHTML: String?
    /// nil when the Ultra store could not be asked about this episode (no audio address, or no feed key).
    let ultra: UltraSubject?
    /// nil when the transcript layer cannot name this episode (no audio address, no feed address, empty guid).
    let transcript: TranscriptEpisodeDescriptor?
    /// nil when the translation store cannot file this episode (no feed address, no audio address, no feed key).
    let translation: TranslationEpisodeRef?

    @MainActor
    init(episode: Episode) {
        guid = episode.guid
        feedUrl = episode.podcast?.url ?? ""
        audioUrl = episode.audioUrl
        chaptersUrl = episode.chaptersUrl
        chaptersJSON = episode.chaptersJSON
        descriptionHTML = episode.episodeDescription
        ultra = UltraSubject(episode: episode)
        transcript = TranscriptEpisodeDescriptor(episode: episode)
        translation = TranslationEpisodeRef(episode: episode)
    }
}

/// The Ultra sections of one episode, as the note carries them. Nothing here is an Ultra symbol: the note builder
/// and the gatherer never see an `UltraStore`.
struct EpisodeNoteUltraResult: Sendable, Equatable {
    let summary: String?
    let keyPoints: [String]
    let topics: [EpisodeNoteContent.Topic]
    let moments: [EpisodeNoteContent.Moment]
    /// Whether Ultra holds a transcript file for the episode. It only tells the export sheet that a transcript exists;
    /// Ultra's transcript is never read or exported (spec A15).
    var hasTranscript: Bool = false
}

enum EpisodeNoteUltraOutcome: Sendable, Equatable {
    /// Ultra is not enabled, or the episode has no Ultra subject. The Ultra rows have nothing to show.
    case off
    /// The results are not held and cannot be read without a connection. The Ultra rows say why.
    case offline
    /// Enabled and online, but the episode has no ready results (it was never unlocked, or is still processing).
    case none
    /// Ready, and carrying results (`state == .ready` and a `generation`).
    case ready(EpisodeNoteUltraResult)
}

enum EpisodeNoteTranscriptOffer: Sendable, Equatable {
    /// The episode has no transcript from any source.
    case none
    /// A source exists (the feed names a transcript) but nothing could be read now.
    case failed
    /// `sources` in display order, and the one the transcript reader would show first (`preferred`, always a member).
    case available(sources: [EpisodeNoteTranscriptSource], preferred: EpisodeNoteTranscriptSource)
}

/// Which loaded sections can have content at all, decided without any I/O. A section that cannot starts as `.empty`
/// and launches no load, so the sheet never flashes a progress row for a section that is not coming.
struct EpisodeNoteLoadPlan: Sendable, Equatable {
    var ultra: Bool
    var chapters: Bool
    var transcript: Bool
}

/// The one translation read the export needs, and nothing else: no write, no removal, no settlement. A record is read
/// whether or not it is out of date ("may be out of date" is advisory and never hides a translation).
@MainActor
protocol EpisodeNoteTranslationReading: AnyObject {
    /// The stored record for this episode, kind and language, if the device holds one.
    func exportRecord(for ref: TranslationEpisodeRef, kind: TranslationKind, lang: String) async -> StoredTranslation?
}

// Named `export…` and forwarded explicitly, like `EpisodeNoteUltraReading`: the witness has the protocol's exact signature.
extension TranslationLibrary: EpisodeNoteTranslationReading {
    func exportRecord(for ref: TranslationEpisodeRef, kind: TranslationKind, lang: String) async -> StoredTranslation? {
        await record(for: ref, kind: kind, lang: lang)
    }
}

/// The seam between `EpisodeNoteGatherer` and the services that hold an episode's data. One requirement per section
/// group; `LiveEpisodeNoteSources` wraps the real services and the tests inject a fake.
///
/// Rules every conformer keeps:
/// - **No Ultra spend.** This protocol has no unlock requirement, and a source never calls `UltraStore.unlock`
///   (a source guard pins it). Ultra is read, never bought.
/// - **Cancellation.** A requirement may be cancelled and must not assume it ran to the end. The gatherer drops
///   anything that arrives after `cancel()`, so a conformer that ignores cancellation costs time, not correctness.
/// - **Main actor.** SwiftData and `AnnotationService` are touched only on the main actor, so `notes(forAudioUrl:)`
///   and `loadPlan(for:)` are main-actor and synchronous: the gatherer fills them at init.
protocol EpisodeNoteSources: Sendable {
    /// The listener's notes for the episode whose audio address is `audioUrl`, without deleted ones.
    ///
    /// Matched by audio URL, never by guid, because notes pulled from the server carry no guid.
    @MainActor func notes(forAudioUrl audioUrl: String?) -> [EpisodeNoteContent.Note]

    /// Which of the slow sections can have content at all, decided without I/O.
    @MainActor func loadPlan(for subject: EpisodeNoteSubject) -> EpisodeNoteLoadPlan

    /// The Ultra summary, key points, topics and moments. Reads only (`loadEpisode`, `episode(for:)`).
    func ultra(for subject: EpisodeNoteSubject) async -> EpisodeNoteUltraOutcome

    /// The chapters the chapter list shows, hidden ones excluded, as the note carries them.
    ///
    /// **This requirement is source-agnostic on purpose** (amendment A1). The A1 resolver is plan 3's
    /// (`UltraSourceResolver`, behind `ChapterCoordinator`): the surface passes the chapters it shows through
    /// `playingChapters`, and the live conformer answers from them when this episode is the one playing, else from
    /// `ChapterService.fetchAllChapters`. The export never fetches an Ultra file (`UltraFilesGateTests`). Never read
    /// remote audio here.
    func chapters(for subject: EpisodeNoteSubject) async -> [EpisodeNoteContent.Chapter]

    /// Which transcript sources exist, and which one the transcript reader would show first.
    func transcriptSources(for subject: EpisodeNoteSubject) async -> EpisodeNoteTranscriptOffer

    /// The cues of one source, speakers included; nil when that source could not be read.
    func transcriptCues(for subject: EpisodeNoteSubject, source: EpisodeNoteTranscriptSource) async -> [EpisodeNoteCue]?

    /// The stored translations of the episode's text into the language the episode page shows, as the note carries them.
    ///
    /// Reads only what is already on this device; it never translates, so it needs no connection and spends nothing.
    /// No transcript translation is offered in 26.10.1, and the Ultra transcript, translated or not, is never taken (A15).
    ///
    /// `chapters` is the chapter list the note itself exports (empty when that load failed or found none). A translated
    /// chapters section is given only for a record translated from exactly that list (R11a-C), so the gatherer asks after the
    /// chapters load has answered.
    func translations(for subject: EpisodeNoteSubject, chapters: [EpisodeNoteContent.Chapter]) async -> [EpisodeNoteContent.Translation]
}
