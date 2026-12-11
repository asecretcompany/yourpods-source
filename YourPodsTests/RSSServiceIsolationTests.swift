import XCTest
@testable import YourPods

/// `RSSService` holds only immutable Sendable state.
final class RSSServiceIsolationTests: XCTestCase {
    /// Through a generic helper so the check is not folded into a compile-time "always true" warning.
    private func isActor(_ type: Any.Type) -> Bool { type is any Actor.Type }

    /// An actor runs every `fetchFeed` body on one executor, so each synchronous XML parse in a refresh waits for the one
    /// before it. `RSSService` holds only immutable Sendable state; it must not be an actor.
    func test_rssService_isNotAnActor_soFeedParsesRunInParallel() {
        XCTAssertFalse(isActor(RSSService.self), "RSSService is an actor: the 10-wide refresh window parses one feed at a time")
    }
}
