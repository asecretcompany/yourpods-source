import XCTest
@testable import YourPods

final class MacTranscriptLibrarySearchPerformanceTests: XCTestCase {
    func test_productionMatcher500RecordsBy200CuesWarmQueries() async throws {
        let report = try await Task.detached { () throws -> [(String, Int, Double, Double)] in
            let corpus = (0..<500).map { record in
                libraryRecord(guid: "episode-\(record)", cues: (0..<200).map { cue in
                    .init(text: record == 499 && cue == 199 ? "common rareNeedle words" : "common short cue words", start: Double(cue), duration: 1)
                })
            }
            let preparationStart = ContinuousClock.now
            let prepared = try TranscriptLibrarySearch.prepare(records: corpus)
            let preparationElapsed = preparationStart.duration(to: .now).components
            let preparationMS = Double(preparationElapsed.seconds) * 1000 + Double(preparationElapsed.attoseconds) / 1_000_000_000_000_000
            print("P8_SEARCH_PREPARATION cue_count=\(prepared.cueCount) unique_text_count=\(prepared.uniqueTextCount) elapsed_ms=\(preparationMS)")
            var rows: [(String, Int, Double, Double)] = []
            for (query, expected) in [("common", 100_000), ("rareNeedle", 1), ("absentNeedle", 0)] {
                let warm = TranscriptLibrarySearch.findMatches(query: query, in: prepared)
                guard warm.count == expected else { return [(query, warm.count, -1, -1)] }
                var times: [Double] = []
                for _ in 0..<20 {
                    let begin = ContinuousClock.now
                    let matches = TranscriptLibrarySearch.findMatches(query: query, in: prepared)
                    guard matches.count == expected else { return [(query, matches.count, -1, -1)] }
                    let elapsed = begin.duration(to: .now).components
                    times.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1_000_000_000_000_000)
                }
                times.sort()
                rows.append((query, expected, (times[9] + times[10]) / 2, times[18]))
            }
            return rows
        }.value
        XCTAssertEqual(report.count, 3)
        for (query, count, median, p95) in report {
            XCTAssertGreaterThanOrEqual(median, 0, "Matcher must perform actual correct work: \(query), count=\(count)")
            print("P8_SEARCH_BENCHMARK query=\(query) count=\(count) median_ms=\(median) p95_ms=\(p95) threshold_ms=100")
        }
    }
}
