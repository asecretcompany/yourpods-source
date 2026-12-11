import XCTest
@testable import YourPods

/// The three-way merge of a server copy into the device's record and the diff against a per-account base
/// Pure: no store, clock or network.
final class SavedListMergeTests: XCTestCase {

    private let account = "acct-1"
    private let named = Date(timeIntervalSince1970: 1_600_000_000)
    private let created = Date(timeIntervalSince1970: 1_500_000_000)
    private let earlier = Date(timeIntervalSince1970: 1_700_000_000)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Builders

    /// An item whose `episodeUrl` is unique to its id unless `url` says otherwise.
    private func item(_ id: String, kind: String = "episode", url: String? = nil, clipId: String? = nil,
                      title: String? = nil, locked: Bool = false, refused: Bool = false) -> SavedListItem {
        let clip = clipId.map { SavedListClip(id: $0, title: "Clip \(id)", startSec: 10, endSec: 20, parts: nil) }
        return SavedListItem(id: id, kind: kind, podcastUrl: "https://feed.example/rss",
                             episodeUrl: url ?? "https://cdn.example/\(id).mp3", episodeGuid: "guid-\(id)",
                             title: title ?? "Episode \(id)", podcastTitle: "Show", artUrl: "", clip: clip,
                             locked: locked, refused: refused)
    }

    private func record(name: String = "Mine", items: [SavedListItem],
                        bases: [String: SavedListBase] = [:]) -> SavedList {
        SavedList(id: "list-1", name: name, namedAt: named, createdAt: created, items: items, bases: bases,
                  deletedLocally: false, needsReread: false, uploadBlocked: false)
    }

    private func base(_ ids: [String], name: String = "Mine", version: Int = 3) -> SavedListBase {
        SavedListBase(version: version, name: name, itemIds: ids, appliedAt: earlier)
    }

    private func server(_ items: [SavedListItem], name: String = "Mine", version: Int = 4) -> ServerList {
        ServerList(id: "list-1", name: name, version: version, updatedAt: "2026-11-18T10:00:00Z", items: items)
    }

    private func merge(_ local: SavedList, _ server: ServerList, preferServerOrder: Bool = false) -> SavedList {
        SavedListMerge.merge(local: local, base: local.bases[account], server: server, account: account,
                             preferServerOrder: preferServerOrder, now: now)
    }

    private let nothing = SavedListDiff(rename: nil, removes: [], adds: [], order: nil)

    // MARK: - merge

    private struct MergeRow {
        let why: String
        var localName = "Mine"
        var baseName = "Mine"
        var serverName = "Mine"
        var local: [SavedListItem]
        /// Nil: this device never synced the list with this account (the union merge).
        var base: [String]?
        var server: [SavedListItem]
        var preferServerOrder = false
        var expected: [SavedListItem]
        var expectedName = "Mine"
        /// When set, the diff of the merged record against its new base.
        var expectedDiff: SavedListDiff?
    }

