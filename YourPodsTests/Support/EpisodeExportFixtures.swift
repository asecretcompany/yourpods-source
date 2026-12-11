// YourPodsTests/Support/EpisodeExportFixtures.swift
import XCTest
@testable import YourPods

/// Shared by the gatherer, live-source and sheet tests.
enum EpisodeExportFixtures {
    static let copy = EpisodeNoteRowCopy(
        needsConnection: "Needs a connection",
        couldNotLoad: "Couldn't load",
        ultraTranscriptOnly: "Ultra transcripts can't be exported.",
        notes: { "\($0) notes" },
        summary: { "Summary and \($0) key points" },
        topics: { "\($0) topics" },
        moments: { "\($0) moments" },
        chapters: { "\($0) chapters" },
        showNotes: "Show notes",
        transcript: { source in
            switch source {
            case .publisher: "Publisher transcript"
            case .device: "Transcript (transcribed on this Mac)"
            case .ultra: "YourPods Ultra transcript"
            }
        },
        translations: { "Translations: " + $0.joined(separator: ", ") })

    static let audioUrl = "https://cdn.example.com/hf-0042.mp3"
    static let feedUrl = "https://feeds.example.com/hardfork"

    static func episode(imageUrl: String? = nil, logoUrl: String? = "https://cdn.example.com/hf.jpg",
                        link: String? = "https://example.com/episodes/ai-election",
                        description: String? = "<p>Show notes.</p>", audioUrl: String? = EpisodeExportFixtures.audioUrl,
                        durationSeconds: Int? = 3733, season: Int? = 3, number: Double? = 42) -> Episode {
        let podcast = Podcast(url: feedUrl, title: "Hard Fork", logoUrl: logoUrl)
        let episode = Episode(guid: "hf-0042", title: "The AI Election", episodeDescription: description,
                              audioUrl: audioUrl, pubDate: Date(timeIntervalSince1970: 1_792_000_000), imageUrl: imageUrl,
                              durationSeconds: durationSeconds, link: link, podcast: podcast)
        episode.seasonNumber = season
        episode.episodeNumber = number
        return episode
    }

    static func note(_ seconds: Double, _ text: String) -> EpisodeNoteContent.Note {
        EpisodeNoteContent.Note(seconds: seconds, text: text, chapter: nil, quote: nil, tags: [], createdAt: Date(timeIntervalSince1970: 0))
    }

    static func cue(_ start: Double, _ text: String, speaker: String? = nil) -> EpisodeNoteCue {
        EpisodeNoteCue(start: start, duration: 5, text: text, speaker: speaker)
    }

    static let ultraResult = EpisodeNoteUltraResult(
        summary: "A summary.", keyPoints: ["One", "Two"],
        topics: [EpisodeNoteContent.Topic(title: "Polling", summary: nil, parts: [(start: 10, end: 20)])],
        moments: [EpisodeNoteContent.Moment(start: 12, title: "A moment", quote: nil),
                  EpisodeNoteContent.Moment(start: 30, title: "Another", quote: "q")])
}
