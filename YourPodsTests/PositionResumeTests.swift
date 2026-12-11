import XCTest
@testable import YourPods

@MainActor
final class PositionResumeTests: XCTestCase {
    
    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
    }
    
    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "savedQueue")
        UserDefaults.standard.removeObject(forKey: "savedCurrentItem")
        UserDefaults.standard.removeObject(forKey: "savedCurrentPosition")
        try await super.tearDown()
    }
    
    /// The resume target `playEpisode` loads: an explicit position wins, else the item's saved
    /// one; skip-intro lifts a target that is still inside the intro.
    func test_loadTargetPosition_table() {
        let rows: [(initial: TimeInterval?, saved: Int, skipIntro: Int, expected: TimeInterval, why: String)] = [
            (nil, 300, 0, 300, "falls back to the saved position when no initial position is given"),
            (600, 300, 0, 600, "an explicit initial position overrides the saved one"),
            (nil, 0, 0, 0, "a fresh episode starts at 0"),
            (nil, 10, 30, 30, "skip-intro lifts a saved position inside the intro"),
            (nil, 120, 30, 120, "skip-intro leaves a saved position beyond the intro alone"),
        ]
        for row in rows {
            XCTAssertEqual(AudioManager.loadTargetPosition(initialPosition: row.initial,
                                                           savedPositionSeconds: row.saved,
                                                           skipIntroSeconds: row.skipIntro,
                                                           startsAClip: false),
                           row.expected, row.why)
        }
    }
}
