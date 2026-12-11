import XCTest
@testable import YourPods

@MainActor
final class TranscriptReaderTimingMacTests: XCTestCase {
    // Catches inherited timing after a changed fingerprint, removed source or other feed.
    func test_generatedTimingRequiresCapturedRecordAndCurrentExactInputTable() {
        let record = Self.record()
        let request = TranscriptPresentationRequest(record.episode)
        let good = Self.input()
        let cases: [(String, DownloadSourceIdentity?, DownloadSourceIdentity?, TranscriptPresentationRequest?, Bool)] = [
            ("exact", good, good, request, true),
            ("removed", good, nil, request, false),
            // The composition helper must withdraw currentInput for these actual-playing cases,
            // even when the checked download elsewhere on disk has the recorded fingerprint.
            ("playing stream despite matching download", good, nil, request, false),
            ("old loaded local source after replacement", good, nil, request, false),
            ("legacy provenance absent", nil, good, request, false),
            ("replacement size", good, Self.input(size: 21), request, false),
            ("replacement modification", good, Self.input(modification: 6), request, false),
            ("other feed", good, Self.input(feed: "https://other.example/feed"), request, false),
            ("changed original audio", good, Self.input(audio: "https://one.example/new.mp3"), request, false),
            ("no playback", good, good, nil, false),
            ("same GUID other feed playback", good, good, TranscriptPresentationRequest(libraryRecord(feed: "https://other.example/feed").episode), false)
        ]
        for (name, captured, current, playback, expected) in cases {
            XCTAssertEqual(TranscriptReaderTimingPolicy.canSeek(cue: record.cues[0], source: .generatedOnThisMac,
                recordedInput: captured, currentInput: current, presentation: request, playback: playback), expected, name)
        }
    }

    // Catches mistakenly applying purchase/local-download gates to ordinary publisher seeks.
    func test_publisherTimingNeedsOnlyValidCueAndExactPlaybackSourceTable() {
        let request = TranscriptPresentationRequest(libraryRecord().episode)
        let cases: [(TranscriptCue, Bool)] = [
            (.init(text: "valid", start: 2, duration: 1), true),
            (.init(text: "untimed", start: 0, duration: 0), false),
            (.init(text: "negative", start: -1, duration: 2), false),
            (.init(text: "nan", start: .nan, duration: 2), false),
            (.init(text: "infinity", start: 2, duration: .infinity), false),
            (.init(text: "overflow", start: .greatestFiniteMagnitude, duration: .greatestFiniteMagnitude), false)
        ]
        for (cue, expected) in cases {
            XCTAssertEqual(TranscriptReaderTimingPolicy.canSeek(cue: cue, source: .publisher,
                recordedInput: nil, currentInput: nil, presentation: request, playback: request), expected, cue.text)
        }
        let changed = libraryRecord(feed: "https://different.example/feed").episode
        XCTAssertFalse(TranscriptReaderTimingPolicy.canSeek(cue: cases[0].0, source: .publisher,
            recordedInput: nil, currentInput: nil, presentation: request,
            playback: TranscriptPresentationRequest(changed)))
    }

    // Catches dropping provenance while publishing saved generated text and I/O on cue checks.
    func test_freeReaderCapturesExactRecordAndUsesCurrentMemoryProofForSeeks() async throws {
        let record = Self.record()
        let generator = ReaderValueGenerator(record: record)
        var recordReads = 0
        let access = TranscriptSourceAccess(generator: generator, publisherLoader: { _, _ in nil }, savedRecordLoader: { id, source in
            recordReads += 1
            return id == record.episode.id && source == record.source ? record : nil
        })
        let loaded = await access.load(record.episode, preferGenerated: true, preferenceRevision: 0, transcriptRevision: 0)
        XCTAssertEqual(loaded?.items.map(\.text), ["saved generated passage"])
        XCTAssertEqual(access.loadedRecord?.inputSource, Self.input())
        XCTAssertEqual(access.loadedRecord?.episode.id, record.episode.id)
        let playback = TranscriptPresentationRequest(record.episode)
        for _ in 0..<50 {
            XCTAssertTrue(access.canSeek(cue: record.cues[0], playback: playback, currentInput: Self.input()))
        }
        XCTAssertFalse(access.canSeek(cue: record.cues[0], playback: playback, currentInput: nil))
        XCTAssertFalse(access.canSeek(cue: record.cues[0], playback: playback, currentInput: Self.input(size: 21)))
        XCTAssertEqual(access.transcript?.items.map(\.text), ["saved generated passage"])
        XCTAssertEqual(recordReads, 1)
    }

    // Catches an old saved-record callback publishing text/provenance for a newer episode.
    func test_suspendedSavedRecordCannotReplaceNewReaderSource() async {
        let entered = expectation(description: "old record entered")
        let pause = ReaderRecordPause(onEnter: { entered.fulfill() })
        let oldRecord = Self.record()
        let newRecord = libraryRecord(source: .generatedOnThisMac, feed: "https://other.example/feed",
            input: Self.input(feed: "https://other.example/feed"), cues: [.init(text: "new saved passage", start: 3, duration: 1)])
        let access = TranscriptSourceAccess(generator: ReaderValueGenerator(record: oldRecord), publisherLoader: { _, _ in nil }, savedRecordLoader: { id, _ in
            if id == oldRecord.episode.id { await pause.wait(); return oldRecord }
            return newRecord
        })
        let old = Task { await access.load(oldRecord.episode, preferGenerated: true, preferenceRevision: 0, transcriptRevision: 0) }
        await fulfillment(of: [entered], timeout: 2)
        _ = await access.load(newRecord.episode, preferGenerated: true, preferenceRevision: 0, transcriptRevision: 0)
        await pause.release()
        _ = await old.value
        XCTAssertEqual(access.transcript?.items.map(\.text), ["new saved passage"])
        XCTAssertEqual(access.loadedRecord?.episode.id.feedURL, "https://other.example/feed")
        let cancelled = await pause.resumedCancelled
        XCTAssertTrue(cancelled)
    }

    private static func input(feed: String = "https://one.example/feed", audio: String = "https://one.example/audio.mp3", size: Int64 = 20, modification: Int64 = 5) -> DownloadSourceIdentity {
        DownloadSourceIdentity(podcastURL: feed, originalAudioURL: audio,
            fileSizeBytes: size, fileModificationTimeMilliseconds: modification)
    }
    private static func record() -> TranscriptRecord {
        libraryRecord(source: .generatedOnThisMac, input: input(), cues: [.init(text: "saved generated passage", start: 2, duration: 1)])
    }
}

@MainActor
private final class ReaderValueGenerator: TranscriptGenerating {
    let speechIsAvailable = false
    let record: TranscriptRecord
    init(record: TranscriptRecord) { self.record = record }
    func readiness(for episode: TranscriptEpisodeDescriptor) async -> TranscriptGenerationReadiness { .speechUnavailable }
    func transcript(for id: TranscriptEpisodeID, source: TranscriptRecordSource) async -> Transcript? {
        id == record.episode.id && source == record.source ? record.transcript : nil
    }
    func generate(_ episode: TranscriptEpisodeDescriptor, progress: @escaping @MainActor (TranscriptGenerationProgress) -> Void) async throws -> Transcript { throw ReaderFixtureFailure.unavailable }
    func cancel(episodeID: TranscriptEpisodeID) {}
}

private enum ReaderFixtureFailure: Error { case unavailable }
private actor ReaderRecordPause {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var resumedCancelled = false
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        onEnter()
        if !released { await withCheckedContinuation { continuation = $0 } }
        resumedCancelled = Task.isCancelled
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
