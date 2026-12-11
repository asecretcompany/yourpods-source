import XCTest
@testable import YourPods

// MARK: - Cancellable search (transcripts-6)

final class TranscriptSearchCancellationTests: XCTestCase {
    private let transcript = Transcript(items: (0..<10_000).map {
        TranscriptItem(text: "alpha line \($0)", start: Double($0), duration: 1)
    }, type: "text/plain")

    /// A keystroke that supersedes a search must be able to stop it: the pass checks for cancellation
    /// every `cancellationStride` cues rather than running to the end of a 50k-cue transcript.
    func test_findMatches_stopsWhenCancelled_withinOneChunk() {
        var checks = 0
        let cancelled = TranscriptSearchHelper.findMatches(query: "alpha", in: transcript) { checks += 1; return true }
        XCTAssertNil(cancelled, "a cancelled search publishes nothing")
        XCTAssertEqual(checks, 1, "it stopped at the first check")
    }

    func test_findMatches_whenNotCancelled_matchesTheSynchronousResult() {
        var checks = 0
        let all = TranscriptSearchHelper.findMatches(query: "line 99", in: transcript) { checks += 1; return false }
        XCTAssertEqual(all, TranscriptSearchHelper.findMatches(query: "line 99", in: transcript))
        XCTAssertGreaterThan(checks, 1)
        XCTAssertLessThanOrEqual(checks, transcript.items.count / TranscriptSearchHelper.cancellationStride + 1)
    }
}

// MARK: - Transcript Search Tests

final class TranscriptSearchTests: XCTestCase {
    
    // MARK: - Helpers
    
    private func makeTranscript(_ items: [(text: String, start: TimeInterval)]) -> Transcript {
        let transcriptItems = items.map { TranscriptItem(text: $0.text, start: $0.start, duration: 30) }
        return Transcript(items: transcriptItems, type: "text/plain")
    }
    
    // MARK: - Match Finding
    
