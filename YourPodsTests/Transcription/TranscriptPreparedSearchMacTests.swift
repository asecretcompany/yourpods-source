import XCTest
@testable import YourPods

final class TranscriptPreparedSearchMacTests: XCTestCase {
    func test_preparedCorpusPreservesLocalizedSubstringAndOrderingSemantics() throws {
        let inputs = [
            libraryRecord(feed: "https://b.example/feed", guid: "same", podcast: "B", date: Date(timeIntervalSince1970: 10), cues: [
                .init(text: "COMMON Café punctuation?!  ", start: 8, duration: 1),
                .init(text: "common cafe\u{301} family 👨‍👩‍👧‍👦", start: 3, duration: 1),
                .init(text: "common untimed", start: -1, duration: 1)
            ]),
            libraryRecord(source: .generatedOnThisMac, feed: "https://a.example/feed", guid: "same", podcast: "A", date: Date(timeIntervalSince1970: 10), input: .init(podcastURL: "https://a.example/feed", originalAudioURL: "https://one.example/audio.mp3", fileSizeBytes: 9, fileModificationTimeMilliseconds: 1), cues: [
                .init(text: "COMMON Café punctuation?!  ", start: 2, duration: 1)
            ])
        ]
        let corpus = try TranscriptLibrarySearch.prepare(records: inputs)
        XCTAssertEqual(corpus.cueCount, 4)
        XCTAssertEqual(corpus.uniqueTextCount, 3)
        for query in ["common", "CAFÉ", "fé", "?!", "  ", "mon", " common  ", "👨‍👩‍👧‍👦", "C", "", "absent"] {
            let expected = TranscriptLibrarySearch.findMatches(query: query, in: inputs)
            let actual = TranscriptLibrarySearch.findMatches(query: query, in: corpus)
            XCTAssertEqual(actual.map(\.id), expected.map(\.id), query)
            XCTAssertEqual(actual.map(\.cue.text), expected.map(\.cue.text), query)
            XCTAssertEqual(actual.map(\.seekPosition), expected.map(\.seekPosition), query)
            XCTAssertEqual(actual.map(\.source), expected.map(\.source), query)
            XCTAssertEqual(actual.map(\.inputSource), expected.map(\.inputSource), query)
        }
    }

    func test_identicalTextsKeepEveryCueAndQueriesStillMaterializeCompleteResults() throws {
        let inputs = (0..<4).map { record in
            libraryRecord(guid: "episode-\(record)", cues: (0..<12).map { cue in
                .init(text: cue == 11 ? "common rare words" : "common repeated words", start: Double(cue), duration: 1)
            })
        }
        let corpus = try TranscriptLibrarySearch.prepare(records: inputs)
        XCTAssertEqual(corpus.cueCount, 48)
        XCTAssertEqual(corpus.uniqueTextCount, 2)
        // Alternating and repeated queries all build the full requested output; no capped result list.
        for (query, count) in [("common", 48), ("rare", 4), ("absent", 0), ("common", 48), ("common", 48)] {
            let actual = TranscriptLibrarySearch.findMatches(query: query, in: corpus)
            XCTAssertEqual(actual.count, count, query)
            XCTAssertEqual(Set(actual.map(\.id)).count, count, query)
            XCTAssertEqual(actual.map(\.id), TranscriptLibrarySearch.findMatches(query: query, in: inputs).map(\.id), query)
        }
    }

    // Catches a two-letter query building a result for every cue of a large library.
    func test_limitStopsMaterializingAfterTheLeadingMatchesInTheSameOrder() throws {
        let inputs = (0..<20).map { record in
            libraryRecord(guid: "episode-\(record)", cues: (0..<50).map { cue in
                .init(text: cue % 5 == 0 ? "other words" : "the common words \(cue)", start: Double(cue), duration: 1)
            })
        }
        let corpus = try TranscriptLibrarySearch.prepare(records: inputs)
        let everything = TranscriptLibrarySearch.findMatches(query: "common", in: corpus)
        XCTAssertEqual(everything.count, 20 * 40, "the unlimited call still materializes every match")
        for limit in [1, 7, 799, 800, 801, 5_000] {
            let capped = TranscriptLibrarySearch.findMatches(query: "common", in: corpus, limit: limit)
            XCTAssertEqual(capped.count, min(limit, everything.count), "limit \(limit)")
            XCTAssertEqual(capped.map(\.id), everything.prefix(limit).map(\.id), "limit \(limit) keeps the leading matches in order")
        }
        XCTAssertEqual(TranscriptLibrarySearch.findMatches(query: "absent", in: corpus, limit: 5).count, 0)
        XCTAssertEqual(TranscriptLibrarySearch.findMatches(query: "t", in: corpus, limit: 5).count, 0, "the two-character minimum still applies")
    }

    @MainActor
    func test_cancelledPreparationThrowsBeforeBuildingCorpus() async {
        let entered = expectation(description: "owned preparation reached barrier")
        let barrier = PreparedPreparationBarrier(onEnter: { entered.fulfill() })
        let records = [libraryRecord()]
        let preparation = Task.detached { () -> Bool in
            await barrier.wait()
            do {
                _ = try TranscriptLibrarySearch.prepare(records: records)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await fulfillment(of: [entered], timeout: 1)
        preparation.cancel()
        await barrier.release()
        let cancelled = await preparation.value
        XCTAssertTrue(cancelled, "An already-cancelled owned worker must throw instead of publishing a corpus")
    }

    func test_allDistinctTextsRemainSearchableWithoutFixtureSpecificDeduplication() throws {
        let inputs = (0..<8).map { record in
            libraryRecord(guid: "episode-\(record)", cues: (0..<17).map { cue in
                .init(text: "unique passage \(record) / \(cue) café", start: Double(17 - cue), duration: 1)
            })
        }
        let corpus = try TranscriptLibrarySearch.prepare(records: inputs)
        XCTAssertEqual(corpus.cueCount, 136)
        XCTAssertEqual(corpus.uniqueTextCount, 136)
        for query in ["unique", "7 / 16", "CAFÉ", "pass", "missing"] {
            let actual = TranscriptLibrarySearch.findMatches(query: query, in: corpus)
            XCTAssertEqual(actual.map(\.id), TranscriptLibrarySearch.findMatches(query: query, in: inputs).map(\.id), query)
        }
    }
}

private actor PreparedPreparationBarrier {
    private let onEnter: @Sendable () -> Void
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }
    func wait() async {
        onEnter()
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