    func test_merge_table() throws {
        let a = item("a"), b = item("b"), c = item("c"), d = item("d"), e = item("e"), f = item("f"), x = item("x")
        let mLocal = item("m", kind: "moment", clipId: "ultra-moment:1111", title: "Old title")
        var mServer = item("m", kind: "moment", clipId: "ultra-moment:1111", title: "New title", locked: true)
        mServer.clip?.title = "New clip title"
        let refused = item("r", refused: true)
        let refusedLikeC = item("r", url: c.episodeUrl, refused: true)
        let refusedInBase = item("n", refused: true)   // refused by another account
        let s = item("s")
        let twinOfS = item("e2", url: s.episodeUrl), afterTwin = item("f2")
        let shared = "https://cdn.example/shared.mp3"
        let serverClip = item("t", kind: "moment", url: shared, clipId: "ultra-moment:abcd")
        let deviceClip = item("u", kind: "moment", url: shared, clipId: "ultra-moment:ABCD")
        let deviceEpisodeOfShared = item("v", url: shared)

        let rows: [MergeRow] = [
            MergeRow(why: "on the server and on the device: kept, with the server's copy (title, clip, locked)",
                     local: [mLocal, a], base: ["m", "a"], server: [mServer, a], expected: [mServer, a]),
            MergeRow(why: "on the server, not in base: added on the server, kept",
                     local: [a], base: ["a"], server: [a, b], expected: [a, b]),
            MergeRow(why: "on the server, in base, not on the device: removed on the device, left out",
                     local: [a], base: ["a", "b"], server: [a, b], expected: [a]),
            MergeRow(why: "on the device, in base, not on the server: removed on the server, left out",
                     local: [a, b], base: ["a", "b"], server: [a], expected: [a]),
            MergeRow(why: "on the device, not in base, not on the server: added on the device, kept",
                     local: [a, d], base: ["a"], server: [a], expected: [a, d]),
            MergeRow(why: "a local-only refused item is never compared: it stays after the item before it while the "
                         + "server adds ahead of it",
                     local: [a, refused, b], base: ["a", "b"], server: [x, a, b, c],
                     expected: [x, a, refused, b, c]),
            MergeRow(why: "a local-only refused item whose predecessor the server removed stays before the item "
                         + "after it",
                     local: [a, refused, b], base: ["a", "b"], server: [b], expected: [refused, b]),
            MergeRow(why: "a refused item in the base and on the server merges like any row: the server's copy, "
                         + "not refused, and nothing to send",
                     local: [a, refusedInBase], base: ["a", "n"], server: [a, item("n")],
                     expected: [a, item("n")], expectedDiff: nothing),
            MergeRow(why: "a refused item in the base and not on the server was removed elsewhere: left out",
                     local: [a, refusedInBase], base: ["a", "n"], server: [a], expected: [a]),
            MergeRow(why: "a local-only refused item with a kept server row's key collapses into it",
                     local: [a, refusedLikeC], base: ["a"], server: [a, c], expected: [a, c]),
            MergeRow(why: "order, the device kept base order: the server's order, then the device's trailing "
                         + "additions in its order",
                     local: [a, b, c, e, d], base: ["a", "b", "c"], server: [c, a, b, f],
                     expected: [c, a, b, f, e, d]),
            MergeRow(why: "appends on both sides put the device's after the server's, and no order is sent",
                     local: [a, b, c, d], base: ["a", "b", "c"], server: [a, b, c, f],
                     expected: [a, b, c, f, d],
                     expectedDiff: SavedListDiff(rename: nil, removes: [], adds: [d], order: nil)),
            MergeRow(why: "an addition the listener moved to the top keeps its place, and the diff names it in "
                         + "order",
                     local: [d, a, b, c], base: ["a", "b", "c"], server: [c, b, a],
                     expected: [d, c, b, a],
                     expectedDiff: SavedListDiff(rename: nil, removes: [], adds: [d], order: ["d", "c", "b", "a"])),
            MergeRow(why: "order, the device reordered: its order for the ids it holds, then server additions",
                     local: [c, d, a, b], base: ["a", "b", "c"], server: [b, a, c, f],
                     expected: [c, d, a, b, f]),
            MergeRow(why: "order, preferServerOrder: the server's order, the device's addition after the nearest "
                         + "earlier row, though the device reordered",
                     local: [c, d, a, b], base: ["a", "b", "c"], server: [b, a, c, f], preferServerOrder: true,
                     expected: [b, a, c, d, f]),
            MergeRow(why: "name: the device's, when it differs from the base's",
                     localName: "Mine", baseName: "Old", serverName: "Theirs",
                     local: [a], base: ["a"], server: [a], expected: [a], expectedName: "Mine"),
            MergeRow(why: "name: the server's, when the device's is the base's",
                     localName: "Old", baseName: "Old", serverName: "Theirs",
                     local: [a], base: ["a"], server: [a], expected: [a], expectedName: "Theirs"),
            MergeRow(why: "nil base (union): the server's items in its order with its copies, then "
                         + "the device's extras in its order, and the device's name",
                     localName: "Mine", serverName: "Theirs",
                     local: [d, mLocal, e], base: nil, server: [b, mServer, c],
                     expected: [b, mServer, c, d, e], expectedName: "Mine"),
            MergeRow(why: "nil base, no shared item: the server's items first, then the device's, and only the adds "
                         + "are sent",
                     local: [d, e], base: nil, server: [b, c],
                     expected: [b, c, d, e],
                     expectedDiff: SavedListDiff(rename: nil, removes: [], adds: [d, e], order: nil)),
            MergeRow(why: "nil base: a device row with a server row's episodeUrl and clip under another id "
                         + "collapses into the server's copy, and the row after it follows that copy",
                     local: [deviceClip, a], base: nil, server: [b, serverClip],
                     expected: [b, serverClip, a]),
            MergeRow(why: "with a base: a device addition duplicating a server addition collapses into the "
                         + "server's copy, at the server's position",
                     local: [a, item("d", url: s.episodeUrl)], base: ["a"], server: [s, a],
                     expected: [s, a]),
            MergeRow(why: "a collapsed row anchors the device's next addition to the server's copy, so their "
                         + "order holds and no order is sent",
                     local: [a, twinOfS, afterTwin], base: ["a"], server: [a, s],
                     expected: [a, s, afterTwin],
                     expectedDiff: SavedListDiff(rename: nil, removes: [], adds: [afterTwin], order: nil)),
            MergeRow(why: "the device reordered: a collapsed row is the server's item at the device's place, and "
                         + "the addition after it stays after it",
                     local: [b, a, twinOfS, afterTwin], base: ["a", "b"], server: [a, b, s],
                     expected: [b, a, s, afterTwin],
                     expectedDiff: SavedListDiff(rename: nil, removes: [], adds: [afterTwin],
                                                 order: ["b", "a", "s", "f2"])),
            MergeRow(why: "an episode row and a clip of the same episode are separate rows and never collapse",
                     local: [a, deviceEpisodeOfShared], base: ["a"], server: [a, serverClip],
                     expected: [a, serverClip, deviceEpisodeOfShared]),
            MergeRow(why: "the collapse matches only server rows the merge keeps: a row the device removed and added again "
                         + "under a new id keeps the device's copy, and the diff removes then adds",
                     local: [a, item("n", url: s.episodeUrl)], base: ["a", "s"], server: [a, s],
                     expected: [a, item("n", url: s.episodeUrl)],
                     expectedDiff: SavedListDiff(rename: nil, removes: ["s"], adds: [item("n", url: s.episodeUrl)],
                                                 order: nil)),
        ]

        for row in rows {
            let local = record(name: row.localName, items: row.local,
                               bases: row.base.map { [account: base($0, name: row.baseName)] } ?? [:])
            let serverList = server(row.server, name: row.serverName)
            let merged = merge(local, serverList, preferServerOrder: row.preferServerOrder)

            XCTAssertEqual(merged.items.map(\.id), row.expected.map(\.id), row.why)
            XCTAssertEqual(merged.items, row.expected, row.why)
            XCTAssertEqual(merged.name, row.expectedName, row.why)
            XCTAssertEqual(merged.bases[account],
                           SavedListBase(version: serverList.version, name: row.serverName,
                                         itemIds: row.server.map(\.id), appliedAt: now),
                           "the base is the server's copy, applied now: \(row.why)")
            if let expectedDiff = row.expectedDiff {
                XCTAssertEqual(SavedListMerge.diff(local: merged, base: try XCTUnwrap(merged.bases[account])),
                               expectedDiff, "the diff after the merge: \(row.why)")
            }
        }
    }