    func test_transcriptSearch_findsExactMatch() {
        let transcript = makeTranscript([
            ("Hello world", 0),
            ("Swift is great", 30),
            ("Goodbye world", 60)
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "Swift is great", in: transcript)
        
        XCTAssertEqual(indices.count, 1)
        XCTAssertEqual(indices.first, 1)
    }
    
    func test_transcriptSearch_caseInsensitive() {
        let transcript = makeTranscript([
            ("Hello world", 0),
            ("SWIFT IS GREAT", 30),
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "swift is great", in: transcript)
        
        XCTAssertEqual(indices.count, 1)
        XCTAssertEqual(indices.first, 1)
    }
    
    func test_transcriptSearch_returnsCorrectIndices() {
        let transcript = makeTranscript([
            ("Welcome to the show", 0),
            ("Today we discuss Swift", 30),
            ("Swift is evolving fast", 60),
            ("Thanks for listening", 90)
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "Swift", in: transcript)
        
        XCTAssertEqual(indices, [1, 2], "Should find Swift in items at index 1 and 2")
    }
    
    func test_transcriptSearch_noMatchReturnsEmpty() {
        let transcript = makeTranscript([
            ("Hello world", 0),
            ("Goodbye world", 30),
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "Kubernetes", in: transcript)
        
        XCTAssertEqual(indices, [])
    }
    
    func test_transcriptSearch_partialWordMatch() {
        let transcript = makeTranscript([
            ("Understanding concurrency", 0),
            ("Using async patterns", 30),
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "concur", in: transcript)
        
        XCTAssertEqual(indices.count, 1)
        XCTAssertEqual(indices.first, 0)
    }
    
    // MARK: - Navigation
    
    func test_transcriptSearch_cyclesCorrectly() {
        // Given 3 matches at indices [1, 3, 5]
        let matchIndices = [1, 3, 5]
        
        // currentMatchIndex wraps around
        XCTAssertEqual(TranscriptSearchHelper.nextMatchIndex(current: 0, totalMatches: matchIndices.count), 1)
        XCTAssertEqual(TranscriptSearchHelper.nextMatchIndex(current: 1, totalMatches: matchIndices.count), 2)
        XCTAssertEqual(TranscriptSearchHelper.nextMatchIndex(current: 2, totalMatches: matchIndices.count), 0, "Should wrap to 0")
        
        XCTAssertEqual(TranscriptSearchHelper.previousMatchIndex(current: 0, totalMatches: matchIndices.count), 2, "Should wrap to last")
        XCTAssertEqual(TranscriptSearchHelper.previousMatchIndex(current: 1, totalMatches: matchIndices.count), 0)
        XCTAssertEqual(TranscriptSearchHelper.previousMatchIndex(current: 2, totalMatches: matchIndices.count), 1)
    }
    
    // MARK: - Edge Cases
    
    func test_EDGE_transcriptSearch_singleCharQuery_noResults() {
        let transcript = makeTranscript([
            ("A short sentence", 0),
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "A", in: transcript)
        
        XCTAssertEqual(indices, [], "Single character query should return no results")
    }
    
    func test_EDGE_transcriptSearch_emptyTranscript_noResults() {
        let transcript = Transcript(items: [], type: "text/plain")
        
        let indices = TranscriptSearchHelper.findMatches(query: "anything", in: transcript)
        
        XCTAssertEqual(indices, [])
    }
    
    func test_EDGE_transcriptSearch_emptyQuery_noResults() {
        let transcript = makeTranscript([
            ("Hello world", 0),
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "", in: transcript)
        
        XCTAssertEqual(indices, [])
    }
    
    func test_EDGE_transcriptSearch_multipleMatchesInSameItem() {
        let transcript = makeTranscript([
            ("Swift and more Swift discussion", 0),
            ("No match here", 30),
        ])
        
        let indices = TranscriptSearchHelper.findMatches(query: "Swift", in: transcript)
        
        // Item appears once in results even if the query matches multiple times within it
        XCTAssertEqual(indices.count, 1)
        XCTAssertEqual(indices.first, 0)
    }

    // MARK: - Current Cue

    /// The sheet highlights the cue under the playhead. The lookup moved out of a
    /// per-row computed property (it ran once per visible row on every playback
    /// tick), so this pins the semantics it carried: `start` inclusive, `end`
    /// exclusive, nothing in a gap, and the later cue where two overlap.
    func test_currentIndex_findsTheCueUnderThePlayhead() {
        let items = [
            TranscriptItem(text: "a", start: 0, duration: 10),   // 0..<10
            TranscriptItem(text: "b", start: 10, duration: 10),  // 10..<20
            TranscriptItem(text: "c", start: 25, duration: 10),  // 25..<35, gap 20..<25
            TranscriptItem(text: "d", start: 30, duration: 10),  // 30..<40, overlaps c
        ]
        let cases: [(position: TimeInterval, expected: Int?, why: String)] = [
            (0, 0, "start is inclusive"),
            (9.9, 0, "inside the first cue"),
            (10, 1, "end is exclusive: 10 belongs to the next cue"),
            (22, nil, "a gap between cues highlights nothing"),
            (32, 3, "overlapping cues: the later one wins"),
            (40, nil, "past the last cue's end"),
            (-1, nil, "before the first cue"),
        ]
        for c in cases {
            XCTAssertEqual(TranscriptListSheet.currentIndex(in: items, at: c.position), c.expected, c.why)
        }
        XCTAssertNil(TranscriptListSheet.currentIndex(in: [], at: 5), "empty transcript")
    }
}

// MARK: - Cue lookup index and cancellable search (transcripts-5, transcripts-6)

final class TranscriptTimelineIndexTests: XCTestCase {
    private func items(_ spec: [(Double, Double)]) -> [TranscriptItem] {
        spec.map { TranscriptItem(text: "x", start: $0.0, duration: $0.1) }
    }

    /// The index must answer exactly what the reference scan answers, whatever shape the cues have: the
    /// sorted fast path may only be taken when it cannot differ, and everything else keeps the scan.
    func test_index_matchesTheReferenceScan_onEveryCueShape() {
        let shapes: [(name: String, cues: [(Double, Double)])] = [
            ("ordered, with gaps", [(0, 2), (3, 2), (6, 4), (12, 1)]),
            ("touching", [(0, 2), (2, 2), (4, 2)]),
            ("overlapping rolling captions", [(0, 5), (2, 5), (4, 5), (10, 2)]),
            ("unsorted starts", [(10, 2), (0, 3), (5, 2)]),
            ("invalid cues between valid ones", [(0, 2), (3, 0), (4, -1), (5, 2), (.nan, 2), (8, .infinity), (9, 1)]),
            ("an overlap hidden behind an invalid cue", [(0, 6), (3, 0), (4, 1)]),
            ("single", [(1, 1)]),
            ("empty", []),
        ]
        let positions: [Double] = [-1, 0, 0.5, 1.999, 2, 2.5, 3, 4, 4.5, 5, 6, 7, 9, 9.5, 10, 11, 12, 12.5, 100, .nan, .infinity]
        for shape in shapes {
            let cues = items(shape.cues)
            let index = TranscriptTimelineIndex(items: cues)
            for position in positions {
                XCTAssertEqual(index.currentIndex(at: position), TranscriptTimeline.currentIndex(in: cues, at: position),
                               "\(shape.name) at \(position)")
            }
        }
    }

    func test_index_matchesTheReferenceScan_onLargeGeneratedTranscripts() {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(1 << 31)
        }
        var start = 0.0
        var ordered: [(Double, Double)] = []
        for _ in 0..<4_000 {
            start += next() * 3
            let duration = next() * 2
            ordered.append((start, duration))
            start += duration
        }
        let rolling = (0..<4_000).map { (Double($0) * 1.5, 3.0) }
        for (name, spec) in [("ordered", ordered), ("rolling", rolling)] {
            let cues = items(spec)
            let index = TranscriptTimelineIndex(items: cues)
            for _ in 0..<2_000 {
                let position = next() * ((spec.last?.0 ?? 0) + 5)
                XCTAssertEqual(index.currentIndex(at: position), TranscriptTimeline.currentIndex(in: cues, at: position),
                               "\(name) at \(position)")
            }
        }
    }

    /// A playback tick used to walk the transcript from the end, validating every cue it passed. In an
    /// ordered transcript the lookup now looks at a handful of cues, however long the transcript is.
    func test_orderedTranscript_lookupExaminesFewCues_notTheWholeTranscript() {
        let cues = items((0..<10_000).map { (Double($0) * 3, 2.5) })
        let index = TranscriptTimelineIndex(items: cues)
        var examined = 0
        var lookups = 0
        for position in stride(from: 0.5, to: 29_999, by: 1_499.5) {
            _ = index.currentIndex(at: position) { examined += 1 }
            lookups += 1
        }
        XCTAssertGreaterThan(lookups, 10)
        XCTAssertLessThanOrEqual(examined, lookups * 16, "log2(10,000) is 14: \(examined) cues examined over \(lookups) lookups")
    }

    func test_lookups_neverReadTheCuesAgain() {
        var reads = 0
        let index = TranscriptTimelineIndex(count: 1_000, start: { reads += 1; return Double($0) * 2 },
                                            duration: { _ in reads += 1; return 1 })
        let built = reads
        XCTAssertEqual(built, 2_000, "each cue is read once, when the index is built")
        for position in stride(from: 0.0, to: 2_000, by: 7) { _ = index.currentIndex(at: position) }
        XCTAssertEqual(reads, built, "a lookup must not touch the cues")
    }
}

@MainActor
final class TranscriptTimelineCacheTests: XCTestCase {
    private func items(_ spec: [(Double, Double)]) -> [TranscriptItem] {
        spec.map { TranscriptItem(text: "x", start: $0.0, duration: $0.1) }
    }

    /// The reader's body runs about twice a second while playing; the index is built when the transcript
    /// changes, not on each of those passes.
    func test_cache_buildsOncePerTranscript_notOncePerTick() {
        let cache = TranscriptTimelineCache()
        let first = items([(0, 2), (3, 2)])
        for position in stride(from: 0.0, to: 10, by: 0.5) { _ = cache.currentIndex(in: first, at: position) }
        XCTAssertEqual(cache.buildCount, 1)

        let second = items([(0, 2), (3, 2), (6, 2)])
        XCTAssertEqual(cache.currentIndex(in: second, at: 7), 2)
        XCTAssertEqual(cache.buildCount, 2, "a different transcript is a new index")
        XCTAssertEqual(cache.currentIndex(in: second, at: 1), 0)
        XCTAssertEqual(cache.buildCount, 2)
    }
}

