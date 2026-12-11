import Synchronization
import XCTest
@testable import YourPods

final class TranscriptProgressCoalescerTests: XCTestCase {
    func test_admits_atMostOncePerInterval_andAlwaysOnAPhaseChange() {
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let coalescer = TranscriptProgressCoalescer(interval: .milliseconds(250), now: { clock.withLock { $0 } })
        let rows: [(ms: Int, phase: TranscriptGenerationProgress.Phase, admitted: Bool)] = [
            (0, .transcribing, true), (100, .transcribing, false), (249, .transcribing, false), (250, .transcribing, true),
            (260, .transcribing, false), (270, .preparingAnalyzer, true), (280, .transcribing, true), (290, .transcribing, false),
        ]
        for row in rows {
            clock.withLock { $0 = start + .milliseconds(row.ms) }
            XCTAssertEqual(coalescer.admits(.init(phase: row.phase, fractionCompleted: 0.5)), row.admitted, "\(row.ms) ms")
        }
        coalescer.reset()
        XCTAssertTrue(coalescer.admits(.init(phase: .transcribing)), "a new job's first reading passes")
    }
}
