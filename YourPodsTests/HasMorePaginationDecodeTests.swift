import XCTest
@testable import YourPods

/// `hasMore` (`"hasMore": len(states) >= limit`, server page size 500) was
/// sent on every `/playback/recent` response and decoded nowhere — `RecentResponse`
/// declared no such field, so a truncated page was indistinguishable from a
/// complete one and iOS converged one page per sync cycle regardless of backlog
/// size.
///
/// These tests drive `YourPodsProClient.parseRecentResponse` directly — the pure
/// decode, no network round-trip — mirroring `FavoriteAbsentFieldTests`' own
/// note on why a decode contract has to reach the decode rather than the apply
/// layer three steps downstream.
final class HasMorePaginationDecodeTests: XCTestCase {

    private static func response(hasMoreField: String?) -> Data {
        let hasMore = hasMoreField.map { ", \"hasMore\": \($0)" } ?? ""
        return Data("""
        { "states": [], "timestamp": "2026-08-02T01:00:00Z"\(hasMore) }
        """.utf8)
    }

    func test_hasMoreTrue_decodesAsTrue() throws {
        let parsed = try YourPodsProClient.parseRecentResponse(Self.response(hasMoreField: "true"))
        XCTAssertTrue(parsed.hasMore)
    }

    func test_hasMoreFalse_decodesAsFalse() throws {
        let parsed = try YourPodsProClient.parseRecentResponse(Self.response(hasMoreField: "false"))
        XCTAssertFalse(parsed.hasMore)
    }

    /// The adversarial case, and the one that actually matters: a server
    /// predating this field (or any reply that simply omits the key) must read
    /// as "no more" — the earlier behavior of converging one page per cycle —
    /// never as "keep looping forever" against a server that will never say
    /// otherwise. A fixture that always includes `hasMore` cannot expose this;
    /// this one omits the key entirely rather than setting it false.
    func test_hasMoreAbsent_decodesAsFalse_notAsKeepLooping() throws {
        let parsed = try YourPodsProClient.parseRecentResponse(Self.response(hasMoreField: nil))
        XCTAssertFalse(
            parsed.hasMore,
            "an absent hasMore must default to false, or a server predating this field would make "
            + "the client loop until the page cap on every single sync"
        )
    }
}
