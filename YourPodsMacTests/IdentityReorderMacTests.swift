import XCTest
@testable import YourPods

final class IdentityReorderMacTests: XCTestCase {
    func test_readOnlyMapperSupportsMultipleSourcesAndEndDestination() {
        let move = IdentityReorder.arguments(moving: ["c", "a"], before: nil, in: ["a", "b", "c", "d"])
        XCTAssertEqual(move?.from, IndexSet([0, 2]))
        XCTAssertEqual(move?.to, 4)
    }

    func test_readOnlyMapperResolvesLiveOffsetsAndRejectsAmbiguousIdentity() {
        let move = IdentityReorder.arguments(moving: ["b"], before: "a", in: ["x", "a", "b", "c"])
        XCTAssertEqual(move?.from, IndexSet(integer: 2))
        XCTAssertEqual(move?.to, 1)
        XCTAssertNil(IdentityReorder.arguments(moving: ["a"], before: nil, in: ["a", "b", "a"]))
        XCTAssertNil(IdentityReorder.arguments(moving: ["b"], before: "c", in: ["a", "b", "c"]))
    }
}
