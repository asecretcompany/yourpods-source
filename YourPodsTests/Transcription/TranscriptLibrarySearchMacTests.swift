import XCTest
@testable import YourPods

final class TranscriptLibrarySearchMacTests: XCTestCase {
    func test_minimumUsesGraphemesWithoutTrimmingAndLocalizedCaseMatching() {
        let record = libraryRecord(cues: [.init(text: "Café COMMON 👨‍👩‍👧‍👦 family  ", start: 2, duration: 1)])
        let cases: [(String, Int)] = [("C", 0), ("👨‍👩‍👧‍👦", 0), ("common", 1), ("CAFÉ", 1), ("  ", 1), (" common  ", 0)]
        for (query, count) in cases {
            XCTAssertEqual(TranscriptLibrarySearch.findMatches(query: query, in: [record]).count, count, query)
        }
    }

    func test_matchesRetainExactIdentitySourceCueAndProvenance() throws {
        let input = DownloadSourceIdentity(podcastURL: "https://one.example/feed", originalAudioURL: "https://one.example/audio.mp3", fileSizeBytes: 99, fileModificationTimeMilliseconds: 5)
        let record = libraryRecord(source: .generatedOnThisMac, input: input, cues: [.init(text: "match first", start: 8, duration: 2), .init(text: "match second", start: 3, duration: 1)])
        let matches = TranscriptLibrarySearch.findMatches(query: "match", in: [record])
        XCTAssertEqual(matches.map(\.cueIndex), [1, 0])
        let hit = try XCTUnwrap(matches.first)
        XCTAssertEqual(hit.episodeID, record.episode.id)
        XCTAssertEqual(hit.source, .generatedOnThisMac)
        XCTAssertEqual(hit.episode.audioURL, record.episode.audioURL)
        XCTAssertEqual(hit.inputSource, input)
        XCTAssertEqual(hit.seekPosition, 3)
        XCTAssertEqual(hit.id, "generatedOnThisMac|https://one.example/feed|g|1")
    }

    func test_timingAndDateTitleCompositeTieOrderIsDeterministic() {
        let older = libraryRecord(feed: "https://z.example/feed", podcast: "A", date: nil, cues: [.init(text: "match", start: 1, duration: 1)])
        let newerB = libraryRecord(feed: "https://b.example/feed", podcast: "B", date: Date(timeIntervalSince1970: 10), cues: [.init(text: "match", start: 0, duration: 0)])
        let newerA = libraryRecord(feed: "https://a.example/feed", podcast: "A", date: Date(timeIntervalSince1970: 10), cues: [.init(text: "match zero", start: 0, duration: 0), .init(text: "match nan", start: .nan, duration: 1), .init(text: "match valid", start: 4, duration: 1), .init(text: "match negative", start: -1, duration: 2), .init(text: "match infinite end", start: .greatestFiniteMagnitude, duration: .greatestFiniteMagnitude)])
        let matches = TranscriptLibrarySearch.findMatches(query: "match", in: [older, newerB, newerA])
        XCTAssertEqual(matches.map { $0.episode.id.feedURL }, Array(repeating: newerA.episode.id.feedURL, count: 5) + [newerB.episode.id.feedURL, older.episode.id.feedURL])
        XCTAssertEqual(Array(matches.prefix(5)).map(\.cueIndex), [2, 0, 1, 3, 4])
        XCTAssertTrue(matches.filter { $0.cueIndex != 2 && $0.episodeID == newerA.episode.id }.allSatisfy { $0.seekPosition == nil })
    }
}

func libraryRecord(source: TranscriptRecordSource = .publisher, feed: String = "https://one.example/feed", guid: String = "g", podcast: String = "Podcast", date: Date? = nil, input: DownloadSourceIdentity? = nil, cues: [TranscriptCue] = [.init(text: "common words", start: 2, duration: 1)]) -> TranscriptRecord {
    TranscriptRecord(source: source, episode: .init(id: .init(feedURL: feed, guid: guid), episodeTitle: "Episode", podcastTitle: podcast, feedLanguage: "en", audioURL: "https://one.example/audio.mp3", transcriptURL: "https://one.example/transcript.vtt", transcriptType: "text/vtt", durationSeconds: 60, publishedAt: date, artworkURL: nil), createdAt: Date(timeIntervalSince1970: 1), languageIdentifier: "en", cues: cues, inputSource: input)
}
