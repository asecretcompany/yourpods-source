import XCTest
@testable import YourPods

/// The pure merge behind Pro group membership sync (the server's "Assignments — the second writer" rule).
///
/// `l` is the group a show is in on this device, `b` the group the last settled sync left it in, `s` the group the
/// server holds. A show nobody changed since `b` takes the server's value; a show this device moved keeps its own.
final class GroupAssignmentMergeTests: XCTestCase {

    private struct Row {
        let name: String
        let local: [String: String]
        let base: [String: String]?
        let server: [String: String]
        let subscribed: Set<String>
        let known: Set<String>
        let expectedChanges: [GroupAssignmentMerge.LocalChange]
        let expectedDesired: [String: String]
    }

    private static let a = "https://a/feed"
    private static let b = "https://b/feed"
    private static let known: Set<String> = ["S1", "S2", "S3"]

    func test_merge_table() {
        let a = Self.a
        let b = Self.b
        let rows: [Row] = [
            Row(name: "1 first merge: server wins a collision",
                local: [a: "S1"], base: nil, server: [a: "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: "S2")], expectedDesired: [a: "S2"]),
            Row(name: "2 first merge: a show only this device has keeps its group",
                local: [a: "S1"], base: nil, server: [:], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [a: "S1"]),
            Row(name: "3 first merge: a show only the server has is adopted",
                local: [:], base: nil, server: [a: "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: "S2")], expectedDesired: [a: "S2"]),
            Row(name: "4 unchanged here, moved there: adopt",
                local: [a: "S1"], base: [a: "S1"], server: [a: "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: "S2")], expectedDesired: [a: "S2"]),
            Row(name: "5 unchanged here, removed there: ungroup here",
                local: [a: "S1"], base: [a: "S1"], server: [:], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: nil)], expectedDesired: [:]),
            Row(name: "6 moved here, unchanged there: keep ours",
                local: [a: "S3"], base: [a: "S1"], server: [a: "S1"], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [a: "S3"]),
            Row(name: "7 moved on both sides: local wins (by design)",
                local: [a: "S3"], base: [a: "S1"], server: [a: "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [a: "S3"]),
            Row(name: "8 a server row for a show this device does not subscribe to is kept",
                local: [a: "S1"], base: [a: "S1"], server: [a: "S1", "https://other/feed": "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [a: "S1", "https://other/feed": "S2"]),
            Row(name: "9 a feed URL spelled differently on the server is a different row, never normalised",
                local: [a: "S1"], base: nil, server: ["http://a/feed": "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [a: "S1", "http://a/feed": "S2"]),
            Row(name: "10 a server group this device does not hold is not adopted",
                local: [:], base: nil, server: [a: "S9"], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [:]),
            Row(name: "11 a local group id that is not a group here is left alone, and never pushed",
                local: [a: "S9"], base: nil, server: [:], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [:]),
            Row(name: "11b dangling, a base with no entry for the show, nothing on the server: left alone",
                local: [a: "S9"], base: [:], server: [:], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [:]),
            Row(name: "11c dangling, the base names another group, nothing on the server: left alone",
                local: [a: "S9"], base: [a: "S1"], server: [:], subscribed: [a], known: Self.known,
                expectedChanges: [], expectedDesired: [:]),
            Row(name: "11d dangling and the base names it (this profile's own folder is gone): cleared",
                local: [a: "S9"], base: [a: "S9"], server: [:], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: nil)], expectedDesired: [:]),
            Row(name: "11e dangling, first merge, the server assigns a group this profile holds: the shared field takes it",
                local: [a: "S9"], base: nil, server: [a: "S2"], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: "S2")], expectedDesired: [a: "S2"]),
            Row(name: "12 a dangling local id is not a local edit: the server's group is adopted",
                local: [a: "S9"], base: [a: "S1"], server: [a: "S1"], subscribed: [a], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: "S1")], expectedDesired: [a: "S1"]),
            Row(name: "changes come back sorted by feed URL",
                local: [b: "S1", a: "S1"], base: nil, server: [b: "S2", a: "S2"], subscribed: [a, b], known: Self.known,
                expectedChanges: [.init(podcastUrl: a, groupId: "S2"), .init(podcastUrl: b, groupId: "S2")],
                expectedDesired: [a: "S2", b: "S2"]),
        ]
        for row in rows {
            let result = GroupAssignmentMerge.merge(local: row.local, base: row.base, server: row.server,
                                                    subscribed: row.subscribed, knownGroupIds: row.known)
            XCTAssertEqual(result, GroupAssignmentMerge.Result(localChanges: row.expectedChanges, desired: row.expectedDesired),
                           "row \(row.name)")
        }
    }
}