    func test_merge_setsThisAccountsBase_andLeavesNamedAtOtherBasesAndFlags() {
        let elsewhere = SavedListBase(version: 9, name: "Elsewhere", itemIds: ["z"], appliedAt: earlier)
        for flag in [false, true] {
            var local = record(name: "Mine", items: [item("a")],
                               bases: [account: base(["a"], name: "Mine"), "acct-2": elsewhere])
            local.needsReread = true
            local.deletedLocally = flag
            local.uploadBlocked = flag

            let merged = merge(local, server([item("a"), item("b")], name: "Theirs", version: 7))

            XCTAssertEqual(merged.bases[account],
                           SavedListBase(version: 7, name: "Theirs", itemIds: ["a", "b"], appliedAt: now))
            XCTAssertEqual(merged.bases["acct-2"], elsewhere, "another account's base is untouched")
            XCTAssertEqual(merged.name, "Theirs", "the device's name was the base's, so the server's is taken")
            XCTAssertEqual(merged.namedAt, named, "taking the server's name is not the listener naming it here")
            XCTAssertFalse(merged.needsReread, "a merge is the re-read")
            XCTAssertEqual(merged.deletedLocally, flag)
            XCTAssertEqual(merged.uploadBlocked, flag)
            XCTAssertEqual(merged.id, local.id)
            XCTAssertEqual(merged.createdAt, created)
        }
    }

    func test_merge_unknownKindItem_isKeptInPlace() {
        let a = item("a"), b = item("b")
        let later = item("u", kind: "chapter")   // a later server's kind

        let arriving = merge(record(items: [a, b], bases: [account: base(["a", "b"])]), server([a, later, b]))
        XCTAssertEqual(arriving.items, [a, later, b], "a new unknown-kind row lands where the server has it")

        let reordered = merge(record(items: [b, later, a], bases: [account: base(["a", "u", "b"])]),
                              server([a, later, b]))
        XCTAssertEqual(reordered.items, [b, later, a], "a held unknown-kind row keeps its place in the device's order")

        let moved = merge(record(items: [a, later, b], bases: [account: base(["a", "u", "b"])]),
                          server([b, a, later]))
        XCTAssertEqual(moved.items, [b, a, later], "and its place in the server's order")
    }

    func test_merge_preferServerOrder_discardsLocalReorder() throws {
        let a = item("a"), b = item("b"), c = item("c"), d = item("d")
        let local = record(items: [c, b, a], bases: [account: base(["a", "b", "c"], version: 3)])
        let conflict = server([a, b, c, d], version: 5)   // the 409's list: d was added elsewhere

        XCTAssertEqual(merge(local, conflict).items, [c, b, a, d], "without the flag the device's reorder holds")

        let taken = merge(local, conflict, preferServerOrder: true)
        XCTAssertEqual(taken.items, [a, b, c, d], "the server's order; the listener reorders again")
        XCTAssertEqual(SavedListMerge.diff(local: taken, base: try XCTUnwrap(taken.bases[account])), nothing,
                       "nothing is left to push")
    }

