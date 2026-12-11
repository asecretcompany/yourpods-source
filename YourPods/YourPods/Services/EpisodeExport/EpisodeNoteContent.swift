import Foundation

/// One selectable part of the exported note, in note order. The raw value is the section id
/// stored in `episodeExport.uncheckedSections.v1`: never rename a case.
nonisolated enum EpisodeNoteSection: String, CaseIterable, Sendable, Codable {
    case myNotes, summary, topics, moments, chapters, showNotes, transcript, translations
}

/// Where the exported transcript came from. Picks the `*Source: …*` line.
nonisolated enum EpisodeNoteTranscriptSource: String, Sendable { case publisher, device, ultra }

/// Everything the note is built from, as plain values. The gatherer fills it on the main actor;
/// the builder reads it anywhere. Hidden chapters, deleted notes and Ultra results that are not `ready`
/// never get this far: the gatherer filters them out.
nonisolated struct EpisodeNoteContent: Sendable, Equatable {
    struct Note: Sendable, Equatable {
        let seconds: Double
        let text: String
        let chapter: String?
        let quote: String?
        let tags: [String]
        let createdAt: Date
    }

    struct Topic: Sendable, Equatable {
        let title: String
        let summary: String?
        let parts: [(start: Int, end: Int)]

        // Tuples are not Equatable, so the synthesized conformance does not compile.
        static func == (lhs: Topic, rhs: Topic) -> Bool {
            lhs.title == rhs.title && lhs.summary == rhs.summary
                && lhs.parts.elementsEqual(rhs.parts) { $0.start == $1.start && $0.end == $1.end }
        }
    }

    struct Moment: Sendable, Equatable { let start: Int; let title: String; let quote: String? }
    struct Chapter: Sendable, Equatable { let start: Double; let title: String; let url: String? }

    /// One translated section. A transcript carries `cues`; every other section carries `text`.
    struct Translation: Sendable, Equatable {
        let section: EpisodeNoteSection
        let languageCode: String
        let text: String?
        let cues: [EpisodeNoteCue]?
    }

    var podcastTitle: String
    var episodeTitle: String
    var published: Date?
    var durationSeconds: Int?
    var season: Int?
    /// An integer, truncated toward zero by the gatherer.
    var episodeNumber: Int?
    var link: String?
    var audio: String?
    var feed: String
    var guid: String?
    var cover: String?
    var notes: [Note] = []
    var summary: String?
    var keyPoints: [String] = []
    var topics: [Topic] = []
    var moments: [Moment] = []
    var chapters: [Chapter] = []
    var showNotesHTML: String?
    var transcriptSource: EpisodeNoteTranscriptSource?
    var transcriptCues: [EpisodeNoteCue] = []
    var translations: [Translation] = []
}

/// The note's localized text, injected so the builder never touches a localization API.
nonisolated struct EpisodeNoteWording: Sendable, Equatable {
    let myNotes, summary, keyPoints, topics, moments, chapters, showNotes, transcript, openIn, aiNote: String
    let sourcePublisher, sourceDevice, sourceUltra: String
    /// The display name of a language code, in the note's language: "de" is "German" in an English note and
    /// "Deutsch" in a German one. Returned exactly as the platform gives it.
    let languageName: @Sendable (String) -> String

    /// Closures cannot be compared, so equality covers the thirteen strings only. Tests that care about
    /// `languageName` call it.
    static func == (lhs: EpisodeNoteWording, rhs: EpisodeNoteWording) -> Bool {
        lhs.myNotes == rhs.myNotes && lhs.summary == rhs.summary && lhs.keyPoints == rhs.keyPoints
            && lhs.topics == rhs.topics && lhs.moments == rhs.moments && lhs.chapters == rhs.chapters
            && lhs.showNotes == rhs.showNotes && lhs.transcript == rhs.transcript && lhs.openIn == rhs.openIn
            && lhs.aiNote == rhs.aiNote && lhs.sourcePublisher == rhs.sourcePublisher
            && lhs.sourceDevice == rhs.sourceDevice && lhs.sourceUltra == rhs.sourceUltra
    }

    /// The English wording. Used by tests, and as the fallback for a language the app does not ship.
    static let english = EpisodeNoteWording(
        myNotes: "My notes",
        summary: "Summary",
        keyPoints: "Key points",
        topics: "Topics",
        moments: "Moments",
        chapters: "Chapters",
        showNotes: "Show notes",
        transcript: "Transcript",
        openIn: "Open in YourPods",
        aiNote: "Made by YourPods Ultra with AI, not reviewed. Times can drift where ads are inserted.",
        sourcePublisher: "Source: publisher",
        sourceDevice: "Source: transcribed on device",
        sourceUltra: "Source: YourPods Ultra",
        languageName: { code in Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code })
}
