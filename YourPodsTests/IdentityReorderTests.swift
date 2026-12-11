import XCTest
@testable import YourPods

final class IdentityReorderTests: XCTestCase {
    func test_arguments_applyIdentityMovesToTheExpectedOrder() {
        let cases: [(name: String, ids: [String], moving: [String], before: String?, expected: [String], from: IndexSet, to: Int)] = [
            ("move middle before first", ["a", "b", "c", "d"], ["c"], "a", ["c", "a", "b", "d"], IndexSet(integer: 2), 0),
            ("move first before last", ["a", "b", "c", "d"], ["a"], "d", ["b", "c", "a", "d"], IndexSet(integer: 0), 3),
            ("move several to end", ["a", "b", "c", "d"], ["a", "c"], nil, ["b", "d", "a", "c"], IndexSet([0, 2]), 4),
            ("source input order does not change visual order", ["a", "b", "c", "d"], ["c", "a"], nil, ["b", "d", "a", "c"], IndexSet([0, 2]), 4),
        ]

        for row in cases {
            guard let move = IdentityReorder.arguments(moving: row.moving, before: row.before, in: row.ids) else {
                XCTFail("Expected arguments for \(row.name)")
                continue
            }
            XCTAssertEqual(move.from, row.from, row.name)
            XCTAssertEqual(move.to, row.to, row.name)
            var actual = row.ids
            actual.move(fromOffsets: move.from, toOffset: move.to)
            XCTAssertEqual(actual, row.expected, row.name)
        }
    }

    func test_arguments_resolveAgainstTheRefreshedLiveList() {
        let move = IdentityReorder.arguments(moving: ["b"], before: "a", in: ["x", "a", "b", "c"])
        XCTAssertEqual(move?.from, IndexSet(integer: 2))
        XCTAssertEqual(move?.to, 1)
    }

    func test_arguments_rejectInvalidOrUnchangedMoves() {
        let cases: [(name: String, ids: [String], moving: [String], before: String?)] = [
            ("empty ordered list", [], ["a"], nil),
            ("empty sources", ["a", "b"], [], nil),
            ("unknown source", ["a", "b"], ["x"], nil),
            ("unknown destination", ["a", "b"], ["a"], "x"),
            ("repeated sources", ["a", "b"], ["a", "a"], nil),
            ("repeated list identity", ["a", "b", "a"], ["b"], nil),
            ("destination is moving", ["a", "b", "c"], ["a", "b"], "b"),
            ("unchanged order", ["a", "b", "c"], ["b"], "c"),
        ]

        for row in cases {
            XCTAssertNil(IdentityReorder.arguments(moving: row.moving, before: row.before, in: row.ids), row.name)
        }
    }
}
