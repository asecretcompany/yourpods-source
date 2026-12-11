import XCTest
@testable import YourPods

/// Per-podcast skip distances on the Watch. The context keeps `skipForwardSeconds` / `skipBackwardSeconds` as
/// the GLOBAL: they drive standalone Watch playback, and an installed Watch build reads them with that meaning. The phone's
/// loaded show's distances travel as two new keys, which only the Watch's remote player (skips relayed to the phone) reads; an
/// older phone that sends neither leaves the remote player on the global, as before.
final class WatchSkipContextTests: XCTestCase {

    func test_skipContext_keepsTheGlobalKeys_andAddsThePhonesLoadedShow() {
        let context = WatchService.skipContext(loaded: SkipIntervals(forward: 60, backward: 20),
                                               global: SkipIntervals(forward: 30, backward: 15))
        XCTAssertEqual(context, [
            "skipForwardSeconds": 30, "skipBackwardSeconds": 15,
            "phoneSkipForwardSeconds": 60, "phoneSkipBackwardSeconds": 20,
        ])
    }
}
