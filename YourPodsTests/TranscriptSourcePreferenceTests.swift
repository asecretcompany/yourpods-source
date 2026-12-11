import XCTest
@testable import YourPods

final class TranscriptSourcePreferenceTests: XCTestCase {
    func test_sourceOrderAndFallbacks() {
        let generated = Transcript(items: [TranscriptItem(text: "generated", start: 1, duration: 2)], type: "text/plain")
        let publisher = Transcript(items: [TranscriptItem(text: "publisher", start: 3, duration: 4)], type: "text/vtt")
        let cases: [(Bool, Transcript?, Transcript?, String?)] = [
            (false, generated, publisher, "publisher"), (true, generated, publisher, "generated"),
            (false, generated, nil, "generated"), (true, nil, publisher, "publisher"),
            (false, nil, publisher, "publisher"), (true, generated, nil, "generated"),
            (false, nil, nil, nil), (true, nil, nil, nil)
        ]
        for (preferGenerated, generatedValue, publisherValue, expected) in cases {
            let result = TranscriptSourcePreference.resolve(preferGeneratedOnThisMac: preferGenerated,
                                                            generated: generatedValue, publisher: publisherValue)
            XCTAssertEqual(result?.items.first?.text, expected)
            XCTAssertEqual(result?.type, expected == "publisher" ? "text/vtt" : expected == "generated" ? "text/plain" : nil)
        }
    }
}

// MARK: - The timing notice (transcripts-3)


final class TranscriptTimingNoticeTests: XCTestCase {
    private func identity(_ size: Int64) -> DownloadSourceIdentity {
        DownloadSourceIdentity(podcastURL: "https://f.example/feed", originalAudioURL: "https://f.example/a.mp3",
                               fileSizeBytes: size, fileModificationTimeMilliseconds: 1)
    }

    /// "The downloaded audio has changed" is a claim about the file. It was shown whenever the proof of
    /// the audio now playing was missing, which is also true when this episode is not playing at all or is
    /// streaming. Only a proof that exists and differs from the recorded one says the file changed.
    func test_noticeSaysTheAudioChanged_onlyWhenAProofExistsAndDiffers() {
        let recorded = identity(100)
        let rows: [(name: String, source: TranscriptReaderSource?, recorded: DownloadSourceIdentity?,
                    playing: Bool, current: DownloadSourceIdentity?, expected: TranscriptTimingNotice)] = [
            ("another episode is playing", .generatedOnThisMac, recorded, false, nil, .none),
            ("this episode streams, so there is no file to compare", .generatedOnThisMac, recorded, true, nil, .needsDownloadedPlayback),
            ("playing from the same download", .generatedOnThisMac, recorded, true, recorded, .none),
            ("playing from a different file", .generatedOnThisMac, recorded, true, identity(200), .audioChanged),
            ("a record that never captured its audio cannot be trusted for seeking", .generatedOnThisMac, nil, true, recorded, .audioChanged),
            ("a record with no proof, nothing playing", .generatedOnThisMac, nil, false, nil, .audioChanged),
            ("the podcast's own transcript has no input to change", .publisher, nil, true, nil, .none),
            ("Ultra's file has no input to change", .ultra, nil, true, nil, .none),
            ("nothing loaded", nil, nil, true, recorded, .none),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptTimingNotice.notice(loadedSource: row.source, recordedInput: row.recorded,
                isPlayingThisEpisode: row.playing, currentInput: row.current), row.expected, row.name)
        }
    }

    /// A reader may seek on a cue only when the transcript's timings can be trusted against the audio. The
    /// publisher's and Ultra's files carry their own timings and no recorded input, so both seek; this
    /// device's own transcript needs a proof of the audio it was made from, and has none here.
    func test_canSeek_treatsUltraLikeThePublisher() {
        let episode = TranscriptEpisodeDescriptor(
            id: TranscriptEpisodeID(feedURL: "https://f.example/feed", guid: "g"), episodeTitle: "Episode",
            podcastTitle: "Podcast", feedLanguage: "en", audioURL: "https://f.example/a.mp3",
            transcriptURL: nil, transcriptType: nil, durationSeconds: 60, publishedAt: nil, artworkURL: nil)
        let request = TranscriptPresentationRequest(episode)
        let cue = TranscriptCue(text: "a line", start: 1, duration: 2)
        let rows: [(name: String, source: TranscriptReaderSource, playback: TranscriptPresentationRequest?, expected: Bool)] = [
            ("Ultra seeks", .ultra, request, true),
            ("the publisher seeks", .publisher, request, true),
            ("this device's transcript has no recorded input to match", .generatedOnThisMac, request, false),
            ("Ultra with nothing playing", .ultra, nil, false),
            ("the publisher with nothing playing", .publisher, nil, false),
            ("this device's transcript with nothing playing", .generatedOnThisMac, nil, false),
        ]
        for row in rows {
            XCTAssertEqual(TranscriptReaderTimingPolicy.canSeek(cue: cue, source: row.source, recordedInput: nil,
                currentInput: nil, presentation: request, playback: row.playback), row.expected, row.name)
        }
    }
}
