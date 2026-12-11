import XCTest
@testable import YourPods

/// The storage-limit plan.
final class DownloadStoragePlannerTests: XCTestCase {

    private func item(_ guid: String, size: Int64, played: Double? = nil, downloaded: Double? = 0,
                      queued: Bool = false, playing: Bool = false,
                      policy: DownloadCleanupPolicy = .afterOneWeek) -> DownloadStorageItem {
        DownloadStorageItem(guid: guid, sizeBytes: size, playedDate: played.map(Date.init(timeIntervalSince1970:)),
                            downloadDate: downloaded.map(Date.init(timeIntervalSince1970:)),
                            isQueued: queued, isPlaying: playing, policy: policy)
    }

    func test_plan_offOrUnderTheLimit_deletesNothing() {
        let items = [item("a", size: 100, played: 1)]
        XCTAssertEqual(DownloadStoragePlanner.plan(items: items, limitBytes: 0),
                       DownloadStoragePlan(delete: [], autoDownloadsPaused: false))
        XCTAssertEqual(DownloadStoragePlanner.plan(items: items, limitBytes: 100),
                       DownloadStoragePlan(delete: [], autoDownloadsPaused: false))
    }

    func test_plan_deletesTheOldestPlayedFirst_untilUnderTheLimit() {
        let items = [item("new", size: 40, played: 300), item("old", size: 40, played: 100),
                     item("mid", size: 40, played: 200)]
        XCTAssertEqual(DownloadStoragePlanner.plan(items: items, limitBytes: 50),
                       DownloadStoragePlan(delete: ["old", "mid"], autoDownloadsPaused: false))
    }

    func test_plan_neverDeletesUnplayedQueuedPlayingOrNever_andPausesWhenStillOver() {
        let items = [item("unplayed", size: 50), item("queued", size: 50, played: 1, queued: true),
                     item("playing", size: 50, played: 1, playing: true),
                     item("keep", size: 50, played: 1, policy: .never)]
        XCTAssertEqual(DownloadStoragePlanner.plan(items: items, limitBytes: 10),
                       DownloadStoragePlan(delete: [], autoDownloadsPaused: true))
    }

    func test_plan_tieBreaksByDownloadDateThenGuid() {
        let items = [item("b", size: 10, played: 5, downloaded: 2), item("a", size: 10, played: 5, downloaded: 2),
                     item("c", size: 10, played: 5, downloaded: 1)]
        XCTAssertEqual(DownloadStoragePlanner.plan(items: items, limitBytes: 0 + 1).delete, ["c", "a", "b"])
    }
}
