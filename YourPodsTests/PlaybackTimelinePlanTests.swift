import XCTest
@testable import YourPods

/// The playback widget's timeline is one entry whose progress runs on a clock
/// (`PlaybackTimelinePlan`), not 24 projected entries that each re-encode the artwork.
final class PlaybackTimelinePlanTests: XCTestCase {

    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func data(isPlaying: Bool, position: Int, duration: Int) -> ComplicationData {
        var data = ComplicationData.empty
        data.nowPlayingTitle = "Episode"
        data.isPlaying = isPlaying
        data.positionSeconds = position
        data.durationSeconds = duration
        data.lastUpdated = now
        return data
    }

    func test_progressClock_runsFromTheStoredWriteTime_notFromTheRead() {
        var written = data(isPlaying: true, position: 600, duration: 3600)
        written.lastUpdated = now.addingTimeInterval(-90)          // the app wrote it 90 s before WidgetKit reads it
        XCTAssertEqual(PlaybackTimelinePlan.progressInterval(for: written, at: now)?.lowerBound,
                       now.addingTimeInterval(-690), "0:00 was 600 s before the write, not before the read")
        XCTAssertEqual(PlaybackTimelinePlan.refreshDate(for: written, at: now), now.addingTimeInterval(720))

        var skewed = written
        skewed.lastUpdated = now.addingTimeInterval(30)            // EDGE: a stamp in the future never runs the bar backwards
        XCTAssertEqual(PlaybackTimelinePlan.progressInterval(for: skewed, at: now)?.lowerBound, now.addingTimeInterval(-600))

        var stale = written
        stale.lastUpdated = now.addingTimeInterval(-4_000)        // EDGE: the app was killed mid-play over an hour ago
        XCTAssertNil(PlaybackTimelinePlan.progressInterval(for: stale, at: now), "an interval wholly in the past is not advancing")
        XCTAssertNil(PlaybackTimelinePlan.refreshDate(for: stale, at: now), "never a reload date in the past")
    }

    // MARK: - Progress clock and refresh date

    func test_progressClockAndRefresh_followPlaybackState() {
        let cases: [(name: String, isPlaying: Bool, position: Int, duration: Int,
                     interval: ClosedRange<TimeInterval>?, refresh: TimeInterval?)] = [
            // The refresh re-anchors the clock at least every 12 minutes (720s).
            ("playing mid-episode", true, 600, 3600, -600...3000, 720),
            ("playing from the start", true, 0, 1800, 0...1800, 720),
            ("EDGE: episode ends before the 12-minute re-anchor", true, 0, 300, 0...300, 300),
            ("EDGE: episode ends exactly at the re-anchor", true, 2880, 3600, -2880...720, 720),
            ("paused", false, 600, 3600, nil, nil),
            ("EDGE: playing with no known duration", true, 600, 0, nil, nil),
            ("EDGE: playing at the end", true, 3600, 3600, nil, nil),
            ("EDGE: playing past the end", true, 3700, 3600, nil, nil),
            ("EDGE: negative position counts from 0:00", true, -5, 3600, 0...3600, 720),
        ]
        for c in cases {
            let d = data(isPlaying: c.isPlaying, position: c.position, duration: c.duration)
            let interval = PlaybackTimelinePlan.progressInterval(for: d, at: now)
            XCTAssertEqual(interval?.lowerBound, c.interval.map { now.addingTimeInterval($0.lowerBound) }, c.name)
            XCTAssertEqual(interval?.upperBound, c.interval.map { now.addingTimeInterval($0.upperBound) }, c.name)
            XCTAssertEqual(PlaybackTimelinePlan.refreshDate(for: d, at: now),
                           c.refresh.map { now.addingTimeInterval($0) }, c.name)
        }
    }
}
