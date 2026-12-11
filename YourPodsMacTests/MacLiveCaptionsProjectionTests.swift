import XCTest
@testable import YourPods

@MainActor
final class MacLiveCaptionsProjectionTests: XCTestCase {
    func test_halfOpenBoundariesGapsOverlapsAndUnsortedInputUseLastMatchingRow() {
        let cues = [captionCue("first", 1, 3), captionCue("overlap", 2, 1),
                    captionCue("after gap", 6, 2), captionCue("last in input", 1.5, 1)]
        let rows: [(Double, Int?)] = [(0, nil), (1, 0), (1.5, 3), (2, 3), (2.5, 1),
                                    (3, 0), (4, nil), (5.99, nil), (6, 2), (8, nil)]
        for (position, index) in rows {
            XCTAssertEqual(TranscriptTimeline.currentIndex(in: cues, at: position), index, "position \(position)")
            XCTAssertEqual(TranscriptTimeline.currentCue(in: cues, at: position), index.map { cues[$0] })
            XCTAssertEqual(TranscriptListSheet.currentIndex(in: cues.map(\.transcriptItem), at: position), index)
        }
    }

    func test_equalCuesKeepLaterReaderIndexRatherThanFirstEqualityMatch() {
        let cue = captionCue("identical", 2, 3)
        let items = [cue.transcriptItem, cue.transcriptItem]
        XCTAssertEqual(TranscriptTimeline.currentIndex(in: [cue, cue], at: 2), 1)
        XCTAssertEqual(TranscriptTimeline.currentIndex(in: items, at: 2), 1)
        XCTAssertEqual(TranscriptListSheet.currentIndex(in: items, at: 2), 1)
    }

    func test_invalidTimingCannotDisplaceAValidCue() {
        let valid = captionCue("valid", 0, 10)
        let invalid = [captionCue("negative", -1, 4), captionCue("zero", 1, 0),
                       captionCue("negative duration", 1, -1), captionCue("nan", .nan, 4),
                       captionCue("infinite", 1, .infinity), captionCue("nan duration", 1, .nan),
                       captionCue("overflow", .greatestFiniteMagnitude, .greatestFiniteMagnitude)]
        for cue in invalid {
            XCTAssertEqual(TranscriptTimeline.currentCue(in: [valid, cue], at: 2), valid, cue.text)
            XCTAssertNil(TranscriptTimeline.currentCue(in: [cue], at: 2), cue.text)
        }
        for position in [-Double.infinity, .infinity, .nan, -1] {
            XCTAssertNil(TranscriptTimeline.currentCue(in: [valid], at: position))
        }
    }

    func test_noEpisodeMissingEmptyUntimedAndInvalidSourcesAreDistinctFromTimedGaps() {
        let id = captionDescriptor().id
        let cue = captionCue("timed", 5, 2)
        XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: nil, transcript: captionTranscript([cue]), position: 5), .noEpisode)
        let absent: [Transcript?] = [nil, captionTranscript([]), captionTranscript([captionCue("text only", 0, 0)]),
                                     captionTranscript([captionCue("broken", 0, .infinity)])]
        for transcript in absent {
            XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: id, transcript: transcript, position: 5), .noTimedTranscript)
        }
        XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: id, transcript: captionTranscript([cue]), position: 4), .gap)
        XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: id, transcript: captionTranscript([cue]), position: 5), .caption(cue))
        XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: id, transcript: captionTranscript([cue]), position: 7), .gap)
        XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: id, transcript: captionTranscript([cue]), position: .nan), .gap)
    }

    func test_forwardBackwardSeekUsesPositionWithoutAccumulatingClockTime() {
        let cues = [captionCue("one", 0, 2), captionCue("two", 4, 3)]
        for (position, expected) in [(4.0, LiveCaptionState.caption(cues[1])), (1, .caption(cues[0])), (3, .gap), (7, .gap)] {
            XCTAssertEqual(LiveCaptionsProjection.captionState(itemIdentity: captionDescriptor().id,
                transcript: captionTranscript(cues), position: position), expected)
        }
    }
}

func captionCue(_ text: String, _ start: Double, _ duration: Double) -> TranscriptCue {
    TranscriptCue(text: text, start: start, duration: duration)
}
func captionTranscript(_ cues: [TranscriptCue]) -> Transcript {
    Transcript(items: cues.map(\.transcriptItem), type: "text/vtt")
}
func captionDescriptor(feed: String = "https://one.example/feed", guid: String = "same-guid", audio: String = "https://one.example/audio.mp3",
                       publisher: String? = "https://one.example/transcript.vtt", type: String? = "text/vtt") -> TranscriptEpisodeDescriptor {
    .init(id: .init(feedURL: feed, guid: guid), episodeTitle: "Episode", podcastTitle: "Podcast",
          feedLanguage: "en", audioURL: audio, transcriptURL: publisher, transcriptType: type,
          durationSeconds: 100, publishedAt: nil, artworkURL: nil)
}
func captionInput(feed: String = "https://one.example/feed", audio: String = "https://one.example/audio.mp3",
                  size: Int64 = 300, modified: Int64 = 100) -> DownloadSourceIdentity {
    .init(podcastURL: feed, originalAudioURL: audio, fileSizeBytes: size, fileModificationTimeMilliseconds: modified)
}
func captionRecord(_ text: String = "caption", source: TranscriptRecordSource = .publisher,
                   episode: TranscriptEpisodeDescriptor = captionDescriptor(), input: DownloadSourceIdentity? = nil,
                   cues: [TranscriptCue]? = nil) -> TranscriptRecord {
    .init(source: source, episode: episode, createdAt: Date(timeIntervalSince1970: 0), languageIdentifier: "en",
          cues: cues ?? [captionCue(text, 0, 10)], inputSource: input)
}
func captionContext(episode: TranscriptEpisodeDescriptor = captionDescriptor(), source: TranscriptRecordSource? = nil,
                    preference: UInt64 = 0, transcriptRevision: UInt64 = 0,
                    input: DownloadSourceIdentity? = nil) -> LiveCaptionsContext {
    .init(request: .init(sourceKey: .init(episode: episode, preferenceRevision: preference,
        transcriptRevision: transcriptRevision, generatorAvailable: true, selectedSource: source),
        preferGenerated: false, sourceRequestRevision: 0, storeRevision: 0, currentInputSource: input),
        isVisible: true, isUnlocked: true, visibilityRevision: 1, gateRevision: 1)
}