    // MARK: - diff

    func test_diff_addThenRemoveOffline_sendsNothing() {
        let a = item("a"), b = item("b"), c = item("c")
        let synced = base(["a", "b"])
        var local = record(items: [a, b], bases: [account: synced])

        local.items.append(c)
        XCTAssertEqual(SavedListMerge.diff(local: local, base: synced),
                       SavedListDiff(rename: nil, removes: [], adds: [c], order: nil),
                       "while the item is there, its add is pending")

        local.items.removeAll { $0.id == "c" }
        XCTAssertEqual(SavedListMerge.diff(local: local, base: synced), nothing)
    }

    func test_diff_excludesRefusedAndUnknownKind() {
        let a = item("a")
        let heldUnknown = item("u", kind: "chapter")    // in base: it lives on the server
        let newUnknown = item("w", kind: "chapter")     // not in base: never sent
        let refused = item("r", refused: true)
        let episode = item("n")
        let moment = item("m", kind: "moment", clipId: "ultra-moment:1111")
        let topic = item("t", kind: "topic", clipId: "ultra-topic:2222")
        let local = record(items: [a, refused, heldUnknown, newUnknown, episode, moment, topic])

        XCTAssertEqual(SavedListMerge.diff(local: local, base: base(["a", "u"])),
                       SavedListDiff(rename: nil, removes: [], adds: [episode, moment, topic], order: nil))
    }

    func test_diff_refusedRowInTheBase_isNeverRemoved() {
        let a = item("a")
        let refusedInBase = item("n", refused: true)   // refused by another account, still on this one's server

        XCTAssertEqual(SavedListMerge.diff(local: record(items: [a, refusedInBase]), base: base(["a", "n"])), nothing,
                       "the device holds it, so it is not removed, and the base holds it, so it is not added")
        XCTAssertEqual(SavedListMerge.diff(local: record(items: [refusedInBase, a]), base: base(["a", "n"])),
                       SavedListDiff(rename: nil, removes: [], adds: [], order: ["n", "a"]),
                       "it lives on this account's server, so a reorder names it")
    }

    func test_diff_orderOnlyWhenItDiffers() {
        let a = item("a"), b = item("b"), c = item("c"), d = item("d")
        let refused = item("r", refused: true)
        let heldUnknown = item("u", kind: "chapter")
        let newUnknown = item("w", kind: "chapter")

        let rows: [(why: String, base: [String], local: [SavedListItem], expected: SavedListDiff)] = [
            ("the base order", ["a", "b", "c"], [a, b, c], nothing),
            ("the device swapped two rows", ["a", "b", "c"], [b, a, c],
             SavedListDiff(rename: nil, removes: [], adds: [], order: ["b", "a", "c"])),
            ("a remove and an add at the end are the base's order without the remove, then the add",
             ["a", "b", "c"], [a, c, d],
             SavedListDiff(rename: nil, removes: ["b"], adds: [d], order: nil)),
            ("an add moved to the top", ["a", "b", "c"], [d, a, b, c],
             SavedListDiff(rename: nil, removes: [], adds: [d], order: ["d", "a", "b", "c"])),
            ("a refused row at the top is not the server's", ["a", "b", "c"], [refused, a, b, c], nothing),
            ("a reorder around a refused row leaves it out", ["a", "b", "c"], [b, refused, a, c],
             SavedListDiff(rename: nil, removes: [], adds: [], order: ["b", "a", "c"])),
            ("an unknown-kind row the server holds is named, so a reorder never moves it to the end",
             ["a", "u", "b"], [heldUnknown, a, b],
             SavedListDiff(rename: nil, removes: [], adds: [], order: ["u", "a", "b"])),
            ("an unknown-kind row the server lacks is neither added nor named", ["a", "b"], [newUnknown, a, b],
             nothing),
        ]
        for row in rows {
            XCTAssertEqual(SavedListMerge.diff(local: record(items: row.local), base: base(row.base)), row.expected,
                           row.why)
        }
    }

    func test_diff_renameOnlyWhenNameDiffers() {
        let rows: [(local: String, base: String, expected: String?)] = [
            ("Mine", "Mine", nil),
            ("Mine", "Old", "Mine"),
            ("mine", "Mine", "mine"),
        ]
        for row in rows {
            let diff = SavedListMerge.diff(local: record(name: row.local, items: [item("a")]),
                                           base: base(["a"], name: row.base))
            XCTAssertEqual(diff, SavedListDiff(rename: row.expected, removes: [], adds: [], order: nil),
                           "\(row.local) against \(row.base)")
        }
    }
}
